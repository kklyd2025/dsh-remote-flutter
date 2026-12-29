import { open, readdir, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { decodeFramesWithRanges, toSessionId } from "./dsh-native-history.mjs";

const HEAD_BYTES = 192 * 1024;
const TAIL_BYTES = 64 * 1024;
const CHUNK_BYTES = 256 * 1024;
const MAX_CHUNK_BYTES = 8 * 1024 * 1024;
const FILE_PATTERN = /^session\.v\d+\.jsonl\.zstd$/i;
const DEFAULT_TITLE = "新会话";
const CONCURRENCY = 8;

// 会话索引：扫描 ~/.dsh/sessions/**，为 ACP session/list（只有 sessionId + cwd）补齐标题与时间。
// 冷启动只解码每个日志的头部与尾部（标题、创建时间、最近活动），中间区段按预算增量补齐，
// 因此 session.list 不会退化成全盘 89 MB 解码；条目按 mtime+size 失效。
export class SessionIndex {
  constructor({ root = process.env.DSH_HOME || join(homedir(), ".dsh"), headBytes = HEAD_BYTES, tailBytes = TAIL_BYTES, chunkBytes = CHUNK_BYTES, ttlMs = 2000, fillBudgetMs = 50 } = {}) {
    this.sessionsRoot = join(root, "sessions");
    this.headBytes = headBytes;
    this.tailBytes = tailBytes;
    this.chunkBytes = chunkBytes;
    this.ttlMs = ttlMs;
    this.fillBudgetMs = fillBudgetMs;
    this.entries = new Map();
    this.files = [];
    this.filesAt = 0;
    this.metrics = { scans: 0, reads: 0, decodedBytes: 0, cacheHits: 0, fills: 0 };
  }

  async list({ fresh = false } = {}) {
    const files = await this.filesOnDisk(fresh);
    const entries = await mapLimit(files, CONCURRENCY, async (item) => {
      let info;
      try { info = await stat(item.file); } catch { return undefined; }
      const cached = this.entries.get(item.file);
      if (cached && cached.size === info.size && cached.mtimeMs === info.mtimeMs) {
        this.metrics.cacheHits++;
        return cached;
      }
      return this.update(item, info);
    });
    const live = entries.filter(Boolean);
    this.entries = new Map(live.map((entry) => [entry.file, entry]));
    await this.fillGaps(live);
    return live.map(toPublic);
  }

  async get(sessionId) {
    const wanted = toSessionId(sessionId);
    const find = (items) => items.find((item) => toSessionId(item.sessionId) === wanted);
    const cached = find([...this.entries.values()].map(toPublic));
    if (cached) return cached;
    return find(await this.list());
  }

  async filesOnDisk(fresh = false) {
    if (!fresh && this.filesAt && Date.now() - this.filesAt < this.ttlMs) return this.files;
    const output = [];
    let workspaces;
    try { workspaces = await readdir(this.sessionsRoot, { withFileTypes: true }); } catch {
      this.files = output;
      this.filesAt = Date.now();
      return output;
    }
    for (const workspace of workspaces) {
      if (!workspace.isDirectory()) continue;
      let sessions;
      try { sessions = await readdir(join(this.sessionsRoot, workspace.name), { withFileTypes: true }); } catch { continue; }
      for (const session of sessions) {
        if (!session.isDirectory()) continue;
        const directory = join(this.sessionsRoot, workspace.name, session.name);
        let names;
        try { names = await readdir(directory); } catch { continue; }
        const name = names.find((item) => FILE_PATTERN.test(item));
        if (name) output.push({ file: join(directory, name), sessionId: toSessionId(session.name) });
      }
    }
    this.files = output;
    this.filesAt = Date.now();
    this.metrics.scans++;
    return output;
  }

  // 追加写入时复用已有区间与统计，只解码新增字节。
  async update(item, info) {
    const previous = this.entries.get(item.file);
    const appended = previous && info.size > previous.size;
    const entry = appended
      ? { ...previous, covered: previous.covered.map((range) => [...range]), facts: { ...previous.facts } }
      : { file: item.file, sessionId: item.sessionId, size: info.size, mtimeMs: info.mtimeMs, covered: [], facts: emptyFacts() };
    if (appended) {
      await this.decode(entry, item.file, coveredEnd(entry), info.size, { endIsBoundary: true });
    } else {
      const headEnd = Math.min(info.size, this.headBytes);
      await this.decode(entry, item.file, 0, headEnd, { endIsBoundary: headEnd >= info.size });
      if (coveredEnd(entry) < info.size) {
        const tailStart = Math.max(coveredEnd(entry), info.size - this.tailBytes);
        await this.decode(entry, item.file, tailStart, info.size, { endIsBoundary: true, startIsBoundary: tailStart === coveredEnd(entry) });
      }
    }
    entry.size = info.size;
    entry.mtimeMs = info.mtimeMs;
    return entry;
  }

  // endIsBoundary: 区域终点是否已知是帧边界（读到文件末尾，或正好读到下一个已知帧起点）。
  // 不是边界时区域末尾那帧可能被切断（截断的 zstd 帧会静默解压出半截文本），必须留给下次续读。
  // startIsBoundary: 区域起点是否是帧边界。false 表示从日志中间按字节切开的（尾部窗口），
  // 此时首个 magic 之前的残片留给前一个空洞去解码，不能并进本区域。
  async decode(entry, file, start, end, { endIsBoundary = false, startIsBoundary = true } = {}) {
    if (end <= start) return;
    const buffer = await readRange(file, start, end);
    if (!buffer.length) return;
    this.metrics.reads++;
    this.metrics.decodedBytes += buffer.length;
    const { frames, starts } = decodeFramesWithRanges(buffer);
    let boundary = start;
    for (const frame of frames) {
      if (!endIsBoundary && start + frame.end >= end) break;
      for (const event of frame.events) applyEvent(entry.facts, event);
      boundary = Math.max(boundary, start + frame.end);
    }
    let coveredFrom = start;
    if (starts.length && starts[0] > 0) {
      // 读到某帧中间：起点已知是边界时把残片并入覆盖（否则这个空洞永远无法推进）；
      // 起点未知时把残片让给前一个空洞，保证空洞结束在真实帧边界上。
      if (startIsBoundary) boundary = Math.max(boundary, start + starts[0]);
      else coveredFrom = start + starts[0];
    }
    if (boundary > coveredFrom) entry.covered.push([coveredFrom, boundary]);
    entry.covered = mergeRanges(entry.covered);
  }

  // 中间区段按预算补齐：每次 list 最多消耗 fillBudgetMs，逐帧推进，长日志最终也能得到精确 messageCount。
  // fillBudgetMs <= 0 表示不限时（测试用，保证每次调用都推进到预算允许的最大步数）。
  async fillGaps(entries) {
    const deadline = this.fillBudgetMs > 0 ? Date.now() + this.fillBudgetMs : Number.POSITIVE_INFINITY;
    for (const entry of entries) {
      if (Date.now() >= deadline) return;
      if (entry.stuck) continue;
      const gap = firstGap(entry);
      if (!gap) continue;
      const before = coveredEnd(entry);
      const chunk = entry.chunk || this.chunkBytes;
      const target = Math.min(gap[1], gap[0] + chunk);
      await this.decode(entry, entry.file, gap[0], target, { endIsBoundary: target >= gap[1] });
      this.metrics.fills++;
      if (coveredEnd(entry) === before) {
        // 单帧大于当前块长：放大块长重试，到上限仍无进展就放弃（保留头尾已得事实）。
        if (chunk >= MAX_CHUNK_BYTES) entry.stuck = true;
        else entry.chunk = Math.min(chunk * 2, MAX_CHUNK_BYTES);
      } else {
        entry.chunk = this.chunkBytes;
      }
    }
  }
}

function emptyFacts() {
  return { title: undefined, titleRank: -1, firstUser: undefined, messageCount: 0, updatedAt: undefined, firstTime: undefined, session: undefined };
}

function applyEvent(facts, event) {
  if (!event || typeof event !== "object") return;
  const data = event.data || {};
  if (typeof event.time === "number") {
    if (facts.updatedAt === undefined || event.time > facts.updatedAt) facts.updatedAt = event.time;
    if (facts.firstTime === undefined || event.time < facts.firstTime) facts.firstTime = event.time;
  }
  if (event.type === "turn/start" || event.type === "turn/end") {
    const seq = event.seq ?? event.time;
    if (Number.isFinite(seq) && seq >= (facts.turnSeq ?? -1)) {
      facts.turnSeq = seq;
      facts.running = event.type === "turn/start";
    }
  }
  if (event.type === "session") {
    facts.session ??= { id: event.id, createdAt: event.createdAt, cwd: event.cwd, origin: event.origin, parentSession: event.parentSession, agentPreset: event.agentPreset };
    return;
  }
  if (event.type === "session/title") {
    const title = typeof data.title === "string" ? data.title.trim() : "";
    const rank = (typeof event.time === "number" ? event.time : 0) * 1000 + (typeof event.seq === "number" ? event.seq : 0);
    if (title && rank >= facts.titleRank) {
      facts.title = title;
      facts.titleRank = rank;
    }
    return;
  }
  if (event.type === "user/message") {
    if (data.source?.kind === "user") {
      facts.messageCount++;
      if (!facts.firstUser) facts.firstUser = blockText(data.content);
    }
    return;
  }
  if (event.type === "assistant/message") facts.messageCount++;
}

function blockText(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((item) => item?.text || "").filter(Boolean).join("\n");
}

function toPublic(entry) {
  const facts = entry.facts;
  // New ACP logs use bare UUIDs. Preserve the wire ID so activity, approvals
  // and persisted queue receipts all refer to the same session as session/list.
  const headerId = facts.session?.id;
  const sessionId = typeof headerId === "string" &&
    /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(headerId) &&
    toSessionId(headerId) === entry.sessionId ? headerId : entry.sessionId;
  const fallback = facts.firstUser ? oneLine(facts.firstUser).slice(0, 40) : "";
  const title = facts.title || fallback || DEFAULT_TITLE;
  return {
    id: sessionId,
    sessionId,
    title: oneLine(title).slice(0, 160),
    cwd: facts.session?.cwd,
    createdAt: facts.session?.createdAt ?? facts.firstTime ?? entry.mtimeMs,
    updatedAt: facts.updatedAt ?? entry.mtimeMs,
    origin: facts.session?.origin || "user",
    parentSession: facts.session?.parentSession,
    messageCount: facts.messageCount,
    running: facts.running === true,
    preview: oneLine(facts.firstUser || title).slice(0, 120),
    historySource: "dsh-native",
    statsComplete: !firstGap(entry)
  };
}

function oneLine(text) { return String(text).replace(/\s+/g, " ").trim(); }

function coveredEnd(entry) {
  const last = entry.covered[entry.covered.length - 1];
  return last ? last[1] : 0;
}

function firstGap(entry) {
  let position = 0;
  for (const range of entry.covered) {
    if (range[0] > position) return [position, range[0]];
    position = Math.max(position, range[1]);
  }
  return position < entry.size ? [position, entry.size] : undefined;
}

function mergeRanges(ranges) {
  const sorted = [...ranges].sort((a, b) => a[0] - b[0]);
  const merged = [];
  for (const range of sorted) {
    const last = merged[merged.length - 1];
    if (last && range[0] <= last[1]) last[1] = Math.max(last[1], range[1]);
    else merged.push([range[0], range[1]]);
  }
  return merged;
}

async function readRange(file, start, end) {
  const length = end - start;
  if (length <= 0) return Buffer.alloc(0);
  const handle = await open(file, "r");
  try {
    const buffer = Buffer.alloc(length);
    const { bytesRead } = await handle.read(buffer, 0, length, start);
    return buffer.subarray(0, bytesRead);
  } finally {
    await handle.close();
  }
}

async function mapLimit(items, limit, mapper) {
  const output = new Array(items.length);
  let cursor = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (cursor < items.length) {
      const index = cursor++;
      output[index] = await mapper(items[index]);
    }
  });
  await Promise.all(workers);
  return output;
}
