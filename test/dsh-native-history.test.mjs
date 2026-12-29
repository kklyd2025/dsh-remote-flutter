import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { zstdCompressSync } from "node:zlib";
import { DshNativeHistory, decodeFrames, decodeFramesWithRanges, summarizeNativeEvents } from "../apps/bridge/src/dsh-native-history.mjs";

const frame = (event) => zstdCompressSync(Buffer.from(`${JSON.stringify(event)}\n`));

test("decodes concatenated DSH zstd frames and projects a stable timeline", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-history-"));
  const directory = join(root, "sessions", "--repo--", "session-abc");
  await mkdir(directory, { recursive: true });
  const events = [
    { type: "session", version: 4, id: "abc", cwd: "D:/repo" },
    { type: "user/message", seq: 1, time: 1, data: { source: { kind: "runtime-context" }, content: [{ type: "text", text: "hidden" }] } },
    { type: "user/message", seq: 2, time: 2, data: { source: { kind: "user" }, content: [{ type: "text", text: "hello" }, { type: "image", mimeType: "image/png", data: "BwgJ", name: "prompt.png" }] } },
    { type: "assistant/message", seq: 3, time: 3, data: { message: { content: [{ type: "reasoning", text: "checking" }, { type: "text", text: "done" }, { type: "image", mimeType: "image/png", data: "AQID", name: "answer.png" }] } } },
    { type: "tool/call", seq: 4, time: 4, data: { callId: "c1", name: "bash", arguments: "{\"command\":\"test\"}" } },
    { type: "tool/result", seq: 5, time: 5, data: { message: { toolCallId: "c1", content: [{ type: "text", text: "ok" }, { type: "image", mimeType: "image/png", data: "BAUG", name: "tool.png" }], isError: false } } },
    { type: "turn/end", seq: 6, time: 6, data: {} }
  ];
  const compressed = Buffer.concat(events.map(frame));
  const file = join(directory, "session.v4.jsonl.zstd");
  await writeFile(file, compressed);
  try {
    assert.equal(decodeFrames(compressed).length, events.length);
    const timeline = await new DshNativeHistory(root).read("abc");
    assert.equal(timeline[0].text, "hello");
    assert.equal(timeline[0].content.some((item) => item.type === "image" && item.name === "prompt.png"), true);
    assert.equal(timeline.some((item) => item.update?.sessionUpdate === "agent_message_chunk"), true);
    assert.equal(timeline.some((item) => item.update?.toolCallId === "c1"), true);
    const assistant = timeline.find((item) => item.update?.sessionUpdate === "agent_message_chunk");
    assert.equal(assistant.update.atSeq, 6);
    assert.equal(assistant.update.messageId, "native-3-3");
    assert.equal(timeline[0].messageId, "native-2-2");
    const toolResult = timeline.find((item) => item.update?.sessionUpdate === "tool_call_update");
    assert.equal(assistant.update.content.some((item) => item.type === "image" && item.name === "answer.png"), true);
    assert.equal(toolResult.update.content.some((item) => item.type === "image" && item.name === "tool.png"), true);
    assert.equal(timeline.some((item) => item.text === "hidden"), false);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("截断帧会被跳过：只把完整帧计入事件与覆盖区间", () => {
  const complete = [frame({ type: "user/message", time: 1, data: { source: { kind: "user" }, content: [{ type: "text", text: "一" }] } }), frame({ type: "user/message", time: 2, data: { source: { kind: "user" }, content: [{ type: "text", text: "二" }] } })];
  const truncated = frame({ type: "user/message", time: 3, data: { source: { kind: "user" }, content: [{ type: "text", text: "三" }] } });
  const buffer = Buffer.concat([...complete, truncated.subarray(0, truncated.length - 6)]);

  const { events, frames, ranges, starts } = decodeFramesWithRanges(buffer);
  assert.equal(starts.length, 3, "三个帧起点都应被识别");
  assert.equal(frames.length, 2, "被截断的尾帧不应算作完整帧");
  assert.equal(ranges.length, 2);
  assert.deepEqual(events.map((event) => event.time), [1, 2]);
  assert.equal(ranges[1].end, complete[0].length + complete[1].length, "覆盖区间应止于最后一个完整帧的末尾");
});

test("损坏或缺失的日志返回空历史而不是抛错", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-history-"));
  const directory = join(root, "sessions", "--repo--", "session-broken");
  await mkdir(directory, { recursive: true });
  await writeFile(join(directory, "session.v4.jsonl.zstd"), Buffer.from("definitely not zstd"));
  try {
    const history = new DshNativeHistory(root);
    assert.deepEqual(await history.read("session-broken"), []);
    assert.deepEqual(await history.read("session-unknown"), []);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("read 支持限制返回条目数与读取字节数", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-history-"));
  const directory = join(root, "sessions", "--repo--", "session-many");
  await mkdir(directory, { recursive: true });
  const events = Array.from({ length: 40 }, (_, index) => ({ type: "user/message", seq: index + 1, time: index + 1, data: { source: { kind: "user" }, content: [{ type: "text", text: `第 ${index} 条` }] } }));
  await writeFile(join(directory, "session.v4.jsonl.zstd"), Buffer.concat(events.map(frame)));
  try {
    const history = new DshNativeHistory(root);
    const limited = await history.read("session-many", { limit: 3 });
    assert.deepEqual(limited.map((item) => item.text), ["第 37 条", "第 38 条", "第 39 条"]);
    const tail = await history.read("session-many", { maxBytes: 200 });
    assert.ok(tail.length > 0 && tail.length < events.length, `只应读取尾部帧，实际 ${tail.length} 条`);
    assert.equal(tail[tail.length - 1].text, "第 39 条");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("原生日志把内部工具名映射为桌面端中文活动，并保留计划更新与总数", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-history-"));
  const directory = join(root, "sessions", "--repo--", "session-tools");
  await mkdir(directory, { recursive: true });
  const events = [
    {
      type: "todo/write",
      seq: 1,
      time: 1,
      data: {
        todos: [
          { content: "检查实现", status: "completed" },
          { content: "运行测试", status: "in_progress" }
        ]
      }
    },
    {
      type: "tool/call",
      seq: 2,
      time: 2,
      data: { callId: "c-pwsh", name: "pwsh", arguments: JSON.stringify({ command: "npm test", description: "运行测试" }) }
    },
    { type: "tool/result", seq: 3, time: 3, data: { message: { toolCallId: "c-pwsh", content: [{ type: "text", text: "ok" }], isError: false } } },
    { type: "tool/call", seq: 4, time: 4, data: { callId: "c-read", name: "read", arguments: JSON.stringify({ file_path: "README.md" }) } },
    { type: "tool/call", seq: 5, time: 5, data: { callId: "c-edit", name: "apply_patch", arguments: JSON.stringify({ input: "*** Begin Patch" }) } }
  ];
  await writeFile(join(directory, "session.v4.jsonl.zstd"), Buffer.concat(events.map(frame)));
  try {
    const history = new DshNativeHistory(root);
    const snapshot = await history.readWithTotal("session-tools", { limit: 4 });
    assert.equal(snapshot.total, 5, "limit 只裁剪返回窗口，不应丢失完整总数");
    assert.equal(snapshot.entries.length, 4);
    assert.equal(snapshot.entries[0].update.title, "执行命令");

    const all = (await history.readWithTotal("session-tools", { limit: 0 })).entries;
    assert.equal(all[0].update.sessionUpdate, "plan");
    assert.equal(all[0].update.entries.length, 2);
    assert.equal(all[0].update.entries[1].status, "in_progress");
    const calls = all.filter((item) => item.update?.sessionUpdate === "tool_call");
    assert.deepEqual(calls.map((item) => item.update.title), ["执行命令", "读取文件", "修改文件"]);
    assert.deepEqual(calls.map((item) => item.update.kind), ["execute", "read", "edit"]);
    assert.deepEqual(calls.map((item) => item.update.name), ["pwsh", "read", "apply_patch"]);
    assert.equal(calls[0].update.content.command, "npm test");

    const result = all.find((item) => item.update?.sessionUpdate === "tool_call_update");
    assert.equal(result.update.toolCallId, "c-pwsh");
    assert.equal(result.update.status, "completed");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("原生日志生成桌面端同款的运行状态、轮次用量与重试行", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-native-progress-"));
  const directory = join(root, "sessions", "--repo--", "session-progress");
  await mkdir(directory, { recursive: true });
  const events = [
    { type: "turn/start", seq: 1, time: 1000, data: { turn: 1 } },
    { type: "request/context", seq: 2, time: 1010, data: { provider: "opencode", model: "deepseek-v4.1-flash", contextWindow: 1000000 } },
    { type: "assistant/message", seq: 3, time: 2000, data: { message: { source: { provider: "opencode", model: "deepseek-v4.1-flash" }, content: [{ type: "text", text: "一" }] }, usage: { inputTokens: 100, outputTokens: 20, totalTokens: 220, cacheReadTokens: 100 } } },
    { type: "llm/retry", seq: 4, time: 3000, data: { retryId: "r1", retry: 2, maxRetries: 5, delayMs: 491.4, failure: { code: "TRANSPORT" } } },
    { type: "llm/retry-started", seq: 5, time: 3500, data: { retryId: "r1", retry: 2 } },
    { type: "assistant/message", seq: 6, time: 4000, data: { message: { source: { provider: "opencode", model: "deepseek-v4.1-flash" }, content: [{ type: "text", text: "二" }] }, usage: { inputTokens: 200, outputTokens: 30, totalTokens: 430, cacheReadTokens: 200 } } },
  ];
  await writeFile(join(directory, "session.v4.jsonl.zstd"), Buffer.concat(events.map(frame)));
  try {
    const snapshot = await new DshNativeHistory(root).readWithTotal("session-progress");
    assert.equal(snapshot.meta.running, true);
    assert.equal(snapshot.meta.turnStartedAt, 1000);
    assert.equal(snapshot.meta.turns, 1);
    assert.equal(snapshot.meta.steps, 2);
    assert.equal(snapshot.meta.turnSteps, 2);
    assert.equal(snapshot.meta.turnTokens, 650);
    assert.equal(snapshot.meta.turnOutputTokens, 50);
    assert.equal(snapshot.meta.retries, 1);
    assert.equal(snapshot.meta.provider, "opencode");
    assert.equal(snapshot.meta.model, "deepseek-v4.1-flash");
    assert.equal(snapshot.meta.contextWindow, 1000000);
    assert.equal(snapshot.meta.contextRemainingPercent, 100);
    assert.equal(snapshot.meta.usage.totalTokens, 430);
    const retry = snapshot.entries.find((item) => item.update?.sessionUpdate === "model_retry");
    assert.ok(retry, "llm/retry 应投影为桌面端重试行");
    assert.equal(retry.update.retry, 2);
    assert.equal(retry.update.maxRetries, 5);
    assert.equal(Math.round(retry.update.delayMs), 491);
    assert.equal(retry.update.reason, "TRANSPORT");
    assert.equal(retry.at, 3000);
    // llm/retry-started 只是同一条重试的执行状态，不应生成重复行。
    assert.equal(snapshot.entries.filter((item) => item.update?.sessionUpdate === "model_retry").length, 1);

    const ended = summarizeNativeEvents([...events, { type: "turn/end", seq: 7, time: 5000, data: { turn: 1 } }]);
    assert.equal(ended.running, false);
    assert.equal(ended.turnStartedAt, null);
    assert.equal(ended.turnSteps, 2);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
