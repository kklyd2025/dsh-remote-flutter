# DSH Remote 协议 v1

本文件是 App、Relay、Bridge 三方唯一的稳定契约。改动协议必须先改本文件，再改实现与测试。
协议版本号固定为 `1`，通过 `hello` 报文交换；不兼容变更必须提升版本号。

```text
Flutter App ──局域网 HTTPS/WSS── Bridge ──ACP v1── DSH
Flutter App ──DSH Remote v1── Relay ──DSH Remote v1── Bridge ──ACP v1 (JSON-RPC over stdio)── DSH
```

## 局域网直连传输

直连与中继共用 v1 命令、响应和事件。中继配对使用原有 `dsh-remote://pair`。直连使用独立的 `dsh-remote://lan?address=IP%3APORT&pin=SHA256&code=CODE&key=KEY`。客户端拒绝重复字段、额外字段、非私网地址和无效密钥。直连不使用默认中继。

- `address` 是 RFC 1918 IPv4 地址及端口，默认 TCP 49732。Bridge 只接受同一子网的连接。配对页仅在本机可用。
- `pin` 是 DER 证书 SHA-256 的 64 位小写十六进制字符串。手机验证证书指纹、地址、端口和有效期。HTTPS 与 WSS 都使用这项校验，禁止跨地址重定向。
- `code` 是 24 字节随机数的无填充 base64url 编码。有效期 120 秒，首次兑换或刷新后立即作废。所有网卡共享一个当前码。`key` 绑定 Bridge 的 P-256 公钥。
- 手机向电脑 `POST /api/pairings/exchange` 提交 code 和 clientPublicKey，校验响应里的 bridgePublicKey。直连设备 ID 为 `lan:` 加原电脑 ID。直连和中继凭据分别保存、续期和注销。
- 以 Bearer token 调用 `GET /api/session`、`POST /api/session/refresh`、`DELETE /api/session`。直连令牌有效期 30 天，电脑只持久化令牌摘要、手机公钥和过期时间。注销时立即断开对应连接。
- 手机连到 `/ws?role=client`，发送 v1 hello 并收到包含连接 ID 的 ready。后续只允许 E2EE sealed 帧。连接 ID 使用独立的 `lan:` 前缀，中继不能操作这些连接。直连不向中继注册推送。

## 1. 通用约定

- 所有报文都是单个 JSON 对象，UTF-8，WebSocket 文本帧。
- 单帧上限 16 MiB，超过直接关闭连接（1009）。
- 时间戳一律为毫秒 epoch 整数（字段名以 `At` 结尾），或 ISO-8601 字符串（字段名以 `At` 结尾但显式标注）。
  本协议统一使用**毫秒整数**；`expiresAt` 例外，使用 ISO-8601 字符串以兼容既有 HTTP 响应。
- 错误对象统一为 `{ code, message, details? }`。**禁止**把错误写成裸字符串。
- 所有 Relay JSON API（包括 token 签发、会话自检和错误响应）必须返回 `Cache-Control: no-store`，不得由中间代理缓存。
- 未知 `type` / `action` 必须被忽略（向前兼容），不要抛异常关闭连接。
- WebSocket 的 `role` 放在 `/ws?role=bridge|client`；长期凭据必须通过握手头
  `Authorization: Bearer <token>` 发送，禁止写入 URL。Relay 暂时兼容旧版 `?token=`，但新客户端不得使用。
- App 的公网配对入口只接受同一主机和端口的 `https://<authority>/` 与 `wss://<authority>/ws`，拒绝明文、
  userinfo、跨主机/跨端口和带查询参数的地址，避免把 HTTP 交换得到的设备 token 发送给另一个 WebSocket 端点。

### E2EE v1 密码套件（迁移中）

- 身份密钥：P-256 ECDH，公钥为 65 字节非压缩 SEC1 点；Bridge 私钥以固定 32 字节大端标量持久化在本机，手机私钥存系统安全存储。Bridge 会验证标量范围和公私钥匹配，并无损补齐旧版 OpenSSL 可能省略的前导零，避免低概率重启换钥。
- Relay 对 Bridge/手机公钥执行真实 P-256 曲线点校验，不接受仅长度和前缀正确的伪造点；校验失败不消费一次性配对码。
- 会话密钥：ECDH 共享秘密经 HKDF-SHA256 派生 32 字节 key，连接 ID 作为 context。
- 业务信封：AES-256-GCM，96 位随机 nonce；严格递增 `sequence` 与连接方向写入 AAD。
- 手机原生密码调用按发送、接收方向分别串行化，确保并发命令和恢复补发仍按 `sequence` 线路顺序处理；单次失败不会
  绕过后续报文的重放检查。
- Relay 只允许读取路由外壳（设备/连接 ID），不得获得私钥、会话密钥、action、payload、文件或对话内容。
- 系统推送只携带通用状态文案、事件类型和不透明 ID，不得包含 prompt 预览、工具参数、审批正文或问题内容；用户打开 App 后再从
  E2EE 通道读取详情。Relay 会把真实来源 `deviceId` 覆盖写入推送 data；App 点击通知时先切换到已配对的来源电脑，
  再按 `sessionId` 打开会话。旧通知没有 `deviceId` 时按当前电脑处理。Bridge 只发送 `kind/sessionId/eventId/stopReason`；
  Relay 丢弃其他字段并根据 `kind=approval|question|completed` 生成固定文案，未知 kind 不触发推送。
- 可选完成 Webhook 同样只允许 `sessionId/stopReason`，不得包含 prompt 预览；公网配对交换按可信来源 IP 限流。
- Bridge 会过滤 DSH 全局会话索引，只暴露配置工作区及本插件创建的受控 worktree；`session.create`、恢复、文件与 Git
  操作统一执行相同根目录校验，不能用伪造 `cwd` 扩大手机端权限。
- 文件读取、搜索和附件目录还会校验文件系统真实路径并忽略符号链接，工作区内指向外部的 symlink/junction 不能绕过边界；
  worktree 会话的附件只写入对应 worktree。
- Bridge 自动注册前验证 HTTPS 与 WSS 使用同一主机、端口和固定 `/ws` 路径；公网拒绝明文，只有 `localhost`、
  `127.0.0.1`、`::1` 回环调试可使用 HTTP/WS，避免恢复密钥被跨主机配置泄露。
- 重复、乱序、版本不支持或认证标签失败一律失败关闭，不允许降级成明文重试。
- Relay 根据配对元数据强制帧类型：E2EE 配对只转发 `sealed`，明文 `command` 返回 `e2ee-required`。Bridge 独立执行
  同一策略；手机端会清除缺少密钥的历史配对并要求重新扫码，因此仅盗取 session token 而没有手机私钥不能控制电脑。
- App 也必须验证入站方向：除 `ready`、心跳、设备离线状态和 Relay 自身可产生的传输层失败外，成功响应、
  ACP/Queue/Goal 更新与审批事件都必须位于 Bridge 认证的 `sealed` 信封中；明文业务帧必须拒绝并关闭连接。
- Bridge 重连时 Relay 以 `1012 bridge-reconnected` 关闭该设备的既有手机连接，App 自动重连并获得新的
  `clientId`/E2EE context；手机断开时 Relay 向 Bridge 发送 `client.closed` 清理通道和订阅状态。
- Bridge 到 Relay 的失败重连采用带随机抖动、最长 30 秒的指数退避，握手成功后归零；手机端采用 2/4/8/15/30 秒
  退避并在前台恢复时主动做加密 `ping` 健康检查。

Bridge 密码原语、配对公钥交换、Relay `sealed` 路由、Android 系统密码通道、iOS CryptoKit 和 Flutter Gateway
均已进入源码。App 不保存缺少 Bridge 公钥或手机私钥的新配对，初始化失败时必须失败关闭，禁止降级明文；
安全存储中缺少密钥的历史配对会在恢复时移除并提示重新扫描插件二维码。
在 Flutter 3.50.1 与 macOS/Xcode 完成平台构建验证前，正式公网部署仍不得宣称 E2EE 已通过发布门禁。

## 2. Relay HTTP API

### `GET /health`

无鉴权，仅用于探活；不得返回设备标识、名称、平台或其他用户元数据。详细设备清单必须走管理员接口。

```json
{
  "ok": true,
  "protocol": 1,
  "uptimeMs": 12345,
  "devicesOnline": 1,
  "clientsConnected": 1
}
```

### `GET /ready`

无鉴权，供编排器判断实例是否可接流量。最近一次状态持久化失败时返回 `503`；响应只暴露
`persistent`/`memory` 模式，不返回状态文件路径或底层错误。正式 Compose 使用此端点做健康检查。

```json
{ "ok": true, "protocol": 1, "storage": "persistent" }
```

### `GET /api/devices`

需要 `Authorization: Bearer <RELAY_ADMIN_TOKEN>`。

```json
{ "devices": [ { "deviceId": "...", "name": "...", "platform": "...", "connectedAt": 1700000000000 } ] }
```

### `POST /api/bridges/enroll`

托管 Relay 开启自动注册时，首次安装的 Bridge 发送插件生成的随机 UUID 身份：

```json
{ "deviceId": "dsh-123e4567-e89b-42d3-a456-426614174000", "recoverySecret": "<256-bit base64url>", "name": "工作电脑", "platform": "win32 · ACP v1" }
```

Relay 返回只展示一次、只绑定该 `deviceId` 的 Bridge 凭据：

```json
{ "deviceId": "dsh-...", "token": "...", "createdAt": 1700000000000, "recovered": false }
```

`recoverySecret` 与设备身份一同保存在权限受限的 `identity.json`，Relay 只持久化其 SHA-256 摘要。`host.json` 中的
Bridge token 丢失时，携带相同恢复秘密再次注册会原子轮换 token、返回 `200 recovered=true`，并立即关闭旧 Bridge/手机
连接；错误恢复秘密返回 `409 device-already-enrolled`，旧 token 不受影响。非插件随机身份返回 `400 device-id-invalid`。
首次签发的凭据和绑定关系写入 Relay 持久状态，Bridge token 写入本机 `host.json`。Relay 对该端点单独按来源 IP 限流并设置总容量；运维共享
`RELAY_BRIDGE_TOKEN` 只保留给自托管兼容模式。

管理员可通过 `GET /api/bridges` 查看不含 token 的注册清单，并用
`DELETE /api/bridges/<deviceId>` 吊销设备。吊销会同时移除该设备的手机 session token、断开 Bridge 与手机连接，并把
设备身份加入持久封禁清单，匿名注册不能绕过。管理员确认后可调用 `POST /api/bridges/<deviceId>/restore` 解除封禁。

### `POST /api/pairings`

需要 admin token。请求 `{ "deviceId": "office-pc" }`。

```json
{
  "code": "AB12CD34EF",
  "device": { "deviceId": "office-pc", "name": "工作电脑", "platform": "win32 · ACP v1" },
  "expiresAt": "2026-01-01T00:00:00.000Z"
}
```

失败：`409 { error: { code: "device-offline", message: "..." } }`。
> 注意：HTTP 层沿用 `{ "error": { code, message } }` 包装，`/health` 与成功响应不带 `error`。

### `POST /api/pairings/exchange`

无需鉴权，凭一次性配对码换取设备级 token。

请求 `{ "code": "AB12CD34EF" }`。

```json
{
  "token": "…base64url…",
  "deviceId": "office-pc",
  "device": { "deviceId": "office-pc", "name": "工作电脑", "platform": "win32 · ACP v1" },
  "expiresAt": "2026-02-01T00:00:00.000Z"
}
```

失败：`404 pairing-invalid`、`409 device-offline`。

### `GET /api/session`

需要 `Authorization: Bearer <设备 token>`。用于 App 启动时校验本地 token 是否仍有效。

```json
{
  "deviceId": "office-pc",
  "device": { "deviceId": "office-pc", "name": "工作电脑", "platform": "win32 · ACP v1" },
  "expiresAt": "2026-02-01T00:00:00.000Z"
}
```

失败：`401 unauthorized`（token 未知或已过期）。

### `POST /api/session/refresh`

需要有效设备 token。活跃 App 在到期前七天调用，Relay 延长同一个 token 的 `expiresAt` 并持久化，不中断当前
WebSocket 或 E2EE 身份。已过期或已吊销 token 返回 `401 unauthorized`。

### `DELETE /api/session`

需要设备 token。注销当前 token（App 的“取消配对”），返回 `{ "revoked": true }`。Relay 同时删除该会话绑定的
push token，并立即断开使用旧 token 的 WebSocket。若 Relay 暂时不可达，App 会在系统安全存储中持久保存最小吊销记录，
在下次启动、连接成功或从后台恢复时重试；`unauthorized` / `session-expired` 表示旧 token 已不可用，可安全结束重试。
Relay 必须同时断开该 token 建立的 WebSocket。

## 3. Relay WebSocket

连接：`GET /ws?role=bridge|client`，凭据通过 `Authorization: Bearer <token>` 握手头传递。
`role=bridge` 优先用自动注册签发的设备独立 token 鉴权，并在 `hello` 时校验 token 绑定的 `deviceId`；自托管旧部署
可继续使用受限的 `RELAY_BRIDGE_TOKEN`。`role=client` 用手机设备 token 鉴权。Bridge token 不能访问 HTTP 管理 API；
旧部署未设置共享 Bridge token 时会兼容回退到 admin token。鉴权失败直接断开（不升级）。

### 握手

客户端/桥在连接后第一条报文必须是 `hello`。

- client → relay：`{ "type": "hello", "protocol": 1 }`
- bridge → relay：`{ "type": "hello", "protocol": 1, "deviceId": "office-pc", "name": "工作电脑", "platform": "win32 · ACP v1" }`

relay → 双方：`{ "type": "ready", "role": "client|bridge", "id": "<连接 id>", "deviceId": "office-pc", "device": { "deviceId", "name", "platform", "connectedAt" } }`

非 `hello` 的第一条报文：关闭连接（1008）。

### 心跳

relay 每 20 秒发送 `{ "type": "ping", "at": <ms> }`；对端必须回 `{ "type": "pong", "at": <ms> }`（原样回传 `at`）。
连续两次未回 pong（约 40 秒）时 relay 关闭该连接。relay 也接受对端主动发起的 `ping` 并回 `pong`。
间隔与容忍次数可通过 `RELAY_HEARTBEAT_MS`、`RELAY_HEARTBEAT_MISS_LIMIT` 覆盖。

Bridge 与 App 都必须实现 pong，否则会被周期性断开。

### 命令转发

client → relay：

```json
{ "type": "command", "requestId": "uuid", "action": "session.list", "payload": { } }
```

relay → bridge 时追加 `clientId`。bridge → relay → client：

```json
{ "type": "response", "clientId": "...", "requestId": "uuid", "result": { } }
{ "type": "response", "clientId": "...", "requestId": "uuid", "error": { "code": "...", "message": "..." } }
```

目标设备离线时 relay 直接回：

```json
{ "type": "response", "requestId": "uuid", "error": { "code": "device-offline", "message": "目标电脑当前离线" } }
```

### 主动事件

bridge → relay → client：

```json
{ "type": "acp.update", "clientId": "...", "sessionId": "...", "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "…" } } }
{ "type": "acp.update", "clientId": "...", "sessionId": "...", "update": { "sessionUpdate": "model_retry", "retryId": "r1", "retry": 2, "maxRetries": 5, "delayMs": 600, "reason": "TRANSPORT" } }
{ "type": "acp.update", "clientId": "...", "sessionId": "...", "update": { "sessionUpdate": "native_state", "running": true, "turnStartedAt": 1700000000000, "turns": 1, "steps": 173, "turnSteps": 173, "turnTokens": 56800000, "retries": 2, "usage": { "inputTokens": 1234, "outputTokens": 567, "totalTokens": 567890, "cacheReadTokens": 560000 }, "provider": "opencode", "model": "deepseek-v4.1-flash", "contextWindow": 1000000, "cacheHitPercent": 98, "contextRemainingPercent": 43 } }
{ "type": "queue.update", "clientId": "...", "sessionId": "...", "running": true, "items": [ { "id": "...", "text": "...", "mode": "queue" } ] }
{ "type": "event", "clientId": "...", "sessionId": "...", "event": { "type": "waterfall", "event": "approval/request", "eventId": "...", "request": { "title": "...", "reason": "...", "options": [ ... ] } } }
{ "type": "event", "clientId": "...", "sessionId": "...", "event": { "type": "cancel", "eventId": "..." } }
{ "type": "bridge.status", "clientId": "...", "acp": "ready|restarting|failed|offline", "message": "..." }
```

`event` 类型 `cancel` 表示该审批/问答已失效（超时、已由其他客户端回答、ACP `$/cancel_request` 主动撤销，或 ACP
进程重启），App 必须移除对应卡片。
App 必须按 `sessionId` 隔离 `acp.update`、`queue.update`、`goal.update` 与 `event`，切换会话期间到达的旧会话事件不得污染当前视图。

只读原生日志投影的 `acp.update` 可携带 `at`（桌面端事件 Unix 毫秒时间）；`model_retry` 由 `llm/retry` 生成，同一次重试的
`llm/retry-started` 不重复生成行。`native_state` 是只读跟随的进度快照：Bridge 在轮次开始/结束、步数或 usage 改变时广播，
来源与 `session.follow.nativeState` 相同（见下）。

### 连接错误

```json
{ "type": "error", "requestId": "uuid?", "error": { "code": "invalid-json|not-authorized|rate-limited|internal|session-expired", "message": "..." } }
```

`session-expired` 也允许以 `{ "type": "response", "requestId", "error": { "code": "session-expired" } }` 的形式回给正在等待结果的命令，
让 App 的挂起请求立即失败而不是等超时；随后 relay 关闭该连接（1008）。

Relay 对同一 IP 的 `hello`/`command` 速率做基本限流（默认 60 次/10 秒），超限回 `rate-limited` 并保持连接。
每 IP 并发连接数默认上限 20，超出直接拒绝升级。反向代理部署时用 `RELAY_TRUST_PROXY=1` 让 relay 信任
`X-Forwarded-For` 的第一个地址作为限流键，默认关闭。

### Relay → Bridge 控制消息

```json
{ "type": "client.closed", "clientId": "..." }
```

Bridge 收到后应清理该 client 的订阅；收不到也不能报错（App 断线由 relay 侧兜底）。

### 插件自助配对

Bridge 完成 `hello` 后可发送 `{ "type": "pairing.create", "requestId": "uuid" }`。Relay 只为当前已鉴权的
Bridge 身份创建配对码，返回 `{ "type": "pairing.created", "requestId", "code", "device", "expiresAt" }`。
手机成功兑换后，Relay 向该 Bridge 发送 `{ "type": "pairing.consumed", "code" }`；Bridge 必须仅在 `code`
仍对应当前展示二维码时撤下它并立即申请新码，忽略迟到的旧通知。
Bridge 将它编码为 `dsh-remote://pair?relay=<https>&ws=<wss>&code=<一次性码>&key=<Bridge P-256 公钥>`。
`key` 必须直接取自 Bridge 本机持久 E2EE 身份，不能使用 Relay 回显值。Android intent filter 与 iOS URL scheme
都会把该链接交给客户端；冷启动和运行中唤起均可直接完成配对，Relay 地址只接受 HTTPS/WSS。App 在保存 token 前
逐字比较交换响应中的 `e2ee.bridgePublicKey` 与二维码公钥；缺失或不匹配时立即尝试吊销新 token 并失败关闭。
只输入短配对码不能证明电脑身份，因此移动端不接受该降级路径。
该能力不授予设备枚举或为其他设备创建配对码的权限，因此插件不需要 Relay admin token。

## 4. Bridge 命令

`action` + `payload`，成功返回 `result`，失败返回 `error`。

### `bridge.info`

Bridge 0.3.16 起仅在加密连接的响应中添加 `hostname`，每次请求时读取系统主机名。`name` 保留配对别名。手机按设备缓存非空的主机名，旧版 Bridge 未提供时沿用缓存，没有缓存时依次显示配对名、设备 ID。配对、注册和 Relay 的 `hello` 不新增字段。

```json
{
  "deviceId": "office-pc",
  "name": "工作电脑",
  "hostname": "OFFICE-PC",
  "platform": "win32 · ACP v1",
  "workspace": "D:\\work\\sample",
  "version": "0.3.16",
  "protocol": 1,
  "acp": { "name": "deepseek-harness-acp", "version": "0.0.1", "protocolVersion": 1 },
  "capabilities": { "resume": true, "close": true, "list": true, "images": false }
}
```

### `ping`

```json
{ "at": 1700000000000, "serverTime": 1700000000012 }
```

### `session.list`

Bridge 0.3.9 起，加密客户端拉取列表后可收到 `sessions.running` 增量事件。例如

```json
{"type":"sessions.running","items":[{"id":"session-example","running":true}]}
```

事件只包含该客户端上次列表中运行状态变化的会话。Bridge 每 2.5 秒检查一次，结合队列、ACP 状态、待处理交互和桌面活动会话的原生日志轮次。客户端只更新非当前会话的标识，当前会话以 `session.follow` 快照及后续实时事件为准。重新连接时再拉取列表。旧客户端可忽略此事件。

payload 可选 `{ "includeArchived": true, "includeSubagents": false, "cwd": "D:\\work\\sample" }`。

```json
{
  "items": [
    {
      "id": "session-4fe1bd4c-…",
      "sessionId": "session-4fe1bd4c-…",
      "title": "把 PSD 转成 Spine 骨骼",
      "cwd": "D:\\work\\sample",
      "createdAt": 1700000000000,
      "updatedAt": 1700000500000,
      "running": false,
      "pinned": false,
      "archived": false,
      "origin": "user|subagent",
      "messageCount": 12,
      "preview": "把 PSD 转成 Spine 骨骼…",
      "historySource": "dsh-native|acp|unknown"
    }
  ]
}
```

排序：`pinned` 优先，其次 `updatedAt` 降序。
`title` 缺失时回退到首条用户消息前 40 个字符，再回退到 `新会话`。
默认只返回顶层用户会话；`origin = "subagent"` 或带 `parentSession` 的子代理会话属于父会话内部执行细节，
不进入手机顶层会话列表（审批、Goal 与 `activity.list` 也不把子代理算作独立会话）。
`includeSubagents: true` 仅用于显式诊断/本机工具，移动端不传此值。

### `session.create`

payload `{ "cwd": "..." }` → `{ "sessionId": "...", "cwd": "..." }`

### `session.fork`（能力协商）

手机检查 `bridge.info.capabilities.fork`。ACP 支持 `session/fork` 时可携带 `cursorId`。加密配对且桌面会话服务支持分叉时，Bridge 另公布 `forkAt`。请求中必须有源 `sessionId`，省略位置时由 DSH 选择最近可用的分叉点。指定回复时传原生日志的 `atSeq`。实时回复暂缺序号时可传 `replyText`，仅当历史完整且能唯一匹配时继续。分叉返回独立的 `sessionId/cwd/forkedFrom`，不重放原提示。

### 桌面会话与语音

- 仅加密配对可使用桌面服务。若 `capabilities.desktop` 为真，`session.create` 可传 `desktop: true`。`session.follow` 的 `transport` 为 `dsh-desktop` 时，发送、停止与配置变更经桌面服务执行，消息通过原生日志同步。可选权限、模式、模型及推理强度来自当前会话，桌面审批由 DSH 的审批链分发。本次 Bridge 运行期间由手机创建或分叉的桌面会话，存在加密订阅且审批事件传到插件时，手机可选择允许一次或拒绝。未接管的请求沿用 DSH 的原有审批流程。

- 当 `session.follow.nativeGoals` 为真时，`goal.update` 接受 `operation` 的 create、edit、pause、resume 和 clear。创建和编辑传 objective，其余变更及编辑均带当前目标的 `ref: {id, revision}`。版本不匹配时拒绝执行。目标状态来自 DSH goals 服务。客户端按 phase 和 activation 渲染状态，点目标查看轮次和阻塞原因，完成后隐藏。实际推进由桌面端 goal-round-driver 执行。普通 ACP 模式仍只在后续提示中附加目标。
- `capabilities.speech` 表示有转写服务。`speech.catalog` 返回服务标识、名称、处理位置、语言和录音秒数上限。手机对非本地识别先征得同意，再请求麦克风。用 `speech.transcribe` 传 `providerId/location/audioBase64`，音频为单声道 16 kHz PCM16 WAV。服务或位置变更时拒绝转写。`speech.cancel` 只取消本客户端的转写。返回文字写入草稿，用户自行决定是否发送。
- `file.search` 支持 `namesOnly: true`，只匹配工作区相对路径，最多返回 12 个文件。手机用此模式补全 `@路径`，不读取文件内容。

### `session.history`

Bridge 0.3.19 起，加密中继首屏的历史目标为 192 KiB，向前翻页目标为 384 KiB，按封装加密前的 JSON 计。单条较大记录保持完整。局域网直连保持原窗口。桌面端支持实时模型同步时，首屏可先返回空的 `configOptions`，随后由 `session.config.update` 补齐。

已加密且仍订阅该会话的手机可用 `{sessionId, cursor}` 向前翻页。cursor 来自上次响应的 `historyCursor`。每页 `history` 按时间正序，严格位于上一页之前。没有游标时已到开头。历史改写导致边界失效时返回 `history-changed`，需要重新获取快照。读取历史不会执行 resume、切换订阅或改变实时事件游标。

### `session.follow`

payload `{ "sessionId": "..." }` → 订阅该会话的实时更新。

```json
{
  "subscribed": true,
  "resumable": true,
  "readOnlyReason": "",
  "transport": "acp-v1",
  "session": { "id": "...", "title": "...", "cwd": "...", "createdAt": 0, "updatedAt": 0 },
  "history": [ /* 见下 */ ],
  "historyCursor": "可选的不透明游标",
  "historySource": "dsh-native|bridge-cache",
  "nativeState": null,
  "updateSeq": 42,
  "catchUpUpdates": [
    { "updateSeq": 42, "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "…" } } }
  ],
  "queue": { "running": false, "items": [] },
  "goal": null,
  "pendingInteractions": []
}
```

`resumable: false` 表示 ACP 拒绝接管该会话（子会话、已结束会话，或正被另一个 dsh 进程写入）。
此时 `readOnlyReason` 区分 `session-busy`（明确的写入锁冲突）、`session-provider-missing`（ACP 未加载会话所用服务商）、`session-resume-failed`（其他内部错误）与 `session-not-resumable`（不可恢复）。空字符串仅用于可写会话。
Bridge 优先使用 DSH 桌面已加载的会话。默认 ACP 启动时从 DSH 桌面配置中的 `llm-pi-ai` 读取使用环境变量的 HTTPS 模型服务商，初始化后清理临时配置。不会加载工作区配置、复制密钥或覆盖权限设置。修改这类模型配置后，下一次 ACP 启动时生效。
`nativeState` 是只读跟随的进度与用量快照（无法恢复时非空）：`running`、`turnStartedAt`、`turns`、`steps`、`turnSteps`、
`turnTokens`、`retries`、`usage`、`provider`、`model`、`contextWindow`、`cacheHitPercent`、`contextRemainingPercent`。
它由桌面端原生日志的 `turn/start|end`、`assistant/message.usage`、`request/context`、`llm/retry` 计算，手机端与桌面端底部
状态及「深度求索中，用时 …」使用同一份事实；变化时以 `native_state` 实时推送，不写入历史缓存窗口。只读历史还会把
`llm/retry` 投影为 `model_retry` 行，以显示「已重试模型请求 (2/5) · 1s」。
此时 `history` 仍然可按页读取，但客户端必须进入只读状态，不允许 `session.prompt`。
只读不等于静态快照：只要还有订阅者，Bridge 会继续只读跟随 DSH 原生 `session.v*.jsonl.zstd` 的追加帧，
把桌面端新产生的用户消息、assistant 思考/回复、`tool_call`/`tool_call_update` 与 `plan` 更新投影为同形的
`acp.update`（`updateSeq` 继续单调递增，不写入 `catchUpUpdates` 历史窗口之外的内容），并在最后一个订阅者离开后停止跟随。
因此手机端可以实时看到被桌面占用会话的进展，但写入仍需回到电脑端，或由用户新建会话/使用提供方支持的原生 fork。

历史条目：

```json
{ "at": 1700000000000, "kind": "user", "text": "你好" }
{ "at": 1700000000000, "kind": "update", "update": { "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "…" } } }
```

同一会话允许多个客户端订阅；`session.follow` 不得踢掉已有订阅者。
客户端断线时 Bridge 自动移除订阅，不保留死连接。
为避免历史读取期间发生的实时更新被较旧快照覆盖，Bridge 为每个会话维护单调递增的 `updateSeq` 与有界内存 journal：
读取历史前记录起点，读取完成后把窗口内更新放入 `catchUpUpdates`，再切换到实时订阅。实时 `acp.update` 同样携带
`updateSeq`；App 先恢复历史，再应用 catch-up 和缓冲事件，并按序号去重。journal 仅覆盖单次历史读取窗口，不替代持久历史。
未决审批和 ACP form 问答不因手机短暂断线立即取消；它们会保留到交互超时，并通过下一次
`session.follow.pendingInteractions` 补发。这样 App 重连恢复历史、队列、Goal 和当前决策点，而不依赖 Relay 读取业务内容。手机从后台恢复并通过系统身份验证后，
会先通过加密通道发送 `ping`；健康连接重新读取活动列表并 `session.follow` 当前会话，假在线或超时连接则先关闭再完整重连。
应用处于 hidden/paused/detached 时，后台事件不得主动拉起 Face ID、指纹或系统密码界面。

当 `bridge.info.capabilities.queueStart` 为 true 时，Bridge 在排队提示实际开始执行的那次 `queue.update` 中附带 `started: { id, text }`。手机按提示 ID 将最终正文加入时间线，等待期间仅在队列中显示，删除未执行的提示不产生气泡。普通队列快照不重复携带 started。编辑队列正文保留目标和附件。

### `session.prompt`

payload `{ "sessionId", "text", "content": [ 内容块 ], "mode": "queue|steer", "promptId"? }`

正式客户端总是生成稳定的 `promptId`。Bridge 对排队中、执行中以及最近 128 个已完成 ID 执行幂等去重，完成回执与 Queue
一起持久化；响应丢失后的同 ID 重试只返回当前 `queued|running|completed` 状态，不会再次执行任务。
手机会在内存中保留尚未确认的提示；断线重连或前台恢复后使用同一 `promptId` 自动重试。取消配对或凭据失效时清除对应
设备的待确认内容，不把提示正文写入普通文件或 Relay。
`content` 内容块：`{ "type": "text", "text": "…" }`、`{ "type": "image", "mimeType": "image/png", "data": "<base64>" }`。
ACP 工具更新可能把这些内容块包在 `{ "type": "content", "content": <内容块> }` 中；App 必须递归解包，
把图片保留在对应工具卡片内，并把 `terminal`、`diff` 等结构化条目渲染为可读摘要，不能把截图退化成 JSON 文本。

Bridge 会按 ACP 能力改写内容块：

- ACP 的 `promptCapabilities.image === false`（当前 DSH 就是这种情况）时，图片会写入工作区
  `.dsh-remote/attachments/`，并以文本块引用该路径，让 agent 用自己的文件工具打开；
- 单块内联文本超过 256 KiB 时同样落盘并引用，避免撑爆模型上下文；
- 附件上限 10 MiB，超限返回 `error.code = "attachment-too-large"`，空内容返回 `attachment-invalid`。

返回 ACP 的 `{ "stopReason": "end_turn|max_tokens|cancelled|..." }`。
`mode: "steer"` 时优先检查 ACP 初始化结果的 `_meta.steering.supported`：

- 支持时调用 `_session/steering`，带 `_meta.steering.idleBehavior = "promptRequired"`，把内容注入当前 turn；
- 返回 `injected` 表示真正进入运行中 turn；若竞态返回 `promptRequired`，Bridge 保留输入并转入正常 Queue 生命周期；
- 不支持原生 steering 时才采用兼容路径：发送 `session/cancel`，再把纠偏插到队列头部。App 必须明确显示这是取消后重发，不能把它描述成原生注入。

原生 steering 落地后提供方会发送 `user_message` 更新；App 对本地乐观消息按内容去重，多客户端发送的不同纠偏仍正常进入时间线。
会话不可接管时，`error.code` 使用上面列出的只读原因。

### `session.prompt.rewind`

payload `{ "sessionId", "cursorId" }` → `{ "rewound": true }`。

Bridge 在 ACP v1 初始化时声明 `clientCapabilities.session.cursors` 与 AIR `sessionRewind`。只有提供方在初始化结果中确认
`sessionRewind`，并通过 `cursor_update` 为最近用户提示公布带 `rewind` 能力的游标时，`bridge.info.capabilities.promptEdit`
才为真、`session.follow.editablePrompt` 才返回该游标。Bridge 随后调用 ACP `_session/rewind`，真实删除该提示及其后的
会话历史；成功后广播 `session.rewound`，并在 Bridge 缓存写入 `kind: "rewind"` tombstone，确保断线重放不会恢复已删除内容。

任务运行中、Queue 非空、游标过期、提供方拒绝或未公布能力时全部失败关闭。回滚只改会话历史，不还原工作区文件；
App 必须明确提示这一点，再把用户修改后的内容作为新的 `session.prompt` 发送。

### `session.cancel`

payload `{ "sessionId" }` → `{ "cancelled": true }`

### `tool.cancel` / `terminal.cancel`

- `tool.cancel` payload `{ "sessionId", "toolCallId" }` → `{ "accepted": true }`
- `terminal.cancel` payload `{ "sessionId", "terminalId" }` → `{ "accepted": true }`

Bridge 只在对应 `tool_call` / `tool_call_update` 或 `terminal_update` 明确公布
`capabilities.cancel` 时接受精确停止。工具进入 `completed/failed/cancelled`，或终端已有 `exitStatus` 后，入口立即失效；
未公布能力、实体不存在及已结束状态一律失败关闭，不退化成整个 `session.cancel`。这些能力状态写入 Bridge 补充历史，
因此手机断线重连后仍能恢复正确的按钮状态。

### 待发送队列

- `session.queue.update` `{ "sessionId", "promptId", "text", "mode"? }`：编辑尚未开始执行的 Queue/Steer 项。
- `session.queue.remove` `{ "sessionId", "promptId" }`：删除尚未开始执行的队列项。

两者都返回最新 `{ "running", "items" }`。已经开始执行或不存在的项目返回
`queue-item-not-found`；Bridge 历史只在项目真正开始执行时落盘，因此不会保留被编辑前或已删除的文本。

### ACP 会话配置

`session.follow` 会返回 `configOptions`。这些选项完全来自 DSH 的 ACP `session/new` / `session/resume` 响应，
Bridge 仅规范化为 `{ id, name, description, category, type, currentValue, options }`，不会自行制造 Plan、模型或速度选项。

- `session.config.set` `{ sessionId, configId, value }` → `{ items }`
- `type: "select"` 的值必须属于 DSH 提供的 `options[].value`；`type: "boolean"` 必须传布尔值。
- Bridge 校验后调用 ACP `session/set_config_option`，并广播 `session.config.update` 最新完整快照。
- ACP 的 `config_option_update` 也会替换 Bridge 快照并实时广播。未知配置或越界值失败关闭。

因此手机可以在 DSH 实际暴露时呈现 `mode`（含 Plan/Code）、`model`、`speed`、`thought_level` 等类别；
DSH 未暴露时界面不显示占位控件。

### ACP 动态 Slash Commands

`session.follow` 同时返回 `availableCommands`，来源是 ACP 会话响应或 `available_commands_update`。Bridge 只接受
ACP 已知的普通命令类型，过滤空白/超长/含空格名称、未知类型和重复项，并规范化为
`{ name, description, acceptsInput, inputHint }`。变化通过 `session.commands.update` 广播完整替换快照。

手机命令面板把这些命令列在本地 `/status`、`/side`、`/goal`、`/review` 之后。用户选择后，命令以第一个文本块开头的
`/<name>` 形式通过标准 `session.prompt` 发送，参数仍由用户明确填写。这样 DSH 真正提供 `/compact` 等命令时可以直接使用；
没有被 ACP 公布的命令不会显示或猜测。兼容 ACP v1 的更新先于 `session/resume` 响应场景：响应未明确携带命令字段时，
不得用空列表覆盖刚收到的更新。

### ACP 上下文用量

Bridge 接收 ACP `usage_update`，严格校验 `used`、`size` 以及可选 `{ amount, currency }` 成本后，保存每个会话的最新快照，
通过 `session.usage.update` 实时广播，并在下次 `session.follow.usage` 中补发。手机 `/status` 仅在 DSH 实际上报时显示
上下文占用百分比、token 数和累计成本；不得把消息长度或模型输出量猜成上下文用量。兼容 ACP v2 的成本补丁语义：
省略 `cost` 保留上次累计值、`cost: null` 清空、合法对象替换；非法成本更新整条拒绝，避免展示错误金额。

### ACP 计划

Bridge 在 ACP v1 初始化时声明 `clientCapabilities.plan`，并继续把 `plan`、`plan_update`、`plan_removed` 作为普通加密
会话更新转发和写入历史。手机将 v1 checklist 与 v2 identified/markdown plan 投影成独立计划卡片：相同 `planId`
原位替换，`plan_removed` 精确移除；待办、进行中、完成和取消状态使用不同标记。Plan 模式是否可选择仍完全由 DSH 的
`configOptions` 决定，计划展示能力不会自行切换工作模式。

### ACP 上下文压缩与通知

Bridge 在 ACP v1 初始化时同时声明 `clientCapabilities.session.compaction` 与
`clientCapabilities.session.notices`。`compaction_update` 和 `compaction_summary_chunk` 经端到端加密转发并写入会话历史；
手机按 `compactionId` 维护一张位置稳定的卡片，支持 `in_progress/completed/failed/cancelled` 状态、摘要完整替换、摘要分块追加、
显式清空与错误信息。因此 `/compact` 由 DSH 实际提供时，用户不仅能发送命令，也能看到协议级执行进度和压缩结果。

`notice` 是瞬时的会话通知：Bridge 只向当前订阅设备实时广播，不写入恢复历史，避免断线重连后重放已经过期的提示；
手机按 `info/warning/error` 呈现独立通知条，不把它伪装成 assistant 消息。

### ACP 任务状态与子任务

Bridge 的 ACP v1 初始化声明 `clientCapabilities.subagents`。收到 `subagent_update` 后，Bridge 按父会话维护子会话 roster，
保留标题、说明、工作目录、可取消能力和 `running/requires_action/idle/unknown` 状态；子会话自己的 v2 `state_update`
会同步回父会话 roster。`session.follow` 返回 `runtimeState/subagents` 快照，变化通过
`session.state.update` 与 `session.subagents.update` 广播，`activity.list` 使用这些协议状态而不只依赖本地 Queue 猜测。

子会话的消息、思考、工具、计划和协作消息通过 `acp.child.update` 路由给父会话订阅者；`session.follow.subagentUpdates`
从有界 journal 补发最近更新并以 `childSessionId + updateSeq` 去重。子任务发起的审批同样路由到父会话，审批卡携带
`childSessionId`，不会因父会话没有订阅子 ID 而丢失。

手机把子任务显示为独立状态卡片，并在任务页和 `/status` 展示子任务数量、状态及最近进展。子会话仍是受限会话：本协议
不会对它发送普通 `session.prompt/resume/close`；仅当 roster 明确公布 `capabilities.cancel` 时，`subagent.cancel`
才会转发该子会话的 `session/cancel`，否则失败关闭。

### 持续 Goal

- `goal.get` `{ "sessionId" }` → `{ "goal": null|{ "objective", "status", "createdAt", "updatedAt" } }`
- `goal.update` `{ "sessionId", "objective", "status": "active|complete" }` → `{ "goal": ... }`

Goal 保存在电脑端会话元数据中，`session.follow` 会一并返回；活动 Goal 会作为持续约束附加到后续 ACP prompt，
更新后向当前订阅者广播 `goal.update`。

### `session.close`

payload `{ "sessionId" }` → `{ "closed": true }`。
ACP 不支持 `session/close`、会话未在 ACP 中打开、或 ACP 拒绝时返回 `{ "closed": false }`（不是错误）。

### `sidechat.create`

payload `{ "parentSessionId", "question" }` → `{ sessionId, cwd, title, sideChat: true, parentSessionId }`。
Bridge 在父会话同一工作区创建独立 ACP 会话并持久化父子关系；它使用独立 Queue，因此不会取消或 steer 主任务。

### `activity.list`

返回多会话统一任务状态：`running`、`queued`、`waiting_approval`、`waiting_input`、`complete` 或 `idle`，并附带
`pendingApprovals`、`pendingQuestions`、排队消息数与 Goal 快照。手机任务页用它集中查看和跳转，不需要逐个 follow 会话。
Bridge 会把尚未完成的 Queue（包括进程退出时正在发送的条目）写入本机 session state。Bridge 重启后，下一次
`session.follow` 会恢复并继续发送；`activity.list` 在尚未打开会话时也能显示这些待处理条目。

移动端按 ACP 消息流投影时间线：相邻且属于同一 `messageId` 的 `agent_message_chunk` /
`agent_thought_chunk` 会增量合并为一条消息；没有 `messageId` 时仅合并相邻同角色 chunk。用户消息、工具调用、计划、
通知以及不同 `messageId` 都会形成硬边界，避免断线历史重放产生碎片气泡或把两个独立回复错误拼接。

### `session.meta.update`

payload `{ "sessionId", "pinned"?, "archived"?, "title"? }` → 更新后的元数据对象。

### `event.answer`

审批：payload `{ "eventId", "allow": true|false, "optionId"? }` → `{ "answered": true }`
找不到 `eventId` 时返回 `error.code = "permission-expired"`（失败关闭）。
`optionId` 必须是 ACP 提供的选项之一；否则按 `allow` 选择 `kind` 前缀匹配项，仍找不到则取消。
回答成功后 Bridge 向该会话的其他订阅者广播 `event` / `cancel`，让重复的审批卡片立即消失。

ACP v2 `session/request_permission` 的 `title`、Markdown `description` 与 `subject` 必须保留在 E2EE 业务信封中。
`subject.type=command` 时手机完整展示命令与工作目录；`subject.type=tool_call` 时先按 `toolCallId` 将 subject 中的工具补丁
应用到时间线，再展示审批。Bridge 对 option ID 去重并限制字段大小，但不把自定义 option kind 擅自改写成允许或拒绝；手机
始终把用户点击的原始 `optionId` 返回，由 Agent 按其语义决定。上游用 `$/cancel_request` 撤销未决请求时，Bridge 返回
`outcome.cancelled` 并同步移除所有手机上的卡片。上下文过大或格式无效时不提供可点击选项，失败关闭。

ACP 结构化问答：payload `{ "eventId", "action": "accept|decline|cancel", "content"?: { ... } }`。
`accept` 时 Bridge 按原始 form schema 校验字段类型、必填项、枚举和数值/长度边界；额外字段、错误类型或越界值返回
`elicitation-answer-invalid` 且不消费请求。`decline` 表示用户明确拒绝，`cancel` 表示关闭或暂不回答，两者不带内容。
失效请求返回 `interaction-expired`。Bridge 只声明 `clientCapabilities.elicitation.form`，不声明或打开 URL 模式，避免未审计的
外部认证链接从 agent 直接拉起手机浏览器。

### 文件与 Git

- `file.list` `{ sessionId, path }` → `{ items: [ { name, path, directory, bytes, modifiedAt } ] }`
- `file.read` `{ sessionId, path }` → `{ path, kind: "text|image|binary", bytes, text?, data?, mediaType?, language? }`
- `file.search` `{ sessionId, query, path? }` → `{ items: [ { path, directory, match, line?, preview? } ] }`
- `git.status` `{ sessionId }` → `{ items: [ { status, path } ] }`
- `git.diff` `{ sessionId, path? }` → `{ text, truncated }`，统一包含未暂存、已暂存和未跟踪文件；rename/copy 状态保留 `oldPath`

所有路径解析到会话工作区根内，越界返回 `error.code = "path-outside-workspace"`。
`file.read` 超过 10 MiB 返回 `file-too-large`；`git.diff` 超过 2 MiB 截断并置 `truncated: true`。

### `worktree.create`

payload `{ sessionId, name, base? }` → `{ sessionId, path, branch, cwd }`

## Relay 状态持久化

设置 `RELAY_STATE_FILE` 后，单实例 Relay 会用原子替换方式保存设备元数据、未过期配对码、设备 token、推送注册与双方 E2EE 公钥。
生产部署还必须提供独立的 `RELAY_STATE_KEY`（32 字节 base64url 随机密钥）；整个状态快照以 AES-256-GCM
封装成 `version: 2` 信封，AAD 固定为 `dsh-remote/relay-state/v2`。密钥缺失、错误、格式无效或密文被篡改时
Relay 必须失败关闭，不能静默创建空状态覆盖原文件。配置密钥后首次读取旧版 `version: 1` 明文快照会立即原子迁移为加密信封。

进程重启后 token 可继续使用；WebSocket、订阅和在线状态不会落盘，Bridge 与手机必须重连并重新 `follow`。
过期记录在载入和定时清理时移除。状态密钥必须与备份分开保管；丢失密钥时备份不可恢复。多副本部署必须改用共享数据库与消息总线，不能让多个进程同时写同一 JSON 文件。

## 推送通知

- `POST /api/push`：使用设备会话 Bearer token，body `{ platform: "fcm|apns", token }`，注册或刷新当前手机的 push token。
- `DELETE /api/push`：注销当前手机的 push token。
- Bridge 在审批等待、问题等待与任务完成时发送内部 `push` 报文；Relay 不把 provider token 发回 Bridge，也不把 APNs/FCM 凭据发给手机。
- 审批和问题使用交互 `eventId`，任务完成使用 prompt ID 作为 `eventId`。Relay 对同一设备下重复绑定的
  `platform + provider token` 只投递一次，并在 24 小时窗口内拒绝重复的 `deviceId + kind + eventId`；App 对同一
  `deviceId + eventId` 只处理一次通知打开事件。
- FCM 使用 HTTP v1 + OAuth2 服务账号；APNs 使用 `.p8` ES256 token auth。缺少 provider 凭据时推送安全禁用，远程会话主链路继续工作。
- FCM 明确返回 `UNREGISTERED`，或 APNs 返回 `BadDeviceToken`、`DeviceTokenNotForTopic`、`Unregistered` / HTTP 410 时，
  Relay 只清除触发该响应的旧注册；并发刷新产生的新 token 不会被迟到的失败响应误删。其他 provider 错误保留注册供后续重试。

## 5. ACP 映射

Bridge 是唯一接触 ACP 的组件：

| Bridge | ACP |
|---|---|
| 启动 | `initialize`（protocolVersion 1） |
| `session.list` | `session/list` + 本机会话索引补全标题/时间 |
| `session.create` | `session/new` |
| `session.follow` | `session/resume` |
| `session.prompt` | `session/prompt` |
| `session.cancel` | `session/cancel`（notification） |
| `tool.cancel` | `tool_call/cancel`（仅实体公布 `capabilities.cancel`） |
| `terminal.cancel` | `terminal/cancel`（仅实体公布 `capabilities.cancel`） |
| `session.close` | `session/close` |
| 实时更新 | `session/update` 通知 |
| 审批 | `session/request_permission` 请求；支持 v2 title/description/command/tool_call subject 与 `$/cancel_request` |
| 澄清问题/决策点 | `elicitation/create` form 请求；响应 `accept/decline/cancel` |

App 同时接受 ACP v2 的增量展示事件：`tool_call_content_chunk` 追加到对应 `toolCallId`，后续完整
`tool_call_update.content` 按规范替换之前的内容；`terminal_update` 按 `terminalId` 更新命令、目录、快照与退出状态，
`terminal_output_chunk` 解码 base64 字节并追加。工具内容中的 `{ type: "terminal", terminalId }` 只作为显示引用，
手机不提供终端输入或任意命令控制；仅在提供方按实体公布取消能力时显示“停止此工具/进程”。`locations` 按绝对路径与
可选行号展示，`rawOutput` 用于保留测试等结构化结果；`diff.changes` 是受影响路径的权威来源，只有 `git_patch` 才渲染
补丁正文。Bridge 会把这些原生日志无法表达的事件与 DSH 持久历史按时间合并后补发。

- ACP 请求必须有超时（默认 30 秒，`DSH_ACP_TIMEOUT_MS` 可调；`session/prompt` 不设上限但需要可取消）。
- ACP 进程退出后，所有挂起请求以 `error.code = "acp-exited"` 失败，并向已订阅客户端广播 `bridge.status`；Bridge 会按指数退避自动重启 ACP。
- 审批与 form 问答默认 10 分钟无应答自动取消（`DSH_APPROVAL_TIMEOUT_MS` 可调），并广播 `event`/`cancel`。
- `session/resume` 会校验 `cwd`：跨工作区会话必须使用其真实 cwd，Bridge 从会话索引的 `session` 事件里取。
- ACP 的未知方法请求回 `-32601`，不得影响连接。
