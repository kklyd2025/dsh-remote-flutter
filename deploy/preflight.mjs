#!/usr/bin/env node
import { readFileSync, statSync } from "node:fs";
import { basename, dirname, isAbsolute, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const placeholder = /^(?:change-me|replace-with|example|your[-_])/i;

export const parseEnvFile = (text) => {
  const values = {};
  for (const raw of String(text).split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const match = line.match(/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$/);
    if (!match) continue;
    let value = match[2].trim();
    if (value.startsWith('"') || value.startsWith("'")) {
      const quote = value[0];
      const closing = value.indexOf(quote, 1);
      value = closing < 0 ? value.slice(1) : value.slice(1, closing);
    } else {
      value = value.replace(/\s+#.*$/, "").trim();
    }
    values[match[1]] = value;
  }
  return values;
};

const secretHostPath = (value, deployDir) => {
  if (!value) return "";
  if (value.startsWith("/run/secrets/")) return join(deployDir, "secrets", basename(value));
  return isAbsolute(value) ? value : resolve(deployDir, value);
};

const readableFile = (path, label, errors) => {
  if (!path) return false;
  try {
    if (!statSync(path).isFile()) throw new Error("不是文件");
    readFileSync(path);
    return true;
  } catch (error) {
    errors.push(`${label} 不可读：${path}（${error.message}）`);
    return false;
  }
};

export function validateDeploymentConfig(env, { deployDir = import.meta.dirname } = {}) {
  const errors = [];
  const warnings = [];
  const domain = String(env.RELAY_DOMAIN || "").trim().toLowerCase();
  if (!domain || placeholder.test(domain)) {
    errors.push("RELAY_DOMAIN 尚未填写正式域名");
  } else if (domain.includes("://") || domain.includes("/") || domain === "localhost" || !domain.includes(".") ||
      !domain.split(".").every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))) {
    errors.push("RELAY_DOMAIN 必须是可公开解析的纯域名，不能包含协议、端口或路径");
  }

  const admin = String(env.RELAY_ADMIN_TOKEN || "");
  if (Buffer.byteLength(admin) < 32 || placeholder.test(admin)) {
    errors.push("RELAY_ADMIN_TOKEN 必须是至少 32 字节的非占位随机串");
  }
  const bridge = String(env.RELAY_BRIDGE_TOKEN || "");
  if (bridge && Buffer.byteLength(bridge) < 32) errors.push("RELAY_BRIDGE_TOKEN 启用时必须至少 32 字节");
  if (bridge && bridge === admin) errors.push("RELAY_BRIDGE_TOKEN 不能与 RELAY_ADMIN_TOKEN 相同");

  const stateKey = String(env.RELAY_STATE_KEY || "").trim();
  if (!/^[A-Za-z0-9_-]{43}$/.test(stateKey) || Buffer.from(stateKey, "base64url").length !== 32) {
    errors.push("RELAY_STATE_KEY 必须是 32 字节 base64url 随机密钥，用于加密 Relay 持久状态");
  }

  for (const name of ["RELAY_RATE_LIMIT", "RELAY_MAX_CONNECTIONS_PER_IP", "RELAY_MAX_ENROLLED_BRIDGES",
    "RELAY_MAX_SESSIONS", "RELAY_MAX_SESSIONS_PER_DEVICE",
    "RELAY_ENROLLMENT_RATE_LIMIT", "RELAY_PAIRING_RATE_LIMIT", "SESSION_TTL_MS"]) {
    if (env[name] !== undefined && env[name] !== "" && (!Number.isFinite(Number(env[name])) || Number(env[name]) <= 0)) {
      errors.push(`${name} 必须是正数`);
    }
  }

  const fcmProject = String(env.FCM_PROJECT_ID || "").trim();
  const fcmFileValue = String(env.FCM_SERVICE_ACCOUNT_FILE || "").trim();
  if (Boolean(fcmProject) !== Boolean(fcmFileValue)) {
    errors.push("FCM_PROJECT_ID 与 FCM_SERVICE_ACCOUNT_FILE 必须同时填写或同时留空");
  } else if (fcmProject && fcmFileValue) {
    if (!fcmFileValue.startsWith("/run/secrets/")) {
      errors.push("FCM_SERVICE_ACCOUNT_FILE 必须指向 Compose 只读挂载的 /run/secrets/<文件名>");
    }
    const file = secretHostPath(fcmFileValue, deployDir);
    if (readableFile(file, "FCM 服务账号文件", errors)) {
      try {
        const account = JSON.parse(readFileSync(file, "utf8"));
        if (!account.client_email || !account.private_key || !account.project_id) {
          errors.push("FCM 服务账号 JSON 缺少 client_email、private_key 或 project_id");
        } else if (account.project_id !== fcmProject) {
          errors.push("FCM_PROJECT_ID 与服务账号 JSON 的 project_id 不一致");
        }
      } catch (error) {
        errors.push(`FCM 服务账号 JSON 无法解析：${error.message}`);
      }
    }
  }

  const apnsNames = ["APNS_KEY_FILE", "APNS_KEY_ID", "APNS_TEAM_ID", "APNS_TOPIC"];
  const apnsValues = apnsNames.map((name) => String(env[name] || "").trim());
  const apnsCount = apnsValues.filter(Boolean).length;
  if (apnsCount > 0 && apnsCount < apnsValues.length) {
    errors.push(`${apnsNames.join("、")} 启用时必须全部填写`);
  } else if (apnsCount === apnsValues.length) {
    if (!apnsValues[0].startsWith("/run/secrets/")) {
      errors.push("APNS_KEY_FILE 必须指向 Compose 只读挂载的 /run/secrets/<文件名>");
    }
    const file = secretHostPath(apnsValues[0], deployDir);
    if (readableFile(file, "APNs .p8 文件", errors)) {
      const key = readFileSync(file, "utf8");
      if (!key.includes("BEGIN PRIVATE KEY")) errors.push("APNs .p8 文件不是有效的 PKCS#8 私钥");
    }
    if (!/^[A-Z0-9]{10}$/.test(apnsValues[1])) errors.push("APNS_KEY_ID 应为 10 位大写字母或数字");
    if (!/^[A-Z0-9]{10}$/.test(apnsValues[2])) errors.push("APNS_TEAM_ID 应为 10 位大写字母或数字");
    if (!/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+$/.test(apnsValues[3])) errors.push("APNS_TOPIC 必须是有效的 App Bundle ID");
  }
  if (env.APNS_SANDBOX !== undefined && !["", "0", "1", "true", "false"].includes(String(env.APNS_SANDBOX).toLowerCase())) {
    errors.push("APNS_SANDBOX 只能是 0/1 或 true/false");
  }

  if (!fcmProject && apnsCount === 0) {
    warnings.push("未配置 FCM/APNs：Relay 主链路可用，但系统推送会保持禁用");
  }
  return { ok: errors.length === 0, errors, warnings, domain, push: { fcm: Boolean(fcmProject), apns: apnsCount === apnsValues.length } };
}

const isMain = () => process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url;
if (isMain()) {
  const envFile = resolve(process.argv[2] || join(import.meta.dirname, ".env"));
  let env;
  try {
    env = parseEnvFile(readFileSync(envFile, "utf8"));
  } catch (error) {
    console.error(`部署检查失败：无法读取 ${envFile}（${error.message}）`);
    process.exitCode = 1;
  }
  if (env) {
    const result = validateDeploymentConfig(env, { deployDir: dirname(envFile) });
    for (const warning of result.warnings) console.warn(`警告：${warning}`);
    for (const error of result.errors) console.error(`错误：${error}`);
    if (result.ok) {
      console.log(`Relay 部署配置通过：域名 ${result.domain}，FCM ${result.push.fcm ? "已配置" : "未配置"}，APNs ${result.push.apns ? "已配置" : "未配置"}`);
    } else {
      console.error(`部署检查未通过：${result.errors.length} 项需要修正`);
      process.exitCode = 1;
    }
  }
}
