import { questionForm, questionAnswer } from "./user-questions.mjs";
import { createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { stat, writeFile } from "node:fs/promises";
import { hostname, platform as osPlatform } from "node:os";
import { mergeSessions, selectPermission, sortSessions } from "./protocol.mjs";
import { HistoryStore } from "./history-store.mjs";
import { DshNativeHistory, normalizeId } from "./dsh-native-history.mjs";
import { SessionIndex } from "./session-index.mjs";
import { SessionState } from "./session-state.mjs";
import { Workspace, pathInside } from "./workspace.mjs";
import { notifyCompletion } from "./notifier.mjs";

export const bridgeVersion = readPackageVersion();

// DSH 保留曾经打开的工作区。目录迁移、磁盘离线时仍然展示历史，但不能在错误路径上创建会话。
async function workspaceAvailable(path) {
  if (!path) return false;
  try { return (await stat(path)).isDirectory(); }
  catch { return false; }
}

// 附件落盘策略：ACP 不支持图片时把图片存进工作区；超过 10 MiB 拒绝；内联文本超过 256 KiB 也落盘。
const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024;
const MAX_INLINE_TEXT = 256 * 1024;
const MIME_EXTENSIONS = { "image/png": ".png", "image/jpeg": ".jpg", "image/gif": ".gif", "image/webp": ".webp" };

function normalizeConfigOptions(value) {
  if (!Array.isArray(value)) return [];
  return value.flatMap((raw) => {
    const id = String(raw?.id || raw?.configId || "").trim();
    if (!id) return [];
    const choices = Array.isArray(raw.options)
      ? raw.options.flatMap(group => Array.isArray(group?.options)
          ? group.options.map(o => ({ ...o, description: [group.name, o.description].filter(Boolean).join(" · ") }))
          : [group]).flatMap((choice) => {
          const optionValue = choice?.value ?? choice?.id;
          if (optionValue === undefined || optionValue === null) return [];
          return [{
            value: String(optionValue),
            name: String(choice?.name || choice?.label || optionValue),
            description: String(choice?.description || "")
          }];
        })
      : [];
    const currentValue = raw.currentValue ?? raw.value;
    const type = raw.type === "boolean" || typeof currentValue === "boolean" ? "boolean" : "select";
    return [{
      id,
      name: String(raw.name || raw.label || id),
      description: String(raw.description || ""),
      category: String(raw.category || "other"),
      type,
      currentValue: type === "boolean" ? Boolean(currentValue) : String(currentValue ?? ""),
      options: choices
    }];
  });
}

function normalizeAvailableCommands(value) {
  if (!Array.isArray(value)) return [];
  const seen = new Set();
  return value.slice(0, 100).flatMap((raw) => {
    if (raw?.type && raw.type !== "command") return [];
    const name = String(raw?.name || "").trim().replace(/^\/+/, "");
    if (!name || name.length > 80 || /\s/.test(name) || seen.has(name)) return [];
    seen.add(name);
    const input = raw?.input && typeof raw.input === "object" ? raw.input : null;
    return [{
      name,
      description: String(raw?.description || "").slice(0, 500),
      inputHint: String(input?.hint || input?.placeholder || "").slice(0, 160),
      acceptsInput: Boolean(input)
    }];
  });
}

function normalizeUsage(value, previous = null) {
  const used = Number(value?.used);
  const size = Number(value?.size);
  if (!Number.isSafeInteger(used) || used < 0 || !Number.isSafeInteger(size) || size <= 0) return null;
  const result = { used, size };
  // ACP v2 把 cost 定义为 patch：省略时保留，null 时清空，给值时替换。
  // v1 agent 也可能只在部分 usage_update 中附带累计成本，保留能避免 UI 闪烁。
  if (!Object.hasOwn(value || {}, "cost")) {
    if (previous?.cost) result.cost = previous.cost;
  } else if (value.cost !== null) {
    const amount = Number(value?.cost?.amount);
    const currency = String(value?.cost?.currency || "").trim();
    if (!Number.isFinite(amount) || amount < 0 || !currency || currency.length > 16) return null;
    result.cost = { amount, currency };
  }
  return result;
}

function normalizeRuntimeState(value) {
  if (!value || typeof value !== "object") return null;
  const state = String(value.state || "").trim();
  if (!state || state.length > 80) return null;
  const result = { state };
  if (Object.hasOwn(value, "stopReason")) result.stopReason = value.stopReason == null ? null : String(value.stopReason).slice(0, 120);
  if (Object.hasOwn(value, "error")) result.error = value.error ?? null;
  if (Array.isArray(value.background)) result.background = value.background.slice(0, 100);
  return result;
}

function invalidElicitation(message) {
  return Object.assign(new Error(message), { code: -32602 });
}

function primitiveMatchesType(value, type) {
  if (type === "string") return typeof value === "string";
  if (type === "boolean") return typeof value === "boolean";
  if (type === "integer") return Number.isSafeInteger(value);
  if (type === "number") return typeof value === "number" && Number.isFinite(value);
  return false;
}

function normalizeElicitationSchema(raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw) || raw.type !== "object") {
    throw invalidElicitation("Elicitation requestedSchema 必须是 object schema");
  }
  const source = raw.properties;
  if (!source || typeof source !== "object" || Array.isArray(source)) {
    throw invalidElicitation("Elicitation requestedSchema 缺少 properties");
  }
  const entries = Object.entries(source);
  if (entries.length === 0 || entries.length > 24) {
    throw invalidElicitation("Elicitation 字段数量必须在 1 到 24 之间");
  }
  const properties = {};
  for (const [name, value] of entries) {
    if (!/^[A-Za-z0-9_.-]{1,80}$/.test(name) || !value || typeof value !== "object" || Array.isArray(value)) {
      throw invalidElicitation("Elicitation 包含无效字段");
    }
    if (name === "__proto__") throw invalidElicitation("无效字段名称");
    const type = String(value.type || "");
    if (!["string", "boolean", "integer", "number", "array"].includes(type)) {
      throw invalidElicitation(`Elicitation 字段 ${name} 使用了不支持的类型`);
    }
    const property = {
      type,
      title: String(value.title || name).slice(0, 160),
      description: String(value.description || "").slice(0, 1000)
    };
    const multi = type === "array";
    const spec = multi ? value.items : value;
    const base = multi ? spec?.type ?? "string" : type;
    const variants = spec?.oneOf ?? spec?.anyOf;
    const choices = Array.isArray(variants)
      ? variants.map(o => ({ value: o?.const, title: String(o?.title ?? o?.const ?? "").slice(0, 160),
          description: String(o?.description || "").slice(0, 500) }))
      : Array.isArray(spec?.enum) ? spec.enum.map((v,i) => ({
          value: v, title: String(spec.enumNames?.[i] ?? v).slice(0,160), description: ""
        })) : [];
    if (choices.length > 100 || (multi && !choices.length) ||
        new Set(choices.map(c => c.value)).size !== choices.length ||
        choices.some(c => !primitiveMatchesType(c.value, base))) {
      throw invalidElicitation(`Elicitation 字段 ${name} 的选项无效`);
    }
    if (choices.length) property.choices = choices;
    if (multi) {
      property.minItems = value.minItems ?? 0;
      property.maxItems = Math.min(value.maxItems ?? choices.length, choices.length);
      if (!Number.isSafeInteger(property.minItems) || property.minItems < 0 ||
          !Number.isSafeInteger(property.maxItems) || property.maxItems < property.minItems) {
        throw invalidElicitation("多选数量范围无效");
      }
      if (Array.isArray(value.default) && value.default.every(v => choices.some(c => c.value === v))) {
        property.default = [...new Set(value.default)];
      }
    } else if (Object.hasOwn(value, "default") && primitiveMatchesType(value.default, type) &&
        (!choices.length || choices.some(c => c.value === value.default))) property.default = value.default;
    if (type === "string" && value.format) property.format = String(value.format);
    for (const key of ["minimum", "maximum", "minLength", "maxLength"]) {
      if (Number.isFinite(value[key])) property[key] = Number(value[key]);
    }
    properties[name] = property;
  }
  const required = Array.isArray(raw.required)
    ? [...new Set(raw.required.map(String).filter((name) => Object.hasOwn(properties, name)))]
    : [];
  return {
    type: "object",
    title: String(raw.title || "").slice(0, 160),
    description: String(raw.description || "").slice(0, 1000),
    properties,
    required
  };
}

function validateElicitationContent(schema, raw) {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw Object.assign(new Error("回答内容必须是对象"), { code: "elicitation-answer-invalid" });
  }
  const content = {};
  for (const name of schema.required) {
    if (!Object.hasOwn(raw, name) || raw[name] === null || raw[name] === "") {
      throw Object.assign(new Error(`请填写 ${schema.properties[name].title}`), { code: "elicitation-answer-invalid" });
    }
  }
  for (const [name, value] of Object.entries(raw)) {
    const property = schema.properties[name];
    if (Object.hasOwn(schema.properties, name) && property.type === "array") {
      if (!Array.isArray(value) || value.length < property.minItems || value.length > property.maxItems ||
          new Set(value).size !== value.length || value.some(v => !property.choices.some(c => c.value === v))) {
        throw Object.assign(new Error("多选回答无效"), { code: "elicitation-answer-invalid" });
      }
      content[name] = value;
      continue;
    }
    if (!property || !primitiveMatchesType(value, property.type)) {
      throw Object.assign(new Error(`字段 ${name} 的值无效`), { code: "elicitation-answer-invalid" });
    }
    if (property.choices && !property.choices.some((choice) => Object.is(choice.value, value))) {
      throw Object.assign(new Error(`字段 ${name} 不属于允许的选项`), { code: "elicitation-answer-invalid" });
    }
    if (property.type === "string") {
      if (property.minLength != null && value.length < property.minLength) throw Object.assign(new Error(`字段 ${name} 太短`), { code: "elicitation-answer-invalid" });
      if (property.maxLength != null && value.length > property.maxLength) throw Object.assign(new Error(`字段 ${name} 太长`), { code: "elicitation-answer-invalid" });
    } else {
      if (property.minimum != null && value < property.minimum) throw Object.assign(new Error(`字段 ${name} 小于最小值`), { code: "elicitation-answer-invalid" });
      if (property.maximum != null && value > property.maximum) throw Object.assign(new Error(`字段 ${name} 大于最大值`), { code: "elicitation-answer-invalid" });
    }
    content[name] = value;
  }
  return content;
}

function cloneBounded(value, maxBytes = 256 * 1024) {
  try {
    const serialized = JSON.stringify(value);
    if (serialized == null || Buffer.byteLength(serialized, "utf8") > maxBytes) return null;
    return JSON.parse(serialized);
  } catch {
    return null;
  }
}

function normalizePermissionOptions(value) {
  if (!Array.isArray(value)) return [];
  const seen = new Set();
  return value.slice(0, 64).flatMap((raw) => {
    const optionId = String(raw?.optionId || "").trim();
    if (!optionId || optionId.length > 256 || seen.has(optionId)) return [];
    seen.add(optionId);
    return [{
      optionId,
      name: (raw?.kind === "allow_once" && /^allow once$/i.test(raw.name) ? "允许一次"
        : raw?.kind === "reject_once" && /^reject( once)?$/i.test(raw.name) ? "拒绝"
        : String(raw?.name || optionId)).slice(0, 200),
      kind: String(raw?.kind || "").slice(0, 80)
    }];
  });
}

function normalizePermissionSubject(params) {
  const raw = params?.subject || (params?.toolCall ? { type: "tool_call", toolCall: params.toolCall } : null);
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const subject = cloneBounded(raw);
  if (!subject) return { type: "unknown", invalid: true, reason: "审批上下文过长或格式无效" };
  subject.type = String(subject.type || "unknown").slice(0, 80);
  return subject;
}

function extensionFor(name, mimeType) {
  const fromMime = MIME_EXTENSIONS[String(mimeType || "").toLowerCase()];
  if (fromMime) return fromMime;
  const match = String(name || "").match(/\.[a-zA-Z0-9]{1,8}$/);
  return match ? match[0].toLowerCase() : ".bin";
}

function readPackageVersion() {
  try {
    // 去掉可能的 UTF-8 BOM：某些编辑器/脚本会把 package.json 存成带 BOM 的 UTF-8。
    const text = readFileSync(new URL("../package.json", import.meta.url), "utf8").replace(/^\uFEFF/, "");
    return JSON.parse(text).version || "0.2.0";
  } catch { return "0.2.0"; }
}

const SUPPLEMENTAL_HISTORY_UPDATES = new Set([
  "tool_call_content_chunk",
  "terminal_update",
  "terminal_output_chunk",
  "plan",
  "plan_update",
  "plan_removed",
  "compaction_update",
  "compaction_summary_chunk"
]);

function contentReferencesTerminal(value, depth = 0) {
  if (depth > 5 || value == null) return false;
  if (Array.isArray(value)) return value.some((item) => contentReferencesTerminal(item, depth + 1));
  if (typeof value !== "object") return false;
  if (value.type === "terminal" && String(value.terminalId || "").trim()) return true;
  return Object.hasOwn(value, "content") && contentReferencesTerminal(value.content, depth + 1);
}

function contentReferencesRichResult(value, depth = 0) {
  if (depth > 5 || value == null) return false;
  if (Array.isArray(value)) return value.some((item) => contentReferencesRichResult(item, depth + 1));
  if (typeof value !== "object") return false;
  if (["terminal", "diff", "session"].includes(value.type)) return true;
  return Object.hasOwn(value, "content") && contentReferencesRichResult(value.content, depth + 1);
}

export function isSupplementalHistoryEntry(entry) {
  const update = entry?.update;
  const type = String(update?.sessionUpdate || update?.type || "");
  if (SUPPLEMENTAL_HISTORY_UPDATES.has(type)) return true;
  return (type === "tool_call" || type === "tool_call_update") &&
    (contentReferencesTerminal(update?.content) ||
      contentReferencesRichResult(update?.content) ||
      update?.capabilities?.cancel != null ||
      Object.hasOwn(update || {}, "rawOutput") ||
      Object.hasOwn(update || {}, "locations"));
}

export function mergeSupplementalHistory(nativeEntries, bridgeEntries) {
  const supplemental = (bridgeEntries || []).filter(isSupplementalHistoryEntry);
  return [...(nativeEntries || []), ...supplemental]
    .map((entry, index) => ({ entry, index }))
    .sort((a, b) => (Number(a.entry?.at) || 0) - (Number(b.entry?.at) || 0) || a.index - b.index)
    .map(({ entry }) => entry);
}

// Use a prefix offset so ongoing appends cannot shift older pages. Check the
// boundary against the current log before accepting a cursor after a rewind.
function historyCursor(id, rows, before) {
  return before + "." + createHash("sha256")
    .update(JSON.stringify([id, rows[before - 1], rows[before]]))
    .digest("base64url");
}

export function historyPage(sessionId, rows, limit, cursor, maxBytes = 4 * 1024 * 1024) {
  let end = rows.length;
  if (cursor !== undefined) {
    end = Number(String(cursor).split(".", 1)[0]);
    if (!Number.isSafeInteger(end) || end < 1 || end >= rows.length ||
        cursor !== historyCursor(sessionId, rows, end)) {
      throw Object.assign(new Error("历史已变化，请重新打开会话"), { code: "history-changed" });
    }
  }
  let start = end;
  let size = 2;
  const count = Number.isSafeInteger(limit) && limit > 0 ? limit : 1600;
  while (start > 0 && end - start < count) {
    const bytes = Buffer.byteLength(JSON.stringify(rows[start - 1])) + 1;
    // Keep a single large attachment intact, even if it exceeds the page target.
    if (start < end && size + bytes > maxBytes) break;
    start--;
    size += bytes;
  }
  return {
    history: rows.slice(start, end),
    ...(start ? { historyCursor: historyCursor(sessionId, rows, start) } : {}),
  };
}

// DSH Remote Bridge 协议实现（docs/PROTOCOL.md 第 4、5 节）。
// 只做协议映射与生命周期管理；relay 传输、进程启动由 index.mjs 注入。
export class Bridge {
  constructor(options = {}) {
    this.acp = options.acp;
    this.desktop = options.desktop;
    this.isSecure = options.isSecure || (() => false);
    this.dictations = new Map();
    this.send = options.send || (() => {});
    this.workspace = options.workspace || process.cwd();
    this.rootWorkspace = new Workspace(this.workspace, { worktreeRoot: options.worktreeRoot });
    this.workspace = this.rootWorkspace.root;
    this.deviceId = options.deviceId || `${hostname()}-${osPlatform()}`;
    this.name = options.name || hostname();
    this.platform = options.platform || `${osPlatform()} · ACP v1`;
    this.version = options.version || bridgeVersion;
    this.protocol = options.protocol ?? 1;
    this.approvalTimeoutMs = options.approvalTimeoutMs ?? Number(process.env.DSH_APPROVAL_TIMEOUT_MS || 600_000);
    this.history = options.history || new HistoryStore();
    this.nativeHistory = options.nativeHistory || new DshNativeHistory();
    this.sessionIndex = options.sessionIndex || new SessionIndex();
    this.sessionState = options.sessionState || new SessionState();
    this.notify = options.notify || notifyCompletion;
    this.push = options.push || (() => {});
    this.onStatus = options.onStatus || (() => {});

    this.latestFollow = new Map();
    this.subscribers = new Map();   // sessionId -> Set<clientId>
    this.clients = new Set();       // 见过的 clientId，用于 bridge.status 广播
    this.sessionCwds = new Map();
    this.knownSessions = new Map();
    this.resumed = new Set();
    this.resuming = new Map();
    this.sessionConfigOptions = new Map();
    this.sessionCommands = new Map();
    this.sessionUsage = new Map();
    this.sessionUpdateSeq = new Map();
    this.sessionUpdateJournal = new Map();
    this.sessionRewindCursors = new Map();
    this.sessionRuntime = new Map();
    this.sessionTools = new Map();
    this.sessionTerminals = new Map();
    this.sessionChildren = new Map();
    this.childParents = new Map();
    this.permissions = new Map();   // eventId -> { resolve, options, sessionId, timer }
    this.elicitations = new Map();  // eventId -> { resolve, schema, sessionId, timer }
    this.promptQueues = new Map();
    this.nativeWatchers = new Map();       // 只读会话：跟随 DSH 原生日志增量，模拟实时同步
    this.nativeWatchIntervalMs = options.nativeWatchIntervalMs ?? 800;
    this.catalogRevision = 0;
    this.detachCatalog = this.desktop?.onAdaptersChanged?.(() => {
      this.catalogRevision++;
      for (const [id, watcher] of this.nativeWatchers) void this.syncDesktopConfig(id, watcher);
    });
    this.permissionLookups = new Set();
    this.listClients = new Map();
    this.listCatalogs = new Map();
    this.listenDesktopApprovals();

    if (this.acp) {
      this.acp.onUpdate = (params) => this.handleUpdate(params);
      this.acp.onPermission = (params) => this.handleAcpPermission(params);
      this.acp.onElicitation = (params) => this.handleElicitation(params);
      this.acp.onRequestCancelled = (request) => this.handleAcpRequestCancelled(request);
      this.acp.onStatus = (status) => this.handleStatus(status);
    }
  }

  // Only handle DSH decisions for mobile-created sessions with an encrypted subscriber.
  listenDesktopApprovals() {
    this.mobileAgents = new WeakSet();
    this.detachQuestions = this.desktop?.onQuestions?.(async (source, next) => {
      const agent = source.agent;
      if (!this.canAnswerQuestions(agent) || source.signal?.aborted) return next();
      const request = questionForm(source.questions);
      if (!request) return next();
      const result = await this.openQuestions(agent, request, source);
      return result.action === "accept" ? result.content : next();
    });
    this.detachApproval = this.desktop?.onApproval?.(async (request, next) => {
      const id = request.agent.id;
      if (!this.mobileAgents.has(request.agent) || !this.subscribersOf(id).some(c => this.isSecure(c))) return next();
      if (request.signal?.aborted) return "cancelled";
      const dir = this.desktop.cwd(id);
      if (!dir) return next();
      this.requireAllowedCwd(dir, id);
      const eventId = randomUUID();
      const cancel = () => this.expirePermission(eventId, "DSH 已撤销审批");
      let subject;
      if (request.callId) {
        const history = await this.nativeHistory.read(id, { limit: 32 }).catch(() => []);
        const tool = history.findLast(row => row.update?.sessionUpdate === "tool_call"
          && row.update.toolCallId === request.callId && row.update.name === request.toolName)?.update;
        if (tool?.content) {
          const args = tool.content;
          subject = typeof args.command === "string"
            ? { type: "command", command: args.command, cwd: args.workdir || args.cwd || dir }
            : { type: "tool_call", toolCall: { toolCallId: request.callId, title: request.toolName,
                content: [{ type: "text", text: JSON.stringify(args, null, 2) }] } };
        }
        if (request.signal?.aborted) return "cancelled";
        if (!this.subscribersOf(id).some(c => this.isSecure(c))) return next();
      }
      const decision = this.handlePermission({
        sessionId: id,
        title: request.displayReason?.["zh-CN"] || request.displayReason?.zh || request.reason || `工具 ${request.toolName} 请求越权执行`,
        description: String(request.toolName || ""),
        subject,
        options: [
          { optionId: "reject", kind: "reject_once", name: "拒绝" },
          { optionId: "once", kind: "allow_once", name: "允许一次" }
        ]
      }, eventId);
      request.signal?.addEventListener("abort", cancel, { once: true });
      try {
        const { outcome } = await decision;
        if (request.signal?.aborted || outcome.outcome !== "selected") return "cancelled";
        return outcome.optionId === "once" ? "allowed-once" : "rejected";
      } finally { request.signal?.removeEventListener("abort", cancel); }
    });
  }

  canAnswerQuestions(agent) {
    if (!agent || !this.mobileAgents.has(agent) || this.desktop.questionAgent(agent.id) !== agent) return false;
    const cwd = this.desktop.cwd(agent.id);
    return !!cwd && this.allowsSession(agent.id, cwd) && this.subscribersOf(agent.id).some(c => this.isSecure(c));
  }

  openQuestions(agent, request, source, continuedId) {
    const sessionId = agent.id;
    const eventId = randomUUID();
    const abort = new AbortController();
    const cancel = () => this.expireElicitation(eventId, "桌面提问已结束");
    const callId = continuedId ?? source.wait?.callId;
    return new Promise(resolve => {
      const pending = {
        sessionId, eventId, request, schema: request.schema, desktop: true, agent, continuedId, callId,
        createdAt: Date.now(), resolve: result => {
          source.signal?.removeEventListener("abort", cancel);
          abort.abort();
          resolve(result);
        }
      };
      this.elicitations.set(eventId, pending);
      source.signal?.addEventListener("abort", cancel, { once: true });
      if (!continuedId && this.approvalTimeoutMs > 0) {
        pending.timer = setTimeout(cancel, this.approvalTimeoutMs);
        pending.timer.unref?.();
      }
      if (source.wait?.timed) {
        const stream = this.desktop.attachQuestionWait(agent, callId, abort.signal);
        if (!stream) { cancel(); return; }
        void (async () => {
          try {
            for await (const tick of stream) {
              if (abort.signal.aborted) break;
              if (Number.isFinite(tick.remainingMs)) request.expiresAt = Date.now() + tick.remainingMs;
            }
          } catch { /* DSH ends the stream on expiry or cancellation. */ }
          finally { if (!abort.signal.aborted) cancel(); }
        })();
      }
      this.sendTo(this.subscribersOf(sessionId).filter(c => this.isSecure(c)), {
        type: "event", sessionId, event: { type: "waterfall", event: "elicitation/request", eventId, request }
      });
      void this.push({ data: { kind: "question", sessionId, eventId } });
    });
  }

  syncQuestions(sessionId) {
    const agent = this.desktop?.questionAgent?.(sessionId);
    if (!this.canAnswerQuestions(agent)) return;
    const active = this.desktop.continuedQuestions(agent);
    const seen = new Set();
    for (const [id, p] of this.elicitations) {
      if (!p.desktop || p.sessionId !== sessionId) continue;
      if (p.agent !== agent || (p.continuedId && !active.some(q => q.callId === p.continuedId))) {
        this.expireElicitation(id);
      } else seen.add(p.callId);
    }
    for (const q of active) {
      if (!q.callId || seen.has(q.callId)) continue;
      const request = questionForm(q.questions, true);
      if (request) void this.openQuestions(agent, request, {}, q.callId);
    }
  }

  // ACP may send only a toolCallId after a desktop session is resumed.
  async handleAcpPermission(params) {
    const subject = normalizePermissionSubject(params);
    const call = subject?.type === "tool_call" ? subject.toolCall : null;
    const callId = call?.toolCallId || subject?.toolCallId;
    if (!params?.sessionId || !callId || subject?.invalid || call?.content?.length || call?.locations?.length) {
      return this.handlePermission(params);
    }
    const lookup = { id: String(params._acpRequestId) };
    this.permissionLookups.add(lookup);
    try {
      const history = await this.nativeHistory.read(params.sessionId, { limit: 32 });
      if (!this.permissionLookups.has(lookup)) return { outcome: { outcome: "cancelled" } };
      const tool = history.findLast(row => row.update?.sessionUpdate === "tool_call"
        && row.update.toolCallId === callId)?.update;
      const args = tool?.content;
      if (typeof args?.command === "string" && args.command.trim()) {
        const cwd = args.workdir || args.cwd || this.sessionCwds.get(params.sessionId);
        return this.handlePermission({ ...params, title: params.title || "允许执行这条命令？",
          description: params.description || tool.name,
          subject: { type: "command", command: args.command, cwd } });
      }
    } catch {
      // A missing native log must never select an option automatically.
    } finally {
      lookup.cancelled = !this.permissionLookups.delete(lookup);
    }
    if (lookup.cancelled) return { outcome: { outcome: "cancelled" } };
    return this.handlePermission(params);
  }

  // ---- 订阅 ----

  subscribe(sessionId, clientId) {
    if (!clientId) return;
    // 同一 clientId 只保留一个会话订阅，重复 follow 幂等。
    for (const [id, set] of this.subscribers) {
      if (id === sessionId) continue;
      set.delete(clientId);
      if (set.size === 0) {
        this.subscribers.delete(id);
        this.stopNativeWatch(id);
      }
    }
    let set = this.subscribers.get(sessionId);
    if (!set) this.subscribers.set(sessionId, set = new Set());
    set.add(clientId);
    this.clients.add(clientId);
  }

  // relay 转发 {type:"client.closed"} 时调用；收不到也不影响正确性。
  pruneClient(clientId) {
    this.latestFollow.delete(clientId);
    this.dictations.get(clientId)?.abort();
    this.dictations.delete(clientId);
    if (!clientId) return;
    this.clients.delete(clientId);
    this.listClients.delete(clientId);
    this.listCatalogs.delete(clientId);
    for (const [sessionId, set] of this.subscribers) {
      set.delete(clientId);
      if (set.size === 0) {
        this.subscribers.delete(sessionId);
        this.stopNativeWatch(sessionId);
      }
    }
  }

  subscribersOf(sessionId) { return [...(this.subscribers.get(sessionId) || [])]; }

  sendTo(clientIds, message) {
    for (const clientId of clientIds) this.send({ ...message, clientId });
  }

  broadcast(sessionId, message) {
    const clientIds = this.subscribersOf(sessionId);
    if (clientIds.length) this.sendTo(clientIds, { sessionId, ...message });
  }

  broadcastAll(message) {
    const clientIds = new Set(this.clients);
    for (const set of this.subscribers.values()) for (const id of set) clientIds.add(id);
    if (clientIds.size) this.sendTo(clientIds, message);
  }

  // ---- 只读会话的原生日志跟随 ----
  // 桌面端仍在写入的会话无法被另一 ACP 进程 resume；直接跟随 DSH 的 session.v*.jsonl.zstd
  // 追加帧，把新事件投影成与实时 ACP 相同的 acp.update，手机端即可边看边更新。

  startNativeWatch(sessionId, baseline, initialState = null) {
    let watcher = this.nativeWatchers.get(sessionId);
    if (watcher) {
      if (Number.isInteger(baseline) && baseline > watcher.baseline) watcher.baseline = baseline;
      return;
    }
    watcher = {
      baseline: Number.isInteger(baseline) ? baseline : 0,
      busy: false,
      timer: null,
      size: null,
      mtimeMs: null,
      stateJson: initialState ? JSON.stringify(initialState) : ""
    };
    this.nativeWatchers.set(sessionId, watcher);
    watcher.timer = setInterval(() => void this.pollNativeWatch(sessionId), this.nativeWatchIntervalMs);
    watcher.timer.unref?.();
    void this.pollNativeWatch(sessionId);
  }

  stopNativeWatch(sessionId) {
    const watcher = this.nativeWatchers.get(sessionId);
    if (!watcher) return;
    if (watcher.timer) clearInterval(watcher.timer);
    this.nativeWatchers.delete(sessionId);
  }

  async syncDesktopConfig(sessionId, watcher) {
    if (watcher.readingConfig || !this.desktop?.modelKey || this.resumed.has(sessionId)) return;
    const recipients = () => this.subscribersOf(sessionId).filter(c => this.isSecure(c));
    const key = () => JSON.stringify([this.catalogRevision, this.desktop.modelKey(sessionId)]);
    try {
      const cwd = this.desktop.cwd(sessionId);
      if (!cwd || !this.allowsSession(sessionId, cwd) || !recipients().length) return;
      const stamp = key();
      if (watcher.modelStamp === stamp) return;
      watcher.readingConfig = true;
      const items = await this.desktop.options(sessionId);
      if (this.nativeWatchers.get(sessionId) !== watcher || key() !== stamp ||
          this.desktop.cwd(sessionId) !== cwd || this.resumed.has(sessionId)) return;
      watcher.modelStamp = stamp;
      const clients = recipients();
      if (clients.length) this.sendTo(clients, { type: "session.config.update", sessionId, items });
    } catch { /* A desktop plugin can be reloading. Keep history streaming. */ }
    finally { watcher.readingConfig = false; }
  }

  async pollNativeWatch(sessionId) {
    const watcher = this.nativeWatchers.get(sessionId);
    if (!watcher || watcher.busy) return;
    if (this.subscribersOf(sessionId).length === 0) {
      this.stopNativeWatch(sessionId);
      return;
    }
    watcher.busy = true;
    try {
      void this.syncDesktopConfig(sessionId, watcher);
      this.syncQuestions(sessionId);
      if (this.desktop?.goalsAvailable && this.desktop.cwd(sessionId) && this.allowsSession(sessionId, this.desktop.cwd(sessionId))) {
        const clients = this.subscribersOf(sessionId).filter(c => this.isSecure(c));
        if (clients.length) {
          const goal = this.desktop.goal(sessionId);
          const state = JSON.stringify(goal);
          if (state !== watcher.goalJson) {
            watcher.goalJson = state;
            this.sendTo(clients, { type: "goal.update", sessionId, goal });
          }
        }
      }
      // 真实 DshNativeHistory 提供 find()：无新字节时不做整段解码。
      if (typeof this.nativeHistory.find === "function") {
        const file = await this.nativeHistory.find(sessionId);
        if (!file) return;
        const info = await stat(file);
        if (watcher.size === info.size && watcher.mtimeMs === info.mtimeMs) return;
        watcher.size = info.size;
        watcher.mtimeMs = info.mtimeMs;
      }
      let entries;
      let total;
      let nativeState = null;
      if (typeof this.nativeHistory.readWithTotal === "function") {
        // 跟随器必须解码整份日志拿单调递增的总数；默认 4 MiB 尾部窗口在长会话
        // 继续增长时会向前滑动，导致按总数切片重复/漏发。
        const snapshot = await this.nativeHistory.readWithTotal(sessionId, {
          limit: 0,
          maxBytes: Number.MAX_SAFE_INTEGER
        });
        entries = snapshot.entries;
        total = snapshot.total;
        nativeState = snapshot.meta || null;
      } else {
        entries = await this.nativeHistory.read(sessionId, { limit: 0 });
        total = entries.length;
      }
      if (total < watcher.baseline) {
        // 日志被截断/重写时重新对齐游标，不重复补发旧内容。
        watcher.baseline = total;
        return;
      }
      const fresh = total > watcher.baseline ? entries.slice(watcher.baseline) : [];
      if (total > watcher.baseline) watcher.baseline = total;
      if (fresh.length) await this.emitNativeEntries(sessionId, fresh);
      if (nativeState) {
        const stateJson = JSON.stringify(nativeState);
        if (stateJson !== watcher.stateJson) {
          watcher.stateJson = stateJson;
          await this.emitNativeState(sessionId, nativeState);
        }
      }
    } catch {
      // 下一轮继续；文件暂时被锁/截断不能终止跟随。
    } finally {
      watcher.busy = false;
    }
  }

  async emitNativeEntries(sessionId, entries) {
    for (const entry of entries) {
      if (!entry) continue;
      let update;
      if (entry.kind === "user") {
        update = {
          sessionUpdate: "user_message",
          messageId: entry.messageId,
          promptId: entry.promptId,
          content: Array.isArray(entry.content) && entry.content.length
            ? entry.content
            : [{ type: "text", text: entry.text || "" }]
        };
      } else if (entry.kind === "update" && entry.update) {
        update = entry.update;
      } else {
        continue;
      }
      // 保留原生日志时间，手机端可显示与桌面端一致的消息时间与活动时间。
      if (entry.at) update = { ...update, at: entry.at };
      const updateSeq = (this.sessionUpdateSeq.get(sessionId) || 0) + 1;
      this.sessionUpdateSeq.set(sessionId, updateSeq);
      const journal = this.sessionUpdateJournal.get(sessionId) || [];
      journal.push({ updateSeq, update });
      if (journal.length > 512) journal.splice(0, journal.length - 512);
      this.sessionUpdateJournal.set(sessionId, journal);
      this.recordCancelableWork(sessionId, update);
      this.broadcast(sessionId, { type: "acp.update", updateSeq, update });
    }
  }

  async emitNativeState(sessionId, state) {
    const update = { sessionUpdate: "native_state", ...state };
    const updateSeq = (this.sessionUpdateSeq.get(sessionId) || 0) + 1;
    this.sessionUpdateSeq.set(sessionId, updateSeq);
    const journal = this.sessionUpdateJournal.get(sessionId) || [];
    journal.push({ updateSeq, update });
    if (journal.length > 512) journal.splice(0, journal.length - 512);
    this.sessionUpdateJournal.set(sessionId, journal);
    this.broadcast(sessionId, { type: "acp.update", updateSeq, update });
  }

  // ---- ACP 事件 ----

  async handleUpdate(params) {
    // ACP notice 是瞬时通知，规范明确不应在恢复历史中重放；其余更新（尤其
    // compaction）需要持久化，才能在移动端断线重连后重建稳定时间线。
    const updateSeq = (this.sessionUpdateSeq.get(params.sessionId) || 0) + 1;
    if (params.update?.sessionUpdate !== "notice") {
      await this.history.append(params.sessionId, { kind: "update", updateSeq, update: params.update });
    }
    this.sessionUpdateSeq.set(params.sessionId, updateSeq);
    const journal = this.sessionUpdateJournal.get(params.sessionId) || [];
    journal.push({ updateSeq, update: params.update });
    if (journal.length > 512) journal.splice(0, journal.length - 512);
    this.sessionUpdateJournal.set(params.sessionId, journal);
    this.broadcast(params.sessionId, { type: "acp.update", updateSeq, update: params.update });
    if (params.update?.sessionUpdate === "cursor_update") {
      const cursorId = String(params.update.cursorId || "").trim();
      const cursorCapabilities = params.update.capabilities || {};
      if (cursorId && Object.prototype.hasOwnProperty.call(cursorCapabilities, "rewind")) {
        this.sessionRewindCursors.set(params.sessionId, { cursorId });
      } else {
        this.sessionRewindCursors.delete(params.sessionId);
      }
    }
    const owningParentSessionId = this.childParents.get(params.sessionId);
    if (owningParentSessionId) {
      this.broadcast(owningParentSessionId, {
        type: "acp.child.update",
        childSessionId: params.sessionId,
        updateSeq,
        update: params.update
      });
    }
    if (params.update?.sessionUpdate === "config_option_update") {
      const options = normalizeConfigOptions(params.update.configOptions || params.update.options);
      this.sessionConfigOptions.set(params.sessionId, options);
      this.broadcast(params.sessionId, { type: "session.config.update", items: options });
    }
    if (params.update?.sessionUpdate === "available_commands_update") {
      const commands = normalizeAvailableCommands(params.update.availableCommands);
      this.sessionCommands.set(params.sessionId, commands);
      this.broadcast(params.sessionId, { type: "session.commands.update", items: commands });
    }
    if (params.update?.sessionUpdate === "usage_update") {
      const usage = normalizeUsage(params.update, this.sessionUsage.get(params.sessionId));
      if (usage) {
        this.sessionUsage.set(params.sessionId, usage);
        this.broadcast(params.sessionId, { type: "session.usage.update", usage });
      }
    }
    if (params.update?.sessionUpdate === "state_update") {
      const state = normalizeRuntimeState(params.update);
      if (state) {
        this.sessionRuntime.set(params.sessionId, state);
        this.broadcast(params.sessionId, { type: "session.state.update", state });
        const parentSessionId = this.childParents.get(params.sessionId);
        if (parentSessionId) {
          const children = this.sessionChildren.get(parentSessionId);
          const child = children?.get(params.sessionId);
          if (child) child.state = state;
          this.publishSubagents(parentSessionId);
        }
      }
    }
    if (params.update?.sessionUpdate === "subagent_update") {
      this.recordSubagent(params.sessionId, params.update);
      this.publishSubagents(params.sessionId);
    }
    this.recordCancelableWork(params.sessionId, params.update);
  }

  recordCancelableWork(sessionId, update) {
    const type = String(update?.sessionUpdate || update?.type || "");
    if (type === "tool_call" || type === "tool_call_update") {
      const id = String(update.toolCallId || "").trim();
      if (!id) return;
      let tools = this.sessionTools.get(sessionId);
      if (!tools) this.sessionTools.set(sessionId, tools = new Map());
      const state = tools.get(id) || { toolCallId: id, status: "pending" };
      for (const key of ["status", "capabilities"]) {
        if (!Object.hasOwn(update, key)) continue;
        if (update[key] == null) delete state[key];
        else state[key] = structuredClone(update[key]);
      }
      tools.set(id, state);
      return;
    }
    if (type === "terminal_update") {
      const id = String(update.terminalId || "").trim();
      if (!id) return;
      let terminals = this.sessionTerminals.get(sessionId);
      if (!terminals) this.sessionTerminals.set(sessionId, terminals = new Map());
      const state = terminals.get(id) || { terminalId: id };
      for (const key of ["exitStatus", "capabilities"]) {
        if (!Object.hasOwn(update, key)) continue;
        if (update[key] == null) delete state[key];
        else state[key] = structuredClone(update[key]);
      }
      terminals.set(id, state);
    }
  }

  recordSubagent(parentSessionId, update) {
    const childSessionId = String(update?.sessionId || "").trim();
    if (!childSessionId || childSessionId === parentSessionId) return;
    let children = this.sessionChildren.get(parentSessionId);
    if (!children) this.sessionChildren.set(parentSessionId, children = new Map());
    const child = children.get(childSessionId) || { sessionId: childSessionId, parentSessionId };
    for (const key of ["title", "description", "cwd", "additionalDirectories", "capabilities"]) {
      if (Object.hasOwn(update, key)) child[key] = update[key] ?? null;
    }
    if (Object.hasOwn(update, "state")) child.state = normalizeRuntimeState(update.state);
    children.set(childSessionId, child);
    this.childParents.set(childSessionId, parentSessionId);
  }

  subagentSnapshot(parentSessionId) {
    return [...(this.sessionChildren.get(parentSessionId)?.values() || [])].map((item) => structuredClone(item));
  }

  subagentUpdateSnapshot(parentSessionId) {
    return this.subagentSnapshot(parentSessionId).flatMap((child) =>
      (this.sessionUpdateJournal.get(child.sessionId) || [])
        .filter((item) => item.update?.sessionUpdate !== "notice")
        .slice(-100)
        .map((item) => ({ childSessionId: child.sessionId, ...structuredClone(item) }))
    );
  }

  publishSubagents(parentSessionId) {
    this.broadcast(parentSessionId, { type: "session.subagents.update", items: this.subagentSnapshot(parentSessionId) });
  }

  // 审批请求在手机短暂离线时仍保留到超时；重连 follow 会补发未决审批。
  handlePermission(params, desktopEventId = null) {
    const sourceSessionId = String(params?.sessionId || "").trim();
    // 权限请求必须绑定到一个可见会话。上游参数损坏时直接取消，不能创建
    // 一个无法在手机端正确归属、却仍可能被批准的悬空请求。
    if (!sourceSessionId) {
      return Promise.resolve({ outcome: { outcome: "cancelled" } });
    }
    return new Promise((resolve) => {
      const sessionId = this.childParents.get(sourceSessionId) || sourceSessionId;
      const clientIds = this.subscribersOf(sessionId);
      const eventId = desktopEventId || randomUUID();
      const subject = normalizePermissionSubject(params);
      const subjectToolCall = subject?.type === "tool_call" ? subject.toolCall : null;
      if (subjectToolCall && typeof subjectToolCall === "object") {
        this.recordCancelableWork(sourceSessionId, {
          ...subjectToolCall,
          sessionUpdate: "tool_call_update"
        });
      }
      const options = subject?.invalid ? [] : normalizePermissionOptions(params.options);
      const legacyToolCallId = params.toolCall?.toolCallId || subjectToolCall?.toolCallId || subject?.toolCallId || "";
      const request = {
        title: String(params.title || "DSH 请求操作授权").slice(0, 300),
        ...(params.description != null
          ? { description: String(params.description).slice(0, 8000) }
          : { reason: `工具调用 ${legacyToolCallId}` }),
        ...(subject ? { subject } : {}),
        ...(sourceSessionId !== sessionId ? { childSessionId: sourceSessionId } : {}),
        options
      };
      const pending = {
        resolve,
        desktop: !!desktopEventId,
        options,
        sessionId,
        sourceSessionId,
        acpRequestId: params._acpRequestId == null ? null : String(params._acpRequestId),
        request,
        createdAt: Date.now(),
        timer: undefined
      };
      if (this.approvalTimeoutMs > 0) {
        pending.timer = setTimeout(() => this.expirePermission(eventId, "审批请求超时"), this.approvalTimeoutMs);
        pending.timer.unref?.();
      }
      this.permissions.set(eventId, pending);
      void this.push({
        data: { kind: "approval", sessionId, eventId }
      });
      this.sendTo(desktopEventId ? clientIds.filter(c => this.isSecure(c)) : clientIds, {
        type: "event",
        sessionId,
        event: {
          type: "waterfall",
          event: "approval/request",
          eventId,
          request
        }
      });
    });
  }

  permissionSnapshot(sessionId) {
    return [...this.permissions.entries()]
      .filter(([, pending]) => pending.sessionId === sessionId)
      .map(([eventId, pending]) => ({
        type: "waterfall",
        event: "approval/request",
        eventId,
        request: pending.request,
        createdAt: pending.createdAt
      }));
  }

  handleElicitation(params) {
    if (params?.mode !== "form") throw invalidElicitation("仅支持 form elicitation");
    const sourceSessionId = String(params?.sessionId || "").trim();
    if (!sourceSessionId) throw invalidElicitation("远程问答必须绑定会话");
    const schema = normalizeElicitationSchema(params.requestedSchema);
    const sessionId = this.childParents.get(sourceSessionId) || sourceSessionId;
    const clientIds = this.subscribersOf(sessionId);
    const eventId = randomUUID();
    const request = {
      title: String(params.title || schema.title || "DSH 需要你的回答").slice(0, 160),
      message: String(params.message || "").slice(0, 4000),
      schema,
      ...(params.toolCallId ? { toolCallId: String(params.toolCallId).slice(0, 256) } : {}),
      ...(sourceSessionId !== sessionId ? { childSessionId: sourceSessionId } : {})
    };
    return new Promise((resolve) => {
      const pending = {
        resolve,
        schema,
        sessionId,
        sourceSessionId,
        acpRequestId: params._acpRequestId == null ? null : String(params._acpRequestId),
        request,
        createdAt: Date.now(),
        timer: undefined
      };
      if (this.approvalTimeoutMs > 0) {
        pending.timer = setTimeout(() => this.expireElicitation(eventId, "回答请求超时"), this.approvalTimeoutMs);
        pending.timer.unref?.();
      }
      this.elicitations.set(eventId, pending);
      void this.push({ data: { kind: "question", sessionId, eventId } });
      this.sendTo(clientIds, {
        type: "event",
        sessionId,
        event: { type: "waterfall", event: "elicitation/request", eventId, request }
      });
    });
  }

  elicitationSnapshot(sessionId) {
    return [...this.elicitations.entries()]
      .filter(([, pending]) => pending.sessionId === sessionId)
      .map(([eventId, pending]) => ({
        type: "waterfall",
        event: "elicitation/request",
        eventId,
        request: pending.request,
        createdAt: pending.createdAt
      }));
  }

  interactionSnapshot(sessionId) {
    return [...this.permissionSnapshot(sessionId), ...this.elicitationSnapshot(sessionId)]
      .sort((a, b) => (a.createdAt || 0) - (b.createdAt || 0));
  }

  expirePermission(eventId, reason = "审批请求已失效") {
    const pending = this.permissions.get(eventId);
    if (!pending) return false;
    this.permissions.delete(eventId);
    clearTimeout(pending.timer);
    pending.resolve({ outcome: { outcome: "cancelled" } });
    this.broadcast(pending.sessionId, { type: "event", event: { type: "cancel", eventId, reason } });
    return true;
  }

  expireElicitation(eventId, reason = "回答请求已失效") {
    const pending = this.elicitations.get(eventId);
    if (!pending) return false;
    this.elicitations.delete(eventId);
    clearTimeout(pending.timer);
    pending.resolve({ action: "cancel" });
    this.broadcast(pending.sessionId, { type: "event", event: { type: "cancel", eventId, reason } });
    return true;
  }

  cancelPermissions(reason) {
    this.permissionLookups.clear();
    for (const eventId of [...this.permissions.keys()]) this.expirePermission(eventId, reason);
  }

  cancelElicitations(reason) {
    for (const eventId of [...this.elicitations.keys()]) this.expireElicitation(eventId, reason);
  }

  handleAcpRequestCancelled({ method, requestId } = {}) {
    const id = requestId == null ? null : String(requestId);
    if (id == null) return false;
    if (method === "session/request_permission") {
      for (const lookup of this.permissionLookups) {
        if (lookup.id === id) return this.permissionLookups.delete(lookup);
      }
      const found = [...this.permissions.entries()].find(([, pending]) => pending.acpRequestId === id);
      return found ? this.expirePermission(found[0], "DSH 已撤销审批请求") : false;
    }
    if (method === "elicitation/create") {
      const found = [...this.elicitations.entries()].find(([, pending]) => pending.acpRequestId === id);
      return found ? this.expireElicitation(found[0], "DSH 已撤销回答请求") : false;
    }
    return false;
  }

  handleStatus(status) {
    if (status?.acp === "failed" || status?.acp === "restarting") {
      // 进程重启后旧审批与新进程无关，全部按取消处理；resume 状态也失效。
      this.cancelPermissions("ACP 进程已重启");
      this.cancelElicitations("ACP 进程已重启");
      this.resumed.clear();
      this.resuming.clear();
      this.sessionRuntime.clear();
      this.sessionTools.clear();
      this.sessionTerminals.clear();
      this.sessionChildren.clear();
      this.childParents.clear();
    }
    this.broadcastAll({ type: "bridge.status", acp: status?.acp || "failed", message: status?.message || "" });
    this.onStatus(status);
  }

  // ---- 队列 ----

  queueFor(sessionId) {
    if (!this.promptQueues.has(sessionId)) {
      this.promptQueues.set(sessionId, {
        running: false,
        active: null,
        items: [],
        completedPromptIds: new Set(),
        submissions: new Map(),
        restored: false,
        restoring: null
      });
    }
    return this.promptQueues.get(sessionId);
  }

  async ensureQueueRestored(sessionId) {
    const queue = this.queueFor(sessionId);
    if (queue.restored) return queue;
    if (queue.restoring) return queue.restoring;
    queue.restoring = (async () => {
      const state = await this.sessionState.get(sessionId).catch(() => ({}));
      for (const id of Array.isArray(state.completedPromptIds) ? state.completedPromptIds.slice(-128) : []) {
        if (id) queue.completedPromptIds.add(String(id));
      }
      let reconciled = false;
      for (const raw of Array.isArray(state.pendingPrompts) ? state.pendingPrompts : []) {
        if (!raw?.id || !Array.isArray(raw.content)) continue;
        if (queue.completedPromptIds.has(String(raw.id))) continue;
        // Only the item already dispatched before shutdown can have reached DSH.
        // Never collapse queued messages just because their text matches.
        if (Number.isSafeInteger(raw.dispatchedAt) && raw.dispatchedAt > 0) {
          const history = await this.nativeHistory.read(sessionId, { limit: 0, maxBytes: Number.MAX_SAFE_INTEGER });
          const delivered = history.some(entry => entry.kind === "user" && entry.at >= raw.dispatchedAt &&
            (entry.promptId ? entry.promptId === raw.id :
              raw.content.length > 0 && entry.content?.length === raw.content.length &&
              raw.content.every((block, i) => block.type === "text" && entry.content[i]?.type === "text" &&
                entry.content[i].text === block.text)));
          if (delivered) {
            this.rememberCompletedPrompt(queue, String(raw.id));
            reconciled = true;
            continue;
          }
        }
        queue.items.push({
          id: String(raw.id),
          text: String(raw.text || ""),
          content: raw.content,
          textIndex: Number.isInteger(raw.textIndex) ? raw.textIndex : undefined,
          mode: raw.mode === "steer" ? "steer" : "queue",
          createdAt: Number(raw.createdAt) || Date.now(),
          resolve: () => {},
          reject: (error) => process.stderr.write(`[queue/recovered] ${sessionId}: ${error.message}\n`)
        });
      }
      if (reconciled) await this.persistQueue(sessionId);
      queue.restored = true;
      queue.restoring = null;
      return queue;
    })();
    return queue.restoring;
  }

  serializedQueue(queue) {
    return [queue.active, ...queue.items]
      .filter(Boolean)
      .map((item) => ({
        id: item.id,
        text: item.text,
        content: item.content,
        textIndex: item.textIndex,
        mode: item.mode,
        createdAt: item.createdAt,
        ...(item.dispatchedAt ? { dispatchedAt: item.dispatchedAt } : {})
      }));
  }

  async persistQueue(sessionId) {
    const queue = this.queueFor(sessionId);
    await this.sessionState.update(sessionId, {
      pendingPrompts: this.serializedQueue(queue),
      completedPromptIds: [...queue.completedPromptIds]
    });
  }

  rememberCompletedPrompt(queue, promptId) {
    if (!promptId) return;
    queue.completedPromptIds.delete(promptId);
    queue.completedPromptIds.add(promptId);
    while (queue.completedPromptIds.size > 128) {
      queue.completedPromptIds.delete(queue.completedPromptIds.values().next().value);
    }
  }

  queueSnapshot(sessionId) {
    const queue = this.queueFor(sessionId);
    return { running: queue.running, items: queue.items.map((item) => ({ id: item.id, text: item.text, mode: item.mode, createdAt: item.createdAt })) };
  }

  publishQueue(sessionId, started) {
    this.broadcast(sessionId, {
      type: "queue.update", ...this.queueSnapshot(sessionId),
      ...(started ? { started: { id: started.id, text: started.text } } : {})
    });
  }

  async pump(sessionId) {
    const queue = this.queueFor(sessionId);
    if (queue.running || queue.items.length === 0) return;
    const item = queue.items.shift();
    queue.running = true;
    queue.active = item;
    item.dispatchedAt = Date.now();
    try {
      await this.persistQueue(sessionId);
      this.publishQueue(sessionId, item);
      // 只在真正开始执行时写入 Bridge 历史；排队期间允许编辑/删除，历史必须反映最终文本。
      await this.history.append(sessionId, { kind: "user", text: item.text, content: item.content });
      // 新 prompt 必须等待提供方发出属于它的新 rewind cursor；旧游标不可复用。
      this.sessionRewindCursors.delete(sessionId);
      // session/prompt 不设超时（长任务），但进程退出会以 acp-exited 失败，session/cancel 也能打断。
      const result = await this.acp.request("session/prompt", { sessionId, prompt: item.content }, { timeoutMs: 0 });
      this.rememberCompletedPrompt(queue, item.id);
      // 先持久化完成回执，再答复手机。即使答复在网络中丢失，同一 promptId
      // 重试也不会再次执行；若恰好在这里崩溃，恢复时会跳过同时存在的 pending 项。
      await this.persistQueue(sessionId);
      item.resolve(result);
      void this.notify({ sessionId, stopReason: result?.stopReason || "end_turn" });
      void this.push({
        data: { kind: "completed", sessionId, eventId: item.id, stopReason: result?.stopReason || "end_turn" }
      });
    } catch (error) {
      item.reject(error);
    } finally {
      queue.active = null;
      queue.running = false;
      await this.persistQueue(sessionId).catch((error) => process.stderr.write(`[queue/persist] ${error.message}\n`));
      this.publishQueue(sessionId);
      void this.pump(sessionId);
    }
  }

  async submitPrompt(payload, desktop = null) {
    const sessionId = payload.sessionId;
    const requestedPromptId = String(payload.promptId || "").trim();
    const queue = await this.ensureQueueRestored(sessionId);
    if (requestedPromptId) {
      const submitting = queue.submissions.get(requestedPromptId);
      if (submitting) return submitting;
      const state = queue.completedPromptIds.has(requestedPromptId)
        ? "completed"
        : queue.active?.id === requestedPromptId
          ? "running"
          : queue.items.some((item) => item.id === requestedPromptId)
            ? "queued"
            : null;
      if (state) return { accepted: true, duplicate: true, promptId: requestedPromptId, state };
    }
    const operation = desktop
      ? this.submitDesktopPrompt(payload, desktop, queue, requestedPromptId)
      : this.submitPromptOnce(payload, queue, requestedPromptId);
    if (requestedPromptId) queue.submissions.set(requestedPromptId, operation);
    try {
      return await operation;
    } finally {
      if (queue.submissions.get(requestedPromptId) === operation) queue.submissions.delete(requestedPromptId);
    }
  }

  async submitDesktopPrompt(payload, desktop, queue, promptId) {
    const { sessionId } = payload;
    const saved = await this.sessionState.get(sessionId);
    // Older mobile forks have a locally recorded parent but no transport flag.
    // Adopt only on an encrypted mobile submission, never from viewing a thread.
    if (saved.mobileDesktop == null && saved.forkedFrom && saved.forkedFrom !== sessionId) {
      const row = await this.sessionIndex.get(sessionId);
      if (row?.origin === "user" && row.cwd && this.allowsSession(sessionId, row.cwd) &&
          row.cwd === desktop.cwd(sessionId)) {
        desktop.registerApprovalAgent?.(sessionId, this.mobileAgents);
      }
    }
    const { goal } = saved;
    if (!desktop.goalsAvailable && goal?.status === "active" && goal.objective) {
      const content = payload.content ?? [{ type: "text", text: payload.text }];
      payload = { ...payload, content: [{ type: "text", text: "持续目标：" + goal.objective }, ...content] };
    }
    const result = await desktop.prompt(payload);
    if (promptId && result?.accepted !== false) {
      this.rememberCompletedPrompt(queue, promptId);
      await this.persistQueue(sessionId);
    }
    return result;
  }

  async submitPromptOnce(payload, queue, requestedPromptId) {
    const sessionId = payload.sessionId;
    const text = payload.text || "";
    const contentWorkspace = this.workspaceFor({ sessionId });
    const original = payload.content || [{ type: "text", text }];
    // 记录可编辑正文在内容块里的位置，避免编辑时覆盖目标或已落盘的附件引用。
    let textIndex = text && original[0]?.type === "text" && original[0].text === text ? 0 : -1;
    let content = await this.prepareContent(original, contentWorkspace);
    const meta = await this.sessionState.get(sessionId).catch(() => ({}));
    if (meta.goal?.status === "active" && meta.goal?.objective) {
      if (textIndex >= 0) textIndex++;
      content = [
        { type: "text", text: `持续目标（在完成前持续遵循）：${meta.goal.objective}` },
        ...content
      ];
    }
    const { steering } = this.acpCapabilities();
    if (payload.mode === "steer" && queue.running && steering) {
      const result = await this.acp.request("_session/steering", {
        sessionId,
        prompt: content,
        _meta: { steering: { idleBehavior: "promptRequired" } }
      });
      if (result?.outcome === "injected" || result?.outcome === "startedNewTurn") {
        this.rememberCompletedPrompt(queue, requestedPromptId);
        await this.persistQueue(sessionId);
        return { stopReason: "steered", steering: result.outcome };
      }
      if (result?.outcome !== "promptRequired") {
        throw Object.assign(new Error("DSH 无法把纠偏注入当前任务"), {
          code: "steer-failed",
          data: { outcome: result?.outcome || "unknown" }
        });
      }
      // turn 在请求抵达前已经结束：保持输入，按普通 Queue 生命周期发送。
    } else if (payload.mode === "steer" && queue.running) {
      // 兼容不支持原生 steering 的 DSH：明确取消旧 turn 后把纠偏放到队首。
      this.acp.notify("session/cancel", { sessionId });
    }
    return new Promise((resolve, reject) => {
      const item = { id: requestedPromptId || randomUUID(), text, content, textIndex, mode: payload.mode || "queue", createdAt: Date.now(), resolve, reject };
      if (payload.mode === "steer") queue.items.unshift(item); else queue.items.push(item);
      void this.persistQueue(sessionId).then(() => {
        this.publishQueue(sessionId);
        void this.pump(sessionId);
      }).catch((error) => {
        queue.items = queue.items.filter((candidate) => candidate !== item);
        reject(error);
      });
    });
  }

  async updateQueuedPrompt(payload) {
    const queue = await this.ensureQueueRestored(payload.sessionId);
    const item = queue.items.find((candidate) => candidate.id === payload.promptId);
    if (!item) throw Object.assign(new Error("待发送消息不存在或已经开始执行"), { code: "queue-item-not-found" });
    const text = String(payload.text || "").trim();
    if (!text) throw Object.assign(new Error("待发送消息不能为空"), { code: "queue-item-invalid" });
    const [block] = await this.prepareContent([{ type: "text", text }], this.workspaceFor(payload));
    if (!queue.items.includes(item)) {
      throw Object.assign(new Error("该消息已经开始执行"), { code: "queue-item-not-found" });
    }
    const index = item.textIndex ?? item.content.findIndex((part) =>
      part?.type === "text" && part.text === item.text && item.text);
    if (index >= 0 && index < item.content.length && item.content[index]?.type === "text") {
      item.content[index] = block;
    } else {
      if (item.text && item.textIndex == null) {
        throw Object.assign(new Error("无法定位旧队列的消息正文，已保留原内容"), { code: "queue-item-invalid" });
      }
      item.content.push(block);
      item.textIndex = item.content.length - 1;
    }
    item.text = text;
    if (payload.mode === "queue" || payload.mode === "steer") item.mode = payload.mode;
    await this.persistQueue(payload.sessionId);
    this.publishQueue(payload.sessionId);
    return this.queueSnapshot(payload.sessionId);
  }

  async removeQueuedPrompt(payload) {
    const queue = await this.ensureQueueRestored(payload.sessionId);
    const index = queue.items.findIndex((candidate) => candidate.id === payload.promptId);
    if (index < 0) throw Object.assign(new Error("待发送消息不存在或已经开始执行"), { code: "queue-item-not-found" });
    const [item] = queue.items.splice(index, 1);
    item.resolve({ stopReason: "cancelled", removed: true });
    await this.persistQueue(payload.sessionId);
    this.publishQueue(payload.sessionId);
    return this.queueSnapshot(payload.sessionId);
  }

  // ACP 声明不支持图片（DSH 当前 promptCapabilities.image === false）时，把图片落到
  // 工作区并改写成文本引用：agent 可以用自己的文件工具打开，比直接报错有用得多。
  // 过大的文本块同理落盘，避免把几十 MB 文本塞进模型上下文。
  async prepareContent(content, workspace = this.rootWorkspace) {
    const imagesSupported = this.acpCapabilities().prompt.image !== false;
    const blocks = [];
    for (const block of content) {
      if (block?.type === "image") {
        if (imagesSupported) { blocks.push(block); continue; }
        const saved = await this.saveAttachment(block, workspace);
        blocks.push({ type: "text", text: `用户附上了一张图片，已保存到工作区：\`${saved.path}\`（${saved.bytes} 字节）。请用文件工具查看它。` });
        continue;
      }
      if (block?.type === "text" && typeof block.text === "string" && block.text.length > MAX_INLINE_TEXT) {
        const saved = await this.saveAttachment({ type: "text", data: Buffer.from(block.text, "utf8").toString("base64"), name: "attachment.txt" }, workspace);
        blocks.push({ type: "text", text: `${block.text.slice(0, 200)}…（内容过长，完整内容已保存到工作区：\`${saved.path}\`）` });
        continue;
      }
      blocks.push(block);
    }
    return blocks;
  }

  async saveAttachment({ data, name, mimeType }, workspace = this.rootWorkspace) {
    const raw = String(data || "");
    const buffer = Buffer.from(raw, "base64");
    if (!buffer.length) throw Object.assign(new Error("附件内容为空"), { code: "attachment-invalid" });
    if (buffer.length > MAX_ATTACHMENT_BYTES) {
      throw Object.assign(new Error("附件超过 10 MiB"), { code: "attachment-too-large" });
    }
    const extension = extensionFor(name, mimeType);
    const slug = String(name || "attachment")
      .replace(/\.[^.]*$/, "")
      .replace(/[^a-zA-Z0-9._-]+/g, "-")
      .replace(/\.{2,}/g, ".")
      .replace(/-{2,}/g, "-")
      .replace(/^[.-]+|[.-]+$/g, "")
      .slice(0, 48) || "attachment";
    const file = await workspace.attachmentPath(`${Date.now()}-${slug}${extension}`);
    await writeFile(file, buffer);
    return { path: workspace.relative(file), bytes: buffer.length };
  }

  // ---- 会话 ----

  // initialize 的返回值把能力放在 agentCapabilities 下；兼容扁平写法便于测试替身。
  acpCapabilities() {
    const capabilities = this.acp?.capabilities || {};
    const agent = capabilities.agentCapabilities || capabilities;
    const air = capabilities?._meta?.jetbrains?.air || {};
    const steering = capabilities?._meta?.steering;
    return {
      agentInfo: capabilities.agentInfo,
      protocolVersion: capabilities.protocolVersion ?? 1,
      session: agent.sessionCapabilities || {},
      prompt: agent.promptCapabilities || {},
      extensions: Array.isArray(air.capabilities) ? air.capabilities : [],
      steering: steering?.supported === true
    };
  }

  async ensureAcp() {
    if (!this.acp) throw Object.assign(new Error("ACP 客户端不可用"), { code: "acp-unavailable" });
    if (typeof this.acp.start === "function") await this.acp.start();
  }

  recordSessionSetup(sessionId, result = {}) {
    if (Object.prototype.hasOwnProperty.call(result, "configOptions") || !this.sessionConfigOptions.has(sessionId)) {
      this.sessionConfigOptions.set(sessionId, normalizeConfigOptions(result.configOptions));
    }
    if (Object.prototype.hasOwnProperty.call(result, "availableCommands") || !this.sessionCommands.has(sessionId)) {
      this.sessionCommands.set(sessionId, normalizeAvailableCommands(result.availableCommands));
    }
  }

  // resume 需要会话真实的 cwd（ACP 按 cwd 校验），本机索引里的 session 事件最可靠。
  async cwdFor(sessionId) {
    const entry = await this.sessionIndex.get(sessionId).catch(() => undefined);
    return this.requireAllowedCwd(entry?.cwd || this.sessionCwds.get(sessionId) || this.workspace, sessionId);
  }

  allowsSession(id, cwd, catalog = undefined) {
    if (this.rootWorkspace.allowsRoot(cwd)) return true;
    if (!id || !cwd) return false;
    const registry = catalog === undefined ? this.desktop?.workspaceCatalog?.() : catalog;
    return registry?.workspaces.some(w => w.path && w.sessionIds.includes(id) &&
      pathInside(w.path, cwd) && pathInside(cwd, w.path)) === true;
  }

  requireAllowedCwd(cwd, sessionId) {
    if (!this.allowsSession(sessionId, cwd)) {
      throw Object.assign(new Error("会话目录超出远程工作区"), {
        code: "path-outside-workspace",
        data: { cwd: String(cwd || "") }
      });
    }
    return new Workspace(cwd, { worktreeRoot: this.rootWorkspace.worktreeRoot }).root;
  }

  async ensureResumed(sessionId, cwd) {
    if (this.resumed.has(sessionId)) return true;
    const pending = this.resuming.get(sessionId);
    if (pending) return pending;
    const work = this.resumeSession(sessionId, cwd);
    this.resuming.set(sessionId, work);
    try { return await work; }
    finally {
      if (this.resuming.get(sessionId) === work) this.resuming.delete(sessionId);
    }
  }

  async resumeSession(sessionId, cwd) {
    await this.ensureAcp();
    const target = cwd || await this.cwdFor(sessionId);
    try {
      const result = await this.acp.request("session/resume", { sessionId, cwd: target, mcpServers: [] });
      this.recordSessionSetup(sessionId, result);
    } catch (error) {
      if (error?.code === -32602 || error?.code === -32603) {
        const detail = [error.message, error.data?.details, error.data?.details?.message]
          .filter(v => typeof v === "string").join(" ");
        let code = error.code === -32602 ? "session-not-resumable" : "session-resume-failed";
        if (/no adapter registered for provider/i.test(detail)) code = "session-provider-missing";
        else if (/会话.*(?:占用|另一个.*写入|已锁定)|session.*(?:already (?:in use|locked|open)|locked by|held by|being written)|failed to (?:acquire .*lock|lock session)|sharing violation|os error 32\b/i.test(detail)) code = "session-busy";
        // Never forward raw ACP diagnostics: they can contain paths or credentials.
        const message = {
          "session-not-resumable": "会话无法恢复",
          "session-busy": "会话写入锁不可用",
          "session-provider-missing": "远程 ACP 未加载会话的模型服务商",
          "session-resume-failed": "DSH 恢复会话失败"
        }[code];
        throw Object.assign(new Error(message), { code, data: { sessionId, cwd: target } });
      }
      throw error;
    }
    this.sessionCwds.set(sessionId, target);
    this.resumed.add(sessionId);
    return true;
  }

  workspaceFor(payload) {
    if (payload.sessionId && !this.sessionCwds.has(payload.sessionId) && this.desktop?.workspaceCatalog?.()) {
      throw Object.assign(new Error("请刷新后重新打开会话"), { code: "session-not-found" });
    }
    const cwd = this.requireAllowedCwd(this.sessionCwds.get(payload.sessionId) || this.workspace, payload.sessionId);
    return new Workspace(cwd, { worktreeRoot: this.rootWorkspace.worktreeRoot });
  }

  async sessionMeta(sessionId, cwd) {
    let entry;
    try { entry = await this.sessionIndex.get(sessionId); } catch { entry = undefined; }
    const meta = await this.sessionState.get(sessionId).catch(() => ({}));
    const known = this.knownSessions.get(sessionId) || {};
    const catalog = this.desktop?.workspaceCatalog?.();
    const group = catalog?.workspaces.find(w => w.sessionIds.includes(sessionId));
    return {
      id: sessionId,
      sessionId,
      ...(group ? { workspaceId: group.id } : {}),
      title: (!catalog && meta.title) || entry?.title || known.title || "新会话",
      cwd: entry?.cwd || known.cwd || cwd,
      createdAt: entry?.createdAt ?? known.createdAt ?? null,
      updatedAt: entry?.updatedAt ?? known.updatedAt ?? null,
      origin: entry?.origin || known.origin || "user",
      messageCount: entry?.messageCount ?? 0,
      preview: entry?.preview || "",
      historySource: entry ? "dsh-native" : "acp",
      sideChat: Boolean(meta.sideChat),
      parentSessionId: meta.parentSessionId || null
    };
  }

  isRunning(id, indexed) {
    const state = this.sessionRuntime.get(id)?.state;
    return this.promptQueues.get(id)?.running === true || state === "running" ||
      state === "requires_action" || this.permissionSnapshot(id).length > 0 ||
      this.elicitationSnapshot(id).length > 0 ||
      (indexed === true && !this.resumed.has(id) && Boolean(this.desktop?.cwd?.(id)));
  }

  async syncListClients() {
    if (this.syncingList || !this.listClients.size) return;
    this.syncingList = true;
    try {
      const clients = [...this.listClients];
      const rows = await this.sessionIndex.list();
      const catalog = this.desktop?.workspaceCatalog?.();
      const stamp = catalog && JSON.stringify(catalog);
      const indexed = new Map(rows.filter(r => r.cwd && this.allowsSession(r.sessionId || r.id, r.cwd, catalog))
        .map(r => [r.sessionId || r.id, r.running]));
      for (const [client, previous] of clients) {
        if (this.listClients.get(client) !== previous || !this.isSecure(client)) continue;
        if (stamp && this.listCatalogs.get(client) !== stamp) {
          this.listCatalogs.set(client, stamp);
          this.sendTo([client], { type: "sessions.changed" });
        }
        const items = [];
        for (const [id, old] of previous) {
          const running = this.isRunning(id, indexed.get(id));
          if (old !== running) {
            previous.set(id, running);
            items.push({ id, running });
          }
        }
        if (items.length) this.sendTo([client], { type: "sessions.running", items });
      }
    } finally { this.syncingList = false; }
  }

  async listRegistered(payload, catalog, indexEntries) {
    const indexed = new Map(indexEntries.map(row => [normalizeId(row.sessionId || row.id), row]));
    const pinned = new Map(catalog.pinned.map((id, i) => [id, i]));
    const archived = new Set(catalog.archived);
    const owners = new Map();
    for (const w of catalog.workspaces) {
      for (const id of w.sessionIds) owners.set(id, w);
    }
    const items = [];
    for (const id of new Set([...owners.keys(), ...archived, ...pinned.keys()])) {
      if (!payload.includeArchived && archived.has(id)) continue;
      const group = owners.get(id);
      const entry = indexed.get(normalizeId(id));
      if (entry && isSubagentSession(entry)) continue;
      const cwd = entry?.cwd || group?.path;
      if (payload.cwd && (!cwd || !samePath(cwd, payload.cwd))) continue;
      const meta = await this.sessionState.get(id).catch(() => ({}));
      if (cwd) this.sessionCwds.set(id, cwd);
      items.push({
        ...entry, sessionId: id, id, cwd: cwd || "", workspaceId: group?.id || "",
        title: entry?.title || this.knownSessions.get(id)?.title || "新会话",
        running: this.isRunning(id, entry?.running), pinned: pinned.has(id), archived: archived.has(id),
        sideChat: Boolean(meta.sideChat), parentSessionId: meta.parentSessionId || null
      });
    }
    const sorted = sortSessions(items);
    sorted.sort((a, b) => a.pinned && b.pinned ? pinned.get(a.id) - pinned.get(b.id) : 0);
    const workspaces = await Promise.all(catalog.workspaces.map(async ({ id, path, title }) =>
      ({ id, path, title, available: await workspaceAvailable(path) })));
    return { items: sorted, workspaces };
  }

  async listSessions(payload, catalog) {
    const indexEntries = await this.sessionIndex.list().catch((error) => {
      process.stderr.write(`[session-index] ${error.message}\n`);
      return [];
    });
    if (catalog) return this.listRegistered(payload, catalog, indexEntries);
    let rows = [];
    try {
      await this.ensureAcp();
      const result = await this.acp.request("session/list", {});
      rows = result?.sessions || result?.items || [];
    } catch (error) {
      // ACP 不可用时仍返回本机索引，列表不至于整页失败。
      process.stderr.write(`[session/list] ${error.message}\n`);
    }
    for (const row of rows) {
      const sessionId = row.sessionId || row.id;
      if (!sessionId) continue;
      if (row.cwd) this.sessionCwds.set(sessionId, row.cwd);
      this.knownSessions.set(sessionId, row);
    }
    const activeIds = new Set([...this.promptQueues].filter(([, queue]) => queue.running).map(([id]) => id));
    // DSH 的全局 session 索引可能包含其他项目；远程端只能看到插件配置工作区
    // 及本插件创建的受控 worktree，避免标题/预览/历史跨项目泄露。
    const allowed = (row) => {
      try { return this.rootWorkspace.allowsRoot(row.cwd || this.workspace); }
      catch { return false; }
    };
    for (const row of [...indexEntries, ...rows]) {
      const id = row.sessionId || row.id;
      if (id && allowed(row) && this.isRunning(id, row.running)) activeIds.add(id);
    }
    const merged = mergeSessions({
      acpRows: [...this.knownSessions.values()].filter(allowed),
      indexEntries: indexEntries.filter(allowed),
      activeIds
    });
    const decorated = await Promise.all(merged.map(async (row) => {
      const meta = await this.sessionState.get(row.sessionId).catch(() => ({}));
      const item = {
        ...row,
        pinned: Boolean(meta.pinned),
        archived: Boolean(meta.archived),
        sideChat: Boolean(meta.sideChat),
        parentSessionId: meta.parentSessionId || null
      };
      if (meta.title) item.title = meta.title;
      return item;
    }));
    const items = decorated.filter((row) =>
      (payload.includeArchived ? true : !row.archived)
      && (payload.includeSubagents === true || !isSubagentSession(row))
      && (!payload.cwd || samePath(row.cwd, payload.cwd))
    );
    return { items: sortSessions(items) };
  }

  async listActivity(payload = {}, desktop) {
    const catalog = desktop?.workspaceCatalog?.();
    const { items } = await this.listSessions({ includeArchived: Boolean(payload.includeArchived) }, catalog);
    return {
      items: await Promise.all(items.map(async (session) => {
        const sessionId = session.sessionId || session.id;
        const queue = await this.ensureQueueRestored(sessionId);
        const state = await this.sessionState.get(sessionId).catch(() => ({}));
        const goal = desktop?.goalsAvailable && desktop.cwd(sessionId) && this.allowsSession(sessionId, desktop.cwd(sessionId), catalog)
          ? desktop.goal(sessionId) : state.goal || null;
        const pendingApprovals = this.permissionSnapshot(sessionId).length;
        const pendingQuestions = this.elicitationSnapshot(sessionId).length;
        const runtimeState = this.sessionRuntime.get(sessionId) || null;
        const subagents = this.subagentSnapshot(sessionId);
        let status = "idle";
        if (pendingApprovals > 0 || runtimeState?.state === "requires_action" || subagents.some((child) => child.state?.state === "requires_action")) {
          status = "waiting_approval";
        } else if (pendingQuestions > 0) {
          status = "waiting_input";
        } else if (session.running || queue.running || runtimeState?.state === "running" || subagents.some((child) => child.state?.state === "running")) {
          status = "running";
        } else if (queue.items.length > 0) {
          status = "queued";
        } else if (goal?.status === "complete") {
          status = "complete";
        }
        return {
          ...session,
          status,
          pendingApprovals,
          pendingQuestions,
          queuedPrompts: queue.items.length,
          runtimeState,
          subagents,
          goal
        };
      }))
    };
  }

  // ---- 命令分发 ----

  async historySnapshot(sessionId, cursor, clientId) {
    let entries = [];
    let nativeTotal = 0;
    let nativeState = null;
    let historySource = "dsh-native";
    try {
      if (typeof this.nativeHistory.readWithTotal === "function") {
        const snapshot = await this.nativeHistory.readWithTotal(sessionId, {
          limit: 0, maxBytes: Number.MAX_SAFE_INTEGER
        });
        entries = snapshot.entries;
        nativeTotal = snapshot.total;
        nativeState = snapshot.meta || null;
      } else {
        entries = await this.nativeHistory.read(sessionId, { limit: 0 });
        nativeTotal = entries.length;
      }
    } catch (error) { process.stderr.write(`[history] ${error.message}\n`); }
    if (!entries.length) historySource = "bridge-cache";
    try {
      const cached = await this.history.read(sessionId, 0);
      if (!entries.length) entries = cached;
      else {
        const merged = mergeSupplementalHistory(entries, cached);
        if (merged.length > entries.length) historySource = "dsh-native+bridge-cache";
        entries = merged;
      }
    } catch (error) { process.stderr.write(`[history] ${error.message}\n`); }
    // 蜂窝网络要收到整帧才能显示首屏。给加密中继小首屏，旧记录按原游标上翻。
    // 直连和不支持翻页的旧明文客户端保留原来的窗口。
    const relay = clientId && !clientId.startsWith("lan:") && this.isSecure(clientId);
    const budget = relay ? (cursor ? 384 : 192) * 1024 : undefined;
    const page = historyPage(sessionId, entries, this.nativeHistory.limit, cursor, budget);
    return { page, nativeTotal, nativeState, historySource };
  }

  async execute(message) {
    const payload = message.payload || {};
    if (message.clientId) this.clients.add(message.clientId);
    const secure = this.isSecure(message.clientId);
    const desktop = secure ? this.desktop : null;
    if (!desktop && this.desktop?.workspaceCatalog?.() && (payload.sessionId || payload.parentSessionId)) {
      throw Object.assign(new Error("请使用已配对的加密连接"), { code: "secure-client-required" });
    }
    let liveCwd = desktop && ["session.follow", "session.prompt", "session.config.set", "session.cancel", "session.fork", "goal.get", "goal.update"].includes(message.action)
      && payload.sessionId && !this.resumed.has(payload.sessionId) ? desktop.cwd(payload.sessionId) : null;
    if (liveCwd) this.requireAllowedCwd(liveCwd, payload.sessionId);
    switch (message.action) {
      case "bridge.info": return this.info(desktop, secure);
      case "speech.catalog":
      case "speech.transcribe":
      case "speech.cancel": {
        if (!desktop) throw Object.assign(new Error("语音输入需要桌面插件和加密连接"), { code: "speech-unavailable" });
        const id = message.clientId;
        if (message.action === "speech.catalog") return desktop.catalog();
        if (message.action === "speech.cancel") {
          this.dictations.get(id)?.abort();
          return { cancelled: true };
        }
        if (this.dictations.has(id)) throw Object.assign(new Error("仍有语音正在转写"), { code: "speech-busy" });
        const task = new AbortController();
        this.dictations.set(id, task);
        try { return await desktop.transcribe(payload, AbortSignal.any([task.signal, AbortSignal.timeout(120000)])); }
        finally { if (this.dictations.get(id) === task) this.dictations.delete(id); }
      }
      case "ping": return { at: payload.at ?? null, serverTime: Date.now() };
      case "session.list": {
        const catalog = desktop?.workspaceCatalog?.();
        const result = await this.listSessions(payload, catalog);
        if (message.clientId && this.clients.has(message.clientId) && this.isSecure(message.clientId)) {
          if (catalog) this.listCatalogs.set(message.clientId, JSON.stringify(catalog));
          this.listClients.set(message.clientId, new Map(result.items.map(r => [r.sessionId || r.id, r.running])));
          if (!this.listTimer) {
            this.listTimer = setInterval(() => void this.syncListClients().catch(() => {}), 2500);
            this.listTimer.unref?.();
          }
        }
        return result;
      }
      case "activity.list": return this.listActivity(payload, desktop);
      case "session.create": {
        const catalog = desktop?.workspaceCatalog?.();
        const explicitWorkspace = payload.workspaceId !== undefined;
        const group = catalog?.workspaces.find(w => explicitWorkspace ? w.id === payload.workspaceId :
          w.path && samePath(w.path, payload.cwd || this.workspace));
        if (explicitWorkspace && !group) throw Object.assign(new Error("工作区已移除，请刷新"), { code: "workspace-not-found" });
        if (group && !await workspaceAvailable(group.path)) throw Object.assign(new Error("此工作区目录不可用，请刷新后选择其他工作区"), { code: "workspace-unavailable" });
        const cwd = group?.path || this.requireAllowedCwd(payload.cwd || this.workspace);
        if (group || payload.desktop === true || (payload.desktop == null && desktop?.canResumeUser && desktop.createAvailable)) {
          if (!desktop?.createAvailable) throw Object.assign(new Error("桌面会话服务不可用"), { code: "desktop-unavailable" });
          const result = await desktop.create(cwd, group?.id);
          await this.sessionState.update(result.sessionId, { mobileDesktop: true });
          desktop.registerApprovalAgent?.(result.sessionId, this.mobileAgents);
          this.sessionCwds.set(result.sessionId, cwd);
          this.knownSessions.set(result.sessionId, { sessionId: result.sessionId, cwd, title: "新会话" });
          return { sessionId: result.sessionId, cwd, ...(group ? { workspaceId: group.id } : {}) };
        }
        await this.ensureAcp();
        const result = await this.acp.request("session/new", { cwd, mcpServers: [] });
        this.sessionCwds.set(result.sessionId, cwd);
        this.knownSessions.set(result.sessionId, { sessionId: result.sessionId, cwd, title: "新会话" });
        this.resumed.add(result.sessionId);
        this.recordSessionSetup(result.sessionId, result);
        return { ...result, cwd };
      }
      case "sidechat.create": {
        const parentSessionId = String(payload.parentSessionId || "").trim();
        if (!parentSessionId) throw Object.assign(new Error("缺少父会话"), { code: "parent-session-required" });
        const cwd = await this.cwdFor(parentSessionId);
        await this.ensureAcp();
        const result = await this.acp.request("session/new", { cwd, mcpServers: [] });
        const question = String(payload.question || "").trim();
        const title = String(payload.title || (question ? `Side chat · ${question}` : "Side chat")).slice(0, 160);
        this.sessionCwds.set(result.sessionId, cwd);
        this.knownSessions.set(result.sessionId, { sessionId: result.sessionId, cwd, title });
        this.resumed.add(result.sessionId);
        this.recordSessionSetup(result.sessionId, result);
        await this.sessionState.update(result.sessionId, { sideChat: true, parentSessionId, title });
        return { ...result, cwd, title, sideChat: true, parentSessionId };
      }
      case "session.fork": {
        const sourceSessionId = String(payload.sessionId || "").trim();
        if (!sourceSessionId) throw Object.assign(new Error("缺少源会话"), { code: "session-required" });
        const native = desktop?.forkAvailable && !payload.cursorId;
        let cwd, result;
        if (native) {
          const indexed = await this.sessionIndex.get(sourceSessionId).catch(() => null);
          const dir = liveCwd || indexed?.cwd || this.sessionCwds.get(sourceSessionId);
          if (!dir || indexed?.origin === "subagent") throw Object.assign(new Error("无法核实源会话工作区"), { code: "session-fork-invalid" });
          cwd = this.requireAllowedCwd(dir, sourceSessionId);
          if (payload.atSeq !== undefined && (!Number.isSafeInteger(payload.atSeq) || payload.atSeq < 0)) {
            throw Object.assign(new Error("分叉位置无效"), { code: "session-fork-invalid" });
          }
          let point = payload.atSeq;
          if (payload.replyText !== undefined) {
            const text = typeof payload.replyText === "string" && payload.replyText.trim();
            const history = await this.nativeHistory.readWithTotal(sourceSessionId, { limit: 0 });
            const matches = history.entries.map(e => e.update).filter(u =>
              u?.sessionUpdate === "agent_message_chunk" && Array.isArray(u.content) &&
              u.content.filter(b => b.type === "text").map(b => b.text).join("\n").trim() === text);
            if (!text || history.truncated || matches.length !== 1 || !Number.isSafeInteger(matches[0].atSeq)) {
              throw Object.assign(new Error("无法唯一定位这条回复，请等保存后重新打开会话再分叉"), { code: "session-fork-ambiguous" });
            }
            point = matches[0].atSeq;
          }
          result = await desktop.fork(sourceSessionId, point);
        } else {
          if (!("fork" in this.acpCapabilities().session) || payload.atSeq !== undefined || payload.replyText !== undefined) {
            throw Object.assign(new Error("当前连接不支持指定的会话分叉"), { code: "session-fork-unsupported" });
          }
          cwd = await this.cwdFor(sourceSessionId);
          await this.ensureAcp();
          const params = { sessionId: sourceSessionId, cwd, mcpServers: [] };
          if (payload.cursorId) params.cursorId = String(payload.cursorId);
          result = await this.acp.request("session/fork", params);
        }
        const forkedSessionId = String(result?.sessionId || "").trim();
        if (!forkedSessionId || forkedSessionId === sourceSessionId) {
          throw Object.assign(new Error("DSH ACP 返回了无效的分支会话"), { code: "session-fork-invalid" });
        }
        const source = await this.sessionMeta(sourceSessionId, cwd);
        const title = String(payload.title || `分支 · ${source.title}`).slice(0, 160);
        this.sessionCwds.set(forkedSessionId, cwd);
        this.knownSessions.set(forkedSessionId, { sessionId: forkedSessionId, cwd, title });
        if (!native) this.resumed.add(forkedSessionId);
        else desktop.registerApprovalAgent?.(forkedSessionId, this.mobileAgents);
        this.recordSessionSetup(forkedSessionId, result);
        await this.sessionState.update(forkedSessionId, { forkedFrom: sourceSessionId, title, mobileDesktop: Boolean(native) });
        return { ...result, sessionId: forkedSessionId, cwd, title, forkedFrom: sourceSessionId };
      }
      case "session.history": {
        const { sessionId, cursor } = payload;
        const subscribed = () => this.subscribers.get(sessionId)?.has(message.clientId) && this.isSecure(message.clientId);
        if (!subscribed() || typeof cursor !== "string" || !cursor.length) {
          throw Object.assign(new Error("请先连接该会话"), { code: "history-unavailable" });
        }
        const ticket = this.latestFollow.get(message.clientId);
        const { page } = await this.historySnapshot(sessionId, cursor, message.clientId);
        if (!subscribed() || this.latestFollow.get(message.clientId) !== ticket) {
          throw Object.assign(new Error("已切换会话"), { code: "follow-superseded" });
        }
        return page;
      }
      case "session.follow": {
        // 历史读取可乱序结束，只有最后一次请求可以切换该客户端的订阅。
        const ticket = Symbol();
        if (message.clientId) this.latestFollow.set(message.clientId, ticket);
        const sessionId = payload.sessionId;
        if (desktop && !this.resumed.has(sessionId)) {
          const saved = await this.sessionState.get(sessionId);
          const owned = saved?.mobileDesktop === true;
          const legacyFork = saved?.mobileDesktop == null && !!saved?.forkedFrom;
          if (!liveCwd && (owned || legacyFork || desktop.canResumeUser) && desktop.restore) {
            const row = await this.sessionIndex.get(sessionId);
            const ordinary = desktop.canResumeUser && row?.origin === "user" && !row.parentSession && !saved?.sideChat;
            if ((owned || legacyFork || ordinary) && row?.cwd && row.origin !== "subagent" && this.allowsSession(sessionId, row.cwd)) {
              liveCwd = await desktop.restore(sessionId).catch(() => undefined);
              if (liveCwd) this.requireAllowedCwd(liveCwd, sessionId);
            }
          }
          if (liveCwd && owned) desktop.registerApprovalAgent?.(sessionId, this.mobileAgents);
        }
        const cwd = liveCwd || await this.cwdFor(sessionId);
        this.sessionCwds.set(sessionId, cwd);
        // 子会话/已结束/被其他 dsh 进程占用的会话 ACP 无法接管：仍返回本机历史（只读）。
        let resumable = true;
        let readOnlyReason = "";
        try { if (!liveCwd) await this.ensureResumed(sessionId, cwd); }
        catch (error) {
          if (!isReadOnlyFailure(error)) throw error;
          resumable = false;
          readOnlyReason = error.code;
          process.stderr.write(`[session/follow] ${sessionId} 只读：${error.message}\n`);
        }
        await this.ensureQueueRestored(sessionId);
        if (resumable && !liveCwd) void this.pump(sessionId);
        // 获取模型目录可能触发多家供应商的网络请求。现有 watcher 已支持独立推送
        // 配置，首屏不再等待这些请求。旧版桌面适配器仍同步获取选项。
        const streamOptions = liveCwd && message.clientId && desktop.modelKey;
        const desktopOptions = !liveCwd ? null : streamOptions ? [] : await desktop.options(sessionId);
        // 先记下历史读取边界，读取完成后再订阅。读取期间产生的 ACP 更新从
        // 有界 journal 随 follow 响应补发；订阅后的更新走实时通道，消除
        // “实时事件先到、随后被历史快照覆盖”的断线恢复窗口。
        const historyStartSeq = this.sessionUpdateSeq.get(sessionId) || 0;
        // DSH 原生日志是文本/工具结果的权威来源；Bridge 缓存只补充原生日志无法表达的
        // 终端字节、流式工具内容、计划与压缩事件，避免重连后丢状态又不重复用户消息。
        const { page, nativeTotal, nativeState, historySource } = await this.historySnapshot(sessionId, undefined, message.clientId);
        const entries = page.history;
        const historyEndSeq = this.sessionUpdateSeq.get(sessionId) || 0;
        for (const entry of entries) {
          if (entry?.update) this.recordCancelableWork(sessionId, entry.update);
        }
        const catchUpUpdates = (this.sessionUpdateJournal.get(sessionId) || [])
          .filter((item) => item.updateSeq > historyStartSeq && item.updateSeq <= historyEndSeq);
        if (message.clientId && this.latestFollow.get(message.clientId) !== ticket) {
          throw Object.assign(new Error("已切换会话"), { code: "follow-superseded" });
        }
        this.subscribe(sessionId, message.clientId);
        if (liveCwd) this.syncQuestions(sessionId);
        // 被桌面端/其他进程占用的会话无法通过 ACP resume，但仍可只读跟随 DSH 原生日志；
        // 轮询追加的 zstd 帧并广播为 acp.update，让手机端与桌面端保持实时同步。
        if (!resumable || liveCwd) {
          const existing = this.nativeWatchers.get(sessionId);
          this.startNativeWatch(sessionId, nativeTotal, nativeState);
          if (streamOptions && existing) {
            // 新订阅者也需要当前选项，即使模型没有变动。进行中的读取会广播给所有订阅者。
            existing.modelStamp = undefined;
            void this.syncDesktopConfig(sessionId, existing);
          }
        }
        else this.stopNativeWatch(sessionId);
        this.publishQueue(sessionId);
        return {
          subscribed: true,
          resumable,
          readOnlyReason,
          transport: liveCwd ? "dsh-desktop" : "acp-v1",
          session: await this.sessionMeta(sessionId, cwd),
          ...page,
          historySource,
          nativeState: !resumable || liveCwd ? nativeState : null,
          updateSeq: historyEndSeq,
          catchUpUpdates,
          queue: this.queueSnapshot(sessionId),
          configOptions: desktopOptions ?? this.sessionConfigOptions.get(sessionId) ?? [],
          availableCommands: this.sessionCommands.get(sessionId) || [],
          usage: this.sessionUsage.get(sessionId) || null,
          runtimeState: this.sessionRuntime.get(sessionId) || null,
          subagents: this.subagentSnapshot(sessionId),
          subagentUpdates: this.subagentUpdateSnapshot(sessionId),
          nativeGoals: Boolean(liveCwd && desktop.goalsAvailable),
          goal: liveCwd && desktop.goalsAvailable ? desktop.goal(sessionId)
            : (await this.sessionState.get(sessionId).catch(() => ({}))).goal || null,
          editablePrompt: this.sessionRewindCursors.get(sessionId) || null,
          pendingInteractions: this.interactionSnapshot(sessionId).filter(e => desktop || (!this.permissions.get(e.eventId)?.desktop && !this.elicitations.get(e.eventId)?.desktop))
        };
      }
      case "session.prompt": {
        if (liveCwd) return this.submitPrompt(payload, desktop);
        await this.ensureResumed(payload.sessionId, await this.cwdFor(payload.sessionId));
        return this.submitPrompt(payload);
      }
      case "session.prompt.rewind": {
        const sessionId = String(payload.sessionId || "").trim();
        const { extensions } = this.acpCapabilities();
        if (!extensions.includes("sessionRewind")) {
          throw Object.assign(new Error("当前 DSH ACP 不支持改写已发送提示"), { code: "prompt-edit-unsupported" });
        }
        await this.ensureResumed(sessionId, await this.cwdFor(sessionId));
        const queue = await this.ensureQueueRestored(sessionId);
        if (queue.running || queue.items.length > 0) {
          throw Object.assign(new Error("任务运行或队列非空时不能改写历史"), { code: "prompt-edit-busy" });
        }
        const cursor = this.sessionRewindCursors.get(sessionId);
        if (!cursor?.cursorId || cursor.cursorId !== payload.cursorId) {
          throw Object.assign(new Error("最近提示没有可用的历史回滚点"), { code: "prompt-edit-cursor-missing" });
        }
        const result = await this.acp.request("_session/rewind", {
          sessionId,
          cursorId: cursor.cursorId
        });
        if (result?.rewound !== true) {
          throw Object.assign(new Error(`DSH 拒绝改写历史${result?.reason ? `：${result.reason}` : ""}`), {
            code: "prompt-edit-refused",
            data: { reason: result?.reason || null }
          });
        }
        this.sessionRewindCursors.delete(sessionId);
        await this.history.append(sessionId, { kind: "rewind", cursorId: cursor.cursorId });
        this.broadcast(sessionId, { type: "session.rewound", cursorId: cursor.cursorId });
        return { rewound: true };
      }
      case "session.queue.update": return this.updateQueuedPrompt(payload);
      case "session.queue.remove": return this.removeQueuedPrompt(payload);
      case "session.config.set": {
        if (liveCwd) {
          const items = await desktop.configure(payload.sessionId, payload.configId, payload.value);
          this.broadcast(payload.sessionId, { type: "session.config.update", items });
          return { items };
        }
        const sessionId = String(payload.sessionId || "");
        await this.ensureResumed(sessionId, await this.cwdFor(sessionId));
        const current = this.sessionConfigOptions.get(sessionId) || [];
        const option = current.find((item) => item.id === payload.configId);
        if (!option) throw Object.assign(new Error("会话未提供该配置项"), { code: "config-option-not-found" });
        let value = payload.value;
        if (option.type === "boolean") {
          if (typeof value !== "boolean") throw Object.assign(new Error("配置值必须是布尔值"), { code: "config-option-invalid" });
        } else {
          value = String(value ?? "");
          if (!option.options.some((item) => item.value === value)) {
            throw Object.assign(new Error("配置值不在 DSH 提供的选项中"), { code: "config-option-invalid" });
          }
        }
        const result = await this.acp.request("session/set_config_option", {
          sessionId,
          configId: option.id,
          value
        });
        let items = normalizeConfigOptions(result?.configOptions);
        if (!items.length) {
          items = current.map((item) => item.id === option.id ? { ...item, currentValue: value } : item);
        }
        this.sessionConfigOptions.set(sessionId, items);
        this.broadcast(sessionId, { type: "session.config.update", items });
        return { items };
      }
      case "goal.get": {
        if (liveCwd && desktop.goalsAvailable) return { goal: desktop.goal(payload.sessionId) };
        const state = await this.sessionState.get(payload.sessionId).catch(() => ({}));
        return { goal: state.goal || null };
      }
      case "goal.update": {
        if (payload.operation || (liveCwd && desktop.goalsAvailable)) {
          if (!liveCwd || !desktop.goalsAvailable || !this.subscribersOf(payload.sessionId).includes(message.clientId)) {
            throw Object.assign(new Error("请重新进入已连接的 DSH 桌面会话"), { code: "goal-unavailable" });
          }
          const goal = desktop.changeGoal(payload.sessionId, payload);
          this.sendTo(this.subscribersOf(payload.sessionId).filter(c=>this.isSecure(c)), { sessionId: payload.sessionId, type: "goal.update", goal });
          return { goal };
        }
        const current = await this.sessionState.get(payload.sessionId).catch(() => ({}));
        const status = ["active", "complete"].includes(payload.status) ? payload.status : "active";
        const objective = String(payload.objective ?? current.goal?.objective ?? "").trim().slice(0, 2000);
        if (!objective) throw Object.assign(new Error("目标内容不能为空"), { code: "goal-invalid" });
        const goal = {
          objective,
          status,
          createdAt: current.goal?.createdAt || Date.now(),
          updatedAt: Date.now()
        };
        await this.sessionState.update(payload.sessionId, { goal });
        this.broadcast(payload.sessionId, { type: "goal.update", goal });
        return { goal };
      }
      case "session.cancel": {
        if (liveCwd) return desktop.cancel(payload.sessionId);
        this.acp?.notify("session/cancel", { sessionId: payload.sessionId });
        return { cancelled: true };
      }
      case "subagent.cancel": {
        const parentSessionId = String(payload.parentSessionId || "").trim();
        const childSessionId = String(payload.sessionId || "").trim();
        const child = this.sessionChildren.get(parentSessionId)?.get(childSessionId);
        if (!child) throw Object.assign(new Error("子任务不存在或不属于当前会话"), { code: "subagent-not-found" });
        if (child.capabilities?.cancel == null) {
          throw Object.assign(new Error("该子任务没有公布取消能力"), { code: "subagent-cancel-unsupported" });
        }
        this.acp?.notify("session/cancel", { sessionId: childSessionId });
        return { cancelled: true };
      }
      case "tool.cancel": {
        const sessionId = String(payload.sessionId || "").trim();
        const toolCallId = String(payload.toolCallId || "").trim();
        const tool = this.sessionTools.get(sessionId)?.get(toolCallId);
        if (!tool) throw Object.assign(new Error("工具调用不存在"), { code: "tool-not-found" });
        if (tool.capabilities?.cancel == null || ["completed", "failed", "cancelled"].includes(tool.status)) {
          throw Object.assign(new Error("该工具调用当前不可取消"), { code: "tool-cancel-unsupported" });
        }
        await this.acp.request("tool_call/cancel", { sessionId, toolCallId });
        return { accepted: true };
      }
      case "terminal.cancel": {
        const sessionId = String(payload.sessionId || "").trim();
        const terminalId = String(payload.terminalId || "").trim();
        const terminal = this.sessionTerminals.get(sessionId)?.get(terminalId);
        if (!terminal) throw Object.assign(new Error("终端任务不存在"), { code: "terminal-not-found" });
        if (terminal.capabilities?.cancel == null || terminal.exitStatus != null) {
          throw Object.assign(new Error("该终端任务当前不可取消"), { code: "terminal-cancel-unsupported" });
        }
        await this.acp.request("terminal/cancel", { sessionId, terminalId });
        return { accepted: true };
      }
      case "session.close": {
        const { session } = this.acpCapabilities();
        if (!("close" in session)) return { closed: false };
        // 未在 ACP 中打开（只读会话/从未 resume）时没有可关闭的东西。
        if (!this.resumed.has(payload.sessionId)) return { closed: false };
        try {
          await this.acp.request("session/close", { sessionId: payload.sessionId });
        } catch (error) {
          if (error?.code === -32602) return { closed: false };
          throw error;
        }
        this.resumed.delete(payload.sessionId);
        this.sessionConfigOptions.delete(payload.sessionId);
        this.sessionCommands.delete(payload.sessionId);
        this.sessionUsage.delete(payload.sessionId);
        this.sessionRuntime.delete(payload.sessionId);
        this.sessionTools.delete(payload.sessionId);
        this.sessionTerminals.delete(payload.sessionId);
        const children = this.sessionChildren.get(payload.sessionId);
        if (children) for (const childId of children.keys()) this.childParents.delete(childId);
        this.sessionChildren.delete(payload.sessionId);
        this.subscribers.delete(payload.sessionId);
        return { closed: true };
      }
      case "event.answer": {
        const permission = this.permissions.get(payload.eventId);
        if (permission) {
          if (permission.desktop && (!desktop || !this.subscribersOf(permission.sessionId).includes(message.clientId)
              || !permission.options.some(o => o.optionId === payload.optionId))) {
            throw Object.assign(new Error("当前连接不能处理此审批"), { code: "permission-invalid" });
          }
          this.permissions.delete(payload.eventId);
          clearTimeout(permission.timer);
          permission.resolve(selectPermission(permission.options, payload));
          // 其他客户端应移除同一张审批卡片。
          this.broadcast(permission.sessionId, { type: "event", event: { type: "cancel", eventId: payload.eventId } });
          return { answered: true };
        }
        const elicitation = this.elicitations.get(payload.eventId);
        if (!elicitation) {
          const elicitationAnswer = Object.hasOwn(payload, "action") || Object.hasOwn(payload, "content");
          throw Object.assign(
            new Error(elicitationAnswer ? "Interaction request is no longer active" : "Permission request is no longer active"),
            { code: elicitationAnswer ? "interaction-expired" : "permission-expired" }
          );
        }
        const action = String(payload.action || "");
        if (!["accept", "decline", "cancel"].includes(action)) {
          throw Object.assign(new Error("回答动作无效"), { code: "elicitation-answer-invalid" });
        }
        if (elicitation.desktop && (!desktop || !this.subscribersOf(elicitation.sessionId).includes(message.clientId) ||
            !this.canAnswerQuestions(elicitation.agent))) {
          throw Object.assign(new Error("当前连接不能回答桌面问题"), { code: "permission-invalid" });
        }
        const response = action === "accept"
          ? { action, content: elicitation.desktop ? questionAnswer(elicitation.schema, payload.content)
              : validateElicitationContent(elicitation.schema, payload.content) }
          : { action };
        if (elicitation.continuedId && (action !== "accept" ||
            !desktop.replyToQuestion(elicitation.agent, elicitation.continuedId, response.content))) {
          throw Object.assign(new Error("该补充回答已失效"), { code: "interaction-expired" });
        }
        this.elicitations.delete(payload.eventId);
        clearTimeout(elicitation.timer);
        elicitation.resolve(response);
        this.broadcast(elicitation.sessionId, { type: "event", event: { type: "cancel", eventId: payload.eventId } });
        return { answered: true };
      }
      case "file.list": return { items: await this.workspaceFor(payload).list(payload.path || ".") };
      case "file.read": return this.workspaceFor(payload).read(payload.path, {
        includeBinary: this.isSecure(message.clientId) && payload.includeBinary === true,
        parts: payload.parts === true, offset: payload.offset, revision: payload.revision,
      });
      case "file.search": return { items: await this.workspaceFor(payload).search(payload.query, payload.path || ".", payload.namesOnly ? 12 : 200, payload.namesOnly === true) };
      case "git.status": return { items: await this.workspaceFor(payload).changes() };
      case "git.diff": return this.workspaceFor(payload).diff(payload.path);
      case "session.meta.update": {
        const catalog = desktop?.workspaceCatalog?.();
        if (catalog) {
          const id = payload.sessionId;
          if (!catalog.workspaces.some(w => w.sessionIds.includes(id)) && !catalog.archived.includes(id) && !catalog.pinned.includes(id)) {
            throw Object.assign(new Error("DSH 中没有此会话"), { code: "session-not-found" });
          }
          return desktop.changeSessionMeta(payload);
        }
        return this.sessionState.update(payload.sessionId, { ...(payload.pinned !== undefined ? { pinned: Boolean(payload.pinned) } : {}), ...(payload.archived !== undefined ? { archived: Boolean(payload.archived) } : {}), ...(payload.title ? { title: String(payload.title).slice(0, 160) } : {}) });
      }
      case "worktree.create": {
        const created = await this.workspaceFor(payload).createWorktree(payload.name, payload.base || "HEAD");
        await this.ensureAcp();
        const result = await this.acp.request("session/new", { cwd: created.path, mcpServers: [] });
        this.sessionCwds.set(result.sessionId, created.path);
        this.knownSessions.set(result.sessionId, { sessionId: result.sessionId, cwd: created.path, title: payload.name || "Worktree" });
        this.resumed.add(result.sessionId);
        this.recordSessionSetup(result.sessionId, result);
        return { ...result, ...created };
      }
      default: throw Object.assign(new Error(`Unsupported action: ${message.action}`), { code: "unsupported-action" });
    }
  }

  info(desktop, secure = false) {
    const { agentInfo, protocolVersion, session, prompt, extensions, steering } = this.acpCapabilities();
    return {
      deviceId: this.deviceId,
      name: this.name,
      ...(secure ? { hostname: hostname() } : {}),
      platform: this.platform,
      workspace: this.workspace,
      version: this.version,
      protocol: this.protocol,
      acp: agentInfo ? { name: agentInfo.name, version: agentInfo.version, protocolVersion } : null,
      capabilities: {
        resume: "resume" in session,
        close: "close" in session,
        list: "list" in session,
        fork: Boolean(desktop?.forkAvailable || "fork" in session),
        ...(desktop ? { forkAt: desktop.forkAvailable, desktop: desktop.createAvailable, speech: desktop.speechAvailable } : {}),
        promptEdit: extensions.includes("sessionRewind"),
        steer: steering,
        queueStart: true,
        images: Boolean(prompt.image)
      }
    };
  }

  async close() {
    clearInterval(this.listTimer);
    this.listClients.clear();
    this.listCatalogs.clear();
    for (const task of this.dictations.values()) task.abort();
    this.dictations.clear();
    for (const sessionId of [...this.nativeWatchers.keys()]) this.stopNativeWatch(sessionId);
    if (typeof this.detachQuestions === "function") this.detachQuestions();
    this.cancelElicitations("Bridge 关闭");
    if (typeof this.detachApproval === "function") this.detachApproval();
    if (typeof this.detachCatalog === "function") this.detachCatalog();
    this.cancelPermissions("Bridge 关闭");
  }
}

function isReadOnlyFailure(error) {
  return ["session-not-resumable", "session-busy", "session-provider-missing", "session-resume-failed"].includes(error?.code);
}

// 子代理会话属于父会话的执行细节，不能作为独立顶层会话出现在手机会话列表里。
function isSubagentSession(row) {
  return row?.origin === "subagent" || Boolean(row?.parentSession);
}

function samePath(left, right) {
  if (!left || !right) return true;
  const normalize = (value) => String(value).replaceAll("\\", "/").replace(/\/+$/, "").toLowerCase();
  return normalize(left) === normalize(right);
}
