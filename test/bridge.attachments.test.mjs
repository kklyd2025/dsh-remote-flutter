import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Bridge } from "../apps/bridge/src/bridge-server.mjs";

const makeBridge = (workspace, { images = false } = {}) => {
  const acp = { capabilities: { agentCapabilities: { promptCapabilities: { image: images } } } };
  return new Bridge({ acp, send: () => {}, workspace });
};

test("ACP 不支持图片时把图片落盘并改写为文本引用", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "dsh-remote-attachment-"));
  try {
    const bridge = makeBridge(workspace);
    const png = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x00, 0x01, 0x02, 0x03]);
    const blocks = await bridge.prepareContent([
      { type: "text", text: "看一下这张图" },
      { type: "image", mimeType: "image/png", data: png.toString("base64"), name: "shot.png" }
    ]);
    assert.equal(blocks.length, 2);
    assert.equal(blocks[0].type, "text");
    assert.equal(blocks[1].type, "text");
    assert.match(blocks[1].text, /已保存到工作区/);
    const path = blocks[1].text.match(/`([^`]+)`/)[1];
    assert.match(path, /^\.dsh-remote\/attachments\/\d+-shot\.png$/);
    const saved = await readFile(join(workspace, path));
    assert.deepEqual(saved, png);
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
});

test("ACP 支持图片时原样透传，不落盘", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "dsh-remote-attachment-"));
  try {
    const bridge = makeBridge(workspace, { images: true });
    const block = { type: "image", mimeType: "image/png", data: Buffer.from([1, 2, 3]).toString("base64") };
    const blocks = await bridge.prepareContent([block]);
    assert.deepEqual(blocks, [block]);
    await assert.rejects(readdir(join(workspace, ".dsh-remote")));
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
});

test("超限附件被拒绝，空附件被拒绝", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "dsh-remote-attachment-"));
  try {
    const bridge = makeBridge(workspace);
    const tooLarge = Buffer.alloc(10 * 1024 * 1024 + 1);
    await assert.rejects(
      bridge.prepareContent([{ type: "image", mimeType: "image/png", data: tooLarge.toString("base64") }]),
      (error) => error.code === "attachment-too-large"
    );
    await assert.rejects(
      bridge.prepareContent([{ type: "image", mimeType: "image/png", data: "" }]),
      (error) => error.code === "attachment-invalid"
    );
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
});

test("超大内联文本改写为文件引用，避免撑爆上下文", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "dsh-remote-attachment-"));
  try {
    const bridge = makeBridge(workspace);
    const big = "x".repeat(256 * 1024 + 10);
    const blocks = await bridge.prepareContent([{ type: "text", text: big }]);
    assert.equal(blocks.length, 1);
    assert.match(blocks[0].text, /内容过长/);
    const path = blocks[0].text.match(/`([^`]+)`/)[1];
    const saved = await readFile(join(workspace, path), "utf8");
    assert.equal(saved.length, big.length);
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
});

test("附件文件名中的危险字符被清理", async () => {
  const workspace = await mkdtemp(join(tmpdir(), "dsh-remote-attachment-"));
  try {
    const bridge = makeBridge(workspace);
    const blocks = await bridge.prepareContent([
      { type: "image", mimeType: "image/png", data: Buffer.from([1]).toString("base64"), name: "../../etc/pass wd.png" }
    ]);
    const path = blocks[0].text.match(/`([^`]+)`/)[1];
    // 只允许落在 .dsh-remote/attachments/ 下的单个文件名，不能带出任何路径分隔符。
    const fileName = path.replace(/^\.dsh-remote\/attachments\//, "");
    assert.notEqual(fileName, path);
    assert.equal(fileName.includes("/"), false);
    assert.match(fileName, /^\d+-etc-pass-wd\.png$/);
  } finally {
    await rm(workspace, { recursive: true, force: true });
  }
});
