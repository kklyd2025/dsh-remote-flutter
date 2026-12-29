const base = process.env.RELAY_HTTP_URL || "http://127.0.0.1:8787";
const adminToken = process.env.RELAY_ADMIN_TOKEN;
const deviceId = process.env.DSH_REMOTE_DEVICE_ID;
if (!adminToken || !deviceId) {
  console.error("Set RELAY_ADMIN_TOKEN and DSH_REMOTE_DEVICE_ID first.");
  process.exit(2);
}
const response = await fetch(`${base}/api/pairings`, {
  method: "POST",
  headers: { authorization: `Bearer ${adminToken}`, "content-type": "application/json" },
  body: JSON.stringify({ deviceId })
});
const body = await response.json();
if (!response.ok) {
  console.error(body);
  process.exit(1);
}
console.log(`Pairing code: ${body.code}`);
console.log(`Expires: ${body.expiresAt}`);
