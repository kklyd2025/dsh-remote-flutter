import { createServer } from "node:https";
import { createHash, generateKeyPair, randomBytes, randomUUID, X509Certificate } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { networkInterfaces, platform } from "node:os";
import { isIPv4 } from "node:net";
import { dirname } from "node:path";
import { promisify } from "node:util";
import { WebSocket, WebSocketServer } from "ws";
import forge from "node-forge";
import { deriveSessionKey, SecureChannel } from "./e2ee.mjs";

const hash = (data) => createHash("sha256").update(data).digest("hex");
const lifetime = 30 * 86400_000;
const ipv4Number = (ip) => ip.split(".").reduce((n, b) => (n << 8) | Number(b), 0);
const privateIP = (ip) => isIPv4(ip) && /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
export function lanInterfaces(all = networkInterfaces()) {
  const rows = Object.entries(all).flatMap(([name, entries]) =>
    (entries ?? [])
      .filter((e) => !e.internal && privateIP(e.address) && isIPv4(e.netmask))
      .map((e) => ({ address: e.address, netmask: e.netmask, name })),
  );
  const score = (e) =>
    /virtual|vethernet|vmware|vpn|vbox|wsl|docker|hyper-v|tun|tap|模拟器/i.test(e.name)
      ? 2
      : /wi-?fi|wlan|ethernet|无线|以太网/i.test(e.name)
        ? 0
        : 1;
  return rows.sort((a, b) => score(a) - score(b));
}

export function sameLan(peer, iface) {
  if (!privateIP(peer) || !privateIP(iface.address) || !isIPv4(iface.netmask)) return false;
  const mask = ipv4Number(iface.netmask);
  return mask !== 0 && (ipv4Number(peer) & mask) === (ipv4Number(iface.address) & mask);
}

function save(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  const tmp = file + "." + randomUUID() + ".tmp";
  writeFileSync(tmp, JSON.stringify(value), { mode: 0o600, flag: "wx" });
  renameSync(tmp, file);
}

async function identity(file) {
  try {
    const saved = JSON.parse(readFileSync(file, "utf8"));
    if (Date.parse(new X509Certificate(saved.cert).validTo) > Date.now()) return saved;
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
  const { publicKey, privateKey } = await promisify(generateKeyPair)("rsa", {
    modulusLength: 2048,
    privateKeyEncoding: { type: "pkcs8", format: "pem" },
    publicKeyEncoding: { type: "spki", format: "pem" },
  });
  const cert = forge.pki.createCertificate();
  cert.publicKey = forge.pki.publicKeyFromPem(publicKey);
  cert.serialNumber = "01" + randomBytes(15).toString("hex");
  cert.validity.notBefore = new Date(Date.now() - 86400_000);
  cert.validity.notAfter = new Date(Date.now() + 3650 * 86400_000);
  const subject = [{ name: "commonName", value: "DSH Remote LAN" }];
  cert.setSubject(subject);
  cert.setIssuer(subject);
  cert.setExtensions([
    { name: "basicConstraints", cA: false },
    { name: "keyUsage", digitalSignature: true, keyEncipherment: true },
    { name: "extKeyUsage", serverAuth: true },
  ]);
  cert.sign(forge.pki.privateKeyFromPem(privateKey), forge.md.sha256.create());
  const value = { key: privateKey, cert: forge.pki.certificateToPem(cert) };
  save(file, value);
  return value;
}

function respond(res, status, body) {
  res.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" });
  res.end(JSON.stringify(body));
}
const fail = (res, status, code, message) => respond(res, status, { error: { code, message } });

async function readBody(req) {
  let size = 0;
  const chunks = [];
  for await (const chunk of req) {
    if ((size += chunk.length) > 4096) throw new Error("invalid body");
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
}

// A direct transport, independent of the Relay. Only the loopback UI gets the
// one-time secret. LAN listeners have no status page or administrative routes.
export function startLan({
  config,
  keyPair,
  bridge,
  interfaces = lanInterfaces,
  allowedPeer = sameLan,
  now = Date.now,
}) {
  const file = config.e2eeFile + ".lan-sessions.json";
  const deviceId = "lan:" + config.deviceId;
  const device = { deviceId, name: config.deviceName, platform: platform() + " · LAN" };
  const listeners = new Map();
  const clients = new Map();
  let sessions = new Map();
  let tls,
    pin,
    code,
    expires,
    stopped = false;
  let updating;
  const log = config.log;
  const wss = new WebSocketServer({ noServer: true, maxPayload: 32 * 1024 * 1024, perMessageDeflate: false });
  function rotate() {
    code = randomBytes(24).toString("base64url");
    expires = now() + 120_000;
  }
  function activeCode() {
    if (!code || now() >= expires) rotate();
    return code;
  }
  function snapshot() {
    if (stopped || !pin) return [];
    return [...listeners.values()].map(({ iface, server }) => {
      const address = iface.address + ":" + server.address().port;
      const params = new URLSearchParams({ address, pin, code: activeCode(), key: keyPair.publicKey });
      return {
        address,
        name: iface.name,
        uri: "dsh-remote://lan?" + params,
        expiresAt: new Date(expires).toISOString(),
      };
    });
  }
  function persist(next) {
    for (const [id, s] of next) if (s.until <= now()) next.delete(id);
    save(file, { publicKey: keyPair.publicKey, sessions: [...next] });
    sessions = next;
  }
  function auth(req) {
    const match = /^Bearer ([\w-]{43})$/.exec(req.headers.authorization || "");
    if (!match) return;
    const id = hash(match[1]);
    const session = sessions.get(id);
    if (session?.until > now()) return { id, session };
  }
  function disconnect(id) {
    for (const client of clients.values()) {
      if (client.sessionId === id) client.socket.terminate();
    }
  }
  async function request(req, res) {
    if (req.headers.origin || stopped) return respond(res, 403, {});
    if (req.url === "/api/pairings/exchange" && req.method === "POST") {
      let data;
      try {
        data = await readBody(req);
      } catch {
        return respond(res, 400, {});
      }
      if (stopped || !code || now() >= expires || data?.code !== code)
        return fail(res, 403, "pairing-invalid", "二维码已过期或已使用，请重新扫码");
      const clientKey = data.clientPublicKey;
      try {
        if (
          typeof clientKey !== "string" ||
          !/^[\w-]{87}$/.test(clientKey) ||
          Buffer.from(clientKey, "base64url")[0] !== 4
        )
          throw new Error("key");
        deriveSessionKey(keyPair.privateKey, clientKey, "dsh-remote/lan/validate");
      } catch {
        return fail(res, 400, "invalid-key", "手机加密身份无效");
      }
      const token = randomBytes(32).toString("base64url");
      const until = now() + lifetime;
      rotate();
      persist(new Map(sessions).set(hash(token), { clientKey, until }));
      return respond(res, 200, {
        token,
        deviceId,
        device,
        expiresAt: new Date(until).toISOString(),
        e2ee: { bridgePublicKey: keyPair.publicKey, version: 1 },
      });
    }
    const route = req.method + " " + req.url;
    if (!["GET /api/session", "POST /api/session/refresh", "DELETE /api/session"].includes(route))
      return respond(res, 404, {});
    const login = auth(req);
    if (!login) return fail(res, 401, "unauthorized", "局域网配对已失效，请重新扫码");
    const { id, session } = login;
    if (req.method === "DELETE") {
      const next = new Map(sessions);
      next.delete(id);
      persist(next);
      disconnect(id);
      return respond(res, 200, { ok: true });
    }
    const until = req.method === "POST" ? now() + lifetime : session.until;
    if (until !== session.until) persist(new Map(sessions).set(id, { ...session, until }));
    return respond(res, 200, { deviceId, device, expiresAt: new Date(until).toISOString() });
  }

  function send(message) {
    const c = clients.get(message.clientId);
    if (!c || c.socket.readyState !== WebSocket.OPEN || !c.ready) return;
    if (!(sessions.get(c.sessionId)?.until > now())) return c.socket.terminate();
    c.socket.send(JSON.stringify({ type: "sealed", envelope: c.outbound.seal(message) }));
  }

  function upgrade(req, socket, head) {
    const login = auth(req);
    if (stopped || req.headers.origin || !login || req.url !== "/ws?role=client" || clients.size >= 32)
      return socket.destroy();
    const id = "lan:" + randomUUID();
    const master = deriveSessionKey(keyPair.privateKey, login.session.clientKey, "dsh-remote/e2ee/v1:" + id);
    wss.handleUpgrade(req, socket, head, (ws) => {
      const c = {
        socket: ws,
        address: socket.localAddress,
        sessionId: login.id,
        ready: false,
        inbound: new SecureChannel(master, { context: id + "/client-to-bridge" }),
        outbound: new SecureChannel(master, { context: id + "/bridge-to-client" }),
      };
      clients.set(id, c);
      const deadline = setTimeout(() => ws.terminate(), 10_000);
      ws.on("error", () => ws.terminate());
      ws.on("close", () => {
        clearTimeout(deadline);
        clients.delete(id);
        bridge.pruneClient(id);
      });
      ws.on("message", async (raw, binary) => {
        if (stopped || binary || !(sessions.get(login.id)?.until > now())) return ws.terminate();
        let message;
        try {
          const outer = JSON.parse(raw.toString());
          if (!c.ready && outer.type === "hello" && outer.protocol === 1) {
            clearTimeout(deadline);
            c.ready = true;
            return ws.send(JSON.stringify({ type: "ready", id, role: "client", protocol: 1 }));
          }
          if (!c.ready || outer.type !== "sealed") return ws.terminate();
          message = c.inbound.open(outer.envelope);
          if (message.type !== "command" || typeof message.requestId !== "string") return ws.terminate();
        } catch {
          return ws.terminate();
        }
        const reply = { type: "response", clientId: id, requestId: message.requestId };
        try {
          const result = await bridge.execute({ ...message, clientId: id });
          send({ ...reply, result: message.action === "bridge.info" ? { ...result, deviceId } : result });
        } catch (error) {
          send({
            ...reply,
            error: { code: error.code || "bridge-error", message: error.message, details: error.data },
          });
        }
      });
    });
  }

  const closeServer = (server) => {
    for (const c of clients.values()) {
      if (c.address === server.address()?.address) c.socket.terminate();
    }
    const closed = new Promise((resolve) => server.close(resolve));
    server.closeAllConnections();
    return closed;
  };
  async function update() {
    const current = interfaces();
    for (const [address, { server, iface }] of listeners) {
      if (current.some((e) => e.address === address && e.netmask === iface.netmask)) continue;
      listeners.delete(address);
      await closeServer(server);
    }
    for (const iface of current) {
      if (stopped || listeners.has(iface.address)) continue;
      const server = createServer(
        { ...tls, minVersion: "TLSv1.2", handshakeTimeout: 8000, requestTimeout: 10000 },
        (req, res) => request(req, res).catch(() => fail(res, 500, "lan-error", "无法保存配对，请检查电脑端设置")),
      );
      server.maxConnections = 64;
      server.on("connection", (socket) => {
        if (!allowedPeer(socket.remoteAddress, iface)) socket.destroy();
      });
      server.on("upgrade", (req, socket, head) => {
        try {
          upgrade(req, socket, head);
        } catch {
          socket.destroy();
        }
      });
      server.on("error", (error) => log("[lan] 直连监听失败 " + error.code));
      await new Promise((resolve) => {
        server.once("error", resolve);
        server.listen(config.lanPort, iface.address, () => {
          listeners.set(iface.address, { iface, server });
          resolve();
        });
      });
    }
  }
  function sync() {
    if (stopped || !tls) return;
    return (updating ??= update()
      .catch((e) => log("[lan] " + e.message))
      .finally(() => {
        updating = null;
      }));
  }
  const ready = (async () => {
    const credentials = await identity(config.e2eeFile + ".lan-tls.json");
    if (stopped) return;
    try {
      const state = JSON.parse(readFileSync(file, "utf8"));
      if (state.publicKey === keyPair.publicKey) sessions = new Map(state.sessions);
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
    pin = hash(new X509Certificate(credentials.cert).raw);
    tls = credentials;
    await sync();
  })().catch((error) => log("[lan] 初始化失败 " + error.message));
  const timer = setInterval(() => {
    sync();
    for (const c of clients.values()) {
      if (!(sessions.get(c.sessionId)?.until > now())) c.socket.terminate();
    }
  }, 15000);
  timer.unref();
  return {
    ready,
    snapshot,
    rotate,
    send,
    isSecure: (id) => clients.get(id)?.ready === true,
    async close() {
      stopped = true;
      clearInterval(timer);
      await ready;
      await updating;
      for (const c of clients.values()) c.socket.terminate();
      await Promise.all([...listeners.values()].map(({ server }) => closeServer(server)));
      listeners.clear();
      wss.close();
    },
  };
}
