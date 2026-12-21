#!/usr/bin/env bash
# Start the CS gateway and, if needed, create a ChatWiki robot + open API key.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/docker.sh
source "${ROOT_DIR}/scripts/lib/docker.sh"

require_docker
mkdir -p "${ROOT_DIR}/data/cs-gateway"

ENV_FILE="${ROOT_DIR}/.env.cs"
if [[ ! -f "$ENV_FILE" ]]; then
  umask 077
  cp "${ROOT_DIR}/.env.cs.example" "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"
if ! grep -q '^EMAIL_WEBHOOK_SECRET=.\+' "$ENV_FILE"; then
  secret="$(openssl rand -hex 24)"
  if grep -q '^EMAIL_WEBHOOK_SECRET=' "$ENV_FILE"; then
    sed -i "s/^EMAIL_WEBHOOK_SECRET=.*/EMAIL_WEBHOOK_SECRET=${secret}/" "$ENV_FILE"
  else
    printf '\nEMAIL_WEBHOOK_SECRET=%s\n' "$secret" >>"$ENV_FILE"
  fi
  chmod 600 "$ENV_FILE"
  umask 077
  printf '%s\n' "$secret" >"${ROOT_DIR}/data/cs-gateway/email-webhook-secret.txt"
  chmod 600 "${ROOT_DIR}/data/cs-gateway/email-webhook-secret.txt"
fi

python3 - "$ENV_FILE" <<'PY'
import json, os, sys, urllib.parse, urllib.request

env_path = sys.argv[1]
vals = {}
for line in open(env_path, encoding="utf-8"):
    line=line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k,v=line.split("=",1)
    vals[k]=v

def post(url, data, headers=None):
    body = urllib.parse.urlencode(data).encode()
    req = urllib.request.Request(url, data=body, headers=headers or {})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)

def get(url, headers=None):
    req = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)

if not vals.get("CHATWIKI_API_KEY"):
    try:
        login = post("http://127.0.0.1:18080/manage/login", {
            "user_name": os.environ.get("CHATWIKI_ADMIN_USER", "admin"),
            "password": os.environ.get("CHATWIKI_ADMIN_PASSWORD", "chatwiki.com@123"),
        })
        token = login["data"]["token"]
        headers = {"token": token}
        robots = get("http://127.0.0.1:18080/manage/getRobotList", headers).get("data") or []
        robot_key = robots[0]["robot_key"] if robots else ""
        if not robot_key:
            created = post("http://127.0.0.1:18080/manage/saveRobot", {
                "robot_name": "Overseas CS",
                "robot_intro": "YCloud / LiveChat / Email",
            }, headers)
            if created.get("res") != 0:
                raise RuntimeError(created.get("msg") or created)
            data = created.get("data")
            robot_key = data.get("robot_key") if isinstance(data, dict) else data
            if not robot_key:
                robots = get("http://127.0.0.1:18080/manage/getRobotList", headers).get("data") or []
                robot_key = robots[0]["robot_key"]
        added = post("http://127.0.0.1:18080/manage/addRobotApikey", {"robot_key": robot_key}, headers)
        if added.get("res") != 0:
            raise RuntimeError(added.get("msg") or added)
        listed = post("http://127.0.0.1:18080/manage/listRobotApikey", {"robot_key": robot_key}, headers)
        keys = listed.get("data") or []
        api_key = ""
        if isinstance(keys, list) and keys:
            api_key = keys[0].get("key") or ""
        elif isinstance(keys, dict):
            api_key = (keys.get("list") or [{}])[0].get("key") or ""
        if not api_key:
            raise RuntimeError("api key list empty")
        vals["CHATWIKI_API_KEY"] = api_key
        vals["CHATWIKI_ROBOT_KEY"] = robot_key
        print("ChatWiki open API key ready")
    except Exception as exc:
        print(f"警告: 未能自动创建 ChatWiki 机器人/API Key: {exc}")
        print("请先在管理后台配置 LLM 并创建机器人，再把开放 API Key 写入 .env.cs 的 CHATWIKI_API_KEY。")

out=[]
seen=set()
for line in open(env_path, encoding="utf-8"):
    raw=line.rstrip("\n")
    if raw.strip() and not raw.strip().startswith("#") and "=" in raw:
        k=raw.split("=",1)[0]
        if k in vals:
            out.append(f"{k}={vals[k]}")
            seen.add(k)
            continue
    out.append(raw)
for k,v in vals.items():
    if k not in seen:
        out.append(f"{k}={v}")
open(env_path,"w",encoding="utf-8").write("\n".join(out)+"\n")
os.chmod(env_path, 0o600)
PY

"${DOCKER[@]}" compose -f "${ROOT_DIR}/deploy/docker-compose.edge.yml" up -d --force-recreate cs_gateway

echo
echo "通道网关已启动: http://127.0.0.1:19090/cs/health"
echo "坐席台路径: /cs/"
echo "LiveChat:   /cs/livechat"
echo "请编辑 ${ENV_FILE} 填入 YCLOUD_* 与邮箱 SMTP/IMAP。"
if [[ -f "${ROOT_DIR}/data/cs-gateway/desk-password.txt" ]]; then
  echo "坐席密码见 data/cs-gateway/desk-password.txt"
fi
