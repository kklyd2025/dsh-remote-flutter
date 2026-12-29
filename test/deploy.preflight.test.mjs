import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parseEnvFile, validateDeploymentConfig } from "../deploy/preflight.mjs";

const STATE_KEY = Buffer.alloc(32, 7).toString("base64url");

test("生产 env 解析支持引号、export、行尾注释且不展开秘密", () => {
  const parsed = parseEnvFile(`
    # comment
    export RELAY_DOMAIN="relay.example.com"
    RELAY_ADMIN_TOKEN='literal-$-secret' # keep literal
    EMPTY=
  `);
  assert.deepEqual(parsed, {
    RELAY_DOMAIN: "relay.example.com",
    RELAY_ADMIN_TOKEN: "literal-$-secret",
    EMPTY: ""
  });
});

test("完整 Relay、FCM 与 APNs 配置通过生产 preflight", async (t) => {
  const deployDir = await mkdtemp(join(tmpdir(), "dsh-preflight-"));
  t.after(() => rm(deployDir, { recursive: true, force: true }));
  await mkdir(join(deployDir, "secrets"));
  await writeFile(join(deployDir, "secrets", "firebase.json"), JSON.stringify({
    project_id: "dsh-prod",
    client_email: "relay@dsh-prod.iam.gserviceaccount.com",
    private_key: "-----BEGIN PRIVATE KEY-----\nsecret\n-----END PRIVATE KEY-----"
  }));
  await writeFile(join(deployDir, "secrets", "AuthKey_TEST.p8"), "-----BEGIN PRIVATE KEY-----\nsecret\n-----END PRIVATE KEY-----\n");

  const result = validateDeploymentConfig({
    RELAY_DOMAIN: "relay.example.com",
    RELAY_ADMIN_TOKEN: "a".repeat(48),
    RELAY_BRIDGE_TOKEN: "b".repeat(48),
    RELAY_STATE_KEY: STATE_KEY,
    FCM_PROJECT_ID: "dsh-prod",
    FCM_SERVICE_ACCOUNT_FILE: "/run/secrets/firebase.json",
    APNS_KEY_FILE: "/run/secrets/AuthKey_TEST.p8",
    APNS_KEY_ID: "ABC1234567",
    APNS_TEAM_ID: "TEAM123456",
    APNS_TOPIC: "com.example.dshremote"
  }, { deployDir });

  assert.equal(result.ok, true, result.errors.join("\n"));
  assert.deepEqual(result.push, { fcm: true, apns: true });
  assert.deepEqual(result.warnings, []);
});

test("preflight 拒绝占位域名、弱密钥、残缺 provider 配置与错误数值", () => {
  const result = validateDeploymentConfig({
    RELAY_DOMAIN: "relay.example.com/path",
    RELAY_ADMIN_TOKEN: "replace-with-secret",
    RELAY_BRIDGE_TOKEN: "tiny",
    FCM_PROJECT_ID: "project-only",
    APNS_KEY_ID: "SHORT",
    RELAY_RATE_LIMIT: "zero",
    RELAY_MAX_SESSIONS_PER_DEVICE: "0"
  });

  assert.equal(result.ok, false);
  assert.match(result.errors.join("\n"), /RELAY_DOMAIN/);
  assert.match(result.errors.join("\n"), /RELAY_ADMIN_TOKEN/);
  assert.match(result.errors.join("\n"), /RELAY_BRIDGE_TOKEN/);
  assert.match(result.errors.join("\n"), /RELAY_STATE_KEY/);
  assert.match(result.errors.join("\n"), /FCM_PROJECT_ID/);
  assert.match(result.errors.join("\n"), /APNS_KEY_FILE/);
  assert.match(result.errors.join("\n"), /RELAY_RATE_LIMIT/);
  assert.match(result.errors.join("\n"), /RELAY_MAX_SESSIONS_PER_DEVICE/);
});

test("未配置推送只警告，不阻止先部署 Relay 主链路", () => {
  const result = validateDeploymentConfig({
    RELAY_DOMAIN: "relay.example.com",
    RELAY_ADMIN_TOKEN: "x".repeat(48),
    RELAY_STATE_KEY: STATE_KEY
  });
  assert.equal(result.ok, true);
  assert.equal(result.warnings.length, 1);
  assert.deepEqual(result.push, { fcm: false, apns: false });
});
