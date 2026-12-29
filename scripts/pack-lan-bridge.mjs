// Build a self-contained plugin without reading or changing the local distribution.
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const source = join(root, "apps", "bridge");
const output = join(root, "dist");
const temp = join(root, ".tooling", "temp");
const npm = process.env.npm_execpath;
if (!npm) throw new Error("Use npm run bridge:pack:lan");
mkdirSync(temp, { recursive: true });
mkdirSync(output, { recursive: true });
const stage = mkdtempSync(join(temp, "bridge-lan-"));
const manifest = dir => JSON.parse(readFileSync(join(dir, "package.json"), "utf8"));

try {
  const pkg = manifest(source);
  for (const name of ["src", "locale", "docs", "README.md", "icon.svg", "client.js", "cordis.patch.yml"]) {
    cpSync(join(source, name), join(stage, name), { recursive: true });
  }
  writeFileSync(join(stage, "distribution.json"), '{"relayUrl":"","relayHttpUrl":""}\n');
  // Use the versions actually installed by the workspace lockfile, including transitive runtime dependencies.
  const included = new Set();
  function bundle(name) {
    if (included.has(name)) return;
    included.add(name);
    const path = join(root, "node_modules", name);
    const dep = manifest(path);
    cpSync(path, join(stage, "node_modules", name), { recursive: true });
    for (const child of Object.keys(dep.dependencies ?? {})) bundle(child);
  }
  for (const name of Object.keys(pkg.dependencies)) bundle(name);
  pkg.bundledDependencies = Object.keys(pkg.dependencies);
  writeFileSync(join(stage, "package.json"), JSON.stringify(pkg, null, 2) + "\n");
  execFileSync(process.execPath, [
    npm, "pack", "--offline", "--ignore-scripts", "--silent", "--pack-destination", output,
  ], { cwd: stage, stdio: "inherit" });
} finally {
  if (dirname(realpathSync(stage)) !== realpathSync(temp)) throw new Error("Invalid build directory");
  rmSync(stage, { recursive: true, force: true });
}
