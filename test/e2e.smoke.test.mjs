import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { WebSocket } from "ws";

// 真实链路冒烟：真 Relay + 真 Bridge + 真 dsh（ACP）。默认跳过，因为它依赖本机
// 已安装的 dsh 与真实会话库；需要时用 DSH_E2E=1 运行。
//
//   DSH_E2E=1 node --test test/e2e.smoke.test.mjs
//
// 只做只读操作（bridge.info / ping / session.list），不会创建或修改任何 DSH 会话。
const admin = "e2e-secret-token";

/** 找到本机 dsh 可执行文件；Windows 上必须是 .cmd/.exe 才能直接 spawn。 */
function resolveDshCommand() {
  if (process.env.DSH_COMMAND) return process.env.DSH_COMMAND;
  const probe = spawnSync(process.platform === "win32" ? "where.exe" : "which", ["dsh"], { encoding: "utf8" });
  const lines = String(probe.stdout || "").split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  if (process.platform !== "win32") return lines[0] || "";
  return lines.find((line) => /\.(cmd|exe)$/i.test(line)) || "";
}

const dshCommand = resolveDshCommand();
const enabled = process.env.DSH_E2E === "1" && Boolean(dshCommand);
const skipReason = process.env.DSH_E2E !== "1" ? "设置 DSH_E2E=1 后运行" : "未找到本机 dsh（可用 DSH_COMMAND 指定）";

const waitFor = async (predicate, { timeout = 30_000, interval = 200, label = "condition" } = {}) => {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = await predicate();
    if (value) return value;
    await new Promise((resolve) => setTimeout(resolve, interval));
  }
  throw new Error(`等待超时：${label}`);
};

const waitMessage = (socket, predicate, timeout = 30_000) =>
  new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      cleanup();
      reject(new Error("message timeout"));
    }, timeout);
    const handler = (raw) => {
      const value = JSON.parse(raw.toString());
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

test("真实 Relay + Bridge + ACP 能配对并读取会话列表", { skip: !enabled && skipReason }, async () => {
  const scratch = await mkdtemp(join(tmpdir(), "dsh-smoke-"));
  const port = 21000 + Math.floor(Math.random() * 2000);
  const relayUrl = `ws://127.0.0.1:${port}/ws`;
  const relay = spawn(process.execPath, ["apps/relay/src/index.mjs"], {
    cwd: new URL("..", import.meta.url),
    env: { ...process.env, PORT: String(port), RELAY_ADMIN_TOKEN: admin, RELAY_HEARTBEAT_MS: "1000", RELAY_HEARTBEAT_MISS_LIMIT: "3" },
    stdio: ["ignore", "pipe", "pipe"]
  });
  let bridge;
  let client;
  try {
    await waitFor(
      async () => (await fetch(`http://127.0.0.1:${port}/health`).then((r) => r.ok).catch(() => false)),
      { label: "relay 启动" }
    );

    bridge = spawn(process.execPath, ["apps/bridge/src/index.mjs"], {
      cwd: new URL("..", import.meta.url),
      env: {
        ...process.env,
        RELAY_URL: relayUrl,
        RELAY_HTTP_URL: `http://127.0.0.1:${port}`,
        DSH_REMOTE_STATUS_PORT: String(port+3000),
        DSH_REMOTE_CONFIG: join(scratch,"host.json"),
        DSH_REMOTE_IDENTITY_FILE: join(scratch,"identity.json"),
        DSH_REMOTE_E2EE_FILE: join(scratch,"keys.json"),
        RELAY_ADMIN_TOKEN: admin,
        DSH_REMOTE_DEVICE_ID: "e2e-pc",
        DSH_REMOTE_DEVICE_NAME: "E2E 电脑",
        DSH_WORKSPACE: process.env.DSH_E2E_WORKSPACE || process.cwd(),
        DSH_COMMAND: dshCommand
      },
      stdio: ["ignore", "pipe", "pipe"]
    });
    bridge.stderr.resume();

    const device = await waitFor(
      async () => {
        const body = await fetch(`http://127.0.0.1:${port}/api/devices`, { headers: { authorization: `Bearer ${admin}` } }).then((r) => r.json()).catch(() => null);
        return body?.devices?.find((item) => item.deviceId === "e2e-pc");
      },
      { label: "bridge 上线" }
    );
    assert.equal(device.name, "E2E 电脑");

    const pairing = await fetch(`http://127.0.0.1:${port}/api/pairings`, {
      method: "POST",
      headers: { authorization: `Bearer ${admin}`, "content-type": "application/json" },
      body: JSON.stringify({ deviceId: "e2e-pc" })
    }).then((r) => r.json());
    assert.ok(pairing.code);
    const access = await fetch(`http://127.0.0.1:${port}/api/pairings/exchange`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ code: pairing.code })
    }).then((r) => r.json());
    assert.ok(access.token);
    assert.equal(access.device.name, "E2E 电脑");

    client = new WebSocket(`${relayUrl}?role=client&token=${access.token}`);
    // 协议要求客户端回 pong；不回会被 relay 在约 missLimit × heartbeat 后关闭。
    client.on("message", (raw) => {
      const value = JSON.parse(raw.toString());
      if (value.type === "ping") client.send(JSON.stringify({ type: "pong", at: value.at }));
    });
    await once(client, "open");
    client.send(JSON.stringify({ type: "hello", protocol: 1 }));
    const ready = await waitMessage(client, (value) => value.type === "ready");
    assert.equal(ready.role, "client");

    const command = async (action, payload = {}, timeout = 30_000) => {
      const requestId = `e2e-${Math.random().toString(36).slice(2)}`;
      client.send(JSON.stringify({ type: "command", requestId, action, payload }));
      const reply = await waitMessage(client, (value) => value.type === "response" && value.requestId === requestId, timeout);
      if (reply.error) throw new Error(`${action}: ${reply.error.code} ${reply.error.message}`);
      return reply.result;
    };

    const info = await command("bridge.info");
    assert.equal(info.deviceId, "e2e-pc");
    assert.ok(info.version);
    assert.equal(info.protocol, 1);
    assert.ok(info.acp?.name, "ACP 能力应可用");

    const pong = await command("ping", { at: 42 });
    assert.equal(pong.at, 42);
    assert.ok(pong.serverTime > 0);

    const list = await command("session.list", {}, 60_000);
    assert.ok(Array.isArray(list.items));
    assert.ok(list.items.length > 0, "本机应至少有 DSH 会话");
    const titled = list.items.filter((item) => item.title && item.title !== "新会话");
    assert.ok(titled.length > 0, "会话索引应补全真实标题");
    for (const item of list.items.slice(0, 5)) {
      assert.equal(typeof item.sessionId, "string");
      assert.equal(typeof item.updatedAt, "number");
    }

    // 心跳：等待若干个周期后连接必须仍然可用（客户端已回 pong）。
    await new Promise((resolve) => setTimeout(resolve, 3000));
    assert.equal(client.readyState, WebSocket.OPEN, "心跳后连接应保持打开");
    const again = await command("ping", { at: 43 });
    assert.equal(again.at, 43);
  } finally {
    client?.close();
    bridge?.kill();
    relay.kill();
    await rm(scratch, { recursive: true, force: true, maxRetries: 3 });
  }
});
