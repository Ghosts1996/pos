"use strict";
/**
 * Стенд кабинета для проверок в браузере: настоящий console.js и настоящий
 * server.js на временных базах, справочник ПДн — заглушка.
 *   const st = require("./e2e-cabinet-stand"); const page = await st.open(await st.venue("a", "Кафе"));
 */
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const { chromium } = require("playwright");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "e2e-export-"));
const PORT = Number(process.env.STAND_PORT) || 8181;
const WEB = PORT + 1;
const PII = PORT + 2;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  SUPPORT_DB_FILE: path.join(dir, "support-db.json"), PARTNERS_DB_FILE: path.join(dir, "partners-db.json"), BACKUP_DIR: path.join(dir, "backups"), REJECTED_DIR: path.join(dir, "rejected"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "brand"), DATA_AUTO_MIGRATE: "0",
  GITHUB_PAT: "", ZAL_OCR: "0", PII_GATEWAY_URL: `http://127.0.0.1:${PII}/`, TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
});
const say = console.log.bind(console);
const serverLog = [];
for (const k of ["log", "warn", "error"]) console[k] = (...a) => serverLog.push(a.map(String).join(" ").slice(0, 400));
const shots = (() => { const i = process.argv.indexOf("--shots"); return i > 0 ? process.argv[i + 1] : ""; })();
if (shots) fs.mkdirSync(shots, { recursive: true });

// Справочник ПДн — заглушка: помнит имена сотрудников, которые ей записали.
const names = new Map();
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", () => {
    let b = {};
    try { b = JSON.parse(raw || "{}"); } catch (_) { /* пусто */ }
    if (b.kind === "pii_put") for (const x of b.items || []) names.set(`${b.tenantId}/${x.k}/${x.id}`, x.fields);
    const items = {};
    if (b.kind === "pii_get") for (const id of b.ids || []) { const f = names.get(`${b.tenantId}/${b.k}/${id}`); if (f) items[id] = f; }
    res.writeHead(200, { "Content-Type": "application/json", "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "*" });
    res.end(JSON.stringify({ ok: true, items, results: [], guests: [] }));
  });
}).listen(PII, "127.0.0.1");

const server = require("./server.js");
const store = server.localDataStore();
const admin = require("firebase-admin");
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const ref = (p) => store.doc(p);
const rows = async (p) => (await store.collection(p).get()).docs.map((d) => ({ id: d.id, ...d.data() }));

const web = path.join(__dirname, "..", "saas", "console");
const TYPES = { ".js": "text/javascript", ".css": "text/css", ".html": "text/html; charset=utf-8", ".svg": "image/svg+xml", ".json": "application/json", ".woff2": "font/woff2" };
http.createServer((req, res) => {
  const p = decodeURIComponent(req.url.split("?")[0]);
  const f = path.join(web, p === "/" ? "index.html" : p);
  if (!f.startsWith(web) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.statusCode = 404; return res.end(); }
  let b = fs.readFileSync(f);
  if (p === "/console.js") b = Buffer.from(String(b).replace("'https://pii.zalpos.ru/saas'", `'http://127.0.0.1:${PORT}'`).replace("'https://pii.zalpos.ru/'", `'http://127.0.0.1:${PII}/'`));
  res.setHeader("Content-Type", TYPES[path.extname(f)] || "application/octet-stream");
  return res.end(b);
}).listen(WEB, "127.0.0.1");


const PASS = crypto.randomBytes(9).toString("hex");
async function user(email) {
  return { email, uid: (await server.ownAuth().adminAuth().createUser({ email, password: PASS, emailVerified: true })).uid };
}
async function venue(id, name, more = {}) {
  const u = await user(`${id.toLowerCase()}@test.ru`);
  await ref(`tenants/${id}`).set({ name, slug: id.toLowerCase(), status: "active", ownerUserId: u.uid, planId: "pro", timezone: "Europe/Moscow", ...more });
  await ref(`tenantMembers/${id}_${u.uid}`).set({ tenantId: id, userId: u.uid, role: "owner", status: "active", email: u.email });
  await ref(`subscriptions/${id}`).set({ tenantId: id, status: "active", planId: "pro", currentPeriodEnd: T(Date.now() + 30 * 86400e3) });
  return { id, ...u };
}

let browser = null;
const errors = [];
/** Вошедший кабинет; tab — раздел. Ошибки страницы — в errors. */
async function open(who, { width = 1280, height = 900, hash = "", tab = "" } = {}) {
  browser = browser || await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width, height }, bypassCSP: true, hasTouch: width < 700, acceptDownloads: true });
  const page = await ctx.newPage();
  page.setDefaultTimeout(12000);
  page.on("pageerror", (e) => errors.push(`${who.email} ${String(e).slice(0, 300)}`));
  page.on("console", (m) => { if (m.type() === "error" && !/Failed to load resource/.test(m.text())) errors.push(`${who.email} ${m.text().slice(0, 300)}`); });
  await page.addInitScript(([u, t]) => {
    try { localStorage.setItem(`zalpos-tour:${u}`, "1"); if (t) sessionStorage.setItem("zalpos-tab", t); } catch (_) { /* нет памяти */ }
  }, [who.uid, tab]);
  await page.goto(`http://127.0.0.1:${WEB}/#/login`);
  await page.fill("#f-email", who.email);
  await page.fill("#f-pass", PASS);
  await page.click("#f-submit");
  await page.waitForFunction(() => !location.hash.includes("login") && !document.getElementById("f-pass"));
  if (hash) await page.evaluate((h) => { location.hash = h; }, hash);
  return page;
}
const close = async () => { if (browser) await browser.close(); };

module.exports = { server, store, admin, T, ref, rows, venue, user, open, close, errors, serverLog, say, shots, PORT, WEB, PASS };
