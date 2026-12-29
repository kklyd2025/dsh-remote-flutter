import { createServer } from "node:http";
import QRCode from "qrcode-terminal/vendor/QRCode/index.js";
import levels from "qrcode-terminal/vendor/QRCode/QRErrorCorrectLevel.js";

const escapeHtml = (value) => String(value ?? "")
  .replaceAll("&", "&amp;")
  .replaceAll("<", "&lt;")
  .replaceAll(">", "&gt;")
  .replaceAll('"', "&quot;")
  .replaceAll("'", "&#39;");

export function localRequest(request) {
  const peer = request.socket?.remoteAddress;
  if (peer && !["127.0.0.1","::1","::ffff:127.0.0.1"].includes(peer)) return false;
  const host = request.headers?.host;
  if (host && !/^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/i.test(host)) return false;
  if (request.headers?.origin && !["http://"+host,"https://"+host].includes(request.headers.origin)) return false;
  return request.headers?.["sec-fetch-site"] !== "cross-site";
}

// SVG modules keep the quiet zone and contrast independent of fonts and dark mode.
export function qrShape(uri) {
  const qr = new QRCode(-1, levels.M);
  qr.addData(uri);
  qr.make();
  const size = qr.getModuleCount() + 8;
  let path = "";
  qr.modules.forEach((row,y) => row.forEach((dark,x) => {
    if (dark) path += "M" + (x+4) + " " + (y+4) + "h1v1h-1z";
  }));
  return {size,path};
}

export function renderLocalStatusPage(snapshot = {}, params = new URLSearchParams()) {
  const lan = snapshot.lan || [];
  const direct = params.get("mode") !== "relay" && (lan.length || !snapshot.relayUrl && snapshot.lanEnabled);
  const pairing = direct ? lan.find(item => item.address === params.get("lan")) || lan[0] : snapshot.pairing;
  const uri = pairing?.uri || "";
  const expires = pairing?.expiresAt ? new Date(pairing.expiresAt).toLocaleTimeString("zh-CN") : "";
  const state = direct ? pairing ? "局域网直连" : "等待可用的局域网" :
    snapshot.relay === "connected" ? "已连接中继" : snapshot.relayUrl ? "正在连接中继…" : "未配置中继";
  const modes = [
    ...lan.map(entry => `<a href="/?lan=${encodeURIComponent(entry.address)}">直连 · ${escapeHtml(entry.address)}</a>`),
    ...(snapshot.relayUrl ? ['<a href="/?mode=relay">中继</a>'] : [])
  ];
  const qr = uri && qrShape(uri);
  const pairingBody = uri
    ? `<p class="hint">${direct ? "手机和电脑连接同一局域网，用 DSH Remote 扫码。" : "使用 DSH Remote 扫码，或输入一次性配对码。"}</p>
       <svg role="img" aria-label="配对二维码" viewBox="0 0 ${qr.size} ${qr.size}" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="white"/><path fill="black" d="${qr.path}"/></svg>
       <p class="code">${direct ? escapeHtml(pairing.name) + " · " + escapeHtml(pairing.address) : "一次性配对码：<strong>" + escapeHtml(pairing.code) + "</strong>"} · ${escapeHtml(expires)} 前有效</p>
       <p><a href="${escapeHtml(uri)}">打开完整配对链接</a></p>`
    : `<div class="waiting">${escapeHtml(state)}<br><small>${direct ? "请检查电脑网络和直连端口，再等待页面刷新。" : "请在插件中确认中继地址。"}</small></div>`;
  return `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="refresh" content="5"><title>DSH Remote 配对</title>
<style>html{color-scheme:light dark}body{font-family:system-ui,-apple-system,sans-serif;max-width:680px;margin:0 auto;padding:32px 20px;text-align:center}main{border:1px solid #8885;border-radius:20px;padding:28px;background:#8881}h1{margin-top:0}.state{color:#16834d;font-weight:700}.hint,small{opacity:.72}.waiting{padding:56px 12px;font-size:1.15rem}svg{background:white;display:block;width:min(320px,100%);margin:18px auto;border-radius:12px}nav{display:flex;flex-wrap:wrap;justify-content:center;gap:15px}.code{font-variant-numeric:tabular-nums}a{color:#1677ff}</style>
</head><body><main><h1>DSH Remote</h1><nav>${modes.join("")}</nav><p class="state">${escapeHtml(state)}</p>${pairingBody}
<p><small>${escapeHtml(snapshot.deviceName || snapshot.deviceId || "本机 DSH")} · 页面仅可从本机访问</small></p></main></body></html>`;
}

export function startLocalStatusServer({ port = 49731, snapshot, log = () => {} } = {}) {
  let localUrl = null;
  let settleReady;
  const ready = new Promise((resolve) => { settleReady = resolve; });
  const server = createServer((request, response) => {
    if (!localRequest(request)) { response.writeHead(403); return response.end(); }
    const {pathname,searchParams} = new URL(request.url || "/", "http://127.0.0.1");
    if (request.method !== "GET" || pathname !== "/") {
      response.writeHead(404, { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" });
      return response.end("Not found");
    }
    try {
      const body = renderLocalStatusPage(typeof snapshot === "function" ? snapshot() : snapshot,searchParams);
      response.writeHead(200, {
        "content-type": "text/html; charset=utf-8",
        "cache-control": "no-store",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
        "referrer-policy": "no-referrer",
        "x-content-type-options": "nosniff",
        "x-frame-options": "DENY",
      });
      response.end(body);
    } catch (error) {
      response.writeHead(500, { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" });
      response.end("Status unavailable");
      log(`[status] 页面生成失败：${error.message}`);
    }
  });
  server.once("listening", () => {
    const address = server.address();
    const actualPort = typeof address === "object" && address ? address.port : port;
    localUrl = `http://127.0.0.1:${actualPort}/`;
    log(`[status] 本机配对页 ${localUrl}`);
    settleReady(localUrl);
  });
  let retries = 0;
  let retry;
  server.on("error", (error) => {
    if (error.code === "EADDRINUSE" && !closeWork && retries++ < 15) {
      retry = setTimeout(() => server.listen(port, "127.0.0.1"), 1500);
      return;
    }
    log(`[status] 无法启动本机配对页：${error.message}`);
    settleReady(null);
  });
  server.listen(port, "127.0.0.1");
  let closeWork;
  return {
    get url() { return localUrl; },
    ready,
    close: () => {
      if (retry) { clearTimeout(retry); settleReady(null); }
      return closeWork ||= ready.then(() => new Promise((resolve) => {
      if (!server.listening) return resolve();
      server.close(() => resolve());
      }));
    },
  };
}
