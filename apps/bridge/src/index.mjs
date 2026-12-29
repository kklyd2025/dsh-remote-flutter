// 独立进程入口：node src/index.mjs（npm run bridge）。
// DSH Host 插件方式见 src/host-plugin.mjs，两者共用 src/host.mjs 的编排。
import { resolveHostConfig, startHost } from "./host.mjs";

const config = resolveHostConfig({});
const log = (message) => process.stderr.write(`${message}\n`);
const host = startHost({ ...config, onReplaced: () => shutdown() });
log(`DSH Remote Bridge：device=${config.deviceId} relay=${config.relayUrl} workspace=${config.workspace}`);

let stopping;
const shutdown = () => {
  stopping ??= host.stop().then(
    () => process.exit(0),
    () => process.exit(0),
  );
  return stopping;
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
