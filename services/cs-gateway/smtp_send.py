#!/usr/bin/env python3
import json
import smtplib
import ssl
import sys
from email.message import EmailMessage

cfg = json.load(sys.stdin)
if not cfg.get("host") or not cfg.get("to"):
    raise SystemExit("SMTP_HOST and recipient are required")

msg = EmailMessage()
msg["From"] = cfg.get("from") or cfg.get("user")
msg["To"] = cfg["to"]
msg["Subject"] = cfg.get("subject") or "Re: support"
msg.set_content(cfg.get("text") or "")

context = ssl.create_default_context()
port = int(cfg.get("port") or 587)
if port == 465:
    client = smtplib.SMTP_SSL(cfg["host"], port, timeout=20, context=context)
else:
    client = smtplib.SMTP(cfg["host"], port, timeout=20)
    if cfg.get("starttls", True):
        client.starttls(context=context)
with client:
    if cfg.get("user"):
        client.login(cfg["user"], cfg.get("pass") or "")
    client.send_message(msg)
print("ok")
