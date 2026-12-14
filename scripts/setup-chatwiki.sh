#!/usr/bin/env bash
# 拉取并启动 ChatWiki Community Edition（官方 Docker 一键部署）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHATWIKI_DIR="${ROOT_DIR}/vendor/chatwiki"
REPO_URL="${CHATWIKI_REPO_URL:-https://github.com/zhimaAi/chatwiki.git}"

if ! command -v docker >/dev/null 2>&1; then
  echo "未检测到 Docker，正在安装..."
  curl -sSL https://get.docker.com/ | CHANNEL=stable sudo sh
fi

if ! docker info >/dev/null 2>&1; then
  echo "Docker 守护进程未运行，尝试启动..."
  if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl start docker || true
  fi
  if ! docker info >/dev/null 2>&1; then
    sudo dockerd >/tmp/dockerd.log 2>&1 &
    sleep 3
    sudo chmod 666 /var/run/docker.sock || true
  fi
fi

mkdir -p "${ROOT_DIR}/vendor"
if [[ ! -d "${CHATWIKI_DIR}/.git" ]]; then
  echo "克隆 ChatWiki: ${REPO_URL}"
  git clone --depth 1 "${REPO_URL}" "${CHATWIKI_DIR}"
else
  echo "已存在 ChatWiki 仓库，跳过克隆"
fi

# code_run 容器以 uid 10001 运行，需可写日志目录
mkdir -p "${CHATWIKI_DIR}/internal/app/code_run/logs"
sudo chown -R 10001:10001 "${CHATWIKI_DIR}/internal/app/code_run/logs" || chown -R 10001:10001 "${CHATWIKI_DIR}/internal/app/code_run/logs" || true

cd "${CHATWIKI_DIR}/docker"
echo "拉取镜像..."
docker compose pull
echo "启动服务..."
docker compose up -d

echo
echo "ChatWiki 已启动。"
echo "  管理后台: http://127.0.0.1:18080"
echo "  默认账号: admin"
echo "  默认密码: chatwiki.com@123"
echo
echo "查看状态: docker compose -f ${CHATWIKI_DIR}/docker/docker-compose.yml ps"
echo "查看日志: docker compose -f ${CHATWIKI_DIR}/docker/docker-compose.yml logs -f"
