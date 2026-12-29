import test from "node:test";
import { desktopServices } from "../apps/bridge/src/desktop-services.mjs";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, writeFile, rm } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { Bridge, historyPage, mergeSupplementalHistory } from "../apps/bridge/src/bridge-server.mjs";

const packageVersion = JSON.parse(await readFile(new URL("../apps/bridge/package.json", import.meta.url), "utf8")).version;

function createFakeAcp({ sessions = [], capabilities, prompt, configOptions = [], availableCommands = [] } = {}) {
  const requests = [];
  let activeConfigOptions = structuredClone(configOptions);
  return {
    requests,
    // 与真实 dsh 的 initialize 返回同形：能力挂在 agentCapabilities 下。
    capabilities: capabilities || {
      protocolVersion: 1,
      agentInfo: { name: "deepseek-harness-acp", version: "0.0.1" },
      agentCapabilities: { promptCapabilities: { image: false }, sessionCapabilities: { close: {}, list: {}, resume: {} } }
    },
    async request(method, params, options) {
      requests.push({ method, params, options });
      if (method === "session/list") return { sessions };
      if (method === "session/new") return { sessionId: "session-new", cwd: params.cwd, configOptions: activeConfigOptions, availableCommands };
      if (method === "session/resume") return { configOptions: activeConfigOptions, availableCommands };
      if (method === "session/set_config_option") {
        activeConfigOptions = activeConfigOptions.map((item) =>
          (item.id || item.configId) === params.configId ? { ...item, currentValue: params.value } : item
        );
        return { configOptions: activeConfigOptions };
      }
      if (method === "session/prompt" && prompt) return prompt(params);
      return {};
    },
    notify(method, params) { requests.push({ method, params, notification: true }); },
    onUpdate: () => {},
    onPermission: async () => ({ outcome: { outcome: "cancelled" } }),
    onStatus: () => {}
  };
}

function createBridge(options = {}) {
  const messages = [];
  const acp = options.acp || createFakeAcp(options.acpOptions);
  const bridge = new Bridge({
    acp,
    send: (message) => messages.push(message),
    workspace: options.workspace || tmpdir(),
    deviceId: "office-pc",
    name: "工作电脑",
    platform: "win32 · ACP v1",
    approvalTimeoutMs: 0,
    history: { append: async () => {}, read: async () => [] },
    nativeHistory: { read: async () => [] },
    sessionIndex: { list: async () => [], get: async () => undefined },
    sessionState: { get: async () => ({}), update: async (sessionId, patch) => ({ sessionId, ...patch }) },
    notify: async () => {},
    ...options
  });
  return { bridge, messages, acp };
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

test("长会话分页按数量及字节限制，追加不改变边界，历史改写拒绝旧游标", () => {
  const rows = Array.from({ length: 1045 }, (_, i) => ({ at: i, kind: "user", text: "测试" + i }));
  const all = historyPage("s", rows);
  assert.deepEqual(all.history, rows);
  assert.equal(all.historyCursor, undefined);
  let page = historyPage("s", rows, 400, undefined, 5000);
  assert.ok(page.history.length < 400);
  const copy = [...page.history];
  const first = page.historyCursor;
  rows.push({ at: rows.length, kind: "user", text: "追加" });
  while (page.historyCursor) {
    page = historyPage("s", rows, 400, page.historyCursor, 5000);
    copy.unshift(...page.history);
  }
  assert.deepEqual(copy, rows.slice(0, -1));
  assert.throws(() => historyPage("other", rows, 400, first), { code: "history-changed" });
  rows.shift();
  assert.throws(() => historyPage("s", rows, 400, first), { code: "history-changed" });
});

test("加密中继优先返回小首屏，翻页无重复无遗漏，直连仍返回原窗口", async t => {
  const rows = Array.from({length:1045}, (_,at) => ({kind:"user",at,text:"中".repeat(950)}));
  const {bridge} = createBridge({
    isSecure: id => id === "phone" || id === "lan:phone",
    nativeHistory: {limit:1600, readWithTotal:async () => ({entries:rows,total:rows.length})}
  });
  t.after(() => bridge.close());
  const follow = clientId => bridge.execute({action:"session.follow",clientId,payload:{sessionId:"s"}});
  const first = await follow("phone");
  assert.ok(first.historyCursor);
  assert.ok(Buffer.byteLength(JSON.stringify(first.history)) <= 192 * 1024);
  const all = [...first.history];
  let cursor = first.historyCursor;
  while (cursor) {
    const page = await bridge.execute({action:"session.history",clientId:"phone",payload:{sessionId:"s",cursor}});
    assert.ok(page.history.length && Buffer.byteLength(JSON.stringify(page.history)) <= 384 * 1024);
    assert.notEqual(page.historyCursor,cursor);
    all.unshift(...page.history);
    cursor = page.historyCursor;
  }
  assert.deepEqual(all,rows);
  for (const id of ["lan:phone", "legacy"]) assert.deepEqual((await follow(id)).history,rows);
});

test("模型目录阻塞时首屏仍返回；重连能收到配置，旧订阅不再接收", async t => {
  let release;
  const slow = new Promise(resolve => { release = resolve; });
  const options = [{id:"desktop.model",currentValue:"test"}];
  const {bridge,messages} = createBridge({
    isSecure: () => true,
    desktop:{cwd:() => tmpdir(), modelKey:() => "test", options:async () => {await slow; return options;}},
    nativeHistory:{read:async () => [{kind:"user",text:"hello"}]}
  });
  t.after(() => bridge.close());
  const follow = clientId => bridge.execute({action:"session.follow",clientId,payload:{sessionId:"s"}});
  const result = await follow("old");
  assert.equal(result.history[0].text,"hello");
  await follow("other");
  bridge.pruneClient("old");
  release();
  await new Promise(setImmediate);
  const configs = () => messages.filter(m => m.type === "session.config.update");
  assert.deepEqual(configs().map(m => m.clientId),["other"]);
  assert.deepEqual(configs()[0].items,options);
  await follow("new");
  await new Promise(setImmediate);
  assert.ok(configs().some(m => m.clientId==="new"));
});

test("仅订阅本会话的加密手机能翻页，翻页不再 resume 或转移订阅", async t => {
  const rows = Array.from({length: 7}, (_, at) => ({at, kind: "user", text: String(at)}));
  const {bridge, acp} = createBridge({
    isSecure: id => id === "phone",
    nativeHistory: {limit: 3, readWithTotal: async () => ({entries:rows,total:rows.length})}
  });
  t.after(() => bridge.close());
  const result = await bridge.execute({action:"session.follow",clientId:"phone",payload:{sessionId:"s"}});
  assert.deepEqual(result.history,rows.slice(4));
  const count=acp.requests.length;
  const read = (cursor, clientId = "phone", sessionId = "s") =>
    bridge.execute({action:"session.history", clientId, payload:{sessionId,cursor}});
  await assert.rejects(read(result.historyCursor,"guest"), {code:"history-unavailable"});
  await assert.rejects(read(result.historyCursor,"phone","other"), {code:"history-unavailable"});
  const middle = await read(result.historyCursor);
  assert.deepEqual(middle.history,rows.slice(1,4));
  assert.deepEqual(await read(middle.historyCursor),{history:rows.slice(0,1)});
  assert.equal(acp.requests.length, count);
  assert.deepEqual(bridge.subscribersOf("s"), ["phone"]);
  bridge.pruneClient("phone");
  await assert.rejects(read(result.historyCursor), {code:"history-unavailable"});
});

test("ACP 通用内部错误不代表锁定，缺少模型服务商时保留历史且可以重试", async t => {
  const { bridge, acp } = createBridge({nativeHistory:{read:async()=>[{kind:"user",text:"history"}]}});
  t.after(() => bridge.close());
  const follow = () => bridge.execute({action:"session.follow",clientId:"phone",payload:{sessionId:"retry"}});
  for (const [details, reason] of [
    ['no adapter registered for provider "opencode"', "session-provider-missing"],
    ["unexpected failure", "session-resume-failed"],
    ["session already locked by another process", "session-busy"],
  ]) {
    acp.request = async () => {throw Object.assign(new Error("Internal error"), {code:-32603,data:{details}});};
    const result = await follow();
    assert.equal(result.readOnlyReason, reason);
    assert.equal(result.resumable, false);
    assert.equal(result.history.length, 1);
  }
  acp.request = async () => ({});
  assert.equal((await follow()).resumable,true);
});

test("两端并发恢复相同会话只调用一次 ACP resume", async t => {
  const {bridge, acp} = createBridge();
  t.after(() => bridge.close());
  let resumes = 0;
  acp.request = async method => {
    if (method === "session/resume") { resumes++; await sleep(10); }
    return {};
  };
  const replies = await Promise.all(["phone","tablet"].map(clientId =>
    bridge.execute({action:"session.follow",clientId,payload:{sessionId:"same"}})));
  assert.ok(replies.every(r => r.resumable));
  assert.equal(resumes,1);
});

test("bridge.info 返回设备、版本与 ACP 能力", async () => {
  const { bridge } = createBridge();
  const info = await bridge.execute({ action: "bridge.info", clientId: "c1" });
  assert.equal(info.deviceId, "office-pc");
  assert.equal(info.name, "工作电脑");
  assert.equal(info.platform, "win32 · ACP v1");
  assert.equal(info.protocol, 1);
  assert.equal(info.version, packageVersion, "version 必须与 apps/bridge/package.json 一致");
  assert.deepEqual(info.acp, { name: "deepseek-harness-acp", version: "0.0.1", protocolVersion: 1 });
  assert.deepEqual(info.capabilities, { resume: true, close: true, list: true, fork: false, promptEdit: false, steer: false, queueStart: true, images: false });
});

test("session.fork 仅在 ACP 明确提供能力时调用并登记真实分支", async () => {
  const unsupported = createBridge();
  await assert.rejects(
    unsupported.bridge.execute({ action: "session.fork", payload: { sessionId: "source" } }),
    (error) => error.code === "session-fork-unsupported"
  );
  assert.equal(unsupported.acp.requests.some((item) => item.method === "session/fork"), false);

  const acp = createFakeAcp({
    capabilities: {
      protocolVersion: 1,
      agentInfo: { name: "forking-acp", version: "1.0" },
      agentCapabilities: {
        promptCapabilities: { image: false },
        sessionCapabilities: { close: {}, list: {}, resume: {}, fork: {} }
      }
    }
  });
  acp.request = async (method, params) => {
    acp.requests.push({ method, params });
    if (method === "session/fork") return { sessionId: "forked-session", configOptions: [], availableCommands: [] };
    if (method === "session/list") return { sessions: [] };
    return {};
  };
  const states = [];
  const supported = createBridge({
    acp,
    sessionIndex: {
      list: async () => [],
      get: async () => ({ sessionId: "source", cwd: tmpdir(), title: "原会话" })
    },
    sessionState: {
      get: async () => ({}),
      update: async (sessionId, patch) => { states.push({ sessionId, patch }); return patch; }
    }
  });
  const result = await supported.bridge.execute({
    action: "session.fork",
    payload: { sessionId: "source", cursorId: "cursor-3" }
  });
  assert.equal(result.sessionId, "forked-session");
  assert.equal(result.forkedFrom, "source");
  assert.equal(acp.requests.find((item) => item.method === "session/fork").params.cursorId, "cursor-3");
  assert.deepEqual(states.at(-1), {
    sessionId: "forked-session",
    patch: { forkedFrom: "source", title: "分支 · 原会话", mobileDesktop: false }
  });
  assert.equal(supported.bridge.info().capabilities.fork, true);
});

test("会话创建拒绝工作区和受控 worktree 之外的 cwd", async () => {
  const root = join(tmpdir(), "dsh-remote-boundary");
  const { bridge, acp } = createBridge({ workspace: root, worktreeRoot: `${root}-worktrees` });
  await assert.rejects(
    bridge.execute({ action: "session.create", payload: { cwd: dirname(root) } }),
    (error) => error.code === "path-outside-workspace"
  );
  assert.equal(acp.requests.some((item) => item.method === "session/new"), false);

  const allowed = join(root, "project-a");
  const created = await bridge.execute({ action: "session.create", payload: { cwd: allowed } });
  assert.equal(created.cwd, allowed);
  assert.equal(acp.requests.at(-1).params.cwd, allowed);
});

test("ping 原样回传 at 并附 serverTime", async () => {
  const { bridge } = createBridge();
  const result = await bridge.execute({ action: "ping", payload: { at: 1700000000000 } });
  assert.equal(result.at, 1700000000000);
  assert.ok(Number.isInteger(result.serverTime) && result.serverTime > 0);
  const empty = await bridge.execute({ action: "ping" });
  assert.equal(empty.at, null);
});

test("多个客户端订阅同一会话时都收到更新，且重复 follow 幂等", async () => {
  const { bridge, messages } = createBridge();
  const followed = await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-x" } });
  assert.equal(followed.subscribed, true);
  assert.equal(followed.transport, "acp-v1");
  assert.deepEqual(followed.queue, { running: false, items: [] });
  assert.equal(followed.session.id, "session-x");
  await bridge.execute({ action: "session.follow", clientId: "phone-b", payload: { sessionId: "session-x" } });

  messages.length = 0;
  await bridge.handleUpdate({ sessionId: "session-x", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "hi" } } });
  const updates = messages.filter((message) => message.type === "acp.update");
  assert.deepEqual(updates.map((message) => message.clientId).sort(), ["phone-a", "phone-b"]);

  // 同一 clientId 再 follow 另一个会话时只保留新订阅（幂等替换）。
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-y" } });
  messages.length = 0;
  await bridge.handleUpdate({ sessionId: "session-x", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "again" } } });
  assert.deepEqual(messages.filter((message) => message.type === "acp.update").map((message) => message.clientId), ["phone-b"]);

  // relay 转发 client.closed 时清理订阅。
  bridge.pruneClient("phone-b");
  messages.length = 0;
  await bridge.handleUpdate({ sessionId: "session-x", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "third" } } });
  assert.equal(messages.filter((message) => message.type === "acp.update").length, 0);
});

test("ACP notice 只实时广播不写入恢复历史，compaction 更新仍持久化", async () => {
  const appended = [];
  const { bridge, messages } = createBridge({
    history: {
      append: async (sessionId, entry) => appended.push({ sessionId, entry }),
      read: async () => []
    }
  });
  await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-events" }
  });
  messages.length = 0;

  await bridge.handleUpdate({
    sessionId: "session-events",
    update: { sessionUpdate: "notice", level: "warning", message: "凭据即将过期" }
  });
  assert.equal(messages.some((message) => message.type === "acp.update"), true);
  assert.deepEqual(appended, []);

  await bridge.handleUpdate({
    sessionId: "session-events",
    update: {
      sessionUpdate: "compaction_update",
      compactionId: "compact-1",
      status: "in_progress"
    }
  });
  assert.equal(appended.length, 1);
  assert.equal(appended[0].sessionId, "session-events");
  assert.equal(appended[0].entry.update.sessionUpdate, "compaction_update");
});

test("session.follow 补发历史读取窗口内的 ACP 更新且随后切换到实时订阅", async () => {
  let releaseHistory;
  let historyStartedResolve;
  const historyStarted = new Promise((resolve) => { historyStartedResolve = resolve; });
  const historyGate = new Promise((resolve) => { releaseHistory = resolve; });
  const { bridge, messages } = createBridge({
    nativeHistory: {
      read: async () => {
        historyStartedResolve();
        await historyGate;
        return [{ kind: "user", text: "已有历史" }];
      }
    }
  });

  const following = bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-race" }
  });
  await historyStarted;
  await bridge.handleUpdate({
    sessionId: "session-race",
    update: {
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "读取历史期间完成" }
    }
  });
  assert.equal(messages.some((message) => message.type === "acp.update"), false);
  releaseHistory();
  const followed = await following;
  assert.equal(followed.catchUpUpdates.length, 1);
  assert.equal(followed.catchUpUpdates[0].updateSeq, 1);
  assert.equal(followed.catchUpUpdates[0].update.content.text, "读取历史期间完成");

  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-race",
    update: {
      sessionUpdate: "agent_message_chunk",
      content: { type: "text", text: "订阅后的实时更新" }
    }
  });
  const live = messages.find((message) => message.type === "acp.update");
  assert.equal(live.updateSeq, 2);
  assert.equal(live.update.content.text, "订阅后的实时更新");
});

test("ACP 会话配置按能力透传，且只能设置 agent 明确提供的值", async () => {
  const { bridge, acp, messages } = createBridge({
    acpOptions: {
      configOptions: [{
        id: "mode",
        name: "工作模式",
        category: "mode",
        type: "select",
        currentValue: "code",
        options: [
          { value: "code", name: "Code" },
          { value: "plan", name: "Plan" }
        ]
      }]
    }
  });
  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-options" }
  });
  assert.equal(followed.configOptions[0].category, "mode");
  assert.equal(followed.configOptions[0].currentValue, "code");

  const changed = await bridge.execute({
    action: "session.config.set",
    clientId: "phone-a",
    payload: { sessionId: "session-options", configId: "mode", value: "plan" }
  });
  assert.equal(changed.items[0].currentValue, "plan");
  assert.deepEqual(
    acp.requests.find((item) => item.method === "session/set_config_option").params,
    { sessionId: "session-options", configId: "mode", value: "plan" }
  );
  assert.equal(messages.at(-1).type, "session.config.update");

  await assert.rejects(
    bridge.execute({
      action: "session.config.set",
      payload: { sessionId: "session-options", configId: "mode", value: "invented" }
    }),
    (error) => error.code === "config-option-invalid"
  );
});

test("ACP 动态 Slash Commands 随 follow 恢复并实时替换", async () => {
  const { bridge, messages } = createBridge({
    acpOptions: {
      availableCommands: [
        { name: "compact", description: "压缩上下文" },
        { type: "command", name: "/review", description: "运行审查", input: { hint: "范围" } },
        { type: "unknown", name: "hidden", description: "未知命令类型" },
        { name: "bad command", description: "非法名称" }
      ]
    }
  });
  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-commands" }
  });
  assert.deepEqual(followed.availableCommands, [
    { name: "compact", description: "压缩上下文", inputHint: "", acceptsInput: false },
    { name: "review", description: "运行审查", inputHint: "范围", acceptsInput: true }
  ]);

  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-commands",
    update: {
      sessionUpdate: "available_commands_update",
      availableCommands: [{ name: "fork", description: "派生会话" }]
    }
  });
  const update = messages.find((item) => item.type === "session.commands.update");
  assert.deepEqual(update.items, [
    { name: "fork", description: "派生会话", inputHint: "", acceptsInput: false }
  ]);
});

test("ACP v1 在 resume 响应前发布的命令不会被缺省响应清空", async () => {
  const acp = createFakeAcp();
  const { bridge } = createBridge({ acp });
  acp.request = async (method, params) => {
    if (method === "session/resume") {
      await acp.onUpdate({
        sessionId: params.sessionId,
        update: {
          sessionUpdate: "available_commands_update",
          availableCommands: [{ name: "compact", description: "压缩上下文" }]
        }
      });
      return {};
    }
    return method === "session/list" ? { sessions: [] } : {};
  };

  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-v1-race" }
  });
  assert.equal(followed.availableCommands[0].name, "compact");
});

test("ACP usage_update 规范化后随断线恢复快照补发", async () => {
  const { bridge, messages } = createBridge();
  await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-usage" }
  });
  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-usage",
    update: {
      sessionUpdate: "usage_update",
      used: 53000,
      size: 200000,
      cost: { amount: 0.045, currency: "USD" }
    }
  });
  assert.deepEqual(messages.find((item) => item.type === "session.usage.update").usage, {
    used: 53000,
    size: 200000,
    cost: { amount: 0.045, currency: "USD" }
  });

  const restored = await bridge.execute({
    action: "session.follow",
    clientId: "phone-b",
    payload: { sessionId: "session-usage" }
  });
  assert.equal(restored.usage.used, 53000);
  assert.equal(restored.usage.size, 200000);

  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-usage",
    update: { sessionUpdate: "usage_update", used: 64000, size: 200000 }
  });
  assert.deepEqual(messages.find((item) => item.type === "session.usage.update").usage, {
    used: 64000,
    size: 200000,
    cost: { amount: 0.045, currency: "USD" }
  }, "省略 cost 时保留 ACP v2 patch 之前的累计成本");

  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-usage",
    update: { sessionUpdate: "usage_update", used: 65000, size: 200000, cost: null }
  });
  assert.deepEqual(messages.find((item) => item.type === "session.usage.update").usage, {
    used: 65000,
    size: 200000
  }, "cost: null 显式清空累计成本");

  messages.length = 0;
  await bridge.handleUpdate({
    sessionId: "session-usage",
    update: { sessionUpdate: "usage_update", used: -1, size: 0 }
  });
  assert.equal(messages.some((item) => item.type === "session.usage.update"), false);
});

test("ACP 子任务与 state_update 驱动 follow 快照和 activity 真实状态", async () => {
  const { bridge, messages, acp } = createBridge({
    workspace: "D:\\repo",
    acpOptions: {
      sessions: [{ sessionId: "session-parent", cwd: "D:\\repo", title: "父任务" }]
    }
  });
  await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-parent" }
  });
  messages.length = 0;

  await bridge.handleUpdate({
    sessionId: "session-parent",
    update: {
      sessionUpdate: "subagent_update",
      sessionId: "session-child",
      title: "测试调查",
      description: "定位失败用例",
      cwd: "D:\\repo",
      capabilities: { cancel: {} },
      state: { state: "running" }
    }
  });
  const roster = messages.find((item) => item.type === "session.subagents.update");
  assert.equal(roster.items[0].sessionId, "session-child");
  assert.equal(roster.items[0].state.state, "running");

  await bridge.handleUpdate({
    sessionId: "session-child",
    update: { sessionUpdate: "state_update", state: "requires_action" }
  });
  const latestRoster = messages.filter((item) => item.type === "session.subagents.update").at(-1);
  assert.equal(latestRoster.sessionId, "session-parent");
  assert.equal(latestRoster.items[0].state.state, "requires_action");

  await bridge.handleUpdate({
    sessionId: "session-child",
    update: {
      sessionUpdate: "agent_message_chunk",
      messageId: "child-message-1",
      content: { type: "text", text: "发现失败来自时区边界" }
    }
  });
  const childUpdate = messages.find((item) =>
    item.type === "acp.child.update" && item.update?.messageId === "child-message-1"
  );
  assert.equal(childUpdate.sessionId, "session-parent");
  assert.equal(childUpdate.childSessionId, "session-child");

  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-b",
    payload: { sessionId: "session-parent" }
  });
  assert.equal(followed.subagents[0].title, "测试调查");
  assert.equal(followed.subagents[0].state.state, "requires_action");
  assert.equal(followed.subagentUpdates.some((item) => item.update.messageId === "child-message-1"), true);

  const activity = await bridge.execute({ action: "activity.list" });
  const parent = activity.items.find((item) => item.sessionId === "session-parent");
  assert.equal(parent.status, "waiting_approval");
  assert.equal(parent.subagents[0].capabilities.cancel != null, true);

  const permission = bridge.handlePermission({
    sessionId: "session-child",
    toolCall: { toolCallId: "child-tool" },
    options: [{ optionId: "allow-child", kind: "allow_once" }]
  });
  const childApproval = messages.find((item) =>
    item.event?.event === "approval/request" && item.event.request?.childSessionId === "session-child"
  );
  assert.equal(childApproval.sessionId, "session-parent");
  await bridge.execute({
    action: "event.answer",
    payload: { eventId: childApproval.event.eventId, optionId: "allow-child" }
  });
  assert.equal((await permission).outcome.optionId, "allow-child");

  assert.deepEqual(await bridge.execute({
    action: "subagent.cancel",
    payload: { parentSessionId: "session-parent", sessionId: "session-child" }
  }), { cancelled: true });
  assert.equal(acp.requests.some((item) =>
    item.notification === true && item.method === "session/cancel" && item.params.sessionId === "session-child"
  ), true);
  await assert.rejects(
    bridge.execute({
      action: "subagent.cancel",
      payload: { parentSessionId: "session-parent", sessionId: "unknown-child" }
    }),
    (error) => error.code === "subagent-not-found"
  );

  await bridge.handleUpdate({
    sessionId: "session-parent",
    update: { sessionUpdate: "state_update", state: "running", background: ["session-child"] }
  });
  const runtime = messages.find((item) => item.type === "session.state.update");
  assert.equal(runtime.state.state, "running");
  assert.deepEqual(runtime.state.background, ["session-child"]);
});

test("审批请求超时自动取消并广播 event/cancel", async () => {
  const { bridge, messages } = createBridge({ approvalTimeoutMs: 40 });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-x" } });
  messages.length = 0;
  const outcome = await bridge.handlePermission({ sessionId: "session-x", options: [{ optionId: "allow-once", kind: "allow_once" }], toolCall: { toolCallId: "c1" } });
  assert.equal(outcome.outcome.outcome, "cancelled");
  const request = messages.find((message) => message.event?.event === "approval/request");
  const cancel = messages.find((message) => message.event?.type === "cancel");
  assert.ok(request, "应先发出审批卡片");
  assert.equal(request.sessionId, "session-x");
  assert.ok(cancel, "超时后应广播取消");
  assert.equal(cancel.event.eventId, request.event.eventId);
  assert.equal(bridge.permissions.size, 0);
});

test("同一 eventId 回答一次成功，再答返回 permission-expired", async () => {
  const { bridge, messages } = createBridge();
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-x" } });
  await bridge.execute({ action: "session.follow", clientId: "phone-b", payload: { sessionId: "session-x" } });
  messages.length = 0;
  const pending = bridge.handlePermission({ sessionId: "session-x", options: [{ optionId: "allow-once", kind: "allow_once" }, { optionId: "reject-once", kind: "reject_once" }] });
  const eventId = messages.find((message) => message.event?.event === "approval/request").event.eventId;

  assert.deepEqual(await bridge.execute({ action: "event.answer", clientId: "phone-b", payload: { eventId, allow: true } }), { answered: true });
  assert.equal((await pending).outcome.optionId, "allow-once");
  // 另一个客户端应移除同一张卡片
  const cancel = messages.find((message) => message.event?.type === "cancel");
  assert.equal(cancel.event.eventId, eventId);
  assert.equal(cancel.clientId, "phone-a");

  await assert.rejects(bridge.execute({ action: "event.answer", clientId: "phone-b", payload: { eventId, allow: true } }), (error) => error.code === "permission-expired");
});

test("ACP v2 审批保留标题、说明、命令上下文和自定义选项，并响应上游撤销", async () => {
  const { bridge, messages } = createBridge();
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-permission-v2" } });
  messages.length = 0;

  const selected = bridge.handlePermission({
    sessionId: "session-permission-v2",
    _acpRequestId: 71,
    title: "运行完整测试？",
    description: "将运行项目的发布前测试套件。",
    subject: {
      type: "command",
      command: "npm run verify -- --full",
      cwd: "D:\\repo"
    },
    options: [
      { optionId: "allow-once", name: "仅本次允许", kind: "allow_once" },
      { optionId: "_review-first", name: "先查看配置", kind: "_inspect" }
    ]
  });
  const request = messages.find((message) => message.event?.event === "approval/request");
  assert.equal(request.event.request.title, "运行完整测试？");
  assert.equal(request.event.request.description, "将运行项目的发布前测试套件。");
  assert.deepEqual(request.event.request.subject, {
    type: "command",
    command: "npm run verify -- --full",
    cwd: "D:\\repo"
  });
  assert.deepEqual(request.event.request.options.map((item) => item.optionId), ["allow-once", "_review-first"]);
  await bridge.execute({
    action: "event.answer",
    payload: { eventId: request.event.eventId, optionId: "_review-first", allow: false }
  });
  assert.deepEqual(await selected, { outcome: { outcome: "selected", optionId: "_review-first" } });

  const cancelled = bridge.handlePermission({
    sessionId: "session-permission-v2",
    _acpRequestId: 72,
    title: "删除缓存？",
    subject: { type: "command", command: "remove-cache", cwd: "D:\\repo" },
    options: [{ optionId: "allow-once", name: "允许", kind: "allow_once" }]
  });
  messages.length = 0;
  assert.equal(bridge.handleAcpRequestCancelled({ method: "session/request_permission", requestId: 72 }), true);
  assert.deepEqual(await cancelled, { outcome: { outcome: "cancelled" } });
  assert.equal(messages.some((message) => message.event?.type === "cancel"), true);
});

test("审批上下文缺失或超过安全上限时失败关闭", async () => {
  const pushes = [];
  const { bridge, messages } = createBridge({ push: (message) => pushes.push(message) });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-safe" } });
  messages.length = 0;

  assert.deepEqual(await bridge.handlePermission({
    title: "没有会话的请求",
    subject: { type: "command", command: "dangerous-command" },
    options: [{ optionId: "allow", name: "允许", kind: "allow_once" }]
  }), { outcome: { outcome: "cancelled" } });
  assert.equal(messages.some((message) => message.event?.event === "approval/request"), false);
  assert.equal(pushes.length, 0);

  const pending = bridge.handlePermission({
    sessionId: "session-safe",
    title: "过大的请求",
    subject: {
      type: "command",
      command: "x".repeat(300_000),
      cwd: "D:\\repo"
    },
    options: [{ optionId: "allow", name: "允许", kind: "allow_once" }]
  });
  const request = messages.find((message) => message.event?.event === "approval/request");
  assert.equal(request.event.request.subject.invalid, true);
  assert.equal(request.event.request.options.length, 0, "无法完整展示风险上下文时不得提供批准选项");
  assert.equal(bridge.expirePermission(request.event.eventId, "测试清理"), true);
  assert.deepEqual(await pending, { outcome: { outcome: "cancelled" } });
});

test("ACP form elicitation 可离线补发、校验回答并区分接受拒绝取消", async () => {
  const pushes = [];
  const { bridge, messages } = createBridge({ push: (message) => pushes.push(message) });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-question" } });
  messages.length = 0;

  const pending = bridge.handleElicitation({
    sessionId: "session-question",
    mode: "form",
    message: "请选择重构策略并填写重试次数",
    requestedSchema: {
      type: "object",
      title: "实现方向",
      properties: {
        strategy: {
          type: "string",
          title: "策略",
          oneOf: [
            { const: "safe", title: "保守" },
            { const: "broad", title: "全面" }
          ]
        },
        retries: { type: "integer", title: "重试次数", minimum: 0, maximum: 5 },
        includeTests: { type: "boolean", title: "包含测试", default: true }
      },
      required: ["strategy", "retries"]
    }
  });

  const request = messages.find((message) => message.event?.event === "elicitation/request");
  assert.equal(request.sessionId, "session-question");
  assert.equal(request.event.request.title, "实现方向");
  assert.deepEqual(request.event.request.schema.properties.strategy.choices.map((item) => item.value), ["safe", "broad"]);
  assert.deepEqual(pushes[0].data, { kind: "question", sessionId: "session-question", eventId: request.event.eventId });

  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-b",
    payload: { sessionId: "session-question" }
  });
  assert.equal(followed.pendingInteractions[0].event, "elicitation/request");

  await assert.rejects(
    bridge.execute({
      action: "event.answer",
      payload: {
        eventId: request.event.eventId,
        action: "accept",
        content: { strategy: "unknown", retries: 2 }
      }
    }),
    (error) => error.code === "elicitation-answer-invalid"
  );
  assert.equal(bridge.elicitations.has(request.event.eventId), true, "无效回答不能消费请求");

  await bridge.execute({
    action: "event.answer",
    payload: {
      eventId: request.event.eventId,
      action: "accept",
      content: { strategy: "safe", retries: 2, includeTests: true }
    }
  });
  assert.deepEqual(await pending, {
    action: "accept",
    content: { strategy: "safe", retries: 2, includeTests: true }
  });

  const declined = bridge.handleElicitation({
    sessionId: "session-question",
    mode: "form",
    message: "是否继续？",
    requestedSchema: {
      type: "object",
      properties: { reason: { type: "string", title: "原因" } }
    }
  });
  const declineEvent = [...bridge.elicitations.keys()][0];
  await bridge.execute({ action: "event.answer", payload: { eventId: declineEvent, action: "decline" } });
  assert.deepEqual(await declined, { action: "decline" });
});

test("手机离线期间的审批在 follow 后补发并可回答", async () => {
  const { bridge } = createBridge({ approvalTimeoutMs: 1000 });
  const permission = bridge.handlePermission({
    sessionId: "session-offline",
    toolCall: { toolCallId: "tool-offline" },
    options: [
      { optionId: "allow-once", kind: "allow_once" },
      { optionId: "reject-once", kind: "reject_once" }
    ]
  });
  await sleep(5);
  assert.equal(bridge.permissions.size, 1, "无人订阅时也应等待重连或超时");

  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-reconnected",
    payload: { sessionId: "session-offline" }
  });
  assert.equal(followed.pendingInteractions.length, 1);
  assert.equal(followed.pendingInteractions[0].request.reason, "工具调用 tool-offline");
  await bridge.execute({
    action: "event.answer",
    clientId: "phone-reconnected",
    payload: { eventId: followed.pendingInteractions[0].eventId, allow: true }
  });
  assert.equal((await permission).outcome.optionId, "allow-once");
});

test("系统推送不包含 prompt 或工具标识等会话正文", async () => {
  const pushes = [];
  const notifications = [];
  const acp = createFakeAcp({ prompt: async () => ({ stopReason: "end_turn" }) });
  const { bridge, messages } = createBridge({
    acp,
    push: async (event) => pushes.push(event),
    notify: async (event) => notifications.push(event)
  });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-private" } });
  messages.length = 0;
  const permission = bridge.handlePermission({
    sessionId: "session-private",
    toolCall: { toolCallId: "secret-tool-id" },
    options: [{ optionId: "allow-once", kind: "allow_once" }]
  });
  const eventId = messages.find((message) => message.event?.event === "approval/request").event.eventId;
  await bridge.execute({ action: "event.answer", payload: { eventId, allow: true } });
  await permission;
  await bridge.execute({
    action: "session.prompt",
    payload: { sessionId: "session-private", text: "绝密 prompt 内容" }
  });
  await sleep(5);
  const serialized = JSON.stringify(pushes);
  assert.doesNotMatch(serialized, /secret-tool-id|绝密 prompt 内容/);
  assert.deepEqual(pushes.map((item) => item.data.kind), ["approval", "completed"]);
  assert.equal(pushes[0].data.eventId, eventId);
  assert.equal(typeof pushes[1].data.eventId, "string");
  assert.ok(pushes[1].data.eventId.length > 0);
  assert.equal(pushes.every((item) => item.title === undefined && item.body === undefined), true);
  assert.doesNotMatch(JSON.stringify(notifications), /绝密 prompt 内容/);
  assert.deepEqual(notifications, [{ sessionId: "session-private", stopReason: "end_turn" }]);
});

test("ACP 进程失败时未决审批按取消处理并广播 bridge.status", async () => {
  const { bridge, messages } = createBridge();
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-x" } });
  const pending = bridge.handlePermission({ sessionId: "session-x", options: [{ optionId: "allow-once", kind: "allow_once" }] });
  messages.length = 0;
  bridge.handleStatus({ acp: "failed", message: "ACP 进程已退出（1）" });
  assert.equal((await pending).outcome.outcome, "cancelled");
  assert.equal(bridge.permissions.size, 0);
  assert.equal(bridge.resumed.size, 0, "进程重启后 resume 状态应失效");
  const status = messages.find((message) => message.type === "bridge.status");
  assert.equal(status.acp, "failed");
  assert.equal(status.clientId, "phone-a");
});

test("session.close 依据 ACP 能力与打开状态返回 closed 布尔值", async () => {
  const { bridge, acp } = createBridge();
  // 未 resume 的会话没有可关闭的东西。
  assert.deepEqual(await bridge.execute({ action: "session.close", payload: { sessionId: "session-x" } }), { closed: false });
  assert.equal(acp.requests.some((request) => request.method === "session/close"), false);

  await bridge.execute({ action: "session.follow", clientId: "c1", payload: { sessionId: "session-x" } });
  assert.deepEqual(await bridge.execute({ action: "session.close", payload: { sessionId: "session-x" } }), { closed: true });
  assert.equal(acp.requests.some((request) => request.method === "session/close"), true);

  const withoutClose = createBridge({ acpOptions: { capabilities: { sessionCapabilities: { list: {}, resume: {} } } } });
  await withoutClose.bridge.execute({ action: "session.follow", clientId: "c1", payload: { sessionId: "session-x" } });
  assert.deepEqual(await withoutClose.bridge.execute({ action: "session.close", payload: { sessionId: "session-x" } }), { closed: false });
  assert.equal(withoutClose.acp.requests.some((request) => request.method === "session/close"), false);
});

test("session.list 用本机索引补全标题与时间，ACP 独有会话回退", async () => {
  const indexEntries = [
    { id: "session-a", sessionId: "session-a", title: "把 PSD 转成 Spine 骨骼", cwd: "D:\\repo", createdAt: 1000, updatedAt: 5000, origin: "user", messageCount: 12, preview: "把 PSD 转成 Spine 骨骼…", historySource: "dsh-native" },
    { id: "session-c", sessionId: "session-c", title: "已归档会话", cwd: "D:\\repo", createdAt: 500, updatedAt: 9000, origin: "user", messageCount: 1, preview: "", historySource: "dsh-native" },
    { id: "session-child", sessionId: "session-child", title: "新会话", cwd: "D:\\repo", createdAt: 800, updatedAt: 12000, origin: "subagent", parentSession: "session-a", messageCount: 3, preview: "", historySource: "dsh-native" }
  ];
  const { bridge } = createBridge({
    workspace: "D:\\repo",
    acpOptions: { sessions: [{ sessionId: "session-a", cwd: "D:\\repo" }, { sessionId: "session-b", cwd: "D:\\repo" }, { sessionId: "session-child", cwd: "D:\\repo" }] },
    sessionIndex: { list: async () => indexEntries, get: async (id) => indexEntries.find((entry) => entry.sessionId === id) },
    sessionState: {
      get: async (sessionId) => (sessionId === "session-c" ? { archived: true } : sessionId === "session-a" ? { pinned: true } : {}),
      update: async (sessionId, patch) => ({ sessionId, ...patch })
    }
  });

  const { items } = await bridge.execute({ action: "session.list", payload: {} });
  assert.deepEqual(items.map((item) => item.sessionId), ["session-a", "session-b"], "pinned 优先，归档会话默认隐藏");
  const [a, b] = items;
  assert.equal(a.title, "把 PSD 转成 Spine 骨骼");
  assert.equal(a.updatedAt, 5000);
  assert.equal(a.historySource, "dsh-native");
  assert.equal(a.pinned, true);
  assert.equal(a.running, false);
  assert.equal(b.title, "新会话", "ACP 独有会话没有标题时回退 新会话");
  assert.equal(b.historySource, "acp");
  assert.equal(b.cwd, "D:\\repo");
  assert.equal(items.some((item) => item.sessionId === "session-child"), false, "子代理会话默认不能进入顶层会话列表");
  assert.equal(items.length, 2);

  const withArchived = await bridge.execute({ action: "session.list", payload: { includeArchived: true } });
  assert.deepEqual(withArchived.items.map((item) => item.sessionId), ["session-a", "session-c", "session-b"], "pinned 仍优先，其余按 updatedAt 降序");
  assert.equal(withArchived.items.some((item) => item.sessionId === "session-child"), false);
  const withSubagents = await bridge.execute({ action: "session.list", payload: { includeSubagents: true } });
  assert.deepEqual(withSubagents.items.map((item) => item.sessionId), ["session-a", "session-child", "session-b"], "显式请求时才返回子代理会话；归档过滤仍生效");
  const filtered = await bridge.execute({ action: "session.list", payload: { cwd: "D:\\other" } });
  assert.deepEqual(filtered.items, []);
});

test("session.follow 优先原生日志，读取失败时回退 bridge 缓存", async () => {
  const native = createBridge({
    nativeHistory: { read: async () => [{ at: 2, kind: "user", text: "原生日志" }] }
  });
  const nativeResult = await native.bridge.execute({ action: "session.follow", clientId: "c1", payload: { sessionId: "session-x" } });
  assert.equal(nativeResult.historySource, "dsh-native");
  assert.equal(nativeResult.history[0].text, "原生日志");

  const fallback = createBridge({
    nativeHistory: { read: async () => { throw new Error("日志格式已变更"); } },
    history: { append: async () => {}, read: async () => [{ at: 1, kind: "user", text: "缓存历史" }] }
  });
  const fallbackResult = await fallback.bridge.execute({ action: "session.follow", clientId: "c1", payload: { sessionId: "session-x" } });
  assert.equal(fallbackResult.historySource, "bridge-cache");
  assert.deepEqual(fallbackResult.history, [{ at: 1, kind: "user", text: "缓存历史" }]);
});

test("session.follow 在原生日志上只补充终端与计划事件，不重复缓存消息", async () => {
  const history = {
    append: async () => {},
    read: async () => [
      { at: 1, kind: "user", text: "缓存中的重复消息" },
      { at: 3, kind: "update", updateSeq: 7, update: { sessionUpdate: "terminal_output_chunk", terminalId: "term-1", data: "b2sK" } },
      { at: 2, kind: "update", updateSeq: 6, update: { sessionUpdate: "tool_call_update", toolCallId: "call-1", content: [{ type: "terminal", terminalId: "term-1" }] } },
      { at: 4, kind: "update", updateSeq: 8, update: { sessionUpdate: "plan_update", entries: [] } },
      { at: 5, kind: "update", updateSeq: 9, update: { sessionUpdate: "tool_call_update", toolCallId: "call-2", rawOutput: { passed: 12 }, locations: [{ path: "D:\\repo\\test.mjs", line: 8 }] } }
    ]
  };
  const { bridge } = createBridge({
    nativeHistory: { read: async () => [{ at: 1, kind: "user", text: "原生日志" }] },
    history
  });
  const result = await bridge.execute({ action: "session.follow", clientId: "c1", payload: { sessionId: "session-x" } });
  assert.equal(result.historySource, "dsh-native+bridge-cache");
  assert.deepEqual(result.history.map((entry) => entry.update?.sessionUpdate || entry.text), [
    "原生日志",
    "tool_call_update",
    "terminal_output_chunk",
    "plan_update",
    "tool_call_update"
  ]);
  assert.equal(result.history.some((entry) => entry.text === "缓存中的重复消息"), false);

  assert.equal(mergeSupplementalHistory([], history.read ? await history.read() : []).length, 4);
});

test("工具与终端只在 ACP 公布取消能力且尚未结束时接受精确停止", async () => {
  const { bridge, acp } = createBridge();
  const sessionId = "session-cancel-work";

  await bridge.handleUpdate({
    sessionId,
    update: {
      sessionUpdate: "tool_call_update",
      toolCallId: "tool-active",
      status: "in_progress",
      capabilities: { cancel: {} }
    }
  });
  await bridge.handleUpdate({
    sessionId,
    update: {
      sessionUpdate: "terminal_update",
      terminalId: "terminal-active",
      capabilities: { cancel: {} }
    }
  });

  assert.deepEqual(await bridge.execute({
    action: "tool.cancel",
    payload: { sessionId, toolCallId: "tool-active" }
  }), { accepted: true });
  assert.deepEqual(await bridge.execute({
    action: "terminal.cancel",
    payload: { sessionId, terminalId: "terminal-active" }
  }), { accepted: true });
  assert.deepEqual(
    acp.requests.filter((item) => item.method === "tool_call/cancel" || item.method === "terminal/cancel"),
    [
      { method: "tool_call/cancel", params: { sessionId, toolCallId: "tool-active" }, options: undefined },
      { method: "terminal/cancel", params: { sessionId, terminalId: "terminal-active" }, options: undefined }
    ]
  );

  await bridge.handleUpdate({
    sessionId,
    update: { sessionUpdate: "tool_call_update", toolCallId: "tool-active", status: "completed" }
  });
  await bridge.handleUpdate({
    sessionId,
    update: {
      sessionUpdate: "terminal_update",
      terminalId: "terminal-active",
      exitStatus: { exitCode: 0, signal: null }
    }
  });
  await assert.rejects(
    bridge.execute({ action: "tool.cancel", payload: { sessionId, toolCallId: "tool-active" } }),
    (error) => error.code === "tool-cancel-unsupported"
  );
  await assert.rejects(
    bridge.execute({ action: "terminal.cancel", payload: { sessionId, terminalId: "terminal-active" } }),
    (error) => error.code === "terminal-cancel-unsupported"
  );

  await bridge.handleUpdate({
    sessionId,
    update: { sessionUpdate: "tool_call", toolCallId: "tool-no-capability", status: "in_progress" }
  });
  await bridge.handleUpdate({
    sessionId,
    update: { sessionUpdate: "terminal_update", terminalId: "terminal-no-capability" }
  });
  await assert.rejects(
    bridge.execute({ action: "tool.cancel", payload: { sessionId, toolCallId: "tool-no-capability" } }),
    (error) => error.code === "tool-cancel-unsupported"
  );
  await assert.rejects(
    bridge.execute({ action: "terminal.cancel", payload: { sessionId, terminalId: "terminal-no-capability" } }),
    (error) => error.code === "terminal-cancel-unsupported"
  );
});

test("session.follow 从补发历史恢复工具与终端的精确停止能力", async () => {
  const sessionId = "session-restored-cancel";
  const { bridge, acp } = createBridge({
    nativeHistory: { read: async () => [{ at: 1, kind: "user", text: "运行检查" }] },
    history: {
      append: async () => {},
      read: async () => [
        {
          at: 2,
          kind: "update",
          updateSeq: 1,
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: "tool-restored",
            status: "in_progress",
            capabilities: { cancel: {} }
          }
        },
        {
          at: 3,
          kind: "update",
          updateSeq: 2,
          update: {
            sessionUpdate: "terminal_update",
            terminalId: "terminal-restored",
            capabilities: { cancel: {} }
          }
        }
      ]
    }
  });

  const followed = await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId }
  });
  assert.equal(followed.historySource, "dsh-native+bridge-cache");
  assert.deepEqual(followed.history.map((entry) => entry.update?.sessionUpdate || entry.text), [
    "运行检查",
    "tool_call_update",
    "terminal_update"
  ]);

  await bridge.execute({
    action: "tool.cancel",
    payload: { sessionId, toolCallId: "tool-restored" }
  });
  await bridge.execute({
    action: "terminal.cancel",
    payload: { sessionId, terminalId: "terminal-restored" }
  });
  assert.deepEqual(
    acp.requests.filter((item) => item.method.endsWith("/cancel")).map((item) => item.method),
    ["tool_call/cancel", "terminal/cancel"]
  );
});

test("session.prompt 保持 queue/steer 语义并广播队列", async () => {
  const resolvers = [];
  const acp = createFakeAcp({ prompt: () => new Promise((resolve) => resolvers.push(resolve)) });
  const { bridge, messages } = createBridge({ acp });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-x" } });
  messages.length = 0;

  const first = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-x", text: "一" } });
  await sleep(10);
  assert.equal(bridge.queueFor("session-x").running, true);

  const second = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-x", text: "二" } });
  const steer = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-x", text: "三", mode: "steer" } });
  await sleep(10);
  const queue = bridge.queueFor("session-x");
  assert.deepEqual(queue.items.map((item) => item.text), ["三", "二"], "steer 插到队首");
  assert.equal(queue.items[0].mode, "steer");
  assert.equal(messages.some((message) => message.type === "queue.update" && message.running === true), true);

  resolvers.shift()({ stopReason: "end_turn" });
  assert.deepEqual(await first, { stopReason: "end_turn" });
  await sleep(10);
  resolvers.shift()({ stopReason: "end_turn" });
  await sleep(10);
  resolvers.shift()({ stopReason: "end_turn" });
  assert.deepEqual(await second, { stopReason: "end_turn" });
  assert.deepEqual(await steer, { stopReason: "end_turn" });
  assert.equal(bridge.queueFor("session-x").running, false);
});

test("ACP 公布 steering 时把 Steer 注入运行中的 turn 而不取消", async () => {
  const resolvers = [];
  const acp = createFakeAcp({
    prompt: () => new Promise((resolve) => resolvers.push(resolve)),
    capabilities: {
      protocolVersion: 1,
      agentInfo: { name: "steering-acp", version: "1.0" },
      agentCapabilities: {
        promptCapabilities: { image: false },
        sessionCapabilities: { close: {}, list: {}, resume: {} }
      },
      _meta: { steering: { supported: true } }
    }
  });
  const baseRequest = acp.request.bind(acp);
  acp.request = async (method, params, options) => {
    if (method === "_session/steering") {
      acp.requests.push({ method, params, options });
      return { outcome: "injected" };
    }
    return baseRequest(method, params, options);
  };
  const { bridge } = createBridge({ acp });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-steer" } });
  const running = bridge.execute({
    action: "session.prompt",
    clientId: "phone-a",
    payload: { sessionId: "session-steer", text: "先检查日志" }
  });
  await sleep(10);

  const result = await bridge.execute({
    action: "session.prompt",
    clientId: "phone-a",
    payload: { sessionId: "session-steer", promptId: "steer-once", text: "改查重连路径", mode: "steer" }
  });

  assert.deepEqual(result, { stopReason: "steered", steering: "injected" });
  const request = acp.requests.find((item) => item.method === "_session/steering");
  assert.equal(request.params.prompt[0].text, "改查重连路径");
  assert.deepEqual(request.params._meta, { steering: { idleBehavior: "promptRequired" } });
  assert.equal(acp.requests.some((item) => item.notification && item.method === "session/cancel"), false);
  assert.deepEqual(bridge.queueFor("session-steer").items, []);
  assert.deepEqual(await bridge.execute({
    action: "session.prompt",
    clientId: "phone-a",
    payload: { sessionId: "session-steer", promptId: "steer-once", text: "改查重连路径", mode: "steer" }
  }), { accepted: true, duplicate: true, promptId: "steer-once", state: "completed" });
  assert.equal(acp.requests.filter((item) => item.method === "_session/steering").length, 1);

  resolvers.shift()({ stopReason: "end_turn" });
  await running;
});

test("原生 Steer 抵达时 turn 已结束则保留输入并走 Queue 生命周期", async () => {
  const resolvers = [];
  const acp = createFakeAcp({
    prompt: () => new Promise((resolve) => resolvers.push(resolve)),
    capabilities: {
      protocolVersion: 1,
      agentCapabilities: {
        promptCapabilities: { image: false },
        sessionCapabilities: { close: {}, list: {}, resume: {} }
      },
      _meta: { steering: { supported: true } }
    }
  });
  const baseRequest = acp.request.bind(acp);
  acp.request = async (method, params, options) => {
    if (method === "_session/steering") {
      acp.requests.push({ method, params, options });
      return { outcome: "promptRequired", reason: "noRunningTurn" };
    }
    return baseRequest(method, params, options);
  };
  const { bridge } = createBridge({ acp });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-steer-race" } });
  const running = bridge.execute({
    action: "session.prompt",
    payload: { sessionId: "session-steer-race", text: "原任务" }
  });
  await sleep(10);
  const fallback = bridge.execute({
    action: "session.prompt",
    payload: { sessionId: "session-steer-race", text: "不能丢的纠偏", mode: "steer" }
  });
  await sleep(10);
  assert.deepEqual(bridge.queueFor("session-steer-race").items.map((item) => item.text), ["不能丢的纠偏"]);
  assert.equal(acp.requests.some((item) => item.notification && item.method === "session/cancel"), false);

  resolvers.shift()({ stopReason: "end_turn" });
  await running;
  await sleep(10);
  resolvers.shift()({ stopReason: "end_turn" });
  assert.deepEqual(await fallback, { stopReason: "end_turn" });
});

test("排队提示可编辑和删除，历史只记录最终执行文本", async () => {
  const resolvers = [];
  const appended = [];
  const acp = createFakeAcp({ prompt: () => new Promise((resolve) => resolvers.push(resolve)) });
  const { bridge, messages } = createBridge({
    acp,
    history: { append: async (_sessionId, entry) => appended.push(entry), read: async () => [] }
  });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-q" } });

  const running = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-q", text: "正在运行" } });
  await sleep(10);
  const editable = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-q", promptId: "edit-me", text: "旧文本" } });
  const removable = bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-q", promptId: "remove-me", text: "不要执行" } });
  await sleep(10);

  const edited = await bridge.execute({ action: "session.queue.update", payload: { sessionId: "session-q", promptId: "edit-me", text: "最终文本" } });
  assert.equal(edited.items[0].text, "最终文本");
  const afterRemove = await bridge.execute({ action: "session.queue.remove", payload: { sessionId: "session-q", promptId: "remove-me" } });
  assert.deepEqual(afterRemove.items.map((item) => item.id), ["edit-me"]);
  assert.deepEqual(await removable, { stopReason: "cancelled", removed: true });

  resolvers.shift()({ stopReason: "end_turn" });
  await running;
  await sleep(10);
  resolvers.shift()({ stopReason: "end_turn" });
  await editable;
  assert.deepEqual(messages.filter(m => m.type === "queue.update" && m.started)
    .map(m => m.started.text), ["正在运行", "最终文本"]);
  assert.deepEqual(appended.filter((entry) => entry.kind === "user").map((entry) => entry.text), ["正在运行", "最终文本"]);
});

test("稳定 promptId 在运行中、完成后和 Bridge 重启后都不会重复执行", async () => {
  const states = new Map();
  const sessionState = {
    get: async (id) => states.get(id) || {},
    update: async (id, patch) => {
      const next = { ...(states.get(id) || {}), ...patch };
      states.set(id, next);
      return next;
    }
  };
  let finish;
  const acp = createFakeAcp({
    prompt: () => new Promise((resolve) => { finish = resolve; })
  });
  const first = createBridge({ acp, sessionState }).bridge;
  const payload = { sessionId: "session-idempotent", promptId: "phone-prompt-1", text: "只执行一次" };
  const running = first.execute({ action: "session.prompt", clientId: "phone-a", payload });
  await sleep(10);

  const duplicateWhileRunning = first.execute({ action: "session.prompt", clientId: "phone-a", payload });
  assert.equal(acp.requests.filter((item) => item.method === "session/prompt").length, 1);

  finish({ stopReason: "end_turn" });
  assert.deepEqual(await running, { stopReason: "end_turn" });
  assert.deepEqual(await duplicateWhileRunning, { stopReason: "end_turn" });
  await sleep(10);
  assert.deepEqual(await first.execute({ action: "session.prompt", clientId: "phone-a", payload }), {
    accepted: true,
    duplicate: true,
    promptId: "phone-prompt-1",
    state: "completed"
  });
  assert.deepEqual(states.get("session-idempotent").completedPromptIds, ["phone-prompt-1"]);

  const restartedAcp = createFakeAcp({ prompt: async () => ({ stopReason: "end_turn" }) });
  const restarted = createBridge({ acp: restartedAcp, sessionState }).bridge;
  assert.deepEqual(await restarted.execute({ action: "session.prompt", clientId: "phone-b", payload }), {
    accepted: true,
    duplicate: true,
    promptId: "phone-prompt-1",
    state: "completed"
  });
  assert.equal(restartedAcp.requests.filter((item) => item.method === "session/prompt").length, 0);
});

test("最近已发送提示只通过 ACP rewind 能力真实回滚", async () => {
  const appended = [];
  const acp = createFakeAcp({
    capabilities: {
      protocolVersion: 1,
      agentInfo: { name: "rewind-acp", version: "2.12.0" },
      agentCapabilities: {
        promptCapabilities: { image: false },
        sessionCapabilities: { close: {}, list: {}, resume: {} }
      },
      _meta: {
        jetbrains: { air: { version: 1, capabilities: ["sessionRewind"] } }
      }
    }
  });
  const baseRequest = acp.request.bind(acp);
  acp.request = async (method, params, options) => {
    if (method === "_session/rewind") {
      acp.requests.push({ method, params, options });
      return { rewound: true };
    }
    return baseRequest(method, params, options);
  };
  const { bridge, messages } = createBridge({
    acp,
    history: {
      append: async (_sessionId, entry) => appended.push(entry),
      read: async () => []
    }
  });
  await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-edit" } });
  await bridge.handleUpdate({
    sessionId: "session-edit",
    update: {
      sessionUpdate: "cursor_update",
      cursorId: "before:turn-2",
      capabilities: { rewind: {} }
    }
  });

  const followed = await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-edit" } });
  assert.deepEqual(followed.editablePrompt, { cursorId: "before:turn-2" });
  const result = await bridge.execute({
    action: "session.prompt.rewind",
    payload: { sessionId: "session-edit", cursorId: "before:turn-2" }
  });

  assert.deepEqual(result, { rewound: true });
  assert.equal(acp.requests.some((item) => item.method === "_session/rewind" && item.params.cursorId === "before:turn-2"), true);
  assert.equal(appended.some((entry) => entry.kind === "rewind" && entry.cursorId === "before:turn-2"), true);
  assert.equal(messages.some((message) => message.type === "session.rewound"), true);
  await assert.rejects(
    bridge.execute({
      action: "session.prompt.rewind",
      payload: { sessionId: "session-edit", cursorId: "before:turn-2" }
    }),
    (error) => error.code === "prompt-edit-cursor-missing"
  );
});

test("Bridge 重启后恢复未完成 Queue 并继续执行", async () => {
  const states = new Map();
  const sessionState = {
    get: async (id) => states.get(id) || {},
    update: async (id, patch) => {
      const next = { ...(states.get(id) || {}), ...patch };
      states.set(id, next);
      return next;
    }
  };
  const firstAcp = createFakeAcp({ prompt: () => new Promise(() => {}) });
  const first = createBridge({ acp: firstAcp, sessionState }).bridge;
  void first.execute({
    action: "session.prompt",
    clientId: "phone-a",
    payload: { sessionId: "session-restart", promptId: "durable-prompt", text: "重启后继续" }
  });
  await sleep(20);
  assert.equal(states.get("session-restart").pendingPrompts[0].id, "durable-prompt");

  const secondAcp = createFakeAcp({
    sessions: [{ sessionId: "session-restart", cwd: "D:\\repo" }],
    prompt: async () => ({ stopReason: "end_turn" })
  });
  const second = createBridge({ acp: secondAcp, sessionState }).bridge;
  await second.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-restart" }
  });
  await sleep(20);
  const prompt = secondAcp.requests.find((request) => request.method === "session/prompt");
  assert.equal(prompt.params.prompt[0].text, "重启后继续");
  assert.deepEqual(states.get("session-restart").pendingPrompts, []);
});

test("Goal 持久化、随 follow 恢复并注入后续 prompt", async () => {
  const state = new Map();
  let promptParams;
  const sessionState = {
    get: async (id) => state.get(id) || {},
    update: async (id, patch) => {
      const value = { ...(state.get(id) || {}), ...patch };
      state.set(id, value);
      return value;
    }
  };
  const acp = createFakeAcp({ prompt: async (params) => {
    promptParams = params;
    return { stopReason: "end_turn" };
  } });
  const { bridge } = createBridge({ acp, sessionState });
  const updated = await bridge.execute({ action: "goal.update", payload: { sessionId: "session-g", objective: "完成移动端远程闭环", status: "active" } });
  assert.equal(updated.goal.status, "active");

  const followed = await bridge.execute({ action: "session.follow", clientId: "phone-a", payload: { sessionId: "session-g" } });
  assert.equal(followed.goal.objective, "完成移动端远程闭环");
  await bridge.execute({ action: "session.prompt", clientId: "phone-a", payload: { sessionId: "session-g", text: "继续" } });
  assert.match(promptParams.prompt[0].text, /持续目标/);
  assert.match(promptParams.prompt[0].text, /完成移动端远程闭环/);
});

test("Side chat 派生独立会话并持久化父子关系", async () => {
  const states = new Map();
  const sessionState = {
    get: async (id) => states.get(id) || {},
    update: async (id, patch) => {
      const next = { ...(states.get(id) || {}), ...patch };
      states.set(id, next);
      return next;
    }
  };
  const { bridge, acp } = createBridge({ sessionState });
  const result = await bridge.execute({
    action: "sidechat.create",
    payload: { parentSessionId: "session-main", question: "解释当前失败原因" }
  });
  assert.equal(result.sessionId, "session-new");
  assert.equal(result.parentSessionId, "session-main");
  assert.equal(result.sideChat, true);
  assert.match(result.title, /^Side chat/);
  assert.deepEqual(states.get("session-new"), {
    sideChat: true,
    parentSessionId: "session-main",
    title: result.title
  });
  assert.equal(acp.requests.some((request) => request.method === "session/new"), true);

  const listed = await bridge.execute({ action: "session.list", payload: {} });
  const side = listed.items.find((item) => item.sessionId === "session-new");
  assert.equal(side.sideChat, true);
  assert.equal(side.parentSessionId, "session-main");
});

test("activity.list 聚合等待审批、等待回答与已完成目标", async () => {
  const states = new Map([
    ["session-complete", {
      goal: { objective: "完成远程闭环", status: "complete" }
    }]
  ]);
  const sessionState = {
    get: async (id) => states.get(id) || {},
    update: async (id, patch) => {
      const next = { ...(states.get(id) || {}), ...patch };
      states.set(id, next);
      return next;
    }
  };
  const { bridge, messages } = createBridge({
    workspace: "D:\\repo",
    acpOptions: {
      sessions: [
        { sessionId: "session-approval", cwd: "D:\\repo", title: "审批中的任务" },
        { sessionId: "session-question", cwd: "D:\\repo", title: "等待选择的任务" },
        { sessionId: "session-complete", cwd: "D:\\repo", title: "已完成的任务" }
      ]
    },
    sessionState
  });

  await bridge.execute({
    action: "session.follow",
    clientId: "phone-a",
    payload: { sessionId: "session-approval" }
  });
  messages.length = 0;
  const permission = bridge.handlePermission({
    sessionId: "session-approval",
    options: [
      { optionId: "allow-once", kind: "allow_once" },
      { optionId: "reject-once", kind: "reject_once" }
    ]
  });
  void bridge.handleElicitation({
    sessionId: "session-question",
    mode: "form",
    message: "选择实现策略",
    requestedSchema: {
      type: "object",
      properties: { strategy: { type: "string", enum: ["safe", "broad"] } },
      required: ["strategy"]
    }
  });
  await sleep(5);

  const { items } = await bridge.execute({ action: "activity.list" });
  const approval = items.find((item) => item.sessionId === "session-approval");
  const question = items.find((item) => item.sessionId === "session-question");
  const complete = items.find((item) => item.sessionId === "session-complete");
  assert.equal(approval.status, "waiting_approval");
  assert.equal(approval.pendingApprovals, 1);
  assert.equal(question.status, "waiting_input");
  assert.equal(question.pendingQuestions, 1);
  assert.equal(complete.status, "complete");
  assert.equal(complete.goal.objective, "完成远程闭环");

  const request = messages.find((message) => message.event?.event === "approval/request");
  await bridge.execute({
    action: "event.answer",
    clientId: "phone-a",
    payload: { eventId: request.event.eventId, allow: true }
  });
  assert.equal((await permission).outcome.optionId, "allow-once");
});

test("git.diff 超过 2 MiB 截断并置 truncated", async () => {
  const parent = await mkdtemp(join(tmpdir(), "dsh-bridge-diff-"));
  const root = join(parent, "repo");
  await mkdir(root);
  const git = (...args) => {
    const result = spawnSync("git", ["-C", root, ...args], { encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
  };
  try {
    git("init");
    await writeFile(join(root, "README.md"), "seed\n", "utf8");
    git("add", "README.md");
    git("-c", "user.name=DSH Remote", "-c", "user.email=dsh@example.invalid", "commit", "-m", "seed");
    const line = `${"x".repeat(99)}\n`;
    await writeFile(join(root, "big.txt"), line.repeat(30_000), "utf8"); // ~3 MiB 新增内容
    git("add", "-N", "big.txt");

    const { bridge } = createBridge({ workspace: root });
    const diff = await bridge.execute({ action: "git.diff", payload: { sessionId: "session-x" } });
    assert.equal(diff.truncated, true);
    assert.ok(Buffer.byteLength(diff.text, "utf8") <= 2 * 1024 * 1024, "截断后不得超过 2 MiB");
    assert.match(diff.text, /big\.txt/);
  } finally {
    // Windows 上被 kill 的 git 可能短暂占着目录句柄，重试几次再放弃。
    await rm(parent, { recursive: true, force: true, maxRetries: 8, retryDelay: 100 });
  }
});

test("未知 action 返回 unsupported-action", async () => {
  const { bridge } = createBridge();
  await assert.rejects(bridge.execute({ action: "nope" }), (error) => error.code === "unsupported-action");
});

test("延迟完成的旧 follow 不会夺回手机订阅", async () => {
  const ready = Promise.withResolvers();
  const release = Promise.withResolvers();
  const { bridge } = createBridge({ nativeHistory: { read: async (id) => {
    if (id === "old") { ready.resolve(); await release.promise; }
    return [];
  } } });
  const follow = (sessionId) => bridge.execute({ action: "session.follow", clientId: "phone", payload: { sessionId } });
  const old = follow("old");
  await ready.promise;
  await follow("new");
  release.resolve();
  await assert.rejects(old, { code: "follow-superseded" });
  assert.deepEqual(bridge.subscribersOf("old"), []);
  assert.deepEqual(bridge.subscribersOf("new"), ["phone"]);
});

test("编辑排队正文不会丢失目标、图片或文档", async () => {
  const acp = createFakeAcp();
  acp.capabilities.agentCapabilities.promptCapabilities.image = true;
  const { bridge } = createBridge({ acp, sessionState: {
    get: async () => ({ goal: { status: "active", objective: "检查排版" } }),
    update: async () => ({})
  }});
  const sessionId = "session-attachments";
  const queue = await bridge.ensureQueueRestored(sessionId);
  queue.running = true;
  const image = { type: "image", data: "AQID", mimeType: "image/png" };
  const file = { type: "text", text: "附件：示例" };
  const pending = bridge.submitPrompt({ sessionId, promptId: "p", text: "原文",
    content: [{ type: "text", text: "原文" }, image, file] });
  await new Promise(resolve => setImmediate(resolve));
  await bridge.updateQueuedPrompt({ sessionId, promptId: "p", text: "新正文" });
  assert.match(queue.items[0].content[0].text, /检查排版/);
  assert.deepEqual(queue.items[0].content.slice(1), [{ type: "text", text: "新正文" }, image, file]);
  await bridge.removeQueuedPrompt({ sessionId, promptId: "p" });
  await pending;
});


test("DSH 注册表决定跨目录归属与归档置顶，未登记目录和旧客户端不获得新权限", async t => {
  const root = join(tmpdir(), "mobile-main");
  const other = tmpdir();
  const calls = [];
  const registry = {
    list: () => [{ id: "work", title: "桌面名称", defaultEnvironmentId: "dir", sessionIds: ["session-b"] },
      { id: "empty", title: "空工作区", defaultEnvironmentId: "home", sessionIds: [] }],
    environments: { mainDirectory: key => key === "dir" ? other : root },
    archivedSessionIds: ["session-c"], pinnedSessionIds: ["session-b"],
  };
  const services = {
    workspaceRegistry: registry,
    workspaceController: {
      archiveSession: p => calls.push(["archive", p]), unpinSession: p => calls.push(["unpin",p])
    },
    agents: { get: () => null },
    sessionController: { create: p => { calls.push(["create",p]); return {sessionId:"session-d"}; } }
  };
  const rows = [
    { sessionId: "session-a", cwd:root, title:"未登记的测试" },
    { sessionId: "session-b", cwd:other, title:"原生会话" },
    { sessionId: "session-c", cwd:other, title:"仅在归档" },
  ];
  const { bridge, messages } = createBridge({
    workspace:root, desktop:desktopServices({get:k=>services[k]}), isSecure:id=>id==="phone",
    sessionIndex: {list:async()=>rows, get:async id=>rows.find(r=>r.sessionId===id)},
    sessionState:{get:async()=>({archived:true,title:"旧缓存"}),update:async()=>({})},
  });
  t.after(()=>bridge.close());
  const exec=(action,payload,clientId="phone")=>bridge.execute({action,payload,clientId});
  const list=await exec("session.list",{includeArchived:true});
  assert.deepEqual(list.workspaces.map(w=>w.title),["桌面名称","空工作区"]);
  assert.equal(list.workspaces[0].available,true);
  assert.equal(list.workspaces[1].available,false);
  await assert.rejects(exec("session.create",{workspaceId:"empty"}),{code:"workspace-unavailable"});
  assert.deepEqual(list.items.map(s=>[s.id,s.title,s.workspaceId,s.pinned,s.archived]),[
    ["session-b","原生会话","work",true,false],["session-c","仅在归档","",false,true]]);
  assert.equal(bridge.workspaceFor({sessionId:"session-b"}).root,other);
  assert.throws(()=>bridge.workspaceFor({sessionId:"unknown"}),{code:"session-not-found"});
  assert.equal((await bridge.sessionMeta("session-b",other)).title,"原生会话");
  await assert.rejects(exec("session.follow",{sessionId:"session-b"},"legacy"),{code:"secure-client-required"});
  await assert.rejects(exec("session.create",{cwd:join(other,"not-registered")}),{code:"path-outside-workspace"});
  await assert.rejects(exec("session.meta.update",{sessionId:"session-a",archived:true}),{code:"session-not-found"});
  await exec("session.meta.update",{sessionId:"session-b",pinned:false});
  await exec("session.meta.update",{sessionId:"session-b",archived:true});
  assert.deepEqual(await exec("session.create",{workspaceId:"work",cwd:root}),
    {sessionId:"session-d",cwd:other,workspaceId:"work"});
  await assert.rejects(exec("session.create",{workspaceId:"removed",cwd:root}),{code:"workspace-not-found"});
  await assert.rejects(exec("session.create",{workspaceId:""}),{code:"workspace-not-found"});
  assert.deepEqual(calls,[["unpin",{sessionId:"session-b"}],["archive",{sessionId:"session-b"}],["create",{workspaceId:"work"}]]);
  registry.list=()=>[];
  await bridge.syncListClients();
  assert.ok(messages.some(m=>m.type==="sessions.changed"));
  assert.throws(()=>bridge.workspaceFor({sessionId:"session-b"}),{code:"path-outside-workspace"});
});

test("整会话分叉不传截断位置，只读取新分支历史并向新分支发送后续消息", async t => {
  const forks = [], prompts = [], reads = [];
  const services = {
    agents: { get: id => ["source", "child"].includes(id) ? { session: { header: { cwd: tmpdir() } } } : null },
    sessionController: {
      fork: params => { forks.push(params); return { sessionId: "child" }; },
      prompt: params => { prompts.push(params); return { accepted: true }; }
    }
  };
  const entries = ["第一轮", "最后一轮"].map(text => ({
    update: { sessionUpdate: "agent_message_chunk", content: [{ type: "text", text }] }
  }));
  const { bridge, acp } = createBridge({
    desktop: desktopServices({ get: key => services[key] }), isSecure: id => id === "phone",
    nativeHistory: { readWithTotal: async id => {
      reads.push(id);
      return { entries, total: entries.length, meta: null };
    } }
  });
  t.after(() => bridge.close());
  const run = (action, payload) => bridge.execute({ clientId: "phone", action, payload });
  const child = await run("session.fork", { sessionId: "source" });
  assert.deepEqual(forks, [{ sessionId: "source", allowMigration: false }]);
  assert.equal(child.forkedFrom, "source");
  assert.equal(child.sessionId, "child");
  const follow = await run("session.follow", { sessionId: child.sessionId });
  // 初始快照和订阅后的增量检查都只能读取子会话。
  assert.deepEqual(new Set(reads), new Set(["child"]));
  assert.deepEqual(follow.history, entries);
  assert.equal(follow.transport, "dsh-desktop");
  await run("session.prompt", { sessionId: child.sessionId, text: "复述上一条回复", promptId: "follow-up" });
  assert.deepEqual(prompts.map(p => [p.sessionId, p.requestId]), [["child", "follow-up"]]);
  assert.equal(acp.requests.length, 0);
});

test("加密桌面会话按回复分叉，子会话沿用桌面服务并可切换计划和权限", async t => {
  const calls = [];
  let active = false, preset = "ask";
  const agent = { session: { header: { cwd: tmpdir() } } };
  const services = {
    agents: { get: id => ["source", "branch"].includes(id) ? agent : null },
    sessionController: {
      fork: params => { calls.push(params); return { sessionId: "branch" }; },
      prompt: params => { calls.push(params); return { accepted: true }; }
    },
    planMode: { get: () => ({ active }), set: (_, value) => { active = value; } },
    permissionPresets: {
      current: () => preset, catalog: () => ({ options: [{ value: "safe", name: "安全" }] }),
      setPreset: params => { preset = params.preset; }
    }
  };
  const entries = [{ update: { sessionUpdate: "agent_message_chunk", atSeq: 42, content: [{ type: "text", text: "完成" }] } }];
  const { bridge, acp } = createBridge({
    desktop: desktopServices({ get: key => services[key] }), isSecure: id => id === "phone",
    nativeHistory: { readWithTotal: async () => ({ entries, total: entries.length, meta: null }), read: async () => entries }
  });
  t.after(() => bridge.close());
  const run = (action, payload) => bridge.execute({ clientId: "phone", action, payload });
  assert.equal((await run("bridge.info")).capabilities.forkAt, true);
  await assert.rejects(bridge.execute({ action: "session.fork", clientId: "old", payload: { sessionId: "source", atSeq: 42 } }));
  const child = await run("session.fork", { sessionId: "source", replyText: "完成" });
  assert.deepEqual(calls[0], { sessionId: "source", atSeq: 42, allowMigration: false });
  const sessionId = child.sessionId;
  const follow = await run("session.follow", { sessionId });
  assert.equal(follow.transport, "dsh-desktop");
  await run("session.config.set", { sessionId, configId: "desktop.mode", value: "plan" });
  await run("session.config.set", { sessionId, configId: "desktop.permission", value: "safe" });
  assert.ok(active);
  assert.equal(preset, "safe");
  await run("session.prompt", { sessionId, text: "继续", promptId: "p" });
  assert.equal(calls[1].requestId, "p");
  assert.equal(calls[1].content[0].text, "继续");
  assert.ok(!acp.requests.some(r => r.method === "session/resume"));
  entries.push(entries[0]);
  await assert.rejects(run("session.fork", { sessionId, replyText: "完成" }), { code: "session-fork-ambiguous" });
  assert.equal(calls.length, 2);
});

test("语音服务拒绝旧连接和录音后更换的服务，支持取消转写", async t => {
  const speechController = {
    catalog: () => ({ selection: { providerId: "a" }, providers: [{ id: "a", location: "host-local", preparation: { phase: "ready" } }], maxAudioBytes: 64044, maxDurationSeconds: 60 }),
    transcribe: (_, signal) => new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)))
  };
  const { bridge } = createBridge({ desktop: desktopServices({ get: k => k === "speechController" ? speechController : undefined }), isSecure: id => id === "phone" });
  t.after(() => bridge.close());
  const run = (action, payload) => bridge.execute({ clientId: "phone", action, payload });
  await assert.rejects(bridge.execute({ action: "speech.catalog" }), { code: "speech-unavailable" });
  const catalog = await run("speech.catalog");
  assert.equal(catalog.seconds, 2);
  await assert.rejects(run("speech.transcribe", { ...catalog, location: "cloud" }), { code: "speech-changed" });
  const task = run("speech.transcribe", { ...catalog, audioBase64: "AQID" });
  await run("speech.cancel");
  await assert.rejects(task, { name: "AbortError" });
});

test("ACP 分组模型保留供应商名称和真实选项值", () => {
  const { bridge } = createBridge();
  bridge.recordSessionSetup("s", { configOptions: [{ id: "model", type: "select", name: "模型", currentValue: "a", options: [{ group: "p", name: "Provider", options: [{ name: "A", value: "a" }] }] }] });
  const item = bridge.sessionConfigOptions.get("s")[0].options[0];
  assert.equal(item.value, "a");
  assert.match(item.description, /Provider/);
});


test("原生目标由 DSH 推进并校验版本，桌面审批仅允许已订阅的加密手机回答", async t => {
  let goal, listener;
  const agent = { id: "mobile", session: { header: { cwd: tmpdir() } } };
  const services = {
    sessionController: { create: () => ({ sessionId: agent.id }), prompt() {} },
    agents: { get: id => id === agent.id ? agent : null },
    goals: {
      get: () => goal,
      create: (_, request) => { goal = { ...request, phase: "active", activation: "armed", id: "goal-a", revision: 1 }; },
      pause: () => { goal.phase = "paused"; goal.revision++; },
      resume: () => { goal.phase = "active"; goal.revision++; },
      edit: (_, ref, changes) => { goal.objective = changes.objective; goal.revision++; },
      clear: () => { goal = null; }
    }
  };
  const desktop = desktopServices({ get: name => services[name], on: (event, fn, policy) => {
    if (event === "llm/adapters-updated") return;
    assert.equal(policy.prepend, true);
    if (event === "user-questions/request") return;
    assert.equal(event, "approval/request"); listener = fn; return () => { listener = null; };
  } });
  const { bridge, messages } = createBridge({ desktop, isSecure: id => id === "phone" });
  t.after(() => bridge.close());
  const run = (action, payload={}, clientId="phone") => bridge.execute({action, payload: { sessionId: agent.id, ...payload }, clientId});
  assert.equal(await listener({agent}, () => "desktop"), "desktop");
  await run("session.create", {desktop:true});
  assert.equal((await run("session.follow")).nativeGoals,true);
  const change = (operation,revision,objective) => run("goal.update",{operation,ref:{id:"goal-a",revision},objective});
  assert.equal((await change("create",0,"测试")).goal.activation,"armed");
  assert.equal((await change("pause",1)).goal.status,"paused");
  await assert.rejects(change("resume",1),{code:"goal-conflict"});
  assert.equal((await change("resume",2)).goal.status,"active");
  assert.equal((await change("edit",3,"新目标")).goal.objective,"新目标");
  assert.equal((await change("clear",4)).goal,null);
  const decision=listener({agent,toolName:"read",reason:"允许读取？"},()=> "desktop");
  const eventId=messages.find(m=>m.event?.event==="approval/request").event.eventId;
  await assert.rejects(run("event.answer",{eventId,optionId:"once"},"legacy"),{code:"permission-invalid"});
  await assert.rejects(run("event.answer",{eventId,optionId:"always"}),{code:"permission-invalid"});
  await run("event.answer",{eventId,optionId:"once"});
  assert.equal(await decision,"allowed-once");
  const abort=new AbortController();
  const pending=listener({agent,toolName:"read",signal:abort.signal},()=> "desktop");
  abort.abort();
  assert.equal(await pending,"cancelled");
  assert.equal(bridge.permissions.size,0);
});

test("ACP 编号审批仅关联同次命令，撤回后不补发", async () => {
  const { bridge, messages, acp } = createBridge({ nativeHistory: { read: async id => {
    assert.equal(id, "session-x");
    return ["target", "unrelated"].map(toolCallId => ({ update: {
      sessionUpdate: "tool_call", toolCallId, name: "pwsh", content: { command: "echo " + toolCallId }
    } }));
  } } });
  bridge.subscribe("session-x", "phone");
  const input = { sessionId: "session-x", toolCall: { toolCallId: "target" },
    options: [{ optionId: "one", kind: "allow_once", name: "Allow once" }], _acpRequestId: 43 };
  const pending = acp.onPermission(input);
  await sleep(0);
  const event = messages.find(m => m.event?.event === "approval/request").event;
  assert.equal(event.request.subject.command, "echo target");
  assert.equal(event.request.options[0].name, "允许一次");
  bridge.cancelPermissions("end");
  await pending;
  messages.length = 0;
  const cancelled = acp.onPermission(input);
  acp.onRequestCancelled({ method: "session/request_permission", requestId: 43 });
  assert.equal((await cancelled).outcome.outcome, "cancelled");
  assert.equal(messages.length, 0);
});

test("已连接列表收到桌面运行和结束变化，任务页与列表一致", async () => {
  let running = true;
  const { bridge, messages } = createBridge({
    desktop: { cwd: () => tmpdir() }, isSecure: () => true,
    sessionIndex: { list: async () => [{ sessionId: "desktop-session", cwd: tmpdir(), running }] }
  });
  const req = { clientId: "test-phone", action: "session.list" };
  const list = await bridge.execute(req);
  assert.equal(list.items.find(i => i.sessionId === "desktop-session").running, true);
  const tasks = await bridge.execute({ ...req, action: "activity.list" });
  assert.equal(tasks.items.find(i => i.sessionId === "desktop-session").status, "running");
  running = false;
  await bridge.syncListClients();
  assert.deepEqual(messages.at(-1).items, [{ id: "desktop-session", running: false }]);
  bridge.pruneClient("test-phone");
  assert.equal(bridge.listClients.size, 0);
  await bridge.close();
});

test("桌面 DSH 恢复普通会话并实时更新模型，浏览不转移审批权", async t => {
  let selected = "A", listener, grants = 0, live = false;
  const { bridge, messages, acp } = createBridge({
    desktop: { canResumeUser: true, cwd: () => live ? tmpdir() : null,
      restore: async () => { live = true; return tmpdir(); },
      registerApprovalAgent: () => grants++,
      options: async () => [{id:"desktop.model",currentValue:selected}],
      modelKey: () => selected, onAdaptersChanged: fn => {listener = fn;} },
    isSecure: id => id === "phone",
    sessionIndex: { get: async () => ({cwd:tmpdir(),origin:"user"}) }
  });
  t.after(() => bridge.close());
  const id = "regular";
  const snapshot = await bridge.execute({clientId:"phone",action:"session.follow",payload:{sessionId:id}});
  assert.equal(snapshot.transport,"dsh-desktop");
  assert.equal(grants,0);
  assert.equal(acp.requests.some(r => r.method === "session/resume"),false);
  await sleep(5);
  messages.length = 0;
  selected = "B";
  await bridge.pollNativeWatch(id);
  await sleep(5);
  const configs = () => messages.filter(m => m.type === "session.config.update");
  assert.equal(configs().at(-1).items[0].currentValue,"B");
  await bridge.pollNativeWatch(id);
  assert.equal(configs().length,1);
  listener();
  await sleep(5);
  assert.equal(configs().length,2);
  bridge.pruneClient("phone");
  listener();
  await sleep(5);
  assert.equal(configs().length,2);
});

test("旧宿主不支持普通会话恢复时只恢复手机原生会话", async () => {
  const restored = [];
  const { bridge } = createBridge({
    desktop: { cwd: () => null, restore: async id => { restored.push(id); return tmpdir(); },
      options: async () => [], goalsAvailable: true, goal: () => null },
    isSecure: () => true,
    sessionState: { get: async id => ({ mobileDesktop: id === "owned" }) },
    sessionIndex: { get: async () => ({ cwd: tmpdir(), origin: "user" }) }
  });
  const follow = sessionId => bridge.execute({ clientId: "phone", action: "session.follow", payload: { sessionId } });
  const snapshot = await follow("owned");
  assert.equal(snapshot.transport, "dsh-desktop");
  assert.equal(snapshot.nativeGoals, true);
  await follow("ordinary");
  assert.deepEqual(restored, ["owned"]);
  await bridge.close();
});

test("恢复时仅跳过 DSH 已入账的活动输入，同文排队项仍保留", async t => {
  const content = [{ type: "text", text: "再试一次" }];
  const active = { id: "a", content, dispatchedAt: 100 };
  const queued = { id: "b", content };
  const state = { pendingPrompts: [active, queued] };
  const { bridge } = createBridge({
    sessionState: { get: async () => state, update: async (_, patch) => Object.assign(state, patch) },
    nativeHistory: { read: async () => [{ kind: "user", at: 101, content }] }
  });
  t.after(() => bridge.close());
  const queue = await bridge.ensureQueueRestored("restart");
  assert.deepEqual(queue.items.map(i => i.id), ["b"]);
  assert.deepEqual(state.completedPromptIds, ["a"]);
  assert.deepEqual(state.pendingPrompts.map(i => i.id), ["b"]);
});

test("更早的同文、不同请求标识和不同内容都不能吞掉待恢复输入", async t => {
  const content = [{ type: "text", text: "重试" }];
  const { bridge } = createBridge({
    sessionState: { get: async () => ({ pendingPrompts: [{ id: "a", content, dispatchedAt: 100 }] }) },
    nativeHistory: { read: async () => [
      { kind: "user", at: 99, content }, { kind: "user", at: 101, content, promptId: "other" },
      { kind: "user", at: 102, content: [{ type: "text", text: "不同" }] }
    ] }
  });
  t.after(() => bridge.close());
  assert.equal((await bridge.ensureQueueRestored("restart")).items[0].id, "a");
});

test("旧手机分支在加密发言后接收一次审批，浏览和普通桌面会话不接管", async t => {
  let listener;
  const agents = new Map(["fork", "ordinary", "acp", "sub"].map(id => [id, { id, session: { header: { cwd: tmpdir() } } }]));
  const services = { agents, sessionController: { prompt: async () => ({ accepted: true }) } };
  const desktop = desktopServices({ get: key => services[key], on: (_, fn) => { listener = fn; } });
  const { bridge, messages } = createBridge({ desktop, isSecure: id => id === "phone",
    sessionIndex: { get: async id => ({ cwd: tmpdir(), origin: id === "sub" ? "subagent" : "user" }) },
    sessionState: { get: async id => id === "ordinary" ? {} : { forkedFrom: "parent", ...(id === "acp" ? {mobileDesktop:false} : {}) },
      update: async () => {} }
  });
  t.after(() => bridge.close());
  const run = (action, sessionId, more) => bridge.execute({ action, clientId: "phone", payload: { sessionId, ...more } });
  for (const [id, agent] of agents) {
    await run("session.follow", id);
    const ask = () => listener({ agent, toolName: "read" }, () => "desktop");
    assert.equal(await ask(), "desktop");
    await run("session.prompt", id, { text: "检查", promptId: "one" });
    if (id !== "fork") { assert.equal(await ask(), "desktop"); continue; }
    const decision = ask();
    const {eventId} = messages.find(m => m.event?.event === "approval/request").event;
    await run("event.answer", id, {eventId, optionId: "once"});
    assert.equal(await decision, "allowed-once");
  }
});

test("桌面会话并发重发、重启后重发只提交一次，失败后可以重试", async t => {
  let count = 0;
  const state = {};
  const options = { isSecure: () => true, desktop: { cwd: () => tmpdir(), prompt: async () => {
    if (++count === 1) throw Error("offline");
    return { accepted: true };
  } }, sessionState: { get: async () => state, update: async (_, patch) => Object.assign(state, patch) } };
  const send = bridge => bridge.execute({ action: "session.prompt", clientId: "phone", payload: {sessionId: "s", promptId: "a", text: "检查"} });
  const first = createBridge(options).bridge;
  t.after(() => first.close());
  await assert.rejects(send(first), /offline/);
  await Promise.all([send(first),send(first)]);
  const second = createBridge(options).bridge;
  t.after(() => second.close());
  assert.equal((await send(second)).duplicate, true);
  assert.equal(count, 2);
});

test("桌面原生单选、多选、自填、跳过、计划与授权只由加密订阅回答", async t => {
  const agent = {id:"mobile", session:{header:{cwd:tmpdir()}}};
  const listeners = {};
  const services = { agents: new Map([[agent.id,agent]]), sessionController: {prompt:async()=>({})} };
  const desktop=desktopServices({get:k=>services[k], on:(k,fn)=>{listeners[k]=fn;}});
  const {bridge}=createBridge({desktop,isSecure:id=>id==="phone"});
  t.after(()=>bridge.close());
  const ask=(questions,extra={})=>listeners["user-questions/request"]({agent,questions,...extra},()=>"desktop");
  const q={id:"q",question:"请选择",options:[{label:"A"},{label:"B"}]};
  assert.equal(await ask([q]),"desktop");
  desktop.registerApprovalAgent(agent.id,bridge.mobileAgents);
  await bridge.execute({action:"session.follow",clientId:"phone",payload:{sessionId:agent.id}});
  const answer=(content,clientId="phone")=>bridge.execute({action:"event.answer",clientId,payload:{
    eventId:bridge.elicitationSnapshot(agent.id)[0].eventId,action:"accept",content}});
  const pending=ask([q,{...q,id:"multi",multiSelect:true},{id:"text",question:"反馈"},{...q,id:"skip"}]);
  const payload={q0:{selected:["A"]},q1:{selected:["A","B"],custom:"备注"},q2:{selected:[],custom:"意见"},q3:{selected:[],skipped:true}};
  await assert.rejects(answer(payload,"guest"),{code:"permission-invalid"});
  for(const bad of [{selected:["A","B"]},{selected:["C"]},{selected:["B"],custom:"x"}]){
    await assert.rejects(answer({...payload,q0:bad}),{code:"elicitation-answer-invalid"});
  }
  await answer(payload);
  assert.deepEqual(await pending,{answers:[{id:"q",selected:["A"]},{id:"multi",selected:["A","B"],custom:"备注"},
    {id:"text",selected:[],custom:"意见"},{id:"skip",selected:[]}]});
  const plan=ask([{...q,detail:"**计划**",intent:{kind:"plan-review",approve:"B"}}]);
  await answer({q0:{selected:["B"]}});
  assert.deepEqual((await plan).answers[0].selected,["B"]);
  const permission=ask([{...q,detail:"授权范围",intent:{kind:"approval",approve:"A",reject:"B"}}]);
  await assert.rejects(answer({q0:{selected:[],custom:"A"}}),{code:"elicitation-answer-invalid"});
  await answer({q0:{selected:["B"]}});
  assert.deepEqual((await permission).answers[0].selected,["B"]);
  const abort=new AbortController();
  const withdrawn=ask([q],{signal:abort.signal});
  abort.abort();
  assert.equal(await withdrawn,"desktop");
  assert.equal(bridge.elicitations.size,0);
});

test("ACP 多选验证数量、类型、重复项、选项名称与回传值", async t=>{
  const {bridge}=createBridge();
  t.after(()=>bridge.close());
  const result=bridge.handleElicitation({mode:"form",sessionId:"qa",requestedSchema:{type:"object",
    properties:{features:{type:"array",items:{type:"string",enum:["a","b","c"],enumNames:["中文","网络","文件"]},minItems:1,maxItems:2}},required:["features"]}});
  const {eventId, request}=bridge.elicitationSnapshot("qa")[0];
  assert.equal(request.schema.properties.features.choices[0].title,"中文");
  const answer=features=>bridge.execute({action:"event.answer",payload:{eventId,action:"accept",content:{features}}});
  for(const bad of [[],["a","a"],["a","b","c"],["x"],"a",[true]])await assert.rejects(answer(bad),{code:"elicitation-answer-invalid"});
  await answer(["a","b"]);
  assert.deepEqual(await result,{action:"accept",content:{features:["a","b"]}});
});

test("团队协作读写绑定同一桌面 agent，未安装团队服务不显示",async()=>{
  const agent={id:"owned",session:{header:{cwd:tmpdir()}}};
  const services={agents:new Map([[agent.id,agent]])};
  const desktop=desktopServices({get:key=>services[key]});
  assert.deepEqual(await desktop.options(agent.id),[]);
  let enabled=true;
  services.agentTeams={
    isEnabled(a){assert.equal(a,agent);return enabled;},
    async setEnabled(a,v,signal){assert.equal(a,agent);assert.equal(signal.aborted,false);enabled=v;}
  };
  const [team]=await desktop.options(agent.id);
  assert.equal(team.name,"智能体团队协作");
  assert.equal(team.currentValue,"on");
  await assert.rejects(desktop.configure(agent.id,team.id,"invalid"),{code:"config-option-invalid"});
  assert.equal((await desktop.configure(agent.id,team.id,"off"))[0].currentValue,"off");
});

test("已继续的问题重连后只保留一份，回复送回原始 callId",async t=>{
  const agent={id:"owned",session:{header:{cwd:tmpdir()}}};
  let rows=[{callId:"late",questions:[{id:"q",question:"补充？"}]}];
  let received;
  const services={agents:new Map([[agent.id,agent]]),sessionController:{prompt(){}},
    userQuestions:{continued:()=>rows,answer(a,id,answer){received=[a,id,answer];rows=[];return true;}}};
  const desktop=desktopServices({get:key=>services[key]});
  const {bridge}=createBridge({desktop,isSecure:id=>id==="phone"});
  t.after(()=>bridge.close());
  desktop.registerApprovalAgent(agent.id,bridge.mobileAgents);
  const follow=()=>bridge.execute({action:"session.follow",clientId:"phone",payload:{sessionId:agent.id}});
  const [p]=(await follow()).pendingInteractions;
  assert.equal(p.request.continued,true);
  assert.equal((await follow()).pendingInteractions.length,1);
  await bridge.execute({action:"event.answer",clientId:"phone",payload:{eventId:p.eventId,action:"accept",content:{q0:{selected:[],custom:"追加"}}}});
  assert.deepEqual(received,[agent,"late",{answers:[{id:"q",selected:[],custom:"追加"}]}]);
  assert.equal((await follow()).pendingInteractions.length,0);
});
