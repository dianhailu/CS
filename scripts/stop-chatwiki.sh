#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/docker.sh
source "${ROOT_DIR}/scripts/lib/docker.sh"
# shellcheck source=lib/chatwiki-network.sh
source "${ROOT_DIR}/scripts/lib/chatwiki-network.sh"

CHATWIKI_DIR="${ROOT_DIR}/vendor/chatwiki"

if [[ ! -f "${CHATWIKI_DIR}/docker/docker-compose.yml" ]]; then
  echo "未找到 ChatWiki，目录: ${CHATWIKI_DIR}"
  exit 1
fi

require_docker
compose_files_args "${CHATWIKI_DIR}" "${ROOT_DIR}"

cd "${CHATWIKI_DIR}/docker"
"${DOCKER[@]}" compose "${COMPOSE_FILE_ARGS[@]}" down
echo "ChatWiki 已停止。"
