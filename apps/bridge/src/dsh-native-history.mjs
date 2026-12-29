import { readdir, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { zstdDecompressSync } from "node:zlib";

const magic = Buffer.from([0x28, 0xb5, 0x2f, 0xfd]);
const filePattern = /^session\.v\d+\.jsonl\.zstd$/i;

export class DshNativeHistory {
  constructor(root = process.env.DSH_HOME || join(homedir(), ".dsh"), { ttlMs = 2000, limit = 1600, maxBytes = 4 * 1024 * 1024 } = {}) {
    this.sessionsRoot = join(root, "sessions");
    this.files = undefined;
    this.filesAt = 0;
    this.ttlMs = ttlMs;
    this.limit = limit;
    this.maxBytes = maxBytes;
  }

  // 读取失败（格式变更/文件损坏/权限）一律回退为空历史，由调用方决定兜底来源。
  // 返回值同时带完整条目数，供只读会话的增量跟随器作为游标，避免被 limit 截断后重复补发。
  async readWithTotal(sessionId, { limit = this.limit, maxBytes = this.maxBytes } = {}) {
    try {
      const file = await this.find(sessionId);
      if (!file) return { entries: [], total: 0, meta: null };
      const buffer = await readFile(file);
      // 超大日志只取尾部帧，避免 follow 返回超过 relay 单帧上限的历史。
      const slice = buffer.length > maxBytes ? buffer.subarray(tailFrameStart(buffer, maxBytes)) : buffer;
      const events = decodeFrames(slice);
      const entries = [];
      let answer;
      for (const [index, event] of events.entries()) {
        if (event.type === "turn/start" || event.type === "user/message") answer = undefined;
        for (const entry of toTimelineEntry(event, index)) {
          if (entry.update?.sessionUpdate === "agent_message_chunk" && Number.isSafeInteger(event.seq)) {
            answer = entry.update;
            answer.atSeq = event.seq;
          }
          entries.push(entry);
        }
        if (event.type === "turn/end" && answer && Number.isSafeInteger(event.seq)) {
          answer.atSeq = event.seq;
          answer = undefined;
        }
      }
      return {
        entries: limit > 0 ? entries.slice(-limit) : entries,
        ...(slice.length < buffer.length ? { truncated: true } : {}),
        total: entries.length,
        meta: summarizeNativeEvents(events)
      };
    } catch {
      return { entries: [], total: 0, meta: null };
    }
  }

  async read(sessionId, options = {}) {
    return (await this.readWithTotal(sessionId, options)).entries;
  }

  async find(sessionId) {
    if (!this.files || Date.now() - this.filesAt >= this.ttlMs) {
      this.files = await scanSessionFiles(this.sessionsRoot);
      this.filesAt = Date.now();
    }
    const wanted = normalizeId(sessionId);
    let found = this.files.find((file) => normalizeId(basename(dirname(file))) === wanted);
    if (!found) {
      this.files = await scanSessionFiles(this.sessionsRoot);
      this.filesAt = Date.now();
      found = this.files.find((file) => normalizeId(basename(dirname(file))) === wanted);
    }
    return found;
  }
}

// ACP 和磁盘目录均可能使用 session-<uuid> 或裸 UUID，查找时兼容两种形式。
export function normalizeId(value) { return String(value).replace(/^session-/, "").toLowerCase(); }

export function toSessionId(value) { return `session-${normalizeId(value)}`; }

export async function scanSessionFiles(root) {
  const output = [];
  let workspaces;
  try { workspaces = await readdir(root, { withFileTypes: true }); } catch { return output; }
  for (const workspace of workspaces) {
    if (!workspace.isDirectory()) continue;
    const workspacePath = join(root, workspace.name);
    let sessions;
    try { sessions = await readdir(workspacePath, { withFileTypes: true }); } catch { continue; }
    for (const session of sessions) {
      if (!session.isDirectory()) continue;
      const directory = join(workspacePath, session.name);
      let names;
      try { names = await readdir(directory); } catch { continue; }
      const name = names.find((item) => filePattern.test(item));
      if (name) output.push(join(directory, name));
    }
  }
  return output;
}

export function decodeFrames(buffer) { return decodeFramesWithRanges(buffer).events; }

// 返回事件、帧起点与「已完整解码」的帧区间。
// 关键事实：被截断的 zstd 帧会静默解压成空串而不报错，所以只有解压出完整行（以换行结尾，
// 或末行仍是合法 JSON）的帧才算完成；调用方据此做增量续读而不重复计数。
export function decodeFramesWithRanges(buffer) {
  const starts = [];
  let index = buffer.indexOf(magic);
  while (index !== -1) {
    starts.push(index);
    index = buffer.indexOf(magic, index + magic.length);
  }
  const events = [];
  const ranges = [];
  const frames = [];
  for (let position = 0; position < starts.length; position++) {
    const start = starts[position];
    const end = starts[position + 1] ?? buffer.length;
    let text;
    try { text = zstdDecompressSync(buffer.subarray(start, end)).toString("utf8"); }
    catch { continue; } // 假 magic 命中，后续帧仍可读
    if (!text) continue; // 截断帧
    if (!text.endsWith("\n") && !isJsonLine(lastLine(text))) continue; // 半帧
    const frameEvents = [];
    for (const line of text.split(/\r?\n/)) {
      if (!line) continue;
      try { frameEvents.push(JSON.parse(line)); } catch { /* 单行损坏不影响整帧 */ }
    }
    events.push(...frameEvents);
    ranges.push({ start, end });
    frames.push({ start, end, events: frameEvents });
  }
  return { events, ranges, frames, starts };
}

function lastLine(text) {
  const lines = text.split(/\r?\n/).filter(Boolean);
  return lines[lines.length - 1] || "";
}

function isJsonLine(text) {
  try { JSON.parse(text); return true; } catch { return false; }
}

function tailFrameStart(buffer, maxBytes) {
  let start = Math.max(0, buffer.length - maxBytes);
  const index = buffer.indexOf(magic, start);
  return index === -1 ? buffer.length : index;
}

// DSH 原生 tool/call 里只有内部工具名；移动端不应把 pwsh/read/apply_patch 原样刷屏。
// 这里给出桌面端同类的工具类别与中文标题，具体参数与结果仍留在可展开的详情中。
const TOOL_PRESENTATION = {
  pwsh: ["执行命令", "execute"],
  bash: ["执行命令", "execute"],
  terminal: ["执行命令", "execute"],
  read: ["读取文件", "read"],
  read_image: ["查看图片", "read"],
  write: ["写入文件", "edit"],
  apply_patch: ["修改文件", "edit"],
  edit: ["修改文件", "edit"],
  grep: ["搜索代码", "search"],
  glob: ["查找文件", "search"],
  list: ["查看目录", "read"],
  todo_write: ["更新计划", "plan"],
  create_goal: ["更新目标", "plan"],
  update_goal: ["更新目标", "plan"],
  get_goal: ["查看目标", "plan"],
  team_task_create: ["创建子任务", "task"],
  team_task_list: ["查看子任务", "task"],
  team_task_get: ["查看子任务", "task"],
  team_task_update: ["更新子任务", "task"],
  subagent: ["启动子任务", "task"],
  list_agents: ["查看子任务", "task"],
  wait_agent: ["等待子任务", "task"],
  send_message: ["发送协作消息", "task"],
  present: ["交付文件", "other"],
  job_list: ["查看后台任务", "task"],
  job_output: ["查看后台任务", "task"],
  job_kill: ["停止后台任务", "execute"],
  load_workspace_dependencies: ["查看工作区依赖", "read"],
  working_directory: ["查看工作目录", "read"],
  structured_output: ["提交结构化结果", "other"],
  web_search: ["搜索网页", "search"],
  web_fetch: ["读取网页", "read"],
  ask_user_question: ["询问用户", "other"]
};

export function toolPresentation(name) {
  const normalized = String(name || "").toLowerCase();
  if (TOOL_PRESENTATION[normalized]) return TOOL_PRESENTATION[normalized];
  if (normalized.startsWith("mcp__")) {
    return [normalized.includes("inspect_") ? "检查外部资料" : "调用外部工具", "other"];
  }
  return [String(name || "工具调用"), "other"];
}

/**
 * 从 DSH 原生日志提取桌面端同款的运行状态 / 进度 / 用量摘要。
 * 只依赖日志里已有的事实：turn/start|end、assistant/message 的 usage、
 * request/context 的模型与上下文窗口、llm/retry 重试记录。
 */
export function summarizeNativeEvents(events) {
  const list = Array.isArray(events) ? events : [];
  let lastTurnStart = null;
  let lastTurnEnd = null;
  let lastContext = null;
  let lastUsage = null;
  let lastModel = null;
  let turns = 0;
  let steps = 0;
  let retries = 0;
  let turnSteps = 0;
  let turnTokens = 0;
  let turnOutputTokens = 0;
  for (const event of list) {
    if (!event || typeof event !== "object") continue;
    const data = event.data || {};
    if (event.type === "turn/start") {
      lastTurnStart = event;
      turns += 1;
      turnSteps = 0;
      turnTokens = 0;
      turnOutputTokens = 0;
    } else if (event.type === "turn/end") {
      lastTurnEnd = event;
    } else if (event.type === "llm/retry") {
      retries += 1;
    } else if (event.type === "request/context") {
      const contextWindow = Number(data.contextWindow);
      lastContext = {
        provider: String(data.provider || ""),
        model: String(data.model || ""),
        contextWindow: Number.isFinite(contextWindow) && contextWindow > 0 ? contextWindow : null
      };
    } else if (event.type === "assistant/message") {
      steps += 1;
      const source = data.message?.source;
      if (source && (source.provider || source.model)) {
        lastModel = { provider: String(source.provider || ""), model: String(source.model || "") };
      }
      const usage = data.usage;
      if (usage && Number.isFinite(Number(usage.totalTokens))) {
        lastUsage = {
          inputTokens: Number(usage.inputTokens) || 0,
          outputTokens: Number(usage.outputTokens) || 0,
          totalTokens: Number(usage.totalTokens) || 0,
          cacheReadTokens: Number(usage.cacheReadTokens) || 0,
          ...(Number.isFinite(Number(usage.cacheWriteTokens)) ? { cacheWriteTokens: Number(usage.cacheWriteTokens) } : {})
        };
        // 只统计当前（最后一个）turn 的步数与 token 消耗，对应桌面端底部状态胶囊。
        if (lastTurnStart && event.seq > lastTurnStart.seq) {
          turnSteps += 1;
          turnTokens += lastUsage.totalTokens;
          turnOutputTokens += lastUsage.outputTokens;
        }
      }
    }
  }
  if (steps > 0 && turnSteps === 0 && lastUsage) {
    turnSteps = steps;
    turnTokens = lastUsage.totalTokens;
    turnOutputTokens = lastUsage.outputTokens;
  }
  const running = Boolean(lastTurnStart && (!lastTurnEnd || lastTurnStart.seq > lastTurnEnd.seq));
  const contextWindow = lastContext?.contextWindow || null;
  const usage = lastUsage;
  const cacheHitPercent = usage && usage.totalTokens > usage.outputTokens
    ? Math.round((usage.cacheReadTokens / (usage.totalTokens - usage.outputTokens)) * 1000) / 10
    : null;
  const contextRemainingPercent = usage && contextWindow && contextWindow > 0
    ? Math.max(0, Math.min(100, Math.round((1 - usage.totalTokens / contextWindow) * 100)))
    : null;
  return {
    running,
    turnStartedAt: running && lastTurnStart ? Number(lastTurnStart.time) || null : null,
    turns,
    steps,
    turnSteps,
    turnTokens,
    turnOutputTokens,
    retries,
    usage,
    provider: lastContext?.provider || lastModel?.provider || null,
    model: lastContext?.model || lastModel?.model || null,
    contextWindow,
    cacheHitPercent,
    contextRemainingPercent
  };
}

function toTimelineEntry(event, index) {
  const messageId = `native-${event?.seq ?? index}-${event?.time ?? 0}`;
  const data = event?.data || {};
  if (event.type === "user/message" && data.source?.kind === "user") {
    return [{ at: event.time, kind: "user", messageId, ...(data.source.rpcId ? { promptId: data.source.rpcId } : {}), text: blockText(data.content), content: data.content || [] }];
  }
  if (event.type === "assistant/message") {
    const content = data.message?.content || [];
    const entries = [];
    const reasoning = content.filter((item) => item?.type === "reasoning").map((item) => item.text || "").join("\n");
    const visible = content.filter((item) => item?.type === "text" || item?.type === "image");
    if (reasoning) entries.push({ at: event.time, kind: "update", update: { sessionUpdate: "agent_thought_chunk", messageId, content: { type: "text", text: reasoning } } });
    if (visible.length) entries.push({ at: event.time, kind: "update", update: { sessionUpdate: "agent_message_chunk", messageId, content: visible } });
    return entries;
  }
  if (event.type === "tool/call") {
    let args = data.arguments;
    try { args = JSON.parse(args); } catch { /* retain literal arguments */ }
    const [title, kind] = toolPresentation(data.name);
    return [{
      at: event.time,
      kind: "update",
      update: {
        sessionUpdate: "tool_call",
        toolCallId: data.callId,
        name: data.name || "tool",
        title,
        kind,
        status: "in_progress",
        content: args
      }
    }];
  }
  if (event.type === "tool/result") {
    return [{ at: event.time, kind: "update", update: { sessionUpdate: "tool_call_update", toolCallId: data.message?.toolCallId, title: data.message?.isError ? "执行失败" : "执行结果", status: data.message?.isError ? "failed" : "completed", content: data.message?.content || [] } }];
  }
  if (event.type === "todo/write") {
    return [{
      at: event.time,
      kind: "update",
      update: { sessionUpdate: "plan", planId: "current", entries: Array.isArray(data.todos) ? data.todos : [] }
    }];
  }
  if (event.type === "llm/retry") {
    const retry = Number(data.retry);
    if (!Number.isFinite(retry) || retry <= 0) return [];
    const delayMs = Number(data.delayMs);
    const maxRetries = Number(data.maxRetries);
    return [{
      at: event.time,
      kind: "update",
      update: {
        sessionUpdate: "model_retry",
        retryId: data.retryId || "",
        retry,
        maxRetries: Number.isFinite(maxRetries) ? maxRetries : 0,
        delayMs: Number.isFinite(delayMs) ? delayMs : 0,
        reason: data.failure?.code || data.failure?.message || ""
      }
    }];
  }
  return [];
}

function blockText(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((item) => item?.text || "").filter(Boolean).join("\n");
}
