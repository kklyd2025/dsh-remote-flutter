import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const read = (path) => readFile(new URL(path, import.meta.url), "utf8");

test("首次配对以托管 Relay 扫码为主流程，服务器地址只在高级设置", async () => {
  const source = await read("../apps/mobile/lib/main.dart");
  const scan = source.indexOf("扫描电脑上的配对二维码");
  const manual = source.indexOf("或输入配对码");
  const advanced = source.indexOf("自托管 / 开发者设置");
  const relayAddress = source.indexOf("Relay HTTPS 地址", advanced);

  assert.ok(scan >= 0, "缺少扫码主入口");
  assert.ok(manual > scan, "手动配对码不应抢在扫码主入口前");
  assert.ok(advanced > manual, "Relay 设置应放在手动配对之后");
  assert.ok(relayAddress > advanced, "Relay 地址必须收进高级设置");
  assert.match(source, /普通用户无需修改/);
  assert.match(source, /配对码或完整配对链接/);
  assert.match(source, /输入电脑插件显示的一次性配对码/);
  assert.match(source, /expectedBridgePublicKey/);
});
