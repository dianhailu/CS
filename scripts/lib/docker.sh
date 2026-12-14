#!/usr/bin/env bash
# Shared Docker client selection for ChatWiki scripts.
# Prefer a usable docker client; fall back to sudo without changing
# /var/run/docker.sock permissions (never chmod 666 the socket).

DOCKER=(docker)

ensure_docker() {
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    DOCKER=(docker)
    return 0
  fi
  if command -v docker >/dev/null 2>&1 && sudo docker info >/dev/null 2>&1; then
    DOCKER=(sudo docker)
    return 0
  fi
  return 1
}

require_docker() {
  if ensure_docker; then
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1; then
    echo "Docker 守护进程未运行，尝试启动..."
    sudo systemctl start docker || true
  fi
  if ensure_docker; then
    return 0
  fi
  echo "无法连接 Docker。请先启动 dockerd，并将当前用户加入 docker 组后重新登录，例如：" >&2
  echo "  sudo systemctl start docker" >&2
  echo "  sudo usermod -aG docker \"\$USER\" && newgrp docker" >&2
  echo "不要将 /var/run/docker.sock 设为 0666。" >&2
  return 1
}

# Some Cloud/VM kernels with bridge-nf-call-iptables=1 block compose
# container-to-container traffic (Redis/Postgres timeouts → login 502).
# Best-effort only: never abort setup if sysctl/sudo is unavailable.
fix_docker_bridge_forwarding() {
  local failed=0
  if [[ -f /proc/sys/net/bridge/bridge-nf-call-iptables ]]; then
    if ! sudo -n sysctl -w net.bridge.bridge-nf-call-iptables=0 >/dev/null 2>&1 \
      && ! sudo sysctl -w net.bridge.bridge-nf-call-iptables=0 >/dev/null 2>&1; then
      failed=1
    fi
  fi
  if [[ -f /proc/sys/net/bridge/bridge-nf-call-ip6tables ]]; then
    if ! sudo -n sysctl -w net.bridge.bridge-nf-call-ip6tables=0 >/dev/null 2>&1 \
      && ! sudo sysctl -w net.bridge.bridge-nf-call-ip6tables=0 >/dev/null 2>&1; then
      failed=1
    fi
  fi
  if [[ "$failed" -ne 0 ]]; then
    echo "警告: 无法调整 bridge-nf-call-iptables。若登录出现网络错误/502，请手动执行：" >&2
    echo "  sudo sysctl -w net.bridge.bridge-nf-call-iptables=0" >&2
    echo "  sudo sysctl -w net.bridge.bridge-nf-call-ip6tables=0" >&2
  fi
  return 0
}
