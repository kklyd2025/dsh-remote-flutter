import test from "node:test";
import assert from "node:assert/strict";
import { appendFile, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { zstdCompressSync } from "node:zlib";
import { Bridge } from "../apps/bridge/src/bridge-server.mjs";
import { DshNativeHistory } from "../apps/bridge/src/dsh-native-history.mjs";

const frame = (event) => zstdCompressSync(Buffer.from(`${JSON.stringify(event)}\n`));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(predicate, timeoutMs = 2500) {
  const started = Date.now();
  while (!predicate()) {
    if (Date.now() - started > timeoutMs) throw new Error("timed out waiting for condition");
    await sleep(15);
  }
}

function createBusyAcp() {
  return {
    requests: [],
    capabilities: {
      protocolVersion: 1,
      agentInfo: { name: "busy-fake-acp", version: "1.0.0" },
      agentCapabilities: {
        promptCapabilities: { image: false },
        sessionCapabilities: { resume: {}, list: {}, close: {} }
      }
    },
    async request(method, params) {
      this.requests.push({ method, params });
      if (method === "session/list") return { sessions: [] };
      if (method === "session/resume") {
        throw Object.assign(new Error("会话正被另一个 dsh 进程写入"), { code: -32603 });
      }
      return {};
    },
    notify() {},
    onUpdate() {},
    onPermission: async () => ({ outcome: { outcome: "cancelled" } }),
    onStatus() {}
  };
}

test("只读会话跟随 DSH 原生日志增量，把桌面端新动作实时广播为 acp.update", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-sync-"));
  const directory = join(root, "sessions", "--repo--", "session-live");
  await mkdir(directory, { recursive: true });
  const file = join(directory, "session.v4.jsonl.zstd");
  await writeFile(file, Buffer.concat([
    frame({
      type: "user/message",
      time: 1,
      data: { source: { kind: "user" }, content: [{ type: "text", text: "桌面端发的消息" }] }
    }),
    frame({
      type: "assistant/message",
      time: 1.5,
      data: { message: { content: [{ type: "reasoning", text: "之前思考" }, { type: "text", text: "之前回复" }] } }
    }),
    frame({
      type: "tool/call",
      time: 2,
      data: { callId: "c1", name: "pwsh", arguments: JSON.stringify({ command: "npm test" }) }
    })
  ]));

  const messages = [];
  const bridge = new Bridge({
    acp: createBusyAcp(),
    send: (message) => messages.push(message),
    workspace: root,
    deviceId: "office-pc",
    name: "工作电脑",
    platform: "win32",
    approvalTimeoutMs: 0,
    history: { append: async () => {}, read: async () => [] },
    // 故意用很小的 limit/maxBytes：follow 返回尾部窗口，但增量游标必须从完整
    // 条目数开始，否则会把窗口内的旧事件重复广播。
    nativeHistory: new DshNativeHistory(root, { limit: 2, maxBytes: 100 }),
    sessionIndex: { list: async () => [], get: async () => undefined },
    sessionState: { get: async () => ({}), update: async (sessionId, patch) => ({ sessionId, ...patch }) },
    notify: async () => {},
    nativeWatchIntervalMs: 20
  });
  t.after(async () => {
    await bridge.close();
    await rm(root, { recursive: true, force: true });
  });

  const originalWrite = process.stderr.write;
  process.stderr.write = () => true;
  let follow;
  try {
    follow = await bridge.execute({
      action: "session.follow",
      clientId: "phone-1",
      payload: { sessionId: "session-live" }
    });
  } finally {
    process.stderr.write = originalWrite;
  }
  assert.equal(follow.resumable, false);
  assert.equal(follow.readOnlyReason, "session-busy");
  assert.equal(follow.nativeState.running, false);
  assert.equal(follow.nativeState.steps, 1);
  assert.equal(follow.history.length, 2);
  assert.equal(follow.history[0].update.sessionUpdate, "agent_message_chunk");
  assert.equal(follow.historySource, "dsh-native");
  assert.equal(bridge.nativeWatchers.has("session-live"), true);
  assert.equal(messages.some((message) => message.type === "acp.update"), false, "初始快照不应重复广播成实时更新");
  await sleep(60);

  // 桌面端继续运行：新增思考、回复、工具调用和用户消息，均应被增量跟随。
  await appendFile(file, Buffer.concat([
    frame({
      type: "assistant/message",
      time: 3,
      data: { message: { content: [{ type: "reasoning", text: "先运行测试" }, { type: "text", text: "正在验证" }] } }
    }),
    frame({
      type: "user/message",
      time: 4,
      data: { source: { kind: "user" }, content: [{ type: "text", text: "手机与电脑同步" }] }
    }),
    frame({
      type: "tool/call",
      time: 5,
      data: { callId: "c2", name: "read", arguments: JSON.stringify({ file_path: "README.md" }) }
    })
  ]));

  await waitFor(() => messages.filter((message) => message.type === "acp.update").length >= 4);
  const updates = messages.filter((message) => message.type === "acp.update");
  assert.deepEqual(updates.map((message) => message.update.sessionUpdate).slice(0, 4), [
    "agent_thought_chunk",
    "agent_message_chunk",
    "user_message",
    "tool_call"
  ]);
  assert.equal(updates[0].update.content.text, "先运行测试");
  assert.equal(updates[2].update.content[0].text, "手机与电脑同步");
  assert.equal(updates[3].update.title, "读取文件");
  assert.equal(updates[3].update.kind, "read");
  assert.equal(updates[3].update.name, "read");
  const stateUpdate = updates.find((message) => message.update.sessionUpdate === "native_state");
  assert.ok(stateUpdate, "native_state 应在运行状态/步数变化时实时广播");
  assert.equal(stateUpdate.update.steps, 2);
  assert.equal(stateUpdate.update.running, false);
  assert.deepEqual(updates.map((message) => message.updateSeq).slice(0, 4), [1, 2, 3, 4], "跟随补发的更新也必须有严格递增序号");
  assert.equal(messages.some((message) => message.type === "queue.update"), true);

  // 最后一个订阅者离开后停止跟随，不再轮询/广播旧会话。
  bridge.pruneClient("phone-1");
  assert.equal(bridge.nativeWatchers.size, 0);
  const before = messages.filter((message) => message.type === "acp.update").length;
  await appendFile(file, frame({
    type: "tool/result",
    time: 6,
    data: { message: { toolCallId: "c2", content: [{ type: "text", text: "done" }], isError: false } }
  }));
  await sleep(80);
  assert.equal(messages.filter((message) => message.type === "acp.update").length, before, "退订后不应继续推送");
});
