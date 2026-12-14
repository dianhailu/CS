#!/usr/bin/env bash
# Restore ChatWiki compose ICC without host-wide bridge-nf-call-iptables=0.
# On some VMs Docker's nftables path blocks bridge traffic; a scoped
# iptables-legacy DOCKER-USER ACCEPT for the compose bridge fixes it.

probe_compose_icc() {
  local ok=1
  if ! command -v docker >/dev/null 2>&1 && [[ "${DOCKER[*]-}" == "" ]]; then
    return 1
  fi
  local docker_bin=("${DOCKER[@]:-docker}")
  if ! "${docker_bin[@]}" exec chatwiki_go_core_service true >/dev/null 2>&1; then
    return 1
  fi
  if "${docker_bin[@]}" exec chatwiki_go_core_service bash -c \
    'exec 3<>/dev/tcp/chatwiki_redis_service/6379' >/dev/null 2>&1; then
    ok=0
  fi
  return "$ok"
}

chatwiki_bridge_ifname() {
  local docker_bin=("${DOCKER[@]:-docker}")
  local net_id
  net_id="$("${docker_bin[@]}" network inspect docker_chatwiki_network -f '{{.Id}}' 2>/dev/null || true)"
  if [[ -z "$net_id" ]]; then
    return 1
  fi
  printf 'br-%s\n' "${net_id:0:12}"
}

ensure_compose_icc() {
  local docker_bin=("${DOCKER[@]:-docker}")
  local bridge ipt
  bridge="$(chatwiki_bridge_ifname || true)"
  if [[ -z "$bridge" ]]; then
    echo "警告: 未找到 docker_chatwiki_network，跳过 ICC 修复。" >&2
    return 0
  fi

  if probe_compose_icc; then
    return 0
  fi

  echo "检测到 Docker 桥接 ICC 异常，尝试添加作用域 DOCKER-USER 规则: $bridge"
  for ipt in iptables-legacy iptables; do
    if ! command -v "$ipt" >/dev/null 2>&1; then
      continue
    fi
    if sudo -n "$ipt" -C DOCKER-USER -i "$bridge" -o "$bridge" -j ACCEPT >/dev/null 2>&1 \
      || sudo "$ipt" -C DOCKER-USER -i "$bridge" -o "$bridge" -j ACCEPT >/dev/null 2>&1; then
      :
    else
      sudo -n "$ipt" -I DOCKER-USER -i "$bridge" -o "$bridge" -j ACCEPT >/dev/null 2>&1 \
        || sudo "$ipt" -I DOCKER-USER -i "$bridge" -o "$bridge" -j ACCEPT >/dev/null 2>&1 \
        || true
    fi
  done

  if probe_compose_icc; then
    echo "ICC 已恢复（仅限 ChatWiki compose 网桥 $bridge）。"
    return 0
  fi

  echo "警告: 无法自动修复容器互通。登录以外的文档处理/插件等仍可能失败。" >&2
  echo "可手动执行: sudo iptables-legacy -I DOCKER-USER -i $bridge -o $bridge -j ACCEPT" >&2
  return 0
}

# Only undo older host-gateway patches (host.docker.internal / published ports).
# Do not rewrite intentional external Redis/Postgres endpoints.
# Sets RESTORE_ENDPOINTS_CHANGED=1 when any file was updated.
restore_compose_service_endpoints() {
  local chatwiki_dir="$1"
  local cfg section= line= changed=0
  local tmp host_val port_val
  local redis_pub_port=16379
  local postgres_pub_port=15432

  RESTORE_ENDPOINTS_CHANGED=0
  if [[ -f "${chatwiki_dir}/docker/.env" ]]; then
    host_val="$(grep -E '^REDIS_PORT=' "${chatwiki_dir}/docker/.env" || true)"
    [[ -n "$host_val" ]] && redis_pub_port="${host_val#REDIS_PORT=}"
    host_val="$(grep -E '^POSTGRES_PORT=' "${chatwiki_dir}/docker/.env" || true)"
    [[ -n "$host_val" ]] && postgres_pub_port="${host_val#POSTGRES_PORT=}"
  fi

  shopt -s nullglob
  for cfg in \
    "${chatwiki_dir}/configs/chatwiki/config_pro.ini" \
    "${chatwiki_dir}/configs/message_service/config_pro.ini" \
    "${chatwiki_dir}/configs/plugin/config_pro.ini"; do
    [[ -f "$cfg" ]] || continue
    tmp="$(mktemp)"
    section=""
    changed=0
    local stale_host=0
    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        \[*\])
          section="${line#"["}"
          section="${section%"]"}"
          section="$(printf '%s' "$section" | tr '[:upper:]' '[:lower:]')"
          stale_host=0
          printf '%s\n' "$line" >>"$tmp"
          ;;
        host\ =*|host=*)
          host_val="${line#*=}"
          host_val="${host_val#"${host_val%%[![:space:]]*}"}"
          host_val="${host_val%"${host_val##*[![:space:]]}"}"
          if [[ "$section" == "redis" && "$host_val" == "host.docker.internal" ]]; then
            printf 'host = chatwiki_redis_service\n' >>"$tmp"
            stale_host=1
            changed=1
          elif [[ "$section" == "postgres" && "$host_val" == "host.docker.internal" ]]; then
            printf 'host = chatwiki_postgres_service\n' >>"$tmp"
            stale_host=1
            changed=1
          else
            stale_host=0
            printf '%s\n' "$line" >>"$tmp"
          fi
          ;;
        port\ =*|port=*)
          port_val="${line#*=}"
          port_val="${port_val#"${port_val%%[![:space:]]*}"}"
          port_val="${port_val%"${port_val##*[![:space:]]}"}"
          # Only rewrite published ports when this section used host.docker.internal.
          if [[ "$stale_host" -eq 1 && "$section" == "redis" && "$port_val" == "$redis_pub_port" ]]; then
            printf 'port = 6379\n' >>"$tmp"
            changed=1
          elif [[ "$stale_host" -eq 1 && "$section" == "postgres" && "$port_val" == "$postgres_pub_port" ]]; then
            printf 'port = 5432\n' >>"$tmp"
            changed=1
          else
            printf '%s\n' "$line" >>"$tmp"
          fi
          ;;
        *)
          printf '%s\n' "$line" >>"$tmp"
          ;;
      esac
    done <"$cfg"
    if [[ "$changed" -eq 1 ]]; then
      # Preserve inode/mode/owner: overwrite in place instead of mv/replace.
      cat "$tmp" >"$cfg"
      rm -f "$tmp"
      RESTORE_ENDPOINTS_CHANGED=1
      echo "已清除 host-gateway 残留配置: $cfg"
    else
      rm -f "$tmp"
    fi
  done
}

reload_chatwiki_after_endpoint_restore() {
  local docker_bin=("${DOCKER[@]:-docker}")
  [[ "${RESTORE_ENDPOINTS_CHANGED:-0}" -eq 1 ]] || return 0
  echo "配置已恢复，正在重启相关服务以加载新地址..."
  "${docker_bin[@]}" exec chatwiki_go_core_service supervisorctl restart chatwiki >/dev/null 2>&1 || true
  "${docker_bin[@]}" restart chatwiki_plugin chatwiki_go_push_service chatwiki_websocket >/dev/null 2>&1 || true
}

compose_files_args() {
  local chatwiki_dir="$1"
  # Keep a single compose file; ICC is fixed via DOCKER-USER, not host-gateway.
  COMPOSE_FILE_ARGS=(-f "${chatwiki_dir}/docker/docker-compose.yml")
}
