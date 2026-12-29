import { ECDH, timingSafeEqual } from "node:crypto";
import { isIP } from "node:net";
import { PROTOCOL_VERSION } from "./store.mjs";

/** HTTP JSON 请求体上限，配对/交换请求都很小，给足余量即可。 */
const MAX_BODY_BYTES = 1024 * 1024;

/** 统一 JSON 响应。 */
export const json = (res, status, body) => {
  const data = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "content-length": Buffer.byteLength(data)
  });
  res.end(data);
};

/** 协议规定的 HTTP 错误包装：{ error: { code, message } }。 */
export const errorBody = (code, message) => ({ error: { code, message } });

/** 定长比较，避免通过响应时间猜 token。 */
export const tokenEqual = (left, right) => {
  const a = Buffer.from(String(left ?? ""));
  const b = Buffer.from(String(right ?? ""));
  return a.length === b.length && timingSafeEqual(a, b);
};

/** 取出 Authorization: Bearer <token>。 */
export const bearerToken = (req) => String(req.headers.authorization || "").replace(/^Bearer\s+/i, "").trim();

const badRequest = (code, message, statusCode = 400) => {
  const error = new Error(message);
  error.code = code;
  error.statusCode = statusCode;
  return error;
};

export const validP256PublicKey = (value) => {
  try {
    const bytes = Buffer.from(String(value || ""), "base64url");
    if (bytes.length !== 65 || bytes[0] !== 4) return false;
    // convertKey 会执行真实曲线点校验；仅检查 04 + 64 字节会接受不在曲线上的点。
    ECDH.convertKey(bytes, "prime256v1", undefined, undefined, "uncompressed");
    return true;
  } catch {
    return false;
  }
};

const readJson = async (req) => {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > MAX_BODY_BYTES) throw badRequest("payload-too-large", "请求体过大", 413);
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString("utf8").trim();
  if (!text) return {};
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw badRequest("invalid-json", "请求体不是合法的 JSON");
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw badRequest("invalid-json", "请求体必须是 JSON 对象");
  }
  return parsed;
};

/**
 * 组装 HTTP 路由。
 * sweep 每次请求都会执行一次过期清理，保证配对码/token 不会滞留。
 * onSessionRevoked 由 WebSocket 层注入，用于 DELETE /api/session 时断开该 token 的连接。
 */
export function createHttpHandler({ store, config, startedAt, persistence, sweep, onSessionRevoked, onBridgeRevoked, onBridgeRecovered, onPairingConsumed }) {
  const unauthorized = (res, message = "未授权：缺少或无效的 Bearer token") => json(res, 401, errorBody("unauthorized", message));
  const enrollmentBuckets = new Map();
  const pairingExchangeBuckets = new Map();
  const rateAllowed = (buckets, req, limit, windowMs) => {
    const remote = req.socket?.remoteAddress || "unknown";
    const forwarded = String(req.headers["x-forwarded-for"] || "").split(",")[0].trim();
    const ip = config.trustProxy && isIP(forwarded) ? forwarded : remote;
    const at = Date.now();
    let bucket = buckets.get(ip);
    if (!bucket || at - bucket.startedAt >= windowMs) {
      bucket = { startedAt: at, count: 0 };
      buckets.set(ip, bucket);
    }
    bucket.count += 1;
    if (buckets.size > 10_000) {
      for (const [key, value] of buckets) {
        if (at - value.startedAt >= windowMs) buckets.delete(key);
      }
    }
    return bucket.count <= limit;
  };
  const enrollmentAllowed = (req) => rateAllowed(enrollmentBuckets, req, config.enrollmentRateLimit, config.enrollmentRateWindowMs);
  const pairingExchangeAllowed = (req) => rateAllowed(pairingExchangeBuckets, req, config.pairingExchangeRateLimit, config.pairingExchangeRateWindowMs);

  return async function handle(req, res) {
    sweep();
    let url;
    try {
      url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);
    } catch {
      return json(res, 400, errorBody("bad-request", "请求路径不合法"));
    }

    try {
      // 探活：无鉴权，也绝不回显任何 token。
      if (req.method === "GET" && url.pathname === "/health") {
        return json(res, 200, {
          ok: true,
          protocol: PROTOCOL_VERSION,
          uptimeMs: Math.max(0, Date.now() - startedAt),
          devicesOnline: store.onlineDevices().length,
          clientsConnected: store.clientCount()
        });
      }

      // 就绪检查额外验证持久化最近一次写入是否成功；不回显文件路径或错误详情。
      if (req.method === "GET" && url.pathname === "/ready") {
        const ready = persistence?.healthy !== false;
        return json(res, ready ? 200 : 503, {
          ok: ready,
          protocol: PROTOCOL_VERSION,
          storage: persistence?.mode || "memory"
        });
      }

      if (req.method === "GET" && url.pathname === "/api/devices") {
        if (!config.adminToken || !tokenEqual(bearerToken(req), config.adminToken)) return unauthorized(res);
        return json(res, 200, { devices: store.onlineDevices() });
      }

      if (req.method === "GET" && url.pathname === "/api/bridges") {
        if (!config.adminToken || !tokenEqual(bearerToken(req), config.adminToken)) return unauthorized(res);
        return json(res, 200, { bridges: store.bridgeEnrollments(), revoked: [...store.revokedBridges] });
      }

      if (req.method === "POST" && url.pathname.startsWith("/api/bridges/") && url.pathname.endsWith("/restore")) {
        if (!config.adminToken || !tokenEqual(bearerToken(req), config.adminToken)) return unauthorized(res);
        const encoded = url.pathname.slice("/api/bridges/".length, -"/restore".length);
        const deviceId = decodeURIComponent(encoded).trim();
        const restored = store.restoreBridgeEnrollment(deviceId);
        if (!restored) return json(res, 404, errorBody("bridge-revocation-not-found", "设备不在吊销清单中"));
        return json(res, 200, { restored: true, deviceId });
      }

      if (req.method === "DELETE" && url.pathname.startsWith("/api/bridges/")) {
        if (!config.adminToken || !tokenEqual(bearerToken(req), config.adminToken)) return unauthorized(res);
        const deviceId = decodeURIComponent(url.pathname.slice("/api/bridges/".length)).trim();
        const revoked = store.revokeBridge(deviceId);
        if (!revoked) return json(res, 404, errorBody("bridge-not-found", "设备注册不存在"));
        onBridgeRevoked?.(revoked);
        return json(res, 200, { revoked: true, deviceId, sessionsRevoked: revoked.sessionTokens.length });
      }

      if (req.method === "POST" && url.pathname === "/api/bridges/enroll") {
        if (!config.allowBridgeEnrollment) {
          return json(res, 403, errorBody("enrollment-disabled", "Bridge 自动注册已关闭"));
        }
        if (!enrollmentAllowed(req)) {
          return json(res, 429, errorBody("enrollment-rate-limited", "Bridge 注册请求过于频繁，请稍后再试"));
        }
        const body = await readJson(req);
        const deviceId = String(body.deviceId || "").trim();
        const recoverySecret = String(body.recoverySecret || "").trim();
        // 匿名注册只接受插件生成的 122-bit UUID 身份；自定义 deviceId 必须走运维共享凭据。
        if (!/^dsh-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(deviceId)) {
          return json(res, 400, errorBody("device-id-invalid", "自动注册需要插件生成的随机设备身份"));
        }
        if (recoverySecret && !/^[A-Za-z0-9_-]{43,128}$/.test(recoverySecret)) {
          return json(res, 400, errorBody("recovery-secret-invalid", "设备恢复凭据格式无效"));
        }
        if (store.revokedBridges.has(deviceId)) {
          return json(res, 403, errorBody("device-revoked", "该设备身份已被管理员吊销"));
        }
        const alreadyEnrolled = store.bridgeEnrollments().some((record) => record.deviceId === deviceId);
        if (!alreadyEnrolled && store.bridgeCredentials.size >= config.maxEnrolledBridges) {
          return json(res, 503, errorBody("enrollment-capacity", "Bridge 注册容量已满"));
        }
        const credential = store.enrollBridge(deviceId, { recoverySecret });
        if (!credential) {
          return json(res, 409, errorBody("device-already-enrolled", "该设备身份已经注册，且恢复凭据不匹配"));
        }
        if (credential.recovered) onBridgeRecovered?.({ deviceId });
        return json(res, credential.recovered ? 200 : 201, {
          deviceId: credential.deviceId,
          token: credential.token,
          createdAt: credential.createdAt,
          recovered: credential.recovered === true
        });
      }

      if (req.method === "POST" && url.pathname === "/api/pairings") {
        if (!config.adminToken || !tokenEqual(bearerToken(req), config.adminToken)) return unauthorized(res);
        const body = await readJson(req);
        const deviceId = String(body.deviceId || "").trim();
        if (!deviceId) return json(res, 400, errorBody("device-required", "缺少 deviceId"));
        if (!store.isOnline(deviceId)) return json(res, 409, errorBody("device-offline", "目标电脑当前离线"));
        const pairing = store.addPairing(deviceId);
        return json(res, 200, {
          code: pairing.code,
          device: store.detail(deviceId),
          expiresAt: new Date(pairing.expiresAt).toISOString()
        });
      }

      if (req.method === "POST" && url.pathname === "/api/pairings/exchange") {
        if (!pairingExchangeAllowed(req)) {
          return json(res, 429, errorBody("pairing-rate-limited", "配对尝试过于频繁，请稍后再试"));
        }
        const body = await readJson(req);
        const pairing = store.findPairing(body.code);
        if (!pairing) return json(res, 404, errorBody("pairing-invalid", "配对码无效或已过期"));
        if (!store.isOnline(pairing.deviceId)) return json(res, 409, errorBody("device-offline", "目标电脑当前离线"));
        const clientPublicKey = body.clientPublicKey ? String(body.clientPublicKey) : null;
        if (pairing.bridgePublicKey && !validP256PublicKey(clientPublicKey)) {
          return json(res, 400, errorBody("e2ee-public-key-invalid", "缺少或无效的手机 E2EE 公钥"));
        }
        const capacity = store.sessionCapacity(pairing.deviceId);
        if (capacity === "device") {
          return json(res, 429, errorBody("device-session-capacity", "该电脑已配对的手机会话过多，请先取消旧配对"));
        }
        if (capacity === "global") {
          return json(res, 503, errorBody("session-capacity", "Relay 会话容量已满，请稍后重试"));
        }
        // 只有全部校验通过才消费一次性码；客户端漏字段后应能修正并重试。
        const session = store.addSession(pairing.deviceId, {
          bridgePublicKey: pairing.bridgePublicKey,
          clientPublicKey
        });
        if (!session) return json(res, 503, errorBody("session-capacity", "Relay 会话容量已满，请稍后重试"));
        store.consumePairing(pairing.code);
        // 兑换已经成功，立即让对应 Bridge 撤下旧二维码并申请下一张。
        // 通知属于展示/后续配对优化，失败不能回滚已创建的设备会话。
        try {
          await onPairingConsumed?.({ deviceId: pairing.deviceId, code: pairing.code });
        } catch {
          // Bridge 可能恰好离线；它重连后仍会自动申请新的配对码。
        }
        return json(res, 200, {
          token: session.token,
          deviceId: session.deviceId,
          device: store.detail(session.deviceId),
          expiresAt: new Date(session.expiresAt).toISOString(),
          ...(session.bridgePublicKey ? { e2ee: { version: 1, bridgePublicKey: session.bridgePublicKey } } : {})
        });
      }

      if (req.method === "GET" && url.pathname === "/api/session") {
        const session = store.sessionByToken(bearerToken(req));
        if (!session) return json(res, 401, errorBody("unauthorized", "token 未知或已过期"));
        return json(res, 200, {
          deviceId: session.deviceId,
          device: store.detail(session.deviceId),
          expiresAt: new Date(session.expiresAt).toISOString(),
          ...(session.bridgePublicKey ? { e2ee: { version: 1, bridgePublicKey: session.bridgePublicKey } } : {})
        });
      }

      if (req.method === "POST" && url.pathname === "/api/session/refresh") {
        const session = store.renewSession(bearerToken(req));
        if (!session) return json(res, 401, errorBody("unauthorized", "token 未知或已过期"));
        return json(res, 200, {
          deviceId: session.deviceId,
          expiresAt: new Date(session.expiresAt).toISOString()
        });
      }

      if (req.method === "DELETE" && url.pathname === "/api/session") {
        const session = store.revokeSession(bearerToken(req));
        if (!session) return json(res, 401, errorBody("unauthorized", "token 未知或已过期"));
        // 注销后必须断开该 token 建立的 WebSocket，否则旧连接还能继续收事件。
        onSessionRevoked?.(session);
        return json(res, 200, { revoked: true });
      }

      if (req.method === "POST" && url.pathname === "/api/push") {
        const token = bearerToken(req);
        if (!store.sessionByToken(token)) return unauthorized(res, "token 未知或已过期");
        const body = await readJson(req);
        const platform = String(body.platform || "").toLowerCase();
        const pushToken = String(body.token || "").trim();
        if (!["apns", "fcm"].includes(platform) || !pushToken || pushToken.length > 4096) {
          return json(res, 400, errorBody("push-registration-invalid", "push platform/token 无效"));
        }
        store.setPushRegistration(token, { platform, token: pushToken, updatedAt: Date.now() });
        return json(res, 200, { registered: true });
      }

      if (req.method === "DELETE" && url.pathname === "/api/push") {
        const token = bearerToken(req);
        if (!store.sessionByToken(token)) return unauthorized(res, "token 未知或已过期");
        store.setPushRegistration(token, null);
        return json(res, 200, { registered: false });
      }

      return json(res, 404, errorBody("not-found", "接口不存在"));
    } catch (error) {
      if (res.headersSent) return res.end();
      const status = Number(error?.statusCode) || 500;
      if (status >= 500) config.logger?.error?.("relay http 处理失败:", error);
      return json(res, status, errorBody(error?.code || "internal", status >= 500 ? "内部错误" : error?.message || "请求失败"));
    }
  };
}
