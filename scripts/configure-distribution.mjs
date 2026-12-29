import { mkdir, rename, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const MOBILE_DEFINE_KEYS = [
  "DSH_FIREBASE_API_KEY",
  "DSH_FIREBASE_PROJECT_ID",
  "DSH_FIREBASE_SENDER_ID",
  "DSH_FIREBASE_ANDROID_APP_ID",
  "DSH_FIREBASE_IOS_APP_ID",
  "DSH_IOS_BUNDLE_ID",
  "DSH_IOS_PUSH_PROVIDER",
];

const effectivePort = (url) => url.port || (url.protocol === "https:" || url.protocol === "wss:" ? "443" : "");

export function validateDistributionEndpoints(relayHttpUrl, relayUrl) {
  let http;
  let ws;
  try {
    http = new URL(String(relayHttpUrl || "").trim());
    ws = new URL(String(relayUrl || "").trim());
  } catch {
    throw new Error("DSH_RELAY_HTTP_URL 与 DSH_RELAY_WS_URL 必须是完整 URL");
  }
  if (http.protocol !== "https:" || ws.protocol !== "wss:") {
    throw new Error("发行版托管 Relay 必须使用 HTTPS/WSS");
  }
  if (http.username || http.password || ws.username || ws.password) {
    throw new Error("Relay URL 不能包含用户名或密码");
  }
  if (http.hostname.toLowerCase() !== ws.hostname.toLowerCase() || effectivePort(http) !== effectivePort(ws)) {
    throw new Error("HTTP 与 WebSocket 必须指向同一 Relay 主机和端口");
  }
  if ((http.pathname && http.pathname !== "/") || http.search || http.hash) {
    throw new Error("Relay HTTPS 地址必须是站点根地址且不能包含查询参数");
  }
  if (ws.pathname !== "/ws" || ws.search || ws.hash) {
    throw new Error("Relay WebSocket 地址路径必须是 /ws 且不能包含查询参数");
  }
  return {
    relayHttpUrl: http.toString().replace(/\/$/, ""),
    relayUrl: ws.toString(),
  };
}

const atomicJson = async (file, value) => {
  await mkdir(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  await writeFile(temporary, `${JSON.stringify(value, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  await rename(temporary, file);
};

export async function configureDistribution(env = process.env, root = resolve(dirname(fileURLToPath(import.meta.url)), "..")) {
  const endpoints = validateDistributionEndpoints(env.DSH_RELAY_HTTP_URL, env.DSH_RELAY_WS_URL);
  const mobileDefines = {
    DSH_RELAY_HTTP_URL: endpoints.relayHttpUrl,
    DSH_RELAY_WS_URL: endpoints.relayUrl,
  };
  for (const key of MOBILE_DEFINE_KEYS) {
    const value = String(env[key] || "").trim();
    if (!value) continue;
    if (key === "DSH_IOS_PUSH_PROVIDER") {
      const provider = value.toLowerCase();
      if (!["apns", "fcm"].includes(provider)) {
        throw new Error("DSH_IOS_PUSH_PROVIDER 只能是 apns 或 fcm");
      }
      mobileDefines[key] = provider;
      continue;
    }
    mobileDefines[key] = value;
  }
  await atomicJson(resolve(root, "apps/bridge/distribution.json"), endpoints);
  await atomicJson(resolve(root, ".release/mobile-defines.json"), mobileDefines);
  return endpoints;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const endpoints = await configureDistribution();
    process.stdout.write(`发行配置已写入 Bridge 与移动端：${endpoints.relayHttpUrl}\n`);
  } catch (error) {
    process.stderr.write(`发行配置失败：${error.message}\n`);
    process.exitCode = 1;
  }
}
