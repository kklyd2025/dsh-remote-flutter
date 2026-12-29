import { mkdir, appendFile, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";

export class HistoryStore {
  constructor(root = join(homedir(), ".dsh-remote", "history")) { this.root = root; }
  path(sessionId) { return join(this.root, `${String(sessionId).replace(/[^a-zA-Z0-9._-]/g, "_")}.jsonl`); }

  async append(sessionId, entry) {
    await mkdir(this.root, { recursive: true });
    await appendFile(this.path(sessionId), `${JSON.stringify({ at: Date.now(), ...entry })}\n`, "utf8");
  }

  async read(sessionId, limit = 1000) {
    try {
      const text = await readFile(this.path(sessionId), "utf8");
      return text.split(/\r?\n/).filter(Boolean).slice(-limit).flatMap((line) => {
        try { return [JSON.parse(line)]; } catch { return []; }
      });
    } catch (error) {
      if (error.code === "ENOENT") return [];
      throw error;
    }
  }
}
