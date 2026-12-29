export async function notifyCompletion(payload) {
  const url = process.env.DSH_REMOTE_NOTIFY_URL;
  if (!url) return;
  // Webhook 是加密通道之外的可选集成，只允许发送路由/状态元数据。
  // 即使调用方误传 preview/prompt，也不能把会话正文交给第三方服务。
  const event = {
    type: "dsh.turn.completed",
    at: new Date().toISOString(),
    sessionId: String(payload?.sessionId || "").slice(0, 256),
    stopReason: String(payload?.stopReason || "end_turn").slice(0, 64)
  };
  try {
    await fetch(url, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        ...(process.env.DSH_REMOTE_NOTIFY_TOKEN ? { authorization: `Bearer ${process.env.DSH_REMOTE_NOTIFY_TOKEN}` } : {})
      },
      body: JSON.stringify(event),
      signal: AbortSignal.timeout(10_000)
    });
  } catch (error) {
    process.stderr.write(`[notification] ${error.message}\n`);
  }
}
