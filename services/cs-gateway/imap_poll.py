#!/usr/bin/env python3
import email
import imaplib
import json
import ssl
import sys
from email.header import decode_header

cfg = json.load(sys.stdin)
context = ssl.create_default_context()
client = imaplib.IMAP4_SSL(cfg["host"], int(cfg.get("port") or 993), ssl_context=context)
client.login(cfg.get("user") or "", cfg.get("pass") or "")
client.select(cfg.get("mailbox") or "INBOX")
typ, data = client.search(None, "UNSEEN")
out = []
if typ == "OK":
    for num in data[0].split():
        typ, msg_data = client.fetch(num, "(RFC822)")
        if typ != "OK":
            continue
        msg = email.message_from_bytes(msg_data[0][1])
        subject = msg.get("Subject") or ""
        decoded = decode_header(subject)
        subject = "".join(
            (part.decode(enc or "utf-8") if isinstance(part, bytes) else part)
            for part, enc in decoded
        )
        from_addr = email.utils.parseaddr(msg.get("From") or "")[1]
        text = ""
        if msg.is_multipart():
            for part in msg.walk():
                if part.get_content_type() == "text/plain" and not part.get_filename():
                    payload = part.get_payload(decode=True) or b""
                    text = payload.decode(part.get_content_charset() or "utf-8", "replace")
                    break
        else:
            payload = msg.get_payload(decode=True) or b""
            text = payload.decode(msg.get_content_charset() or "utf-8", "replace")
        out.append({"from": from_addr, "subject": subject, "text": text.strip()})
        client.store(num, "+FLAGS", "\\Seen")
client.logout()
json.dump(out, sys.stdout)
