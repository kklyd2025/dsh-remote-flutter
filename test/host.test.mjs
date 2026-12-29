import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { clearRejectedBridgeCredential, clientFrameAllowed, createPairingUri, currentPairingWasConsumed, ensureBridgeCredential, loadOrCreateDeviceIdentity, relayReconnectDelay, resolveHostConfig, startHost, validateHostRelayEndpoints } from "../apps/bridge/src/host.mjs";
import hostPlugin, { apply as hostPluginApply, status as hostPluginStatus } from "../apps/bridge/src/host-plugin.mjs";
import { desktopProviderPatch } from "../apps/bridge/src/host.mjs";

test("ACP 自动读取桌面服务商和模型变化，排除明文凭据、权限及其他插件", () => {
  const source = name => JSON.stringify([
    {id:"permissions",config:{access:"forbidden"}},
    {id:"llm-pi-ai",config:{providers:{
      opencode:{api:"openai-completions",baseURL:"https://example.com/v1",apiKeyEnv:"MY_API_KEY",
        apiKey:"forbidden",headers:{Authorization:"forbidden","x-opencode-session":"desktop"},
        models:[{id:name,input:["text"],headers:{Authorization:"forbidden"}}]},
      other:{baseURL:"https://example.com/?key=forbidden",api:"test",apiKeyEnv:"OTHER",models:[{id:"x"}]}
    }}}
  ]);
  for (const id of ["model-a","model-b"]) {
    const patch = desktopProviderPatch(source(id));
    assert.equal(patch[0].config.providers.opencode.models[0].id,id);
    assert.equal(patch[0].config.providers.opencode.apiKeyEnv,"MY_API_KEY");
    assert.doesNotMatch(JSON.stringify(patch),/forbidden/);
  }
  assert.equal(desktopProviderPatch("[]"),null);
  assert.throws(() => desktopProviderPatch("!!js function() {}"));
});

test("DSH Host 插件提供 Loader 标准默认入口", () => {
  assert.equal(hostPlugin, hostPluginApply);
  assert.deepEqual(hostPluginStatus(), { state: "stopped", instances: [] });
});

test("DSH Loader effect 卸载插件时关闭实例并清理状态", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-plugin-lifecycle-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  let dispose;
  const ctx = {
    logger: { info() {} },
    effect(setup) { dispose = setup(); }
  };
  const host = hostPluginApply(ctx, {
    _useDistribution: false,
    lanEnabled: false,
    relayUrl: "",
    deviceId: "plugin-lifecycle-pc",
    workspace: directory,
    e2eeFile: join(directory, "e2ee.json"),
    configFile: join(directory, "host.json")
  });
  assert.equal(hostPluginStatus().instances.some((item) => item.deviceId === "plugin-lifecycle-pc"), true);
  assert.equal(host.status().state, "needs_configuration");
  assert.equal(typeof dispose, "function");
  await dispose();
  assert.equal(hostPluginStatus().instances.some((item) => item.deviceId === "plugin-lifecycle-pc"), false);
});

test("DSH 插件注册同源配对状态接口并支持刷新配对码", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-status-route-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const disposers = [];
  let route;
  const ctx = {
    logger: { info() {} },
    effect(setup) { disposers.push(setup()); },
    inject(names, setup) {
      assert.deepEqual(names, ["webServer"]);
      setup({
        effect(register) { disposers.push(register()); },
        webServer: {
          register(value) {
            route = value;
            return () => {};
          },
        },
      });
    },
  };
  hostPluginApply(ctx, {
    _useDistribution: false,
    lanEnabled: false,
    relayUrl: "",
    deviceId: "plugin-status-pc",
    workspace: directory,
    e2eeFile: join(directory, "e2ee.json"),
    configFile: join(directory, "host.json"),
  });
  assert.equal(route.kind, "exact");
  assert.equal(route.path, "/dsh-remote/status.json");

  const invoke = async (method, payload = "") => {
    let statusCode;
    let headers;
    let body = "";
    const request = {
      method,
      on(event, callback) {
        if (event === "data" && payload) queueMicrotask(() => callback(Buffer.from(payload)));
        if (event === "end") queueMicrotask(callback);
        return this;
      },
      destroy() {},
    };
    await route.handler(request, {
      writeHead(code, values) { statusCode = code; headers = values; },
      end(value = "") { body += value; },
    });
    return { statusCode, headers, body };
  };
  const get = await invoke("GET");
  assert.equal(get.statusCode, 200);
  assert.equal(get.headers["cache-control"], "no-store");
  assert.equal(JSON.parse(get.body).deviceId, "plugin-status-pc");
  assert.equal((await invoke("POST")).statusCode, 200);
  const configured = await invoke("POST", JSON.stringify({
    action: "configure",
    config: { deviceName: "配置后的电脑", reconnectDelayMs: 2000, statusPort: 49731 },
  }));
  assert.equal(configured.statusCode, 200);
  assert.equal(JSON.parse(configured.body).config.deviceName, "配置后的电脑");
  assert.equal(JSON.parse(readFileSync(join(directory, "host.json"), "utf8")).reconnectDelayMs, 2000);
  assert.equal((await invoke("DELETE")).statusCode, 405);

  for (const dispose of disposers.reverse()) await dispose?.();
});

test("Bridge 客户端帧策略禁止 E2EE 会话降级为明文", () => {
  assert.equal(clientFrameAllowed({ secure: true }, "sealed"), true);
  assert.equal(clientFrameAllowed({ secure: true }, "command"), false);
  assert.equal(clientFrameAllowed({ legacy: true }, "command"), true);
  assert.equal(clientFrameAllowed({ legacy: true }, "sealed"), false);
  assert.equal(clientFrameAllowed({}, "command"), false);
});

test("Bridge 只响应当前一次性配对码的消费通知", () => {
  const current = { code: "CURRENT123" };
  assert.equal(currentPairingWasConsumed(current, { type: "pairing.consumed", code: "CURRENT123" }), true);
  assert.equal(currentPairingWasConsumed(current, { type: "pairing.consumed", code: "STALE12345" }), false);
  assert.equal(currentPairingWasConsumed(null, { type: "pairing.consumed", code: "CURRENT123" }), false);
  assert.equal(currentPairingWasConsumed(current, { type: "pairing.created", code: "CURRENT123" }), false);
});

test("Bridge 配对二维码绑定本机 E2EE 公钥而不是依赖 Relay 回显", () => {
  const key = "BAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE";
  const uri = new URL(createPairingUri({
    relayHttp: "https://relay.example.com",
    relayWs: "wss://relay.example.com/ws",
    code: "ABC12345",
    bridgePublicKey: key
  }));
  assert.equal(uri.protocol, "dsh-remote:");
  assert.equal(uri.hostname, "pair");
  assert.equal(uri.searchParams.get("code"), "ABC12345");
  assert.equal(uri.searchParams.get("key"), key);
});

test("Relay 重连使用有上限的指数退避与抖动", () => {
  assert.equal(relayReconnectDelay(1500, 0, () => 0), 750);
  assert.equal(relayReconnectDelay(1500, 1, () => 1), 3000);
  assert.equal(relayReconnectDelay(1500, 4, () => 1), 24000);
  assert.equal(relayReconnectDelay(1500, 8, () => 1), 30000);
  assert.equal(relayReconnectDelay(10, 0, () => 0), 250);
});

test("Bridge 注册只向同源加密 Relay 发送恢复密钥", () => {
  assert.deepEqual(validateHostRelayEndpoints(
    "wss://relay.example.com/ws",
    "https://relay.example.com"
  ), {
    relayUrl: "wss://relay.example.com/ws",
    relayHttpUrl: "https://relay.example.com"
  });
  assert.deepEqual(validateHostRelayEndpoints(
    "ws://127.0.0.1:8787/ws",
    "http://127.0.0.1:8787"
  ), {
    relayUrl: "ws://127.0.0.1:8787/ws",
    relayHttpUrl: "http://127.0.0.1:8787"
  });
  assert.throws(() => validateHostRelayEndpoints(
    "wss://relay.example.com/ws",
    "https://evil.example.com"
  ), /同一主机/);
  assert.throws(() => validateHostRelayEndpoints(
    "ws://192.168.1.20:8787/ws",
    "http://192.168.1.20:8787"
  ), /HTTPS\/WSS/);
  assert.throws(() => validateHostRelayEndpoints(
    "wss://relay.example.com/other",
    "https://relay.example.com"
  ), /\/ws/);
  assert.throws(() => validateHostRelayEndpoints(
    "wss://user:secret@relay.example.com/ws",
    "https://relay.example.com"
  ), /用户名或密码/);
});

test("未注入托管 Relay 时插件明确等待配置且不启动 ACP", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-unconfigured-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const logs = [];
  const config = resolveHostConfig({
    _useDistribution: false,
    lanEnabled: false,
    relayUrl: "",
    deviceId: "pc-unconfigured",
    workspace: directory,
    e2eeFile: join(directory, "e2ee.json"),
    configFile: join(directory, "host.json"),
    log: (message) => logs.push(message)
  }, {});
  const host = startHost(config);
  t.after(() => host.stop());
  assert.equal(host.status().state, "needs_configuration");
  assert.equal(host.status().acp, "stopped");
  assert.equal(host.acp.running, false);
  assert.equal(logs.some((message) => message.includes("needs_configuration")), true);
});

test("设备身份首次生成后跨启动保持不变", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-identity-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, "nested", "identity.json");
  const first = loadOrCreateDeviceIdentity(file, () => "dsh-stable-id", () => "r".repeat(43));
  const second = loadOrCreateDeviceIdentity(file, () => "dsh-should-not-replace", () => "x".repeat(43));
  assert.equal(first, "dsh-stable-id");
  assert.equal(second, first);
  assert.deepEqual(JSON.parse(readFileSync(file, "utf8")), {
    version: 1,
    deviceId: first,
    enrollmentSecret: "r".repeat(43)
  });
});

test("旧设备身份文件自动补充持久恢复凭据", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-identity-upgrade-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, "identity.json");
  writeFileSync(file, `${JSON.stringify({ version: 1, deviceId: "dsh-existing-id" })}\n`);
  const deviceId = loadOrCreateDeviceIdentity(file, undefined, () => "s".repeat(43));
  assert.equal(deviceId, "dsh-existing-id");
  assert.equal(JSON.parse(readFileSync(file, "utf8")).enrollmentSecret, "s".repeat(43));
});

test("Bridge 优先使用受限凭据并兼容旧 adminToken 配置", () => {
  const explicit = resolveHostConfig({
    deviceId: "pc-explicit",
    bridgeToken: "bridge-only",
    adminToken: "legacy-admin",
    workspace: process.cwd()
  }, {});
  assert.equal(explicit.bridgeToken, "bridge-only");
  assert.equal(explicit.bridgeCredentialManaged, false);
  assert.equal(explicit.deviceId, "pc-explicit");

  const legacy = resolveHostConfig({
    deviceId: "pc-legacy",
    adminToken: "legacy-admin",
    workspace: process.cwd()
  }, {});
  assert.equal(legacy.bridgeToken, "legacy-admin");
  assert.equal(legacy.bridgeCredentialManaged, false);
});

test("Relay 拒绝自动管理的旧凭据时清理并允许恢复注册，手动凭据保持不变", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-credential-recovery-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const configFile = join(directory, "host.json");
  writeFileSync(configFile, `${JSON.stringify({ bridgeToken: "managed-old-token" })}\n`);
  const managed = resolveHostConfig({
    configFile,
    deviceId: "dsh-managed",
    workspace: directory,
    log() {}
  }, {});
  assert.equal(managed.bridgeCredentialManaged, true);
  assert.equal(clearRejectedBridgeCredential(managed, 401), true);
  assert.equal(managed.bridgeToken, "");
  assert.equal(JSON.parse(readFileSync(configFile, "utf8")).bridgeToken, "");

  const manual = resolveHostConfig({
    configFile,
    deviceId: "dsh-manual",
    bridgeToken: "operator-managed-token",
    workspace: directory,
    log() {}
  }, {});
  assert.equal(clearRejectedBridgeCredential(manual, 403), false);
  assert.equal(manual.bridgeToken, "operator-managed-token");
  assert.equal(clearRejectedBridgeCredential(manual, 500), false);
});

test("Bridge 首次启动自动领取并持久化设备独立凭据", async (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-remote-enrollment-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const configFile = join(directory, "host.json");
  const requests = [];
  const config = {
    relayUrl: "wss://relay.example.com/ws",
    relayHttpUrl: "https://relay.example.com",
    bridgeToken: "",
    enrollmentSecret: "recovery-secret".padEnd(43, "x"),
    deviceId: "dsh-123e4567-e89b-42d3-a456-426614174000",
    deviceName: "工作电脑",
    configFile,
    log() {}
  };
  const token = await ensureBridgeCredential(config, {
    fetchImpl: async (url, options) => {
      requests.push({ url, options });
      return { ok: true, status: 201, json: async () => ({ token: "device-specific-token" }) };
    }
  });
  assert.equal(token, "device-specific-token");
  assert.equal(requests[0].url, "https://relay.example.com/api/bridges/enroll");
  assert.equal(JSON.parse(requests[0].options.body).deviceId, config.deviceId);
  assert.equal(JSON.parse(requests[0].options.body).recoverySecret, config.enrollmentSecret);
  assert.equal(JSON.parse(readFileSync(configFile, "utf8")).bridgeToken, token);
  assert.equal(config.bridgeCredentialManaged, true);

  await ensureBridgeCredential(config, {
    fetchImpl: async () => { throw new Error("已有凭据时不应再次注册"); }
  });
});
