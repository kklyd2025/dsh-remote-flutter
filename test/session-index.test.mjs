import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, writeFile, appendFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { zstdCompressSync } from "node:zlib";
import { SessionIndex } from "../apps/bridge/src/session-index.mjs";

// 每个事件一帧，复刻 DSH 追加写入的多帧 zstd 日志。
const frame = (event) => zstdCompressSync(Buffer.from(`${JSON.stringify(event)}\n`));
const log = (events) => Buffer.concat(events.map(frame));

async function makeRoot() { return mkdtemp(join(tmpdir(), "dsh-session-index-")); }

async function writeSession(root, workspace, directory, events) {
  const target = join(root, "sessions", workspace, directory);
  await mkdir(target, { recursive: true });
  const file = join(target, "session.v4.jsonl.zstd");
  await writeFile(file, Buffer.isBuffer(events) ? events : log(events));
  return file;
}

test("session index derives title, times and origin from DSH zstd logs", async () => {
  const root = await makeRoot();
  try {
    await writeSession(root, "--repo--", "session-aaa", [
      { type: "session", version: 4, id: "session-aaa", createdAt: 1000, cwd: "D:\\repo", origin: "user" },
      { type: "user/message", seq: 1, time: 1100, data: { source: { kind: "runtime-context" }, content: [{ type: "text", text: "ignored" }] } },
      { type: "user/message", seq: 2, time: 1200, data: { source: { kind: "user" }, content: [{ type: "text", text: "把 PSD 转成 Spine 骨骼" }] } },
      { type: "session/title", seq: 3, time: 1300, data: { title: "把 PSD 转成 Spine 骨骼", source: { kind: "fallback" } } },
      { type: "session/title", seq: 4, time: 1400, data: { title: "PSD 转 Spine 骨骼动画", source: { kind: "provider" } } },
      { type: "assistant/message", seq: 5, time: 5000, data: { message: { content: [{ type: "text", text: "好的" }] } } }
    ]);
    // 裸 uuid 目录 + 无标题事件：回退到首条用户消息前 40 字。
    const long = "这是一条很长很长的第一条用户消息用来验证标题回退策略是否正确工作谢谢配合";
    await writeSession(root, "--repo--", "bbb", [
      { type: "session", version: 4, id: "bbb", createdAt: 2000, cwd: "D:\\repo", origin: "subagent" },
      { type: "user/message", seq: 1, time: 2100, data: { source: { kind: "user" }, content: [{ type: "text", text: long }] } }
    ]);
    // 只有 session 事件：标题回退为 新会话。
    await writeSession(root, "--repo--", "session-ccc", [
      { type: "session", version: 4, id: "session-ccc", createdAt: 3000, cwd: "D:\\repo" }
    ]);

    const index = new SessionIndex({ root, ttlMs: 0, fillBudgetMs: 0 });
    const items = await index.list();
    assert.equal(items.length, 3);
    const byId = new Map(items.map((item) => [item.sessionId, item]));

    const aaa = byId.get("session-aaa");
    assert.equal(aaa.title, "PSD 转 Spine 骨骼动画"); // 后出现的 provider 标题胜出
    assert.equal(aaa.id, "session-aaa");
    assert.equal(aaa.cwd, "D:\\repo");
    assert.equal(aaa.createdAt, 1000);
    assert.equal(aaa.updatedAt, 5000); // 最大事件 time，而不是 mtime
    assert.equal(aaa.origin, "user");
    assert.equal(aaa.messageCount, 2); // 只统计用户消息与助手消息
    assert.equal(aaa.preview, "把 PSD 转成 Spine 骨骼");
    assert.equal(aaa.historySource, "dsh-native");

    const bbb = byId.get("session-bbb"); // 裸 uuid 归一化为 ACP 的 session-<uuid>
    assert.equal(bbb.title, long.slice(0, 40));
    assert.equal(bbb.origin, "subagent");
    assert.equal(bbb.createdAt, 2000);

    const ccc = byId.get("session-ccc");
    assert.equal(ccc.title, "新会话");
    assert.equal(ccc.messageCount, 0);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("session index caches by mtime+size and refreshes after an append", async () => {
  const root = await makeRoot();
  try {
    const file = await writeSession(root, "--repo--", "session-cache", [
      { type: "session", version: 4, id: "session-cache", createdAt: 1000, cwd: "D:\\repo" },
      { type: "user/message", seq: 1, time: 1100, data: { source: { kind: "user" }, content: [{ type: "text", text: "第一条" }] } },
      { type: "session/title", seq: 2, time: 1200, data: { title: "初始标题" } }
    ]);
    const index = new SessionIndex({ root, ttlMs: 0, fillBudgetMs: 0 });
    const first = await index.list();
    assert.equal(first[0].title, "初始标题");
    const readsAfterFirst = index.metrics.reads;
    assert.ok(readsAfterFirst > 0);

    const second = await index.list();
    assert.equal(second[0].title, "初始标题");
    assert.equal(index.metrics.reads, readsAfterFirst, "未变更的文件不应重新解码");
    assert.equal(index.metrics.cacheHits, 1);

    // 追加新帧：标题、时间、消息数都应更新。
    const info = await stat(file);
    await appendFile(file, log([
      { type: "assistant/message", seq: 3, time: 9000, data: { message: { content: [{ type: "text", text: "回复" }] } } },
      { type: "session/title", seq: 4, time: 9100, data: { title: "更新后的标题" } }
    ]));
    const after = await stat(file);
    assert.ok(after.size > info.size);

    const third = await index.list();
    assert.equal(third[0].title, "更新后的标题");
    assert.equal(third[0].updatedAt, 9100);
    assert.equal(third[0].messageCount, 2);
    assert.ok(index.metrics.reads > readsAfterFirst);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("session index survives corrupt logs and falls back to file mtime", async () => {
  const root = await makeRoot();
  try {
    const file = await writeSession(root, "--repo--", "session-broken", Buffer.from("not a zstd frame at all"));
    const index = new SessionIndex({ root, ttlMs: 0, fillBudgetMs: 0 });
    const items = await index.list();
    assert.equal(items.length, 1);
    assert.equal(items[0].title, "新会话");
    const info = await stat(file);
    assert.equal(items[0].updatedAt, info.mtimeMs);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("session index fills the middle of a large log incrementally", async () => {
  const root = await makeRoot();
  try {
    const events = [{ type: "session", version: 4, id: "session-big", createdAt: 1000, cwd: "D:\\repo" }];
    for (let index = 0; index < 40; index++) {
      events.push({ type: "assistant/message", seq: index + 1, time: 2000 + index, data: { message: { content: [{ type: "text", text: `步骤 ${index}` }] } } });
    }
    events.push({ type: "session/title", seq: 50, time: 4000, data: { title: "中间才出现的标题" } });
    for (let index = 0; index < 40; index++) {
      events.push({ type: "assistant/message", seq: 51 + index, time: 5000 + index, data: { message: { content: [{ type: "text", text: `收尾 ${index}` }] } } });
    }
    const file = await writeSession(root, "--repo--", "session-big", events);
    const size = (await stat(file)).size;

    // fillBudgetMs: 0 = 不限时，每次 list 至少推进一个 chunk，调用次数上限由文件大小推导，不依赖时序。
    const chunkBytes = 512;
    const index = new SessionIndex({ root, ttlMs: 0, headBytes: 1024, tailBytes: 512, chunkBytes, fillBudgetMs: 0 });
    const coveredBytes = () => index.entries.get(file).covered.reduce((total, range) => total + (range[1] - range[0]), 0);
    const maxCalls = Math.ceil(size / chunkBytes) + 8;

    let items = await index.list();
    assert.equal(items[0].title, "新会话"); // 头尾都不含标题
    assert.equal(items[0].statsComplete, false);

    let calls = 1;
    let covered = coveredBytes();
    while (!items[0].statsComplete && calls < maxCalls) {
      items = await index.list();
      calls++;
      const next = coveredBytes();
      assert.ok(next >= covered, `第 ${calls} 次 list 的覆盖区间不应回退`);
      covered = next;
    }
    assert.equal(items[0].statsComplete, true, `${maxCalls} 次调用内应覆盖完整日志，实际覆盖 ${covered}/${size} 字节`);
    assert.equal(items[0].title, "中间才出现的标题");
    assert.equal(items[0].messageCount, 80);
    assert.equal(items[0].updatedAt, 5039);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("session index returns nothing when the sessions root is absent", async () => {
  const root = await makeRoot();
  try {
    const index = new SessionIndex({ root, ttlMs: 0 });
    assert.deepEqual(await index.list(), []);
    assert.equal(await index.get("session-missing"), undefined);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("索引增量跟随桌面轮次启停", async () => {
  const root = await makeRoot();
  try {
    const file = await writeSession(root, "repo", "session-test", [{ type: "turn/start", seq: 10 }]);
    const index = new SessionIndex({ root });
    assert.equal((await index.list())[0].running, true);
    await appendFile(file, frame({ type: "turn/end", seq: 12 }));
    assert.equal((await index.list())[0].running, false);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("裸 UUID 以日志头为准，前缀查询仍可命中同一会话", async t => {
  const root = await makeRoot();
  t.after(() => rm(root, { recursive: true, force: true }));
  const id = "a0000000-0000-4000-8000-000000000123";
  await writeSession(root, "--repo--", id, [
    { type: "session", version: 4, id, createdAt: 100, cwd: "D:\\repo" },
    { type: "turn/start", time: 200, seq: 1 }
  ]);
  const index = new SessionIndex({ root });
  const [item] = await index.list();
  assert.equal(item.sessionId, id);
  assert.equal(item.id, id);
  assert.equal((await index.get("session-" + id)).updatedAt, 200);
  assert.equal((await index.get(id)).running, true);
});
