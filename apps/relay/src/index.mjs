import { createServer } from "node:http";
import { mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createHttpHandler } from "./http.mjs";
import { createStore, PROTOCOL_VERSION } from "./store.mjs";
import { createWebSocketLayer } from "./ws.mjs";
import { createPushService } from "./push.mjs";
import { decodeStateKey, openRelayState, sealRelayState } from "./state-crypto.mjs";

export { PROTOCOL_VERSION, createStore };

/** 默认值集中在这里，环境变量与 options 都只是覆盖。 */
const DEFAULTS = {
  port: 8787,
  host: "0.0.0.0",
  adminToken: "change-me-before-production",
  bridgeToken: "change-me-before-production",
  pairingTtlMs: 300_000,
  sessionTtlMs: 2_592_000_000,
  heartbeatMs: 20_000,
  heartbeatMissLimit: 2,
  rateLimit: 60,
  rateWindowMs: 10_000,
  maxConnectionsPerIp: 20,
  maxEnrolledBridges: 10_000,
  maxSessions: 100_000,
  maxSessionsPerDevice: 100,
  enrollmentRateLimit: 20,
  enrollmentRateWindowMs: 60_000,
  pairingExchangeRateLimit: 30,
  pairingExchangeRateWindowMs: 60_000
};

const loadState = (file, logger, { required = false, stateKey = "" } = {}) => {
  if (!file) return {};
  try {
    const parsed = JSON.parse(readFileSync(file, "utf8"));
    if (parsed?.version === 2) {
      if (!stateKey) throw Object.assign(new Error("加密状态文件需要 RELAY_STATE_KEY"), { code: "relay-state-key-required" });
      return openRelayState(parsed, stateKey);
    }
    if (parsed?.version === 1) return parsed;
    throw Object.assign(new Error("不支持的状态文件版本"), { code: "relay-state-version" });
  } catch (error) {
    if (error?.code === "ENOENT") return {};
    if (["relay-state-key-required", "relay-state-key-invalid", "relay-state-decrypt-failed"].includes(error?.code)) throw error;
    if (required) {
      throw Object.assign(new Error(`Relay 状态文件读取失败，已拒绝以空状态启动: ${error?.message || error}`), {
        code: "relay-state-invalid",
        cause: error
      });
    }
    logger?.warn?.(`Relay 状态文件读取失败，将以空状态启动: ${error?.message || error}`);
    return {};
  }
};

const saveState = (file, state, logger, { stateKey = "" } = {}) => {
  if (!file) return true;
  const target = resolve(file);
  const temporary = `${target}.${process.pid}.tmp`;
  try {
    mkdirSync(dirname(target), { recursive: true });
    const payload = stateKey ? sealRelayState(state, stateKey) : state;
    writeFileSync(temporary, `${JSON.stringify(payload)}\n`, { encoding: "utf8", mode: 0o600 });
    renameSync(temporary, target);
    return true;
  } catch (error) {
    try {
      rmSync(temporary, { force: true });
    } catch {
      // 清理失败不覆盖原始持久化错误。
    }
    logger?.error?.(`Relay 状态文件写入失败: ${error?.message || error}`);
    return false;
  }
};

const numberFrom = (value, fallback) => {
  if (value === undefined || value === null || value === "") return fallback;
  const parsed = Number(value);
  return Number.isFinite(parsed) && parsed >= 0 ? parsed : fallback;
};

const positiveFrom = (value, fallback) => Math.max(1, numberFrom(value, fallback));

/** 布尔开关：1/true/yes/on 视为开启，其余（含缺省）为关闭。 */
const flagFrom = (value, fallback = false) => {
  if (value === undefined || value === null || value === "") return fallback;
  return ["1", "true", "yes", "on"].includes(String(value).trim().toLowerCase());
};

const silentLogger = { log() {}, warn() {}, error() {} };

const resolveConfig = (options) => {
  const env = process.env;
  return {
    port: numberFrom(options.port ?? env.PORT, DEFAULTS.port),
    host: options.host ?? env.RELAY_HOST ?? DEFAULTS.host,
    adminToken: String(options.adminToken ?? env.RELAY_ADMIN_TOKEN ?? DEFAULTS.adminToken),
    // 分离 Bridge 接入与 HTTP 管理权限。未配置时兼容旧部署，沿用 admin token。
    bridgeToken: String(options.bridgeToken ?? env.RELAY_BRIDGE_TOKEN ?? options.adminToken ?? env.RELAY_ADMIN_TOKEN ?? DEFAULTS.bridgeToken),
    pairingTtlMs: positiveFrom(options.pairingTtlMs ?? env.PAIRING_TTL_MS, DEFAULTS.pairingTtlMs),
    sessionTtlMs: positiveFrom(options.sessionTtlMs ?? env.SESSION_TTL_MS, DEFAULTS.sessionTtlMs),
    heartbeatMs: positiveFrom(options.heartbeatMs ?? env.RELAY_HEARTBEAT_MS, DEFAULTS.heartbeatMs),
    heartbeatMissLimit: positiveFrom(options.heartbeatMissLimit ?? env.RELAY_HEARTBEAT_MISS_LIMIT, DEFAULTS.heartbeatMissLimit),
    rateLimit: numberFrom(options.rateLimit ?? env.RELAY_RATE_LIMIT, DEFAULTS.rateLimit),
    rateWindowMs: positiveFrom(options.rateWindowMs ?? env.RELAY_RATE_WINDOW_MS, DEFAULTS.rateWindowMs),
    maxConnectionsPerIp: positiveFrom(options.maxConnectionsPerIp ?? env.RELAY_MAX_CONNECTIONS_PER_IP, DEFAULTS.maxConnectionsPerIp),
    maxEnrolledBridges: positiveFrom(options.maxEnrolledBridges ?? env.RELAY_MAX_ENROLLED_BRIDGES, DEFAULTS.maxEnrolledBridges),
    maxSessions: positiveFrom(options.maxSessions ?? env.RELAY_MAX_SESSIONS, DEFAULTS.maxSessions),
    maxSessionsPerDevice: positiveFrom(options.maxSessionsPerDevice ?? env.RELAY_MAX_SESSIONS_PER_DEVICE, DEFAULTS.maxSessionsPerDevice),
    allowBridgeEnrollment: options.allowBridgeEnrollment ?? flagFrom(env.RELAY_ALLOW_BRIDGE_ENROLLMENT, true),
    enrollmentRateLimit: positiveFrom(options.enrollmentRateLimit ?? env.RELAY_ENROLLMENT_RATE_LIMIT, DEFAULTS.enrollmentRateLimit),
    enrollmentRateWindowMs: positiveFrom(options.enrollmentRateWindowMs ?? env.RELAY_ENROLLMENT_RATE_WINDOW_MS, DEFAULTS.enrollmentRateWindowMs),
    pairingExchangeRateLimit: positiveFrom(options.pairingExchangeRateLimit ?? env.RELAY_PAIRING_RATE_LIMIT, DEFAULTS.pairingExchangeRateLimit),
    pairingExchangeRateWindowMs: positiveFrom(options.pairingExchangeRateWindowMs ?? env.RELAY_PAIRING_RATE_WINDOW_MS, DEFAULTS.pairingExchangeRateWindowMs),
    // 默认不信任代理头（直连时 remoteAddress 就是真实来源）；反向代理后必须显式打开。
    trustProxy: options.trustProxy ?? flagFrom(env.RELAY_TRUST_PROXY, false),
    requireSecureConfig: options.requireSecureConfig ?? flagFrom(env.RELAY_REQUIRE_SECURE_CONFIG, false),
    stateFile: options.stateFile === null ? null : String(options.stateFile ?? env.RELAY_STATE_FILE ?? "").trim() || null,
    stateKey: String(options.stateKey ?? env.RELAY_STATE_KEY ?? "").trim(),
    fcmProjectId: options.fcmProjectId ?? env.FCM_PROJECT_ID,
    fcmServiceAccountFile: options.fcmServiceAccountFile ?? env.FCM_SERVICE_ACCOUNT_FILE,
    fcmServiceAccountJson: options.fcmServiceAccountJson ?? env.FCM_SERVICE_ACCOUNT_JSON,
    apnsKey: options.apnsKey ?? env.APNS_KEY_FILE ?? env.APNS_PRIVATE_KEY,
    apnsKeyId: options.apnsKeyId ?? env.APNS_KEY_ID,
    apnsTeamId: options.apnsTeamId ?? env.APNS_TEAM_ID,
    apnsTopic: options.apnsTopic ?? env.APNS_TOPIC,
    apnsSandbox: options.apnsSandbox ?? flagFrom(env.APNS_SANDBOX, false),
    logger: options.logger ?? console
  };
};

const validateSecureConfig = (config) => {
  const reject = (message) => {
    throw Object.assign(new Error(`Relay 生产配置不安全：${message}`), { code: "relay-config-insecure" });
  };
  if (config.stateKey) {
    try { decodeStateKey(config.stateKey); }
    catch { reject("RELAY_STATE_KEY 必须是独立的 32 字节 base64url 随机密钥"); }
  }
  if (!config.requireSecureConfig) return;
  if (config.adminToken === DEFAULTS.adminToken || /^replace-with-/i.test(config.adminToken) || Buffer.byteLength(config.adminToken) < 32) {
    reject("RELAY_ADMIN_TOKEN 必须是至少 32 字节的非默认随机串");
  }
  if (config.bridgeToken) {
    if (Buffer.byteLength(config.bridgeToken) < 32) reject("RELAY_BRIDGE_TOKEN 启用时必须至少 32 字节");
    if (config.bridgeToken === config.adminToken) reject("管理密钥与共享 Bridge 密钥必须不同");
  }
  if (!config.stateFile) reject("RELAY_STATE_FILE 必须启用，避免重启后设备身份与吊销状态丢失");
  if (!config.stateKey) reject("RELAY_STATE_KEY 必须是独立的 32 字节 base64url 随机密钥");
};

/**
 * 创建 Relay 实例（不自动监听端口），方便单元测试直接调用。
 * `await relay.listen()` 之后 relay.address().port 才是真实端口（port=0 时为随机端口）。
 */
export function createRelay(options = {}) {
  const config = resolveConfig(options);
  validateSecureConfig(config);
  const startedAt = Date.now();
  const initialState = loadState(config.stateFile, config.logger, {
    required: config.requireSecureConfig,
    stateKey: config.stateKey,
  });
  const persistence = {
    mode: config.stateFile ? "persistent" : "memory",
    healthy: true,
    lastSuccessAt: null,
    lastErrorAt: null
  };
  const persistState = options.persistState ?? saveState;
  let store;
  const persist = (state) => {
    const saved = persistState(config.stateFile, state, config.logger, { stateKey: config.stateKey });
    persistence.healthy = saved;
    if (saved) persistence.lastSuccessAt = Date.now();
    else persistence.lastErrorAt = Date.now();
    return saved;
  };
  store = createStore({
    pairingTtlMs: config.pairingTtlMs,
    sessionTtlMs: config.sessionTtlMs,
    maxSessions: config.maxSessions,
    maxSessionsPerDevice: config.maxSessionsPerDevice,
    initialState,
    onChange: persist
  });
  if (!persist(store.snapshot()) && config.requireSecureConfig) {
    throw Object.assign(new Error("Relay 状态文件不可写，已拒绝启动"), { code: "relay-state-unwritable" });
  }
  const server = createServer();
  const push = options.pushService ?? createPushService(config);
  const sockets = createWebSocketLayer({ server, store, config, push });

  // 过期清理：HTTP 请求时顺带执行，另有定时器兜底（unref，不阻止进程退出）。
  const sweep = () => {
    const { expiredClients } = store.cleanup();
    for (const record of expiredClients) sockets.closeClientRecord(record, 1008, "session-expired");
    sockets.prune();
  };

  server.on(
    "request",
    createHttpHandler({
      store,
      config,
      startedAt,
      persistence,
      sweep,
      onSessionRevoked: (session) => sockets.closeTokenClients(session.token, 1008, "session-revoked"),
      onBridgeRevoked: (revoked) => sockets.closeDevice(revoked.deviceId, 1008, "bridge-revoked"),
      onBridgeRecovered: ({ deviceId }) => sockets.closeDevice(deviceId, 1012, "bridge-credential-rotated"),
      onPairingConsumed: ({ deviceId, code }) => sockets.notifyPairingConsumed(deviceId, code)
    })
  );

  const cleanupTimer = setInterval(sweep, 30_000);
  cleanupTimer.unref?.();

  const address = () => {
    const bound = server.address();
    if (!bound || typeof bound === "string") return { host: config.host, port: config.port };
    return { host: bound.address, port: bound.port };
  };

  const listen = (port = config.port, host = config.host) =>
    new Promise((resolve, reject) => {
      const onError = (error) => {
        server.off("listening", onListening);
        reject(error);
      };
      const onListening = () => {
        server.off("error", onError);
        resolve(relay);
      };
      server.once("error", onError);
      server.once("listening", onListening);
      server.listen(port, host);
    });

  let closing = null;
  const close = () => {
    if (closing) return closing;
    closing = (async () => {
      clearInterval(cleanupTimer);
      persist(store.snapshot());
      // 先关 WebSocket（1001），再关 HTTP server，避免客户端看到半关闭的连接。
      await sockets.closeAll(1001, "server-shutdown");
      await new Promise((resolve) => {
        if (!server.listening) return resolve();
        server.close(() => resolve());
        // 关掉 keep-alive 的空闲连接，否则 server.close 会一直等。
        server.closeAllConnections?.();
      });
    })();
    return closing;
  };

  const relay = { config, store, server, wss: sockets.wss, startedAt, persistence, listen, close, address };
  return relay;
}

/** 只有被直接执行（node src/index.mjs）时才监听端口；被 import 时保持安静。 */
const isMainModule = () => {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    // systemd/发行脚本通常通过 current 符号链接启动。两侧都比较真实路径，
    // 否则 Node 会把 import.meta.url 解析到 release 目录而误判为“仅被 import”。
    const entryUrl = pathToFileURL(realpathSync(entry)).href;
    const moduleUrl = pathToFileURL(realpathSync(fileURLToPath(import.meta.url))).href;
    // Windows 盘符大小写可能不一致，比较时忽略大小写。
    return process.platform === "win32" ? entryUrl.toLowerCase() === moduleUrl.toLowerCase() : entryUrl === moduleUrl;
  } catch {
    return false;
  }
};

if (isMainModule()) {
  const relay = createRelay();
  if (relay.config.adminToken === DEFAULTS.adminToken) {
    console.warn("警告：RELAY_ADMIN_TOKEN 使用默认值，生产环境必须改为至少 32 字节的随机串。");
  }
  const shutdown = () => {
    // 兜底：即使某个连接关不掉也强制退出，不要让进程挂住。
    const guard = setTimeout(() => process.exit(0), 3000);
    guard.unref?.();
    relay.close().then(
      () => process.exit(0),
      (error) => {
        console.error("Relay 关闭失败:", error?.message || error);
        process.exit(0);
      }
    );
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
  relay.listen().then(
    (instance) => console.log(`DSH Remote Relay listening on :${instance.address().port}`),
    (error) => {
      console.error("Relay 启动失败:", error?.message || error);
      process.exit(1);
    }
  );
}
