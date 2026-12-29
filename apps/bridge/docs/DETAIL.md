# DSH Remote 电脑端

局域网直连默认启用。手机和电脑在同一私有 IPv4 子网内时，直接扫描电脑上的直连码。跨网络时，可配置中继并另外扫码。

## 连接方式

```text
手机 App ──HTTPS / WSS──> 本插件 ──ACP v1/stdio──> dsh --profile acp
手机 App ──WSS──> Relay ──WSS──> 本插件 ──ACP v1/stdio──> dsh --profile acp
```

- 直连二维码只在本机显示，包含地址、两分钟内有效的一次性配对码、证书指纹与加密公钥。手机保存直连凭据用于重连。更换电脑 IP 后需要重新扫码。
- Relay 断线后使用带随机抖动、最长 30 秒的指数退避自动重连，成功握手后恢复快速重试；DSH 退出时随插件一起关闭。
- ACP 子进程意外退出时按指数退避自动拉起（最长 30 秒）。
- 与独立进程模式共用同一份代码（`npm run bridge`），行为一致。
- Relay 就绪后插件自动申请一次性配对码；插件状态与日志同时给出 `dsh-remote://pair?...` 深链，手机扫码或粘贴即可。配对码成功兑换后 Relay 会通知插件立即撤下旧码并生成下一张，方便继续配对其他手机。

## 配置

插件行 `config`（在 **Plugins** 页可查看/编辑）：

| 字段 | 说明 |
|---|---|
| `lanEnabled` | 默认开启，也可通过环境变量 `DSH_REMOTE_LAN=false` 关闭 |
| `lanPort` | 直连 HTTPS/WSS 端口，默认 TCP 49732，可设置 `DSH_REMOTE_LAN_PORT` |
| `relayUrl` | 可选的中继地址，例如 `wss://relay.example.com/ws` |
| `relayHttpUrl` | 可选；配对深链里的 HTTPS 地址，默认由 WSS 地址自动推导 |
| `deviceId` | 可选覆盖；默认首次运行生成随机 ID 并持久化到 `~/.dsh-remote/identity.json` |
| `deviceName` | 可选的配对别名，留空时使用系统主机名。手机加密连接后自动显示电脑的系统主机名，已有配对无需重新扫码。 |
| `workspace` | 旧版连接的默认目录。配对手机自动同步桌面端登记的工作区。文件和 Git 操作按会话目录校验。 |
| `command` | 可选，`dsh` 可执行文件路径；默认用 `npx @deepseek-ai/dsh --profile acp` |
| `statusPort` | 本机配对页端口，默认 `49731`；仅监听 `127.0.0.1`，不构成局域网远程入口 |

启用中继并使用自动注册时，用户无需填写凭据。插件使用首次生成的高熵随机 `deviceId` 调用 Relay 注册接口，领取只绑定这台电脑的
独立凭据，并以仅当前用户可读的方式写入 `~/.dsh-remote/host.json`。该凭据只能接入自己的 Bridge WebSocket，不能
冒用其他设备，也不能调用 Relay 管理 API。

此测试包的 `distribution.json` 不包含中继地址。原有用户配置继续生效。未配置中继时不会尝试连接 Relay。只在直连也关闭时显示 `needs_configuration`。

覆盖地址时，HTTPS 根地址与 WSS `/ws` 必须使用同一主机和端口；公网地址必须加密。只有当前电脑的
`localhost`、`127.0.0.1` 或 `::1` 调试 Relay 可以使用 HTTP/WS。

自托管开发环境仍可显式提供兼容的共享接入凭据：

```json
{ "relayUrl": "wss://relay.example.com/ws", "bridgeToken": "发行方提供的受限接入凭据" }
```

优先级：自动注册值 < `host.json` < 环境变量 < 插件行 `config`。

## 已知边界

- 电脑端通过官方 **ACP** 通道驱动 DSH，因此手机看到的是完整消息更新，不是逐字流式。
- 正在本机 DSH 界面里编辑的那个会话会被 ACP 判定为占用，手机端只能只读查看（`resumable: false`），可以读取全部历史。
- 直连仅供同网段使用。访客 Wi-Fi 隔离或防火墙拦截可能使手机无法访问电脑。不要把直连端口映射到公网。
- 桌面增强功能取决于当前 DSH 提供的服务。
