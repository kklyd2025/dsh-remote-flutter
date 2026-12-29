(() => {
  try {
    window.__ModuleLoader__.load({
      id: "@dsh-remote/bridge",
      factory(require) {
        const module = { exports: {} };
        const exports = module.exports;
        Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });

        const React = require("react");
        const h = React.createElement;
        const ENTRY_ID = "dsh-remote-bridge";
        const PACKAGE_ID = "@dsh-remote/bridge";
        const inject = ["slots"];

        const copy = {
          zh: {
            title: "连接设置",
            description: "局域网直连无需填写。跨网络使用时可配置自己的中继。",
            pairTitle: "连接手机",
            lan: "局域网直连", lanSwitch: "允许局域网直连", lanWaiting: "请检查电脑是否已接入局域网，或检查直连端口是否可用。",
            relay: "中继", noRelay: "未配置中继",
            pairDescription: "手机和电脑连接同一网络后扫码。跨网络可选择中继。",
            connected: "已连接公网 Relay",
            disconnected: "正在连接公网 Relay…",
            pairWaiting: "正在生成配对码…",
            pairExpires: "有效期至",
            refreshCode: "刷新配对码",
            copyLink: "复制完整配对链接",
            copied: "已复制",
            pairFailed: "无法读取配对状态，请确认 Bridge 正在运行。",
            loading: "正在读取 DSH 配置…",
            unavailable: "当前 Host 没有公开这项配置，请确认 Bridge 组件已启用。",
            readOnly: "当前 DSH 配置为只读。",
            relayUrl: "中继地址（可选）",
            relayUrlHint: "跨网络时填写 WSS 地址，HTTPS 配对地址会自动推导。",
            relayHttpUrl: "Relay HTTPS 地址",
            relayHttpUrlHint: "用于自动注册和扫码配对，通常与 WebSocket 使用同一域名。",
            deviceName: "配对别名（可选）",
            deviceNameHint: "留空时使用系统主机名。手机加密连接后自动同步主机名。",
            workspace: "旧版连接的默认目录",
            workspaceHint: "配对手机自动同步 DSH 工作区，无需填写。旧版连接留空时使用 DSH 当前目录。",
            command: "DSH ACP 命令",
            commandHint: "通常留空；仅在 DSH 命令无法自动发现时填写。",
            reconnectDelayMs: "重连间隔（毫秒）",
            reconnectDelayMsHint: "范围 250–30000，断线重连会在此基础上退避。",
            statusPort: "本机配对页端口",
            statusPortHint: "仅监听 127.0.0.1，默认 49731。",
            managedCredential: "直连只允许同一网段的设备连接。请勿分享配对二维码和链接。",
            advanced: "高级设置（通常不需要修改）",
            save: "保存配置",
            reset: "恢复默认",
            saving: "保存中…",
            saved: "已保存，连接正在重新加载。",
            failed: "DSH 拒绝了配置，请检查地址和数值。",
          },
          en: {
            title: "Connection settings",
            description: "Leave blank for LAN. Set your own relay for access across networks.",
            pairTitle: "Connect a phone",
            lan: "LAN", lanSwitch: "Allow LAN connections", lanWaiting: "Connect to a local network and check the LAN port.",
            relay: "Relay", noRelay: "Relay not configured",
            pairDescription: "Scan on the same network or choose a relay for remote access.",
            connected: "Connected to the public Relay",
            disconnected: "Connecting to the public Relay…",
            pairWaiting: "Generating a pairing code…",
            pairExpires: "Expires",
            refreshCode: "Refresh code",
            copyLink: "Copy full pairing link",
            copied: "Copied",
            pairFailed: "Pairing status is unavailable. Make sure Bridge is running.",
            loading: "Loading DSH configuration…",
            unavailable: "The Host is not exposing this configuration. Make sure the Bridge row is enabled.",
            readOnly: "This DSH configuration is read-only.",
            relayUrl: "Relay URL (optional)",
            relayUrlHint: "For remote use, enter the WSS URL. The HTTPS pairing URL is derived automatically.",
            relayHttpUrl: "Relay HTTPS URL",
            relayHttpUrlHint: "Used for enrollment and QR pairing; normally the same host as WebSocket.",
            deviceName: "Pairing alias (optional)",
            deviceNameHint: "Defaults to the system hostname. The phone syncs the hostname over the encrypted connection.",
            workspace: "Default folder for legacy connections",
            workspaceHint: "Paired phones sync DSH workspaces automatically. Legacy connections default to DSH's working directory.",
            command: "DSH ACP command",
            commandHint: "Usually empty; set only when DSH cannot discover the command.",
            reconnectDelayMs: "Reconnect delay (ms)",
            reconnectDelayMsHint: "250–30000; reconnects back off from this value.",
            statusPort: "Local pairing page port",
            statusPortHint: "Listens on 127.0.0.1 only; default 49731.",
            managedCredential: "LAN access is limited to devices on the same subnet. Keep pairing codes and links private.",
            advanced: "Advanced settings (usually unchanged)",
            save: "Save",
            reset: "Restore defaults",
            saving: "Saving…",
            saved: "Saved. The connection is reloading.",
            failed: "DSH rejected the configuration. Check the URLs and numbers.",
          },
        };

        const styles = {
          root: { display: "flex", flexDirection: "column", gap: 18 },
          title: { margin: 0, fontSize: 16, lineHeight: "24px", fontWeight: 600 },
          description: { margin: "4px 0 0", color: "var(--dsw-alias-label-secondary, #999)", fontSize: 13 },
          grid: { display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(280px, 1fr))", gap: 14 },
          field: { display: "flex", flexDirection: "column", gap: 6 },
          label: { fontSize: 13, fontWeight: 500 },
          input: { height: 36, boxSizing: "border-box", border: ".5px solid var(--dsw-alias-border-l4, #444)", borderRadius: 8, background: "var(--dsw-alias-bg-layer-3, #222)", color: "var(--dsw-alias-label-primary, #eee)", padding: "0 11px", font: "inherit", outline: "none" },
          hint: { margin: 0, color: "var(--dsw-alias-label-tertiary, #777)", fontSize: 12, lineHeight: 1.5 },
          notice: { margin: 0, padding: "10px 12px", borderRadius: 8, background: "var(--dsw-alias-bg-module-platform, #1d1d1d)", color: "var(--dsw-alias-label-secondary, #aaa)", fontSize: 12 },
          actions: { display: "flex", alignItems: "center", gap: 10 },
          button: { minWidth: 88, height: 34, border: 0, borderRadius: 8, padding: "0 14px", cursor: "pointer", font: "inherit", fontWeight: 500 },
          primary: { background: "var(--dsw-alias-state-business-primary, #5b7cff)", color: "#fff" },
          secondary: { background: "var(--dsw-alias-bg-layer-3, #2a2a2a)", color: "var(--dsw-alias-label-primary, #eee)" },
          state: { margin: 0, fontSize: 12 },
          pair: { display: "flex", flexDirection: "column", gap: 12, padding: 16, borderRadius: 12, background: "var(--dsw-alias-bg-module-platform, #1d1d1d)" },
          pairHead: { display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12 },
          code: { margin: 0, padding: "16px 12px", borderRadius: 10, background: "var(--dsw-alias-bg-layer-3, #242424)", textAlign: "center", font: "700 26px/1.2 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace", letterSpacing: ".18em", userSelect: "all" },
          online: { color: "#28a269", fontSize: 12, fontWeight: 600 },
          offline: { color: "#d8973c", fontSize: 12, fontWeight: 600 },
          details: { borderRadius: 10, background: "var(--dsw-alias-bg-module-platform, #1d1d1d)", padding: "10px 12px" },
          summary: { cursor: "pointer", fontSize: 13, fontWeight: 500 },
        };

        const primaryFields = [["relayUrl", "text"]];
        const advancedFields = [
          ["deviceName", "text"],
          ["workspace", "text"],
          ["command", "text"],
          ["reconnectDelayMs", "number"],
          ["statusPort", "number"],
        ];
        const fields = [...primaryFields, ["relayHttpUrl", "text"], ...advancedFields];
        const defaults = {
          relayUrl: "",
          relayHttpUrl: "",
          reconnectDelayMs: "1500",
          statusPort: "49731",
        };

        function language() {
          return String(document.documentElement.lang || navigator.language || "en").toLowerCase().startsWith("zh") ? "zh" : "en";
        }

        function draftOf(value) {
          const source = value && typeof value === "object" ? value : {};
          return Object.fromEntries(fields.map(([name]) => [name,
            source[name] == null || source[name] === "" ? String(defaults[name] ?? "") : String(source[name]),
          ]));
        }

        function PairingPanel({ text }) {
          const [snapshot, setSnapshot] = React.useState(null);
          const [failed, setFailed] = React.useState(false);
          const [busy, setBusy] = React.useState(false);
          const [copied, setCopied] = React.useState(false);
          const load = React.useCallback(async () => {
            try {
              const response = await fetch("/dsh-remote/status.json", { cache: "no-store" });
              if (!response.ok) throw new Error(`HTTP ${response.status}`);
              setSnapshot(await response.json());
              setFailed(false);
            } catch {
              setFailed(true);
            }
          }, []);
          React.useEffect(() => {
            load();
            const timer = setInterval(load, 3000);
            return () => clearInterval(timer);
          }, [load]);
          const refresh = async () => {
            setBusy(true);
            try {
              await fetch("/dsh-remote/status.json", { method: "POST", cache: "no-store" });
              await load();
            } finally {
              setBusy(false);
            }
          };
          const [mode, setMode] = React.useState("");
          const options = snapshot?.lan || [];
          const direct = mode !== "relay" && (options.length > 0 || (!snapshot?.relayUrl && snapshot?.lanEnabled));
          const pairing = direct ? options.find(o => o.address === mode) || options[0] : snapshot?.pairing;
          const connected = direct ? !!pairing : snapshot?.relay === "connected";
          const label = direct ? text.lan : connected ? text.connected : snapshot?.relayUrl ? text.disconnected : text.noRelay;
          const copyLink = async () => {
            if (!pairing?.uri) return;
            await navigator.clipboard.writeText(pairing.uri);
            setCopied(true);
            setTimeout(() => setCopied(false), 1800);
          };
          return h("section", { style: styles.pair, "data-dsh-remote-pairing": true },
            h("div", { style: styles.pairHead },
              h("div", null,
                h("h4", { style: styles.title }, text.pairTitle),
                h("p", { style: styles.description }, text.pairDescription),
              ),
              h("span", { style: connected ? styles.online : styles.offline }, label),
            ),
            failed ? h("p", { style: styles.notice, role: "status" }, text.pairFailed) : null,
            h("div", {style:{...styles.actions,flexWrap:"wrap"}},
              ...options.map(o=>h("button",{key:o.address,type:"button",style:{...styles.button,...(pairing===o?styles.primary:styles.secondary)},
                onClick:()=>{setCopied(false);setMode(o.address);}},text.lan+" · "+o.address)),
              snapshot?.relayUrl ? h("button",{type:"button",style:{...styles.button,...(!direct?styles.primary:styles.secondary)},onClick:()=>{setCopied(false);setMode("relay");}},text.relay):null),
            !failed && pairing?.qr
              ? h(React.Fragment, null,
                  h("svg", {role:"img","aria-label":text.pairTitle,viewBox:"0 0 "+pairing.qr.size+" "+pairing.qr.size,
                    shapeRendering:"crispEdges",style:{width:"min(100%,280px)",background:"white",borderRadius:10,display:"block",margin:"12px auto"}},
                    h("path",{fill:"black",d:pairing.qr.path})),
                  direct ? null : h("p", { style: styles.code, "aria-label": text.pairTitle }, pairing.code),
                  h("p", { style: styles.hint }, `${text.pairExpires} ${new Date(pairing.expiresAt).toLocaleString()}`),
                )
              : !failed ? h("p", { style: styles.notice }, direct ? text.lanWaiting : snapshot?.relayUrl ? text.pairWaiting : text.noRelay) : null,
            h("div", { style: styles.actions },
              h("button", { type: "button", style: { ...styles.button, ...styles.primary }, disabled: busy || !connected, onClick: refresh }, busy ? text.pairWaiting : text.refreshCode),
              h("button", { type: "button", style: { ...styles.button, ...styles.secondary }, disabled: !pairing?.uri, onClick: copyLink }, copied ? text.copied : text.copyLink),
            ),
          );
        }

        function ConfigCard() {
          const text = copy[language()];
          const [state, setState] = React.useState({ status: "loading", writable: true });
          const [draft, setDraft] = React.useState(() => draftOf({}));
          const [message, setMessage] = React.useState("");
          const [saving, setSaving] = React.useState(false);
          const load = React.useCallback(async () => {
            try {
              const response = await fetch("/dsh-remote/status.json", { cache: "no-store" });
              if (!response.ok) throw new Error(`HTTP ${response.status}`);
              const value = await response.json();
              setDraft({...draftOf(value.config),lanEnabled:value.lanEnabled});
              setState({ status: "ready", writable: true });
            } catch {
              setState({ status: "unavailable", writable: false });
            }
          }, []);
          React.useEffect(() => { load(); }, [load]);

          const disabled = !state.writable || saving;

          const edit = (name, value) => setDraft((current) => ({ ...current, [name]: value }));
          const renderField = ([name, type]) => h("label", { key: name, style: styles.field },
            h("span", { style: styles.label }, text[name]),
            h("input", {
              style: styles.input,
              type,
              value: draft[name],
              disabled,
              min: name === "reconnectDelayMs" ? 250 : name === "statusPort" ? 1024 : undefined,
              max: name === "reconnectDelayMs" ? 30000 : name === "statusPort" ? 65535 : undefined,
              onChange: (event) => edit(name, event.target.value),
            }),
            h("span", { style: styles.hint }, text[`${name}Hint`]),
          );
          const save = async () => {
            const reconnectDelayMs = draft.reconnectDelayMs === "" ? undefined : Number(draft.reconnectDelayMs);
            const statusPort = draft.statusPort === "" ? undefined : Number(draft.statusPort);
            if ((reconnectDelayMs !== undefined && (!Number.isInteger(reconnectDelayMs) || reconnectDelayMs < 250 || reconnectDelayMs > 30000)) ||
                (statusPort !== undefined && (!Number.isInteger(statusPort) || statusPort < 1024 || statusPort > 65535))) {
              setMessage(text.failed);
              return;
            }
            const ops = fields.map(([name, type]) => {
              const raw = draft[name].trim();
              if (raw === "") return { op: "unset", path: [name] };
              return { op: "set", path: [name], value: type === "number" ? Number(raw) : raw };
            });
            setSaving(true);
            setMessage("");
            try {
              const config = Object.fromEntries(ops.map((op) => [op.path[0], op.op === "unset" ? "" : op.value]));
              // 用户只填写 WebSocket 地址；Host 从它自动推导同域 HTTPS 配对端点。
              config.relayHttpUrl = "";
              config.lanEnabled = draft.lanEnabled !== false;
              const response = await fetch("/dsh-remote/status.json", {
                method: "POST",
                headers: { "content-type": "application/json" },
                body: JSON.stringify({ action: "configure", config }),
              });
              if (!response.ok) throw new Error(`HTTP ${response.status}`);
              setMessage(text.saved);
              await load();
            } catch {
              setMessage(text.failed);
            } finally {
              setSaving(false);
            }
          };
          const reset = async () => {
            setSaving(true);
            setMessage("");
            try {
              const response = await fetch("/dsh-remote/status.json", {
                method: "POST",
                headers: { "content-type": "application/json" },
                body: JSON.stringify({ action: "configure", config: {...Object.fromEntries(fields.map(([name]) => [name, ""])),lanEnabled:true} }),
              });
              if (!response.ok) throw new Error(`HTTP ${response.status}`);
              setMessage(text.saved);
              await load();
            } catch {
              setMessage(text.failed);
            } finally {
              setSaving(false);
            }
          };

          return h("div", { style: styles.root, "data-dsh-remote-config": true },
            h(PairingPanel, { text }),
            h("header", null,
              h("h4", { style: styles.title }, text.title),
              h("p", { style: styles.description }, text.description),
            ),
            state.status === "loading" ? h("p", { style: styles.notice }, text.loading) : null,
            state.status === "unavailable" ? h("p", { style: styles.notice }, text.unavailable) : null,
            !state.writable ? h("p", { style: styles.notice }, text.readOnly) : null,
            h("label",{style:styles.actions},
              h("input",{type:"checkbox",disabled,checked:draft.lanEnabled !== false,onChange:e=>edit("lanEnabled",e.target.checked)}),text.lanSwitch),
            h("div", { style: styles.grid }, ...primaryFields.map(renderField)),
            h("details", { style: styles.details },
              h("summary", { style: styles.summary }, text.advanced),
              h("div", { style: { ...styles.grid, marginTop: 14 } }, ...advancedFields.map(renderField)),
            ),
            h("p", { style: styles.notice }, text.managedCredential),
            h("div", { style: styles.actions },
              h("button", { type: "button", style: { ...styles.button, ...styles.primary }, disabled, onClick: save }, saving ? text.saving : text.save),
              h("button", { type: "button", style: { ...styles.button, ...styles.secondary }, disabled, onClick: reset }, text.reset),
              message ? h("p", { style: { ...styles.state, color: message === text.saved ? "#28a269" : "#d85b5b" }, role: "status" }, message) : null,
            ),
          );
        }

        function apply(ctx) {
          ctx.effect(() => ctx.slots.inject("plugins.bundle.config", () => ctx.slots.register({
              name: "plugins.bundle.config",
              key: PACKAGE_ID,
              order: 10,
            }, (props) => h(ConfigCard, props))), "dsh-remote: configuration page");
        }

        exports.name = "@dsh-remote/bridge";
        exports.inject = inject;
        exports.apply = apply;
        return module.exports;
      },
    });
  } catch (error) {
    console.warn("[@dsh-remote/bridge] client module failed:", error);
  }
})();
