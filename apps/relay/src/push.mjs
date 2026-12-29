import { createPrivateKey, createSign } from "node:crypto";
import { readFileSync } from "node:fs";
import { connect as connectHttp2 } from "node:http2";

const b64 = (value) => Buffer.from(typeof value === "string" ? value : JSON.stringify(value)).toString("base64url");

export class PushDeliveryError extends Error {
  constructor(message, { permanent = false } = {}) {
    super(message);
    this.name = "PushDeliveryError";
    this.permanent = permanent;
  }
}

const jwt = (header, claims, key, algorithm, dsaEncoding) => {
  const unsigned = `${b64(header)}.${b64(claims)}`;
  const signer = createSign(algorithm);
  signer.update(unsigned);
  signer.end();
  return `${unsigned}.${signer.sign({ key: createPrivateKey(key), ...(dsaEncoding ? { dsaEncoding } : {}) }).toString("base64url")}`;
};

const postJson = async (url, body, { token, fetchImpl }) => {
  const response = await fetchImpl(url, {
    method: "POST",
    headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(10_000)
  });
  if (!response.ok) {
    const text = (await response.text()).slice(0, 500);
    let permanent = false;
    try {
      const parsed = JSON.parse(text);
      permanent = parsed?.error?.details?.some((item) => item?.errorCode === "UNREGISTERED") === true;
    } catch {
      // 非 JSON 错误仍作为可重试 provider 失败处理。
    }
    throw new PushDeliveryError(`push provider ${response.status}: ${text}`, { permanent });
  }
};

export function createPushService(config = {}, { fetchImpl = fetch, http2Connect = connectHttp2, now = () => Date.now(), apnsTimeoutMs = 10_000 } = {}) {
  let googleToken;
  let googleTokenExpiresAt = 0;
  let apnsJwt;
  let apnsJwtCreatedAt = 0;

  const googleCredentials = () => {
    if (config.fcmServiceAccountJson) return JSON.parse(config.fcmServiceAccountJson);
    if (config.fcmServiceAccountFile) return JSON.parse(readFileSync(config.fcmServiceAccountFile, "utf8"));
    return null;
  };

  const fcmAccessToken = async () => {
    if (googleToken && googleTokenExpiresAt - 60_000 > now()) return googleToken;
    const credentials = googleCredentials();
    if (!credentials?.client_email || !credentials?.private_key) throw new Error("FCM service account is not configured");
    const at = Math.floor(now() / 1000);
    const assertion = jwt(
      { alg: "RS256", typ: "JWT" },
      { iss: credentials.client_email, scope: "https://www.googleapis.com/auth/firebase.messaging", aud: "https://oauth2.googleapis.com/token", iat: at, exp: at + 3600 },
      credentials.private_key,
      "RSA-SHA256"
    );
    const response = await fetchImpl("https://oauth2.googleapis.com/token", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }),
      signal: AbortSignal.timeout(10_000)
    });
    if (!response.ok) throw new Error(`FCM OAuth ${response.status}: ${(await response.text()).slice(0, 500)}`);
    const value = await response.json();
    googleToken = value.access_token;
    googleTokenExpiresAt = now() + Number(value.expires_in || 3600) * 1000;
    return googleToken;
  };

  const sendFcm = async (registration, event) => {
    const credentials = googleCredentials();
    const projectId = config.fcmProjectId || credentials?.project_id;
    if (!projectId) throw new Error("FCM project id is not configured");
    await postJson(`https://fcm.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/messages:send`, {
      message: {
        token: registration.token,
        notification: { title: event.title, body: event.body },
        data: Object.fromEntries(Object.entries(event.data || {}).map(([key, value]) => [key, String(value)])),
        android: { priority: "high" },
        apns: { payload: { aps: { sound: "default", "content-available": 1 } } }
      }
    }, { token: await fcmAccessToken(), fetchImpl });
  };

  const apnsAuthorization = () => {
    if (apnsJwt && now() - apnsJwtCreatedAt < 50 * 60_000) return apnsJwt;
    if (!config.apnsKey || !config.apnsKeyId || !config.apnsTeamId) throw new Error("APNs signing key is not configured");
    const key = config.apnsKey.includes("BEGIN PRIVATE KEY") ? config.apnsKey : readFileSync(config.apnsKey, "utf8");
    apnsJwtCreatedAt = now();
    apnsJwt = jwt({ alg: "ES256", kid: config.apnsKeyId }, { iss: config.apnsTeamId, iat: Math.floor(now() / 1000) }, key, "SHA256", "ieee-p1363");
    return apnsJwt;
  };

  const sendApns = (registration, event) => new Promise((resolve, reject) => {
    if (!config.apnsTopic) return reject(new Error("APNs topic is not configured"));
    let client;
    let request;
    let timer;
    let settled = false;
    const finish = (error) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { client?.close(); } catch {}
      if (error) reject(error); else resolve();
    };
    try {
      client = http2Connect(config.apnsSandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com");
      client.once("error", (error) => finish(error));
      request = client.request({
        ":method": "POST",
        ":path": `/3/device/${registration.token}`,
        authorization: `bearer ${apnsAuthorization()}`,
        "apns-topic": config.apnsTopic,
        "apns-push-type": "alert",
        "apns-priority": "10"
      });
    } catch (error) {
      finish(error);
      return;
    }
    request.once("error", (error) => finish(error));
    timer = setTimeout(() => {
      try { request.close(); } catch {}
      finish(new Error(`APNs request timed out after ${apnsTimeoutMs}ms`));
    }, apnsTimeoutMs);
    timer.unref?.();
    let status = 0;
    let responseBody = "";
    request.on("response", (headers) => { status = Number(headers[":status"] || 0); });
    request.setEncoding("utf8");
    request.on("data", (chunk) => { responseBody += chunk; });
    request.on("end", () => {
      if (status === 200) finish();
      else {
        let reason = "";
        try { reason = JSON.parse(responseBody)?.reason || ""; } catch {}
        const permanent = status === 410 || ["BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered"].includes(reason);
        finish(new PushDeliveryError(`APNs ${status}: ${responseBody.slice(0, 500)}`, { permanent }));
      }
    });
    try {
      request.end(JSON.stringify({ aps: { alert: { title: event.title, body: event.body }, sound: "default" }, ...(event.data || {}) }));
    } catch (error) {
      finish(error);
    }
  });

  const enabled = Boolean(config.fcmServiceAccountFile || config.fcmServiceAccountJson || config.apnsKey);
  const send = async (registration, event) => registration.platform === "fcm" ? sendFcm(registration, event) : sendApns(registration, event);
  return { enabled, send };
}
