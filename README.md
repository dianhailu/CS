# CS · ChatWiki 部署

本仓库用于在本机/服务器上一键部署 [ChatWiki](https://github.com/zhimaAi/chatwiki)（开源 AI 客服 / 知识库 Agent 平台）。

## 快速开始

```bash
# 需要 Docker；脚本会在缺失时尝试安装
bash scripts/setup-chatwiki.sh
```

启动后访问：

| 项 | 值 |
| --- | --- |
| 管理后台（HTTP） | `http://<主机IP>:18080` |
| 管理后台（HTTPS） | `https://<主机IP>/`（默认内部证书） |
| 坐席台 | `https://<主机IP>/cs/` |
| LiveChat | `https://<主机IP>/cs/livechat` |
| 默认用户名 | `admin` |
| 默认密码 | `chatwiki.com@123` |

生产环境设置 `CHATWIKI_DOMAIN=your.domain`，并解析 `h5` / `pc` / `ws` / `push` 子域名后重新执行 `bash scripts/setup-https.sh`，Caddy 会申请公有证书。YCloud Webhook 填 `https://<域名>/cs/webhooks/ycloud`。

YCloud、坐席密码和邮箱写在 `.env.cs`（由 `.env.cs.example` 复制）。

停止：

```bash
bash scripts/stop-chatwiki.sh
```

## 说明

- ChatWiki 源码拉取到 `vendor/chatwiki/`（已 gitignore，不提交进本仓库）。
- 社区版 WhatsApp 只接阿里云 ChatApp。海外 WABA 走本仓库的 YCloud 网关：客户来信 → 机器人或转人工 → 坐席在 `/cs/` 回复。
- 社区版 ChatWiki 自带 LiveChat 仍不能转人工。需要转人工时用 `/cs/livechat`。访客会话由服务端签发 token，读取和发送消息都要带上该 token。坐席接口只接受 `X-CS-Desk-Password` 请求头。
- 邮箱通道支持 IMAP 收信、SMTP 回信。HTTP 入站 `POST /cs/webhooks/email` 必须带 `X-CS-Email-Secret`，且 `.env.cs` 里要配置 `EMAIL_WEBHOOK_SECRET`。
- YCloud 回调必须配置 `YCLOUD_WEBHOOK_SECRET`；未配置时网关拒绝未签名请求。
- 官方 compose 会拉起 Redis、Postgres(pgvector)、Go 核心服务、WebSocket、NSQ 等容器。
- 生产使用请修改 `vendor/chatwiki/docker/.env` 中的 Redis/Postgres 密码，并尽快改掉默认管理员密码。
- 公司/团队商用需遵守 [ChatWiki Open Source License](https://github.com/zhimaAi/chatwiki/blob/main/LICENSE)，必要时联系官方获取商业授权。

## 登录报「网络错误」

前端把 `/manage/login` 的 **502** 显示成「网络错误」。常见原因是 Docker 桥接 ICC 异常，核心服务连不上 Redis（日志：`Redis Ping Error`）。

`scripts/setup-chatwiki.sh` **不会**关闭主机 `bridge-nf-call-iptables`。它只会在 ChatWiki 自己的 compose 网桥上，添加一条作用域限定的 `DOCKER-USER` 放行规则（优先 `iptables-legacy`），以恢复容器互通。

若仍失败，可手动执行（把 `br-xxxx` 换成 `docker network inspect docker_chatwiki_network` 对应网桥）：

```bash
sudo iptables-legacy -I DOCKER-USER -i br-xxxx -o br-xxxx -j ACCEPT
docker exec chatwiki_go_core_service supervisorctl restart chatwiki
```

## 参考

- 上游项目：https://github.com/zhimaAi/chatwiki
- 官方帮助文档：https://www.yuque.com/zhimaxiaoshiwangluo/pggco1
