#!/usr/bin/env python3
import email
import html
import imaplib
import json
import re
import ssl
import sys
from email.header import decode_header

cfg = json.load(sys.stdin)
context = ssl.create_default_context()
client = imaplib.IMAP4_SSL(cfg["host"], int(cfg.get("port") or 993), ssl_context=context)
client.login(cfg.get("user") or "", cfg.get("pass") or "")
client.select(cfg.get("mailbox") or "INBOX")

mark_seen = cfg.get("markSeen") or []
if mark_seen:
    for uid in mark_seen:
        client.store(str(uid).encode(), "+FLAGS", "\\Seen")
    client.logout()
    json.dump({"ok": True}, sys.stdout)
    raise SystemExit(0)


def decode_subject(raw):
    decoded = decode_header(raw or "")
    return "".join(
        (part.decode(enc or "utf-8") if isinstance(part, bytes) else part)
        for part, enc in decoded
    )


def part_text(part):
    payload = part.get_payload(decode=True) or b""
    return payload.decode(part.get_content_charset() or "utf-8", "replace")


def extract_text(msg):
    plain = ""
    html_body = ""
    if msg.is_multipart():
        for part in msg.walk():
            if part.get_filename():
                continue
            ctype = part.get_content_type()
            if ctype == "text/plain" and not plain:
                plain = part_text(part)
            elif ctype == "text/html" and not html_body:
                html_body = part_text(part)
    elif msg.get_content_type() == "text/html":
        html_body = part_text(msg)
    else:
        plain = part_text(msg)
    if plain.strip():
        return plain.strip()
    if html_body.strip():
        text = re.sub(r"(?is)<(script|style).*?>.*?</\1>", " ", html_body)
        text = re.sub(r"(?s)<[^>]+>", " ", text)
        return html.unescape(re.sub(r"\s+", " ", text)).strip()
    return ""


typ, data = client.search(None, "UNSEEN")
out = []
if typ == "OK":
    for num in data[0].split():
        typ, msg_data = client.fetch(num, "(RFC822)")
        if typ != "OK":
            continue
        msg = email.message_from_bytes(msg_data[0][1])
        out.append(
            {
                "uid": num.decode() if isinstance(num, bytes) else str(num),
                "from": email.utils.parseaddr(msg.get("From") or "")[1],
                "subject": decode_subject(msg.get("Subject") or ""),
                "text": extract_text(msg),
            }
        )
client.logout()
json.dump(out, sys.stdout)
