import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";

const AAD = Buffer.from("dsh-remote/relay-state/v2", "utf8");

export function decodeStateKey(value) {
  const text = String(value || "").trim();
  if (!/^[A-Za-z0-9_-]{43}$/.test(text)) {
    throw Object.assign(new Error("RELAY_STATE_KEY 必须是 32 字节 base64url 随机密钥"), { code: "relay-state-key-invalid" });
  }
  const key = Buffer.from(text, "base64url");
  if (key.length !== 32) {
    throw Object.assign(new Error("RELAY_STATE_KEY 解码后必须正好 32 字节"), { code: "relay-state-key-invalid" });
  }
  return key;
}

export function sealRelayState(state, keyValue, nonce = randomBytes(12)) {
  const key = decodeStateKey(keyValue);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(AAD);
  const ciphertext = Buffer.concat([
    cipher.update(JSON.stringify(state), "utf8"),
    cipher.final(),
  ]);
  return {
    version: 2,
    algorithm: "aes-256-gcm",
    nonce: Buffer.from(nonce).toString("base64url"),
    ciphertext: ciphertext.toString("base64url"),
    tag: cipher.getAuthTag().toString("base64url"),
  };
}

export function openRelayState(envelope, keyValue) {
  try {
    if (envelope?.version !== 2 || envelope?.algorithm !== "aes-256-gcm") {
      throw new Error("不支持的加密状态格式");
    }
    const key = decodeStateKey(keyValue);
    const nonce = Buffer.from(String(envelope.nonce || ""), "base64url");
    const ciphertext = Buffer.from(String(envelope.ciphertext || ""), "base64url");
    const tag = Buffer.from(String(envelope.tag || ""), "base64url");
    if (nonce.length !== 12 || tag.length !== 16 || ciphertext.length === 0) throw new Error("密文结构无效");
    const decipher = createDecipheriv("aes-256-gcm", key, nonce);
    decipher.setAAD(AAD);
    decipher.setAuthTag(tag);
    const plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString("utf8");
    const state = JSON.parse(plaintext);
    if (state?.version !== 1) throw new Error("解密后的状态版本无效");
    return state;
  } catch (error) {
    if (error?.code === "relay-state-key-invalid") throw error;
    throw Object.assign(new Error(`Relay 加密状态无法认证或解密: ${error?.message || error}`), {
      code: "relay-state-decrypt-failed",
      cause: error,
    });
  }
}
