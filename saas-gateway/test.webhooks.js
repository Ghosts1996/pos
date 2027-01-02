"use strict";
// Вебхуки заведения (webhooks.js): владелец добавляет адрес и события, сервер
// сам шлёт подписанные события без ПДн, повторяет при сбое, выключает после
// 20 неудач; внутренние адреса запрещены; чужое заведение — 403.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const crypto = require("crypto");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "webhooks-"));
const PORT = 8093;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: process.env.TELEGRAM_SECRET_KEY || "webhooks-secret-key-0123456789abc",
  WEBHOOKS_ALLOW_HTTP: "1", WEBHOOKS_ALLOW_PRIVATE: "1", WEBHOOKS_RETRY_MS: "200,200,200",
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const wh = require("./webhooks");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const doc = (p) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop());
const set = (p, d) => doc(p).set(d);
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(fn, ms = 5000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { const v = await fn(); if (v) return v; await wait(50); }
  return null;
}

function call(p, token, body) {
  return new Promise((resolve, reject) => {
    const data = JSON.stringify(body || {});
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method: "POST",
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => { let j = null; try { j = JSON.parse(raw); } catch (_) {} resolve({ status: res.statusCode, json: j }); });
    });
    req.on("error", reject);
    req.end(data);
  });
}

// Приёмник: запоминает запросы; failNext — сколько следующих ответить 500.
const got = [];
let failNext = 0;
let holdMs = 0; // сколько приёмник «думает»
let inWork = 0;
let maxInWork = 0;
const recv = http.createServer((req, res) => {
  let raw = "";
  maxInWork = Math.max(maxInWork, ++inWork);
  req.on("data", (c) => (raw += c));
  req.on("end", async () => {
    got.push({ headers: req.headers, body: raw, json: JSON.parse(raw) });
    const fail = failNext > 0 && failNext--;
    if (holdMs) await wait(holdMs);
    inWork--;
    if (fail) { res.statusCode = 500; return res.end("fail"); }
    return res.end("ok");
  });
});

const tests = [];
const test = (n, f) => tests.push([n, f]);
let me;
let other;
let secret;
const URL_ = () => `http://127.0.0.1:${recv.address().port}/hook`;

test("адреса: только внешние https, внутренние сети запрещены", async () => {
  assert.equal(typeof wh.checkUrl("http://example.ru/x"), "string", "без https — нельзя");
  assert.ok(wh.checkUrl("https://hooks.albato.ru/abc") instanceof URL);
  assert.equal(typeof wh.checkUrl("https://user:pw@example.ru/"), "string");
  assert.equal(typeof wh.checkUrl("https://localhost/"), "string");
  for (const ip of ["127.0.0.1", "10.1.2.3", "192.168.0.5", "172.20.1.1", "169.254.169.254", "100.64.0.1", "::1", "fd00::1", "::ffff:10.0.0.1", "0.0.0.0",
    // Тот же 127.0.0.1, записанный иначе: шестнадцатеричный хвост, NAT64, 6to4.
    "::ffff:7f00:1", "::ffff:a9fe:a9fe", "::7f00:1", "64:ff9b::7f00:1", "2002:7f00:1::", "[::1]", "fe80::1%eth0", "не адрес", ""]) {
    assert.ok(wh.privateIp(ip), ip);
  }
  for (const ip of ["45.87.245.63", "77.88.55.88", "2a02:6b8::2:242"]) assert.ok(!wh.privateIp(ip), ip);
  await assert.rejects(wh.resolvePublic("127.0.0.1"), /внутреннюю сеть/);
  await assert.rejects(wh.resolvePublic(new URL("https://[::ffff:127.0.0.1]/x").hostname), /внутреннюю сеть/);
});

test("чужой сервер оборвал ответ, «капает» по байту или шлёт гигабайты — отправка не виснет", async () => {
  const { safeRequest } = require("./net-guard");
  const srv = http.createServer((req, res) => {
    if (req.url === "/half") { res.writeHead(200, { "Content-Length": 1000 }); res.write("полови"); return setTimeout(() => res.destroy(), 30); }
    if (req.url === "/drip") { res.writeHead(200); const t = setInterval(() => res.write("."), 40); return res.on("close", () => clearInterval(t)); }
    if (req.url === "/silent") return undefined;
    if (req.url === "/big") { res.writeHead(200); const t = setInterval(() => res.write("x".repeat(65536)), 1); return res.on("close", () => clearInterval(t)); }
    if (req.url === "/away") { res.writeHead(307, { Location: "http://127.0.0.1:1/secret" }); return res.end(); }
    res.writeHead(200);
    return res.end("ок");
  });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const at = (p) => `http://127.0.0.1:${srv.address().port}${p}`;
  const o = { allowPrivate: true, timeoutMs: 300, totalMs: 600, maxBody: 200000 };
  assert.equal((await safeRequest(at("/"), o)).body.toString(), "ок");
  await assert.rejects(safeRequest(at("/half"), o));
  await assert.rejects(safeRequest(at("/drip"), o), (e) => e.timeout === true, "весь ответ — тоже со сроком");
  await assert.rejects(safeRequest(at("/silent"), o), (e) => e.timeout === true);
  await assert.rejects(safeRequest(at("/big"), o), (e) => e.tooBig === true);
  assert.equal((await safeRequest(at("/big"), { ...o, cut: true })).status, 200, "вебхуку нужен только код ответа");
  assert.equal((await safeRequest(at("/away"), o)).status, 307, "переадресации не выполняем");
  await assert.rejects(safeRequest(at("/"), { ...o, allowPrivate: false }), /внутреннюю сеть/);
  const r = await wh.post(at("/half"), "{}", {}, { allowPrivate: true, timeoutMs: 300 });
  assert.deepEqual([r.status, typeof r.error], [0, "string"]);
  srv.closeAllConnections();
  srv.close();
});

test("подключение: секрет один раз, чек закрыт → подписанное событие без ПДн", async () => {
  await set("tenants/w1", { name: "Кафе", slug: "kafe-w1", status: "active", ownerUserId: me.uid, planId: "pro", timezone: "Europe/Moscow" });
  await set(`tenantMembers/w1_${me.uid}`, { tenantId: "w1", userId: me.uid, role: "owner", status: "active" });
  let r = await call("/webhooks", me.idToken, { tenantId: "w1", action: "create", url: URL_(), events: ["order.closed", "stoplist.changed", "reservation.created"] });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  secret = r.json.secret;
  assert.match(secret, wh.SECRET_RE);
  r = await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" });
  assert.equal(r.json.hooks.length, 1);
  assert.ok(!JSON.stringify(r.json).includes(secret), "секрет больше не показывается");
  await wait(400);

  await set("tenants/w1/menuItems/m1", { name: "Борщ", price: 350, available: true });
  await set("tenants/w1/sessions/s1", {
    status: "closed", closedAt: T(Date.now()), startTime: T(Date.now() - 3600e3), tableName: "5", guests: 2,
    orderItems: [{ name: "Борщ", price: 350, qty: 2, comment: "без сметаны" }], paymentCard: 700,
    clientName: "Иван Петров", clientPhone: "+79001234567", deliveryAddress: "ул. Ленина, 1",
  });
  const ev = await until(() => got.find((g) => g.json.type === "order.closed"));
  assert.ok(ev, "событие пришло");
  assert.equal(ev.json.data.paid, 700);
  assert.equal(ev.json.data.items[0].qty, 2);
  for (const pii of ["Иван", "79001234567", "Ленина", "сметаны"]) assert.ok(!ev.body.includes(pii), `без ПДн: ${pii}`);
  const m = /^t=(\d+),v1=([0-9a-f]{64})$/.exec(ev.headers["x-zalpos-signature"]);
  assert.ok(m, ev.headers["x-zalpos-signature"]);
  assert.equal(m[2], crypto.createHmac("sha256", secret).update(`${m[1]}.${ev.body}`).digest("hex"), "подпись сходится");
  assert.equal(ev.headers["x-zalpos-event"], "order.closed");

  // Стоп-лист: блюдо снято.
  await doc("tenants/w1/menuItems/m1").set({ available: false }, { merge: true });
  const sl = await until(() => got.find((g) => g.json.type === "stoplist.changed"));
  assert.deepEqual(sl.json.data, { id: "m1", name: "Борщ", available: false });

  // Бронь — без имени и телефона.
  await set("tenants/w1/reservations/b1", { status: "pending", startTime: T(Date.now() + 86400e3), guestsCount: 4, tableName: "7", guestName: "Мария", phone: "+79990000000" });
  const br = await until(() => got.find((g) => g.json.type === "reservation.created"));
  assert.equal(br.json.data.guests, 4);
  assert.ok(!br.body.includes("Мария") && !br.body.includes("79990000000"));
  // Событие, на которое не подписаны, — не приходит.
  await set("tenants/w1/shifts/z1", { status: "closed", closedAt: T(Date.now()) });
  await wait(400);
  assert.ok(!got.some((g) => g.json.type === "shift.closed"));
});

test("сбой приёмника — повтор; проверка кнопкой «Тест»; учебный чек не уходит", async () => {
  const before = got.length;
  failNext = 1;
  await set("tenants/w1/sessions/s2", { status: "closed", closedAt: T(Date.now()), orderItems: [{ name: "Чай", price: 100, qty: 1 }], paymentCash: 100 });
  await set("tenants/w1/sessions/s3", { status: "closed", closedAt: T(Date.now()), training: true, orderItems: [{ name: "Чай", price: 100, qty: 1 }] });
  await set("tenants/w1/sessions/s4", { status: "cancelled", closedAt: T(Date.now()), orderType: "delivery", orderItems: [{ name: "Чай", price: 100, qty: 1 }] });
  const twice = await until(() => got.slice(before).filter((g) => g.json.data && g.json.data.id === "s2").length >= 2, 4000);
  assert.ok(twice, "после 500 — повтор");
  const ids = got.slice(before).filter((g) => g.json.data && g.json.data.id === "s2").map((g) => g.json.id);
  assert.equal(ids[0], ids[1], "повтор — то же событие (тот же id)");
  assert.ok(!got.some((g) => g.json.data && g.json.data.id === "s3"), "учебный чек стажёра не отправляется");
  assert.ok(!got.some((g) => g.json.type === "order.closed" && g.json.data.id === "s4"), "отменённый заказ — не оплаченный чек");
  const hookId = (await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" })).json.hooks[0].id;
  const t = await call("/webhooks", me.idToken, { tenantId: "w1", action: "test", hookId });
  assert.equal(t.status, 200);
  assert.equal(t.json.result.status, 200);
  assert.ok(got.some((g) => g.json.type === "ping"));
});

test("чек без связи, часы кассы отстают, возврат давнего чека — ничего не теряется", async () => {
  const H = 3600e3;
  const closed = (id, ago, more = {}) => set(`tenants/w1/sessions/${id}`, { status: "closed", closedAt: T(Date.now() - ago), orderItems: [{ name: "Чай", price: 100, qty: 1 }], paymentCash: 100, ...more });
  const events = (id, type = "order.closed") => got.filter((g) => g.json.type === type && g.json.data.id === id).length;
  const hookId = (await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" })).json.hooks[0].id;
  await call("/webhooks", me.idToken, { tenantId: "w1", action: "update", hookId, events: ["order.closed", "order.refunded", "shift.closed"] });
  await wait(100);
  await closed("fast", -5 * 60e3); // касса с часами на 5 минут вперёд
  assert.ok(await until(() => events("fast")));
  await closed("behind", 2 * 60e3); // вторая касса — часы отстают
  await closed("offline", 5 * H); // закрыт без связи пять часов назад
  await closed("trip", 9 * 24 * H); // касса была без связи девять дней
  await set("tenants/w1/shifts/late", { status: "closed", closedAt: T(Date.now() - 4 * H) });
  for (const id of ["behind", "offline", "trip"]) assert.ok(await until(() => events(id)), `чек ${id} ушёл`);
  assert.ok(await until(() => events("late", "shift.closed")), "смена без связи — тоже");
  // Правка после закрытия (кассовый чек пробит) — не новое закрытие.
  await doc("tenants/w1/sessions/offline").set({ fiscalReceiptPrinted: true }, { merge: true });
  await closed("old", 40 * 24 * H, { refunded: true, refundedAt: T(Date.now() - H) });
  assert.ok(await until(() => events("old", "order.refunded")), "возврат давнего чека");
  // Вернули одно блюдо: новый чек — возврат, а не ещё одна продажа.
  await closed("dish", 60e3, { refunded: true, refundedAt: T(Date.now()), refundOf: "fast" });
  assert.ok(await until(() => events("dish", "order.refunded")), "возврат блюд");
  await wait(300);
  assert.equal(events("dish"), 0, "возврат блюд ушёл как продажа");
  assert.equal(got.find((g) => g.json.type === "order.refunded" && g.json.data.id === "dish").json.data.refundOf, "fast");
  assert.equal(events("old"), 0, "само закрытие сорок дней назад — не новость");
  for (const id of ["fast", "behind", "offline", "trip"]) assert.equal(events(id), 1, `чек ${id} — один раз`);
});

test("сервер перезапустили, пока событие ждало повтора, — дойдёт после запуска; прошлое не повторяется", async () => {
  const hooks = server.webhooks;
  const closed = (id) => set(`tenants/w1/sessions/${id}`, { status: "closed", closedAt: T(Date.now()), orderItems: [{ name: "Чай", price: 100, qty: 1 }], paymentCash: 100 });
  const of = (id) => got.filter((g) => g.json.data && g.json.data.id === id);
  const queue = async () => (await store.collection("webhookQueue").get()).docs.map((d) => d.data());
  failNext = 1;
  await closed("wait1");
  assert.ok(await until(async () => of("wait1").length === 1 && (await queue()).length === 1, 2000), "ждёт повтора в базе");
  assert.equal((await queue())[0].tenantId, "w1");
  // Ещё чек — пока первый ждёт: в очередь за ним, вперёд не уходит.
  await closed("wait2");
  assert.ok(await until(async () => (await queue()).length === 2, 2000), "оба в базе");
  hooks.stop();
  assert.equal(of("wait2").length, 0, "второй не обгоняет первого");
  // Сервер лежит, а касса в это время прислала чек, закрытый без связи двое суток назад, и блюдо сняли с продажи.
  await set("tenants/w1/sessions/wait3", { status: "closed", closedAt: T(Date.now() - 48 * 3600e3), orderItems: [], paymentCash: 5 });
  const before = got.length;
  hooks.start();
  assert.ok(await until(() => of("wait3").length === 1, 5000), "всё дошло после запуска");
  assert.equal(of("wait1")[0].json.id, of("wait1")[1].json.id, "тот же id события");
  await wait(300);
  assert.equal((await queue()).length, 0);
  assert.deepEqual(got.slice(before).map((g) => g.json.data.id), ["wait1", "wait2", "wait3"], "по порядку, прошлые чеки заново не ушли");
  const seq = got.slice(before).map((g) => g.json.seq);
  assert.ok(seq[0] < seq[1] && seq[1] < seq[2], "номера растут");
  // Ещё один перезапуск — тишина.
  hooks.stop();
  hooks.start();
  await wait(1500);
  assert.equal(got.length, before + 3);
});

test("вебхук выключился — события ждут и уходят, когда его включили", async () => {
  const closed = (id) => set(`tenants/w1/sessions/${id}`, { status: "closed", closedAt: T(Date.now()), orderItems: [], paymentCash: 1 });
  const hook = async () => (await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" })).json.hooks[0];
  const before = got.length;
  failNext = 20;
  await closed("off1");
  await closed("off2");
  assert.ok(await until(async () => (await hook()).active === false, 9000), "двадцать неудач — выключен");
  assert.equal((await hook()).waiting, 2, "владелец видит, сколько ждёт");
  assert.deepEqual([...new Set(got.slice(before).map((g) => g.json.data.id))], ["off1"]);
  const r = await call("/webhooks", me.idToken, { tenantId: "w1", action: "update", hookId: (await hook()).id, active: true });
  assert.equal(r.status, 200);
  assert.ok(await until(() => got.some((g) => g.json.data.id === "off2"), 3000));
  await wait(200);
  assert.deepEqual(got.slice(before + 20).map((g) => g.json.data.id), ["off1", "off2"]);
});

test("касса вернулась в сеть с сотней чеков — приёмнику по одному", async () => {
  holdMs = 15;
  maxInWork = 0;
  for (let i = 0; i < 100; i++) set(`tenants/w1/sessions/many${i}`, { status: "closed", closedAt: T(Date.now() - i * 60e3), orderItems: [], paymentCash: 1 });
  const ids = () => new Set(got.map((g) => g.json.data && g.json.data.id).filter((x) => /^many/.test(x || "")));
  assert.ok(await until(() => ids().size === 100, 8000), `дошли ${ids().size} из 100`);
  assert.equal(maxInWork, 1, `разом ${maxInWork}`);
  holdMs = 0;
});

test("отзывы: сводка, ссылки на карты, событие review.created без имени и телефона", async () => {
  const rv = require("./reviews");
  assert.equal(rv.cleanMapLink("https://yandex.ru/maps/org/kafe/1/"), "https://yandex.ru/maps/org/kafe/1/");
  assert.equal(rv.cleanMapLink("https://2gis.ru/spb/firm/1"), "https://2gis.ru/spb/firm/1");
  assert.equal(rv.cleanMapLink("https://evil.ru/yandex.ru"), null);
  assert.equal(rv.cleanMapLink("http://yandex.ru/maps"), null);
  assert.equal(rv.cleanMapLink(""), "");
  const low = rv.lowReviewAlert({ rating: 2, table: "5", waiter: "Анна", text: "Холодный суп" }, { venue: "Кафе" });
  assert.match(low, /Низкая оценка 2 из 5/);
  assert.match(low, /Стол «5»/);
  assert.doesNotMatch(low, /Анна/, "имя официанта в мессенджер не уходит");
  assert.equal(rv.lowReviewAlert({ rating: 4 }), null);

  const hookId = (await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" })).json.hooks[0].id;
  await call("/webhooks", me.idToken, { tenantId: "w1", action: "update", hookId, events: ["order.closed", "review.created"] });
  await wait(300);
  await set("tenants/w1/sessions/s9", { status: "closed", closedAt: T(Date.now() - 86400e3), tableName: "9", employeeName: "Олег", orderItems: [] });
  await set("tenants/w1/reviews/r1", { sessionId: "s9", clientUid: "g1", guestName: "Пётр", rating: 2, text: "Долго ждали, звоните +7 900 123-45-67", createdAt: T(Date.now()) });
  const ev = await until(() => got.find((g) => g.json.type === "review.created"));
  assert.ok(ev, "событие отзыва пришло");
  assert.equal(ev.json.data.rating, 2);
  assert.equal(ev.json.data.table, "9");
  assert.ok(!ev.body.includes("Пётр") && !ev.body.includes("123-45-67"), ev.body);

  let r = await call("/guestReviews", me.idToken, { tenantId: "w1", action: "summary" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.equal(r.json.week.count, 1);
  assert.equal(r.json.week.low, 1);
  assert.equal(r.json.reviews[0].waiter, "Олег");
  assert.ok(!JSON.stringify(r.json).includes("Пётр"));
  r = await call("/guestReviews", me.idToken, { tenantId: "w1", action: "links", yandex: "https://evil.ru/", gis: "" });
  assert.equal(r.status, 400);
  r = await call("/guestReviews", me.idToken, { tenantId: "w1", action: "links", yandex: "https://yandex.ru/maps/org/kafe/1/", gis: "", askPublic: true });
  assert.equal(r.status, 200);
  assert.equal(r.json.links.yandex, "https://yandex.ru/maps/org/kafe/1/");
  assert.equal((await doc("tenants/w1/meta/venueProfile").get()).data().reviewLinks.askPublic, true);
  assert.equal((await call("/guestReviews", other.idToken, { tenantId: "w1", action: "summary" })).status, 403);
});

test("чужое заведение — 403; не больше 5 вебхуков; удаление", async () => {
  assert.equal((await call("/webhooks", other.idToken, { tenantId: "w1", action: "list" })).status, 403);
  const hookId = (await call("/webhooks", me.idToken, { tenantId: "w1", action: "list" })).json.hooks[0].id;
  assert.equal((await call("/webhooks", other.idToken, { tenantId: "w1", action: "delete", hookId })).status, 403);
  for (let i = 0; i < 4; i++) {
    const r = await call("/webhooks", me.idToken, { tenantId: "w1", action: "create", url: `${URL_()}?n=${i}`, events: ["shift.closed"] });
    assert.equal(r.status, 200, JSON.stringify(r.json));
  }
  assert.equal((await call("/webhooks", me.idToken, { tenantId: "w1", action: "create", url: `${URL_()}?n=9`, events: ["shift.closed"] })).status, 409);
  const r = await call("/webhooks", me.idToken, { tenantId: "w1", action: "delete", hookId });
  assert.equal(r.json.hooks.length, 4);
  // Клиент базы читать вебхуки (и секреты) не может.
  const db = await call("/db/get", me.idToken, { paths: [`webhooks/${r.json.hooks[0].id}`] });
  assert.equal(db.status, 403, "секреты вебхуков закрыты для клиентов");
});

(async () => {
  await new Promise((r) => recv.listen(0, "127.0.0.1", r));
  await wait(300);
  const sign = async (email) => {
    const made = (await call("/auth/signup", null, { email, password: "secret-123456" })).json;
    return made;
  };
  me = await sign("owner-w@test.ru");
  other = await sign("other-w@test.ru");
  let ok = 0;
  for (const [name, fn] of tests) {
    try { await fn(); ok++; } catch (e) { console.error("FAIL", name, e); process.exitCode = 1; }
  }
  console.log(`webhooks: ${ok} из ${tests.length} проверок`);
  process.exit(process.exitCode || 0);
})();
