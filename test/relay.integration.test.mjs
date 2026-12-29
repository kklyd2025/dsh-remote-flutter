import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { WebSocket } from "ws";

const ADMIN = "integration-secret";

const waitMessage = (socket, predicate, timeout = 5000) =>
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

const waitClose = (socket, timeout = 5000) =>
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

/** 启动真实进程（PORT=0 由内核分配随机端口），从启动日志里取回实际端口。 */
const startRelayProcess = async () => {
  const relay = spawn(process.execPath, ["apps/relay/src/index.mjs"], {
    cwd: new URL("..", import.meta.url),
    env: {
      ...process.env,
      PORT: "0",
      RELAY_HOST: "127.0.0.1",
      RELAY_ADMIN_TOKEN: ADMIN,
      RELAY_HEARTBEAT_MS: "20000",
      RELAY_HEARTBEAT_MISS_LIMIT: "2"
    },
    stdio: ["ignore", "pipe", "pipe"]
  });
  let stderr = "";
  relay.stderr.on("data", (chunk) => {
    stderr += chunk.toString();
  });
  const port = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`relay 启动超时：${stderr}`)), 10000);
    let buffer = "";
    relay.stdout.on("data", (chunk) => {
      buffer += chunk.toString();
      const match = buffer.match(/listening on :(\d+)/);
      if (!match) return;
      clearTimeout(timer);
      resolve(Number(match[1]));
    });
    relay.once("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`relay 提前退出（code=${code}）：${stderr}`));
    });
  });
  return { relay, port, http: `http://127.0.0.1:${port}`, ws: `ws://127.0.0.1:${port}` };
};

test("relay 端到端：配对、路由、健康检查、离线广播与 token 注销", async (t) => {
  const { relay, http, ws } = await startRelayProcess();
  let bridge;
  let mobile;
  t.after(async () => {
    try {
      bridge?.terminate();
      mobile?.terminate();
    } catch {
      // 已关闭
    }
    if (relay.exitCode === null && relay.signalCode === null) {
      relay.kill();
      await once(relay, "exit").catch(() => {});
    }
  });

  // 1. bridge 握手：hello 带 protocol，ready 回 device 详情。
  bridge = new WebSocket(`${ws}/ws?role=bridge&token=${ADMIN}`);
  await once(bridge, "open");
  const bridgeReady = waitMessage(bridge, (value) => value.type === "ready");
  bridge.send(JSON.stringify({ type: "hello", protocol: 1, deviceId: "pc-1", name: "工作电脑", platform: "win32 · ACP v1" }));
  const bridgeIdentity = await bridgeReady;
  assert.equal(bridgeIdentity.role, "bridge");
  assert.equal(bridgeIdentity.deviceId, "pc-1");
  assert.equal(typeof bridgeIdentity.id, "string");
  assert.equal(bridgeIdentity.device.name, "工作电脑");
  assert.equal(typeof bridgeIdentity.device.connectedAt, "number");

  // 2. 配对 + 交换，两个响应都必须带 device。
  const pairResponse = await fetch(`${http}/api/pairings`, {
    method: "POST",
    headers: { authorization: `Bearer ${ADMIN}`, "content-type": "application/json" },
    body: JSON.stringify({ deviceId: "pc-1" })
  });
  assert.equal(pairResponse.status, 200);
  const pairing = await pairResponse.json();
  assert.equal(pairing.device.deviceId, "pc-1");
  assert.equal(pairing.device.name, "工作电脑");
  assert.equal(typeof pairing.code, "string");

  const exchangeResponse = await fetch(`${http}/api/pairings/exchange`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ code: pairing.code })
  });
  assert.equal(exchangeResponse.status, 200);
  const access = await exchangeResponse.json();
  assert.equal(access.deviceId, "pc-1");
  assert.equal(access.device.platform, "win32 · ACP v1");
  assert.equal(typeof access.token, "string");

  // 3. client 握手：hello 带 protocol，ready 回 deviceId 与 device。
  mobile = new WebSocket(`${ws}/ws?role=client&token=${access.token}`);
  await once(mobile, "open");
  const mobileReady = waitMessage(mobile, (value) => value.type === "ready");
  mobile.send(JSON.stringify({ type: "hello", protocol: 1 }));
  const clientIdentity = await mobileReady;
  assert.equal(clientIdentity.role, "client");
  assert.equal(clientIdentity.deviceId, "pc-1");
  assert.equal(clientIdentity.device.deviceId, "pc-1");
  assert.equal(typeof clientIdentity.id, "string");

  // 4. 命令转发：relay → bridge 追加 clientId，bridge → relay → client。
  mobile.send(JSON.stringify({ type: "command", requestId: "r1", action: "session.follow", payload: { sessionId: "session-1" } }));
  const routed = await waitMessage(bridge, (value) => value.requestId === "r1");
  assert.equal(routed.action, "session.follow");
  assert.equal(routed.clientId, clientIdentity.id);
  bridge.send(JSON.stringify({ type: "response", clientId: routed.clientId, requestId: "r1", result: { subscribed: true } }));
  const response = await waitMessage(mobile, (value) => value.requestId === "r1");
  assert.deepEqual(response.result, { subscribed: true });

  // 5. 健康检查：协议版本、设备与客户端计数，且不泄露 token。
  const healthText = await (await fetch(`${http}/health`)).text();
  assert.equal(healthText.includes(ADMIN), false);
  assert.equal(healthText.includes(access.token), false);
  const health = JSON.parse(healthText);
  assert.equal(health.ok, true);
  assert.equal(health.protocol, 1);
  assert.equal(health.devicesOnline, 1);
  assert.equal(health.clientsConnected, 1);
  assert.equal(healthText.includes("pc-1"), false);
  assert.equal(healthText.includes("工作电脑"), false);

  // 6. 设备 token 自检。
  const sessionResponse = await fetch(`${http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(sessionResponse.status, 200);
  assert.equal((await sessionResponse.json()).deviceId, "pc-1");

  // 7. bridge 断开 → 该设备所有客户端收到 bridge.status offline。
  const statusMessage = waitMessage(mobile, (value) => value.type === "bridge.status");
  bridge.close();
  const status = await statusMessage;
  assert.equal(status.acp, "offline");
  assert.equal(status.message, "目标电脑已离线");

  // 8. 设备离线时命令回结构化错误（不再是裸字符串）。
  mobile.send(JSON.stringify({ type: "command", requestId: "r2", action: "session.list" }));
  const offline = await waitMessage(mobile, (value) => value.requestId === "r2");
  assert.equal(offline.type, "response");
  assert.deepEqual(offline.error, { code: "device-offline", message: "目标电脑当前离线" });

  // 9. 注销 token 会断开该 token 建立的连接。
  const clientClosed = waitClose(mobile);
  const revoked = await fetch(`${http}/api/session`, { method: "DELETE", headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(revoked.status, 200);
  assert.deepEqual(await revoked.json(), { revoked: true });
  const closeEvent = await clientClosed;
  assert.equal(closeEvent.code, 1008);
  assert.equal(closeEvent.reason, "session-revoked");

  const afterRevoke = await fetch(`${http}/api/session`, { headers: { authorization: `Bearer ${access.token}` } });
  assert.equal(afterRevoke.status, 401);
});

// Windows 上 process.kill 会直接终止进程、无法投递 SIGTERM，所以只在类 Unix 环境验证。
test("SIGTERM 触发优雅退出（exit code 0）", { skip: process.platform === "win32" }, async () => {
  const { relay } = await startRelayProcess();
  const closed = once(relay, "exit");
  relay.kill("SIGTERM");
  const [code] = await closed;
  assert.equal(code, 0);
});
