import test from "node:test";
import assert from "node:assert/strict";
import { decodeStateKey, openRelayState, sealRelayState } from "../apps/relay/src/state-crypto.mjs";

const KEY = Buffer.alloc(32, 3).toString("base64url");

test("Relay 状态 AES-GCM 封装可往返且不泄露明文", () => {
  const state = { version: 1, sessions: [{ push: { token: "secret-provider-token" } }] };
  const sealed = sealRelayState(state, KEY, Buffer.alloc(12, 9));
  assert.equal(sealed.version, 2);
  assert.equal(JSON.stringify(sealed).includes("secret-provider-token"), false);
  assert.deepEqual(openRelayState(sealed, KEY), state);
});

test("Relay 状态密钥格式、错误密钥与篡改密文全部失败关闭", () => {
  assert.throws(() => decodeStateKey("too-short"), (error) => error.code === "relay-state-key-invalid");
  const sealed = sealRelayState({ version: 1 }, KEY);
  assert.throws(
    () => openRelayState(sealed, Buffer.alloc(32, 4).toString("base64url")),
    (error) => error.code === "relay-state-decrypt-failed"
  );
  const tamperedBytes = Buffer.from(sealed.ciphertext, "base64url");
  tamperedBytes[0] ^= 0x01;
  const tampered = { ...sealed, ciphertext: tamperedBytes.toString("base64url") };
  assert.throws(() => openRelayState(tampered, KEY), (error) => error.code === "relay-state-decrypt-failed");
});
