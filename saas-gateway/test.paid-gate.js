"use strict";
// «Без подписки — нельзя»: платные адреса сервера, ключи киоска/API и бот
// заведения не работают, пока заведение (или его сеть) не оплачено. Оплата,
// вход, выгрузка своих данных и кабинет оплаты — работают.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "paidgate-"));
Object.assign(process.env, {
  PORT: "8093", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
});
if (!process.env.TELEGRAM_SECRET_KEY) process.env.TELEGRAM_SECRET_KEY = "k".repeat(40);
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const store = server.localDataStore();
const set = (p, d) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).set(d);
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

function request(method, p, { token, body, headers = {} } = {}) {
  return new Promise((resolve, reject) => {
    const data = body !== undefined ? JSON.stringify(body) : undefined;
    const h = { "Content-Type": "application/json", ...headers };
    if (token) h.Authorization = `Bearer ${token}`;
    const req = http.request({ hostname: "127.0.0.1", port: 8093, path: p, method, headers: h }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => {
        let json = null;
        try { json = JSON.parse(raw); } catch (_) {}
        resolve({ status: res.statusCode, json, raw });
      });
    });
    req.on("error", reject);
    if (data) req.write(data);
    req.end();
  });
}

const kioskKey = (t) => `kiosk${t}`.padEnd(24, "q").slice(0, 24);

async function main() {
  await new Promise((r) => setTimeout(r, 300));
  const owner = (await request("POST", "/auth/signup", { body: { email: "paid-owner@test.ru", password: "pass-" + "1".repeat(8) } })).json;
  assert.ok(owner && owner.idToken, "владелец вошёл");
  const now = Date.now();
  for (const [t, status, chain] of [["paid", "active", ""], ["unpaid", "past_due", ""], ["inChain", "active", "chUnpaid"]]) {
    await set(`tenants/${t}`, { name: t, slug: t, status, ownerUserId: owner.uid, planId: "pro", timezone: "Europe/Moscow", ...(chain ? { chainId: chain } : {}) });
    await set(`tenantMembers/${t}_${owner.uid}`, { tenantId: t, userId: owner.uid, role: "owner", status: "active" });
    await set(`subscriptions/${t}`, { status, currentPeriodEnd: T(now + (status === "active" ? 30 : -3) * 86400000), planId: "pro" });
    await set(`tenants/${t}/meta/venueProfile`, { deliveryEnabled: true });
    await set(`tenants/${t}/settings/kiosk`, { key: kioskKey(t) });
    await set(`kioskKeys/${kioskKey(t)}`, { tenantId: t });
  }
  await set("chains/chUnpaid", { name: "Сеть", status: "past_due", ownerUserId: owner.uid, planId: "chain" });

  let n = 0;
  const ok = (name, cond, extra) => { assert.ok(cond, `${name}${extra ? ` — ${extra}` : ""}`); n++; };
  const call = (p, body) => request("POST", p, { token: owner.idToken, body });

  // 1. Платные адреса кабинета: оплаченное — работает, неоплаченное и точка неоплаченной сети — 402.
  for (const [p, body] of [["/taxes", { action: "get" }], ["/finance", { action: "summary" }], ["/kioskLink", { action: "get" }], ["/advisor", { action: "list" }]]) {
    const a = await call(p, { tenantId: "paid", ...body });
    ok(`${p} у оплаченного`, a.status !== 402, `${a.status}`);
    for (const t of ["unpaid", "inChain"]) {
      const r = await call(p, { tenantId: t, ...body });
      ok(`${p} у ${t} — 402`, r.status === 402 && r.json && r.json.code === "SUBSCRIPTION_BLOCKED", `${r.status} ${r.raw.slice(0, 160)}`);
    }
  }
  // 2. Оплата, вход и выгрузка своих данных неоплатой не закрываются.
  for (const p of ["/createSubscriptionCheckout", "/auth/login", "/auth/refresh", "/db/get", "/db/commit", "/planSwitchQuote", "/changePlan", "/supportCabinetMessages"]) {
    ok(`${p} не закрыт неоплатой`, !server.PAID_ROUTES.has(p));
  }
  // 3. Пустое тело — не падение.
  const junk = await request("POST", "/taxes", { token: owner.idToken });
  ok("пустое тело — не 500", junk.status < 500, `${junk.status}`);
  // 4. Ключ киоска неоплаченного заведения и точки неоплаченной сети не работает.
  const kp = await request("GET", "/kiosk/menu", { headers: { "X-Kiosk-Key": kioskKey("paid") } });
  ok("киоск оплаченного", kp.status === 200, `${kp.status} ${kp.raw.slice(0, 160)}`);
  for (const t of ["unpaid", "inChain"]) {
    const r = await request("GET", "/kiosk/menu", { headers: { "X-Kiosk-Key": kioskKey(t) } });
    ok(`киоск ${t} закрыт`, r.status !== 200, `${r.status}`);
  }
  ok("сеть не оплачена — точка тоже", (await server.venueOperational("t", "inChain")) === false);
  ok("оплаченное — открыто", (await server.venueOperational("t", "paid")) === true);
  // 5. Приложение курьера неоплаченного заведения не работает, оплаченного — работает.
  const crypto = require("crypto");
  const tok = (t) => `tok_${t}_`.padEnd(32, "z");
  for (const t of ["paid", "unpaid", "inChain"]) {
    await set(`couriers/cr_${t}`, { root: `t_${t}`, points: [t], name: "Курьер", enabled: true,
      tokenHash: crypto.createHash("sha256").update(tok(t)).digest("hex"), tokenAt: T(now), lastSeenAt: T(now) });
  }
  const cp = await request("POST", "/courier/api/state", { headers: { Authorization: `Bearer ${tok("paid")}` }, body: {} });
  ok("курьер оплаченного", cp.status !== 402, `${cp.status}`);
  for (const t of ["unpaid", "inChain"]) {
    const r = await request("POST", "/courier/api/state", { headers: { Authorization: `Bearer ${tok(t)}` }, body: {} });
    ok(`курьер ${t} — 402`, r.status === 402, `${r.status} ${r.raw.slice(0, 120)}`);
    const out = await request("POST", "/courier/api/logout", { headers: { Authorization: `Bearer ${tok(t)}` }, body: {} });
    ok(`курьер ${t} может выйти`, out.status !== 402, `${out.status}`);
  }
  // 5. Пробный период — один на аккаунт.
  ok("свой пробный идёт — новый пробный можно", (await server.trialAlreadyUsed(owner.uid)) === false);
  await set("tenants/oldTrial", { name: "Старое", status: "past_due", ownerUserId: "u-abuser" });
  await set("subscriptions/oldTrial", { status: "past_due", trialEndsAt: T(now - 86400000), provider: null, currentPeriodEnd: null });
  ok("пробный кончился без оплаты — второго нет", (await server.trialAlreadyUsed("u-abuser")) === true);
  await set("tenants/paidOld", { name: "Платил", status: "past_due", ownerUserId: "u-payer", testPayment: false });
  await set("subscriptions/paidOld", { status: "past_due", trialEndsAt: T(now - 90 * 86400000), provider: "robokassa", currentPeriodEnd: T(now - 86400000) });
  ok("платил раньше — не считается злоупотреблением", (await server.trialAlreadyUsed("u-payer")) === false);
  await set("tenants/demoOld", { name: "Демо", status: "past_due", ownerUserId: "u-demo", demo: true });
  await set("subscriptions/demoOld", { status: "past_due", trialEndsAt: T(now - 86400000) });
  ok("демо не считается", (await server.trialAlreadyUsed("u-demo")) === false);
  console.log(`paid-gate: ${n} проверок пройдено`);
}

main().then(() => process.exit(0), (e) => { console.error(e); process.exit(1); });
