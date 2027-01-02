"use strict";
// Стенд нагрузки: сеть из V точек, в каждой S сотрудников со своим телефоном.
// Настоящий server.js на временных базах (вход, правила, лимит устройств,
// запись на диск), онлайн-касса каждой точки — учебная: помнит чеки по номеру,
// как настоящая, и иногда «теряет» ответ. Порядок запуска — chain_load.sh.
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const { monitorEventLoopDelay } = require("perf_hooks");

const PORT = Number(process.env.STAND_PORT) || 8141;
const V = Number(process.env.VENUES) || 7, S = Number(process.env.STAFF) || 20;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "chain-load-"));
const PII = PORT + 2;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  SUPPORT_DB_FILE: path.join(dir, "support-db.json"), PARTNERS_DB_FILE: path.join(dir, "partners-db.json"), BACKUP_DIR: path.join(dir, "backups"), REJECTED_DIR: path.join(dir, "rejected"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "brand"), DATA_AUTO_MIGRATE: "0",
  GITHUB_PAT: "", ZAL_OCR: "0", PII_GATEWAY_URL: `http://127.0.0.1:${PII}/`, TELEGRAM_SECRET_KEY: "k".repeat(40),
});
http.createServer((req, res) => {
  req.resume();
  req.on("end", () => { res.writeHead(200, { "Content-Type": "application/json" }); res.end(JSON.stringify({ ok: true, items: {}, results: [], guests: [] })); });
}).listen(PII, "127.0.0.1");

// Время ответа сервера по адресам — снаружи обработчика, как видит касса.
const took = {}, codes = {};
const create = http.createServer;
http.createServer = (...a) => {
  const h = a[a.length - 1];
  if (typeof h === "function") {
    a[a.length - 1] = (req, res) => {
      const at = performance.now(), p = req.url.split("?")[0];
      if (!/listen/.test(p)) {
        res.on("finish", () => {
          (took[p] = took[p] || []).push(performance.now() - at);
          if (res.statusCode >= 400) codes[`${p} ${res.statusCode}`] = (codes[`${p} ${res.statusCode}`] || 0) + 1;
        });
      }
      return h(req, res);
    };
  }
  return create(...a);
};
const server = require("../saas-gateway/server.js");
http.createServer = create;
const admin = require("../saas-gateway/node_modules/firebase-admin");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const loop = monitorEventLoopDelay({ resolution: 5 });
const pct = (a, q) => { const s = [...a].sort((x, y) => x - y); return s.length ? Math.round(s[Math.min(s.length - 1, Math.floor(s.length * q))] * 10) / 10 : 0; };

const STAFF = (i) => (i === 0 ? "admin" : i <= S / 2 ? "waiter" : i <= S / 2 + 3 ? "bar" : i <= S / 2 + 6 ? "hookah" : "kitchen");
const venue = (v) => `load${v}`;
async function seed() {
  const set = (p, d) => store.doc(p).set(d);
  await set("plans/load", { name: "Сеть Про", type: "chain", maxDevices: S, priceRub: 4990, additionalPriceRub: 2190 });
  await set("chains/loadnet", { name: "Сеть", slug: "load-net", status: "active", ownerUserId: "own", planId: "load" });
  await set("subscriptions/loadnet", { status: "active", planId: "load", currentPeriodEnd: T(Date.now() + 30 * 86400000) });
  for (let v = 0; v < V; v++) {
    const t = venue(v), at = `tenants/${t}`;
    await set(at, { name: `Точка ${v + 1}`, slug: `load-${v}`, status: "active", chainId: "loadnet", ownerUserId: "own", planId: "load", timezone: "Europe/Moscow" });
    await set(`${at}/public/features`, { maxDevices: S });
    await set(`${at}/settings/deviceInvite`, { code: `LOAD000${v}` });
    // Номера сотрудников, столов и блюд в точках одинаковые: перепутали бы
    // точку — суммы сразу разошлись бы.
    for (let i = 0; i < S; i++) {
      const r = STAFF(i);
      await set(`${at}/employees/e${i}`, {
        name: `Сотрудник ${i}`, role: r === "admin" ? "admin" : "employee", position: r, hourlyRateEnabled: r !== "kitchen", hourlyRate: 200 + 10 * v,
        shiftRateEnabled: r === "kitchen", shiftRate: 3000, overtimeEnabled: true, overtimeThresholdHours: 8, overtimeMultiplier: 1.5, overtimeHourRate: r === "kitchen" ? 300 : 0,
        salesPercentEnabled: r !== "kitchen" && r !== "admin", salesPercentRate: r === "waiter" ? 5 : 0, hookahPercentRate: r === "hookah" ? 10 : 0, barPercentRate: r === "bar" ? 7 : 0,
      });
    }
    for (const [id, kind] of [["k", "kitchen"], ["b", "bar"], ["h", "hookah"]]) await set(`${at}/menuCategories/${id}`, { name: id, order: 0, kind });
    for (let n = 0; n < 12; n++) {
      const c = n < 6 ? "k" : n < 10 ? "b" : "h";
      await set(`${at}/inventoryItems/i${n}`, { name: `Продукт ${n}`, unit: n < 6 ? "g" : "ml", quantity: 1e6, costPrice: 300 + n, active: true });
      await set(`${at}/menuItems/m${n}`, {
        name: `${c === "h" ? "Кальян" : "Блюдо"} ${n}`, categoryId: c, kind: c === "k" ? "kitchen" : c === "b" ? "bar" : "hookah", price: 190 + 37 * n + 0.5 * (n % 2), available: true,
        components: [{ inventoryItemId: `i${n}`, weight: 10 + n, weightUnit: n < 6 ? "g" : "ml" }, ...(n ? [{ inventoryItemId: "i0", weight: 3, weightUnit: "g" }] : [])],
      });
    }
    for (let n = 0; n < 30; n++) await set(`${at}/tables/t${n}`, { name: `Стол ${n + 1}`, x: 0.1, y: 0.1, zone: "Зал", status: "free", maxOpenSessions: 2, activeSessionIds: [] });
  }
}

// ---------------------------------------------------------------- касса 54-ФЗ
const kassa = {}, asked = {};
const deep = (v) => (v && typeof v.toMillis === "function" ? { ms: v.toMillis() } : Array.isArray(v) ? v.map(deep) : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, deep(x)])) : v);
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", async () => {
    const u = new URL(req.url, "http://x"), b = raw ? JSON.parse(raw) : {};
    const send = (o) => { res.writeHead(200, { "Content-Type": "application/json" }); res.end(JSON.stringify(o)); };
    if (u.pathname === "/info") return send({ ready: true, V, S });
    if (u.pathname === "/receipt") {
      const box = (kassa[b.t] = kassa[b.t] || {});
      asked[b.t] = (asked[b.t] || 0) + 1;
      await new Promise((r) => setTimeout(r, 120 + Math.random() * 280));
      if (!box[b.r.receiptId]) box[b.r.receiptId] = b.r;
      // Чек пробит, а ответ до кассира не дошёл.
      if (asked[b.t] % 11 === 0) return req.socket.destroy();
      return send({ fd: Object.keys(box).length });
    }
    // Смены «начались» раньше: часы у всех разные.
    if (u.pathname === "/age") {
      for (const d of (await store.collection(`tenants/${b.t}/staffShifts`).get()).docs) {
        const i = Number(String(d.data().employeeId).slice(1));
        await d.ref.update({ startedAt: T(d.data().startedAt.toMillis() - (6 + (i % 7)) * 3600000) });
      }
      return send({});
    }
    if (u.pathname === "/mark") { loop.reset(); loop.enable(); for (const k of Object.keys(took)) took[k] = []; this0 = process.cpuUsage(); t0 = Date.now(); return send({}); }
    if (u.pathname === "/stats") {
      const c = process.cpuUsage(this0), s = (Date.now() - t0) / 1000;
      const http_ = Object.fromEntries(Object.entries(took).filter(([, a]) => a.length).map(([k, a]) => [k, { n: a.length, p50: pct(a, 0.5), p95: pct(a, 0.95), p99: pct(a, 0.99), max: pct(a, 1) }]));
      return send({ seconds: Math.round(s), cpuPct: Math.round((c.user + c.system) / 1e4 / s), rssMb: Math.round(process.memoryUsage().rss / 1048576), loopMs: { p50: loop.percentile(50) / 1e6, p99: loop.percentile(99) / 1e6, max: loop.max / 1e6 }, http: http_, errors: codes, rejected: fs.existsSync(path.join(dir, "rejected")) ? fs.readdirSync(path.join(dir, "rejected")).length : 0 });
    }
    if (u.pathname === "/dump") {
      const at = `tenants/${u.searchParams.get("t")}`, out = { receipts: Object.values(kassa[u.searchParams.get("t")] || {}) };
      for (const c of ["sessions", "staffShifts", "shifts", "inventoryItems", "inventoryMovements", "tables", "auditLog", "devices"]) out[c] = (await store.collection(`${at}/${c}`).get()).docs.map((d) => ({ id: d.id, ...deep(d.data()) }));
      return send(out);
    }
    res.statusCode = 404; res.end();
  });
}).listen(PORT + 1, "127.0.0.1");
let this0 = process.cpuUsage(), t0 = Date.now();
seed().then(() => console.log("ГОТОВ", PORT), (e) => { console.error(e); process.exit(1); });
