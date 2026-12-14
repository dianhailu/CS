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

# Marker kept until consumers successfully reload restored configs.
endpoint_reload_marker() {
  printf '%s\n' "${1%/}/.cs-endpoint-reload-needed"
}

# Only undo older host-gateway patches (host.docker.internal).
# Do not rewrite intentional external Redis/Postgres endpoints.
# Sets RESTORE_ENDPOINTS_CHANGED=1 when any file was updated.
restore_compose_service_endpoints() {
  local chatwiki_dir="$1"
  local cfg section= line= changed=0
  local tmp host_val
  local marker
  local stale_host=0

  RESTORE_ENDPOINTS_CHANGED=0
  marker="$(endpoint_reload_marker "$chatwiki_dir")"

  shopt -s nullglob
  for cfg in \
    "${chatwiki_dir}/configs/chatwiki/config_pro.ini" \
    "${chatwiki_dir}/configs/message_service/config_pro.ini" \
    "${chatwiki_dir}/configs/plugin/config_pro.ini"; do
    [[ -f "$cfg" ]] || continue
    # Same-directory temp keeps rename atomic on the target filesystem.
    tmp="$(mktemp "${cfg}.XXXXXX")"
    section=""
    changed=0
    stale_host=0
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
          # When host was host.docker.internal, always restore compose ports.
          if [[ "$stale_host" -eq 1 && "$section" == "redis" ]]; then
            printf 'port = 6379\n' >>"$tmp"
            changed=1
          elif [[ "$stale_host" -eq 1 && "$section" == "postgres" ]]; then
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
      # Overwrite in place so bind-mounted paths keep the same inode.
      # Content is fully prepared in $tmp first; the live file is only
      # truncated for the brief cat of these small INI configs.
      cat "$tmp" >"$cfg"
      rm -f "$tmp"
      RESTORE_ENDPOINTS_CHANGED=1
      echo "已清除 host-gateway 残留配置: $cfg"
    else
      rm -f "$tmp"
    fi
  done

  if [[ "$RESTORE_ENDPOINTS_CHANGED" -eq 1 ]]; then
    : >"$marker"
  fi
}

wait_for_core_supervisor() {
  local docker_bin=("${DOCKER[@]:-docker}")
  local attempt
  # Use `pid` (supervisord itself), not `status`: Supervisor 4 returns
  # non-zero from status when any program is STOPPED/EXITED/FATAL, which
  # would skip the recovery restart we need for a crashed chatwiki.
  for attempt in $(seq 1 30); do
    if "${docker_bin[@]}" exec chatwiki_go_core_service supervisorctl pid >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

restart_core_chatwiki() {
  local docker_bin=("${DOCKER[@]:-docker}")
  local attempt
  for attempt in $(seq 1 5); do
    if "${docker_bin[@]}" exec chatwiki_go_core_service supervisorctl restart chatwiki >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

reload_chatwiki_after_endpoint_restore() {
  local chatwiki_dir="${1:-}"
  local docker_bin=("${DOCKER[@]:-docker}")
  local marker=""
  local need_reload=0
  local rc=0

  if [[ -n "$chatwiki_dir" ]]; then
    marker="$(endpoint_reload_marker "$chatwiki_dir")"
    [[ -f "$marker" ]] && need_reload=1
  fi
  [[ "${RESTORE_ENDPOINTS_CHANGED:-0}" -eq 1 ]] && need_reload=1
  [[ "$need_reload" -eq 1 ]] || return 0

  echo "配置已恢复，正在重启相关服务以加载新地址..."
  if ! wait_for_core_supervisor; then
    echo "错误: supervisorctl 在超时内不可用，无法确认核心已加载新配置。" >&2
    [[ -n "$marker" ]] && : >"$marker"
    return 1
  fi
  if ! restart_core_chatwiki; then
    echo "错误: 无法重启 chatwiki 核心进程。" >&2
    rc=1
  fi
  if ! "${docker_bin[@]}" restart chatwiki_plugin chatwiki_go_push_service chatwiki_websocket >/dev/null; then
    echo "错误: 无法重启 plugin/push/websocket 容器。" >&2
    rc=1
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "请修复后重新运行 setup；将继续尝试重新加载。" >&2
    [[ -n "$marker" ]] && : >"$marker"
    return "$rc"
  fi
  [[ -n "$marker" ]] && rm -f "$marker"
  return 0
}

compose_files_args() {
  local chatwiki_dir="$1"
  # Keep a single compose file; ICC is fixed via DOCKER-USER, not host-gateway.
  COMPOSE_FILE_ARGS=(-f "${chatwiki_dir}/docker/docker-compose.yml")
}
