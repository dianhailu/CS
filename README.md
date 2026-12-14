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
| 地址 | `http://<主机IP>:18080` |
| 默认用户名 | `admin` |
| 默认密码 | `chatwiki.com@123` |

停止：

```bash
bash scripts/stop-chatwiki.sh
```

## 说明

- ChatWiki 源码拉取到 `vendor/chatwiki/`（已 gitignore，不提交进本仓库）。
- 官方 compose 会拉起 Redis、Postgres(pgvector)、Go 核心服务、WebSocket、NSQ 等容器。
- 生产使用请修改 `vendor/chatwiki/docker/.env` 中的 Redis/Postgres 密码，并尽快改掉默认管理员密码。
- 公司/团队商用需遵守 [ChatWiki Open Source License](https://github.com/zhimaAi/chatwiki/blob/main/LICENSE)，必要时联系官方获取商业授权。

## 登录报「网络错误」

前端把 `/manage/login` 的 **502** 显示成「网络错误」。常见原因是 Docker 桥接 ICC 异常，核心服务连不上 Redis（日志：`Redis Ping Error`）。

本仓库的部署脚本**不会**改主机防火墙/`bridge-nf-call-iptables`，而是：

1. 把 Redis/Postgres 配置改成走宿主机已发布端口（`host.docker.internal:16379/15432`）
2. 用 `deploy/chatwiki/compose.host-gateway.yml` 给相关服务注入 `extra_hosts`

若仍失败，重启核心服务后再试：

```bash
docker exec chatwiki_go_core_service supervisorctl restart chatwiki
```

## 参考

- 上游项目：https://github.com/zhimaAi/chatwiki
- 官方帮助文档：https://www.yuque.com/zhimaxiaoshiwangluo/pggco1
