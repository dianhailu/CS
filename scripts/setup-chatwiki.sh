#!/usr/bin/env bash
# 拉取并启动 ChatWiki Community Edition（官方 Docker 一键部署）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHATWIKI_DIR="${ROOT_DIR}/vendor/chatwiki"
REPO_URL="${CHATWIKI_REPO_URL:-https://github.com/zhimaAi/chatwiki.git}"

# Prefer an already-usable docker client; fall back to sudo without
# changing /var/run/docker.sock permissions (never chmod 666 the socket).
DOCKER=(docker)
if ! command -v docker >/dev/null 2>&1; then
  echo "未检测到 Docker，正在安装..."
  curl -sSL https://get.docker.com/ | CHANNEL=stable sudo sh
fi

ensure_docker() {
  if "${DOCKER[@]}" info >/dev/null 2>&1; then
    return 0
  fi
  if docker info >/dev/null 2>&1; then
    DOCKER=(docker)
    return 0
  fi
  if sudo docker info >/dev/null 2>&1; then
    DOCKER=(sudo docker)
    return 0
  fi
  return 1
}

if ! ensure_docker; then
  echo "Docker 守护进程未运行，尝试启动..."
  if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl start docker || true
  fi
  if ! ensure_docker; then
    echo "无法连接 Docker。请先启动 dockerd，并将当前用户加入 docker 组后重新登录，例如：" >&2
    echo "  sudo systemctl start docker" >&2
    echo "  sudo usermod -aG docker \"\$USER\" && newgrp docker" >&2
    echo "不要将 /var/run/docker.sock 设为 0666。" >&2
    exit 1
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
"${DOCKER[@]}" compose pull
echo "启动服务..."
"${DOCKER[@]}" compose up -d

echo
echo "ChatWiki 已启动。"
echo "  管理后台: http://127.0.0.1:18080"
echo "  默认账号: admin"
echo "  默认密码: chatwiki.com@123"
echo
echo "查看状态: ${DOCKER[*]} compose -f ${CHATWIKI_DIR}/docker/docker-compose.yml ps"
echo "查看日志: ${DOCKER[*]} compose -f ${CHATWIKI_DIR}/docker/docker-compose.yml logs -f"
