"use strict";
// Коннекторы (connectors.js): каталог, шаблон тела, отправка события с ключом
// и подписью, номер отеля в событии, приём проходов СКУД (секретный адрес),
// номеров отеля и начислений на номер, расходов и проводок без повторов,
// права и чужие заведения, SSRF, итоги дня и месяца по расписанию.
process.env.CONNECTORS_ALLOW_HTTP = "1";
process.env.CONNECTORS_ALLOW_PRIVATE = "1";
const assert = require("assert/strict");
const http = require("http");
const crypto = require("crypto");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const C = require("./connectors");
const { CATALOG, CATEGORIES } = require("./connectors-catalog");
const { sign } = require("./webhooks");

const TID = "t1";
const store = createLocalDb({ admin });
let clock = Date.UTC(2026, 11, 5, 7); // 5 декабря, 10:00 по Москве
const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager", "t2_owner": "owner" };
const key = crypto.randomBytes(32);
const enc = (v) => { const iv = crypto.randomBytes(12); const c = crypto.createCipheriv("aes-256-gcm", key, iv); const ct = Buffer.concat([c.update(String(v), "utf8"), c.final()]); return Buffer.concat([iv, c.getAuthTag(), ct]).toString("base64"); };
const dec = (v) => { const b = Buffer.from(v, "base64"); const d = crypto.createDecipheriv("aes-256-gcm", key, b.subarray(0, 12)); d.setAuthTag(b.subarray(12, 28)); return Buffer.concat([d.update(b.subarray(28)), d.final()]).toString("utf8"); };
const alerts = [];
const ledgerCalls = [];
const ledgerStub = {
  async addExternal(tid, raw, { connectorId, extId }) {
    const k = `${connectorId}|${extId}`;
    const created = !ledgerCalls.includes(k);
    if (created) ledgerCalls.push(k);
    return { id: `x_${extId}`, created };
  },
  async report(tid, from, to) { return { pnl: { revenue: 1000, net: 100 }, balance: { ok: true }, cashflow: { net: 5 }, trial: { rows: [{ acc: "50", name: "Касса", openD: 0, openC: 0, turnD: 10, turnC: 0, closeD: 10, closeC: 0 }] } }; },
};
let watched = 0;
const con = C.createConnectors({
  db: () => store, admin, now: () => clock, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  readBody: async (req, limit) => { if (Buffer.byteLength(req.raw || "") > limit) throw new Error("big"); return req.raw || ""; },
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  encrypt: enc, decrypt: dec, ownerAlert: async (tid, t) => { alerts.push(t); return true; },
  webhooks: { syncWatchers: () => { watched++; } }, ledger: ledgerStub,
  retryMs: [], publicBase: "https://gw.test/saas",
  dailySummary: async (tid, ymd) => ({ revenue: 12345, checks: 7, payments: { cash: 345, card: 12000 } }),
});
const call = async (uid, body, tid = TID) => {
  const res = {};
  try { await con.handle({ uid, body: { tenantId: tid, ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; }
  return res;
};
const inbound = async (url, { method = "POST", body, headers = {} } = {}) => {
  const u = new URL(url);
  const rest = u.pathname.replace(/^\/saas\/api\/v1\/connect\//, "");
  const raw = body === undefined ? "" : typeof body === "string" ? body : JSON.stringify(body);
  const req = { method, url: `${u.pathname}${u.search}`, raw, headers: { "content-type": "application/json", ...Object.fromEntries(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v])) } };
  const res = {};
  await con.handleInbound(req, res, rest);
  return res;
};
const settle = () => new Promise((r) => setTimeout(r, 60));

(async () => {
  // Получатель событий (как сервер внешней системы).
  const got = [];
  const srv = http.createServer((req, res) => {
    let b = "";
    req.on("data", (c) => { b += c; });
    req.on("end", () => { got.push({ url: req.url, headers: req.headers, body: b }); res.writeHead(req.url.includes("fail") ? 500 : 200); res.end("ok"); });
  });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const port = srv.address().port;

  // ---- чистые функции
  assert.ok(CATALOG.length >= 110, `шаблонов: ${CATALOG.length}`);
  // Число шаблонов на сайте и в фактах для ИИ — то же, что в каталоге.
  for (const f of ["../saas/scripts/product-facts.mjs", "../saas/blog/landings.js"]) {
    const txt = require("fs").readFileSync(require("path").join(__dirname, f), "utf8");
    assert.ok(txt.includes(`${CATALOG.length} готовых`) || txt.includes(`${CATALOG.length} коннекторов`), `${f}: число шаблонов не ${CATALOG.length}`);
  }
  assert.equal(new Set(CATALOG.map((p) => p.id)).size, CATALOG.length, "id без повторов");
  for (const cat of ["pms", "skud", "budget", "accounting", "platform"]) assert.ok(CATALOG.some((p) => p.cat === cat), cat);
  assert.ok(Object.keys(CATEGORIES).length >= 8);
  assert.equal(C.roomOf("Номер 214"), "214");
  assert.equal(C.roomOf("Room 12b"), "12B");
  assert.equal(C.roomOf("Стол 5"), null);
  const tpl = '{"sum": {{data.paid}}, "text": "Чек {{data.id}} «{{data.table}}»", "items": {{data.items}}, "nope": {{data.missing}}}';
  const outTpl = JSON.parse(C.renderTemplate(tpl, C.SAMPLE_EVENT));
  assert.equal(outTpl.sum, 1500);
  assert.equal(outTpl.text, "Чек s1 «Номер 214»");
  assert.equal(outTpl.items.length, 1);
  assert.equal(outTpl.nope, null);
  // Кавычки и переносы в данных не ломают JSON.
  assert.equal(JSON.parse(C.renderTemplate('{"t":"{{data.x}}"}', { data: { x: 'a"b\n<c>' } })).t, 'a"b\n<c>');
  assert.throws(() => C.renderTemplate('{"a": {{data.__proto__.x}}', C.SAMPLE_EVENT));
  assert.throws(() => C.renderTemplate('{"a": {{constructor}}}x', C.SAMPLE_EVENT));
  assert.equal(C.parseSkud({ card: "00123456", direction: "Вход" }, clock).dir, "in");
  assert.equal(C.parseSkud({ code: "1", event: "exit", at: Math.floor(clock / 1000) - 60 }, clock).at, clock - 60000);
  assert.equal(C.parseSkud({ code: "1", at: "2020-01-01" }, clock).at, clock, "сбитые часы контроллера");
  assert.equal(C.parseSkud({}, clock), null);
  assert.deepEqual(C.parsePms({ room: "214", event: "checkin", checkout: "2026-12-07T12:00" }), { room: "214", occupied: true, checkout: "2026-12-07" });
  assert.equal(C.parsePms({ room: "214", event: "что-то" }), null);

  await store.collection("tenants").doc(TID).set({ name: "Кафе", status: "active" });
  await store.collection("tenants").doc(TID).collection("employees").doc("e1").set({ name: "Иван" });

  // ---- права
  assert.equal((await call("mgr", { action: "catalog" })).code, 403);
  assert.equal((await call("owner", { action: "list" }, "t3")).code, 403);
  let r = await call("owner", { action: "catalog" });
  assert.equal(r.code, 200);
  assert.ok(r.body.events["finance.daily"] && r.body.events["order.closed"]);

  // ---- создание: проверки адреса, шаблона, заголовка
  assert.equal((await call("owner", { action: "create", preset: "nope" })).code, 400);
  assert.equal((await call("owner", { action: "create", preset: "datalens" })).code, 400, "BI читает открытый API");
  assert.equal((await call("owner", { action: "create", preset: "amocrm", config: { url: "https://localhost/x" } })).code, 400, "внутренний адрес");
  assert.equal((await call("owner", { action: "create", preset: "amocrm", config: { url: "ftp://a.ru" } })).code, 400);
  assert.equal((await call("owner", { action: "create", preset: "amocrm", config: { url: "https://u:p@a.ru" } })).code, 400, "логин в адресе");
  assert.equal((await call("owner", { action: "create", preset: "amocrm" })).code, 400, "нет адреса");
  assert.equal((await call("owner", { action: "create", preset: "planfact", config: { url: `http://127.0.0.1:${port}/x`, template: '{"a": ' } })).code, 400, "битый шаблон");
  assert.equal((await call("owner", { action: "create", preset: "planfact", config: { url: `http://127.0.0.1:${port}/x`, auth: "header", header: "Host" } })).code, 400);

  // Свой сервер: отправка + приём.
  r = await call("owner", { action: "create", preset: "custom", config: {
    name: "Мой сервер", url: `http://127.0.0.1:${port}/hook`, auth: "bearer", credential: "TOKEN-1234",
    events: ["order.closed", "finance.daily", "ledger.month", "нет-такого"],
    template: '{"kind": "{{type}}", "room": {{data.room}}, "paid": {{data.paid}}}',
  } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const customId = r.body.id;
  const inb = r.body.inbound;
  const signKey = r.body.signingSecret;
  assert.ok(/^https:\/\/gw\.test\/saas\/api\/v1\/connect\/[A-Za-z0-9]{32}$/.test(inb.url));
  assert.ok(/^csec_/.test(inb.secret) && /^whsec_/.test(signKey));
  const listed = r.body.connectors.find((x) => x.id === customId);
  assert.equal(listed.credential, "****1234", "ключ — маской");
  assert.deepEqual(listed.events, ["order.closed", "finance.daily", "ledger.month"]);
  assert.ok(!JSON.stringify(r.body.connectors).includes("TOKEN-1234"), "ключ наружу не уходит");
  assert.ok(!JSON.stringify(r.body.connectors).includes(inb.url.split("/").pop()), "секретный адрес показывается один раз");
  // Документ в базе: ключ зашифрован, адрес приёма — только отпечаток.
  const raw = (await store.collection("connectors").doc(customId).get()).data();
  assert.ok(!JSON.stringify(raw).includes("TOKEN-1234") && !JSON.stringify(raw).includes(inb.secret));
  con.start();
  await settle();
  assert.ok(watched > 0, "вебхуки узнали о точке с коннектором");
  assert.deepEqual(con.extraTenants(), [TID]);

  // Событие «чек закрыт» со стола «Номер 214» → отправлено по шаблону с ключом и подписью.
  const ev = { id: "evt_1", type: "order.closed", createdAt: new Date(clock).toISOString(), venueId: TID, data: { id: "s1", table: "Номер 214", paid: 1500 } };
  assert.equal(con.onEvent(TID, ev), 1);
  assert.equal(con.onEvent(TID, { ...ev, type: "stock.low" }), 0, "событие не выбрано");
  assert.equal(con.onEvent("t9", ev), 0, "чужая точка");
  await settle();
  assert.equal(got.length, 1);
  assert.deepEqual(JSON.parse(got[0].body), { kind: "order.closed", room: "214", paid: 1500 });
  assert.equal(got[0].headers.authorization, "Bearer TOKEN-1234");
  const m = /^t=(\d+),v1=([a-f0-9]{64})$/.exec(got[0].headers["x-zalpos-signature"]);
  assert.ok(m);
  assert.equal(crypto.createHmac("sha256", signKey).update(`${m[1]}.${got[0].body}`).digest("hex"), m[2], "подпись сходится");

  // ---- приём
  assert.equal((await inbound("https://gw.test/saas/api/v1/connect/AAAA")).code, 404);
  // Последний знак — заведомо другой (ключ случайный и сам может кончаться на «Z»).
  const foreign = inb.url.replace(/.$/, (ch) => (ch === "Z" ? "Y" : "Z"));
  assert.equal((await inbound(foreign, { body: { type: "ping" } })).code, 404, "чужой ключ");
  assert.equal((await inbound(inb.url, { body: { type: "expense" } })).code, 401, "без секрета");
  assert.equal((await inbound(inb.url, { body: "x", headers: { "Content-Type": "image/jpeg", Authorization: `Bearer ${inb.secret}` } })).code, 415);
  const auth = { Authorization: `Bearer ${inb.secret}` };
  assert.equal((await inbound(inb.url, { body: { type: "ping" }, headers: auth })).code, 200);
  assert.equal((await inbound(inb.url, { body: { type: "bank" }, headers: auth })).code, 400, "неизвестный вид");
  // Расход из системы бюджетирования: без повтора.
  r = await inbound(inb.url, { body: { type: "expense", id: "op-77", date: "2026-12-03", amount: 15000, category: "Аренда", title: "Склад" }, headers: auth });
  assert.equal(r.code, 201, JSON.stringify(r.body));
  r = await inbound(inb.url, { body: { type: "expense", id: "op-77", date: "2026-12-03", amount: 15000, category: "Аренда" }, headers: auth });
  assert.equal(r.code, 200);
  assert.equal(r.body.created, false);
  assert.equal((await inbound(inb.url, { body: { type: "expense", id: "op-78", date: "2026-12-03", amount: -5 }, headers: auth })).code, 400);
  assert.equal((await inbound(inb.url, { body: { type: "expense", date: "2026-12-03", amount: 5 }, headers: auth })).code, 400, "без id");
  const exps = (await store.collection("tenants").doc(TID).collection("finExpenses").get()).docs;
  assert.equal(exps.length, 1);
  assert.equal(exps[0].data().amount, 15000);
  // Проводка по подписи HMAC (вместо Bearer).
  const entry = JSON.stringify({ type: "entry", id: "je-1", date: "2026-12-04", debit: "60", credit: "51", amount: 9000, text: "Оплата поставщику" });
  r = await inbound(inb.url, { body: entry, headers: { "X-ZalPOS-Signature": sign(inb.secret, entry, Math.floor(clock / 1000)) } });
  assert.equal(r.code, 201, JSON.stringify(r.body));
  r = await inbound(inb.url, { body: entry, headers: { "X-ZalPOS-Signature": sign("csec_wrong", entry, Math.floor(clock / 1000)) } });
  assert.equal(r.code, 401, "чужая подпись");
  r = await inbound(inb.url, { body: entry, headers: { "X-ZalPOS-Signature": sign(inb.secret, entry, Math.floor(clock / 1000) - 3600) } });
  assert.equal(r.code, 401, "старая подпись");
  // Большое тело.
  assert.equal((await inbound(inb.url, { body: JSON.stringify({ type: "ping", x: "a".repeat(70000) }), headers: auth })).code, 413);

  // ---- СКУД: секретный адрес без заголовков, GET с параметрами.
  r = await call("owner", { action: "create", preset: "perco" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const skudId = r.body.id;
  const skud = r.body.inbound;
  await settle();
  r = await inbound(`${skud.url}?card=00123456&dir=in`, { method: "GET" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.known, false);
  r = await inbound(skud.url, { body: { code: "00123456", direction: "out", at: Math.floor(clock / 1000) + 3600 } });
  assert.equal(r.code, 200);
  assert.equal((await inbound(skud.url, { body: { type: "expense", id: "1", date: "2026-12-01", amount: 1 } })).code, 400, "СКУД расходы не принимает");
  r = await call("owner", { action: "access", id: skudId });
  assert.equal(r.code, 200);
  assert.equal(r.body.events.length, 2);
  assert.equal(r.body.unknown.length, 1);
  assert.equal(r.body.unknown[0].codeTail, "3456");
  assert.ok(!JSON.stringify(r.body).includes("00123456"), "полный код карты не хранится");
  assert.equal((await call("owner", { action: "map", id: skudId, codeHash: r.body.unknown[0].codeHash, employeeId: "nobody" })).code, 404);
  r = await call("owner", { action: "map", id: skudId, codeHash: r.body.unknown[0].codeHash, employeeId: "e1" });
  assert.equal(r.code, 200);
  assert.equal(r.body.updated, 2, "прошлые проходы — на сотрудника");
  await settle();
  r = await inbound(`${skud.url}?card=00123456&dir=in`, { method: "GET" });
  assert.equal(r.body.known, true);
  // Карту передали другому — отвязали от сотрудника.
  r = await call("owner", { action: "access", id: skudId });
  const [codeHash] = Object.keys(r.body.mapping);
  assert.equal(r.body.mapping[codeHash], "e1");
  assert.equal((await call("owner", { action: "map", id: skudId, codeHash, employeeId: "" })).code, 200);
  await settle();
  assert.deepEqual((await call("owner", { action: "access", id: skudId })).body.mapping, {}, "карта больше ничья");
  assert.equal((await inbound(`${skud.url}?card=00123456&dir=out`, { method: "GET" })).body.known, false);

  // ---- Отель: заезд/выезд и начисления на номер.
  r = await call("owner", { action: "create", preset: "bnovo", config: { url: `http://127.0.0.1:${port}/bnovo`, credential: "bn-key" } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const pmsId = r.body.id;
  const pms = r.body.inbound;
  await settle();
  const pauth = { Authorization: `Bearer ${pms.secret}` };
  assert.equal((await inbound(pms.url, { body: { room: "214", event: "checkin" } })).code, 401, "отелю нужен секрет");
  r = await inbound(pms.url, { body: { room: "214", event: "checkin", checkout: "2026-12-07", guest: "Иванов" }, headers: pauth });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const roomDoc = (await store.collection("tenants").doc(TID).collection("pmsRooms").doc("214").get()).data();
  assert.equal(roomDoc.occupied, true);
  assert.ok(!JSON.stringify(roomDoc).includes("Иванов"), "имя гостя отеля не хранится");
  const S = store.collection("tenants").doc(TID).collection("sessions");
  await S.doc("s1").set({ status: "closed", closedAt: admin.firestore.Timestamp.fromMillis(clock - 3600e3), tableName: "Номер 214", orderItems: [{ name: "Ужин", price: 2000, qty: 1 }], paymentCash: 2000 });
  await S.doc("s2").set({ status: "closed", closedAt: admin.firestore.Timestamp.fromMillis(clock - 3600e3), tableName: "Стол 3", orderItems: [{ name: "Чай", price: 300, qty: 1 }], paymentCash: 300 });
  r = await inbound(`${pms.url}/charges?room=214`, { method: "GET", headers: pauth });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.charges.length, 1);
  assert.equal(r.body.total, 2000);
  assert.equal((await inbound(`${pms.url}/charges?room=214`, { method: "GET" })).code, 401);
  r = await call("owner", { action: "rooms", id: pmsId });
  assert.equal(r.body.rooms[0].room, "214");

  // ---- чужое заведение не видит и не трогает коннекторы.
  assert.equal((await call("owner", { action: "delete", id: customId }, "t2")).code, 404);
  assert.equal((await call("owner", { action: "access", id: skudId }, "t2")).code, 404);

  // ---- расписание: итоги дня и месяца — один раз.
  got.length = 0;
  await con.tick();
  await settle();
  const kinds = got.filter((g) => g.url === "/hook").map((g) => JSON.parse(g.body).kind).sort();
  assert.deepEqual(kinds, ["finance.daily", "ledger.month"]);
  got.length = 0;
  await con.tick();
  await settle();
  assert.equal(got.length, 0, "повторно не шлём");

  // ---- проверка связи, выключение после 20 неудач.
  r = await call("owner", { action: "test", id: pmsId });
  assert.equal(r.body.ok, true);
  r = await call("owner", { action: "update", id: pmsId, config: { url: `http://127.0.0.1:${port}/fail` } });
  assert.equal(r.code, 200);
  await settle();
  for (let i = 0; i < 20; i++) await con.deliver({ id: pmsId }, { id: `e${i}`, type: "order.closed", data: {} });
  r = await call("owner", { action: "list" });
  const pmsRow = r.body.connectors.find((x) => x.id === pmsId);
  assert.equal(pmsRow.active, false);
  assert.ok(alerts.some((a) => /выключен/.test(a)));
  // Новый секрет приёма — старый адрес больше не работает.
  r = await call("owner", { action: "rotate", id: skudId });
  await settle();
  assert.equal((await inbound(`${skud.url}?card=1`, { method: "GET" })).code, 404);
  assert.equal((await inbound(`${r.body.inbound.url}?card=1`, { method: "GET" })).code, 200);
  // Удаление.
  assert.equal((await call("owner", { action: "delete", id: skudId })).code, 200);
  await settle();
  assert.equal((await inbound(`${r.body.inbound.url}?card=1`, { method: "GET" })).code, 404);

  // Проходы старше 180 дней удаляются (политика ПД, раздел 7) — раз в сутки.
  clock += 86400e3;
  const AE = store.collection("tenants").doc(TID).collection("accessEvents");
  await AE.doc("old1").set({ at: admin.firestore.Timestamp.fromMillis(clock - 181 * 86400e3), dir: "in", codeHash: "x" });
  await AE.doc("new1").set({ at: admin.firestore.Timestamp.fromMillis(clock - 10 * 86400e3), dir: "in", codeHash: "x" });
  await con.tick();
  assert.equal((await AE.doc("old1").get()).exists, false, "старый проход удалён");
  assert.equal((await AE.doc("new1").get()).exists, true, "свежий проход остался");

  con.stop();
  srv.close();
  console.log("connectors: все проверки прошли");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
