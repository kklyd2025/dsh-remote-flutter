import test from "node:test";
import assert from "node:assert/strict";
import { access, readFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Config, name as pluginName } from "../apps/bridge/src/host-plugin.mjs";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../apps/bridge");
const manifest = JSON.parse(await readFile(resolve(root, "package.json"), "utf8"));

test("Bridge 包清单可作为公开 DSH 插件安装", async () => {
  assert.notEqual(manifest.private, true);
  assert.equal(manifest.main, "./src/host-plugin.mjs");
  assert.equal(manifest.dsh?.bundle?.patch, "./cordis.patch.yml");
  assert.equal(manifest.publishConfig?.access, "public");
  assert.match(manifest.dependencies?.["@deepseek-ai/schemastery"] || "", /^\^3\./);
  assert.match(manifest.engines?.dsh || "", /<0\.3\.0/);
  for (const path of [
    manifest.main,
    manifest.exports["./client"],
    manifest.dsh.bundle.patch,
    manifest.exports["./icon"],
    manifest.exports["./package.json"],
    "./distribution.json",
    "./README.md"
  ]) {
    await access(resolve(root, path));
  }
});

test("Bridge 使用手机端鲸鱼图标，只给桌面图标加圆角", async () => {
  const icon = resolve(root, manifest.icon);
  assert.equal(icon, resolve(root, manifest.exports["./icon"]));
  assert.ok(manifest.files.includes(manifest.icon));
  const mobile = await readFile(resolve(root, "../mobile/assets/brand.svg"), "utf8");
  const desktop = await readFile(icon, "utf8");
  assert.equal(desktop.replace(' rx="86"', "").replaceAll("\r\n", "\n"), mobile.replaceAll("\r\n", "\n"));
});

test("Bridge 插件列表元数据提供 DSH 支持的中英日本地化", async () => {
  const expected = {
    zh: "DSH 远程连接",
    en: "DSH Remote",
    ja: "DSH リモート接続",
  };
  for (const [language, title] of Object.entries(expected)) {
    const locale = JSON.parse(await readFile(resolve(root, `locale/${language}.json`), "utf8"));
    assert.equal(locale.meta.title, title);
    assert.equal(typeof locale.meta.description, "string");
    assert.ok(locale.meta.description.length > 10);
    assert.deepEqual(Object.keys(locale.meta).sort(), ["description", "title"]);
  }
  assert.equal(manifest.exports["./locale/*.json"], "./locale/*.json");
});

test("Bridge 提供 DSH 插件详情页配置卡片", async () => {
  assert.equal(manifest.dsh?.client?.platform, "web");
  assert.equal(manifest.dsh?.client?.immediately, true);
  assert.ok(manifest.dsh?.client?.inject?.includes("@deepseek-ai/dsh-client-ui-plugin-manager"));
  const client = await readFile(resolve(root, "client.js"), "utf8");
  assert.match(client, /plugins\.bundle\.config/);
  assert.match(client, /key:\s*PACKAGE_ID/);
  assert.doesNotMatch(client, /whileServed/);
  assert.match(client, /action:\s*"configure"/);
  assert.match(client, /const primaryFields = \[\["relayUrl", "text"\]\]/);
  assert.match(client, /HTTPS 配对地址会自动推导/);
  assert.match(client, /局域网直连/);
  assert.match(client, /pairing\.qr\.path/);
  assert.doesNotMatch(client, /copilot-relay/);
  assert.match(client, /config\.relayHttpUrl = ""/);
  assert.match(client, /data-dsh-remote-pairing/);
  assert.match(client, /\/dsh-remote\/status\.json/);
  assert.match(client, /刷新配对码/);
  assert.match(client, /relayUrl/);
  assert.match(client, /statusPort/);
});

test("Bridge bundle patch 注册自身插件行且不携带用户身份或密钥", async () => {
  const patch = await readFile(resolve(root, "cordis.patch.yml"), "utf8");
  const distribution = JSON.parse(await readFile(resolve(root, "distribution.json"), "utf8"));
  assert.match(patch, /name:\s*['"]@dsh-remote\/bridge['"]/);
  assert.match(patch, /id:\s*dsh-remote-bridge/);
  if (distribution.relayUrl) {
    const endpoint = new URL(distribution.relayUrl);
    assert.equal(endpoint.protocol, "wss:");
    assert.equal(endpoint.pathname, "/ws");
    assert.equal(distribution.relayHttpUrl, "https://" + endpoint.host);
  } else {
    assert.ok(!distribution.relayHttpUrl);
  }
  assert.equal(/bridgeToken|adminToken|deviceId:\s*\S/.test(patch), false);
});

test("Bridge 导出可供 DSH Plugins 页面使用的真实配置 Schema", () => {
  assert.equal(pluginName, "dsh-remote-bridge");
  const config = Config({
    relayUrl: "wss://relay.example.com/ws",
    workspace: "D:\\repo",
    reconnectDelayMs: 1500,
  });
  assert.equal(config.relayUrl, "wss://relay.example.com/ws");
  assert.equal(config.workspace, "D:\\repo");
  assert.equal(config.reconnectDelayMs, 1500);
  assert.match(JSON.stringify(Config.toJSON()), /"role":"secret"/);
  assert.throws(() => Config({ reconnectDelayMs: 100 }), /250|greater|minimum/i);
  assert.throws(() => Config({ reconnectDelayMs: "fast" }), /number/i);
});
