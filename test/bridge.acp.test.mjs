import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AcpClient, spawnAcp } from "../apps/bridge/src/acp-client.mjs";

// 假 ACP 进程：只实现 initialize，用于验证超时、退出与关闭语义（不启动真实 dsh）。
const fakeSource = `import { createInterface } from "node:readline";
const mode = process.argv[2] || "ok";
const write = (message) => process.stdout.write(JSON.stringify(message) + "\\n");
if (mode === "stubborn") setInterval(() => {}, 1000);
createInterface({ input: process.stdin }).on("line", (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (message.id === undefined) return;
  if (message.method === "initialize") {
    write({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: 1, seenClientCapabilities: message.params.clientCapabilities, agentInfo: { name: "fake-acp", version: "0.0.0" }, agentCapabilities: { sessionCapabilities: { close: {}, list: {}, resume: {} } } } });
    return;
  }
  if (mode === "silent" || mode === "stubborn") return;
  if (mode === "die") process.exit(3);
  write({ jsonrpc: "2.0", id: message.id, result: { ok: true } });
});
`;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitUntil(predicate, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await sleep(20);
  }
  return false;
}

async function fakeAcp(mode) {
  const directory = await mkdtemp(join(tmpdir(), "dsh-acp-fake-"));
  const script = join(directory, "fake-acp.mjs");
  await writeFile(script, fakeSource, "utf8");
  return { directory, script, mode };
}

test("ACP requests time out with acp-timeout and clear pending state", async () => {
  const fake = await fakeAcp("silent");
  // 客户端默认超时给足（避免机器繁忙时 initialize 被误判超时），超时行为用单次请求的 timeoutMs 验证。
  const client = new AcpClient({ command: process.execPath, args: [fake.script, fake.mode], timeoutMs: 10_000 });
  try {
    const capabilities = await client.start();
    assert.equal(capabilities.agentInfo.name, "fake-acp");
    assert.deepEqual(capabilities.seenClientCapabilities, {
      plan: {},
      subagents: {},
      elicitation: { form: {} },
      session: { notices: {}, compaction: {}, cursors: {} },
      _meta: {
        jetbrains: {
          air: { version: 1, capabilities: ["sessionRewind"] }
        }
      }
    });
    await assert.rejects(client.request("session/list", {}, { timeoutMs: 120 }), (error) => error.code === "acp-timeout");
    assert.equal(client.pending.size, 0);
  } finally {
    await client.close();
    await rm(fake.directory, { recursive: true, force: true });
  }
});

test("ACP form elicitation is answered through the client handler and URL mode fails closed", async () => {
  const writes = [];
  const client = new AcpClient();
  client.child = {
    stdin: {
      writable: true,
      write: (line) => writes.push(JSON.parse(line))
    }
  };
  client.onElicitation = async (params) => ({
    action: "accept",
    content: { strategy: params.requestedSchema.properties.strategy.default }
  });

  client.handleLine(JSON.stringify({
    jsonrpc: "2.0",
    id: 41,
    method: "elicitation/create",
    params: {
      sessionId: "session-a",
      mode: "form",
      message: "选择方案",
      requestedSchema: {
        type: "object",
        properties: { strategy: { type: "string", default: "balanced" } }
      }
    }
  }));
  await sleep(0);
  assert.deepEqual(writes.shift(), {
    jsonrpc: "2.0",
    id: 41,
    result: { action: "accept", content: { strategy: "balanced" } }
  });

  client.handleLine(JSON.stringify({
    jsonrpc: "2.0",
    id: 42,
    method: "elicitation/create",
    params: { mode: "url", url: "https://example.invalid/connect" }
  }));
  assert.deepEqual(writes.shift(), {
    jsonrpc: "2.0",
    id: 42,
    error: { code: -32602, message: "Only form elicitation is supported" }
  });
  client.child = undefined;
});

test("ACP cancellation notification dismisses an outstanding permission request", async () => {
  const writes = [];
  const cancellations = [];
  let resolvePermission;
  const client = new AcpClient();
  client.child = {
    stdin: {
      writable: true,
      write: (line) => writes.push(JSON.parse(line))
    }
  };
  client.onPermission = () => new Promise((resolve) => { resolvePermission = resolve; });
  client.onRequestCancelled = (request) => {
    cancellations.push(request);
    resolvePermission({ outcome: { outcome: "cancelled" } });
  };

  client.handleLine(JSON.stringify({
    jsonrpc: "2.0",
    id: 51,
    method: "session/request_permission",
    params: { sessionId: "session-a", title: "运行测试？", options: [] }
  }));
  assert.equal(client.inbound.has("51"), true);
  client.handleLine(JSON.stringify({
    jsonrpc: "2.0",
    method: "$/cancel_request",
    params: { id: 51 }
  }));
  await sleep(0);

  assert.equal(cancellations.length, 1);
  assert.equal(cancellations[0].method, "session/request_permission");
  assert.equal(cancellations[0].requestId, 51);
  assert.deepEqual(writes.shift(), {
    jsonrpc: "2.0",
    id: 51,
    result: { outcome: { outcome: "cancelled" } }
  });
  assert.equal(client.inbound.size, 0);
  client.child = undefined;
});

test("session/prompt has no timeout but is interrupted when the process exits", async () => {
  const fake = await fakeAcp("silent");
  const client = new AcpClient({ command: process.execPath, args: [fake.script, fake.mode], timeoutMs: 10_000 });
  try {
    await client.start();
    const settled = client.request("session/prompt", {}, { timeoutMs: 0 }).then(() => "resolved", (error) => error);
    const state = await Promise.race([settled.then((value) => (typeof value === "string" ? value : "rejected")), sleep(300).then(() => "pending")]);
    assert.equal(state, "pending", "长任务请求不应被默认超时打断");
    await client.close();
    const outcome = await settled;
    assert.equal(outcome.code, "acp-exited");
  } finally {
    await client.close();
    await rm(fake.directory, { recursive: true, force: true });
  }
});

test("ACP process exit fails pending requests with acp-exited and reports failed status", async () => {
  const fake = await fakeAcp("die");
  const statuses = [];
  const client = new AcpClient({ command: process.execPath, args: [fake.script, fake.mode], timeoutMs: 5000 });
  client.onStatus = (status) => statuses.push(status);
  try {
    await client.start();
    assert.deepEqual(statuses.map((status) => status.acp), ["ready"]);
    await assert.rejects(client.request("session/list", {}), (error) => error.code === "acp-exited");
    assert.equal(await waitUntil(() => statuses.some((status) => status.acp === "failed")), true);
    assert.equal(client.running, false);
  } finally {
    await client.close();
    await rm(fake.directory, { recursive: true, force: true });
  }
});

test("a missing ACP command fails the start with acp-exited instead of hanging", async () => {
  const client = new AcpClient({ command: join(tmpdir(), `dsh-acp-missing-${Date.now()}.exe`), args: [], timeoutMs: 2000 });
  await assert.rejects(client.start(), (error) => error.code === "acp-exited");
  assert.equal(client.running, false);
});

test("close() ends stdin first and kills a stubborn child after the grace window", async () => {
  const fake = await fakeAcp("stubborn");
  const client = new AcpClient({ command: process.execPath, args: [fake.script, fake.mode], timeoutMs: 10_000, closeGraceMs: 150 });
  try {
    await client.start();
    const startedAt = Date.now();
    await client.close();
    const elapsed = Date.now() - startedAt;
    assert.ok(elapsed >= 140, `应等待优雅退出窗口，实际 ${elapsed}ms`);
    assert.ok(elapsed < 3000, `不应无限等待，实际 ${elapsed}ms`);
    assert.equal(client.running, false);
  } finally {
    await rm(fake.directory, { recursive: true, force: true });
  }
});

test("Windows .cmd commands are launched through ComSpec without shell:true", { skip: process.platform !== "win32" }, async () => {
  const fake = await fakeAcp("ok");
  const command = join(fake.directory, "fake-acp.cmd");
  await writeFile(command, `@echo off\r\n"${process.execPath}" "${fake.script}" %*\r\n`, "utf8");
  const client = new AcpClient({ command, args: ["ok"], timeoutMs: 5000 });
  try {
    const capabilities = await client.start();
    assert.equal(capabilities.agentInfo.name, "fake-acp");
    assert.deepEqual(await client.request("session/list", {}), { ok: true });
  } finally {
    await client.close();
    await rm(fake.directory, { recursive: true, force: true });
  }
});

test("spawnAcp keeps plain executables on the direct spawn path", () => {
  const child = spawnAcp(process.execPath, ["--version"], { cwd: tmpdir() });
  return new Promise((resolve, reject) => {
    child.once("error", reject);
    child.once("exit", (code) => {
      assert.equal(code, 0);
      resolve();
    });
  });
});
