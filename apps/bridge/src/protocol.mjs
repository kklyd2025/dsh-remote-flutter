export function normalizeSessions(result, activeIds = new Set()) {
  const rows = result?.sessions || result?.items || [];
  return rows.map((row) => ({ ...row, id: row.sessionId || row.id, running: activeIds.has(row.sessionId || row.id) }));
}

// ACP session/list 只有 {sessionId, cwd}；标题/时间由本机会话索引补全，索引缺失时退回 ACP 数据。
export function mergeSessions({ acpRows = [], indexEntries = [], activeIds = new Set() } = {}) {
  const byId = new Map();
  for (const entry of indexEntries) {
    const sessionId = entry.sessionId || entry.id;
    if (sessionId) byId.set(sessionId, { ...entry, id: entry.id || sessionId, sessionId });
  }
  for (const row of acpRows) {
    const sessionId = row.sessionId || row.id;
    if (!sessionId) continue;
    const existing = byId.get(sessionId);
    if (existing) {
      byId.set(sessionId, {
        ...existing,
        cwd: existing.cwd || row.cwd,
        title: existing.title || row.title,
        origin: existing.origin || row.origin,
        historySource: existing.historySource || "dsh-native"
      });
      continue;
    }
    byId.set(sessionId, {
      id: sessionId,
      sessionId,
      title: row.title || "新会话",
      cwd: row.cwd,
      createdAt: row.createdAt ?? null,
      updatedAt: row.updatedAt ?? row.createdAt ?? null,
      origin: row.origin || "user",
      messageCount: row.messageCount ?? 0,
      preview: row.preview || "",
      historySource: row.historySource || "acp"
    });
  }
  return [...byId.values()].map((item) => ({ ...item, running: activeIds.has(item.sessionId || item.id) }));
}

// 排序契约：pinned 优先，其次 updatedAt 降序。
export function sortSessions(items) {
  return [...items].sort((left, right) =>
    Number(Boolean(right.pinned)) - Number(Boolean(left.pinned))
    || Number(right.updatedAt || right.createdAt || 0) - Number(left.updatedAt || left.createdAt || 0)
    || String(left.sessionId || left.id || "").localeCompare(String(right.sessionId || right.id || ""))
  );
}

export function selectPermission(options, { allow, optionId } = {}) {
  const exact = options.find((item) => item.optionId === optionId);
  const byKind = options.find((item) => allow ? String(item.kind).startsWith("allow") : String(item.kind).startsWith("reject"));
  const selected = exact || byKind;
  return selected
    ? { outcome: { outcome: "selected", optionId: selected.optionId } }
    : { outcome: { outcome: "cancelled" } };
}
