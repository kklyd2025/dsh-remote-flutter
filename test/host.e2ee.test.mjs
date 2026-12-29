import test from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { hostname, tmpdir } from "node:os";
import { join } from "node:path";
import { WebSocketServer } from "ws";
import { deriveSessionKey, generateKeyPair, SecureChannel } from "../apps/bridge/src/e2ee.mjs";
import { resolveHostConfig, startHost } from "../apps/bridge/src/host.mjs";

const FAKE_ACP = `import { createInterface } from "node:readline";
const input = createInterface({ input: process.stdin });
input.on("line", (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (message.method === "initialize") {
    process.stdout.write(JSON.stringify({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        protocolVersion: message.params?.protocolVersion ?? 1,
        agentInfo: { name: "fake-acp", version: "1.0.0" },
        agentCapabilities: {}
      }
    }) + "\\n");
  } else if (message.id !== undefined) {
    process.stdout.write(JSON.stringify({
      jsonrpc: "2.0",
      id: message.id,
      error: { code: -32601, message: "not implemented" }
    }) + "\\n");
  }
});
`;

function writeFakeAcpCommand(directory) {
  const script = join(directory, "fake-acp.mjs");
  writeFileSync(script, FAKE_ACP, "utf8");
  if (process.platform === "win32") {
    const wrapper = join(directory, "fake-acp.cmd");
    writeFileSync(wrapper, `@echo off\r\n"${process.execPath}" "${script}" %*\r\n`, "utf8");
    return wrapper;
  }
  const wrapper = join(directory, "fake-acp.sh");
  writeFileSync(wrapper, `#!/bin/sh\nexec "${process.execPath}" "${script}" "$@"\n`, "utf8");
  chmodSync(wrapper, 0o755);
  return wrapper;
}

async function startFakeRelay() {
  const server = new WebSocketServer({ port: 0, host: "127.0.0.1" });
  await new Promise((resolve, reject) => {
    server.once("listening", resolve);
    server.once("error", reject);
  });
  let socket;
  let hello;
  let resolveBridgeReady;
  let rejectBridgeReady;
  const bridgeReady = new Promise((resolve, reject) => {
    resolveBridgeReady = resolve;
    rejectBridgeReady = reject;
  });
  const queued = [];
  const waiters = [];

  const deliver = (message) => {
    const index = waiters.findIndex((waiter) => waiter.predicate(message));
    if (index >= 0) {
      const [waiter] = waiters.splice(index, 1);
      clearTimeout(waiter.timer);
      waiter.resolve(message);
      return true;
    }
    return false;
  };

  server.on("connection", (ws) => {
    socket = ws;
    ws.on("error", () => {});
    ws.on("message", (raw) => {
      let message;
      try {
        message = JSON.parse(raw.toString());
      } catch {
        return;
      }
      if (message.type === "hello") {
        hello = message;
        ws.send(JSON.stringify({ type: "ready", role: "bridge", id: message.deviceId, deviceId: message.deviceId }));
        return;
      }
      if (message.type === "pairing.create") {
        const bridgePublicKey = String(message.bridgePublicKey || "");
        ws.send(JSON.stringify({
          type: "pairing.created",
          requestId: message.requestId,
          code: "E2EETEST",
          expiresAt: new Date(Date.now() + 5 * 60_000).toISOString(),
          e2ee: { version: 1, bridgePublicKey },
        }));
        resolveBridgeReady({ bridgePublicKey, hello });
        return;
      }
      if (!deliver(message)) queued.push(message);
    });
  });

  return {
    port: server.address().port,
    bridgeReady,
    send(message) {
      if (!socket || socket.readyState !== 1) throw new Error("fake relay has no open host socket");
      socket.send(JSON.stringify(message));
    },
    waitFor(predicate, timeoutMs = 5000) {
      const index = queued.findIndex(predicate);
      if (index >= 0) return Promise.resolve(queued.splice(index, 1)[0]);
      return new Promise((resolve, reject) => {
        const waiter = {
          predicate,
          resolve,
          timer: setTimeout(() => {
            const pending = waiters.indexOf(waiter);
            if (pending >= 0) waiters.splice(pending, 1);
            reject(new Error("timed out waiting for fake relay message"));
          }, timeoutMs),
        };
        waiters.push(waiter);
      });
    },
    async close() {
      for (const waiter of waiters.splice(0)) {
        clearTimeout(waiter.timer);
        waiter.reject(new Error("fake relay closed"));
      }
      rejectBridgeReady(new Error("fake relay closed"));
      bridgeReady.catch(() => {});
      for (const client of server.clients) client.terminate();
      await new Promise((resolve) => server.close(resolve));
    },
  };
}

test("Host 接受 E2EE 密封命令，并在密封信封里返回业务结果", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-host-e2ee-"));
  const relay = await startFakeRelay();
  const config = resolveHostConfig({
    _useDistribution: false,
    lanEnabled: false,
    relayUrl: `ws://127.0.0.1:${relay.port}/ws`,
    relayHttpUrl: `http://127.0.0.1:${relay.port}`,
    bridgeToken: "test-bridge-token",
    deviceId: "host-e2ee-test",
    deviceName: "E2EE 测试电脑",
    workspace: directory,
    command: writeFakeAcpCommand(directory),
    configFile: join(directory, "host.json"),
    identityFile: join(directory, "identity.json"),
    e2eeFile: join(directory, "e2ee.json"),
    log() {},
  }, {});
  config.statusPort = 0;
  const host = startHost(config);

  t.after(async () => {
    await host.stop();
    await relay.close();
    rmSync(directory, { recursive: true, force: true });
  });

  const { bridgePublicKey, hello } = await relay.bridgeReady;
  assert.equal(hello.name, config.deviceName);
  assert.equal(Object.hasOwn(hello, "hostname"), false);
  const persistedKeys = JSON.parse(readFileSync(config.e2eeFile, "utf8"));
  assert.equal(bridgePublicKey, persistedKeys.publicKey);

  const clientKeys = generateKeyPair();
  const clientId = "client-e2ee-1";
  const master = deriveSessionKey(
    clientKeys.privateKey,
    bridgePublicKey,
    `dsh-remote/e2ee/v1:${clientId}`,
  );
  const outbound = new SecureChannel(master, { context: `${clientId}/client-to-bridge` });
  const inbound = new SecureChannel(master, { context: `${clientId}/bridge-to-client` });

  relay.send({
    type: "client.opened",
    clientId,
    clientPublicKey: clientKeys.publicKey,
    e2eeVersion: 1,
  });
  relay.send({
    type: "sealed",
    clientId,
    envelope: outbound.seal({
      type: "command",
      requestId: "req-sealed",
      action: "ping",
      payload: { at: 42 },
    }),
  });

  const sealedResponse = await relay.waitFor(
    (message) => message.type === "sealed" && message.clientId === clientId,
  );
  const opened = inbound.open(sealedResponse.envelope);
  assert.equal(opened.type, "response");
  assert.equal(opened.requestId, "req-sealed");
  assert.equal(opened.error, undefined);
  assert.equal(opened.result.at, 42);

  relay.send({
    type: "sealed",
    clientId,
    envelope: outbound.seal({ type: "command", requestId: "info", action: "bridge.info" }),
  });
  const sealedInfo = await relay.waitFor(
    (message) => message.type === "sealed" && message.clientId === clientId,
  );
  const { result: info } = inbound.open(sealedInfo.envelope);
  assert.equal(info.deviceId, config.deviceId);
  assert.equal(info.name, config.deviceName);
  assert.equal(info.hostname, hostname());

  // E2EE 客户端发来的明文业务命令不能因为“已经解密”而被放行，也不能被误报为合法。
  relay.send({
    type: "command",
    clientId,
    requestId: "req-plain-from-secure",
    action: "ping",
    payload: {},
  });
  const plaintextRejection = await relay.waitFor(
    (message) => message.type === "sealed" && message.clientId === clientId,
  );
  const rejected = inbound.open(plaintextRejection.envelope);
  assert.equal(rejected.requestId, "req-plain-from-secure");
  assert.equal(rejected.error.code, "e2ee-required");

  // 旧配对（Relay 未绑定 E2EE 公钥）继续通过 legacy 明文路径工作。
  relay.send({ type: "client.opened", clientId: "legacy-client-1", e2eeVersion: 0 });
  relay.send({
    type: "command",
    clientId: "legacy-client-1",
    requestId: "req-legacy",
    action: "ping",
    payload: { at: 7 },
  });
  const legacyResponse = await relay.waitFor(
    (message) => message.type === "response" && message.requestId === "req-legacy",
  );
  assert.equal(legacyResponse.error, undefined);
  assert.equal(legacyResponse.result.at, 7);

  relay.send({
    type: "command",
    clientId: "legacy-client-1",
    requestId: "legacy-info",
    action: "bridge.info",
    payload: { secure: true },
  });
  const legacyInfo = await relay.waitFor(
    (message) => message.type === "response" && message.requestId === "legacy-info",
  );
  assert.equal(legacyInfo.result.name, config.deviceName);
  assert.equal(Object.hasOwn(legacyInfo.result, "hostname"), false);
});
