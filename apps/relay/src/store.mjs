import { createHash, randomBytes, timingSafeEqual } from "node:crypto";

/** 协议版本号，见 docs/PROTOCOL.md 第 1 节；不兼容变更必须提升。 */
export const PROTOCOL_VERSION = 1;

/** 一次性配对码：10 位十六进制大写，便于手输。 */
const createPairingCode = () => randomBytes(5).toString("hex").toUpperCase();

/** 设备级 token：256 位随机，base64url 便于放进 URL 查询串。 */
const createAccessToken = () => randomBytes(32).toString("base64url");

/** Bearer 凭据只以不可逆摘要落盘；原文只在签发响应和当前进程内存中短暂存在。 */
const digestToken = (token) => createHash("sha256").update(String(token)).digest("base64url");

const digestEqual = (left, right) => {
  const a = Buffer.from(String(left || ""));
  const b = Buffer.from(String(right || ""));
  return a.length === b.length && a.length > 0 && timingSafeEqual(a, b);
};

/** 连接 id：只用于 relay 与 bridge 之间路由，不需要很长。 */
const createConnectionId = () => randomBytes(12).toString("base64url");

/**
 * Relay 的内存状态。所有带过期时间的条目都由 cleanup() 统一清理。
 *
 * - devices：见过的设备；在线时 socket 非空。设备离线后保留最后已知的名称与平台，
 *   这样 GET /api/session 和 ready 报文在电脑离线时仍能返回可读的设备信息。
 * - clients：已完成 hello 的客户端连接，记录它订阅过的 sessionId。
 * - pairings：一次性配对码（短 TTL）。
 * - sessions：设备级 token（长 TTL）。
 */
export function createStore({
  pairingTtlMs,
  sessionTtlMs,
  maxSessions = 100_000,
  maxSessionsPerDevice = 100,
  now = () => Date.now(),
  initialState = {},
  onChange = () => {}
}) {
  const devices = new Map();
  const clients = new Map();
  const pairings = new Map();
  const sessions = new Map();
  const bridgeCredentials = new Map();
  const revokedBridges = new Set(
    (Array.isArray(initialState.revokedBridges) ? initialState.revokedBridges : [])
      .filter(Boolean)
      .map(String)
  );

  for (const record of Array.isArray(initialState.devices) ? initialState.devices : []) {
    if (!record?.deviceId) continue;
    devices.set(String(record.deviceId), {
      deviceId: String(record.deviceId),
      name: String(record.name || record.deviceId),
      platform: String(record.platform || "unknown"),
      connectedAt: Number(record.connectedAt) || 0,
      socket: null
    });
  }
  for (const pairing of Array.isArray(initialState.pairings) ? initialState.pairings : []) {
    if (!pairing?.code || !pairing?.deviceId || Number(pairing.expiresAt) <= now()) continue;
    pairings.set(String(pairing.code), {
      code: String(pairing.code),
      deviceId: String(pairing.deviceId),
      bridgePublicKey: pairing.bridgePublicKey ? String(pairing.bridgePublicKey) : null,
      expiresAt: Number(pairing.expiresAt)
    });
  }
  for (const session of Array.isArray(initialState.sessions) ? initialState.sessions : []) {
    const tokenHash = session?.tokenHash
      ? String(session.tokenHash)
      : session?.token
        ? digestToken(session.token)
        : null;
    if (!tokenHash || !session?.deviceId || Number(session.expiresAt) <= now()) continue;
    sessions.set(tokenHash, {
      tokenHash,
      deviceId: String(session.deviceId),
      createdAt: Number(session.createdAt) || 0,
      bridgePublicKey: session.bridgePublicKey ? String(session.bridgePublicKey) : null,
      clientPublicKey: session.clientPublicKey ? String(session.clientPublicKey) : null,
      push: session.push && typeof session.push === "object" ? session.push : null,
      expiresAt: Number(session.expiresAt)
    });
  }
  for (const credential of Array.isArray(initialState.bridgeCredentials) ? initialState.bridgeCredentials : []) {
    const tokenHash = credential?.tokenHash
      ? String(credential.tokenHash)
      : credential?.token
        ? digestToken(credential.token)
        : null;
    if (!tokenHash || !credential?.deviceId) continue;
    bridgeCredentials.set(tokenHash, {
      tokenHash,
      deviceId: String(credential.deviceId),
      createdAt: Number(credential.createdAt) || 0,
      recoveryHash: credential.recoveryHash ? String(credential.recoveryHash) : null
    });
  }

  const changed = () => onChange(snapshot());

  /** 只序列化可恢复状态；socket、客户端连接与订阅必须在重连后重新建立。 */
  function snapshot() {
    return {
      version: 1,
      devices: [...devices.values()].map(({ socket: _socket, ...record }) => record),
      pairings: [...pairings.values()],
      sessions: [...sessions.entries()].map(([key, { token: _token, ...record }]) => ({
        ...record,
        tokenHash: record.tokenHash || digestToken(key)
      })),
      bridgeCredentials: [...bridgeCredentials.entries()].map(([key, { token: _token, recovered: _recovered, ...record }]) => ({
        ...record,
        tokenHash: record.tokenHash || digestToken(key)
      })),
      revokedBridges: [...revokedBridges]
    };
  }

  /** 协议里的 device 对象统一形状：deviceId/name/platform/connectedAt。 */
  const detail = (deviceId) => {
    const record = devices.get(deviceId);
    return {
      deviceId,
      name: record?.name || deviceId,
      platform: record?.platform || "unknown",
      connectedAt: record?.connectedAt || 0
    };
  };

  /** bridge 完成 hello 时登记设备；同一 deviceId 重复连接返回旧记录供调用方关闭。 */
  const registerDevice = ({ deviceId, name, platform, socket }) => {
    const previous = devices.get(deviceId) || null;
    const record = {
      deviceId,
      name: String(name || previous?.name || deviceId),
      platform: String(platform || previous?.platform || "unknown"),
      connectedAt: now(),
      socket
    };
    devices.set(deviceId, record);
    changed();
    return { record, previous };
  };

  /** 只有当前在线的那个 socket 断开时才置空，避免被替换的旧连接把新连接踢下线。 */
  const detachDevice = (deviceId, socket) => {
    const record = devices.get(deviceId);
    if (!record || record.socket !== socket) return null;
    record.socket = null;
    changed();
    return record;
  };

  const onlineDevice = (deviceId) => {
    const record = devices.get(deviceId);
    return record?.socket ? record : null;
  };

  const isOnline = (deviceId) => Boolean(onlineDevice(deviceId));

  const enrollBridge = (deviceId, { recoverySecret } = {}) => {
    if (revokedBridges.has(deviceId)) return null;
    const existing = [...bridgeCredentials.entries()].find(([, record]) => record.deviceId === deviceId);
    const recoveryHash = recoverySecret ? digestToken(recoverySecret) : null;
    if (existing) {
      const [oldKey, oldCredential] = existing;
      if (!oldCredential.recoveryHash || !digestEqual(oldCredential.recoveryHash, recoveryHash)) return null;
      bridgeCredentials.delete(oldKey);
      const credential = {
        token: createAccessToken(),
        deviceId,
        createdAt: oldCredential.createdAt,
        recoveryHash: oldCredential.recoveryHash,
        recoveredAt: now(),
        recovered: true
      };
      bridgeCredentials.set(credential.token, credential);
      changed();
      return credential;
    }
    const credential = { token: createAccessToken(), deviceId, createdAt: now(), recoveryHash };
    bridgeCredentials.set(credential.token, credential);
    changed();
    return credential;
  };

  const bridgeByToken = (rawToken) => {
    const token = String(rawToken || "");
    if (!token) return null;
    return bridgeCredentials.get(token) || bridgeCredentials.get(digestToken(token)) || null;
  };

  const bridgeEnrollments = () => [...bridgeCredentials.values()].map(({
    token: _token,
    tokenHash: _tokenHash,
    recoveryHash: _recoveryHash,
    recovered: _recovered,
    ...record
  }) => record);

  const revokeBridge = (deviceId) => {
    let revoked = false;
    for (const [token, credential] of bridgeCredentials) {
      if (credential.deviceId !== deviceId) continue;
      bridgeCredentials.delete(token);
      revoked = true;
    }
    const sessionTokens = [];
    for (const [token, session] of sessions) {
      if (session.deviceId !== deviceId) continue;
      sessions.delete(token);
      sessionTokens.push(token);
    }
    if (revoked) revokedBridges.add(deviceId);
    if (revoked || sessionTokens.length) changed();
    return revoked ? { deviceId, sessionTokens } : null;
  };

  const restoreBridgeEnrollment = (deviceId) => {
    const restored = revokedBridges.delete(deviceId);
    if (restored) changed();
    return restored;
  };

  const onlineDevices = () => [...devices.values()].filter((record) => record.socket).map((record) => detail(record.deviceId));

  const addPairing = (deviceId, { bridgePublicKey } = {}) => {
    const pairing = { code: createPairingCode(), deviceId, bridgePublicKey: bridgePublicKey || null, expiresAt: now() + pairingTtlMs };
    pairings.set(pairing.code, pairing);
    changed();
    return pairing;
  };

  /** 只读查找：设备离线时配对码仍然有效，用户重连后还能继续用。 */
  const findPairing = (rawCode) => {
    const key = String(rawCode || "").trim().toUpperCase();
    if (!key) return null;
    const pairing = pairings.get(key);
    if (!pairing) return null;
    if (pairing.expiresAt <= now()) {
      pairings.delete(key);
      changed();
      return null;
    }
    return pairing;
  };

  const consumePairing = (rawCode) => {
    const key = String(rawCode || "").trim().toUpperCase();
    if (!key) return null;
    const pairing = pairings.get(key) || null;
    pairings.delete(key);
    if (pairing) changed();
    return pairing;
  };

  const sessionCapacity = (deviceId) => {
    if (sessions.size >= maxSessions) return "global";
    let deviceSessions = 0;
    for (const session of sessions.values()) {
      if (session.deviceId === deviceId) deviceSessions += 1;
    }
    return deviceSessions >= maxSessionsPerDevice ? "device" : null;
  };

  const addSession = (deviceId, { bridgePublicKey, clientPublicKey } = {}) => {
    if (sessionCapacity(deviceId)) return null;
    const session = {
      token: createAccessToken(),
      deviceId,
      createdAt: now(),
      bridgePublicKey: bridgePublicKey || null,
      clientPublicKey: clientPublicKey || null,
      expiresAt: now() + sessionTtlMs
    };
    sessions.set(session.token, session);
    changed();
    return session;
  };

  /** 过期 token 视为不存在，并顺手删除。 */
  const findSession = (rawToken) => {
    const token = String(rawToken || "");
    if (!token) return null;
    const direct = sessions.get(token);
    if (direct) return { key: token, session: direct };
    const tokenHash = digestToken(token);
    const persisted = sessions.get(tokenHash);
    return persisted ? { key: tokenHash, session: persisted } : null;
  };

  const sessionByToken = (rawToken) => {
    const found = findSession(rawToken);
    const session = found?.session;
    if (!session) return null;
    if (session.expiresAt <= now()) {
      sessions.delete(found.key);
      changed();
      return null;
    }
    return session;
  };

  const revokeSession = (rawToken) => {
    const token = String(rawToken || "");
    const session = sessionByToken(token);
    if (session) {
      const found = findSession(token);
      if (found) sessions.delete(found.key);
      changed();
    }
    return session ? { ...session, token } : null;
  };

  const renewSession = (rawToken) => {
    const session = sessionByToken(rawToken);
    if (!session) return null;
    session.expiresAt = now() + sessionTtlMs;
    changed();
    return session;
  };

  const addClient = ({ socket, deviceId, token, ip }) => {
    const record = { id: createConnectionId(), socket, deviceId, token, ip, subscriptions: new Set() };
    clients.set(record.id, record);
    return record;
  };

  const client = (id) => clients.get(id) || null;

  const removeClient = (id) => clients.delete(id);

  const clientsOfDevice = (deviceId) => [...clients.values()].filter((record) => record.deviceId === deviceId);

  const clientsOfToken = (token) => [...clients.values()].filter((record) => record.token === token);

  const clientsOfSessionKey = (key) => [...clients.values()].filter(
    (record) => record.token === key || digestToken(record.token) === key
  );

  const sessionsOfDevice = (deviceId) => [...sessions.values()].filter((record) => record.deviceId === deviceId);

  const setPushRegistration = (rawToken, registration) => {
    const session = sessionByToken(rawToken);
    if (!session) return null;
    session.push = registration;
    changed();
    return session;
  };

  // provider 永久拒绝旧 token 时只清理当时发送的那条注册；若期间已刷新为新 token，
  // 对象引用会不同，旧请求的迟到失败不能误删新注册。
  const clearPushRegistration = (session, registration) => {
    if (!session || !registration || session.push !== registration) return false;
    if (![...sessions.values()].includes(session)) return false;
    session.push = null;
    changed();
    return true;
  };

  const clientCount = () => clients.size;

  /**
   * 清理过期条目。
   * 返回因 token 过期而需要断开的客户端连接，由 WebSocket 层负责关闭（store 不碰 socket 生命周期）。
   */
  const cleanup = () => {
    const at = now();
    let dirty = false;
    for (const [key, pairing] of pairings) {
      if (pairing.expiresAt > at) continue;
      pairings.delete(key);
      dirty = true;
    }
    const expiredClients = [];
    for (const [key, session] of sessions) {
      if (session.expiresAt > at) continue;
      sessions.delete(key);
      dirty = true;
      for (const record of clientsOfSessionKey(key)) expiredClients.push(record);
    }
    if (dirty) changed();
    return { expiredClients };
  };

  return {
    devices,
    clients,
    pairings,
    sessions,
    bridgeCredentials,
    revokedBridges,
    detail,
    registerDevice,
    detachDevice,
    onlineDevice,
    isOnline,
    enrollBridge,
    bridgeByToken,
    bridgeEnrollments,
    revokeBridge,
    restoreBridgeEnrollment,
    onlineDevices,
    addPairing,
    findPairing,
    consumePairing,
    addSession,
    sessionCapacity,
    sessionByToken,
    revokeSession,
    renewSession,
    addClient,
    client,
    removeClient,
    clientsOfDevice,
    clientsOfToken,
    sessionsOfDevice,
    setPushRegistration,
    clearPushRegistration,
    clientCount,
    cleanup,
    snapshot
  };
}
