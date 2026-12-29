import { spawn } from "node:child_process";
import { createInterface } from "node:readline";

const DEFAULT_TIMEOUT_MS = Number(process.env.DSH_ACP_TIMEOUT_MS || 30_000);
const CLOSE_GRACE_MS = 2000;

// ACP v1 客户端：JSON-RPC over stdio。
// - 普通请求 30s 超时（DSH_ACP_TIMEOUT_MS 可覆盖），session/prompt 不设上限但进程退出会被中断。
// - 进程退出/启动失败时所有挂起请求以 acp-exited 失败并回调 onStatus，避免 bridge 静默挂死。
export class AcpClient {
  constructor({ command, args, cwd = process.cwd(), timeoutMs = DEFAULT_TIMEOUT_MS, closeGraceMs = CLOSE_GRACE_MS, clientInfo = { name: "dsh-remote-bridge", version: "0.2.0" } } = {}) {
    this.command = command || (process.platform === "win32" ? "npx.cmd" : "npx");
    this.args = args || defaultArgs(this.command);
    this.cwd = cwd;
    this.timeoutMs = timeoutMs;
    this.closeGraceMs = closeGraceMs;
    this.clientInfo = clientInfo;
    this.pending = new Map();
    this.inbound = new Map();
    this.nextId = 1;
    this.startedOnce = false;
    this.onUpdate = () => {};
    this.onPermission = async () => ({ outcome: { outcome: "cancelled" } });
    this.onElicitation = async () => ({ action: "cancel" });
    this.onRequestCancelled = () => {};
    this.onStatus = () => {};
  }

  get running() { return Boolean(this.child); }

  async start() {
    if (this.child) return this.capabilities;
    if (this.starting) return this.starting;
    this.starting = this.spawnAndInitialize().finally(() => { this.starting = undefined; });
    return this.starting;
  }

  async spawnAndInitialize() {
    if (this.startedOnce) this.onStatus({ acp: "restarting", message: "ACP 进程正在重启" });
    this.startedOnce = true;
    const child = spawnAcp(this.command, this.args, { cwd: this.cwd });
    this.child = child;
    child.stdout.setEncoding("utf8");
    child.stderr.on("data", (chunk) => process.stderr.write(chunk));
    child.stdin.on("error", (error) => process.stderr.write(`[acp stdin] ${error.message}\n`));
    createInterface({ input: child.stdout }).on("line", (line) => this.handleLine(line));
    child.once("error", (error) => this.failAll(Object.assign(new Error(`ACP 启动失败：${error.message}`), { code: "acp-exited" })));
    child.once("exit", (code, signal) => this.failAll(Object.assign(new Error(`ACP 进程已退出（${code ?? signal}）`), { code: "acp-exited" })));
    try {
      this.capabilities = await this.request("initialize", {
        protocolVersion: 1,
        clientCapabilities: {
          plan: {},
          subagents: {},
          elicitation: { form: {} },
          session: { notices: {}, compaction: {}, cursors: {} },
          _meta: {
            jetbrains: {
              air: {
                version: 1,
                capabilities: ["sessionRewind"]
              }
            }
          }
        },
        clientInfo: this.clientInfo
      });
    } catch (error) {
      await this.close();
      throw error;
    }
    this.onStatus({ acp: "ready", message: `${this.capabilities?.agentInfo?.name || "ACP"} ${this.capabilities?.agentInfo?.version || ""}`.trim() });
    return this.capabilities;
  }

  // timeoutMs: 0 表示不设上限（长任务的 session/prompt），仍可被 session/cancel 或进程退出打断。
  request(method, params, { timeoutMs = this.timeoutMs } = {}) {
    const id = this.nextId++;
    const key = String(id);
    return new Promise((resolve, reject) => {
      const entry = { resolve, reject, method, timer: undefined };
      if (timeoutMs > 0) {
        entry.timer = setTimeout(() => {
          this.pending.delete(key);
          reject(Object.assign(new Error(`ACP 请求超时：${method}（${timeoutMs}ms）`), { code: "acp-timeout", data: { method, timeoutMs } }));
        }, timeoutMs);
        entry.timer.unref?.();
      }
      this.pending.set(key, entry);
      try {
        this.write({ jsonrpc: "2.0", id, method, params });
      } catch (error) {
        this.pending.delete(key);
        clearTimeout(entry.timer);
        reject(Object.assign(new Error(`ACP 写入失败：${error.message}`), { code: "acp-exited" }));
      }
    });
  }

  notify(method, params) {
    try { this.write({ jsonrpc: "2.0", method, params }); }
    catch (error) { process.stderr.write(`[acp notify] ${method}: ${error.message}\n`); }
  }

  write(message) {
    if (!this.child?.stdin?.writable) throw new Error("ACP 进程未运行");
    this.child.stdin.write(`${JSON.stringify(message)}\n`);
  }

  handleLine(line) {
    let message;
    try { message = JSON.parse(line); }
    catch {
      // Tolerate plugin diagnostics accidentally written to stdout by some releases.
      process.stderr.write(`[dsh stdout] ${line}\n`);
      return;
    }
    if (message.id !== undefined && !message.method) {
      const pending = this.pending.get(String(message.id));
      if (!pending) return;
      this.pending.delete(String(message.id));
      clearTimeout(pending.timer);
      if (message.error) pending.reject(Object.assign(new Error(message.error.message), { code: message.error.code, data: message.error.data }));
      else pending.resolve(message.result);
      return;
    }
    if (message.method === "session/update") {
      Promise.resolve(this.onUpdate(message.params)).catch((error) => process.stderr.write(`[history] ${error.message}\n`));
      return;
    }
    if (message.id === undefined && message.method === "$/cancel_request") {
      const targetId = message.params?.id ?? message.params?.requestId;
      const inbound = this.inbound.get(String(targetId));
      if (inbound) {
        Promise.resolve(this.onRequestCancelled({
          method: inbound.method,
          requestId: targetId,
          params: inbound.params
        })).catch(() => {});
      }
      return;
    }
    if (message.id !== undefined && message.method === "session/request_permission") {
      const key = String(message.id);
      const params = { ...(message.params || {}), _acpRequestId: message.id };
      this.inbound.set(key, { method: message.method, params });
      Promise.resolve(this.onPermission(params)).then(
        (result) => this.write({ jsonrpc: "2.0", id: message.id, result }),
        () => this.write({ jsonrpc: "2.0", id: message.id, result: { outcome: { outcome: "cancelled" } } })
      ).finally(() => this.inbound.delete(key));
      return;
    }
    if (message.id !== undefined && message.method === "elicitation/create") {
      if (message.params?.mode !== "form") {
        this.write({ jsonrpc: "2.0", id: message.id, error: { code: -32602, message: "Only form elicitation is supported" } });
        return;
      }
      const key = String(message.id);
      const params = { ...(message.params || {}), _acpRequestId: message.id };
      this.inbound.set(key, { method: message.method, params });
      Promise.resolve(this.onElicitation(params)).then(
        (result) => this.write({ jsonrpc: "2.0", id: message.id, result }),
        (error) => this.write({
          jsonrpc: "2.0",
          id: message.id,
          error: {
            code: Number.isInteger(error?.code) ? error.code : -32603,
            message: error?.message || "Elicitation failed"
          }
        })
      ).finally(() => this.inbound.delete(key));
      return;
    }
    if (message.id !== undefined) this.write({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: `Unsupported client method: ${message.method}` } });
  }

  failAll(error) {
    const pending = [...this.pending.values()];
    this.pending.clear();
    this.inbound.clear();
    for (const entry of pending) {
      clearTimeout(entry.timer);
      entry.reject(error);
    }
    const wasRunning = Boolean(this.child);
    this.child = undefined;
    if (wasRunning) this.onStatus({ acp: "failed", message: error.message });
  }

  // 优雅关闭：结束 stdin → 最多等 2s → kill。
  async close() {
    const child = this.child;
    if (!child) return;
    this.child = undefined;
    try { child.stdin.end(); } catch { /* already closed */ }
    await new Promise((resolve) => {
      if (child.exitCode !== null || child.signalCode !== null) return resolve();
      const timer = setTimeout(() => {
        try { child.kill(); } catch { /* already gone */ }
        resolve();
      }, this.closeGraceMs);
      timer.unref?.();
      child.once("exit", () => { clearTimeout(timer); resolve(); });
    });
  }
}

function defaultArgs(command) {
  return /(^|[\\/])npx(?:\.cmd)?$/i.test(command) ? ["--yes", "@deepseek-ai/dsh", "--profile", "acp"] : ["--profile", "acp"];
}

// Windows 上 .cmd/.bat 无法直接 spawn；显式经 ComSpec 启动，避免 shell:true 的 DEP0190 与参数注入。
// 参数来自固定 profile，不含用户输入。
export function spawnAcp(command, args, options = {}) {
  const base = { cwd: options.cwd, windowsHide: true, stdio: ["pipe", "pipe", "pipe"] };
  if (process.platform === "win32" && /\.(cmd|bat)$/i.test(command)) {
    const comspec = process.env.ComSpec || process.env.COMSPEC || "cmd.exe";
    const line = `"${command}" ${args.map(quoteForCmd).join(" ")}`;
    return spawn(comspec, ["/d", "/s", "/c", `"${line}"`], { ...base, windowsVerbatimArguments: true });
  }
  return spawn(command, args, base);
}

function quoteForCmd(value) {
  const text = String(value);
  if (!/[\s"^&|<>()]/.test(text)) return text;
  return `"${text.replaceAll('"', '""')}"`;
}
