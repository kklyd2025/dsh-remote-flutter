import { desktopServices } from "./desktop-services.mjs";
import { localRequest, qrShape } from "./local-status.mjs";
import Schema from "@deepseek-ai/schemastery";
import { resolveHostConfig, startHost, updateHostConfigFile, validateHostRelayEndpoints } from "./host.mjs";

const instances = new Set();
const STATUS_ROUTE = "/dsh-remote/status.json";
const EDITABLE_FIELDS = ["relayUrl", "relayHttpUrl", "deviceName", "workspace", "command", "reconnectDelayMs", "statusPort"];

const readJsonBody = (request, maxBytes = 32 * 1024) => new Promise((resolve, reject) => {
  const chunks = [];
  let size = 0;
  request.on("data", (chunk) => {
    size += chunk.length;
    if (size > maxBytes) {
      reject(new Error("配置内容过大"));
      request.destroy();
      return;
    }
    chunks.push(chunk);
  });
  request.on("end", () => {
    if (size === 0) return resolve({});
    try { resolve(JSON.parse(Buffer.concat(chunks).toString("utf8"))); }
    catch { reject(new Error("配置格式无效")); }
  });
  request.on("error", reject);
});

const publicConfig = (config) => Object.fromEntries(EDITABLE_FIELDS.map((field) => [field, config[field] ?? ""]));

function validateEditableConfig(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("配置格式无效");
  const next = {};
  for (const field of EDITABLE_FIELDS) {
    if (!(field in value)) continue;
    next[field] = typeof value[field] === "string" ? value[field].trim() : value[field];
  }
  if (typeof value.lanEnabled === "boolean") next.lanEnabled = value.lanEnabled;
  if (next.relayUrl || next.relayHttpUrl) {
    const endpoints = validateHostRelayEndpoints(next.relayUrl, next.relayHttpUrl);
    next.relayUrl = endpoints.relayUrl;
    next.relayHttpUrl = endpoints.relayHttpUrl;
  }
  for (const [field, min, max] of [["reconnectDelayMs", 250, 30000], ["statusPort", 1024, 65535]]) {
    if (!(field in next)) continue;
    if (next[field] === "") continue;
    const number = Number(next[field]);
    if (!Number.isInteger(number) || number < min || number > max) throw new Error(`${field} 数值超出范围`);
    next[field] = number;
  }
  return next;
}

export const name = "dsh-remote-bridge";

// DSH 的 Plugins 页面从这个 Schema 生成配置表单，并在重载插件前完成校验。
// 局域网可直接扫码，中继地址可选。
export const Config = Schema.object({
  lanEnabled: Schema.boolean().description("允许同一局域网内的手机扫码加密直连"),
  lanPort: Schema.number().min(1024).max(65535).step(1).description("局域网加密直连端口，默认 49732"),
  relayUrl: Schema.string()
    .description("可选的中继 WSS 地址，局域网直连可留空，例如 wss://relay.example.com/ws"),
  relayHttpUrl: Schema.string()
    .description("可选的同主机 Relay HTTPS 根地址；留空时由 WebSocket 地址自动推导"),
  deviceName: Schema.string()
    .description("可选的配对别名。手机加密连接后自动显示系统主机名。"),
  workspace: Schema.string()
    .description("旧版连接的默认目录。配对手机自动同步 DSH 已登记的工作区，无需在此填写路径。"),
  command: Schema.string()
    .description("可选的 DSH ACP 启动命令；通常无需修改"),
  reconnectDelayMs: Schema.number()
    .min(250)
    .max(30000)
    .step(250)
    .description("Relay 断线后的基础重连间隔（毫秒）"),
  statusPort: Schema.number()
    .min(1024)
    .max(65535)
    .step(1)
    .default(49731)
    .description("仅绑定 127.0.0.1 的本机配对页端口"),
  deviceId: Schema.string()
    .description("可选的固定设备 ID；留空时首次运行自动生成并持久化"),
  bridgeToken: Schema.string()
    .role("secret")
    .description("仅供自托管兼容使用的 Bridge 凭据；托管模式会自动领取"),
});

// DSH Host 插件入口（apps/bridge 同时是一个 DSH bundle）。
//
// 桌面增强能力按调用读取，未安装对应服务时仍保留 ACP 路径。
export function apply(ctx, rowConfig = {}) {
  const logger = ctx?.logger;
  const log = (message) =>
    logger?.info ? logger.info(message) : process.stderr.write(`${message}\n`);
  // 这些字段由详情页持久化到 Bridge 自己的配置文件，避免依赖 DSH 未公开的行配置编辑接口。
  const baseConfig = { ...rowConfig, log };
  for (const field of EDITABLE_FIELDS) delete baseConfig[field];
  let config = resolveHostConfig(baseConfig);
  let host = startHost(config, desktopServices(ctx));
  instances.add(host);

  const restartWith = async (patch) => {
    updateHostConfigFile(config.configFile, patch);
    instances.delete(host);
    await host.stop();
    config = resolveHostConfig(baseConfig);
    host = startHost(config, desktopServices(ctx));
    instances.add(host);
  };

  // 插件详情页与 Host 同源读取状态，避免把一次性配对链接暴露给任意网页。
  if (typeof ctx?.inject === "function") {
    ctx.inject(["webServer"], (scoped) => {
      scoped.effect(() => scoped.webServer.register({
        kind: "exact",
        path: STATUS_ROUTE,
        handler: async (request, response) => {
          if (!localRequest(request)) { response.writeHead(403); return response.end(); }
          if (request.method === "POST") {
            try {
              const body = await readJsonBody(request);
              if (body.action === "configure") await restartWith(validateEditableConfig(body.config));
              else host.refreshPairing();
            } catch (error) {
              response.writeHead(400, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
              response.end(JSON.stringify({ ok: false, error: String(error?.message || error) }));
              return;
            }
          }
          else if (request.method !== "GET") {
            response.writeHead(405, {
              allow: "GET, POST",
              "content-type": "text/plain; charset=utf-8",
              "cache-control": "no-store",
            });
            response.end("Method not allowed");
            return;
          }
          response.writeHead(200, {
            "content-type": "application/json; charset=utf-8",
            "cache-control": "no-store",
            "x-content-type-options": "nosniff",
          });
          const status = host.status();
          const withQr = p => p?.uri ? {...p, qr: qrShape(p.uri)} : p;
          response.end(JSON.stringify({ ok: true, ...status, pairing:withQr(status.pairing),
            lan:status.lan.map(withQr),config: {...publicConfig(config),lanEnabled:config.lanEnabled} }));
        },
      }));
    });
  }

  const stop = async () => {
    instances.delete(host);
    await host.stop();
  };

  // cordis 的 effect 会在插件卸载/进程退出时调用清理函数；没有 effect 时退回 dispose 事件。
  if (typeof ctx?.effect === "function") {
    ctx.effect(() => stop);
  } else if (typeof ctx?.on === "function") {
    ctx.on("dispose", stop);
  }

  return host;
}

// 导出给 Plugin Manager 展示的运行状态查询（Host 侧无需 DSH 服务）。
export const status = () => {
  const hosts = [...instances];
  return hosts.length === 0
    ? { state: "stopped", instances: [] }
    : { state: "running", instances: hosts.map((host) => host.status()) };
};

// DSH/Cordis Loader 会优先解包 default；同时保留命名导出供测试和宿主状态查询。
export default apply;
