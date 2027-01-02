"use strict";
// Каждый из шаблонов подключений — на деле: поля заполнены, коннектор
// создаётся, каждое его событие доходит один раз с верной подписью и ключом,
// приём не задваивается, чужое не проходит. И сквозные правила: имён и
// телефонов гостей нет ни в одном событии; запоздавшие чеки исправляют итоги
// дня; система лежала — очередь дошла, владелец видел, сколько ждёт.
const assert = require("assert/strict");
const http = require("http");
const crypto = require("crypto");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createConnectors, EXTRA_EVENTS, KINDS } = require("./connectors");
const { createWebhooks, sign, EVENTS } = require("./webhooks");
const { CATALOG, CATEGORIES, COUNTS } = require("./connectors-catalog");

const store = createLocalDb({ admin });
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(fn, ms = 5000) { const end = Date.now() + ms; while (Date.now() < end) { const v = await fn(); if (v) return v; await wait(10); } return null; }
let clock = null; // null — настоящие часы
const now = () => clock ?? Date.now();
const got = [];
let answer = () => 200;
const srv = http.createServer((req, res) => {
  let b = "";
  req.on("data", (c) => (b += c));
  req.on("end", () => { got.push({ url: req.url, headers: req.headers, body: b, json: JSON.parse(b) }); res.writeHead(answer(req)); res.end(); });
});
const sums = { "2026-12-04": 1000 };
const entries = new Set();
const base = {
  db: () => store, admin, now, HttpError, verifyAuth: async (r) => ({ uid: r.uid }), parseJsonBody: async (r) => r.body || {},
  readBody: async (r) => r.raw || "", sendJson: (res, code, o) => { res.code = code; res.body = o; },
  requireTenantRole: async (tid, uid) => { if (uid !== `own_${tid}`) throw new HttpError(403, "Недостаточно прав"); },
  allowHttp: true, allowPrivate: true, retryMs: [20, 30],
};
let con;
const hooks = createWebhooks({ ...base, secretKey: () => "k", encrypt: (k, v) => v, decrypt: (k, v) => v, onEvent: (t, e) => con.queue(t, e), extraTenants: () => con.extraTenants() });
con = createConnectors({
  ...base, encrypt: (v) => `e${v}`, decrypt: (v) => v.slice(1), webhooks: hooks, publicBase: "https://gw.test",
  ledger: {
    addExternal: async (t, j, { connectorId, extId }) => { const k = `${connectorId}|${extId}`; const created = !entries.has(k); entries.add(k); return { id: k, created }; },
    report: async () => ({ pnl: { revenue: sums["2026-12-04"] }, balance: {}, cashflow: {}, trial: { rows: [] } }), invalidate() {},
  },
  dailySummary: async (t, d) => ({ revenue: sums[d] || 0, checks: 1 }),
});
const call = async (tid, body, uid = `own_${tid}`) => { const res = {}; try { await con.handle({ uid, body: { tenantId: tid, ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; } return res; };
const inbound = async (url, body, headers = {}) => {
  const raw = JSON.stringify(body);
  const res = {};
  await con.handleInbound({ method: "POST", url, raw, headers: { "content-type": "application/json", ...headers } }, res, url.split("/connect/")[1]);
  return res;
};
const at = (p) => `http://127.0.0.1:${srv.address().port}${p}`;
const tenant = (t) => store.collection("tenants").doc(t);
const size = async (t, c) => (await tenant(t).collection(c).get()).size;

async function everyPreset() {
  const ALL = { ...EVENTS, ...EXTRA_EVENTS };
  assert.equal(new Set(CATALOG.map((p) => p.name)).size, CATALOG.length, "названия без повторов");
  assert.equal(Object.entries(COUNTS).filter(([k]) => k !== "total").reduce((s, [, n]) => s + n, 0), COUNTS.total);
  let events = 0;
  let pulls = 0;
  await Promise.all(CATALOG.map(async (p, n) => {
    const t = `p${n}`;
    for (const k of ["id", "name", "cat", "catName", "mode", "auth", "tip"]) assert.ok(typeof p[k] === "string" && p[k].trim(), `${p.id}: пусто поле ${k}`);
    assert.ok(/^[a-z0-9-]+$/.test(p.id) && CATEGORIES[p.cat] && p.tip.length > 60 && !p.tip.includes("undefined"), p.id);
    assert.ok(["bearer", "header", "basic", "none", "sign"].includes(p.auth) && ["in", "out", "both", "api"].includes(p.mode), p.id);
    for (const e of p.events) assert.ok(ALL[e], `${p.id}: нет события ${e}`);
    for (const k of p.accepts) assert.ok(KINDS.includes(k), `${p.id}: ${k}`);
    assert.equal(new Set(p.events).size, p.events.length, `${p.id}: событие дважды`);
    if (p.mode === "api") {
      assert.equal(p.events.length + p.accepts.length, 0, p.id);
      const r = await call(t, { action: "create", preset: p.id });
      assert.ok(r.code === 400 && /Открытый API/.test(r.body.error), `${p.id}: говорит, где взять ключ`);
      pulls++;
      return;
    }
    if (p.mode !== "in") assert.ok(p.events.length, `${p.id}: нечего отправлять`);
    if (p.mode !== "out") assert.ok(p.accepts.length, `${p.id}: нечего принимать`);
    if (p.mode === "out") assert.match((await call(t, { action: "create", preset: p.id })).body.error, /адрес/, "без адреса — понятная ошибка");
    const config = p.mode === "in" ? {} : { url: at(`/${t}`), credential: "KEY-7777", header: p.auth === "header" ? "X-Api-Key" : "" };
    const r = await call(t, { action: "create", preset: p.id, config });
    assert.equal(r.code, 200, `${p.id}: ${JSON.stringify(r.body)}`);
    const row = r.body.connectors[0];
    assert.equal((await call(t, { action: "list" }, "own_other")).code, 403);
    await until(() => con._conns.has(row.id));
    if (p.mode !== "in") {
      const sent = p.events.map((type, i) => ({ id: `evt_${t}_${i}`, type, createdAt: new Date().toISOString(), venueId: t, data: { id: `d${i}`, table: "Номер 7" } }));
      for (const e of sent) { con.onEvent(t, e); con.onEvent(t, e); } // то же событие дважды — уходит раз
      const mine = () => got.filter((g) => g.url === `/${t}`);
      assert.ok(await until(() => mine().length >= sent.length), `${p.id}: дошло ${mine().length} из ${sent.length}`);
      await wait(20);
      assert.deepEqual(mine().map((g) => g.headers["x-zalpos-delivery"]), sent.map((e) => e.id), `${p.id}: все, по разу и по порядку`);
      for (const g of mine()) {
        const [, ts, v1] = /^t=(\d+),v1=([a-f0-9]{64})$/.exec(g.headers["x-zalpos-signature"]);
        assert.equal(v1, crypto.createHmac("sha256", r.body.signingSecret).update(`${ts}.${g.body}`).digest("hex"), `${p.id}: подпись`);
        if (p.auth === "bearer") assert.equal(g.headers.authorization, "Bearer KEY-7777");
        if (p.auth === "basic") assert.equal(g.headers.authorization, `Basic ${Buffer.from("KEY-7777").toString("base64")}`);
        if (p.auth === "header") assert.equal(g.headers["x-api-key"], "KEY-7777");
        if (p.auth === "none" || p.auth === "sign") assert.ok(!g.headers.authorization && !g.body.includes("KEY-7777"));
      }
      events += sent.length;
      const test = await call(t, { action: "test", id: row.id });
      assert.equal(test.body.ok, true, `${p.id}: «Проверить»`);
    }
    if (p.mode !== "out") {
      const { url, secret } = r.body.inbound;
      const samples = {
        skud: { code: "777", dir: "in", at: Math.floor(Date.now() / 1000) }, pms: { room: "5", event: "checkin", at: new Date().toISOString() },
        expense: { id: "x1", date: "2026-12-01", amount: 10, category: "Аренда" }, entry: { id: "e1", date: "2026-12-01", debit: "60", credit: "51", amount: 5 },
      };
      const where = { skud: "accessEvents", pms: "pmsRooms", expense: "finExpenses" };
      for (const kind of p.accepts) {
        const body = { type: kind, ...samples[kind] };
        const raw = JSON.stringify(body);
        const ok = { "x-zalpos-signature": sign(secret, raw) };
        assert.equal((await inbound(url, body, { "x-zalpos-signature": sign("csec_чужой", raw) })).code, 401, `${p.id}: чужая подпись`);
        await Promise.all([inbound(url, body, ok), inbound(url, body, ok), inbound(url, body, ok)]);
        assert.ok((await inbound(url, body, ok)).code < 300, `${p.id}: ${kind}`);
        if (where[kind]) assert.equal(await size(t, where[kind]), 1, `${p.id}: повтор ${kind} не задвоил`);
      }
    }
  }));
  console.log(`шаблоны: ${CATALOG.length} проверено (${pulls} читают открытый API сами), событий доставлено ${events}`);
}

/** Повторы и опоздания от СКУД и отеля. */
async function inboundTwins() {
  let r = await call("i1", { action: "create", preset: "perco" });
  await until(() => con._conns.size && [...con._conns.values()].some((c) => c.tenantId === "i1"));
  const skud = r.body.inbound.url;
  clock = Date.now();
  await inbound(skud, { card: "1", dir: "in", id: "дверь-1" });
  clock += 3000;
  await inbound(skud, { card: "1", dir: "in", id: "дверь-1" }); // контроллер не дождался ответа
  assert.equal(await size("i1", "accessEvents"), 1);
  clock += 60000;
  await inbound(skud, { card: "1", dir: "in", id: "дверь-1" }); // вышел и вошёл снова
  assert.equal(await size("i1", "accessEvents"), 2);
  await inbound(skud, { card: "1", dir: "out", time: "2020-01-01T00:00:00Z" });
  clock += 20000;
  await inbound(skud, { card: "1", dir: "out", time: "2020-01-01T00:00:00Z" }); // часы сбиты, но это тот же проход
  assert.equal(await size("i1", "accessEvents"), 3);
  clock = null;
  r = await call("i2", { action: "create", preset: "bnovo" });
  await until(() => [...con._conns.values()].some((c) => c.tenantId === "i2"));
  const auth = { authorization: `Bearer ${r.body.inbound.secret}` };
  const pms = (b) => inbound(r.body.inbound.url, { room: "9", ...b }, auth);
  const room = async () => (await tenant("i2").collection("pmsRooms").doc("9").get()).data().occupied;
  await pms({ event: "checkin", at: "2026-12-01T10:00:00Z" });
  await pms({ event: "checkout", at: "2026-12-03T10:00:00Z" });
  assert.equal((await pms({ event: "checkin", at: "2026-12-01T10:00:00Z" })).body.ignored, true);
  assert.equal(await room(), false, "старый заезд не занял номер снова");
  await pms({ event: "checkin" });
  assert.equal(await room(), true, "без времени — как раньше, по последнему");
}

/** Ни одного имени, телефона, адреса и пожелания гостя — на всех видах событий и во всех категориях. */
async function privacy() {
  const PII = { name: "ГостьИмя", phone: "+79161234567", mail: "gost@example.ru", addr: "Секретная улица" };
  const dirty = {
    clientName: PII.name, guestName: PII.name, customerName: PII.name, name: PII.name, phone: PII.phone, clientPhone: PII.phone, guestPhone: PII.phone, email: PII.mail,
    deliveryAddress: PII.addr, address: PII.addr, comment: `${PII.name} ${PII.phone}`, guestComment: PII.name, signature: PII.name, loyaltyClientUid: "uid-777", deliveryGeo: { lat: 59.1, lng: 30.2 },
  };
  const cats = ["crm", "marketing", "pms", "reviews", "booking", "loyalty", "chat", "stock", "budget", "platform"];
  for (const cat of cats) {
    const p = CATALOG.find((x) => x.cat === cat);
    assert.equal((await call("v1", { action: "create", preset: p.id, config: { url: at(`/pii-${cat}`), events: Object.keys(EVENTS) } })).code, 200);
  }
  await until(() => con.extraTenants().includes("v1") && hooks._watchers.has("v1"));
  await wait(50);
  const v = tenant("v1");
  const items = [{ name: "Чай", price: 100, qty: 1, comment: PII.name, by: PII.name }];
  await v.collection("menuItems").doc("m").set({ name: "Чай", available: true });
  await v.collection("inventoryItems").doc("k").set({ name: "Мука", quantity: 9, minQuantity: 5, unit: "kg" });
  await wait(20);
  await v.collection("sessions").doc("s").set({ ...dirty, orderType: "delivery", deliveryStatus: "new", tableName: "С собой", orderItems: items, startTime: T(Date.now()) });
  await v.collection("sessions").doc("s").update({ status: "closed", closedAt: T(Date.now()), deliveryStatus: "done", paymentCash: 100 });
  await v.collection("sessions").doc("s").update({ refunded: true, refundedAt: T(Date.now()), refundReason: PII.name });
  await v.collection("shifts").doc("z").set({ ...dirty, status: "closed", closedAt: T(Date.now()), z: { number: 1, salesTotal: 100, note: PII.name } });
  await v.collection("reservations").doc("b").set({ ...dirty, status: "new", startTime: T(Date.now() + 86400e3), guestsCount: 2 });
  await wait(20);
  await v.collection("reservations").doc("b").update({ status: "confirmed" });
  await v.collection("menuItems").doc("m").update({ available: false });
  await v.collection("inventoryItems").doc("k").update({ quantity: 1.125 });
  await v.collection("reviews").doc("r").set({ ...dirty, rating: 5, sessionId: "s", createdAt: T(Date.now()), text: `Спасибо, звоните ${PII.phone} или ${PII.mail}` });
  const of = (cat) => got.filter((g) => g.url === `/pii-${cat}`);
  for (const cat of cats) {
    assert.ok(await until(() => new Set(of(cat).map((g) => g.json.type)).size === Object.keys(EVENTS).length), `${cat}: ${[...new Set(of(cat).map((g) => g.json.type))]}`);
    for (const g of of(cat)) for (const x of [...Object.values(PII), "9161234567", "uid-777", "30.2"]) assert.ok(!g.body.includes(x), `${cat} ${g.json.type}: «${x}» в ${g.body}`);
  }
  assert.equal(of("stock").find((g) => g.json.type === "stock.low").json.data.quantity, 1.125, "остаток — до грамма");
}

/** Система лежала — ничего не потеряно, владелец видит, сколько ждёт; чек без связи исправил итоги дня. */
async function outageAndLate() {
  clock = Date.UTC(2026, 11, 5, 7); // 10:00 по Москве
  const r = await call("o1", { action: "create", preset: "planfact", config: { url: at("/plan") } });
  const id = r.body.id;
  await until(() => con._conns.has(id));
  const plan = () => got.filter((g) => g.url === "/plan");
  await con.tick();
  assert.ok(await until(() => plan().length === 2), "итоги дня и месяца");
  await con.tick();
  await wait(30);
  assert.equal(plan().length, 2, "второй раз не шлём");
  // Касса была без связи: вчерашний чек пришёл сегодня, итог вчерашнего дня изменился.
  sums["2026-12-04"] = 1500;
  con.onEvent("o1", { id: "evt_late", type: "order.closed", createdAt: "2026-12-04T15:00:00.000Z", venueId: "o1", data: { id: "late" } });
  await wait(30);
  await con.tick();
  const fixed = await until(() => plan().find((g) => g.json.type === "finance.daily" && g.json.data.corrected));
  assert.deepEqual([fixed.json.data.date, fixed.json.data.revenue], ["2026-12-04", 1500]);
  const n = plan().length;
  await con.tick();
  await wait(30);
  assert.equal(plan().length, n, "исправили один раз");
  // Сервер простоял двое суток — пропущенный день досылаем.
  clock += 2 * 86400e3;
  await con.tick();
  assert.ok(await until(() => plan().filter((g) => g.json.type === "finance.daily" && !g.json.data.corrected).length === 3));
  assert.deepEqual(plan().filter((g) => g.json.type === "finance.daily" && !g.json.data.corrected).map((g) => g.json.data.date), ["2026-12-04", "2026-12-05", "2026-12-06"]);
  // Система лежит.
  clock = null;
  answer = (req) => (req.url === "/plan" ? 503 : 200);
  const from = plan().length;
  for (let i = 0; i < 5; i++) con.onEvent("o1", { id: `evt_d${i}`, type: i === 4 ? "order.refunded" : "order.closed", createdAt: new Date().toISOString(), venueId: "o1", data: { id: i === 4 ? "q3" : `q${i}` } });
  assert.ok(await until(() => plan().length >= from + 2));
  const row = (await call("o1", { action: "list" })).body.connectors[0];
  assert.deepEqual([row.active, row.waiting, row.lastStatus], [true, 5, 503], "владелец видит: не принимает, ждут пять");
  assert.deepEqual([...new Set(plan().slice(from).map((g) => g.json.id))], ["evt_d0"], "остальные ждут своей очереди");
  answer = () => 200;
  assert.ok(await until(async () => (await call("o1", { action: "list" })).body.connectors[0].waiting === 0));
  assert.deepEqual([...new Set(plan().slice(from).map((g) => g.json.id))], ["evt_d0", "evt_d1", "evt_d2", "evt_d3", "evt_d4"]);
}

(async () => {
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  hooks.start();
  con.start();
  await everyPreset();
  await inboundTwins();
  await privacy();
  await outageAndLate();
  // Число шаблонов в текстах — только из каталога, вписанных руками чисел нет.
  const fs = require("fs");
  const path = require("path");
  const R = path.join(__dirname, "..");
  for (const f of ["saas/scripts/product-facts.mjs", "saas/scripts/build-blog.mjs", "saas/blog/landings.js", "saas/blog/integrations.js", "saas/console/console.js", "saas/console/guide.js", "saas-gateway/support-kb.js", "saas-gateway/support-templates-features.js"]) {
    const m = /[^\n]{0,30}(\d{2,3}\s+(готовых\s+)?(коннектор|шаблонов? подключ|шаблонов: отели|подключений)|олее 150)[^\n]{0,20}/.exec(fs.readFileSync(path.join(R, f), "utf8"));
    assert.ok(!m, `${f}: число шаблонов вписано руками: ${m && m[0]}`);
  }
  console.log("коннекторы: повторы, ПДн, простой системы и запоздавшие чеки — всё верно");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
