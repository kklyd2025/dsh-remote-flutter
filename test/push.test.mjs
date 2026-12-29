import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { generateKeyPairSync } from "node:crypto";
import { createPushService } from "../apps/relay/src/push.mjs";

test("FCM HTTP v1 使用服务账号 OAuth，缓存 access token 并发送字符串 data", async () => {
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const credentials = {
    project_id: "dsh-project",
    client_email: "relay@dsh-project.iam.gserviceaccount.com",
    private_key: privateKey.export({ type: "pkcs8", format: "pem" })
  };
  const calls = [];
  const fetchImpl = async (url, options) => {
    calls.push({ url: String(url), options });
    if (String(url).includes("oauth2.googleapis.com")) {
      return new Response(JSON.stringify({ access_token: "oauth-token", expires_in: 3600 }), {
        status: 200,
        headers: { "content-type": "application/json" }
      });
    }
    return new Response("{}", { status: 200 });
  };
  const push = createPushService({ fcmServiceAccountJson: JSON.stringify(credentials) }, { fetchImpl, now: () => 1_700_000_000_000 });
  const event = { title: "完成", body: "任务完成", data: { sessionId: "s1", count: 2 } };
  await push.send({ platform: "fcm", token: "device-token" }, event);
  await push.send({ platform: "fcm", token: "device-token" }, event);

  assert.equal(calls.filter((call) => call.url.includes("oauth2.googleapis.com")).length, 1);
  const sends = calls.filter((call) => call.url.includes("fcm.googleapis.com"));
  assert.equal(sends.length, 2);
  assert.equal(sends[0].options.headers.authorization, "Bearer oauth-token");
  const body = JSON.parse(sends[0].options.body);
  assert.equal(body.message.token, "device-token");
  assert.deepEqual(body.message.data, { sessionId: "s1", count: "2" });
});

test("FCM 明确返回 UNREGISTERED 时标记 provider token 永久失效", async () => {
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const credentials = {
    project_id: "dsh-project",
    client_email: "relay@dsh-project.iam.gserviceaccount.com",
    private_key: privateKey.export({ type: "pkcs8", format: "pem" })
  };
  const fetchImpl = async (url) => String(url).includes("oauth2.googleapis.com")
    ? new Response(JSON.stringify({ access_token: "oauth-token", expires_in: 3600 }), { status: 200 })
    : new Response(JSON.stringify({
      error: { details: [{ "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode: "UNREGISTERED" }] }
    }), { status: 404 });
  const push = createPushService({ fcmServiceAccountJson: JSON.stringify(credentials) }, { fetchImpl });

  await assert.rejects(
    push.send({ platform: "fcm", token: "expired-device" }, { title: "完成", body: "任务完成", data: {} }),
    (error) => error.permanent === true && /UNREGISTERED/.test(error.message)
  );
});

test("APNs 使用 ES256 token auth、正确 topic 与 alert payload", async () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  let origin;
  let headers;
  let payload;
  const http2Connect = (value) => {
    origin = value;
    const client = new EventEmitter();
    client.close = () => {};
    client.request = (valueHeaders) => {
      headers = valueHeaders;
      const request = new EventEmitter();
      request.setEncoding = () => {};
      request.end = (valuePayload) => {
        payload = JSON.parse(valuePayload);
        queueMicrotask(() => {
          request.emit("response", { ":status": 200 });
          request.emit("end");
        });
      };
      return request;
    };
    return client;
  };
  const push = createPushService({
    apnsKey: privateKey.export({ type: "pkcs8", format: "pem" }),
    apnsKeyId: "KEY123",
    apnsTeamId: "TEAM123",
    apnsTopic: "com.example.dshRemote",
    apnsSandbox: true
  }, { http2Connect, now: () => 1_700_000_000_000 });

  await push.send({ platform: "apns", token: "apns-device" }, {
    title: "需要审批",
    body: "DSH 请求授权",
    data: { sessionId: "s2" }
  });
  assert.equal(origin, "https://api.sandbox.push.apple.com");
  assert.equal(headers[":path"], "/3/device/apns-device");
  assert.equal(headers["apns-topic"], "com.example.dshRemote");
  assert.equal(headers["apns-push-type"], "alert");
  assert.equal(headers.authorization.replace(/^bearer /, "").split(".").length, 3);
  assert.equal(payload.aps.alert.title, "需要审批");
  assert.equal(payload.sessionId, "s2");
});

test("APNs Unregistered 响应标记 provider token 永久失效", async () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const http2Connect = () => {
    const client = new EventEmitter();
    client.close = () => {};
    client.request = () => {
      const request = new EventEmitter();
      request.setEncoding = () => {};
      request.end = () => queueMicrotask(() => {
        request.emit("response", { ":status": 410 });
        request.emit("data", JSON.stringify({ reason: "Unregistered" }));
        request.emit("end");
      });
      return request;
    };
    return client;
  };
  const push = createPushService({
    apnsKey: privateKey.export({ type: "pkcs8", format: "pem" }),
    apnsKeyId: "KEY123",
    apnsTeamId: "TEAM123",
    apnsTopic: "com.example.dshRemote"
  }, { http2Connect });

  await assert.rejects(
    push.send({ platform: "apns", token: "expired-device" }, { title: "完成", body: "任务完成", data: {} }),
    (error) => error.permanent === true && /Unregistered/.test(error.message)
  );
});

test("APNs 半开请求超时后关闭 stream 与 HTTP/2 client", async () => {
  const { privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  let requestClosed = false;
  let clientClosed = false;
  const http2Connect = () => {
    const client = new EventEmitter();
    client.close = () => { clientClosed = true; };
    client.request = () => {
      const request = new EventEmitter();
      request.setEncoding = () => {};
      request.end = () => {};
      request.close = () => { requestClosed = true; };
      return request;
    };
    return client;
  };
  const push = createPushService({
    apnsKey: privateKey.export({ type: "pkcs8", format: "pem" }),
    apnsKeyId: "KEY123",
    apnsTeamId: "TEAM123",
    apnsTopic: "com.example.dshRemote"
  }, { http2Connect, apnsTimeoutMs: 5 });

  await assert.rejects(
    push.send({ platform: "apns", token: "stuck-device" }, { title: "审批", body: "等待", data: {} }),
    /timed out/
  );
  assert.equal(requestClosed, true);
  assert.equal(clientClosed, true);
});
