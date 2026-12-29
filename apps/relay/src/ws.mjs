import { isIP } from "node:net";
import { WebSocket, WebSocketServer } from "ws";
import { bearerToken, tokenEqual, validP256PublicKey } from "./http.mjs";
import { PROTOCOL_VERSION } from "./store.mjs";

/** 单帧上限，超过直接以 1009 关闭（协议第 1 节）。 */
const MAX_FRAME_BYTES = 16 * 1024 * 1024;

/** 面向 App 的中文文案，与协议文档保持一致。 */
const MESSAGES = {
  deviceOffline: "目标电脑当前离线",
  bridgeOffline: "目标电脑已离线",
  rateLimited: "请求过于频繁，请稍后再试",
  invalidJson: "报文不是合法的 JSON",
  sessionExpired: "登录状态已过期，请重新配对",
  unauthorized: "未授权：token 缺失或无效",
  tooManyConnections: "同一来源的连接数过多"
};

const PUSH_COPY = Object.freeze({
  approval: Object.freeze({ title: "DSH 等待审批", body: "有一项远程操作等待确认" }),
  question: Object.freeze({ title: "DSH 等待回答", body: "远程任务需要你的选择或补充信息" }),
  completed: Object.freeze({ title: "DSH 任务已完成", body: "远程任务已结束，打开 App 查看详情" })
});

const pushString = (value, max) => typeof value === "string" ? value.trim().slice(0, max) : "";

export const normalizePushEvent = (payload, deviceId) => {
  const source = payload?.data && typeof payload.data === "object" ? payload.data : {};
  const kind = pushString(source.kind, 32);
  const copy = PUSH_COPY[kind];
  if (!copy) return null;
  const data = { kind, deviceId };
  const sessionId = pushString(source.sessionId, 256);
  const eventId = pushString(source.eventId, 128);
  const stopReason = pushString(source.stopReason, 64);
  if (sessionId) data.sessionId = sessionId;
  if (eventId) data.eventId = eventId;
  if (stopReason) data.stopReason = stopReason;
  return { ...copy, data };
};

/** bridge 只允许转发这几类报文，避免把 hello/command 之类误广播给客户端。 */
const BRIDGE_FORWARD_TYPES = new Set(["response", "acp.update", "queue.update", "goal.update", "event", "bridge.status", "sealed"]);

const send = (socket, value) => {
  if (socket?.readyState !== WebSocket.OPEN) return false;
  try {
    socket.send(JSON.stringify(value));
    return true;
  } catch {
    return false;
  }
};

const sendError = (socket, error, requestId) => send(socket, { type: "error", ...(requestId ? { requestId } : {}), error });

const closeSocket = (socket, code, reason) => {
  if (!socket) return;
  if (socket.readyState === WebSocket.OPEN || socket.readyState === WebSocket.CONNECTING) socket.close(code, reason);
};

/** 未通过鉴权/超限时直接回 HTTP 错误再断开，不升级成 WebSocket。 */
const rejectUpgrade = (socket, status, code, message) => {
  const body = JSON.stringify({ error: { code, message } });
  const reason = status === 401 ? "Unauthorized" : status === 429 ? "Too Many Requests" : "Forbidden";
  socket.write(
    `HTTP/1.1 ${status} ${reason}\r\n` +
      "content-type: application/json; charset=utf-8\r\n" +
      "cache-control: no-store\r\n" +
      `content-length: ${Buffer.byteLength(body)}\r\n` +
      "connection: close\r\n\r\n" +
      body
  );
  socket.destroy();
};

/** 把一个地址串规范成 IP；不是合法 IP 就返回空串（不信任代理头里的任意文本）。 */
const normalizeIp = (raw) => {
  let value = String(raw || "").trim();
  if (!value) return "";
  // 带方括号的 IPv6：[2001:db8::1] 或 [2001:db8::1]:443
  if (value.startsWith("[")) {
    const end = value.indexOf("]");
    if (end > 0) value = value.slice(1, end);
  }
  if (isIP(value)) return value;
  // IPv4 带端口：1.2.3.4:5678
  const withPort = value.match(/^(\d{1,3}(?:\.\d{1,3}){3}):\d{1,5}$/);
  if (withPort && isIP(withPort[1])) return withPort[1];
  return "";
};

/**
 * 限流与连接上限使用的来源标识。
 * 默认只看 socket 地址；RELAY_TRUST_PROXY=1 时才信任代理头，且只取 X-Forwarded-For 的第一个地址
 * （拿不到或不是合法 IP 时退回 X-Real-IP，再退回 socket 地址），避免把整串 XFF 拼进键。
 */
export const resolveClientIp = (req, { trustProxy = false } = {}) => {
  const remote = req?.socket?.remoteAddress || "unknown";
  if (!trustProxy) return remote;
  const headers = req?.headers || {};
  const forwarded = normalizeIp(String(headers["x-forwarded-for"] || "").split(",")[0]);
  if (forwarded) return forwarded;
  const realIp = normalizeIp(headers["x-real-ip"]);
  if (realIp) return realIp;
  return remote;
};

/** 固定窗口限流：hello/command 共用同一个计数器，按来源 IP 计。 */
function createRateLimiter({ limit, windowMs, now }) {
  const buckets = new Map();
  return {
    /** 记一次请求并返回是否放行；超限也计数，避免窗口内被无限探测。 */
    allow(ip) {
      const at = now();
      let bucket = buckets.get(ip);
      if (!bucket || at - bucket.startedAt >= windowMs) {
        bucket = { startedAt: at, count: 0 };
        buckets.set(ip, bucket);
      }
      bucket.count += 1;
      return bucket.count <= limit;
    },
    prune() {
      const at = now();
      for (const [ip, bucket] of buckets) if (at - bucket.startedAt >= windowMs) buckets.delete(ip);
    }
  };
}

/** 等待 socket 真正关闭；close 帧丢失时兜底 terminate，保证优雅退出不挂住。 */
const waitClosed = (socket, code, reason) =>
  new Promise((resolve) => {
    if (socket.readyState === WebSocket.CLOSED) return resolve();
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.off("close", finish);
      resolve();
    };
    const timer = setTimeout(() => {
      try {
        socket.terminate();
      } catch {
        // 已关闭时忽略
      }
      finish();
    }, 500);
    timer.unref?.();
    socket.once("close", finish);
    closeSocket(socket, code, reason);
  });

/**
 * WebSocket 层：鉴权升级、握手、心跳、限流、命令转发、订阅记录与断开广播。
 * 返回的对象供 index.mjs 做优雅退出和 token 注销时关闭连接。
 */
export function createWebSocketLayer({ server, store, config, push }) {
  const now = () => Date.now();
  const limiter = createRateLimiter({ limit: config.rateLimit, windowMs: config.rateWindowMs, now });
  const connectionsByIp = new Map();
  const recentPushEvents = new Map();
  const wss = new WebSocketServer({ noServer: true, maxPayload: MAX_FRAME_BYTES });

  const firstPushDelivery = (deviceId, event) => {
    const eventId = event?.data?.eventId;
    if (!eventId) return true;
    const at = now();
    const key = `${deviceId}\n${event.data.kind}\n${eventId}`;
    const previous = recentPushEvents.get(key);
    if (previous && at - previous < 24 * 60 * 60_000) return false;
    recentPushEvents.set(key, at);
    if (recentPushEvents.size > 10_000) {
      for (const [candidate, seenAt] of recentPushEvents) {
        if (at - seenAt >= 24 * 60 * 60_000 || recentPushEvents.size > 8_000) recentPushEvents.delete(candidate);
        if (recentPushEvents.size <= 8_000) break;
      }
    }
    return true;
  };

  const releaseConnection = (ip) => {
    const count = (connectionsByIp.get(ip) || 0) - 1;
    if (count > 0) connectionsByIp.set(ip, count);
    else connectionsByIp.delete(ip);
  };

  /** 按设备广播：bridge 没有指定 clientId 时（如 bridge.status）发给该设备的所有客户端。 */
  const broadcastToDevice = (deviceId, message) => {
    for (const record of store.clientsOfDevice(deviceId)) send(record.socket, message);
  };

  server.on("upgrade", (req, socket, head) => {
    let url;
    try {
      url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
    } catch {
      return socket.destroy();
    }
    if (url.pathname !== "/ws") return socket.destroy();

    const ip = resolveClientIp(req, { trustProxy: config.trustProxy });
    if ((connectionsByIp.get(ip) || 0) >= config.maxConnectionsPerIp) {
      return rejectUpgrade(socket, 429, "too-many-connections", MESSAGES.tooManyConnections);
    }

    const role = url.searchParams.get("role");
    // 长期凭据优先走握手 Authorization，避免反向代理/诊断日志记录 URL 查询串。
    // query token 仅为旧版 Bridge/App 保留兼容读取，新客户端不再发送。
    const credential = bearerToken(req) || url.searchParams.get("token") || "";
    // role=bridge 只使用受限接入凭据，不授予 HTTP 管理权限；role=client 用设备 token。
    const sharedBridgeCredential = role === "bridge" && Boolean(credential) && Boolean(config.bridgeToken) && tokenEqual(credential, config.bridgeToken);
    const enrolledBridge = role === "bridge" && !sharedBridgeCredential ? store.bridgeByToken(credential) : null;
    const authorized = role === "bridge" ? sharedBridgeCredential || Boolean(enrolledBridge) : role === "client" ? Boolean(store.sessionByToken(credential)) : false;
    if (!authorized) return rejectUpgrade(socket, 401, "unauthorized", MESSAGES.unauthorized);

    wss.handleUpgrade(req, socket, head, (ws) => {
      connectionsByIp.set(ip, (connectionsByIp.get(ip) || 0) + 1);
      wss.emit("connection", ws, req, {
        role,
        credential,
        ip,
        bridgeDeviceId: enrolledBridge?.deviceId || null
      });
    });
  });

  wss.on("connection", (socket, _req, auth) => {
    const ip = auth.ip;
    const state = { identity: null, closed: false };
    let heartbeat;

    const finish = () => {
      if (state.closed) return;
      state.closed = true;
      clearInterval(heartbeat);
      releaseConnection(ip);
      const identity = state.identity;
      if (identity?.role === "bridge") {
        // 只有当前在线的连接断开才算设备离线；被替换的旧连接不能误报。
        const detached = store.detachDevice(identity.deviceId, socket);
        if (detached) broadcastToDevice(identity.deviceId, { type: "bridge.status", acp: "offline", message: MESSAGES.bridgeOffline });
      } else if (identity?.role === "client") {
        const bridge = store.onlineDevice(identity.deviceId);
        if (bridge?.socket?.readyState === WebSocket.OPEN) {
          send(bridge.socket, { type: "client.closed", clientId: identity.id });
        }
        store.removeClient(identity.id);
      }
    };

    const handshake = (message) => {
      if (message.type !== "hello") return closeSocket(socket, 1008, "hello-required");
      if (!limiter.allow(ip)) return sendError(socket, { code: "rate-limited", message: MESSAGES.rateLimited });
      // protocol 缺省视为 1，兼容旧客户端；显式给了别的版本则拒绝。
      if (message.protocol !== undefined && Number(message.protocol) !== PROTOCOL_VERSION) {
        return closeSocket(socket, 1008, "protocol-unsupported");
      }
      if (auth.role === "bridge") {
        const deviceId = String(message.deviceId || "").trim();
        if (!deviceId) return closeSocket(socket, 1008, "device-required");
        if (auth.bridgeDeviceId && auth.bridgeDeviceId !== deviceId) {
          return closeSocket(socket, 1008, "device-credential-mismatch");
        }
        const { previous } = store.registerDevice({ deviceId, name: message.name, platform: message.platform, socket });
        // 同一 deviceId 重复连接：关旧留新，connectedAt 以新连接为准。
        if (previous?.socket && previous.socket !== socket) closeSocket(previous.socket, 1000, "replaced-by-new-connection");
        state.identity = { role: "bridge", id: deviceId, deviceId };
        // Bridge 进程重启会丢失内存中的 E2EE 序号和密钥通道。强制现有手机
        // 重连以获得新 clientId/context，避免沿用旧序号导致响应被判重放。
        for (const client of store.clientsOfDevice(deviceId)) {
          closeSocket(client.socket, 1012, "bridge-reconnected");
        }
        return send(socket, { type: "ready", role: "bridge", id: deviceId, deviceId, device: store.detail(deviceId) });
      }
      const session = store.sessionByToken(auth.credential);
      if (!session) return closeSocket(socket, 1008, "session-expired");
      const record = store.addClient({ socket, deviceId: session.deviceId, token: auth.credential, ip });
      const e2eeRequired = Boolean(session.bridgePublicKey && session.clientPublicKey);
      state.identity = { role: "client", id: record.id, deviceId: session.deviceId, token: auth.credential, e2eeRequired };
      const bridge = store.onlineDevice(session.deviceId);
      if (bridge?.socket?.readyState === WebSocket.OPEN) {
        // 所有连接都先通知 Bridge；新配对建立密文通道，旧配对显式标记 legacy。
        // 同一条 WebSocket 的消息有序，因此手机收到 ready 后首个命令不会抢跑。
        send(bridge.socket, {
          type: "client.opened",
          clientId: record.id,
          ...(e2eeRequired ? { clientPublicKey: session.clientPublicKey, e2eeVersion: 1 } : { e2eeVersion: 0 })
        });
      }
      return send(socket, { type: "ready", role: "client", id: record.id, deviceId: session.deviceId, device: store.detail(session.deviceId) });
    };

    const handleClientMessage = (message) => {
      // 未知 type 一律忽略（协议第 1 节向前兼容）。
      if (message.type !== "command" && message.type !== "sealed") return;
      if (!limiter.allow(ip)) return sendError(socket, { code: "rate-limited", message: MESSAGES.rateLimited }, message.requestId);
      if (state.identity.e2eeRequired && message.type !== "sealed") {
        return send(socket, {
          type: "response",
          requestId: message.requestId,
          error: { code: "e2ee-required", message: "此配对只接受端到端加密报文" }
        });
      }
      if (!state.identity.e2eeRequired && message.type === "sealed") {
        return send(socket, {
          type: "response",
          requestId: message.requestId,
          error: { code: "e2ee-not-configured", message: "旧配对尚未建立端到端加密密钥" }
        });
      }
      if (!store.sessionByToken(state.identity.token)) {
        // 先回结构化响应再关闭，App 才能立即失败而不是等 30 秒超时。
        send(socket, { type: "response", requestId: message.requestId, error: { code: "session-expired", message: MESSAGES.sessionExpired } });
        return closeSocket(socket, 1008, "session-expired");
      }
      const record = store.client(state.identity.id);
      if (record && message.type === "command" && message.action === "session.follow") {
        // 同一手机连接只跟随当前会话，与 Bridge 的替换订阅语义一致。
        const sessionId = String(message.payload?.sessionId || "").trim();
        record.subscriptions.clear();
        if (sessionId) record.subscriptions.add(sessionId);
      }
      const bridge = store.onlineDevice(state.identity.deviceId);
      // 设备已注销，或 bridge 正在关闭但 close 事件还没跑完：都按离线回，避免命令被静默丢弃。
      if (!bridge?.socket || bridge.socket.readyState !== WebSocket.OPEN) {
        return send(socket, { type: "response", requestId: message.requestId, error: { code: "device-offline", message: MESSAGES.deviceOffline } });
      }
      return send(bridge.socket, { ...message, clientId: state.identity.id });
    };

    const handleBridgeMessage = (message) => {
      // Bridge 只能为“当前已鉴权连接的自己”创建配对码，不需要也拿不到 Relay admin token。
      // 这样普通用户安装插件后即可在插件状态页扫码，管理 API 仍只供运维使用。
      if (message.type === "pairing.create") {
        const bridgePublicKey = String(message.bridgePublicKey || "");
        if (bridgePublicKey && !validP256PublicKey(bridgePublicKey)) {
          return sendError(socket, { code: "e2ee-public-key-invalid", message: "Bridge E2EE 公钥不是有效的 P-256 曲线点" }, message.requestId);
        }
        const pairing = store.addPairing(state.identity.deviceId, { bridgePublicKey });
        return send(socket, {
          type: "pairing.created",
          requestId: message.requestId,
          code: pairing.code,
          device: store.detail(state.identity.deviceId),
          expiresAt: new Date(pairing.expiresAt).toISOString(),
          ...(pairing.bridgePublicKey ? { e2ee: { version: 1, bridgePublicKey: pairing.bridgePublicKey } } : {})
        });
      }
      if (message.type === "push") {
        // 文案由 Relay 固定生成，data 只保留协议白名单。旧版或被篡改的 Bridge
        // 即使发送 prompt/tool 参数，也不会进入 FCM/APNs。
        const event = normalizePushEvent(message.payload, state.identity.deviceId);
        if (!event) return;
        if (!firstPushDelivery(state.identity.deviceId, event)) return;
        if (push?.enabled) {
          const deliveredRegistrations = new Set();
          for (const session of store.sessionsOfDevice(state.identity.deviceId)) {
            if (!session.push) continue;
            const registration = session.push;
            const registrationKey = `${registration.platform}\n${registration.token}`;
            if (deliveredRegistrations.has(registrationKey)) continue;
            deliveredRegistrations.add(registrationKey);
            void push.send(registration, event).catch((error) => {
              if (error?.permanent) store.clearPushRegistration(session, registration);
              config.logger?.warn?.(`[push] ${error?.message || error}`);
            });
          }
        }
        return;
      }
      if (!BRIDGE_FORWARD_TYPES.has(message.type)) return;
      if (message.clientId) {
        const target = store.client(message.clientId);
        if (target && target.deviceId === state.identity.deviceId) send(target.socket, message);
        return;
      }
      // 响应必须带 clientId，否则丢弃；主动事件没有 clientId 时按设备广播。
      if (message.type === "response") return;
      broadcastToDevice(state.identity.deviceId, message);
    };

    // 心跳：每 heartbeatMs 发一次 ping；连续 heartbeatMissLimit 个周期没收到 pong 就关闭
    // （默认 2 × 20s = 40s，与协议里的“约 45 秒”一致）。检查粒度取 1/4 个周期，便于测试用短间隔。
    let lastPingAt = 0;
    let lastPongAt = Date.now();
    const heartbeatTick = Math.max(10, Math.floor(config.heartbeatMs / 4));
    heartbeat = setInterval(() => {
      if (socket.readyState !== WebSocket.OPEN) return;
      const at = Date.now();
      if (at - lastPongAt >= config.heartbeatMs * config.heartbeatMissLimit) return closeSocket(socket, 1001, "heartbeat-timeout");
      if (at - lastPingAt < config.heartbeatMs) return;
      lastPingAt = at;
      send(socket, { type: "ping", at });
    }, heartbeatTick);
    heartbeat.unref?.();

    socket.on("message", (raw, isBinary) => {
      if (state.closed) return;
      if (typeof raw?.length === "number" && raw.length > MAX_FRAME_BYTES) return closeSocket(socket, 1009, "message-too-large");
      if (isBinary) return sendError(socket, { code: "invalid-json", message: MESSAGES.invalidJson });
      let message;
      try {
        message = JSON.parse(raw.toString("utf8"));
      } catch {
        return sendError(socket, { code: "invalid-json", message: MESSAGES.invalidJson });
      }
      if (!message || typeof message !== "object" || Array.isArray(message)) {
        return sendError(socket, { code: "invalid-json", message: MESSAGES.invalidJson });
      }
      // 心跳报文先处理：握手完成前 relay 也可能已经发出 ping。
      if (message.type === "pong") {
        lastPongAt = Date.now();
        return;
      }
      if (message.type === "ping") {
        return send(socket, { type: "pong", at: typeof message.at === "number" ? message.at : Date.now() });
      }
      if (!state.identity) return handshake(message);
      if (state.identity.role === "client") return handleClientMessage(message);
      return handleBridgeMessage(message);
    });

    socket.on("close", finish);
    socket.on("error", () => {
      // 客户端异常断开：ws 会随后触发 close，这里只需吞掉 error 防止进程崩溃。
    });
  });

  return {
    wss,
    /** 优雅退出：以 1001 关闭全部 WebSocket，并等它们真正关闭。 */
    closeAll: async (code = 1001, reason = "server-shutdown") => {
      await Promise.all([...wss.clients].map((socket) => waitClosed(socket, code, reason)));
    },
    /** token 注销/过期时关闭该 token 建立的所有客户端连接。 */
    closeTokenClients: (token, code = 1008, reason = "session-expired") => {
      for (const record of store.clientsOfToken(token)) closeSocket(record.socket, code, reason);
    },
    closeDevice: (deviceId, code = 1008, reason = "bridge-revoked") => {
      const bridge = store.onlineDevice(deviceId);
      closeSocket(bridge?.socket, code, reason);
      for (const record of store.clientsOfDevice(deviceId)) closeSocket(record.socket, code, reason);
    },
    /** 一次性码兑换后只通知它所属的在线 Bridge，避免状态页继续展示失效二维码。 */
    notifyPairingConsumed: (deviceId, code) => {
      const bridge = store.onlineDevice(deviceId);
      return send(bridge?.socket, { type: "pairing.consumed", code });
    },
    closeClientRecord: (record, code = 1008, reason = "session-expired") => closeSocket(record?.socket, code, reason),
    prune: () => limiter.prune(),
    connectionCount: () => wss.clients.size
  };
}
