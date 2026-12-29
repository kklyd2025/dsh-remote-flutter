import test from "node:test";
import assert from "node:assert/strict";
import { startLocalStatusServer } from "../apps/bridge/src/local-status.mjs";

test("本机状态页只读展示并自动轮换一次性配对二维码", async (t) => {
  let pairing = {
    code: "FIRST123",
    expiresAt: "2099-01-01T00:00:00.000Z",
    uri: "dsh-remote://pair?relay=https%3A%2F%2Frelay.example.com&code=FIRST123",
  };
  const local = startLocalStatusServer({
    port: 0,
    snapshot: () => ({
      state: "running",
      relay: "connected",
      deviceName: "工作电脑 <一号>",
      pairing,
    }),
  });
  t.after(() => local.close());
  const url = await local.ready;
  assert.match(url, /^http:\/\/127\.0\.0\.1:\d+\/$/);

  const first = await fetch(url);
  const firstBody = await first.text();
  assert.equal(first.status, 200);
  assert.equal(first.headers.get("cache-control"), "no-store");
  assert.equal(first.headers.get("x-frame-options"), "DENY");
  assert.match(firstBody, /FIRST123/);
  assert.match(firstBody, /配对二维码/);
  assert.match(firstBody, /工作电脑 &lt;一号&gt;/);
  assert.doesNotMatch(firstBody, /<一号>/);

  pairing = { ...pairing, code: "SECOND456", uri: pairing.uri.replace("FIRST123", "SECOND456") };
  const secondBody = await fetch(url).then((response) => response.text());
  assert.match(secondBody, /SECOND456/);
  assert.doesNotMatch(secondBody, /FIRST123/);

  const missing = await fetch(`${url}private`);
  assert.equal(missing.status, 404);
});
