#!/usr/bin/env bash
# 拉取并启动 ChatWiki Community Edition（官方 Docker 一键部署）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/docker.sh
source "${ROOT_DIR}/scripts/lib/docker.sh"
# shellcheck source=lib/chatwiki-network.sh
source "${ROOT_DIR}/scripts/lib/chatwiki-network.sh"

CHATWIKI_DIR="${ROOT_DIR}/vendor/chatwiki"
REPO_URL="${CHATWIKI_REPO_URL:-https://github.com/zhimaAi/chatwiki.git}"

if ! command -v docker >/dev/null 2>&1; then
  echo "未检测到 Docker，正在安装..."
  curl -sSL https://get.docker.com/ | CHANNEL=stable sudo sh
fi

require_docker

mkdir -p "${ROOT_DIR}/vendor"
if [[ ! -d "${CHATWIKI_DIR}/.git" ]]; then
  echo "克隆 ChatWiki: ${REPO_URL}"
  git clone --depth 1 "${REPO_URL}" "${CHATWIKI_DIR}"
else
  echo "已存在 ChatWiki 仓库，跳过克隆"
fi

# Clear stale host.docker.internal patches from older setup versions only.
restore_compose_service_endpoints "${CHATWIKI_DIR}"

# code_run 容器以 uid 10001 运行，需可写日志目录；失败则中止，避免误报“已启动”
mkdir -p "${CHATWIKI_DIR}/internal/app/code_run/logs"
if ! sudo chown -R 10001:10001 "${CHATWIKI_DIR}/internal/app/code_run/logs" 2>/dev/null \
  && ! chown -R 10001:10001 "${CHATWIKI_DIR}/internal/app/code_run/logs" 2>/dev/null; then
  echo "无法将 ${CHATWIKI_DIR}/internal/app/code_run/logs 设为 uid 10001 可写。" >&2
  echo "请使用有权限的账户执行: sudo chown -R 10001:10001 \"${CHATWIKI_DIR}/internal/app/code_run/logs\"" >&2
  exit 1
fi

compose_files_args "${CHATWIKI_DIR}"
cd "${CHATWIKI_DIR}/docker"
echo "拉取镜像..."
"${DOCKER[@]}" compose "${COMPOSE_FILE_ARGS[@]}" pull
echo "启动服务..."
"${DOCKER[@]}" compose "${COMPOSE_FILE_ARGS[@]}" up -d

# Fix bridge ICC after the compose network exists (no host-wide sysctl change).
ensure_compose_icc
# Wait until supervisord is up, then bounce core (may have crash-looped before ICC).
if wait_for_core_supervisor; then
  restart_core_chatwiki || true
else
  echo "警告: supervisorctl 暂不可用，跳过首次核心重启。" >&2
fi
# Reload consumers if this run (or a prior interrupted run) restored endpoints.
reload_chatwiki_after_endpoint_restore "${CHATWIKI_DIR}"

# HTTPS edge + overseas channel gateway (YCloud / LiveChat / email / handoff).
bash "${ROOT_DIR}/scripts/setup-gateway.sh"
bash "${ROOT_DIR}/scripts/setup-https.sh"

echo
echo "ChatWiki 已启动。"
echo "  管理后台: http://127.0.0.1:18080"
echo "  默认账号: admin"
echo "  默认密码: chatwiki.com@123"
echo
echo "查看状态: ${DOCKER[*]} compose ${COMPOSE_FILE_ARGS[*]} ps"
echo "查看日志: ${DOCKER[*]} compose ${COMPOSE_FILE_ARGS[*]} logs -f"
echo "停止服务: bash ${ROOT_DIR}/scripts/stop-chatwiki.sh"
