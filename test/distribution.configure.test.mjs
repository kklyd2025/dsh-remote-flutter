import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { configureDistribution, validateDistributionEndpoints } from "../scripts/configure-distribution.mjs";

test("发行配置同时注入 Bridge 与移动端且不输出未提供的推送秘密", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-distribution-"));
  await configureDistribution({
    DSH_RELAY_HTTP_URL: "https://relay.example.com/",
    DSH_RELAY_WS_URL: "wss://relay.example.com/ws",
    DSH_FIREBASE_PROJECT_ID: "project-id",
    DSH_IOS_PUSH_PROVIDER: "APNS",
  }, root);
  const bridge = JSON.parse(await readFile(join(root, "apps/bridge/distribution.json"), "utf8"));
  const mobile = JSON.parse(await readFile(join(root, ".release/mobile-defines.json"), "utf8"));
  assert.deepEqual(bridge, {
    relayHttpUrl: "https://relay.example.com",
    relayUrl: "wss://relay.example.com/ws",
  });
  assert.equal(mobile.DSH_RELAY_HTTP_URL, bridge.relayHttpUrl);
  assert.equal(mobile.DSH_RELAY_WS_URL, bridge.relayUrl);
  assert.equal(mobile.DSH_FIREBASE_PROJECT_ID, "project-id");
  assert.equal(mobile.DSH_IOS_PUSH_PROVIDER, "apns");
  assert.equal("DSH_FIREBASE_API_KEY" in mobile, false);
});

test("发行配置拒绝明文、跨主机、非标准路径与 URL 凭据", () => {
  assert.throws(() => validateDistributionEndpoints("http://relay.example.com", "ws://relay.example.com/ws"), /HTTPS\/WSS/);
  assert.throws(() => validateDistributionEndpoints("https://relay.example.com", "wss://evil.example.com/ws"), /同一 Relay/);
  assert.throws(() => validateDistributionEndpoints("https://relay.example.com/api", "wss://relay.example.com/ws"), /根地址/);
  assert.throws(() => validateDistributionEndpoints("https://user:secret@relay.example.com", "wss://relay.example.com/ws"), /用户名或密码/);
});

test("发行配置拒绝未知 iOS 推送提供方", async () => {
  const root = await mkdtemp(join(tmpdir(), "dsh-distribution-provider-"));
  await assert.rejects(configureDistribution({
    DSH_RELAY_HTTP_URL: "https://relay.example.com",
    DSH_RELAY_WS_URL: "wss://relay.example.com/ws",
    DSH_IOS_PUSH_PROVIDER: "unknown",
  }, root), /apns 或 fcm/);
});
