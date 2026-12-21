#!/usr/bin/env node
"use strict";

const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const path = require("path");
const { spawn } = require("child_process");

const PORT = Number(process.env.CS_GATEWAY_PORT || 19090);
const DATA_DIR = process.env.CS_DATA_DIR || path.join(__dirname, "../../data/cs-gateway");
const PUBLIC_DIR = path.join(__dirname, "public");
const STORE_PATH = path.join(DATA_DIR, "store.json");
const HANDOFF_RE = /(转人工|人工客服|找人工|human agent|talk to (a )?human|speak to (an? )?agent)/i;
let storeLock = Promise.resolve();
let imapBusy = false;
const WINDOW_MS = 24 * 60 * 60 * 1000;
const MAX_BODY_BYTES = Number(process.env.CS_MAX_BODY_BYTES || 1024 * 1024);

function loadEnvFile(file) {
  if (!file || !fs.existsSync(file)) return;
  for (const raw of fs.readFileSync(file, "utf8").split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#") || !line.includes("=")) continue;
    const idx = line.indexOf("=");
    const key = line.slice(0, idx).trim();
    let value = line.slice(idx + 1).trim();
    if ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'"))) {
      value = value.slice(1, -1);
    }
    if (process.env[key] === undefined) process.env[key] = value;
  }
}

loadEnvFile(process.env.CS_ENV_FILE);
loadEnvFile(path.join(__dirname, "../../.env.cs"));

fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 });
fs.chmodSync(DATA_DIR, 0o700);
if (fs.existsSync(STORE_PATH)) fs.chmodSync(STORE_PATH, 0o600);

function nowIso() {
  return new Date().toISOString();
}

function loadStore() {
  if (!fs.existsSync(STORE_PATH)) {
    return { conversations: {}, events: {}, deskPassword: process.env.CS_DESK_PASSWORD || "" };
  }
  return JSON.parse(fs.readFileSync(STORE_PATH, "utf8"));
}

function saveStore(store) {
  const tmp = STORE_PATH + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(store, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, STORE_PATH);
  fs.chmodSync(STORE_PATH, 0o600);
}

function withStoreLock(fn) {
  const run = storeLock.then(fn, fn);
  storeLock = run.then(
    () => undefined,
    () => undefined
  );
  return run;
}

const convChains = new Map();
const pendingYcloudEvents = new Set();
const rateHits = new Map();
const LIVECHAT_TEXT_MAX = 4000;

function withConversation(id, fn) {
  const prev = convChains.get(id) || Promise.resolve();
  const run = prev.then(fn, fn);
  convChains.set(
    id,
    run.then(
      () => undefined,
      () => undefined
    )
  );
  return run;
}

async function updateStore(mutator) {
  return withStoreLock(() => {
    const store = loadStore();
    const result = mutator(store);
    saveStore(store);
    return result;
  });
}

function ensureDeskPassword(store) {
  const fromEnv = process.env.CS_DESK_PASSWORD || "";
  if (fromEnv) {
    if (store.deskPassword !== fromEnv) {
      store.deskPassword = fromEnv;
      saveStore(store);
    }
    return fromEnv;
  }
  if (store.deskPassword) return store.deskPassword;
  store.deskPassword = crypto.randomBytes(9).toString("base64url");
  saveStore(store);
  fs.writeFileSync(path.join(DATA_DIR, "desk-password.txt"), store.deskPassword + "\n", { mode: 0o600 });
  return store.deskPassword;
}

function convId(channel, peer) {
  return `${channel}:${peer}`;
}

function getConv(store, channel, peer, extra) {
  const id = convId(channel, peer);
  if (!store.conversations[id]) {
    store.conversations[id] = {
      id,
      channel,
      peer,
      name: extra?.name || peer,
      status: "bot",
      lastInboundAt: 0,
      lastMessage: "",
      updatedAt: nowIso(),
      messages: [],
    };
  }
  return store.conversations[id];
}

function addMessage(conv, role, text, meta) {
  conv.messages.push({
    id: crypto.randomUUID(),
    role,
    text,
    at: nowIso(),
    meta: meta || {},
  });
  conv.lastMessage = text;
  conv.updatedAt = nowIso();
  if (conv.messages.length > 200) conv.messages = conv.messages.slice(-200);
}

function json(res, code, body) {
  const payload = JSON.stringify(body);
  res.writeHead(code, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
  });
  res.end(payload);
}

function readRaw(req) {
  return new Promise((resolve, reject) => {
    const declared = Number(req.headers["content-length"] || 0);
    if (declared > MAX_BODY_BYTES) {
      const err = new Error("request body too large");
      err.statusCode = 413;
      reject(err);
      req.resume();
      return;
    }
    const chunks = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size > MAX_BODY_BYTES) {
        const err = new Error("request body too large");
        err.statusCode = 413;
        reject(err);
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => resolve(Buffer.concat(chunks)));
    req.on("error", reject);
  });
}

function readJson(req) {
  return readRaw(req).then((buf) => {
    if (!buf.length) return {};
    return JSON.parse(buf.toString("utf8"));
  });
}

function timingSafeEqualHex(a, b) {
  try {
    const ba = Buffer.from(a, "hex");
    const bb = Buffer.from(b, "hex");
    if (ba.length !== bb.length) return false;
    return crypto.timingSafeEqual(ba, bb);
  } catch {
    return false;
  }
}

function verifyYcloudSignature(rawBody, header, secret) {
  if (!secret) return false;
  if (!header) return false;
  const fields = Object.fromEntries(
    header.split(",").map((part) => {
      const [k, ...rest] = part.trim().split("=");
      return [k, rest.join("=")];
    })
  );
  if (!fields.t || !fields.s || !/^\d+$/.test(fields.t)) return false;
  if (Math.abs(Math.floor(Date.now() / 1000) - Number(fields.t)) > 300) return false;
  const expected = crypto.createHmac("sha256", secret).update(fields.t + ".").update(rawBody).digest("hex");
  return timingSafeEqualHex(expected, fields.s);
}

function e164(phone) {
  const digits = String(phone || "").replace(/[^\d+]/g, "");
  if (!digits) return "";
  return digits.startsWith("+") ? digits : `+${digits}`;
}

function openIdFor(channel, peer) {
  const digest = crypto.createHash("sha256").update(String(peer)).digest("hex").slice(0, 32);
  return `${channel}_${digest}`;
}

function runPython(script, payload, timeoutMs) {
  return new Promise((resolve, reject) => {
    const child = spawn("python3", [script], { stdio: ["pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error(`${path.basename(script)} timed out`));
    }, timeoutMs);
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk;
    });
    child.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (code) => {
      clearTimeout(timer);
      if (code !== 0) reject(new Error((stderr || stdout || `${path.basename(script)} failed`).trim()));
      else resolve(stdout);
    });
    child.stdin.end(JSON.stringify(payload));
  });
}

async function chatwikiReply(openId, content) {
  const base = process.env.CHATWIKI_API_BASE || "http://127.0.0.1:18080";
  const token = process.env.CHATWIKI_API_KEY || "";
  if (!token) {
    return { ok: false, answer: "", error: "CHATWIKI_API_KEY is not set" };
  }
  try {
    const resp = await fetch(`${base.replace(/\/$/, "")}/open/chatMessage`, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ open_id: openId, content, stream: false }),
      signal: AbortSignal.timeout(30000),
    });
    const data = await resp.json().catch(() => ({}));
    if (!resp.ok || data.res !== 0) {
      return { ok: false, answer: "", error: data.msg || `chatwiki http ${resp.status}`, raw: data };
    }
    const answer = data.data?.answer || "";
    const switched = Boolean(data.data?.is_switch_manual);
    return { ok: true, answer, switched, raw: data };
  } catch (err) {
    const timedOut = err && (err.name === "TimeoutError" || err.name === "AbortError");
    return { ok: false, answer: "", error: timedOut ? "chatwiki timeout" : err.message || "chatwiki request failed" };
  }
}

function conversationStatus(id) {
  return loadStore().conversations[id]?.status || "";
}

async function commitIfBot(convId, mutator) {
  return updateStore((store) => {
    const conv = store.conversations[convId];
    if (!conv || conv.status !== "bot") return false;
    mutator(conv);
    return true;
  });
}

async function deliverIfOpen(snap, text) {
  const status = conversationStatus(snap.id);
  if (status === "manual" || status === "closed") return;
  await deliverOutbound(snap, text);
}

async function ycloudSend(payload) {
  const key = process.env.YCLOUD_API_KEY || "";
  if (!key) throw new Error("YCLOUD_API_KEY is not set");
  const resp = await fetch("https://api.ycloud.com/v2/whatsapp/messages/sendDirectly", {
    method: "POST",
    headers: { "X-API-Key": key, "Content-Type": "application/json" },
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(20000),
  });
  const data = await resp.json().catch(() => ({}));
  if (!resp.ok) {
    throw new Error(data?.error?.message || data?.message || `ycloud http ${resp.status}`);
  }
  return data;
}

async function sendWhatsappText(to, text) {
  const from = e164(process.env.YCLOUD_FROM || "");
  if (!from) throw new Error("YCLOUD_FROM is not set");
  return ycloudSend({
    from,
    to: e164(to),
    type: "text",
    text: { body: text },
  });
}

async function sendWhatsappTemplate(to, name, language, components) {
  const from = e164(process.env.YCLOUD_FROM || "");
  if (!from) throw new Error("YCLOUD_FROM is not set");
  const template = { name, language: { code: language || "en_US" } };
  if (components) template.components = components;
  return ycloudSend({ from, to: e164(to), type: "template", template });
}

async function sendEmail(to, subject, text) {
  await runPython(
    path.join(__dirname, "smtp_send.py"),
    {
      host: process.env.SMTP_HOST || "",
      port: Number(process.env.SMTP_PORT || 587),
      user: process.env.SMTP_USER || "",
      pass: process.env.SMTP_PASS || "",
      from: process.env.SMTP_FROM || process.env.SMTP_USER || "",
      to,
      subject,
      text,
      starttls: process.env.SMTP_STARTTLS !== "0",
    },
    25000
  );
}

async function pollImapOnce() {
  if (!process.env.IMAP_HOST) return [];
  const stdout = await runPython(
    path.join(__dirname, "imap_poll.py"),
    {
      host: process.env.IMAP_HOST,
      port: Number(process.env.IMAP_PORT || 993),
      user: process.env.IMAP_USER || "",
      pass: process.env.IMAP_PASS || "",
      mailbox: process.env.IMAP_MAILBOX || "INBOX",
    },
    25000
  );
  try {
    return JSON.parse(stdout || "[]");
  } catch {
    return [];
  }
}

async function markImapSeen(uids) {
  if (!uids.length || !process.env.IMAP_HOST) return;
  await runPython(
    path.join(__dirname, "imap_poll.py"),
    {
      host: process.env.IMAP_HOST,
      port: Number(process.env.IMAP_PORT || 993),
      user: process.env.IMAP_USER || "",
      pass: process.env.IMAP_PASS || "",
      mailbox: process.env.IMAP_MAILBOX || "INBOX",
      markSeen: uids,
    },
    25000
  );
}

function replyMeta(replyTo) {
  return replyTo ? { replyTo, sent: false } : {};
}

async function markReplySent(convId, replyTo) {
  if (!replyTo) return;
  await updateStore((store) => {
    const conv = store.conversations[convId];
    if (!conv) return;
    for (const item of conv.messages) {
      if (item.meta && item.meta.replyTo === replyTo) item.meta.sent = true;
    }
  });
}

async function deliverAgentOrBot(convId, inboundText, replyTo) {
  const snap = await updateStore((store) => {
    const conv = store.conversations[convId];
    if (!conv || conv.status === "closed") return null;
    return {
      id: conv.id,
      channel: conv.channel,
      peer: conv.peer,
      status: conv.status,
      subject: conv.subject || "",
      lastInboundAt: conv.lastInboundAt,
    };
  });
  if (!snap) return;
  const wantsHuman = HANDOFF_RE.test(inboundText || "");
  if (wantsHuman) {
    const notice = process.env.CS_HANDOFF_NOTICE || "已为您转接人工客服，请稍候。";
    await updateStore((store) => {
      const conv = store.conversations[convId];
      if (!conv || conv.status === "closed") return;
      conv.status = "waiting";
      addMessage(conv, "system", notice, replyMeta(replyTo));
    });
    await deliverIfOpen(snap, notice);
    await markReplySent(convId, replyTo);
    return;
  }
  if (snap.status === "waiting" || snap.status === "manual") {
    return;
  }
  const reply = await chatwikiReply(openIdFor(snap.channel, snap.peer), inboundText);
  if (reply.switched) {
    const notice = reply.answer || process.env.CS_HANDOFF_NOTICE || "已为您转接人工客服，请稍候。";
    const applied = await commitIfBot(convId, (conv) => {
      conv.status = "waiting";
      addMessage(conv, "bot", notice, replyMeta(replyTo));
    });
    if (!applied) return;
    await deliverIfOpen(snap, notice);
    await markReplySent(convId, replyTo);
    return;
  }
  if (reply.ok && reply.answer) {
    const applied = await commitIfBot(convId, (conv) => {
      addMessage(conv, "bot", reply.answer, replyMeta(replyTo));
    });
    if (!applied) return;
    await deliverIfOpen(snap, reply.answer);
    await markReplySent(convId, replyTo);
    return;
  }
  const fallback = process.env.CS_BOT_FALLBACK || "机器人暂时无法回复，已转人工，请稍候。";
  const applied = await commitIfBot(convId, (conv) => {
    conv.status = "waiting";
    addMessage(conv, "system", fallback, { ...replyMeta(replyTo), error: reply.error || "empty answer" });
  });
  if (!applied) return;
  await deliverIfOpen(snap, fallback);
  await markReplySent(convId, replyTo);
}

async function deliverOutbound(conv, text) {
  if (conv.channel === "whatsapp") {
    if (!windowOpen(conv)) {
      throw new Error("24h window closed; send a template instead");
    }
    await sendWhatsappText(conv.peer, text);
    return;
  }
  if (conv.channel === "email") {
    await sendEmail(conv.peer, conv.subject || "Re: support", text);
    return;
  }
}

function windowOpen(conv) {
  return conv.lastInboundAt && Date.now() - conv.lastInboundAt < WINDOW_MS;
}

function requireDesk(req, store) {
  return secretsEqual(req.headers["x-cs-desk-password"] || "", store.deskPassword || "");
}

function hashToken(token) {
  return crypto.createHash("sha256").update(String(token || "")).digest("hex");
}

function clientIp(req) {
  const remote = req.socket.remoteAddress || "";
  if (remote === "127.0.0.1" || remote === "::1" || remote === "::ffff:127.0.0.1") {
    const forwarded = String(req.headers["x-forwarded-for"] || "").split(",")[0].trim();
    if (forwarded) return forwarded;
  }
  return remote || "unknown";
}

function recentHits(key, windowMs) {
  const now = Date.now();
  const recent = (rateHits.get(key) || []).filter((at) => now - at < windowMs);
  rateHits.set(key, recent);
  return recent;
}

function allowRate(key, limit, windowMs) {
  return allowRates([{ key, limit, windowMs }]);
}

function allowRates(checks) {
  const prepared = checks.map((check) => ({
    ...check,
    recent: recentHits(check.key, check.windowMs),
  }));
  if (prepared.some((check) => check.recent.length >= check.limit)) return false;
  const now = Date.now();
  for (const check of prepared) {
    check.recent.push(now);
    rateHits.set(check.key, check.recent);
  }
  return true;
}

function livechatTokenOk(conv, token) {
  return Boolean(conv?.livechatTokenHash && token && secretsEqual(hashToken(token), conv.livechatTokenHash));
}

function publicConversation(conv) {
  if (!conv) return conv;
  const { livechatTokenHash, ...rest } = conv;
  return rest;
}

function serveStatic(req, res, filePath, type) {
  if (!fs.existsSync(filePath)) {
    res.writeHead(404);
    res.end("not found");
    return;
  }
  res.writeHead(200, { "Content-Type": type });
  fs.createReadStream(filePath).pipe(res);
}

function secretsEqual(given, expected) {
  const a = Buffer.from(String(given || ""));
  const b = Buffer.from(String(expected || ""));
  if (!expected || a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function looksLikeEmail(value) {
  return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
}

async function handleYcloud(req, res) {
  const raw = await readRaw(req);
  const secret = process.env.YCLOUD_WEBHOOK_SECRET || "";
  if (!secret) {
    json(res, 503, { error: "YCLOUD_WEBHOOK_SECRET is not configured" });
    return;
  }
  if (!verifyYcloudSignature(raw, req.headers["ycloud-signature"], secret)) {
    json(res, 401, { error: "invalid signature" });
    return;
  }
  let event;
  try {
    event = JSON.parse(raw.toString("utf8") || "{}");
  } catch {
    json(res, 400, { error: "invalid json" });
    return;
  }
  if (event.id && loadStore().events[event.id]) {
    json(res, 200, { ok: true, duplicate: true });
    return;
  }
  if (event.id && pendingYcloudEvents.has(event.id)) {
    json(res, 503, { error: "event already processing" });
    return;
  }
  if (event.id) pendingYcloudEvents.add(event.id);

  try {
    if (event.type === "whatsapp.inbound_message.received") {
      const msg = event.whatsappInboundMessage || {};
      const peer = e164(msg.from || "");
      if (peer) {
        const id = convId("whatsapp", peer);
        await withConversation(id, async () => {
          let text = "";
          if (msg.type === "text") text = msg.text?.body || "";
          else if (msg.type === "button") text = msg.button?.text || "[button]";
          else if (msg.type === "interactive") {
            text = msg.interactive?.button_reply?.title || msg.interactive?.list_reply?.title || "[interactive]";
          } else text = `[${msg.type || "message"}]`;
          const pending = await updateStore((store) => {
            const conv = getConv(store, "whatsapp", peer, { name: msg.customerProfile?.name || peer });
            const existing = msg.wamid
              ? conv.messages.find((item) => item.meta && item.meta.wamid === msg.wamid)
              : null;
            if (existing) {
              if (existing.meta.handled) return { action: "done" };
              if (conv.status === "closed") {
                existing.meta.handled = true;
                return { action: "done" };
              }
              const reply = conv.messages.find((item) => item.meta && item.meta.replyTo === msg.wamid);
              if (reply && reply.meta.sent) {
                existing.meta.handled = true;
                return { action: "done" };
              }
              if (reply) return { action: "resend", text: reply.text };
              return { action: "resume" };
            }
            if (conv.status === "closed") conv.status = "bot";
            conv.lastInboundAt = Date.now();
            addMessage(conv, "customer", text, { wamid: msg.wamid, type: msg.type, handled: false });
            return { action: "new" };
          });
          if (pending.action === "done") return;
          try {
            if (pending.action === "resend") {
              const conv = loadStore().conversations[id];
              if (conv && conv.status !== "closed" && conv.status !== "manual") {
                await deliverOutbound(conv, pending.text);
                await markReplySent(id, msg.wamid);
              }
            } else {
              await deliverAgentOrBot(id, text, msg.wamid);
            }
          } catch (err) {
            await updateStore((store) => {
              const conv = store.conversations[id];
              if (conv) addMessage(conv, "system", `发送失败: ${err.message}`);
            });
          }
          if (msg.wamid) {
            await updateStore((store) => {
              const conv = store.conversations[id];
              const existing = conv?.messages.find((item) => item.meta && item.meta.wamid === msg.wamid);
              if (existing) existing.meta.handled = true;
            });
          }
        });
      }
    }
    if (event.id) {
      await updateStore((store) => {
        store.events[event.id] = Date.now();
      });
    }
    json(res, 200, { ok: true });
  } finally {
    if (event.id) pendingYcloudEvents.delete(event.id);
  }
}

async function handleEmailInbound(req, res) {
  const secret = process.env.EMAIL_WEBHOOK_SECRET || "";
  if (!secret) {
    json(res, 503, { error: "EMAIL_WEBHOOK_SECRET is not configured" });
    return;
  }
  const given = req.headers["x-cs-email-secret"] || "";
  if (!secretsEqual(given, secret)) {
    json(res, 401, { error: "invalid email webhook secret" });
    return;
  }
  const body = await readJson(req);
  const from = String(body.from || body.sender || "").trim().toLowerCase();
  const text = String(body.text || body.body || body["stripped-text"] || "").trim();
  const subject = String(body.subject || "support");
  if (!from || !text || !looksLikeEmail(from)) {
    json(res, 400, { error: "valid from and text required" });
    return;
  }
  const id = convId("email", from);
  await withConversation(id, async () => {
    await updateStore((store) => {
      const conv = getConv(store, "email", from, { name: body.fromName || from });
      if (conv.status === "closed") conv.status = "bot";
      conv.subject = subject.startsWith("Re:") ? subject : `Re: ${subject}`;
      conv.lastInboundAt = Date.now();
      addMessage(conv, "customer", text, { subject });
    });
    try {
      await deliverAgentOrBot(id, text);
    } catch (err) {
      await updateStore((store) => {
        const conv = store.conversations[id];
        if (conv) addMessage(conv, "system", `发送失败: ${err.message}`);
      });
    }
  });
  json(res, 200, { ok: true });
}

async function ingestEmailMessages(items) {
  if (!items.length) return [];
  const seen = [];
  for (const item of items) {
    const from = String(item.from || "").trim().toLowerCase();
    const text = String(item.text || "").trim();
    if (!from || !text) {
      if (item.uid) seen.push(item.uid);
      continue;
    }
    const id = convId("email", from);
    await withConversation(id, async () => {
      await updateStore((store) => {
        const conv = getConv(store, "email", from, { name: item.name || from });
        if (conv.status === "closed") conv.status = "bot";
        conv.subject = item.subject ? (String(item.subject).startsWith("Re:") ? item.subject : `Re: ${item.subject}`) : "Re: support";
        conv.lastInboundAt = Date.now();
        addMessage(conv, "customer", text, { subject: item.subject || "" });
      });
      try {
        await deliverAgentOrBot(id, text);
      } catch (err) {
        await updateStore((store) => {
          const conv = store.conversations[id];
          if (conv) addMessage(conv, "system", `发送失败: ${err.message}`);
        });
      }
    });
    if (item.uid) seen.push(item.uid);
  }
  return seen;
}

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, "http://127.0.0.1");
    const store = loadStore();
    ensureDeskPassword(store);

    if (req.method === "GET" && (url.pathname === "/cs" || url.pathname === "/cs/")) {
      serveStatic(req, res, path.join(PUBLIC_DIR, "desk.html"), "text/html; charset=utf-8");
      return;
    }
    if (req.method === "GET" && url.pathname === "/cs/livechat") {
      serveStatic(req, res, path.join(PUBLIC_DIR, "livechat.html"), "text/html; charset=utf-8");
      return;
    }
    if (req.method === "GET" && url.pathname === "/cs/health") {
      json(res, 200, {
        ok: true,
        ycloud: Boolean(process.env.YCLOUD_API_KEY && process.env.YCLOUD_FROM),
        email: Boolean(process.env.SMTP_HOST),
        chatwiki: Boolean(process.env.CHATWIKI_API_KEY),
      });
      return;
    }
    if (req.method === "POST" && url.pathname === "/cs/webhooks/ycloud") {
      await handleYcloud(req, res);
      return;
    }
    if (req.method === "POST" && url.pathname === "/cs/webhooks/email") {
      await handleEmailInbound(req, res);
      return;
    }
    if (req.method === "POST" && url.pathname === "/cs/livechat/session") {
      const body = await readJson(req);
      const peer = String(body.visitorId || req.headers["x-cs-visitor-id"] || "").replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 64);
      const token = String(req.headers["x-cs-livechat-token"] || "");
      const existing = peer ? loadStore().conversations[convId("livechat", peer)] : null;
      if (existing && livechatTokenOk(existing, token)) {
        json(res, 200, { visitorId: peer, token });
        return;
      }
      if (!allowRate(`livechat-session:${clientIp(req)}`, 10, 10 * 60 * 1000)) {
        json(res, 429, { error: "too many livechat sessions" });
        return;
      }
      const visitorId = crypto.randomBytes(12).toString("hex");
      const issued = crypto.randomBytes(24).toString("base64url");
      await updateStore((store) => {
        const conv = getConv(store, "livechat", visitorId, { name: body.name || visitorId });
        conv.livechatTokenHash = hashToken(issued);
      });
      json(res, 200, { visitorId, token: issued });
      return;
    }
    if (req.method === "POST" && url.pathname === "/cs/livechat/message") {
      const body = await readJson(req);
      const peer = String(body.visitorId || req.headers["x-cs-visitor-id"] || "").replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 64);
      const text = String(body.text || "").trim();
      const token = String(req.headers["x-cs-livechat-token"] || "");
      if (!peer || !text) {
        json(res, 400, { error: "visitorId and text required" });
        return;
      }
      if (text.length > LIVECHAT_TEXT_MAX) {
        json(res, 400, { error: "text too long" });
        return;
      }
      const id = convId("livechat", peer);
      if (!livechatTokenOk(loadStore().conversations[id], token)) {
        json(res, 401, { error: "livechat token required" });
        return;
      }
      if (!allowRates([
        { key: `livechat-msg:${peer}`, limit: 20, windowMs: 60 * 1000 },
        { key: `livechat-ip:${clientIp(req)}`, limit: 60, windowMs: 60 * 1000 },
      ])) {
        json(res, 429, { error: "too many livechat messages" });
        return;
      }
      await withConversation(id, async () => {
        const started = await updateStore((store) => {
          const conv = store.conversations[id];
          if (!conv || !livechatTokenOk(conv, token)) return null;
          if (conv.status === "closed") conv.status = "bot";
          conv.lastInboundAt = Date.now();
          addMessage(conv, "customer", text);
          return { status: conv.status, before: conv.messages.length };
        });
        if (!started) {
          json(res, 401, { error: "livechat token required" });
          return;
        }
        if (HANDOFF_RE.test(text)) {
          await updateStore((store) => {
            const conv = store.conversations[id];
            if (!conv) return;
            conv.status = "waiting";
            addMessage(conv, "system", process.env.CS_HANDOFF_NOTICE || "已为您转接人工客服，请稍候。");
          });
        } else if (started.status === "bot") {
          const reply = await chatwikiReply(openIdFor("livechat", peer), text);
          await commitIfBot(id, (conv) => {
            if (reply.switched || !reply.ok || !reply.answer) {
              conv.status = "waiting";
              addMessage(conv, "system", reply.answer || process.env.CS_BOT_FALLBACK || "机器人暂时无法回复，已转人工，请稍候。");
            } else {
              addMessage(conv, "bot", reply.answer);
            }
          });
        }
        const conv = loadStore().conversations[id];
        json(res, 200, { ok: true, status: conv.status, messages: conv.messages.slice(started.before - 1) });
      });
      return;
    }
    if (req.method === "GET" && url.pathname === "/cs/livechat/messages") {
      const peer = String(req.headers["x-cs-visitor-id"] || "").replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 64);
      const token = String(req.headers["x-cs-livechat-token"] || "");
      const conv = store.conversations[convId("livechat", peer)];
      if (!peer || !livechatTokenOk(conv, token)) {
        json(res, 401, { error: "livechat token required" });
        return;
      }
      if (!allowRate(`livechat-poll:${peer}`, 60, 60 * 1000)) {
        json(res, 429, { error: "too many livechat polls" });
        return;
      }
      json(res, 200, { status: conv.status || "bot", messages: conv.messages || [] });
      return;
    }

    if (url.pathname.startsWith("/cs/api/")) {
      if (!requireDesk(req, store)) {
        json(res, 401, { error: "desk password required" });
        return;
      }
      if (req.method === "GET" && url.pathname === "/cs/api/conversations") {
        const list = Object.values(store.conversations)
          .filter((conv) => (conv.messages || []).length)
          .sort((a, b) => String(b.updatedAt).localeCompare(String(a.updatedAt)));
        json(res, 200, { conversations: list.map((conv) => {
          const { messages, livechatTokenHash, ...rest } = conv;
          return rest;
        }) });
        return;
      }
      if (req.method === "GET" && url.pathname.startsWith("/cs/api/conversations/")) {
        const id = decodeURIComponent(url.pathname.slice("/cs/api/conversations/".length));
        const conv = store.conversations[id];
        if (!conv) {
          json(res, 404, { error: "not found" });
          return;
        }
        json(res, 200, { conversation: publicConversation(conv) });
        return;
      }
      if (req.method === "POST" && url.pathname === "/cs/api/reply") {
        const body = await readJson(req);
        const conv = store.conversations[body.id];
        const text = String(body.text || "").trim();
        if (!conv || !text) {
          json(res, 400, { error: "id and text required" });
          return;
        }
        await withConversation(body.id, async () => {
          const current = loadStore().conversations[body.id];
          if (!current) {
            json(res, 404, { error: "not found" });
            return;
          }
          try {
            if (current.channel !== "livechat") await deliverOutbound(current, text);
          } catch (err) {
            json(res, 502, { error: err.message });
            return;
          }
          const saved = await updateStore((store) => {
            const conv = store.conversations[body.id];
            if (!conv) return null;
            if (conv.status !== "closed") conv.status = "manual";
            addMessage(conv, "agent", text);
            return conv;
          });
          json(res, 200, { ok: true, conversation: publicConversation(saved) });
        });
        return;
      }
      if (req.method === "POST" && url.pathname === "/cs/api/status") {
        const body = await readJson(req);
        const conv = store.conversations[body.id];
        if (!conv || !["bot", "waiting", "manual", "closed"].includes(body.status)) {
          json(res, 400, { error: "invalid status" });
          return;
        }
        const ok = await updateStore((store) => {
          const current = store.conversations[body.id];
          if (!current) return false;
          current.status = body.status;
          current.updatedAt = nowIso();
          return true;
        });
        if (!ok) json(res, 404, { error: "not found" });
        else json(res, 200, { ok: true });
        return;
      }
      if (req.method === "POST" && url.pathname === "/cs/api/outbound") {
        const body = await readJson(req);
        const to = e164(body.to || "");
        const text = String(body.text || "").trim();
        if (!to) {
          json(res, 400, { error: "to required" });
          return;
        }
        const id = convId("whatsapp", to);
        await withConversation(id, async () => {
          const conv = await updateStore((store) => getConv(store, "whatsapp", to));
          try {
            if (body.template) {
              await sendWhatsappTemplate(to, body.template, body.language, body.components);
              await updateStore((store) => {
                const current = getConv(store, "whatsapp", to);
                addMessage(current, "agent", `[template:${body.template}]`);
                current.status = "manual";
              });
            } else {
              if (!text) {
                json(res, 400, { error: "text required" });
                return;
              }
              if (!windowOpen(conv) && !body.force) {
                json(res, 409, { error: "24h window closed; send a template instead" });
                return;
              }
              await sendWhatsappText(to, text);
              await updateStore((store) => {
                const current = getConv(store, "whatsapp", to);
                addMessage(current, "agent", text);
                current.status = "manual";
              });
            }
          } catch (err) {
            json(res, 502, { error: err.message });
            return;
          }
          json(res, 200, { ok: true });
        });
        return;
      }
    }

    json(res, 404, { error: "not found" });
  } catch (err) {
    console.error(err);
    json(res, err.statusCode || 500, { error: err.message || "server error" });
  }
});

server.listen(PORT, "127.0.0.1", () => {
  const store = loadStore();
  ensureDeskPassword(store);
  console.log(`cs-gateway listening on 127.0.0.1:${PORT}`);
});

if (process.env.IMAP_HOST) {
  setInterval(() => {
    if (imapBusy) return;
    imapBusy = true;
    pollImapOnce()
      .then(ingestEmailMessages)
      .then((uids) => markImapSeen(uids || []))
      .catch((err) => console.error(err))
      .finally(() => {
        imapBusy = false;
      });
  }, Number(process.env.IMAP_POLL_MS || 30000));
}
