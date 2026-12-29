import test from "node:test";
import assert from "node:assert/strict";
import { mergeSessions, normalizeSessions, selectPermission, sortSessions } from "../apps/bridge/src/protocol.mjs";

test("normalizes ACP session/list without exposing its wire shape", () => {
  const rows = normalizeSessions({ sessions: [{ sessionId: "s1", cwd: "D:/repo", title: "Work" }] }, new Set(["s1"]));
  assert.deepEqual(rows, [{ sessionId: "s1", id: "s1", cwd: "D:/repo", title: "Work", running: true }]);
});

test("permission selection is fail closed", () => {
  const options = [
    { optionId: "allow-once", kind: "allow_once" },
    { optionId: "reject-once", kind: "reject_once" }
  ];
  assert.equal(selectPermission(options, { allow: true }).outcome.optionId, "allow-once");
  assert.equal(selectPermission([], { allow: true }).outcome.outcome, "cancelled");
});

test("mergeSessions 用索引补全 ACP 只有 sessionId/cwd 的条目", () => {
  const items = mergeSessions({
    acpRows: [{ sessionId: "session-a", cwd: "D:/repo" }, { sessionId: "session-b", cwd: "D:/repo" }],
    indexEntries: [
      { id: "session-a", sessionId: "session-a", title: "把 PSD 转成 Spine", cwd: "D:/repo", createdAt: 1000, updatedAt: 5000, origin: "user", messageCount: 12, preview: "把 PSD…", historySource: "dsh-native" }
    ],
    activeIds: new Set(["session-b"])
  });
  const byId = new Map(items.map((item) => [item.sessionId, item]));
  const a = byId.get("session-a");
  assert.equal(a.title, "把 PSD 转成 Spine");
  assert.equal(a.updatedAt, 5000);
  assert.equal(a.historySource, "dsh-native");
  assert.equal(a.running, false);
  const b = byId.get("session-b");
  assert.equal(b.title, "新会话");
  assert.equal(b.historySource, "acp");
  assert.equal(b.running, true);
});

test("mergeSessions 在索引没有 cwd 时用 ACP 的 cwd 兜底", () => {
  const [item] = mergeSessions({
    acpRows: [{ sessionId: "session-a", cwd: "D:/repo" }],
    indexEntries: [{ id: "session-a", sessionId: "session-a", title: "标题", updatedAt: 1, historySource: "dsh-native" }]
  });
  assert.equal(item.cwd, "D:/repo");
  assert.equal(item.title, "标题");
});

test("sortSessions 让 pinned 优先，其次 updatedAt 降序", () => {
  const items = [
    { sessionId: "a", updatedAt: 300 },
    { sessionId: "b", updatedAt: 100, pinned: true },
    { sessionId: "c", updatedAt: 900 },
    { sessionId: "d", createdAt: 200 }
  ];
  assert.deepEqual(sortSessions(items).map((item) => item.sessionId), ["b", "c", "a", "d"]);
});
