import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { request } from "node:https";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { WebSocket } from "ws";
import { startLan, lanInterfaces, sameLan } from "../apps/bridge/src/lan-server.mjs";
import { generateKeyPair, SecureChannel, deriveSessionKey } from "../apps/bridge/src/e2ee.mjs";
import { renderLocalStatusPage, localRequest } from "../apps/bridge/src/local-status.mjs";

test("LAN selects private IPv4 interfaces and limits peers to their subnet", () => {
  const entries = lanInterfaces({
    vEthernet: [{ address: "172.22.6.1", netmask: "255.255.0.0" }],
    wlan: [{ address: "192.168.8.10", netmask: "255.255.255.0" }],
    wan: [
      { address: "100.64.0.1", netmask: "255.0.0.0" },
      { address: "203.0.113.2", netmask: "255.255.255.0" },
    ],
    loop: [{ address: "127.0.0.1", internal: true }],
  });
  assert.deepEqual(
    entries.map((e) => e.name),
    ["wlan", "vEthernet"],
  );
  assert.equal(sameLan("192.168.8.11", entries[0]), true);
  assert.equal(sameLan("192.168.9.11", entries[0]), false);
  assert.equal(sameLan("203.0.113.2", entries[0]), false);
  assert.equal(localRequest({ headers: { host: "other.test" } }), false);
  assert.equal(localRequest({ socket: { remoteAddress: "192.168.8.11" } }), false);
  assert.equal(localRequest({ headers: { host: "127.0.0.1:49731", origin: "https://other.test" } }), false);
});

test(
  "LAN pairs once, persists a TLS identity, seals commands and events, and revokes active sockets",
  { timeout: 15000 },
  async (t) => {
    const dir = await mkdtemp(join(tmpdir(), "dsh-lan-"));
    const serverKey = generateKeyPair();
    const phone = generateKeyPair();
    const calls = [];
    let time = Date.now();
    const opts = {
      config: { e2eeFile: join(dir, "test"), deviceId: "dev", deviceName: "test-name", lanPort: 0, log: () => {} },
      bridge: {
        pruneClient() {},
        async execute(m) {
          calls.push(m);
          return { ok: true };
        },
      },
      keyPair: serverKey,
      interfaces: () => [{ address: "127.0.0.1", name: "test", netmask: "255.0.0.0" }],
      allowedPeer: (host) => host === "127.0.0.1",
      now: () => time,
    };
    let service = startLan(opts);
    t.after(async () => {
      await service.close();
      await rm(dir, { recursive: true, force: true });
    });
    await service.ready;
    const params = () => new URL(service.snapshot()[0].uri).searchParams;
    const pin = params().get("pin");
    assert.match(pin, /^[0-9a-f]{64}$/);
    assert.equal(params().get("key"), serverKey.publicKey);
    const page = renderLocalStatusPage({
      lan: service.snapshot(),
      lanEnabled: true,
      relayUrl: "wss://relay.example.com/ws",
    });
    assert.match(page, /局域网直连/);
    assert.match(page, /<svg/);
    assert.match(page, /mode=relay/);
    // The fixture binds only loopback and never sends a real device credential.
    const rpc = (method, path, body, token) =>
      new Promise((resolve, reject) => {
        const req = request(
          "https://" + params().get("address") + path,
          {
            method,
            agent: false,
            rejectUnauthorized: false,
            headers: token ? { authorization: "Bearer " + token } : {},
          },
          (res) => {
            let text = "";
            res.on("data", (data) => (text += data));
            res.on("end", () => resolve({ status: res.statusCode, ...JSON.parse(text) }));
          },
        );
        req.on("socket", (s) =>
          s.once("secureConnect", () => {
            assert.equal(createHash("sha256").update(s.getPeerCertificate().raw).digest("hex"), pin);
            req.end(body ? JSON.stringify(body) : undefined);
          }),
        );
        req.on("error", reject);
      });
    const exchange = (code, key = phone.publicKey) =>
      rpc("POST", "/api/pairings/exchange", { code, clientPublicKey: key });
    assert.equal((await rpc("GET", "/")).status, 404);
    assert.equal((await rpc("GET", "/api/session")).status, 401);
    const expired = params().get("code");
    time += 121000;
    assert.equal((await exchange(expired)).status, 403);
    const old = params().get("code");
    service.rotate();
    assert.equal((await exchange(old)).status, 403);
    const code = params().get("code");
    assert.equal((await exchange(code, "invalid")).status, 400);
    const pair = await exchange(code);
    assert.equal(pair.status, 200);
    assert.equal(pair.deviceId, "lan:dev");
    assert.equal(pair.e2ee.bridgePublicKey, serverKey.publicKey);
    assert.equal((await exchange(code)).status, 403);
    await service.close();
    service = startLan(opts);
    await service.ready;
    assert.equal(params().get("pin"), pin);
    assert.equal((await rpc("GET", "/api/session", null, pair.token)).status, 200);
    time += 1000;
    assert.ok((await rpc("POST", "/api/session/refresh", null, pair.token)).expiresAt > pair.expiresAt);
    async function open() {
      const client = new WebSocket("wss://" + params().get("address") + "/ws?role=client", {
        rejectUnauthorized: false,
        headers: { authorization: "Bearer " + pair.token },
      });
      await once(client, "open");
      client.send(JSON.stringify({ type: "hello", protocol: 1 }));
      const { id } = JSON.parse((await once(client, "message"))[0]);
      const master = deriveSessionKey(phone.privateKey, serverKey.publicKey, "dsh-remote/e2ee/v1:" + id);
      const out = new SecureChannel(master, { context: id + "/client-to-bridge" });
      const incoming = new SecureChannel(master, { context: id + "/bridge-to-client" });
      return {
        client,
        id,
        out,
        receive: async () => incoming.open(JSON.parse((await once(client, "message"))[0]).envelope),
      };
    }
    const bad = await open();
    bad.client.send(JSON.stringify({ type: "command", action: "ping" }));
    await once(bad.client, "close");
    assert.equal(calls.length, 0);
    const session = await open();
    const body = { type: "command", requestId: "a", clientId: "untrusted", action: "bridge.info" };
    session.client.send(JSON.stringify({ type: "sealed", envelope: session.out.seal(body) }));
    const response = await session.receive();
    assert.equal(response.result.deviceId, "lan:dev");
    assert.equal(calls[0].clientId, session.id);
    service.send({ type: "event", clientId: session.id, body: "fixture" });
    assert.equal((await session.receive()).body, "fixture");
    const closed = once(session.client, "close");
    assert.equal((await rpc("DELETE", "/api/session", null, pair.token)).status, 200);
    await closed;
    assert.equal((await rpc("GET", "/api/session", null, pair.token)).status, 401);
  },
);
