// DSH user-questions uses caller IDs and exact option labels, never indices.
export function questionForm(questions, continued = false) {
  if (!Array.isArray(questions) || !questions.length || questions.length > 100) return null;
  const properties = {};
  const ids = new Set();
  for (const [index, q] of questions.entries()) {
    if (!q || typeof q.question !== "string" || typeof q.id !== "string" || ids.has(q.id)) return null;
    ids.add(q.id);
    const choices = (q.options || []).map(({ label, description }) => ({ value: label, title: label, description: description ?? "" }));
    const labels = new Set(choices.map(c => c.value));
    if (labels.size !== choices.length || choices.some(c => typeof c.value !== "string" || !c.value)) return null;
    const intent = q.intent;
    if (intent) {
      if (continued || !q.detail || !labels.has(intent.approve) || !["approval", "plan-review"].includes(intent.kind)) return null;
      if (intent.kind === "approval") {
        const actions = [intent.approve, intent.reject];
        if (intent.remember) actions.push(intent.remember.approve, intent.remember.reject);
        if (questions.length !== 1 || q.multiSelect || actions.length !== labels.size ||
            new Set(actions).size !== labels.size || actions.some(a => !labels.has(a))) return null;
      }
    }
    properties["q" + index] = {
      type: "question", id: q.id, title: q.question, header: q.header ?? "",
      description: q.detail ?? "", choices, multiple: !!q.multiSelect, intent
    };
  }
  const first = questions[0];
  const title = first.intent?.kind === "approval" ? "操作授权" :
    first.intent?.kind === "plan-review" ? "审阅计划" :
    continued ? "补充回答" : questions.length > 1 ? "需要回答 " + questions.length + " 个问题" : first.header || "需要你的回答";
  return { title, message: first.question, native: true, continued,
    schema: { type: "object", properties, required: Object.keys(properties) } };
}

export function questionAnswer(schema, content) {
  function invalid() {
    throw Object.assign(new Error("请检查问题、选项和补充内容"), { code: "elicitation-answer-invalid" });
  }
  if (!content || typeof content !== "object" || Array.isArray(content) ||
      Object.keys(content).length !== Object.keys(schema.properties).length) invalid();
  const answers = Object.entries(schema.properties).map(([key, q]) => {
    const raw = content[key];
    const selected = raw?.selected;
    if (!Array.isArray(selected) || (!q.multiple && selected.length > 1) ||
        new Set(selected).size !== selected.length ||
        selected.some(s => !q.choices.some(c => c.value === s))) invalid();
    if (raw.custom != null && typeof raw.custom !== "string") invalid();
    const custom = raw.custom?.trim();
    if (custom && (custom.length > 16000 || (!q.multiple && selected.length) || q.intent?.kind === "approval")) invalid();
    if (!selected.length && !custom && (q.intent || raw.skipped !== true)) invalid();
    return { id: q.id, selected, ...(custom ? { custom } : {}) };
  });
  return { answers };
}
