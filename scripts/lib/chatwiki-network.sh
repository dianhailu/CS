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

compose_files_args() {
  local chatwiki_dir="$1"
  # Keep a single compose file; ICC is fixed via DOCKER-USER, not host-gateway.
  COMPOSE_FILE_ARGS=(-f "${chatwiki_dir}/docker/docker-compose.yml")
}
