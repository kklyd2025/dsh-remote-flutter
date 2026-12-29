import { randomBytes, randomUUID } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { load, JSON_SCHEMA } from "js-yaml";
import { homedir, hostname, platform } from "node:os";
import { dirname, join } from "node:path";
import { WebSocket } from "ws";
import qrcode from "qrcode-terminal";
import { AcpClient } from "./acp-client.mjs";
import { Bridge } from "./bridge-server.mjs";
import { deriveSessionKey, loadOrCreateKeyPair, SecureChannel } from "./e2ee.mjs";
import { startLan } from "./lan-server.mjs";
import { startLocalStatusServer } from "./local-status.mjs";

// 连接与生命周期编排：独立进程入口（src/index.mjs）和 DSH Host 插件入口
// （src/host-plugin.mjs）共用这一份实现，避免两套代码分叉。

const DISTRIBUTION = (() => {
  try {
    return JSON.parse(readFileSync(new URL("../distribution.json", import.meta.url), "utf8"));
  } catch {
    return {};
  }
})();

// Never execute desktop loader expressions or import plugins, credentials or permission settings.
export function desktopProviderPatch(source) {
  const rows = load(source, { schema: JSON_SCHEMA });
  if (!Array.isArray(rows)) return null;
  const providers = Object.create(null);
  for (const row of rows) {
    if (row?.id !== "llm-pi-ai" || row.disabled || row.enabled === false) continue;
    for (const [id, provider] of Object.entries(row.config?.providers ?? {})) {
      if (!/^[\w.-]+$/.test(id) || ["__proto__", "constructor", "prototype"].includes(id)) continue;
      if (!provider || !/^[A-Za-z_][A-Za-z0-9_]*$/.test(provider.apiKeyEnv ?? "") ||
          !Array.isArray(provider.models) || typeof provider.api !== "string") continue;
      let url;
      try { url = new URL(provider.baseURL); } catch { continue; }
      if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) continue;
      const models = provider.models.filter(m => typeof m?.id === "string").map(m => {
        const model = { id: m.id };
        if (typeof m.name === "string") model.name = m.name;
        for (const key of ["contextWindow", "maxTokens"]) if (Number.isSafeInteger(m[key])) model[key] = m[key];
        if (typeof m.reasoning === "boolean") model.reasoning = m.reasoning;
        if (Array.isArray(m.input)) model.input = m.input.filter(v => ["text", "image"].includes(v));
        return model;
      });
      if (!models.length) continue;
      const entry = { apiKeyEnv: provider.apiKeyEnv, api: provider.api, baseURL: provider.baseURL, models };
      const session = provider.headers?.["x-opencode-session"];
      if (id === "opencode" && typeof session === "string") entry.headers = {"x-opencode-session": session};
      providers[id] = entry;
    }
  }
  return Object.keys(providers).length ? [{ id:"llm-pi-ai", name:"@deepseek-ai/dsh-llm-pi-ai", config:{ providers } }] : null;
}

class DesktopProfileAcp extends AcpClient {
  async spawnAndInitialize() {
    const baseArgs = this.args;
    let patch;
    try {
      const source = join(process.env.DSH_HOME || join(homedir(), ".dsh"), "profiles", "desktop", "cordis.patch.yml");
      const rows = desktopProviderPatch(readFileSync(source, "utf8"));
      if (rows) {
        const file = join(dirname(DEFAULTS.configFile), `acp-${randomUUID()}.yml`);
        writeFileSync(file, JSON.stringify(rows), { mode: 0o600, flag: "wx" });
        patch = file;
        this.args = [...baseArgs, "--patch", patch];
      }
    } catch (error) {
      if (error.code !== "ENOENT") process.stderr.write("[acp] 无法读取桌面模型配置，使用 ACP 默认配置\n");
    }
    try { return await super.spawnAndInitialize(); }
    finally {
      this.args = baseArgs;
      if (patch) try { unlinkSync(patch); } catch { /* best effort */ }
    }
  }
}

export function createHostAcp(config) {
  const Client = config.configFile === DEFAULTS.configFile ? DesktopProfileAcp : AcpClient;
  return new Client({ command: config.command, cwd: config.workspace });
}

const DEFAULTS = {
  // 发行配置可选。没有预置地址时直连仍可使用。
  relayUrl: String(DISTRIBUTION.relayUrl || ""),
  relayHttpUrl: String(DISTRIBUTION.relayHttpUrl || "") || undefined,
  bridgeToken: "",
  deviceId: undefined,
  deviceName: undefined,
  workspace: undefined,
  command: undefined,
  reconnectDelayMs: 1500,
  statusPort: 49731,
  maxRestartDelayMs: 30_000,
  configFile: join(homedir(), ".dsh-remote", "host.json"),
  identityFile: join(homedir(), ".dsh-remote", "identity.json"),
  e2eeFile: join(homedir(), ".dsh-remote", "e2ee.json"),
};

export const clientFrameAllowed = ({ secure = false, legacy = false } = {}, type) =>
  (type === "sealed" && secure) || (type === "command" && legacy);

export const currentPairingWasConsumed = (latestPairing, message) =>
  Boolean(latestPairing?.code && message?.type === "pairing.consumed" && String(message.code || "") === String(latestPairing.code));

export function createPairingUri({ relayHttp, relayWs, code, bridgePublicKey }) {
  const query = new URLSearchParams({
    relay: String(relayHttp || ""),
    ws: String(relayWs || ""),
    code: String(code || ""),
    key: String(bridgePublicKey || "")
  });
  return `dsh-remote://pair?${query}`;
}

/** Relay 故障时避免所有插件同步重试；成功握手后调用方会把 attempt 归零。 */
export function relayReconnectDelay(baseDelayMs, attempt, random = Math.random) {
  const base = Math.max(250, Number(baseDelayMs) || DEFAULTS.reconnectDelayMs);
  const exponent = Math.max(0, Math.min(8, Number(attempt) || 0));
  const ceiling = Math.min(30_000, base * (2 ** exponent));
  const jitter = 0.5 + Math.max(0, Math.min(1, Number(random()) || 0)) * 0.5;
  return Math.max(250, Math.round(ceiling * jitter));
}

const firstDefined = (...values) => values.find((value) => value !== undefined && value !== null && value !== "");

const httpUrlFromWebSocket = (value) => {
  const url = new URL(value);
  url.protocol = url.protocol === "wss:" ? "https:" : "http:";
  if (url.pathname === "/ws") url.pathname = "/";
  url.search = "";
  url.hash = "";
  return url.toString().replace(/\/$/, "");
};

const effectivePort = (url) => url.port ||
  (["https:", "wss:"].includes(url.protocol) ? "443" : "80");
const isLoopbackHost = (hostnameValue) =>
  ["localhost", "127.0.0.1", "[::1]", "::1"].includes(String(hostnameValue || "").toLowerCase());

/** 注册端点必须与 WebSocket 是同一可信 Relay；只给当前电脑回环调试保留明文。 */
export function validateHostRelayEndpoints(relayUrl, relayHttpUrl) {
  let ws;
  let http;
  try {
    ws = new URL(String(relayUrl || "").trim());
    http = new URL(String(relayHttpUrl || httpUrlFromWebSocket(ws.toString())).trim());
  } catch {
    throw new Error("Relay 地址必须是完整 URL");
  }
  if (ws.username || ws.password || http.username || http.password) {
    throw new Error("Relay 地址不能包含用户名或密码");
  }
  if (ws.pathname !== "/ws" || ws.search || ws.hash) {
    throw new Error("Relay WebSocket 地址必须使用 /ws 且不能包含查询参数");
  }
  if ((http.pathname && http.pathname !== "/") || http.search || http.hash) {
    throw new Error("Relay HTTPS 地址必须是站点根地址且不能包含查询参数");
  }
  const loopback = isLoopbackHost(ws.hostname) && isLoopbackHost(http.hostname);
  if (loopback) {
    if (ws.protocol !== "ws:" || http.protocol !== "http:") {
      if (ws.protocol !== "wss:" || http.protocol !== "https:") {
        throw new Error("本机 Relay 的 HTTP 与 WebSocket 加密方式必须匹配");
      }
    }
  } else if (ws.protocol !== "wss:" || http.protocol !== "https:") {
    throw new Error("公网 Relay 必须使用 HTTPS/WSS");
  }
  if (ws.hostname.toLowerCase() !== http.hostname.toLowerCase() || effectivePort(ws) !== effectivePort(http)) {
    throw new Error("Relay HTTPS 与 WebSocket 必须使用同一主机和端口");
  }
  return {
    relayUrl: ws.toString(),
    relayHttpUrl: http.toString().replace(/\/$/, "")
  };
}

const readConfigFile = (file) => {
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch {
    return {};
  }
};

export function updateHostConfigFile(file, patch) {
  const next = { ...readConfigFile(file), ...patch };
  mkdirSync(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify(next, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  renameSync(temporary, file);
  return next;
}

/**
 * 生成并持久化电脑身份。身份与主机名、工作区解耦，因此改名、升级插件或切换项目后
 * 手机端仍识别为同一台电脑。写入使用临时文件 + rename，避免异常退出留下半截 JSON。
 */
export function loadOrCreateDeviceIdentity(
  file = DEFAULTS.identityFile,
  createId = () => `dsh-${randomUUID()}`,
  createSecret = () => randomBytes(32).toString("base64url")
) {
  const saved = readConfigFile(file);
  const deviceId = typeof saved.deviceId === "string" && saved.deviceId.trim() ? saved.deviceId.trim() : createId();
  const enrollmentSecret = typeof saved.enrollmentSecret === "string" && saved.enrollmentSecret.length >= 32
    ? saved.enrollmentSecret
    : createSecret();
  if (saved.deviceId === deviceId && saved.enrollmentSecret === enrollmentSecret) return deviceId;
  mkdirSync(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify({ version: 1, deviceId, enrollmentSecret }, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  renameSync(temporary, file);
  return deviceId;
}

/**
 * 合并配置：默认值 < 配置文件 < 环境变量 < 显式传入（插件行 config 最高）。
 * @param {object} input - 插件行 config 或入口显式传入的值。
 * @param {NodeJS.ProcessEnv} env - 环境变量来源。
 */
export function resolveHostConfig(input = {}, env = process.env) {
  // 发行包默认使用编译时注入的托管 Relay；测试和源码自托管检查可显式关闭，
  // 避免仓库是否已经执行 distribution:configure 改变生命周期测试语义。
  const distributionDefaults = input._useDistribution === false
    ? { relayUrl: "", relayHttpUrl: undefined }
    : DEFAULTS;
  const configFile = input.configFile || env.DSH_REMOTE_CONFIG || DEFAULTS.configFile;
  const fromFile = readConfigFile(configFile);
  const pick = (...keys) => firstDefined(input[keys[0]], ...keys.slice(1).map((key) => env[key]), fromFile[keys.at(-1)]);
  const workspace = pick("workspace", "DSH_WORKSPACE", "workspace") || process.cwd();
  const identityFile = input.identityFile || env.DSH_REMOTE_IDENTITY_FILE || fromFile.identityFile || DEFAULTS.identityFile;
  let deviceId = pick("deviceId", "DSH_REMOTE_DEVICE_ID", "deviceId");
  let enrollmentSecret = pick("enrollmentSecret", "DSH_REMOTE_ENROLLMENT_SECRET", "enrollmentSecret");
  if (!deviceId) {
    try {
      deviceId = loadOrCreateDeviceIdentity(identityFile);
      enrollmentSecret ||= readConfigFile(identityFile).enrollmentSecret;
    } catch (error) {
      (typeof input.log === "function" ? input.log : () => {})(`[identity] 无法持久化设备身份：${error.message}`);
      deviceId = `${hostname()}-${platform()}`;
    }
  }
  enrollmentSecret ||= randomBytes(32).toString("base64url");
  const explicitBridgeToken = firstDefined(
    input.bridgeToken,
    env.RELAY_BRIDGE_TOKEN,
    input.adminToken,
    env.RELAY_ADMIN_TOKEN
  );
  const persistedBridgeToken = fromFile.bridgeToken || fromFile.adminToken || "";
  return {
    relayUrl: pick("relayUrl", "RELAY_URL", "relayUrl") || distributionDefaults.relayUrl,
    relayHttpUrl: pick("relayHttpUrl", "RELAY_HTTP_URL", "relayHttpUrl") || distributionDefaults.relayHttpUrl,
    // Bridge 只拿 WebSocket 接入凭据，不能再持有可创建配对码/枚举设备的 Relay 管理密钥。
    // adminToken/RELAY_ADMIN_TOKEN 仅作为旧配置兼容回退，后续版本可移除。
    bridgeToken: explicitBridgeToken || persistedBridgeToken || DEFAULTS.bridgeToken,
    // 只有插件自动写入 host.json 的设备凭据允许在 Relay 明确拒绝时清理并恢复。
    // 插件行配置或环境变量属于用户管理，绝不擅自覆盖。
    bridgeCredentialManaged: !explicitBridgeToken,
    deviceId,
    enrollmentSecret,
    deviceName: pick("deviceName", "DSH_REMOTE_DEVICE_NAME", "deviceName") || hostname(),
    workspace,
    configFile,
    identityFile,
    e2eeFile: input.e2eeFile || env.DSH_REMOTE_E2EE_FILE || fromFile.e2eeFile || DEFAULTS.e2eeFile,
    command: pick("command", "DSH_COMMAND", "command"),
    reconnectDelayMs: Number(pick("reconnectDelayMs", "DSH_REMOTE_RECONNECT_MS", "reconnectDelayMs")) || DEFAULTS.reconnectDelayMs,
    lanEnabled: !["0","false","off"].includes(String(pick("lanEnabled", "DSH_REMOTE_LAN", "lanEnabled") ?? true).toLowerCase()),
    lanPort: Number(pick("lanPort", "DSH_REMOTE_LAN_PORT", "lanPort")) || 49732,
    statusPort: Number(pick("statusPort", "DSH_REMOTE_STATUS_PORT", "statusPort")) || DEFAULTS.statusPort,
    maxRestartDelayMs: DEFAULTS.maxRestartDelayMs,
    log: typeof input.log === "function" ? input.log : (message) => process.stderr.write(`${message}\n`),
  };
}

/** 首次安装无需共享密钥：用高熵随机 deviceId 领取只绑定本机的长期 Bridge 凭据。 */
export async function ensureBridgeCredential(config, { fetchImpl = fetch } = {}) {
  if (!config.relayUrl) throw new Error("尚未配置默认托管 Relay 地址");
  const endpoints = validateHostRelayEndpoints(config.relayUrl, config.relayHttpUrl);
  if (config.bridgeToken) return config.bridgeToken;
  const relayHttp = endpoints.relayHttpUrl;
  const response = await fetchImpl(`${relayHttp}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      deviceId: config.deviceId,
      recoverySecret: config.enrollmentSecret,
      name: config.deviceName,
      platform: `${platform()} · ACP v1`
    })
  });
  let body = {};
  try { body = await response.json(); } catch { /* Relay 的结构化错误会在下面统一兜底。 */ }
  if (!response.ok || !body.token) {
    throw new Error(body?.error?.message || `Bridge 自动注册失败（HTTP ${response.status}）`);
  }
  config.bridgeToken = String(body.token);
  config.bridgeCredentialManaged = true;
  updateHostConfigFile(config.configFile, { bridgeToken: config.bridgeToken });
  config.log?.("[relay] 已为本机生成并保存独立接入凭据");
  return config.bridgeToken;
}

/** Relay 明确拒绝自动管理的旧凭据后，允许下次重连使用持久恢复密钥重新注册。 */
export function clearRejectedBridgeCredential(config, statusCode) {
  if (![401, 403].includes(Number(statusCode)) ||
      config.bridgeCredentialManaged !== true ||
      !config.bridgeToken) {
    return false;
  }
  config.bridgeToken = "";
  try {
    updateHostConfigFile(config.configFile, { bridgeToken: "" });
  } catch (error) {
    config.log?.(`[relay] 无法清理失效的本机凭据：${error.message}`);
  }
  config.log?.("[relay] 本机接入凭据已失效，将使用持久恢复密钥重新注册");
  return true;
}

/**
 * 启动一套电脑端连接：ACP 子进程 + 协议层 + Relay WebSocket（含断线重连与 ACP 自动重启）。
 * @param {ReturnType<typeof resolveHostConfig>} config
 * @returns {{ bridge: Bridge, acp: AcpClient, stop: () => Promise<void>, status: () => object, refreshPairing: () => object }}
 */
export function startHost(config, desktop) {
  const log = config.log;
  let relay, lan;
  let restartTimer;
  let reconnectTimer;
  let pairingTimer;
  let restartDelayMs = 1000;
  let reconnectAttempt = 0;
  let stopped = false;
  let latestPairing = null;
  const keyPair = loadOrCreateKeyPair(config.e2eeFile);
  const secureClients = new Map();
  const legacyClients = new Set();

  const rawSend = (message) => {
    if (relay?.readyState === WebSocket.OPEN) relay.send(JSON.stringify(message));
  };

  const send = (message) => {
    if (String(message.clientId).startsWith("lan:")) return lan?.send(message);
    const channel = message.clientId && secureClients.get(message.clientId);
    if (!channel) return rawSend(message);
    rawSend({ type: "sealed", clientId: message.clientId, envelope: channel.outbound.seal(message) });
  };

  const acp = createHostAcp(config);
  const bridge = new Bridge({
    desktop,
    isSecure: id => secureClients.has(id) || !!lan?.isSecure(id),
    acp,
    send,
    workspace: config.workspace,
    deviceId: config.deviceId,
    name: config.deviceName,
    onStatus: (status) => {
      if (status?.acp === "failed") scheduleRestart();
    },
    push: (payload) => rawSend({ type: "push", payload }),
  });

  // ACP 退出后按指数退避自动拉起，避免电脑端静默挂死。
  function scheduleRestart() {
    if (stopped || restartTimer) return;
    restartTimer = setTimeout(async () => {
      restartTimer = undefined;
      if (stopped) return;
      try {
        await acp.start();
        restartDelayMs = 1000;
        log(`[acp] 已重启`);
      } catch (error) {
        restartDelayMs = Math.min(restartDelayMs * 2, config.maxRestartDelayMs);
        log(`[acp] 重启失败：${error.message}`);
        scheduleRestart();
      }
    }, restartDelayMs);
    restartTimer.unref?.();
  }

  const reply = (message, result, error) =>
    send({ type: "response", clientId: message.clientId, requestId: message.requestId, result, error });

  const requestPairing = () => {
    if (stopped || relay?.readyState !== WebSocket.OPEN) return;
    rawSend({ type: "pairing.create", requestId: randomUUID(), bridgePublicKey: keyPair.publicKey });
  };

  async function connect() {
    if (stopped) return;
    try {
      await ensureBridgeCredential(config);
    } catch (error) {
      log(`[relay] ${error.message}`);
      return scheduleReconnect();
    }
    let url;
    try {
      url = new URL(config.relayUrl);
    } catch (error) {
      log(`[relay] 地址无效：${config.relayUrl}（${error.message}）`);
      return scheduleReconnect();
    }
    url.searchParams.set("role", "bridge");
    url.searchParams.delete("token");
    relay = new WebSocket(url, {
      headers: { authorization: `Bearer ${config.bridgeToken}` }
    });
    relay.on("unexpected-response", (request, response) => {
      const rejected = clearRejectedBridgeCredential(config, response.statusCode);
      if (!rejected) {
        log(`[relay] WebSocket 接入被拒绝（HTTP ${response.statusCode || "unknown"}）`);
      }
      try { request.abort(); } catch {}
      try { response.resume(); } catch {}
      scheduleReconnect();
    });
    relay.on("open", () => {
      log(`[relay] 已连接 ${config.relayUrl}`);
      send({ type: "hello", deviceId: config.deviceId, name: config.deviceName, platform: `${platform()} · ACP v1`, protocol: 1 });
    });
    relay.on("message", async (raw) => {
      let message;
      try {
        message = JSON.parse(raw.toString());
      } catch {
        return;
      }
      // Reserved for local sockets. A relay must never address a direct client.
      if (String(message?.clientId).startsWith("lan:")) return;
      // Relay 心跳：必须原样回 pong，否则约 40 秒后连接被关闭。
      if (message.type === "ping") return rawSend({ type: "pong", at: message.at });
      if (message.type === "pong") return;
      if (message.type === "ready" && message.role === "bridge") {
        reconnectAttempt = 0;
        requestPairing();
        return;
      }
      if (message.type === "pairing.created") {
        const relayHttp = config.relayHttpUrl || httpUrlFromWebSocket(config.relayUrl);
        latestPairing = {
          code: message.code,
          expiresAt: message.expiresAt,
          uri: createPairingUri({
            relayHttp,
            relayWs: config.relayUrl,
            code: message.code,
            // 只能使用 Bridge 本机持久身份，不能信任 Relay 回显的公钥。
            bridgePublicKey: keyPair.publicKey
          })
        };
        log(`[pairing] 配对码 ${message.code}（${message.expiresAt} 前有效）`);
        qrcode.generate(latestPairing.uri, { small: true }, (image) => log(`[pairing] 手机扫码配对：\n${image}`));
        clearTimeout(pairingTimer);
        const refreshIn = Math.max(10_000, Date.parse(message.expiresAt) - Date.now() - 60_000);
        pairingTimer = setTimeout(requestPairing, refreshIn);
        pairingTimer.unref?.();
        return;
      }
      if (message.type === "pairing.consumed") {
        // 只接受当前二维码的消费通知；迟到的旧通知不能撤下刚生成的新码。
        if (!currentPairingWasConsumed(latestPairing, message)) return;
        latestPairing = null;
        clearTimeout(pairingTimer);
        pairingTimer = undefined;
        requestPairing();
        return;
      }
      if (message.type === "client.opened") {
        legacyClients.delete(message.clientId);
        secureClients.delete(message.clientId);
        if (!message.clientPublicKey || message.e2eeVersion !== 1) {
          legacyClients.add(message.clientId);
          return;
        }
        try {
          const master = deriveSessionKey(keyPair.privateKey, message.clientPublicKey, `dsh-remote/e2ee/v1:${message.clientId}`);
          secureClients.set(message.clientId, {
            inbound: new SecureChannel(master, { context: `${message.clientId}/client-to-bridge` }),
            outbound: new SecureChannel(master, { context: `${message.clientId}/bridge-to-client` })
          });
        } catch (error) {
          log(`[e2ee] 无法建立 ${message.clientId}：${error.message}`);
        }
        return;
      }
      if (message.type === "client.closed") {
        secureClients.delete(message.clientId);
        legacyClients.delete(message.clientId);
        return bridge.pruneClient(message.clientId);
      }
      if (message.type === "sealed") {
        if (!clientFrameAllowed({ secure: secureClients.has(message.clientId) }, "sealed")) {
          return log(`[e2ee] 丢弃未建立通道的密文：${message.clientId}`);
        }
        const channel = secureClients.get(message.clientId);
        try {
          message = { ...channel.inbound.open(message.envelope), clientId: message.clientId };
        } catch (error) {
          return log(`[e2ee] 丢弃认证失败的密文：${error.message}`);
        }
        // 外层 sealed 帧已由该 clientId 的独立密钥认证；解出的内层 command
        // 不能再按外层明文帧类型校验，否则正常 E2EE 命令会被误判为
        // e2ee-required。这里只接受解密后的业务命令，其他内层类型忽略。
        if (message.type !== "command") return;
      } else if (message.type === "command") {
        // 明文只能来自 Relay 明确标记的旧配对（legacyClients）；新配对
        // 绝不接受明文降级，未知 clientId 也必须失败关闭。
        const clientId = message.clientId;
        if (!clientFrameAllowed({
          secure: secureClients.has(clientId),
          legacy: legacyClients.has(clientId)
        }, "command")) {
          if (secureClients.has(clientId)) {
            return reply(message, undefined, { code: "e2ee-required", message: "此配对只接受端到端加密报文" });
          }
          return log(`[e2ee] 丢弃未登记客户端的明文命令：${clientId}`);
        }
      } else {
        return;
      }
      const channel = secureClients.get(message.clientId);
      const stillConnected = () => channel ? secureClients.get(message.clientId) === channel : legacyClients.has(message.clientId);
      try {
        const result = await bridge.execute(message);
        if (stillConnected()) reply(message, result);
      } catch (error) {
        if (!stillConnected()) return;
        reply(message, undefined, { code: error.code || "bridge-error", message: error.message, details: error.data });
      }
    });
    relay.on("close", (code, reason) => {
      for (const id of [...secureClients.keys(), ...legacyClients]) bridge.pruneClient(id);
      secureClients.clear();
      legacyClients.clear();
      if (stopped) return;
      if (code === 1000 && reason?.toString() === "replaced-by-new-connection" && config.onReplaced) {
        config.onReplaced();
        return;
      }
      scheduleReconnect();
    });
    relay.on("error", (error) => log(`[relay] ${error.message}`));
  }

  function scheduleReconnect() {
    if (stopped || reconnectTimer) return;
    const delayMs = relayReconnectDelay(config.reconnectDelayMs, reconnectAttempt++);
    log(`[relay] 连接不可用，${delayMs} ms 后重连`);
    reconnectTimer = setTimeout(() => {
      reconnectTimer = undefined;
      connect();
    }, delayMs);
    reconnectTimer.unref?.();
  }

  if (config.lanEnabled) lan = startLan({config, keyPair, bridge});
  const snapshot = () => ({
    deviceId: config.deviceId,
    deviceName: config.deviceName,
    workspace: config.workspace,
    relayUrl: config.relayUrl,
    statusUrl: localStatus?.url || null,
    lan: lan?.snapshot() || [],
    lanEnabled: !!lan,
    state: stopped ? "stopped" : config.relayUrl || lan ? "running" : "needs_configuration",
    relay: relay?.readyState === WebSocket.OPEN ? "connected" : "disconnected",
    acp: acp.running ? "ready" : config.relayUrl ? "starting" : "stopped",
    pairing: latestPairing,
  });
  const localStatus = startLocalStatusServer({ port: config.statusPort, snapshot, log });

  if (config.relayUrl) {
    acp.start()
      .then(() => log(`[acp] 已就绪 ${config.command || "npx @deepseek-ai/dsh"}`))
      .catch((error) => {
        log(`[acp] 首次启动失败：${error.message}`);
        scheduleRestart();
      })
      .finally(connect);
  } else if (lan) {
    log("[lan] 已启用局域网直连，未配置中继。");
  } else {
    log("[relay] 尚未注入托管 Relay 地址；插件处于 needs_configuration，不会启动 ACP 或循环重试");
  }

  return {
    bridge,
    acp,
    status: snapshot,
    refreshPairing: () => {
      lan?.rotate();
      latestPairing = null;
      clearTimeout(pairingTimer);
      pairingTimer = undefined;
      requestPairing();
      return snapshot();
    },
    stop: async () => {
      stopped = true;
      clearTimeout(restartTimer);
      clearTimeout(reconnectTimer);
      clearTimeout(pairingTimer);
      restartTimer = undefined;
      reconnectTimer = undefined;
      pairingTimer = undefined;
      try {
        relay?.close();
      } catch {
        // 已关闭时忽略
      }
      await localStatus.close();
      await lan?.close();
      await bridge.close();
      await acp.close();
    },
  };
}
