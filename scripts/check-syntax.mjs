#!/usr/bin/env node
// 对 apps/*/src 与 scripts 下的所有 .mjs 做语法检查，新增文件会自动纳入，不需要维护清单。
import { execFileSync } from "node:child_process";
import { readdir } from "node:fs/promises";
import { join, relative, resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const targets = ["apps/bridge/src", "apps/relay/src", "deploy", "scripts"];
const files = [];

async function walk(directory) {
  let entries;
  try {
    entries = await readdir(directory, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries) {
    if (entry.name === "node_modules" || entry.name.startsWith(".")) continue;
    const full = join(directory, entry.name);
    if (entry.isDirectory()) await walk(full);
    else if (entry.name.endsWith(".mjs")) files.push(full);
  }
}

for (const target of targets) await walk(join(root, target));
files.sort();

let failed = 0;
for (const file of files) {
  try {
    execFileSync(process.execPath, ["--check", file], { stdio: "pipe" });
    console.log(`ok   ${relative(root, file)}`);
  } catch (error) {
    failed++;
    console.error(`fail ${relative(root, file)}`);
    console.error(String(error.stderr || error.message).trim());
  }
}

if (failed > 0) {
  console.error(`\n${failed} 个文件语法检查失败`);
  process.exit(1);
}
console.log(`\n${files.length} 个文件语法检查通过`);
