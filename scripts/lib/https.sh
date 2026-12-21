#!/usr/bin/env bash
# HTTPS edge for ChatWiki + CS gateway.
# Default TLS is Caddy internal (self-signed). Set CHATWIKI_DOMAIN for ACME.

https_public_host() {
  if [[ -n "${HTTPS_RESOLVED_HOST:-}" ]]; then
    printf '%s\n' "$HTTPS_RESOLVED_HOST"
    return 0
  fi
  if [[ -n "${CHATWIKI_PUBLIC_HOST:-}" ]]; then
    HTTPS_RESOLVED_HOST="$CHATWIKI_PUBLIC_HOST"
    printf '%s\n' "$HTTPS_RESOLVED_HOST"
    return 0
  fi
  if [[ -n "${CHATWIKI_DOMAIN:-}" ]]; then
    HTTPS_RESOLVED_HOST="$CHATWIKI_DOMAIN"
    printf '%s\n' "$HTTPS_RESOLVED_HOST"
    return 0
  fi
  local cache="${HTTPS_HOST_CACHE:-}"
  local ip
  ip="$(curl -4 -fsS --max-time 5 https://ifconfig.me 2>/dev/null || true)"
  if [[ -z "$ip" && -n "$cache" && -f "$cache" ]]; then
    HTTPS_RESOLVED_HOST="$(cat "$cache")"
    printf '%s\n' "$HTTPS_RESOLVED_HOST"
    return 0
  fi
  if [[ -z "$ip" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  ip="${ip:-127.0.0.1}"
  if [[ -n "$cache" ]]; then
    mkdir -p "$(dirname "$cache")"
    printf '%s\n' "$ip" >"$cache"
  fi
  HTTPS_RESOLVED_HOST="$ip"
  printf '%s\n' "$HTTPS_RESOLVED_HOST"
}

regex_escape() {
  local s="$1" out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      .|\\|\*|\[|\]|\^|\$|\(|\)|\+|\?|\{|\}|\|) out+="\\$c" ;;
      *) out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

ensure_internal_cert() {
  local root="$1"
  local host="$2"
  local cert_dir="${root}/data/caddy/certs"
  mkdir -p "$cert_dir"
  if [[ -f "${cert_dir}/cert.pem" && -f "${cert_dir}/key.pem" ]]; then
    local sans escaped
    sans="$(openssl x509 -in "${cert_dir}/cert.pem" -noout -ext subjectAltName 2>/dev/null || true)"
    escaped="$(regex_escape "$host")"
    if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if printf '%s\n' "$sans" | grep -Eq "(^|[,[:space:]])IP Address:${escaped}([,[:space:]]|$)"; then
        return 0
      fi
    elif printf '%s\n' "$sans" | grep -Eq "(^|[,[:space:]])DNS:${escaped}([,[:space:]]|$)"; then
      return 0
    fi
  fi
  local san="DNS:localhost,IP:127.0.0.1"
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    san="${san},IP:${host}"
  elif [[ -n "$host" && "$host" != "localhost" ]]; then
    san="${san},DNS:${host}"
  fi
  openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 825 \
    -keyout "${cert_dir}/key.pem" \
    -out "${cert_dir}/cert.pem" \
    -subj "/CN=${host}" \
    -addext "subjectAltName=${san}" >/dev/null 2>&1
  chmod 644 "${cert_dir}/cert.pem"
  chmod 600 "${cert_dir}/key.pem"
}

render_caddyfile() {
  local root="$1"
  local host admin h5 pc ws push tls_block
  HTTPS_HOST_CACHE="${root}/data/caddy/public-host.txt"
  host="$(https_public_host)"
  mkdir -p "${root}/data/caddy/data" "${root}/data/caddy/config" "${root}/deploy/caddy"

  if [[ -n "${CHATWIKI_DOMAIN:-}" && "${CHATWIKI_TLS_MODE:-}" != "internal" ]]; then
    admin="${CHATWIKI_DOMAIN}"
    h5="h5.${CHATWIKI_DOMAIN}"
    pc="pc.${CHATWIKI_DOMAIN}"
    ws="ws.${CHATWIKI_DOMAIN}"
    push="push.${CHATWIKI_DOMAIN}"
    tls_block=""
  else
    admin=":443"
    h5=":4443"
    pc=":4444"
    ws=":4445"
    push=":4446"
    ensure_internal_cert "$root" "$host"
    tls_block=$'\ttls /certs/cert.pem /certs/key.pem\n'
  fi

  cat >"${root}/deploy/caddy/Caddyfile" <<EOF
{
	auto_https disable_redirects
}

${admin} {
${tls_block}	encode gzip
	handle /cs* {
		request_body {
			max_size 1MB
		}
		reverse_proxy 127.0.0.1:${CS_GATEWAY_PORT:-19090}
	}
	handle {
		request_body {
			max_size 200MB
		}
		reverse_proxy 127.0.0.1:${CHAT_SERVICE_PORT:-18080}
	}
}

${h5} {
${tls_block}	reverse_proxy 127.0.0.1:${H5_SERVICE_PORT:-18081}
}

${pc} {
${tls_block}	reverse_proxy 127.0.0.1:${PC_SERVICE_PORT:-18082}
}

${ws} {
${tls_block}	reverse_proxy 127.0.0.1:${WS_SERVICE_PORT:-18083}
}

${push} {
${tls_block}	reverse_proxy 127.0.0.1:${PUSH_SERVICE_PORT:-18888}
}
EOF

  printf '%s\n' "$host"
}

set_ini_key() {
  local file="$1" section="$2" key="$3" value="$4"
  python3 - "$file" "$section" "$key" "$value" <<'PY'
import sys
path, section, key, value = sys.argv[1:5]
text = open(path, encoding="utf-8").read().splitlines(True)
out, cur, done = [], "", False
for line in text:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        if cur == section and not done:
            out.append(f"{key} = {value}\n")
            done = True
        cur = stripped[1:-1]
        out.append(line)
        continue
    if cur == section and stripped.split("=", 1)[0].strip() == key:
        out.append(f"{key} = {value}\n")
        done = True
        continue
    out.append(line)
if not done:
    if cur != section:
        out.append(f"\n[{section}]\n")
    out.append(f"{key} = {value}\n")
open(path, "w", encoding="utf-8").writelines(out)
PY
}

apply_https_domains() {
  local chatwiki_dir="$1"
  local host scheme ws_ssl admin h5 pc push ws
  HTTPS_HOST_CACHE="${HTTPS_HOST_CACHE:-$(cd "$(dirname "$chatwiki_dir")/.." && pwd)/data/caddy/public-host.txt}"
  host="$(https_public_host)"
  if [[ -n "${CHATWIKI_DOMAIN:-}" && "${CHATWIKI_TLS_MODE:-}" != "internal" ]]; then
    scheme="https"
    admin="https://${CHATWIKI_DOMAIN}"
    h5="https://h5.${CHATWIKI_DOMAIN}"
    pc="https://pc.${CHATWIKI_DOMAIN}"
    push="https://push.${CHATWIKI_DOMAIN}"
    ws="ws.${CHATWIKI_DOMAIN}"
    ws_ssl=1
  else
    scheme="https"
    admin="https://${host}"
    h5="https://${host}:4443"
    pc="https://${host}:4444"
    push="https://${host}:4446"
    ws="${host}:4445"
    ws_ssl=1
  fi

  local cfg
  for cfg in \
    "${chatwiki_dir}/configs/chatwiki/config_pro.ini" \
    "${chatwiki_dir}/configs/message_service/config_pro.ini" \
    "${chatwiki_dir}/configs/plugin/config_pro.ini"; do
    [[ -f "$cfg" ]] || continue
    set_ini_key "$cfg" webservice image_domain "$admin"
    set_ini_key "$cfg" webservice admin_domain "$admin"
    set_ini_key "$cfg" webservice api_domain "$admin"
    set_ini_key "$cfg" webservice h5_domain "$h5"
    set_ini_key "$cfg" webservice pc_domain "$pc"
    set_ini_key "$cfg" webservice push_domain "$push"
    set_ini_key "$cfg" webservice ws_domain "$ws"
    set_ini_key "$cfg" webservice ws_use_ssl "$ws_ssl"
  done
}

start_https_edge() {
  local root="$1"
  local docker_bin=("${DOCKER[@]:-docker}")
  render_caddyfile "$root" >/dev/null
  "${docker_bin[@]}" compose -f "${root}/deploy/docker-compose.edge.yml" up -d --force-recreate caddy
}

stop_https_edge() {
  local root="$1"
  local docker_bin=("${DOCKER[@]:-docker}")
  if [[ -f "${root}/deploy/docker-compose.edge.yml" ]]; then
    "${docker_bin[@]}" compose -f "${root}/deploy/docker-compose.edge.yml" stop caddy >/dev/null 2>&1 || true
  fi
}
