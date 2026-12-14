#!/usr/bin/env bash
# Prefer host-published Redis/Postgres ports over Docker bridge DNS when
# bridge ICC is unreliable. Avoids host-wide bridge-nf-call-iptables=0.

apply_chatwiki_host_gateway_config() {
  local chatwiki_dir="$1"
  local redis_port=16379
  local postgres_port=15432
  local cfg line

  if [[ -f "${chatwiki_dir}/docker/.env" ]]; then
    line="$(grep -E '^REDIS_PORT=' "${chatwiki_dir}/docker/.env" || true)"
    [[ -n "$line" ]] && redis_port="${line#REDIS_PORT=}"
    line="$(grep -E '^POSTGRES_PORT=' "${chatwiki_dir}/docker/.env" || true)"
    [[ -n "$line" ]] && postgres_port="${line#POSTGRES_PORT=}"
  fi

  shopt -s nullglob
  for cfg in \
    "${chatwiki_dir}/configs/chatwiki/config_pro.ini" \
    "${chatwiki_dir}/configs/message_service/config_pro.ini" \
    "${chatwiki_dir}/configs/plugin/config_pro.ini"; do
    [[ -f "$cfg" ]] || continue
    python3 - "$cfg" "$redis_port" "$postgres_port" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
redis_port, postgres_port = sys.argv[2], sys.argv[3]
lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
out = []
section = None
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        section = stripped[1:-1].strip().lower()
        out.append(line)
        continue
    if section in ("redis", "postgres") and stripped.startswith("host"):
        out.append("host = host.docker.internal\n")
        continue
    if section == "redis" and stripped.startswith("port"):
        out.append(f"port = {redis_port}\n")
        continue
    if section == "postgres" and stripped.startswith("port"):
        out.append(f"port = {postgres_port}\n")
        continue
    out.append(line)
path.write_text("".join(out), encoding="utf-8")
print(f"patched {path}")
PY
  done
}

compose_files_args() {
  local chatwiki_dir="$1"
  local root_dir="$2"
  local override="${root_dir}/deploy/chatwiki/compose.host-gateway.yml"
  COMPOSE_FILE_ARGS=(-f "${chatwiki_dir}/docker/docker-compose.yml")
  if [[ -f "$override" ]]; then
    COMPOSE_FILE_ARGS+=(-f "$override")
  fi
}
