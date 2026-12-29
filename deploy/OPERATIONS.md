# Relay 生产运维

当前部署基线是单实例 Relay。状态文件使用独立 `RELAY_STATE_KEY` 做 AES-256-GCM 整体加密，包含设备身份摘要、吊销清单、配对、会话元数据和推送 token。Bearer token 与恢复秘密在加密前仍只保存不可逆摘要。

## 上线前检查

先复制模板并只在部署主机填写，不要把真实 `.env` 或私钥提交到仓库：

```bash
cp deploy/.env.production.example deploy/.env
# 编辑 deploy/.env，并把 provider 私钥放进 deploy/secrets/
npm run deploy:check
docker compose --env-file deploy/.env -f deploy/docker-compose.production.yml config --quiet
docker compose --env-file deploy/.env -f deploy/docker-compose.production.yml up -d
```

`deploy:check` 不打印任何密钥，会提前验证正式域名、管理密钥强度、限流与全局/单设备会话容量数值、FCM 服务账号内容、APNs 配置完整性和
`/run/secrets` 只读挂载路径。未配置推送只产生警告，因此可以先上线 Relay 主链路，取得 Firebase/APNs 凭据后再次检查并重启。

代码和部署配置之外仅剩这些外部输入：

- 一个解析到部署主机的正式域名，以及开放的 TCP 80/443、UDP 443；
- 至少 32 字节的 Relay 管理随机密钥，以及独立生成的 32 字节 base64url 状态加密密钥；
- 承载 Docker 的公网主机或云账户；
- 启用推送时需要 Firebase 服务账号，或 Apple APNs `.p8`、Key ID、Team ID 与 App Bundle ID；
- 发布 App 时需要 Apple Developer/Android 签名凭据，这些不应放在 Relay 主机。

## 健康检查

- `GET /health`：进程存活和匿名聚合计数，持久化故障时仍返回 `200`，便于诊断。
- `GET /ready`：是否可以继续接收流量；最近一次状态写入失败时返回 `503`。生产 Compose 用它做容器健康检查。

## 备份

在部署主机执行：

```bash
./backup-relay.sh
```

脚本从容器复制原子加密状态快照，校验 v2 AES-GCM 封装后写入 `deploy/backups/`，且拒绝覆盖已有文件。备份必须和 `RELAY_STATE_KEY` 分开保管；丢失密钥后备份不可恢复。`backups/` 已排除在 Git 之外。

## 恢复

恢复会短暂停止 Relay，并断开现有手机和 Bridge 连接；客户端会在 Relay 重启后自动重连。脚本在覆盖前先保存一份 `pre-restore-*.json` 回滚副本，并要求显式确认参数：

```bash
./restore-relay.sh ./backups/relay-state-YYYYMMDDTHHMMSSZ.json --confirm-restore
```

恢复后检查 `https://<域名>/ready`，再确认 Bridge 与手机重新上线。不要在两个 Relay 实例间同时挂载同一个 JSON 状态卷；需要多副本时必须先迁移到共享数据库与消息总线。
