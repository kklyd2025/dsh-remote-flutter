import { mkdir, open, readdir, readFile, realpath, stat } from "node:fs/promises";
import { spawn } from "node:child_process";
import { basename, dirname, extname, relative, resolve, sep } from "node:path";

const ignored = new Set([".git", "node_modules", ".dart_tool", "build", "Library", "Temp", "obj", "bin", ".dsh-remote"]);
const imageTypes = new Map([[".png", "image/png"], [".jpg", "image/jpeg"], [".jpeg", "image/jpeg"], [".gif", "image/gif"], [".webp", "image/webp"]]);
export const DIFF_MAX_BYTES = 2 * 1024 * 1024;
export const FILE_MAX_BYTES = 10 * 1024 * 1024;
// 完整段必须是 3 的倍数，客户端可直接拼接 Base64，不需要对每段重编码。
const PART_BYTES = 384 * 1024;
const fileRevision = info => [info.size,info.mtimeMs,info.ctimeMs,info.ino].join("-");
const changedFile = () => Object.assign(new Error("传输期间文件发生变化，请重试"), {code:"file-changed"});

export const pathInside = (root, target) => {
  const rootPath = resolve(root);
  const targetPath = resolve(target);
  const rootKey = process.platform === "win32" ? rootPath.toLowerCase() : rootPath;
  const targetKey = process.platform === "win32" ? targetPath.toLowerCase() : targetPath;
  return targetKey === rootKey || targetKey.startsWith(`${rootKey}${sep}`);
};

export const defaultWorktreeRoot = (root) =>
  resolve(process.env.DSH_REMOTE_WORKTREE_ROOT || dirname(resolve(root)), `${basename(resolve(root))}-worktrees`);

export class Workspace {
  constructor(root, { worktreeRoot } = {}) {
    this.root = resolve(root);
    this.worktreeRoot = resolve(worktreeRoot || defaultWorktreeRoot(this.root));
  }
  allowsRoot(candidate) {
    return pathInside(this.root, candidate) || pathInside(this.worktreeRoot, candidate);
  }
  resolvePath(input = ".") {
    const target = resolve(this.root, input);
    if (!pathInside(this.root, target)) throw Object.assign(new Error("Path is outside the workspace"), { code: "path-outside-workspace" });
    return target;
  }
  async resolveExistingPath(input = ".") {
    const target = this.resolvePath(input);
    const [realRoot, realTarget] = await Promise.all([realpath(this.root), realpath(target)]);
    if (!pathInside(realRoot, realTarget)) {
      throw Object.assign(new Error("Symbolic link points outside the workspace"), { code: "path-outside-workspace" });
    }
    return realTarget;
  }
  relative(target) { return relative(this.root, target).replaceAll("\\", "/") || "."; }

  async list(path = ".") {
    const target = await this.resolveExistingPath(path);
    const entries = await readdir(target, { withFileTypes: true });
    return Promise.all(entries.filter((item) => !ignored.has(item.name) && !item.isSymbolicLink()).sort((a, b) => Number(b.isDirectory()) - Number(a.isDirectory()) || a.name.localeCompare(b.name)).map(async (item) => {
      const full = resolve(target, item.name);
      const info = await stat(full);
      return { name: item.name, path: this.relative(full), directory: item.isDirectory(), bytes: info.size, modifiedAt: info.mtimeMs };
    }));
  }

  async read(path, { includeBinary = false, parts = false, offset = 0, revision } = {}) {
    const target = await this.resolveExistingPath(path);
    const info = await stat(target);
    if (!info.isFile()) throw Object.assign(new Error("Not a file"), { code: "not-a-file" });
    if (info.size > FILE_MAX_BYTES) throw Object.assign(new Error("File is larger than 10 MiB"), { code: "file-too-large" });
    const extension = extname(target).toLowerCase();
    const mediaType = imageTypes.get(extension);
    if (parts && includeBinary && (info.size > PART_BYTES || offset !== 0)) {
      if (!Number.isSafeInteger(offset) || offset < 0 || offset % PART_BYTES || offset >= info.size ||
        (offset && revision !== fileRevision(info))) throw changedFile();
      const handle = await open(target, "r");
      try {
        const data = Buffer.alloc(Math.min(PART_BYTES, info.size - offset));
        const { bytesRead } = await handle.read(data, 0, data.length, offset);
        if (bytesRead !== data.length || fileRevision(await handle.stat()) !== fileRevision(info)) throw changedFile();
        const part = { offset, revision: fileRevision(info), partBytes: bytesRead, data: data.toString("base64") };
        if (offset) return part;
        const kind = mediaType ? "image" : extension === ".xlsx" || data.includes(0) ? "binary" : "text";
        return { ...part, path: this.relative(target), kind, bytes: info.size,
          ...(kind === "text" ? { language: extension === ".lua" ? "lua" : languageFor(target) } :
            { mediaType: mediaType || (extension === ".xlsx" ? "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" : "application/octet-stream") }) };
      } finally { await handle.close(); }
    }
    const data = await readFile(target);
    if (mediaType) return { path: this.relative(target), kind: "image", mediaType, data: data.toString("base64"), bytes: data.length };
    if (data.includes(0) || extension === ".xlsx") {
      // 留出两层 Base64 及加密信封的空间，避免超出 Relay 的 16 MiB 帧限制。
      const result = { path: this.relative(target), kind: "binary", bytes: data.length };
      if (includeBinary && data.length <= 8 * 1024 * 1024) {
        result.mediaType = extension === ".xlsx" ? "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" : "application/octet-stream";
        result.data = data.toString("base64");
      }
      return result;
    }
    return { path: this.relative(target), kind: "text", text: data.toString("utf8"), bytes: data.length, language: extension === ".lua" ? "lua" : languageFor(target) };
  }

  async search(query, path = ".", limit = 200, namesOnly = false) {
    const needle = String(query).toLowerCase();
    if (!needle) return [];
    const output = [];
    const walk = async (directory) => {
      if (output.length >= limit) return;
      for (const entry of await readdir(directory, { withFileTypes: true })) {
        if (ignored.has(entry.name) || entry.isSymbolicLink()) continue;
        const full = resolve(directory, entry.name);
        if ((namesOnly ? this.relative(full) : entry.name).toLowerCase().includes(needle) && (!namesOnly || !entry.isDirectory())) output.push({ path: this.relative(full), directory: entry.isDirectory(), match: "name" });
        if (entry.isDirectory()) await walk(full);
        else if (!namesOnly && output.length < limit) {
          const info = await stat(full);
          if (info.size <= 512_000) {
            const data = await readFile(full);
            if (!data.includes(0)) {
              const lines = data.toString("utf8").split(/\r?\n/);
              for (let index = 0; index < lines.length && output.length < limit; index++) {
                if (lines[index].toLowerCase().includes(needle)) output.push({ path: this.relative(full), line: index + 1, preview: lines[index].trim().slice(0, 240), match: "content" });
              }
            }
          }
        }
        if (output.length >= limit) return;
      }
    };
    await walk(await this.resolveExistingPath(path));
    return output;
  }

  async attachmentPath(filename) {
    const directory = this.resolvePath(".dsh-remote/attachments");
    await mkdir(directory, { recursive: true });
    const [realRoot, realDirectory] = await Promise.all([realpath(this.root), realpath(directory)]);
    if (!pathInside(realRoot, realDirectory)) {
      throw Object.assign(new Error("Attachment directory points outside the workspace"), { code: "path-outside-workspace" });
    }
    return resolve(realDirectory, filename);
  }

  git(args, { maxBytes = 0, okCodes = [0] } = {}) {
    return new Promise((resolvePromise, reject) => {
      const child = spawn("git", ["-C", this.root, ...args], { windowsHide: true, shell: false });
      const stdout = []; const stderr = [];
      let bytes = 0;
      let truncated = false;
      child.stdout.on("data", (chunk) => {
        if (maxBytes && bytes + chunk.length > maxBytes) {
          // 达到上限即停掉 git，避免把超大 diff 全量读进内存。
          const rest = chunk.subarray(0, Math.max(0, maxBytes - bytes));
          if (rest.length) stdout.push(rest);
          bytes = maxBytes;
          truncated = true;
          child.kill();
          return;
        }
        bytes += chunk.length;
        stdout.push(chunk);
      });
      child.stderr.on("data", (chunk) => stderr.push(chunk));
      child.once("error", reject);
      // 用 close 而不是 exit：close 在 stdio 也关闭后才触发，Windows 上被杀掉的 git
      // 不会残留句柄，避免调用方紧接着删目录时撞 EBUSY。
      child.once("close", (code) => {
        const text = Buffer.concat(stdout).toString("utf8");
        if (truncated) return resolvePromise({ text, truncated: true });
        if (okCodes.includes(code)) return resolvePromise({ text, truncated: false });
        reject(Object.assign(new Error(Buffer.concat(stderr).toString("utf8") || `git exited ${code}`), { code: "git-error" }));
      });
    });
  }

  async changes() {
    const { text } = await this.git(["status", "--porcelain=v1", "-z", "--untracked-files=all"]);
    const rows = text.split("\0");
    const output = [];
    for (let index = 0; index < rows.length; index++) {
      const row = rows[index];
      if (!row) continue;
      const status = row.slice(0, 2);
      const item = { status, path: row.slice(3) };
      // porcelain -z 把 rename/copy 的原路径放在下一条 NUL 字段中。
      if (/[RC]/.test(status) && rows[index + 1]) item.oldPath = rows[++index];
      output.push(item);
    }
    return output;
  }

  // 同时覆盖未暂存、已暂存和未跟踪文件；超过 2 MiB 截断并置 truncated。
  async diff(path, { maxBytes = DIFF_MAX_BYTES } = {}) {
    if (path) this.resolvePath(path);
    const changes = await this.changes();
    const untracked = changes
      .filter((item) => item.status === "??" && (!path || item.path === path))
      .map((item) => item.path);
    // Limiting diff to the destination alone turns a rename into an addition.
    const rename = path && changes.find(item => item.path === path && item.status.includes("R"));
    const paths = rename?.oldPath ? [rename.oldPath, path] : path ? [path] : [];
    const pathArgs = paths.length ? ["--", ...paths.map(name => `:(literal)${name}`)] : [];
    let tracked;
    try {
      await this.git(["rev-parse", "--verify", "HEAD"]);
      tracked = await this.git(["diff", "HEAD", "--no-ext-diff", "--unified=3", ...pathArgs], { maxBytes });
    } catch (error) {
      if (error?.code !== "git-error") throw error;
      // 新仓库还没有 HEAD：分别读取 index 与工作树。
      const staged = await this.git(["diff", "--cached", "--no-ext-diff", "--unified=3", ...pathArgs], { maxBytes });
      if (staged.truncated) return staged;
      const remaining = Math.max(0, maxBytes - Buffer.byteLength(staged.text, "utf8"));
      const unstaged = remaining
        ? await this.git(["diff", "--no-ext-diff", "--unified=3", ...pathArgs], { maxBytes: remaining })
        : { text: "", truncated: true };
      tracked = { text: `${staged.text}${unstaged.text}`, truncated: unstaged.truncated };
    }
    if (tracked.truncated) return tracked;
    let text = tracked.text;
    for (const candidate of untracked) {
      const target = await this.resolveExistingPath(candidate);
      const info = await stat(target);
      if (!info.isFile()) continue;
      const remaining = Math.max(0, maxBytes - Buffer.byteLength(text, "utf8"));
      if (!remaining) return { text, truncated: true };
      const item = await this.git([
        "diff", "--no-index", "--no-ext-diff", "--unified=3", "--", "/dev/null", this.relative(target)
      ], { maxBytes: remaining, okCodes: [0, 1] });
      text += item.text;
      if (item.truncated) return { text, truncated: true };
    }
    return { text, truncated: false };
  }

  async createWorktree(name, base = "HEAD") {
    const slug = String(name).trim().replace(/[^a-zA-Z0-9._-]+/g, "-").replace(/^-+|-+$/g, "");
    if (!slug) throw Object.assign(new Error("Worktree name is invalid"), { code: "worktree-name-invalid" });
    const baseRef = String(base || "HEAD").trim();
    if (baseRef.length > 200 || !/^[a-zA-Z0-9][a-zA-Z0-9._/@{}~^:+-]*$/.test(baseRef)) {
      throw Object.assign(new Error("Worktree base ref is invalid"), { code: "worktree-base-invalid" });
    }
    try {
      await this.git(["rev-parse", "--verify", `${baseRef}^{commit}`]);
    } catch {
      throw Object.assign(new Error("Worktree base ref does not resolve to a commit"), { code: "worktree-base-not-found" });
    }
    const worktreeRoot = this.worktreeRoot;
    const target = resolve(worktreeRoot, slug);
    const rootKey = process.platform === "win32" ? worktreeRoot.toLowerCase() : worktreeRoot;
    const targetKey = process.platform === "win32" ? target.toLowerCase() : target;
    if (!targetKey.startsWith(`${rootKey}${sep}`)) throw Object.assign(new Error("Invalid worktree target"), { code: "worktree-path-invalid" });
    const branch = `dsh-remote/${slug}`;
    await this.git(["worktree", "add", "-b", branch, target, baseRef]);
    return { path: target, branch, base: baseRef };
  }
}

function languageFor(path) {
  return ({ ".dart": "dart", ".js": "javascript", ".mjs": "javascript", ".ts": "typescript", ".tsx": "tsx", ".jsx": "jsx", ".cs": "csharp", ".py": "python", ".json": "json", ".yaml": "yaml", ".yml": "yaml", ".md": "markdown", ".html": "html", ".css": "css", ".cpp": "cpp", ".h": "cpp", ".java": "java", ".kt": "kotlin", ".swift": "swift", ".rs": "rust", ".go": "go", ".sh": "shell", ".ps1": "powershell" })[extname(path).toLowerCase()] || "text";
}
