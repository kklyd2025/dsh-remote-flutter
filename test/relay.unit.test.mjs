import test from "node:test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WebSocket } from "ws";
import { createRelay } from "../apps/relay/src/index.mjs";
import { resolveClientIp } from "../apps/relay/src/ws.mjs";
import { generateKeyPair } from "../apps/bridge/src/e2ee.mjs";

const ADMIN = "unit-admin-token";
const BRIDGE = "unit-bridge-token";
const STATE_KEY = Buffer.alloc(32, 11).toString("base64url");
const silent = { log() {}, warn() {}, error() {} };

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const startRelay = async (options = {}) => {
  const relay = createRelay({ port: 0, host: "127.0.0.1", adminToken: ADMIN, bridgeToken: BRIDGE, logger: silent, ...options });
  await relay.listen();
  const { port } = relay.address();
  return { relay, port, http: `http://127.0.0.1:${port}`, ws: `ws://127.0.0.1:${port}` };
};

/** 每个用例独立的 relay + socket 清理，避免端口/定时器泄漏。 */
const withRelay = async (t, options = {}) => {
  const harness = await startRelay(options);
  const sockets = [];
  t.after(async () => {
    for (const socket of sockets) {
      try {
        socket.terminate();
      } catch {
        // 已关闭
      }
    }
    await harness.relay.close();
  });
  return { ...harness, track: (socket) => (sockets.push(socket), socket) };
};

const openSocket = async (url, headers) => {
  const socket = headers ? new WebSocket(url, { headers }) : new WebSocket(url);
  await once(socket, "open");
  return socket;
};

const waitMessage = (socket, predicate, timeout = 3000) =>
  new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("等待报文超时"));
    }, timeout);
    const handler = (raw) => {
      let value;
      try {
        value = JSON.parse(raw.toString());
      } catch {
        return;
      }
      if (!predicate(value)) return;
      cleanup();
      resolve(value);
    };
    const cleanup = () => {
      clearTimeout(timer);
      socket.off("message", handler);
    };
    socket.on("message", handler);
  });

const waitClose = (socket, timeout = 3000) =>
  new Promise((resolve, reject) => {
    if (socket.readyState === WebSocket.CLOSED) return resolve({ code: 1006, reason: "" });
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("等待关闭超时"));
    }, timeout);
    const onClose = (code, reason) => {
      cleanup();
      resolve({ code, reason: reason.toString() });
    };
    const cleanup = () => {
      clearTimeout(timer);
      socket.off("close", onClose);
    };
    socket.on("close", onClose);
  });

/** 期望升级被拒绝：ws 会触发 error（Unexpected server response）。 */
const expectRejected = (url, headers) =>
  new Promise((resolve, reject) => {
    const socket = headers ? new WebSocket(url, { headers }) : new WebSocket(url);
    socket.once("open", () => {
      socket.terminate();
      reject(new Error("连接本应被拒绝"));
    });
    socket.once("error", () => {
      socket.on("error", () => {});
      resolve();
    });
  });

const connectBridge = async (ws, { deviceId = "pc-1", name = "工作电脑", platform = "win32 · ACP v1", protocol = 1, headers } = {}) => {
  const socket = await openSocket(`${ws}/ws?role=bridge`, {
    ...headers,
    authorization: `Bearer ${BRIDGE}`
  });
  const ready = waitMessage(socket, (value) => value.type === "ready");
  socket.send(JSON.stringify({ type: "hello", protocol, deviceId, name, platform }));
  return { socket, ready: await ready };
};

const createSession = async (http, deviceId = "pc-1") => {
  const pairingResponse = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}`, "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  const pairing = await pairingResponse.json();
  const exchangeResponse = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: pairing.code })
  });
  return { pairingResponse, pairing, exchangeResponse, access: await exchangeResponse.json() };
};

const connectClient = async (ws, token, { headers } = {}) => {
  const socket = await openSocket(`${ws}/ws?role=client`, {
    ...headers,
    authorization: `Bearer ${token}`
  });
  const ready = waitMessage(socket, (value) => value.type === "ready");
  socket.send(JSON.stringify({ type: "hello", protocol: 1 }));
  return { socket, ready: await ready };
};

test("生产配置门禁拒绝弱密钥、复用密钥和无持久化部署", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-secure-config-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));
  const secure = {
    requireSecureConfig: true,
    adminToken: "a".repeat(48),
    bridgeToken: "",
    stateKey: STATE_KEY,
    stateFile,
    logger: silent
  };

  assert.throws(
    () => createRelay({ ...secure, adminToken: "replace-with-random-admin-secret" }),
    (error) => error.code === "relay-config-insecure"
  );
  assert.throws(
    () => createRelay({ ...secure, bridgeToken: secure.adminToken }),
    (error) => error.code === "relay-config-insecure"
  );
  assert.throws(
    () => createRelay({ ...secure, stateFile: null }),
    (error) => error.code === "relay-config-insecure"
  );
  assert.throws(
    () => createRelay({ ...secure, stateKey: "not-a-32-byte-key" }),
    (error) => error.code === "relay-config-insecure"
  );

  assert.throws(
    () => createRelay({ ...secure, persistState: () => false }),
    (error) => error.code === "relay-state-unwritable"
  );

  const relay = createRelay(secure);
  await relay.close();
});

test("生产配置拒绝损坏或未知版本的状态文件，避免静默丢失设备身份", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-invalid-state-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));
  const options = {
    requireSecureConfig: true,
    adminToken: "a".repeat(48),
    bridgeToken: "",
    stateKey: STATE_KEY,
    stateFile,
    logger: silent
  };

  await writeFile(stateFile, "{broken");
  assert.throws(() => createRelay(options), (error) => error.code === "relay-state-invalid");

  await writeFile(stateFile, JSON.stringify({ version: 99 }));
  assert.throws(() => createRelay(options), (error) => error.code === "relay-state-invalid");
});

test("生产状态文件整体加密，推送 token 可恢复但不会明文落盘", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-encrypted-state-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));
  const options = {
    requireSecureConfig: true,
    adminToken: "a".repeat(48),
    bridgeToken: "",
    stateKey: STATE_KEY,
    stateFile,
    logger: silent,
  };
  const first = createRelay(options);
  const issued = first.store.addSession("pc-encrypted");
  const providerToken = "provider-push-token-must-stay-secret";
  first.store.setPushRegistration(issued.token, { platform: "fcm", token: providerToken });
  await first.close();

  const persistedText = await readFile(stateFile, "utf8");
  const envelope = JSON.parse(persistedText);
  assert.equal(envelope.version, 2);
  assert.equal(envelope.algorithm, "aes-256-gcm");
  assert.equal(persistedText.includes(providerToken), false);
  assert.equal(persistedText.includes(issued.token), false);

  const second = createRelay(options);
  assert.equal(second.store.sessionByToken(issued.token).push.token, providerToken);
  await second.close();
  assert.throws(
    () => createRelay({ ...options, stateKey: Buffer.alloc(32, 12).toString("base64url") }),
    (error) => error.code === "relay-state-decrypt-failed"
  );
});

test("旧版明文状态在配置密钥后原子迁移为加密 v2", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-state-migration-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));
  await writeFile(stateFile, JSON.stringify({
    version: 1,
    devices: [{ deviceId: "legacy-pc", name: "旧电脑", platform: "win32" }],
    pairings: [],
    sessions: [],
    bridgeCredentials: [],
    revokedBridges: [],
  }));
  const relay = createRelay({
    requireSecureConfig: true,
    adminToken: "a".repeat(48),
    bridgeToken: "",
    stateKey: STATE_KEY,
    stateFile,
    logger: silent,
  });
  assert.equal(relay.store.detail("legacy-pc").name, "旧电脑");
  await relay.close();
  const migrated = JSON.parse(await readFile(stateFile, "utf8"));
  assert.equal(migrated.version, 2);
  assert.equal(migrated.algorithm, "aes-256-gcm");
  assert.equal(JSON.stringify(migrated).includes("旧电脑"), false);
});

test("GET /health 返回探活信息且不泄露 token", async (t) => {
  const { http, ws, track } = await withRelay(t);

  const healthResponse = await fetch(`${http}/health`);
  assert.equal(healthResponse.status, 200);
  assert.equal(healthResponse.headers.get("cache-control"), "no-store");
  const text = await healthResponse.text();
  assert.equal(text.includes(ADMIN), false);
  assert.equal(text.includes(BRIDGE), false);
  const health = JSON.parse(text);
  assert.equal(health.ok, true);
  assert.equal(health.protocol, 1);
  assert.equal(typeof health.uptimeMs, "number");
  assert.equal(health.devicesOnline, 0);
  assert.equal(health.clientsConnected, 0);

  const readinessResponse = await fetch(`${http}/ready`);
  assert.equal(readinessResponse.status, 200);
  assert.deepEqual(await readinessResponse.json(), { ok: true, protocol: 1, storage: "memory" });

  // 未带 admin token 的设备列表必须 401，且错误结构统一。
  const denied = await fetch(`${http}/api/devices`);
  assert.equal(denied.status, 401);
  const deniedBody = await denied.json();
  assert.equal(deniedBody.error.code, "unauthorized");
  assert.equal(typeof deniedBody.error.message, "string");

  const { socket } = await connectBridge(ws);
  track(socket);

  const devicesResponse = await fetch(`${http}/api/devices`, { headers: { authorization: `Bearer ${ADMIN}` } });
  assert.equal(devicesResponse.status, 200);
  const devices = await devicesResponse.json();
  assert.equal(devices.devices.length, 1);
  assert.deepEqual(Object.keys(devices.devices[0]).sort(), ["connectedAt", "deviceId", "name", "platform"]);

  const healthWithDevice = await (await fetch(`${http}/health`)).json();
  assert.equal(healthWithDevice.devicesOnline, 1);
  assert.equal(healthWithDevice.clientsConnected, 0);
  assert.equal(JSON.stringify(healthWithDevice).includes("pc-1"), false);
  assert.equal(JSON.stringify(healthWithDevice).includes("工作电脑"), false);
});

test("状态持久化失败后存活检查保持可诊断，就绪检查返回 503", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-readiness-"));
  const stateFile = join(root, "state-as-directory");
  await mkdir(stateFile);
  t.after(() => rm(root, { recursive: true, force: true }));
  const { relay, http } = await withRelay(t, { stateFile });

  relay.store.registerDevice({ deviceId: "degraded", name: "不会泄露", platform: "test", socket: {} });
  const liveness = await fetch(`${http}/health`);
  assert.equal(liveness.status, 200);

  const readiness = await fetch(`${http}/ready`);
  assert.equal(readiness.status, 503);
  assert.deepEqual(await readiness.json(), { ok: false, protocol: 1, storage: "persistent" });
});

test("Bridge 接入凭据与 Relay 管理密钥权限分离", async (t) => {
  const { http, ws } = await withRelay(t);
  await expectRejected(`${ws}/ws?role=bridge&token=${encodeURIComponent(ADMIN)}`);

  const denied = await fetch(`${http}/api/devices`, {
    headers: { authorization: `Bearer ${BRIDGE}` }
  });
  assert.equal(denied.status, 401);

  const bridge = await openSocket(`${ws}/ws?role=bridge&token=${encodeURIComponent(BRIDGE)}`);
  t.after(() => bridge.terminate());
  bridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "separated-pc" }));
  const ready = await waitMessage(bridge, (value) => value.type === "ready");
  assert.equal(ready.deviceId, "separated-pc");
});

test("共享 Bridge token 留空时只允许设备独立注册凭据", async (t) => {
  const { http, ws, track } = await withRelay(t, { bridgeToken: "" });
  await expectRejected(`${ws}/ws?role=bridge`);
  await expectRejected(`${ws}/ws?role=bridge&token=`);

  const deviceId = "dsh-723e4567-e89b-42d3-a456-426614174000";
  const enrollment = await fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  assert.equal(enrollment.status, 201);
  const credential = await enrollment.json();
  const bridge = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${credential.token}`
  });
  track(bridge);
  const ready = waitMessage(bridge, (value) => value.type === "ready");
  bridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId }));
  assert.equal((await ready).deviceId, deviceId);
});

test("空管理 token 不会把管理 API 变成匿名访问", async (t) => {
  const { http } = await withRelay(t, { adminToken: "" });
  const response = await fetch(`${http}/api/devices`);
  assert.equal(response.status, 401);
  assert.equal((await response.json()).error.code, "unauthorized");
});

test("WebSocket 使用 Authorization 且兼容旧查询串凭据", async (t) => {
  const { ws, track } = await withRelay(t);
  const headerBridge = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${BRIDGE}`
  });
  track(headerBridge);
  const headerReady = waitMessage(headerBridge, (value) => value.type === "ready");
  headerBridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "header-pc" }));
  assert.equal((await headerReady).deviceId, "header-pc");

  const legacyBridge = await openSocket(`${ws}/ws?role=bridge&token=${encodeURIComponent(BRIDGE)}`);
  track(legacyBridge);
  const legacyReady = waitMessage(legacyBridge, (value) => value.type === "ready");
  legacyBridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "legacy-pc" }));
  assert.equal((await legacyReady).deviceId, "legacy-pc");
});

test("Bridge 自动注册签发并绑定设备独立凭据", async (t) => {
  const { http, ws, track } = await withRelay(t);
  const deviceId = "dsh-123e4567-e89b-42d3-a456-426614174000";
  const enrolled = await fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  assert.equal(enrolled.status, 201);
  const credential = await enrolled.json();
  assert.ok(credential.token.length >= 32);

  const wrong = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${credential.token}`
  });
  track(wrong);
  const wrongClose = waitClose(wrong);
  wrong.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "dsh-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" }));
  assert.equal((await wrongClose).reason, "device-credential-mismatch");

  const bridge = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${credential.token}`
  });
  track(bridge);
  const ready = waitMessage(bridge, (value) => value.type === "ready");
  bridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId }));
  assert.equal((await ready).deviceId, deviceId);

  const duplicate = await fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  assert.equal(duplicate.status, 409);
  assert.equal((await duplicate.json()).error.code, "device-already-enrolled");

  const listedResponse = await fetch(`${http}/api/bridges`, {
    headers: { authorization: `Bearer ${ADMIN}` }
  });
  const listedText = await listedResponse.text();
  assert.equal(listedResponse.status, 200);
  assert.equal(listedText.includes(credential.token), false, "管理列表不得泄露 Bridge token");
  assert.equal(JSON.parse(listedText).bridges[0].deviceId, deviceId);

  const { access } = await createSession(http, deviceId);
  const { socket: client } = await connectClient(ws, access.token);
  track(client);
  const bridgeClosed = waitClose(bridge);
  const clientClosed = waitClose(client);
  const revoked = await fetch(`${http}/api/bridges/${encodeURIComponent(deviceId)}`, {
    method: "DELETE",
    headers: { authorization: `Bearer ${ADMIN}` }
  });
  assert.equal(revoked.status, 200);
  assert.equal((await revoked.json()).sessionsRevoked, 1);
  assert.equal((await bridgeClosed).reason, "bridge-revoked");
  assert.equal((await clientClosed).reason, "bridge-revoked");
  const sessionAfterRevoke = await fetch(`${http}/api/session`, {
    headers: { authorization: `Bearer ${access.token}` }
  });
  assert.equal(sessionAfterRevoke.status, 401);

  const blockedEnrollment = await fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  assert.equal(blockedEnrollment.status, 403);
  assert.equal((await blockedEnrollment.json()).error.code, "device-revoked");

  const restored = await fetch(`${http}/api/bridges/${encodeURIComponent(deviceId)}/restore`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}` }
  });
  assert.equal(restored.status, 200);
  const enrolledAgain = await fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId })
  });
  assert.equal(enrolledAgain.status, 201);
});

test("Bridge 凭据丢失后凭持久恢复秘密轮换且旧凭据立即失效", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-recovery-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));
  const { http, ws, track } = await withRelay(t, { stateFile });
  const deviceId = "dsh-823e4567-e89b-42d3-a456-426614174000";
  const recoverySecret = "R".repeat(43);
  const enroll = (secret) => fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId, recoverySecret: secret })
  });

  const firstResponse = await enroll(recoverySecret);
  assert.equal(firstResponse.status, 201);
  const first = await firstResponse.json();
  const oldBridge = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${first.token}`
  });
  track(oldBridge);
  const oldReady = waitMessage(oldBridge, (value) => value.type === "ready");
  oldBridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId }));
  await oldReady;

  const denied = await enroll("W".repeat(43));
  assert.equal(denied.status, 409);
  assert.equal(oldBridge.readyState, WebSocket.OPEN);

  const oldClosed = waitClose(oldBridge);
  const recoveredResponse = await enroll(recoverySecret);
  assert.equal(recoveredResponse.status, 200);
  const recovered = await recoveredResponse.json();
  assert.equal(recovered.recovered, true);
  assert.notEqual(recovered.token, first.token);
  assert.equal((await oldClosed).reason, "bridge-credential-rotated");
  await expectRejected(`${ws}/ws?role=bridge`, { authorization: `Bearer ${first.token}` });

  const replacement = await openSocket(`${ws}/ws?role=bridge`, {
    authorization: `Bearer ${recovered.token}`
  });
  track(replacement);
  const replacementReady = waitMessage(replacement, (value) => value.type === "ready");
  replacement.send(JSON.stringify({ type: "hello", protocol: 1, deviceId }));
  assert.equal((await replacementReady).deviceId, deviceId);

  const persisted = await readFile(stateFile, "utf8");
  assert.equal(persisted.includes(recoverySecret), false);
  assert.equal(JSON.parse(persisted).bridgeCredentials[0].recoveryHash.length, 43);
});

test("Bridge 自动注册按可信来源 IP 限流", async (t) => {
  const { http } = await withRelay(t, {
    trustProxy: true,
    enrollmentRateLimit: 1,
    enrollmentRateWindowMs: 60_000
  });
  const enroll = (deviceId, ip) => fetch(`${http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-forwarded-for": ip },
    body: JSON.stringify({ deviceId })
  });
  assert.equal((await enroll("dsh-323e4567-e89b-42d3-a456-426614174000", "203.0.113.10")).status, 201);
  const limited = await enroll("dsh-423e4567-e89b-42d3-a456-426614174000", "203.0.113.10");
  assert.equal(limited.status, 429);
  assert.equal((await limited.json()).error.code, "enrollment-rate-limited");
  assert.equal((await enroll("dsh-523e4567-e89b-42d3-a456-426614174000", "203.0.113.11")).status, 201);
});

test("配对交换按可信来源 IP 限流，防止公网爆破", async (t) => {
  const { http } = await withRelay(t, {
    trustProxy: true,
    pairingExchangeRateLimit: 2,
    pairingExchangeRateWindowMs: 60_000
  });
  const exchange = (ip) => fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-forwarded-for": ip },
    body: JSON.stringify({ code: "0000000000" })
  });
  assert.equal((await exchange("203.0.113.20")).status, 404);
  assert.equal((await exchange("203.0.113.20")).status, 404);
  const limited = await exchange("203.0.113.20");
  assert.equal(limited.status, 429);
  assert.equal((await limited.json()).error.code, "pairing-rate-limited");
  assert.equal((await exchange("203.0.113.21")).status, 404);
});

test("单台电脑手机会话达到容量时不消费配对码，吊销旧会话后可重试", async (t) => {
  const { http, ws, track } = await withRelay(t, { maxSessionsPerDevice: 1 });
  const { socket: bridge } = await connectBridge(ws, { deviceId: "pc-1" });
  track(bridge);

  const first = await createSession(http);
  assert.equal(first.exchangeResponse.status, 200);

  const pairingResponse = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}`, "content-type": "application/json" },
    body: JSON.stringify({ deviceId: "pc-1" })
  });
  const pairing = await pairingResponse.json();
  const exchange = () => fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: pairing.code })
  });

  const limited = await exchange();
  assert.equal(limited.status, 429);
  assert.equal((await limited.json()).error.code, "device-session-capacity");

  const revoked = await fetch(`${http}/api/session`, {
    method: "DELETE",
    headers: { authorization: `Bearer ${first.access.token}` }
  });
  assert.equal(revoked.status, 200);
  const retried = await exchange();
  assert.equal(retried.status, 200, "容量错误不能提前消费一次性配对码");
});

test("已鉴权 Bridge 可为自己创建一次性配对码", async (t) => {
  const { http, ws, track } = await withRelay(t);
  const { socket: bridge } = await connectBridge(ws, { deviceId: "self-pair-pc" });
  track(bridge);
  const createdMessage = waitMessage(bridge, (value) => value.type === "pairing.created");
  bridge.send(JSON.stringify({ type: "pairing.create", requestId: "pair-request-1" }));
  const created = await createdMessage;
  assert.equal(created.requestId, "pair-request-1");
  assert.equal(created.device.deviceId, "self-pair-pc");
  assert.match(created.code, /^[A-F0-9]{10}$/);

  const consumedMessage = waitMessage(bridge, (value) => value.type === "pairing.consumed");
  const exchange = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: created.code })
  });
  assert.equal(exchange.status, 200);
  assert.equal((await exchange.json()).deviceId, "self-pair-pc");
  assert.deepEqual(await consumedMessage, { type: "pairing.consumed", code: created.code });
});

test("E2EE 配对交换公钥，Relay 原样路由 sealed 信封", async (t) => {
  const { http, ws, track } = await withRelay(t);
  const bridgeKeys = generateKeyPair();
  const phoneKeys = generateKeyPair();
  const { socket: bridge } = await connectBridge(ws, { deviceId: "encrypted-pc" });
  track(bridge);

  const invalidPoint = Buffer.concat([Buffer.from([4]), Buffer.alloc(64)]).toString("base64url");
  const invalidBridgeKey = waitMessage(bridge, (value) => value.requestId === "invalid-bridge-key");
  bridge.send(JSON.stringify({ type: "pairing.create", requestId: "invalid-bridge-key", bridgePublicKey: invalidPoint }));
  assert.equal((await invalidBridgeKey).error.code, "e2ee-public-key-invalid");

  const createdMessage = waitMessage(bridge, (value) => value.type === "pairing.created");
  bridge.send(JSON.stringify({ type: "pairing.create", requestId: "e2ee-pair", bridgePublicKey: bridgeKeys.publicKey }));
  const created = await createdMessage;
  assert.equal(created.e2ee.bridgePublicKey, bridgeKeys.publicKey);

  const missingKey = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: created.code })
  });
  assert.equal(missingKey.status, 400);
  assert.equal((await missingKey.json()).error.code, "e2ee-public-key-invalid");

  const invalidClientKey = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: created.code, clientPublicKey: invalidPoint })
  });
  assert.equal(invalidClientKey.status, 400);
  assert.equal((await invalidClientKey.json()).error.code, "e2ee-public-key-invalid");

  const exchanged = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: created.code, clientPublicKey: phoneKeys.publicKey })
  });
  assert.equal(exchanged.status, 200);
  const access = await exchanged.json();
  assert.equal(access.e2ee.bridgePublicKey, bridgeKeys.publicKey);

  const openedMessage = waitMessage(bridge, (value) => value.type === "client.opened");
  const { socket: client } = await connectClient(ws, access.token);
  track(client);
  const opened = await openedMessage;
  assert.equal(opened.clientPublicKey, phoneKeys.publicKey);

  client.send(JSON.stringify({ type: "command", requestId: "plaintext-downgrade", action: "session.list" }));
  const rejected = await waitMessage(client, (value) => value.requestId === "plaintext-downgrade");
  assert.equal(rejected.error.code, "e2ee-required");

  const opaque = { version: 1, sequence: 1, nonce: "opaque-nonce", ciphertext: "Relay-cannot-read-this", tag: "opaque-tag" };
  const atBridge = waitMessage(bridge, (value) => value.type === "sealed");
  client.send(JSON.stringify({ type: "sealed", envelope: opaque }));
  const forwarded = await atBridge;
  assert.deepEqual(forwarded.envelope, opaque);
  assert.equal(typeof forwarded.clientId, "string");

  const atClient = waitMessage(client, (value) => value.type === "sealed");
  bridge.send(JSON.stringify({ type: "sealed", clientId: forwarded.clientId, envelope: { ...opaque, sequence: 2 } }));
  assert.equal((await atClient).envelope.sequence, 2);
});

test("配对与交换响应带 device 字段，GET /api/session 可校验 token", async (t) => {
  const { http, ws, track, relay } = await withRelay(t);
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);

  const { pairing, access } = await createSession(http);
  assert.equal(pairing.device.deviceId, "pc-1");
  assert.equal(pairing.device.name, "工作电脑");
  assert.equal(pairing.device.platform, "win32 · ACP v1");
  assert.equal(typeof pairing.device.connectedAt, "number");
  assert.ok(Date.parse(pairing.expiresAt) > Date.now());

  assert.equal(access.deviceId, "pc-1");
  assert.equal(access.device.deviceId, "pc-1");
  assert.equal(typeof access.token, "string");
  assert.ok(access.token.length >= 32);

  const sessionResponse = await fetch(`${http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(sessionResponse.status, 200);
  const session = await sessionResponse.json();
  assert.equal(session.deviceId, "pc-1");
  assert.equal(session.device.name, "工作电脑");
  assert.ok(Date.parse(session.expiresAt) > Date.now());

  relay.store.sessions.get(access.token).expiresAt = Date.now() + 1000;
  const refreshResponse = await fetch(`${http}/api/session/refresh`, {
    method: "POST",
    headers: { authorization: `Bearer ${access.token}` }
  });
  assert.equal(refreshResponse.status, 200);
  const refreshed = await refreshResponse.json();
  assert.ok(Date.parse(refreshed.expiresAt) > Date.now() + 24 * 60 * 60 * 1000);

  // 未知 token → 401 unauthorized。
  const unknown = await fetch(`${http}/api/session`, { headers: { authorization: "Bearer not-a-token" } });
  assert.equal(unknown.status, 401);
  assert.equal((await unknown.json()).error.code, "unauthorized");

  // 过期 token → 401。
  relay.store.sessions.get(access.token).expiresAt = Date.now() - 1;
  const expired = await fetch(`${http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(expired.status, 401);
});

test("Relay 重启后恢复配对、访问 token 与 E2EE 元数据", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-relay-state-"));
  const stateFile = join(root, "relay-state.json");
  t.after(() => rm(root, { recursive: true, force: true }));

  const first = await startRelay({ stateFile });
  const enrolledDeviceId = "dsh-223e4567-e89b-42d3-a456-426614174000";
  const enrollment = await fetch(`${first.http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId: enrolledDeviceId })
  });
  const enrolledCredential = await enrollment.json();
  const revokedDeviceId = "dsh-623e4567-e89b-42d3-a456-426614174000";
  await fetch(`${first.http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId: revokedDeviceId })
  });
  const revokedBeforeRestart = await fetch(`${first.http}/api/bridges/${encodeURIComponent(revokedDeviceId)}`, {
    method: "DELETE",
    headers: { authorization: `Bearer ${ADMIN}` }
  });
  assert.equal(revokedBeforeRestart.status, 200);
  const bridgeKeys = generateKeyPair();
  const phoneKeys = generateKeyPair();
  const firstBridge = await connectBridge(first.ws);
  const pairingCreated = waitMessage(firstBridge.socket, (value) => value.type === "pairing.created");
  firstBridge.socket.send(JSON.stringify({ type: "pairing.create", requestId: "persist-pair", bridgePublicKey: bridgeKeys.publicKey }));
  const pairing = await pairingCreated;

  // 另建一个未消费的配对码，验证短期配对状态也能跨重启。
  const pendingCreated = waitMessage(firstBridge.socket, (value) => value.type === "pairing.created" && value.requestId === "persist-pending");
  firstBridge.socket.send(JSON.stringify({ type: "pairing.create", requestId: "persist-pending", bridgePublicKey: bridgeKeys.publicKey }));
  const pending = await pendingCreated;

  const exchanged = await fetch(`${first.http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: pairing.code, clientPublicKey: phoneKeys.publicKey })
  });
  assert.equal(exchanged.status, 200);
  const access = await exchanged.json();
  firstBridge.socket.terminate();
  await first.relay.close();

  const persistedStateText = await readFile(stateFile, "utf8");
  const persistedState = JSON.parse(persistedStateText);
  assert.equal(persistedStateText.includes(access.token), false, "手机 Bearer token 不得明文落盘");
  assert.equal(persistedStateText.includes(enrolledCredential.token), false, "Bridge Bearer token 不得明文落盘");
  assert.match(persistedState.sessions[0].tokenHash, /^[A-Za-z0-9_-]{43}$/);
  assert.ok(persistedState.bridgeCredentials.every((credential) => credential.tokenHash && !credential.token));

  const second = await startRelay({ stateFile });
  t.after(() => second.relay.close());
  const restoredBridge = await openSocket(`${second.ws}/ws?role=bridge`, {
    authorization: `Bearer ${enrolledCredential.token}`
  });
  t.after(() => restoredBridge.terminate());
  const restoredBridgeReady = waitMessage(restoredBridge, (value) => value.type === "ready");
  restoredBridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: enrolledDeviceId }));
  assert.equal((await restoredBridgeReady).deviceId, enrolledDeviceId);
  const stillRevoked = await fetch(`${second.http}/api/bridges/enroll`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId: revokedDeviceId })
  });
  assert.equal(stillRevoked.status, 403);
  assert.equal((await stillRevoked.json()).error.code, "device-revoked");
  const restored = await fetch(`${second.http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(restored.status, 200);
  const restoredBody = await restored.json();
  assert.equal(restoredBody.deviceId, "pc-1");
  assert.equal(restoredBody.e2ee.bridgePublicKey, bridgeKeys.publicKey);

  const secondBridge = await connectBridge(second.ws);
  t.after(() => secondBridge.socket.terminate());
  const pendingExchange = await fetch(`${second.http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: pending.code, clientPublicKey: phoneKeys.publicKey })
  });
  assert.equal(pendingExchange.status, 200);
  assert.equal((await pendingExchange.json()).e2ee.bridgePublicKey, bridgeKeys.publicKey);
});

test("手机注册 push token 后 Bridge 事件由 Relay 推送且可注销", async (t) => {
  const delivered = [];
  const pushService = {
    enabled: true,
    send: async (registration, event) => delivered.push({ registration, event })
  };
  const { http, ws, track } = await withRelay(t, { pushService });
  const bridge = track((await connectBridge(ws)).socket);
  const { access } = await createSession(http);

  const registered = await fetch(`${http}/api/push`, {
    method: "POST",
    headers: { authorization: `Bearer ${access.token}`, "content-type": "application/json" },
    body: JSON.stringify({ platform: "fcm", token: "phone-push-token" })
  });
  assert.equal(registered.status, 200);
  bridge.send(JSON.stringify({
    type: "push",
    payload: {
      title: "绝密标题",
      body: "绝密正文",
      data: { kind: "approval", sessionId: "s1", prompt: "绝密 prompt", deviceId: "spoofed-pc" }
    }
  }));
  await delay(20);
  assert.equal(delivered.length, 1);
  assert.deepEqual(delivered[0].registration, { platform: "fcm", token: "phone-push-token", updatedAt: delivered[0].registration.updatedAt });
  assert.deepEqual(delivered[0].event.data, { kind: "approval", deviceId: "pc-1", sessionId: "s1" });
  assert.equal(delivered[0].event.title, "DSH 等待审批");
  assert.equal(delivered[0].event.body, "有一项远程操作等待确认");
  assert.doesNotMatch(JSON.stringify(delivered[0]), /绝密|spoofed/);

  bridge.send(JSON.stringify({
    type: "push",
    payload: {
      data: { kind: "question", sessionId: "s2", eventId: "q1", message: "客户密钥是什么？" }
    }
  }));
  await delay(20);
  assert.equal(delivered.length, 2);
  assert.deepEqual(delivered[1].event.data, {
    kind: "question",
    deviceId: "pc-1",
    sessionId: "s2",
    eventId: "q1"
  });
  assert.equal(delivered[1].event.title, "DSH 等待回答");
  assert.doesNotMatch(JSON.stringify(delivered[1]), /客户密钥/);

  bridge.send(JSON.stringify({ type: "push", payload: { data: { kind: "unknown", prompt: "绝密 prompt" } } }));
  await delay(20);
  assert.equal(delivered.length, 2, "未知推送类型必须被丢弃");

  const removed = await fetch(`${http}/api/push`, {
    method: "DELETE",
    headers: { authorization: `Bearer ${access.token}` }
  });
  assert.equal(removed.status, 200);
  bridge.send(JSON.stringify({ type: "push", payload: { title: "不应发送" } }));
  await delay(20);
  assert.equal(delivered.length, 2);
});

test("同一设备的多个旧会话绑定相同 push token 时只发送一次", async (t) => {
  const delivered = [];
  const pushService = {
    enabled: true,
    send: async (registration, event) => delivered.push({ registration, event })
  };
  const { http, ws, track } = await withRelay(t, { pushService });
  const bridge = track((await connectBridge(ws)).socket);
  const first = (await createSession(http)).access;
  const second = (await createSession(http)).access;
  for (const access of [first, second]) {
    const response = await fetch(`${http}/api/push`, {
      method: "POST",
      headers: { authorization: `Bearer ${access.token}`, "content-type": "application/json" },
      body: JSON.stringify({ platform: "fcm", token: "same-phone-token" })
    });
    assert.equal(response.status, 200);
  }

  bridge.send(JSON.stringify({
    type: "push",
    payload: { data: { kind: "completed", sessionId: "session-1", eventId: "prompt-1" } }
  }));
  bridge.send(JSON.stringify({
    type: "push",
    payload: { data: { kind: "completed", sessionId: "session-1", eventId: "prompt-1" } }
  }));
  await delay(20);

  assert.equal(delivered.length, 1);
  assert.equal(delivered[0].registration.token, "same-phone-token");
  assert.equal(delivered[0].event.data.eventId, "prompt-1");
});

test("provider 永久拒绝 push token 后 Relay 清除注册且不再重试", async (t) => {
  let attempts = 0;
  const pushService = {
    enabled: true,
    send: async () => {
      attempts++;
      throw Object.assign(new Error("provider token unregistered"), { permanent: true });
    }
  };
  const { http, ws, track } = await withRelay(t, { pushService });
  const bridge = track((await connectBridge(ws)).socket);
  const { access } = await createSession(http);
  const registered = await fetch(`${http}/api/push`, {
    method: "POST",
    headers: { authorization: `Bearer ${access.token}`, "content-type": "application/json" },
    body: JSON.stringify({ platform: "fcm", token: "expired-provider-token" })
  });
  assert.equal(registered.status, 200);

  bridge.send(JSON.stringify({ type: "push", payload: { data: { kind: "completed", sessionId: "s1", eventId: "event-1" } } }));
  await delay(20);
  bridge.send(JSON.stringify({ type: "push", payload: { data: { kind: "completed", sessionId: "s1", eventId: "event-2" } } }));
  await delay(20);

  assert.equal(attempts, 1);
});

test("设备离线时命令返回结构化 device-offline 错误", async (t) => {
  const { http, ws, track } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client } = await connectClient(ws, access.token);
  track(client);

  const bridgeClosed = waitClose(bridge);
  bridge.close();
  await bridgeClosed;

  client.send(JSON.stringify({ type: "command", requestId: "req-offline", action: "session.list" }));
  const response = await waitMessage(client, (value) => value.requestId === "req-offline");
  assert.equal(response.type, "response");
  assert.deepEqual(response.error, { code: "device-offline", message: "目标电脑当前离线" });
  // 连接不能因为设备离线而断开。
  assert.equal(client.readyState, WebSocket.OPEN);
});

test("Relay 向旧配对客户端转发 Goal 状态更新", async (t) => {
  const { http, ws, track } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client, ready } = await connectClient(ws, access.token);
  track(client);

  const goalUpdate = waitMessage(client, (value) => value.type === "goal.update");
  bridge.send(JSON.stringify({
    type: "goal.update",
    clientId: ready.id,
    goal: { sessionId: "session-goal", objective: "完成远程闭环", status: "active" }
  }));
  assert.deepEqual(await goalUpdate, {
    type: "goal.update",
    clientId: ready.id,
    goal: { sessionId: "session-goal", objective: "完成远程闭环", status: "active" }
  });
});

test("心跳超时（连续未回 pong）会关闭连接", async (t) => {
  const { ws, track } = await withRelay(t, { heartbeatMs: 40, heartbeatMissLimit: 2 });
  const { socket } = await connectBridge(ws);
  track(socket);

  const closed = await waitClose(socket);
  assert.equal(closed.code, 1001);
  assert.equal(closed.reason, "heartbeat-timeout");
});

test("对端回 pong 时保持连接，并接受对端主动 ping", async (t) => {
  const { ws, track } = await withRelay(t, { heartbeatMs: 40, heartbeatMissLimit: 2 });
  const { socket } = await connectBridge(ws);
  track(socket);
  socket.on("message", (raw) => {
    const value = JSON.parse(raw.toString());
    if (value.type === "ping") socket.send(JSON.stringify({ type: "pong", at: value.at }));
  });

  await delay(300); // 超过两个心跳周期
  assert.equal(socket.readyState, WebSocket.OPEN);

  socket.send(JSON.stringify({ type: "ping", at: 12345 }));
  const pong = await waitMessage(socket, (value) => value.type === "pong");
  assert.equal(pong.at, 12345);
});

test("DELETE /api/session 注销 token 并断开该 token 的连接", async (t) => {
  const { http, ws, track } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client } = await connectClient(ws, access.token);
  track(client);

  const closed = waitClose(client);
  const revoked = await fetch(`${http}/api/session`, { method: "DELETE", headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(revoked.status, 200);
  assert.deepEqual(await revoked.json(), { revoked: true });

  const closeEvent = await closed;
  assert.equal(closeEvent.code, 1008);
  assert.equal(closeEvent.reason, "session-revoked");

  const after = await fetch(`${http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(after.status, 401);
  const again = await fetch(`${http}/api/session`, { method: "DELETE", headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(again.status, 401);
});

test("客户端 token 过期后下一次命令返回 session-expired 并断开", async (t) => {
  const { http, ws, track, relay } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client } = await connectClient(ws, access.token);
  track(client);

  relay.store.sessions.get(access.token).expiresAt = Date.now() - 1;

  const closed = waitClose(client);
  client.send(JSON.stringify({ type: "command", requestId: "expired-1", action: "session.list" }));
  const response = await waitMessage(client, (value) => value.requestId === "expired-1");
  assert.equal(response.type, "response");
  assert.equal(response.error.code, "session-expired");
  assert.equal(typeof response.error.message, "string");

  const closeEvent = await closed;
  assert.equal(closeEvent.code, 1008);
  assert.equal(closeEvent.reason, "session-expired");
});

test("限流按 IP 生效、回 rate-limited 且不断开连接", async (t) => {
  const { http, ws, track } = await withRelay(t, { rateLimit: 3, rateWindowMs: 60_000, heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws); // hello #1
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client } = await connectClient(ws, access.token); // hello #2
  track(client);

  // #3 仍在额度内，正常转发。
  client.send(JSON.stringify({ type: "command", requestId: "ok-1", action: "bridge.info" }));
  const forwarded = await waitMessage(bridge, (value) => value.requestId === "ok-1");
  assert.equal(forwarded.action, "bridge.info");

  // #4 超限：回结构化错误，连接保持。
  client.send(JSON.stringify({ type: "command", requestId: "limited-1", action: "bridge.info" }));
  const limited = await waitMessage(client, (value) => value.requestId === "limited-1");
  assert.equal(limited.type, "error");
  assert.equal(limited.error.code, "rate-limited");
  assert.equal(typeof limited.error.message, "string");
  assert.equal(client.readyState, WebSocket.OPEN);

  client.send(JSON.stringify({ type: "ping", at: 777 }));
  const pong = await waitMessage(client, (value) => value.type === "pong");
  assert.equal(pong.at, 777);
});

test("同一 deviceId 重复连接会替换旧连接并更新 connectedAt", async (t) => {
  const { ws, track, relay } = await withRelay(t, { heartbeatMs: 60_000 });
  const first = await connectBridge(ws, { name: "旧电脑" });
  track(first.socket);
  const firstConnectedAt = first.ready.device.connectedAt;

  await delay(10);
  const second = await connectBridge(ws, { name: "新电脑" });
  track(second.socket);

  const closed = await waitClose(first.socket);
  assert.equal(closed.code, 1000);
  assert.equal(closed.reason, "replaced-by-new-connection");

  assert.equal(second.ready.device.name, "新电脑");
  assert.ok(second.ready.device.connectedAt > firstConnectedAt);
  assert.equal(relay.store.onlineDevices().length, 1);
  assert.equal(relay.store.onlineDevices()[0].name, "新电脑");
  // 旧连接断开不能把设备误标为离线。
  assert.equal(relay.store.isOnline("pc-1"), true);
});

test("bridge 断开广播 offline，重连时重建客户端安全通道", async (t) => {
  const { http, ws, track, relay } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client, ready } = await connectClient(ws, access.token);
  track(client);

  // 转发 session.follow 时记住订阅的 sessionId。
  client.send(JSON.stringify({ type: "command", requestId: "follow-1", action: "session.follow", payload: { sessionId: "session-1" } }));
  const followed = await waitMessage(bridge, (value) => value.requestId === "follow-1");
  bridge.send(JSON.stringify({ type: "response", clientId: followed.clientId, requestId: "follow-1", result: { subscribed: true } }));
  await waitMessage(client, (value) => value.requestId === "follow-1");
  assert.deepEqual([...relay.store.clients.get(ready.id).subscriptions], ["session-1"]);

  const statusMessage = waitMessage(client, (value) => value.type === "bridge.status");
  bridge.close();
  assert.deepEqual(await statusMessage, { type: "bridge.status", acp: "offline", message: "目标电脑已离线" });
  // Bridge 尚未回来时客户端连接保留，可以展示明确的离线状态。
  assert.equal(client.readyState, WebSocket.OPEN);

  // Bridge 重启会丢失 E2EE 序号状态；Relay 关闭旧 clientId，App 随后自动重连。
  const clientClosed = waitClose(client);
  const { socket: reconnectedBridge } = await connectBridge(ws);
  track(reconnectedBridge);
  const close = await clientClosed;
  assert.equal(close.code, 1012);
  assert.equal(close.reason, "bridge-reconnected");

  const opened = waitMessage(reconnectedBridge, (value) => value.type === "client.opened");
  const { socket: reconnectedClient } = await connectClient(ws, access.token);
  track(reconnectedClient);
  const reopened = await opened;
  assert.equal(reopened.e2eeVersion, 0);
  assert.equal(typeof reopened.clientId, "string");

  const clientGone = waitMessage(reconnectedBridge, (value) => value.type === "client.closed" && value.clientId === reopened.clientId);
  reconnectedClient.close();
  assert.equal((await clientGone).clientId, reopened.clientId);
});

test("非法 JSON 回 invalid-json，未知 type 被忽略", async (t) => {
  const { ws, track } = await withRelay(t, { heartbeatMs: 60_000 });
  const { socket } = await connectBridge(ws);
  track(socket);

  socket.send("这不是 JSON");
  const error = await waitMessage(socket, (value) => value.type === "error");
  assert.equal(error.error.code, "invalid-json");
  assert.equal(typeof error.error.message, "string");

  socket.send(JSON.stringify({ type: "unknown.type", payload: { a: 1 } }));
  await delay(150);
  assert.equal(socket.readyState, WebSocket.OPEN);
});

test("首条报文必须是 hello，设备号与协议版本都会校验", async (t) => {
  const { ws, track } = await withRelay(t, { heartbeatMs: 60_000 });

  const noHello = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(noHello);
  const noHelloClosed = waitClose(noHello);
  noHello.send(JSON.stringify({ type: "command", requestId: "r1", action: "bridge.info" }));
  const first = await noHelloClosed;
  assert.equal(first.code, 1008);
  assert.equal(first.reason, "hello-required");

  const noDevice = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(noDevice);
  const noDeviceClosed = waitClose(noDevice);
  noDevice.send(JSON.stringify({ type: "hello", protocol: 1, name: "无名" }));
  const second = await noDeviceClosed;
  assert.equal(second.code, 1008);
  assert.equal(second.reason, "device-required");

  const badProtocol = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(badProtocol);
  const badProtocolClosed = waitClose(badProtocol);
  badProtocol.send(JSON.stringify({ type: "hello", protocol: 2, deviceId: "pc-9" }));
  const third = await badProtocolClosed;
  assert.equal(third.code, 1008);
  assert.equal(third.reason, "protocol-unsupported");
});

test("WebSocket 鉴权失败直接拒绝升级", async (t) => {
  const { ws } = await withRelay(t, { heartbeatMs: 60_000 });
  await expectRejected(`${ws}/ws?role=bridge&token=wrong-token`);
  await expectRejected(`${ws}/ws?role=client&token=unknown-token`);
  await expectRejected(`${ws}/ws?role=weird&token=${ADMIN}`);
  await expectRejected(`${ws}/ws`);
});

test("每 IP 连接数超限时拒绝新连接", async (t) => {
  const { ws, track } = await withRelay(t, { maxConnectionsPerIp: 2, heartbeatMs: 60_000 });
  const first = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(first);
  const second = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(second);
  await expectRejected(`${ws}/ws?role=bridge&token=${BRIDGE}`);
});

test("配对码无效、设备离线时返回统一错误结构", async (t) => {
  const { http, ws, track, relay } = await withRelay(t, { heartbeatMs: 60_000 });

  const offline = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}`, "content-type": "application/json" },
    body: JSON.stringify({ deviceId: "ghost-pc" })
  });
  assert.equal(offline.status, 409);
  const offlineBody = await offline.json();
  assert.equal(offlineBody.error.code, "device-offline");
  assert.equal(typeof offlineBody.error.message, "string");

  const invalid = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: "NOPE000000" })
  });
  assert.equal(invalid.status, 404);
  assert.equal((await invalid.json()).error.code, "pairing-invalid");

  const noAdmin = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ deviceId: "pc-1" })
  });
  assert.equal(noAdmin.status, 401);
  assert.equal((await noAdmin.json()).error.code, "unauthorized");

  // 过期配对码按 invalid 处理。
  const { socket: bridge } = await connectBridge(ws);
  track(bridge);
  const freshPairing = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}`, "content-type": "application/json" },
    body: JSON.stringify({ deviceId: "pc-1" })
  });
  const { code: expiredCode } = await freshPairing.json();
  relay.store.pairings.get(expiredCode).expiresAt = Date.now() - 1;
  const expired = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: expiredCode })
  });
  assert.equal(expired.status, 404);
  assert.equal((await expired.json()).error.code, "pairing-invalid");
});

test("close() 以 1001 关闭 WebSocket 并释放端口", async (t) => {
  const { relay, http, ws } = await startRelay({ heartbeatMs: 60_000 });
  const { socket } = await connectBridge(ws);
  const closed = waitClose(socket);

  await relay.close();
  const closeEvent = await closed;
  assert.equal(closeEvent.code, 1001);

  await assert.rejects(fetch(`${http}/health`));
  assert.equal(relay.server.listening, false);
});

test("createRelay 被 import 时不会自行监听端口", async () => {
  const relay = createRelay({ port: 0, host: "127.0.0.1", adminToken: ADMIN, logger: silent });
  assert.equal(relay.server.listening, false);
  await relay.listen();
  assert.equal(relay.server.listening, true);
  await relay.close();
});

const fakeRequest = (headers = {}, remoteAddress = "10.0.0.1") => ({ headers, socket: { remoteAddress } });

test("resolveClientIp 只在 RELAY_TRUST_PROXY 开启时信任代理头", () => {
  const proxied = fakeRequest({ "x-forwarded-for": "203.0.113.5, 70.41.3.18", "x-real-ip": "198.51.100.9" });
  // 默认关闭：忽略代理头，直连地址就是来源。
  assert.equal(resolveClientIp(proxied, { trustProxy: false }), "10.0.0.1");
  // 开启：只取 XFF 第一个地址，不把整串拼进键。
  assert.equal(resolveClientIp(proxied, { trustProxy: true }), "203.0.113.5");

  // 没有 XFF 时回退 X-Real-IP。
  assert.equal(resolveClientIp(fakeRequest({ "x-real-ip": "198.51.100.9" }), { trustProxy: true }), "198.51.100.9");
  // XFF 非法：先试 X-Real-IP。
  assert.equal(
    resolveClientIp(fakeRequest({ "x-forwarded-for": "not-an-ip", "x-real-ip": "198.51.100.9" }), { trustProxy: true }),
    "198.51.100.9"
  );
  // 都非法：回退 remoteAddress。
  assert.equal(resolveClientIp(fakeRequest({ "x-forwarded-for": "not-an-ip", "x-real-ip": "also bad" }), { trustProxy: true }), "10.0.0.1");
  // 带方括号/端口的写法也能解析成纯 IP。
  assert.equal(resolveClientIp(fakeRequest({ "x-forwarded-for": "[2001:db8::1]:443" }), { trustProxy: true }), "2001:db8::1");
  assert.equal(resolveClientIp(fakeRequest({ "x-forwarded-for": "192.0.2.7:8080" }), { trustProxy: true }), "192.0.2.7");
});

test("RELAY_TRUST_PROXY 开启时不同 XFF 不共享限流桶", async (t) => {
  const { http, ws, track } = await withRelay(t, { trustProxy: true, rateLimit: 2, rateWindowMs: 60_000, heartbeatMs: 60_000 });
  // 桶 A：bridge hello 用掉 1 次。
  const { socket: bridge } = await connectBridge(ws, { headers: { "x-forwarded-for": "203.0.113.10" } });
  track(bridge);
  const { access } = await createSession(http);
  // 桶 B：client hello 用掉 1 次，仍有一次 command 额度。
  const { socket: client } = await connectClient(ws, access.token, { headers: { "x-forwarded-for": "203.0.113.20" } });
  track(client);

  client.send(JSON.stringify({ type: "command", requestId: "xff-1", action: "bridge.info" }));
  const forwarded = await waitMessage(bridge, (value) => value.requestId === "xff-1");
  assert.equal(forwarded.action, "bridge.info");

  client.send(JSON.stringify({ type: "command", requestId: "xff-2", action: "bridge.info" }));
  const limited = await waitMessage(client, (value) => value.requestId === "xff-2");
  assert.equal(limited.type, "error");
  assert.equal(limited.error.code, "rate-limited");
  assert.equal(client.readyState, WebSocket.OPEN);
});

test("RELAY_TRUST_PROXY 关闭时忽略 XFF，共用 remoteAddress 桶", async (t) => {
  const { http, ws, track } = await withRelay(t, { rateLimit: 2, rateWindowMs: 60_000, heartbeatMs: 60_000 });
  // 两个不同 XFF 但 trustProxy 关闭：都算到 remoteAddress 桶里。
  const { socket: bridge } = await connectBridge(ws, { headers: { "x-forwarded-for": "203.0.113.10" } }); // #1
  track(bridge);
  const { access } = await createSession(http);
  const { socket: client } = await connectClient(ws, access.token, { headers: { "x-forwarded-for": "203.0.113.20" } }); // #2
  track(client);

  client.send(JSON.stringify({ type: "command", requestId: "shared-1", action: "bridge.info" })); // #3 超限
  const limited = await waitMessage(client, (value) => value.requestId === "shared-1");
  assert.equal(limited.type, "error");
  assert.equal(limited.error.code, "rate-limited");
});

test("XFF 非法值回退 remoteAddress（与无头连接共享桶）", async (t) => {
  const { ws, track } = await withRelay(t, { trustProxy: true, rateLimit: 2, rateWindowMs: 60_000, heartbeatMs: 60_000 });
  // 非法 XFF → 回退 remoteAddress，占掉第 1 次额度。
  const { socket: first } = await connectBridge(ws, { deviceId: "pc-1", headers: { "x-forwarded-for": "definitely-not-an-ip" } });
  track(first);
  // 无代理头 → 同一个 remoteAddress 桶，第 2 次额度。
  const { socket: second } = await connectBridge(ws, { deviceId: "pc-2" });
  track(second);
  // 第 3 次 hello 超限，说明前两个确实共用了 remoteAddress 桶。
  const third = await openSocket(`${ws}/ws?role=bridge&token=${BRIDGE}`);
  track(third);
  const limited = waitMessage(third, (value) => value.type === "error");
  third.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "pc-3" }));
  const error = await limited;
  assert.equal(error.error.code, "rate-limited");
  assert.equal(third.readyState, WebSocket.OPEN);
});

test("每 IP 连接上限在 trustProxy 下按 XFF 计", async (t) => {
  const { ws, track } = await withRelay(t, { trustProxy: true, maxConnectionsPerIp: 1, heartbeatMs: 60_000 });
  const first = await connectBridge(ws, { deviceId: "pc-1", headers: { "x-forwarded-for": "203.0.113.1" } });
  track(first.socket);
  // 不同 XFF：不共享连接额度。
  const second = await connectBridge(ws, { deviceId: "pc-2", headers: { "x-forwarded-for": "203.0.113.2" } });
  track(second.socket);
  // 与第一台相同 XFF：超限被拒绝升级。
  await expectRejected(`${ws}/ws?role=bridge&token=${BRIDGE}`, { "x-forwarded-for": "203.0.113.1" });
});
