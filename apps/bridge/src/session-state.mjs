import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export class SessionState {
  constructor(file = join(homedir(), ".dsh-remote", "sessions.json")) { this.file = file; this.data = undefined; this.writing = Promise.resolve(); }
  async load() {
    if (this.data) return this.data;
    try { this.data = JSON.parse(await readFile(this.file, "utf8")); } catch { this.data = {}; }
    return this.data;
  }
  async get(sessionId) { return (await this.load())[sessionId] || {}; }
  async update(sessionId, patch) {
    const data = await this.load();
    data[sessionId] = { ...(data[sessionId] || {}), ...patch, updatedAt: Date.now() };
    this.writing = this.writing.then(async () => {
      await mkdir(dirname(this.file), { recursive: true });
      const temporary = `${this.file}.tmp`;
      await writeFile(temporary, JSON.stringify(data, null, 2), "utf8");
      await rename(temporary, this.file);
    });
    await this.writing;
    return data[sessionId];
  }
}
