import { createCipheriv, createDecipheriv, createECDH, hkdfSync, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const CURVE = "prime256v1";
const VERSION = 1;
const P256_ORDER = BigInt("0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");

const encode = (value) => Buffer.from(value).toString("base64url");
const decode = (value) => Buffer.from(String(value || ""), "base64url");

export function normalizeP256PrivateKey(value) {
  const raw = Buffer.isBuffer(value) ? value : decode(value);
  if (raw.length < 1 || raw.length > 32) return null;
  const normalized = raw.length === 32 ? Buffer.from(raw) : Buffer.concat([Buffer.alloc(32 - raw.length), raw]);
  const scalar = BigInt(`0x${normalized.toString("hex")}`);
  if (scalar === 0n || scalar >= P256_ORDER) return null;
  return normalized;
}

const keyPairMatches = (privateKey, publicKey) => {
  try {
    const ecdh = createECDH(CURVE);
    ecdh.setPrivateKey(privateKey);
    return ecdh.getPublicKey(undefined, "uncompressed").equals(publicKey);
  } catch {
    return false;
  }
};

const writeKeyPair = (file, pair) => {
  mkdirSync(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  writeFileSync(temporary, `${JSON.stringify({ version: VERSION, ...pair }, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  renameSync(temporary, file);
};

export function generateKeyPair() {
  const ecdh = createECDH(CURVE);
  ecdh.generateKeys();
  return {
    // OpenSSL 会省略大整数的前导零，约 1/256 的私钥只有 31 字节。
    // 跨 Node/Android/CryptoKit 持久化时固定为 P-256 的 32 字节标量。
    privateKey: encode(normalizeP256PrivateKey(ecdh.getPrivateKey())),
    // 非压缩 SEC1 点（65 字节）；Android、CryptoKit 和 Node 都能稳定互操作。
    publicKey: encode(ecdh.getPublicKey(undefined, "uncompressed"))
  };
}

export function loadOrCreateKeyPair(file = join(homedir(), ".dsh-remote", "e2ee.json")) {
  try {
    const saved = JSON.parse(readFileSync(file, "utf8"));
    const privateKey = normalizeP256PrivateKey(saved.privateKey);
    const publicKey = decode(saved.publicKey);
    if (saved.version === VERSION && privateKey && publicKey.length === 65 && keyPairMatches(privateKey, publicKey)) {
      const pair = { privateKey: encode(privateKey), publicKey: saved.publicKey };
      // 无损迁移旧版可能写入的 31 字节标量，不能重新生成并破坏既有配对。
      if (pair.privateKey !== saved.privateKey) writeKeyPair(file, pair);
      return pair;
    }
  } catch {
    // 首次运行或损坏时重新生成；旧手机会因公钥变化而要求重新配对。
  }
  const pair = generateKeyPair();
  writeKeyPair(file, pair);
  return pair;
}

export function deriveSessionKey(privateKey, peerPublicKey, context = "dsh-remote/e2ee/v1") {
  const ecdh = createECDH(CURVE);
  ecdh.setPrivateKey(decode(privateKey));
  const secret = ecdh.computeSecret(decode(peerPublicKey));
  return Buffer.from(hkdfSync("sha256", secret, Buffer.alloc(0), Buffer.from(context, "utf8"), 32));
}

const aadFor = (context, sequence) => Buffer.from(`${context}:${sequence}`, "utf8");

/**
 * 单方向严格递增序号的 AES-256-GCM 通道。序号包含在 AAD 中，篡改或重放都会失败。
 * 每个手机连接必须建立独立实例；重连会通过新的连接上下文派生新 key 并从 1 开始。
 */
export class SecureChannel {
  constructor(key, { context = "dsh-remote/e2ee/v1" } = {}) {
    if (!Buffer.isBuffer(key) || key.length !== 32) throw new Error("E2EE key must be 32 bytes");
    this.key = Buffer.from(key);
    this.context = context;
    this.sendSequence = 0;
    this.receiveSequence = 0;
  }

  seal(message) {
    const sequence = ++this.sendSequence;
    const nonce = randomBytes(12);
    const cipher = createCipheriv("aes-256-gcm", this.key, nonce);
    cipher.setAAD(aadFor(this.context, sequence));
    const plaintext = Buffer.from(JSON.stringify(message), "utf8");
    const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    return {
      version: VERSION,
      sequence,
      nonce: encode(nonce),
      ciphertext: encode(ciphertext),
      tag: encode(cipher.getAuthTag())
    };
  }

  open(envelope) {
    if (Number(envelope?.version) !== VERSION) throw Object.assign(new Error("不支持的 E2EE 版本"), { code: "e2ee-version" });
    const sequence = Number(envelope.sequence);
    if (!Number.isSafeInteger(sequence) || sequence <= this.receiveSequence) {
      throw Object.assign(new Error("检测到重复或乱序的加密报文"), { code: "e2ee-replay" });
    }
    try {
      const decipher = createDecipheriv("aes-256-gcm", this.key, decode(envelope.nonce));
      decipher.setAAD(aadFor(this.context, sequence));
      decipher.setAuthTag(decode(envelope.tag));
      const plaintext = Buffer.concat([decipher.update(decode(envelope.ciphertext)), decipher.final()]);
      const message = JSON.parse(plaintext.toString("utf8"));
      this.receiveSequence = sequence;
      return message;
    } catch (error) {
      if (error?.code === "e2ee-replay" || error?.code === "e2ee-version") throw error;
      throw Object.assign(new Error("加密报文校验失败"), { code: "e2ee-auth-failed", cause: error });
    }
  }
}
