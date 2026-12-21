#!/usr/bin/env bash
# Enable HTTPS reverse proxy in front of ChatWiki and the CS gateway.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/docker.sh
source "${ROOT_DIR}/scripts/lib/docker.sh"
# shellcheck source=lib/https.sh
source "${ROOT_DIR}/scripts/lib/https.sh"

require_docker

CHATWIKI_DIR="${ROOT_DIR}/vendor/chatwiki"
if [[ ! -f "${CHATWIKI_DIR}/configs/chatwiki/config_pro.ini" ]]; then
  echo "请先运行 bash scripts/setup-chatwiki.sh" >&2
  exit 1
fi

HTTPS_HOST_CACHE="${ROOT_DIR}/data/caddy/public-host.txt"
HOST="$(https_public_host)"
apply_https_domains "${CHATWIKI_DIR}"
start_https_edge "${ROOT_DIR}"

# Reload ChatWiki so domain/websocket settings take effect.
"${DOCKER[@]}" restart chatwiki_go_core_service chatwiki_plugin chatwiki_websocket chatwiki_go_push_service >/dev/null

echo
echo "HTTPS 反代已启动。"
if [[ -n "${CHATWIKI_DOMAIN:-}" && "${CHATWIKI_TLS_MODE:-}" != "internal" ]]; then
  echo "  管理后台: https://${CHATWIKI_DOMAIN}"
  echo "  H5:       https://h5.${CHATWIKI_DOMAIN}"
  echo "  PC:       https://pc.${CHATWIKI_DOMAIN}"
  echo "  推送:     https://push.${CHATWIKI_DOMAIN}"
  echo "  坐席台:   https://${CHATWIKI_DOMAIN}/cs/"
  echo "  LiveChat: https://${CHATWIKI_DOMAIN}/cs/livechat"
  echo "  YCloud:   https://${CHATWIKI_DOMAIN}/cs/webhooks/ycloud"
else
  echo "  当前使用 Caddy 内部证书（浏览器会提示不受信任）。"
  echo "  管理后台: https://${HOST}"
  echo "  H5:       https://${HOST}:4443"
  echo "  PC:       https://${HOST}:4444"
  echo "  WebSocket https/wss ${HOST}:4445"
  echo "  推送:     https://${HOST}:4446"
  echo "  坐席台:   https://${HOST}/cs/"
  echo "  LiveChat: https://${HOST}/cs/livechat"
  echo "  YCloud:   https://${HOST}/cs/webhooks/ycloud"
  echo "  生产请设置 CHATWIKI_DOMAIN 并解析上述子域名，以申请公有证书。"
fi
