import { verifySshSig, sigPublicKey } from "./sshsig.js";
import { verifyGithubSignature } from "./hmac.js";
import { notifyReport, notifyAccountAlert, notifyEnrollment } from "./notify.js";
import { fingerprint, parseAdminKeys, cleanEnroll, cleanAdmin, cleanBotLogin, cleanLogin, ipBucket } from "./members.js";

export { Hub } from "./hub.js";

const SKEW_MS = 600_000;
const MAX_BODY = 8192;
const QUEUE_SKEW_MS = 300_000;
const HEX40 = /^[0-9a-f]{40}$/;

function b64decode(s) {
  try {
    const bin = atob(s);
    return Uint8Array.from(bin, (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

// The key (one of `keys`) whose signature over raw in `namespace` verifies, or null.
export async function verifyAny(sig, raw, namespace, keys) {
  for (const k of keys) {
    if (k && (await verifySshSig(sig, raw, namespace, k))) return k;
  }
  return null;
}

const orgMode = (env) => env.MODE === "org";
// Keys that may sign /queue, /report and /alert: the admin keys in org mode, the note key otherwise.
const controlKeys = (env) => (orgMode(env) ? parseAdminKeys(env.ADMIN_PUBKEYS) : [env.NOTE_PUBKEY || ""]);

function validNote(n) {
  return (
    n && typeof n === "object" &&
    typeof n.repo === "string" && /^[a-z0-9._-]+\/[a-z0-9._-]+$/.test(n.repo) &&
    typeof n.ref === "string" && n.ref.startsWith("refs/") &&
    HEX40.test(n.old_sha) && HEX40.test(n.new_sha) &&
    Number.isInteger(n.ts) &&
    typeof n.nonce === "string" && /^[0-9a-f]{32}$/.test(n.nonce)
  );
}

async function handleNote(request, env) {
  const text = await request.text();
  if (text.length > MAX_BODY) return new Response("too large", { status: 400 });
  let body;
  try { body = JSON.parse(text); } catch { return new Response("bad json", { status: 400 }); }
  if (!body || typeof body.payload !== "string" || typeof body.sig !== "string") {
    return new Response("bad body", { status: 400 });
  }
  const raw = b64decode(body.payload);
  if (!raw) return new Response("bad base64", { status: 400 });

  // Org mode: the signature names its key; that key must be an active member key, and the signer is the member
  // the Hub records for it (never a login from the payload). Pending or revoked keys are unknown here.
  let signer = null;
  if (orgMode(env)) {
    const fp = await fingerprint(sigPublicKey(body.sig) ?? "");
    const m = fp ? await getHub(env).memberByFp(fp) : null;
    if (!m || !(await verifySshSig(body.sig, raw, "gitzilla-note", m.pubkey))) {
      return new Response("bad signature", { status: 401 });
    }
    signer = { login: m.login, fp };
  } else if (!(await verifySshSig(body.sig, raw, "gitzilla-note", env.NOTE_PUBKEY || ""))) {
    return new Response("bad signature", { status: 401 });
  }
  let note;
  try { note = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)); } catch { return new Response("bad payload", { status: 400 }); }
  if (!validNote(note)) return new Response("bad payload", { status: 400 });

  const now = Date.now();
  if (Math.abs(note.ts * 1000 - now) > SKEW_MS) return new Response("ts out of range", { status: 422 });

  const hub = getHub(env);
  const added = signer
    ? await hub.addNote(note.repo, note.ref, note.new_sha, note.nonce, note.ts, now, signer)
    : await hub.addNote(note.repo, note.ref, note.new_sha, note.nonce, note.ts, now);
  if (added === null) return new Response("bad signature", { status: 401 }); // key revoked meanwhile
  if (added === "full") return new Response("too many signers", { status: 409 });
  if (!added) return new Response("replayed", { status: 409 });
  return new Response(null, { status: 204 });
}

const REPO_RE = /^[a-z0-9._-]+\/[a-z0-9._-]+$/;
const REPORT_MAX = 50;
const REPORT_REASONS = [
  "ref moved since the incident", "old commit not available locally", "could not send note",
  "not flagged critical — review manually", "interleaved with your own pushes", "invalid event",
  "no change", "push failed", "restore target not verified — review manually",
  "no push permission", // org profile: the admin's account may not push to that repo
  "repo not visible to org token", // org profile: gh (the profile's org token) got 404/403/401 for that repo
  "no org signers file", // org profile: no allowed_signers of its own, so no restore target can be verified
];

const REASON_DETAIL = /^[A-Za-z0-9 ._:/-]{0,100}$/;
const REPORT_TOTAL_MAX = 100_000;
// Exact fixed reason, or fixed reason + " (" + detail + ")" with a restricted detail charset.
export function validReason(r) {
  if (typeof r !== "string") return false;
  return REPORT_REASONS.some((p) =>
    r === p || (r.startsWith(p + " (") && r.endsWith(")") && REASON_DETAIL.test(r.slice(p.length + 2, -1))));
}

// Returns a clean report, or null if anything is off.
function cleanReport(r) {
  if (!r || typeof r !== "object" || !Number.isInteger(r.ts)) return null;
  if (typeof r.nonce !== "string" || !/^[0-9a-f]{32}$/.test(r.nonce)) return null;
  if (!Array.isArray(r.restored) || !Array.isArray(r.skipped)) return null;
  const okTotal = (t, n) => Number.isInteger(t) && t >= n && t <= REPORT_TOTAL_MAX;
  if (!okTotal(r.restored_total, r.restored.length) || !okTotal(r.skipped_total, r.skipped.length)) return null;
  if (r.restored.length > REPORT_MAX || r.skipped.length > REPORT_MAX) return null;
  const base = (e) => e && typeof e === "object" && typeof e.repo === "string" && REPO_RE.test(e.repo) &&
    typeof e.ref === "string" && e.ref.startsWith("refs/");
  const restored = [], skipped = [];
  for (const e of r.restored) {
    if (!base(e)) return null;
    restored.push({ repo: e.repo, ref: e.ref });
  }
  for (const e of r.skipped) {
    if (!base(e) || !validReason(e.reason)) return null;
    skipped.push({ repo: e.repo, ref: e.ref, reason: e.reason.slice(0, 120) });
  }
  return { ts: r.ts, nonce: r.nonce, restored, skipped, restored_total: r.restored_total, skipped_total: r.skipped_total };
}

async function handleReport(request, env) {
  const text = await request.text();
  if (text.length > MAX_BODY) return new Response("too large", { status: 400 });
  let body;
  try { body = JSON.parse(text); } catch { return new Response("bad json", { status: 400 }); }
  if (!body || typeof body.payload !== "string" || typeof body.sig !== "string") {
    return new Response("bad body", { status: 400 });
  }
  const raw = b64decode(body.payload);
  if (!raw) return new Response("bad base64", { status: 400 });
  if (!(await verifyAny(body.sig, raw, "gitzilla-report", controlKeys(env)))) {
    return new Response("bad signature", { status: 401 });
  }
  let parsed;
  try { parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)); } catch { return new Response("bad payload", { status: 400 }); }
  const report = cleanReport(parsed);
  if (!report) return new Response("bad payload", { status: 400 });

  const now = Date.now();
  if (Math.abs(report.ts * 1000 - now) > SKEW_MS) return new Response("ts out of range", { status: 422 });
  if (!(await getHub(env).useNonce(report.nonce, report.ts, now))) return new Response("replayed", { status: 409 });

  try { await notifyReport(report, env); } catch (e) { console.error("report notify failed", e); }
  return new Response(null, { status: 204 });
}

// POST /alert: account alerts from the Mac's reconcile, signed in their own namespace. Strict shape: exactly
// these keys, fixed values; the Worker writes the message text itself (no free text from the Mac). kind "test"
// (bin/notify-test) is exactly {kind, ts, nonce}; its calls use the hourly test gate.
const ALERT_SKEW_MS = 300_000;
const ALERT_FIELDS = {
  "new-key": {
    key_type: (v) => typeof v === "string" && /^(ssh-|ecdsa-|sk-)[A-Za-z0-9@.-]{1,60}$/.test(v),
    fingerprint: (v) => typeof v === "string" && /^SHA256:[A-Za-z0-9+/]{43}$/.test(v),
    source: (v) => v === "auth" || v === "signing",
  },
  test: {},
  "missed-webhook": {
    refs: (v) => Number.isInteger(v) && v >= 1 && v <= 100_000,
    repos: (v) => Number.isInteger(v) && v >= 1 && v <= 100_000,
  },
};

function cleanAlert(a) {
  if (!a || typeof a !== "object" || Array.isArray(a)) return null;
  const spec = Object.hasOwn(ALERT_FIELDS, a.kind) ? ALERT_FIELDS[a.kind] : null;
  if (!spec || !Number.isInteger(a.ts)) return null;
  if (typeof a.nonce !== "string" || !/^[0-9a-f]{32}$/.test(a.nonce)) return null;
  const want = ["kind", "ts", "nonce", ...Object.keys(spec)];
  const keys = Object.keys(a);
  if (keys.length !== want.length || !keys.every((k) => want.includes(k))) return null;
  const out = { kind: a.kind, ts: a.ts, nonce: a.nonce };
  for (const [k, ok] of Object.entries(spec)) {
    if (!ok(a[k])) return null;
    out[k] = a[k];
  }
  return out;
}

async function handleAlert(request, env) {
  const text = await request.text();
  if (text.length > MAX_BODY) return new Response("too large", { status: 400 });
  let body;
  try { body = JSON.parse(text); } catch { return new Response("bad json", { status: 400 }); }
  if (!body || typeof body.payload !== "string" || typeof body.sig !== "string") {
    return new Response("bad body", { status: 400 });
  }
  const raw = b64decode(body.payload);
  if (!raw) return new Response("bad base64", { status: 400 });
  if (!(await verifyAny(body.sig, raw, "gitzilla-alert", controlKeys(env)))) {
    return new Response("bad signature", { status: 401 });
  }
  let parsed;
  try { parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)); } catch { return new Response("bad payload", { status: 400 }); }
  const a = cleanAlert(parsed);
  if (!a) return new Response("bad payload", { status: 400 });
  const now = Date.now();
  if (Math.abs(a.ts * 1000 - now) > ALERT_SKEW_MS) return new Response("ts out of range", { status: 422 });
  if (!(await getHub(env).useNonce(a.nonce, a.ts, now))) return new Response("replayed", { status: 409 });
  try { await notifyAccountAlert(a, env, 8000, (n) => getHub(env).callAllowed(n, Date.now(), a.kind === "test")); } catch (e) { console.error("alert notify failed", e); }
  return new Response(null, { status: 204 });
}

const json = (obj, status = 200) =>
  new Response(JSON.stringify(obj), { status, headers: { "content-type": "application/json" } });
const getHub = (env) => env.HUB.get(env.HUB.idFromName("main"));

// Org mode: who pushed (validated, lowercased login; null when missing or malformed, which classifies as
// unenrolled) and whether every commit was made by GitHub's web-flow (the web UI).
function orgPushFields(p, env) {
  const login = cleanBotLogin(p.sender?.login);
  const sender = login ? { login, type: p.sender.type === "Bot" ? "Bot" : "User" } : null;
  const commits = Array.isArray(p.commits) ? p.commits : [];
  const webflow = commits.length > 0 && commits.every((c) => c?.committer?.username === "web-flow");
  return { org: true, sender, webflow, web_flow: env.WEB_FLOW === "silent" ? "silent" : "orange" };
}

// Personal mode: the newest commit of the push (head_commit, which must be the pushed tip) names GitHub's web-flow
// as its committer: a pull request merged, or a file edited, on github.com. Used for the alert's label only
// (classify.js). Org mode keeps its stricter test above (every commit), because there it can silence a push.
function webTip(p) {
  const h = p.head_commit;
  return Boolean(h) && typeof h === "object" && h.id === p.after && h.committer?.username === "web-flow";
}

async function handleWebhook(request, env) {
  const body = new Uint8Array(await request.arrayBuffer());
  if (!env.WEBHOOK_SECRET ||
      !(await verifyGithubSignature(env.WEBHOOK_SECRET, body, request.headers.get("X-Hub-Signature-256")))) {
    return new Response("bad signature", { status: 401 });
  }
  const event = request.headers.get("X-GitHub-Event");
  const delivery = request.headers.get("X-GitHub-Delivery");
  if (!["push", "installation", "installation_repositories"].includes(event)) return new Response(null, { status: 204 });
  if (!delivery) return new Response("missing delivery", { status: 400 });
  let p;
  try { p = JSON.parse(new TextDecoder().decode(body)); } catch { return new Response("bad json", { status: 400 }); }
  if (!p || typeof p !== "object") return new Response("bad json", { status: 400 });
  const now = Date.now();
  const hub = getHub(env);

  if (event === "push") {
    const repo = p.repository?.full_name;
    if (typeof repo !== "string" || typeof p.ref !== "string" || !HEX40.test(p.before) || !HEX40.test(p.after)) {
      return new Response("bad payload", { status: 400 });
    }
    const push = { repo: repo.toLowerCase(), ref: p.ref, before: p.before, after: p.after, forced: p.forced === true };
    if (orgMode(env)) Object.assign(push, orgPushFields(p, env));
    else if (webTip(p)) push.webflow = true;
    await hub.receivePush(delivery, push, now);
    return new Response(null, { status: 202 });
  }
  // a suspended app stops every delivery: as bad as an uninstall
  if (event === "installation" && (p.action === "deleted" || p.action === "suspend")) {
    await hub.receiveDisarmed(delivery, String(p.installation?.account?.login ?? "").toLowerCase(), now);
    return new Response(null, { status: 202 });
  }
  if (event === "installation_repositories" && p.action === "removed") {
    const names = (p.repositories_removed ?? []).map((r) => String(r?.full_name ?? "").toLowerCase()).filter(Boolean);
    const repo = names.length ? names.join(",") : String(p.installation?.account?.login ?? "").toLowerCase();
    await hub.receiveDisarmed(delivery, repo, now);
    return new Response(null, { status: 202 });
  }
  return new Response(null, { status: 204 });
}

// X-Gitzilla-Auth: base64(JSON {"ts":<unix s>}) "." base64(armored SSHSIG over those exact JSON bytes)
async function queueAuthorized(request, env) {
  const parts = (request.headers.get("X-Gitzilla-Auth") || "").split(".");
  if (parts.length !== 2) return false;
  const raw = b64decode(parts[0]);
  const sigBytes = b64decode(parts[1]);
  if (!raw || !sigBytes) return false;
  let ts;
  try {
    ts = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)).ts;
  } catch { return false; }
  if (!Number.isInteger(ts) || Math.abs(ts * 1000 - Date.now()) > QUEUE_SKEW_MS) return false;
  const sig = new TextDecoder().decode(sigBytes);
  return (await verifyAny(sig, raw, "gitzilla-queue", controlKeys(env))) !== null;
}

async function handleQueue(request, env) {
  if (!(await queueAuthorized(request, env))) return new Response("unauthorized", { status: 401 });
  const raw = new URL(request.url).searchParams.get("after") ?? "0";
  if (!/^\d{1,15}$/.test(raw)) return new Response("bad after", { status: 400 });
  return json(await getHub(env).events(Number(raw)));
}

// ---- org mode (MODE = "org"): member enrollment and admin commands. Both 404 in personal mode.
const ORG_SKEW_MS = 300_000;

// Declared Content-Length over the cap: refuse before reading anything.
const declaredTooLarge = (request) => {
  const cl = request.headers.get("Content-Length");
  return cl !== null && !(/^\d{1,15}$/.test(cl) && Number(cl) <= MAX_BODY);
};

// The body as bytes, reading at most max bytes (stops and returns null past that, whatever Content-Length said).
async function readCapped(request, max) {
  if (!request.body) return new Uint8Array(0);
  const reader = request.body.getReader();
  const chunks = [];
  let n = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    n += value.byteLength;
    if (n > max) {
      try { await reader.cancel(); } catch { /* ignore */ }
      return null;
    }
    chunks.push(value);
  }
  const out = new Uint8Array(n);
  let o = 0;
  for (const c of chunks) { out.set(c, o); o += c.byteLength; }
  return out;
}

// Shared envelope parsing for /enroll and /admin: {payload: base64(JSON), sig: armored SSHSIG}.
// The MAX_BODY cap is on bytes, checked on Content-Length first and again while reading.
async function readSigned(request) {
  if (declaredTooLarge(request)) return { error: json({ error: "too large" }, 400) };
  const bytes = await readCapped(request, MAX_BODY);
  if (!bytes) return { error: json({ error: "too large" }, 400) };
  const text = new TextDecoder().decode(bytes);
  let body;
  try { body = JSON.parse(text); } catch { return { error: json({ error: "bad json" }, 400) }; }
  if (!body || typeof body.payload !== "string" || typeof body.sig !== "string") {
    return { error: json({ error: "bad body" }, 400) };
  }
  const raw = b64decode(body.payload);
  if (!raw) return { error: json({ error: "bad base64" }, 400) };
  let parsed;
  try { parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(raw)); } catch { parsed = undefined; }
  return { raw, sig: body.sig, parsed };
}

// POST /enroll: a member asks to join. The payload is signed by the key being enrolled (proof of possession).
// Nothing becomes trusted here: the key waits in pending until an admin approves it. Rejections send no alert.
async function handleEnroll(request, env) {
  if (declaredTooLarge(request)) return json({ error: "too large" }, 400);
  const hub = getHub(env);
  // global then per-client budget, before reading the body or any crypto, so junk requests use it up too
  if (!(await hub.enrollRateOk(ipBucket(request.headers.get("CF-Connecting-IP")), Date.now()))) {
    return json({ error: "rate limited" }, 429);
  }
  const r = await readSigned(request);
  if (r.error) return r.error;
  const e = cleanEnroll(r.parsed);
  if (!e) return json({ error: "bad payload" }, 400);
  if (!(await verifySshSig(r.sig, r.raw, "gitzilla-enroll", e.pubkey))) return json({ error: "bad signature" }, 401);
  const now = Date.now();
  if (Math.abs(e.ts * 1000 - now) > ORG_SKEW_MS) return json({ error: "ts out of range" }, 401);
  const fp = await fingerprint(e.pubkey);
  const res = await hub.enroll(e.login, e.pubkey, fp, e.nonce, e.ts, now);
  if (res === "replay") return json({ error: "replayed" }, 401);
  if (res === "member") return json({ error: "already a member" }, 409);
  if (res === "full") return json({ error: "too many pending enrollments" }, 429);
  if (res === "new") {
    try { await notifyEnrollment({ login: e.login, fp }, env); } catch (err) { console.error("enroll notify failed", err); }
  }
  return json({ ok: true, fingerprint: fp }, 202);
}

// POST /admin: {cmd, args, ts, nonce} signed by one of ADMIN_PUBKEYS in namespace gitzilla-admin.
async function handleAdmin(request, env) {
  const r = await readSigned(request);
  if (r.error) return r.error;
  const key = await verifyAny(r.sig, r.raw, "gitzilla-admin", parseAdminKeys(env.ADMIN_PUBKEYS));
  if (!key) return json({ error: "bad signature" }, 401);
  const a = cleanAdmin(r.parsed);
  if (a.error === "bad payload") return json({ error: a.error }, 400);
  const now = Date.now();
  if (Math.abs(a.ts * 1000 - now) > ORG_SKEW_MS) return json({ error: "ts out of range" }, 401);
  const hub = getHub(env);
  if (!(await hub.useNonce(a.nonce, a.ts, now))) return json({ error: "replayed" }, 401);
  if (a.error) return json({ error: a.error }, 400);
  const out = await hub.admin(a.cmd, a.args, await fingerprint(key), now);
  return json(out.body, out.status);
}

// GET /health: {ok:true} in personal mode (unchanged). Org mode adds the mode and the org login (lowercased; null
// when ORG is unset or not a valid login), which `install.sh --join-org` reads to know which repos the Worker covers.
function health(env) {
  return orgMode(env) ? { ok: true, mode: "org", org: cleanLogin(env.ORG) } : { ok: true };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/note" && request.method === "POST") return handleNote(request, env);
    if (url.pathname === "/report" && request.method === "POST") return handleReport(request, env);
    if (url.pathname === "/alert" && request.method === "POST") return handleAlert(request, env);
    if (url.pathname === "/webhook" && request.method === "POST") return handleWebhook(request, env);
    if (url.pathname === "/queue" && request.method === "GET") return handleQueue(request, env);
    if (orgMode(env) && url.pathname === "/enroll" && request.method === "POST") return handleEnroll(request, env);
    if (orgMode(env) && url.pathname === "/admin" && request.method === "POST") return handleAdmin(request, env);
    if (url.pathname === "/health" && request.method === "GET") return json(health(env));
    return new Response("not found", { status: 404 });
  },
};
