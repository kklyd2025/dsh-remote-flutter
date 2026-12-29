// Optional DSH Host services. Resolve per call so disabling a bundle takes effect immediately.
const fail = (code, message) => { throw Object.assign(new Error(message), { code }); };
export function desktopServices(ctx) {
  const service = name => ctx.get?.(name);
  const sessions = () => service("sessionController");
  const speech = () => service("speechController");
  const live = id => service("agents")?.get(id);
  const requireAgent = id => live(id) || fail("session-not-live", "桌面会话已释放，请重新打开会话");
  async function options(id) {
    const agent = requireAgent(id);
    const items = [];
    const permissions = service("permissionPresets");
    if (permissions) {
      const choices = permissions.catalog().options;
      items.push({ id: "desktop.permission", category: "permission", type: "select", name: "权限",
        currentValue: permissions.current(agent.session), options: choices });
    }
    const plan = service("planMode");
    if (plan) {
      const state = plan.get(agent);
      const active = state.pending ? !state.active : state.active;
      items.push({ id: "desktop.mode", category: "mode", type: "select", name: "模式",
        currentValue: active ? "plan" : "code",
        options: [{ value: "code", name: "代码" }, { value: "plan", name: "计划" }] });
    }
    const llm = service("llm");
    const selected = agent.model?.current?.();
    if (llm && selected?.model && selected.provider) {
      const groups = await Promise.all(llm.listProviders().map(async p => {
        try {
          const models = await llm.listModels(p.id);
          return models.map(m => ({ name: m.name || m.id, description: p.name || p.id, value: JSON.stringify([p.id, m.id]) }));
        } catch { return []; }
      }));
      const choices = groups.flat();
      const currentValue = JSON.stringify([selected.provider, selected.model]);
      if (!choices.some(c => c.value === currentValue)) choices.push({ value: currentValue, name: selected.model });
      items.push({ id: "desktop.model", category: "model", name: "模型", type: "select", currentValue, options: choices });
      let info;
      try { info = await llm.resolveModelInfo?.(selected.provider, selected.model); } catch { /* optional */ }
      if (info?.reasoning?.efforts?.length) {
        const efforts = info.reasoning.efforts.map(e => ({ value: String(e.id), name: e.name || String(e.id) }));
        if (info.reasoning.defaultEffort == null) efforts.unshift({ value: "", name: "默认" });
        items.push({ id: "desktop.reasoning", category: "thought_level", name: "推理等级", type: "select",
          currentValue: String(selected.reasoningEffort ?? info.reasoning.defaultEffort ?? ""), options: efforts });
      }
    }
    const teams = service("agentTeams");
    if (typeof teams?.isEnabled === "function" && typeof teams.setEnabled === "function") {
      items.push({ id: "desktop.team", name: "智能体团队协作", category: "agent_team", type: "select",
        currentValue: teams.isEnabled(agent) ? "on" : "off",
        options: [{ value: "on", name: "开启" }, { value: "off", name: "关闭" }] });
    }
    return items;
  }
  return {
    workspaceCatalog() {
      const registry = service("workspaceRegistry");
      if (!registry?.list || !registry.environments?.mainDirectory) return null;
      const workspaces = registry.list().map(w => ({
        id: w.id, title: w.title,
        path: registry.environments.mainDirectory(w.defaultEnvironmentId),
        sessionIds: [...w.sessionIds]
      }));
      return { workspaces, archived: [...registry.archivedSessionIds], pinned: [...registry.pinnedSessionIds] };
    },
    async changeSessionMeta({ sessionId, archived, pinned, title }) {
      const api = service("workspaceController");
      if (archived !== undefined) {
        if (typeof archived !== "boolean") fail("invalid-archive", "归档状态无效");
        await api[archived ? "archiveSession" : "unarchiveSession"]({ sessionId });
      }
      if (pinned !== undefined) {
        if (typeof pinned !== "boolean") fail("invalid-pin", "置顶状态无效");
        await api[pinned ? "pinSession" : "unpinSession"]({ sessionId });
      }
      if (title?.trim()) await sessions().rename({ sessionId, title: title.trim().slice(0, 160) });
      return { sessionId };
    },
    get goalsAvailable() { return typeof service("goals")?.get === "function"; },
    goal(id) {
      const state = service("goals").get(requireAgent(id));
      return state ? { ...state, status: state.phase, native: true } : null;
    },
    changeGoal(id, { operation, objective, ref }) {
      const goals = service("goals");
      const agent = requireAgent(id);
      const current = goals.get(agent);
      if (operation !== "create" && (!current || !ref || ref.id !== current.id || ref.revision !== current.revision)) {
        fail("goal-conflict", "目标已在其他设备更新，请重新确认");
      }
      if (operation === "create" || operation === "edit") {
        if (typeof objective !== "string" || !objective.trim()) fail("goal-invalid", "请输入目标");
        const request = { objective: objective.trim() };
        if (operation === "create") goals.create(agent, request);
        else goals.edit(agent, ref, request);
      } else if (["pause", "resume", "clear"].includes(operation)) goals[operation](agent, ref);
      else fail("goal-invalid", "未知目标操作");
      return this.goal(id);
    },
    registerApprovalAgent(id, agents) {
      const agent = live(id);
      if (agent) agents.add(agent);
    },
    onQuestions(listener) {
      return ctx.on?.("user-questions/request", (request, next) => {
        if (!request.agent || live(request.agent.id) !== request.agent) return next();
        return listener(request, next);
      }, { prepend: true });
    },
    questionAgent(id) { return live(id); },
    continuedQuestions(agent) {
      return service("userQuestions")?.continued?.(agent) ?? [];
    },
    replyToQuestion(agent, callId, answer) {
      return service("userQuestions")?.answer?.(agent, callId, answer) === true;
    },
    attachQuestionWait(agent, callId, signal) {
      return service("userQuestions")?.attachWait?.(agent, callId, signal);
    },
    onApproval(listener) {
      return ctx.on?.("approval/request", (request, next) => {
        if (!request.agent || live(request.agent.id) !== request.agent) return next();
        return listener(request, next);
      }, { prepend: true });
    },
    get forkAvailable() { return typeof sessions()?.fork === "function"; },
    get createAvailable() { return typeof sessions()?.create === "function"; },
    get canResumeUser() { return typeof sessions()?.resolveAgent === "function" && typeof sessions()?.prompt === "function"; },
    onAdaptersChanged(listener) { return ctx.on?.("llm/adapters-updated", listener); },
    modelKey(id) {
      const selected = live(id)?.model?.current?.();
      if (!selected) return null;
      return JSON.stringify([selected.provider, selected.model, selected.reasoningEffort, selected.reasoning]);
    },
    get speechAvailable() { return typeof speech()?.transcribe === "function"; },
    cwd(id) {
      const agent = live(id);
      const header = agent?.session?.header;
      return header?.origin !== "subagent" && sessions()?.prompt ? header?.cwd : undefined;
    },
    async restore(id) {
      const result = await sessions()?.resolveAgent?.(id);
      return result?.agent && live(id) === result.agent ? this.cwd(id) : undefined;
    },
    create: (cwd, workspaceId) => sessions().create(workspaceId ? { workspaceId } : { cwd }),
    fork: (sessionId, atSeq) => sessions().fork({ sessionId, ...(atSeq == null ? {} : { atSeq }), allowMigration: false }),
    options,
    async configure(sessionId, configId, value) {
      const agent = requireAgent(sessionId);
      const option = (await options(sessionId)).find(o => o.id === configId);
      if (!option?.options.some(c => c.value === value)) fail("config-option-invalid", "该选项已不可用，请刷新会话");
      if (configId === "desktop.permission") await service("permissionPresets").setPreset({ sessionId, preset: value });
      else if (configId === "desktop.mode") await service("planMode").set(agent, value === "plan");
      else if (configId === "desktop.team") await service("agentTeams").setEnabled(agent, value === "on", AbortSignal.timeout(15000));
      else if (configId === "desktop.model") {
        const [provider, model] = JSON.parse(value);
        await sessions().selectModel({ sessionId, provider, model });
      } else {
        const { provider, model } = agent.model.current();
        await sessions().selectModel({ sessionId, provider, model, ...(value ? { reasoningEffort: value } : {}) });
      }
      return options(sessionId);
    },
    prompt({ sessionId, promptId, mode, content, text }) {
      requireAgent(sessionId);
      if (!promptId || typeof promptId !== "string") fail("prompt-id-required", "缺少提示标识");
      return sessions().prompt({ sessionId, requestId: promptId, mode: mode === "steer" ? "steer" : "queue",
        content: (content ?? [{ type: "text", text }]).map(b => {
          if (b.type === "text" && typeof b.text === "string") return { type: "text", text: b.text };
          if (b.type === "image" && typeof b.data === "string") return { type: "image", data: b.data, mediaType: b.mimeType, name: b.name };
          fail("invalid-content", "不支持的消息类型");
        }) }, AbortSignal.timeout(30000));
    },
    cancel: sessionId => sessions().cancel({ sessionId }),
    catalog() {
      const c = speech()?.catalog();
      if (!c) fail("speech-disabled", "请在电脑端 DSH 启用语音输入插件");
      const p = c.providers.find(p => p.id === c.selection.providerId);
      if (!p || !["ready", "standby"].includes(p.preparation?.phase)) fail("speech-not-ready", "请在 DSH 语音输入插件中登录或准备本地模型");
      return { providerId: p.id, name: p.name, location: p.location, language: c.selection.language,
        seconds: Math.min(120, Math.floor(c.maxDurationSeconds), Math.floor((c.maxAudioBytes - 44) / 32000)) };
    },
    async transcribe({ audioBase64, providerId, location }, signal) {
      const c = this.catalog();
      if (c.providerId !== providerId || c.location !== location) fail("speech-changed", "识别服务已更改，请重新确认录音");
      if (typeof audioBase64 !== "string" || audioBase64.length > 4 * Math.ceil((44 + 32000 * c.seconds) / 3)) fail("speech-size", "语音超出时长限制");
      const result = await speech().transcribe({ providerId, language: c.language, audioBase64 }, signal);
      return { text: result.text };
    }
  };
}
