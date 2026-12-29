import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createECDH } from "node:crypto";
import { deriveSessionKey, generateKeyPair, loadOrCreateKeyPair, normalizeP256PrivateKey, SecureChannel } from "../apps/bridge/src/e2ee.mjs";

test("P-256 私钥固定为 32 字节并兼容前导零被省略的旧值", () => {
  const short = Buffer.alloc(31, 7);
  const normalized = normalizeP256PrivateKey(short);
  assert.equal(normalized.length, 32);
  assert.equal(normalized[0], 0);
  assert.deepEqual(normalized.subarray(1), short);
  assert.equal(normalizeP256PrivateKey(Buffer.alloc(32)), null);
  assert.equal(normalizeP256PrivateKey(Buffer.alloc(33)), null);
  assert.equal(Buffer.from(generateKeyPair().privateKey, "base64url").length, 32);
});

test("Bridge 无损迁移旧版 31 字节私钥文件", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-e2ee-short-key-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, "e2ee.json");
  const short = Buffer.alloc(31, 7);
  const ecdh = createECDH("prime256v1");
  ecdh.setPrivateKey(short);
  const publicKey = ecdh.getPublicKey(undefined, "uncompressed").toString("base64url");
  writeFileSync(file, JSON.stringify({ version: 1, privateKey: short.toString("base64url"), publicKey }));
  const loaded = loadOrCreateKeyPair(file);
  assert.equal(Buffer.from(loaded.privateKey, "base64url").length, 32);
  assert.equal(Buffer.from(loaded.privateKey, "base64url")[0], 0);
  assert.equal(loaded.publicKey, publicKey);
  assert.equal(JSON.parse(readFileSync(file, "utf8")).privateKey, loaded.privateKey);
});

test("P-256 ECDH 双方派生相同会话密钥并加密业务报文", () => {
  const bridge = generateKeyPair();
  const phone = generateKeyPair();
  const bridgeKey = deriveSessionKey(bridge.privateKey, phone.publicKey, "connection-1");
  const phoneKey = deriveSessionKey(phone.privateKey, bridge.publicKey, "connection-1");
  assert.deepEqual(bridgeKey, phoneKey);

  const sender = new SecureChannel(phoneKey, { context: "connection-1/client" });
  const receiver = new SecureChannel(bridgeKey, { context: "connection-1/client" });
  const envelope = sender.seal({ type: "command", action: "session.list", payload: { secret: "不可被 Relay 读取" } });
  assert.equal(JSON.stringify(envelope).includes("session.list"), false);
  assert.deepEqual(receiver.open(envelope), { type: "command", action: "session.list", payload: { secret: "不可被 Relay 读取" } });
});

test("密文篡改、错误密钥和重放都失败关闭", () => {
  const first = generateKeyPair();
  const second = generateKeyPair();
  const outsider = generateKeyPair();
  const key = deriveSessionKey(first.privateKey, second.publicKey, "connection-2");
  const wrongKey = deriveSessionKey(outsider.privateKey, second.publicKey, "connection-2");
  const sender = new SecureChannel(key, { context: "connection-2/client" });
  const receiver = new SecureChannel(key, { context: "connection-2/client" });
  const envelope = sender.seal({ type: "command", payload: { text: "hello" } });

  const tampered = { ...envelope, ciphertext: (envelope.ciphertext.startsWith("A") ? "B" : "A") + envelope.ciphertext.slice(1) };
  assert.throws(() => receiver.open(tampered), (error) => error.code === "e2ee-auth-failed");
  const wrongReceiver = new SecureChannel(wrongKey, { context: "connection-2/client" });
  assert.throws(() => wrongReceiver.open(envelope), (error) => error.code === "e2ee-auth-failed");
  assert.deepEqual(receiver.open(envelope).payload.text, "hello");
  assert.throws(() => receiver.open(envelope), (error) => error.code === "e2ee-replay");
});

test("Bridge E2EE 身份跨重启持久化", (t) => {
  const directory = mkdtempSync(join(tmpdir(), "dsh-e2ee-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const file = join(directory, "nested", "e2ee.json");
  const first = loadOrCreateKeyPair(file);
  const second = loadOrCreateKeyPair(file);
  assert.deepEqual(second, first);
  const stored = JSON.parse(readFileSync(file, "utf8"));
  assert.equal(stored.version, 1);
  assert.equal(stored.privateKey, first.privateKey);
});
