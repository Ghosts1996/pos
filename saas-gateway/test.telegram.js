"use strict";
// Сценарии Telegram-ботов заведений на имитации Firestore и Telegram:
// изоляция заведений, привязка чатов, карточки доставки без ПДн, кнопки
// статусов, отчёты, сигналы, смены, страница адреса.
process.env.TELEGRAM_SECRET_KEY = "sim-key";
// Копия чеков бота — во временной папке, не в проекте.
const cacheDir = require("fs").mkdtempSync(require("path").join(require("os").tmpdir(), "tg-cache-"));
process.env.TELEGRAM_CACHE_DIR = cacheDir;
const assert = require("assert");
const { Readable } = require("stream");
const tgmod = require("./telegram.js");

// ---- мини-Firestore в памяти
const store = new Map(); // path -> data
class TS { constructor(ms) { this.ms = ms; } toMillis() { return this.ms; } toDate() { return new Date(this.ms); } }
const val = (v) => (v instanceof TS ? v.ms : v instanceof Date ? v.getTime() : v);
const listeners = [];
let reads = 0;
let closedReads = 0;
function docRef(p) {
  return {
    id: p.split("/").pop(), path: p,
    async get() { const d = store.get(p); return { exists: !!d, id: p.split("/").pop(), ref: docRef(p), data: () => (d ? { ...d } : undefined) }; },
    async set(d) { store.set(p, { ...d }); fire(); },
    async update(d) {
      if (!store.has(p)) throw new Error("no doc " + p);
      // «views.501» — вложенное поле, как в Firestore.
      const next = { ...store.get(p) };
      for (const [k, v] of Object.entries(d)) {
        const parts = k.split(".");
        let o = next;
        for (const part of parts.slice(0, -1)) { o[part] = { ...(o[part] || {}) }; o = o[part]; }
        o[parts[parts.length - 1]] = v;
      }
      store.set(p, next); fire();
    },
    async delete() { store.delete(p); fire(); },
    collection: (c) => colRef(`${p}/${c}`),
    onSnapshot(cb) {
      const l = { doc: p, cb, last: undefined, active: true };
      listeners.push(l);
      run(l);
      return () => { l.active = false; };
    },
  };
}
function colRef(p, filters = []) {
  const q = {
    doc: (id) => docRef(`${p}/${id || Math.random().toString(36).slice(2)}`),
    where: (f, op, v) => colRef(p, [...filters, [f, op, v]]),
    orderBy: () => q, limit: () => q,
    async get(fromListener = false) {
      const docs = [...store.entries()].filter(([k]) => k.startsWith(p + "/") && !k.slice(p.length + 1).includes("/"))
        .filter(([, d]) => filters.every(([f, op, v]) => {
          const a = val(d[f]); const b = val(v);
          return op === "==" ? a === b : op === ">=" ? a >= b : op === "<" ? a < b : op === ">" ? a > b : true;
        }))
        .map(([k, d]) => ({ id: k.split("/").pop(), ref: docRef(k), data: () => ({ ...d }) }));
      // Чтения чеков по closedAt запросом (не подпиской) — для проверки копии.
      if (!fromListener && p.endsWith("/sessions") && filters.some(([f]) => f === "closedAt")) closedReads += Math.max(1, docs.length);
      return { docs, size: docs.length };
    },
    onSnapshot(cb) {
      const l = { q, cb, seen: new Map(), active: true };
      listeners.push(l);
      run(l);
      return () => { l.active = false; };
    },
  };
  return q;
}
async function run(l) {
  if (l.doc) {
    const d = store.get(l.doc);
    const now = d ? JSON.stringify(d) : null;
    if (now === l.last) return;
    l.last = now;
    reads++;
    return l.cb({ exists: !!d, id: l.doc.split("/").pop(), data: () => (d ? { ...d } : undefined) });
  }
  const snap = await l.q.get(true);
  const now = new Map(snap.docs.map((d) => [d.id, JSON.stringify(d.data())]));
  const changes = [];
  for (const d of snap.docs) {
    if (!l.seen.has(d.id)) changes.push({ type: "added", doc: d });
    else if (l.seen.get(d.id) !== now.get(d.id)) changes.push({ type: "modified", doc: d });
  }
  for (const id of l.seen.keys()) if (!now.has(id)) changes.push({ type: "removed", doc: { id, data: () => ({}) } });
  l.seen = now;
  reads += changes.length;
  // Как в Firestore: первый снимок приходит всегда, даже пустой.
  if (changes.length || !l.started) { l.started = true; l.cb({ docChanges: () => changes, docs: snap.docs }); }
}
let firing = false;
function fire() { if (firing) return; firing = true; setImmediate(() => { firing = false; listeners.filter((l) => l.active).forEach(run); }); }
const db = () => ({
  collection: (c) => colRef(c),
  async runTransaction(fn) {
    const tx = { get: (r) => r.get(), update: (r, d) => r.update(d), set: (r, d) => r.set(d), delete: (r) => r.delete() };
    return fn(tx);
  },
});
const admin = { firestore: { Timestamp: { now: () => new TS(Date.now()), fromMillis: (ms) => new TS(ms) }, FieldValue: { serverTimestamp: () => new Date() } } };

// ---- мини-Telegram
const sent = [];
const revokedTokens = new Set();
let msgId = 100;
const fetchImpl = async (url, opts) => {
  const [, token, method] = url.match(/bot([^/]+)\/(\w+)$/);
  const raw = JSON.parse(opts.body);
  // Сообщения с оформлением проверяем по тексту без тегов; разметка — в body.html.
  const body = raw.parse_mode === "HTML"
    ? { ...raw, html: raw.text, text: String(raw.text || "").replace(/<[^>]+>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&") }
    : raw;
  sent.push({ token, method, body });
  if (revokedTokens.has(token) && method === "sendMessage") return { json: async () => ({ ok: false, error_code: 401, description: "Unauthorized" }) };
  if (method === "getMe") {
    const k = token.slice(0, 3);
    const [id, username] = { 111: [111, "venue_a_bot"], 222: [222, "venue_b_bot"] }[k] || [Number(k), `bot${k}_bot`];
    return { json: async () => ({ ok: true, result: { id, username } }) };
  }
  // Группа -900 — с «Темами»: бот заводит разделы.
  if (method === "getChat") return { json: async () => ({ ok: true, result: { id: raw.chat_id, type: "supergroup", is_forum: raw.chat_id === -900 } }) };
  if (method === "createForumTopic") return { json: async () => ({ ok: true, result: { message_thread_id: ++msgId, name: raw.name } }) };
  return { json: async () => ({ ok: true, result: { message_id: ++msgId } }) };
};

class HttpError extends Error { constructor(s, m) { super(m); this.status = s; } }
const mkReq = (body, headers = {}, url = "/") => { const r = Readable.from([Buffer.from(JSON.stringify(body))]); r.headers = { authorization: "Bearer x", ...headers }; r.url = url; return r; };
const mkRes = () => { const r = { code: 0, body: null, headers: {}, writeHead(c, h) { r.code = c; r.headers = h || {}; }, end(b) { r.body = b; } }; return r; };
const deps = {
  db, admin,
  // admin2 — администратор только точки C2 сети.
  verifyAuth: async (req) => ({ uid: req.headers.authorization === "Bearer admin2" ? "admin2" : "owner1" }),
  parseJsonBody: async (req) => { let s = ""; for await (const c of req) s += c; return JSON.parse(s); },
  readBody: async (req) => { let s = ""; for await (const c of req) s += c; return s; },
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  HttpError,
  requireTenantRole: async (t, uid) => { if (uid !== "owner1" && !(uid === "admin2" && t === "C2")) throw new HttpError(403, "no"); },
  publicUrl: "https://pii.zalpos.ru/saas",
  fetchImpl,
};
const tg = tgmod.createTelegram(deps);
const tick = () => new Promise((r) => setTimeout(r, 30));

// ---- выручка как Z-отчёт кассы: продажи по закрытию, возвраты по дню возврата
{
  const assert = require("assert");
  const day = (h) => Date.UTC(2026, 9, 24, h);
  const item = (price) => [{ name: "Чай", price, qty: 1 }];
  const all = [
    { id: "a", status: "closed", closedAt: day(10), orderItems: item(500), paymentCash: 500 },
    // Вчерашний чек, возвращённый сегодня: вчера — продажа, сегодня — возврат.
    { id: "b", status: "closed", closedAt: day(10) - 86400000, refunded: true, refundedAt: day(11), orderItems: item(300), paymentCash: 300 },
    // Сегодня продали и сегодня вернули — в продажах и в возвратах, выручка 0.
    { id: "c", status: "closed", closedAt: day(12), refunded: true, refundedAt: day(13), orderItems: item(200), paymentCard: 200 },
    // Старый чек без даты возврата — возврат в день закрытия.
    { id: "d", status: "closed", closedAt: day(14), refunded: true, orderItems: item(100), paymentCash: 100 },
    { id: "e", status: "cancelled", closedAt: day(15), orderItems: item(999) },
  ];
  const today = tgmod.salesStats(all, true, { from: day(6), to: day(6) + 86400000 });
  assert.strictEqual(today.checks, 3, "продажи сегодня: a, c, d");
  assert.strictEqual(today.gross, 800);
  assert.strictEqual(today.refunds, 3, "возвраты сегодня: b, c, d");
  assert.strictEqual(today.refundSum, 600);
  assert.strictEqual(today.revenue, 200, "выручка = продажи − возвраты");
  assert.deepStrictEqual([...today.items.entries()], [["Чай", 500]], "в топе — только невозвращённое");
  const yesterday = tgmod.salesStats(all, true, { from: day(6) - 86400000, to: day(6) });
  assert.strictEqual(yesterday.revenue, 300, "вчера не переписывается возвратом сегодня");
  assert.strictEqual(yesterday.refunds, 0);
  // Вернули одно блюдо из чека на 500: чек разделён на 350 и 150 — продажа одна.
  const part = tgmod.salesStats([
    { id: "a", status: "closed", closedAt: day(10), orderItems: item(350), paymentCash: 350, orderType: "takeaway" },
    { id: "a2", status: "closed", closedAt: day(10), refunded: true, refundedAt: day(11), refundOf: "a", orderItems: item(150), paymentCash: 150, orderType: "takeaway" },
  ], true, { from: day(6), to: day(6) + 86400000 });
  assert.deepStrictEqual([part.checks, part.takeaway, part.gross, part.refunds, part.refundSum, part.revenue], [1, 1, 500, 1, 150, 350]);
}

(async () => {
  store.set("tenants/A", { name: "Кафе А", timezone: "Europe/Moscow" });
  store.set("tenants/B", { name: "Бар Б", timezone: "Europe/Moscow" });
  store.set("tenants/A/tables/t1", { name: "Стол 1", activeSessionIds: ["x"] });
  store.set("tenants/A/tables/t2", { name: "Стол 2", activeSessionIds: [] });
  tg.start();

  // Подключение ботов двух заведений
  let res = mkRes();
  await tg.handleSetup(mkReq({ tenantId: "A", token: "111111:" + "a".repeat(35) }), res);
  assert.equal(res.code, 200); assert.equal(res.body.username, "venue_a_bot");
  const cfgA = store.get("telegramBots/A");
  assert.ok(cfgA.tokenEnc.startsWith("v1:") && !cfgA.tokenEnc.includes("aaaa"), "токен зашифрован");
  res = mkRes();
  await tg.handleSetup(mkReq({ tenantId: "B", token: "222222:" + "b".repeat(35) }), res);
  res = mkRes();
  await assert.rejects(tg.handleSetup(mkReq({ tenantId: "B", token: "111111:" + "c".repeat(35) }), res), /уже подключён к другому/);
  await tick();

  // Хук с чужим секретом — 403
  res = mkRes();
  await tg.handleHook(mkReq({ message: {} }, { "x-telegram-bot-api-secret-token": store.get("telegramBots/B").hookSecret }), res, "A");
  assert.equal(res.code, 403, "секрет заведения Б не пускает в бота А");

  // Без списка «Кто управляет ботом» ссылку привязки не выдаём
  res = mkRes();
  await assert.rejects(tg.handleLinkCode(mkReq({ tenantId: "A", kind: "owner" }), res), /Telegram ID/);
  // Неверный ID — понятная ошибка
  await assert.rejects(tg.handleAccess(mkReq({ tenantId: "A", allowed: [{ id: "олег", role: "owner" }] }), mkRes()), /не Telegram ID/);
  // Владелец А вписывает свой ID и ID повара
  res = mkRes();
  await tg.handleAccess(mkReq({ tenantId: "A", allowed: [{ id: "501", name: "Олег", role: "owner" }, { id: 601, name: "Повар", role: "staff" }, { id: "501", role: "staff" }] }), res);
  assert.deepEqual(res.body.allowed, [{ id: 501, name: "Олег", role: "owner" }, { id: 601, name: "Повар", role: "staff" }], "повтор ID отброшен");
  await tick();

  // Владелец А привязывает личный чат и группу
  res = mkRes();
  await tg.handleLinkCode(mkReq({ tenantId: "A", kind: "owner" }), res);
  const ownerCode = res.body.link.split("start=")[1];
  res = mkRes();
  await tg.handleLinkCode(mkReq({ tenantId: "A", kind: "staff" }), res);
  const staffCode = res.body.link.split("startgroup=")[1];
  const hookA = (update) => tg.handleHook(mkReq(update, { "x-telegram-bot-api-secret-token": store.get("telegramBots/A").hookSecret }), mkRes(), "A");
  // Пересланная ссылка не сработает у чужого: его ID нет в списке
  sent.length = 0;
  await hookA({ message: { chat: { id: 502, type: "private", first_name: "Чужой" }, from: { id: 502 }, text: `/start ${ownerCode}` } });
  assert.ok(sent.some((m) => m.body.chat_id === 502 && /Ваш Telegram ID: 502/.test(m.body.text)), "чужому — его ID и как получить доступ");
  // Сотрудник из списка не может подключить группу
  await hookA({ message: { chat: { id: -901, type: "supergroup", title: "Левая" }, from: { id: 601 }, text: `/start@venue_a_bot ${staffCode}` } });
  await hookA({ message: { chat: { id: 501, type: "private", first_name: "Олег" }, from: { id: 501 }, text: `/start ${ownerCode}` } });
  await hookA({ message: { chat: { id: -900, type: "supergroup", title: "Кухня А" }, from: { id: 501 }, text: `/start@venue_a_bot ${staffCode}` } });
  await tick();
  assert.deepEqual(store.get("telegramBots/A").ownerChats, [{ id: 501, name: "" }], "имя из Telegram не храним");
  assert.equal(store.get("telegramBots/A").staffChat.id, -900);
  // Код А не работает в боте Б
  const hookB = (update) => tg.handleHook(mkReq(update, { "x-telegram-bot-api-secret-token": store.get("telegramBots/B").hookSecret }), mkRes(), "B");
  res = mkRes();
  await tg.handleLinkCode(mkReq({ tenantId: "A", kind: "owner" }), res);
  await hookB({ message: { chat: { id: 777, type: "private" }, from: { id: 777 }, text: `/start ${res.body.link.split("start=")[1]}` } });
  assert.equal((store.get("telegramBots/B").ownerChats || []).length, 0, "код заведения А не привязывает чат к Б");

  // Новый заказ доставки в А → карточка в группу А без ПДн
  sent.length = 0;
  store.set("tenants/A/sessions/s1abcd", { tableId: "takeaway", status: "active", orderType: "delivery", deliveryStatus: "new",
    guestTag: "Иван", customerPhone: "+79001112233", deliveryAddress: "ул. Ленина 1", orderItems: [{ name: "Пицца", price: 500, qty: 2 }], startTime: new Date() });
  fire(); await tick(); await tick();
  const card = sent.find((m) => m.method === "sendMessage" && m.body.chat_id === -900);
  assert.ok(card, "карточка ушла в группу А");
  assert.ok(!/Иван|\+7900|Ленина/.test(card.body.text), "в карточке нет ПДн гостя");
  assert.ok(card.token.startsWith("111"), "карточка отправлена ботом А");
  assert.equal(card.body.reply_markup.inline_keyboard[0][0].callback_data, "s:s1abcd:accepted");
  // Группа с темами: разделы созданы, доставка — в «Доставки».
  const topics = store.get("telegramBots/A").staffChat.topics;
  assert.ok(topics && topics.kitchen && topics.orders && topics.bookings && topics.cash, `темы не созданы: ${JSON.stringify(topics)}`);
  assert.ok(!topics.pickup && !topics.delivery, "старых тем «Доставки»/«Самовывоз» быть не должно");
  assert.equal(card.body.message_thread_id, topics.orders, "карточка не в теме «Доставка и самовывоз»");
  assert.match(card.body.text, /🛵 ДОСТАВКА · №/, "в карточке понятно, что это доставка");
  // Бронь — в тему «Брони»: дата, время, стол, гостей; без имени и телефона.
  {
    sent.length = 0;
    store.set("tenants/A/reservations/b1", { status: "new", guestName: "Мария", phone: "+79005556677", comment: "у окна, Мария",
      tableId: "t5", tableName: "5", guestsCount: 4, durationMinutes: 120, startTime: new TS(Date.now() + 3 * 3600 * 1000) });
    fire(); await tick(); await tick();
    const bk = sent.filter((m) => m.method === "sendMessage" && m.body.message_thread_id === topics.bookings);
    assert.equal(bk.length, 1, "нет сообщения о брони в теме «Брони»: " + JSON.stringify(sent.map((m) => m.body.text)));
    assert.match(bk[0].body.text, /Новая бронь[\s\S]*Стол: 5\nГостей: 4/);
    assert.ok(!/Мария|7900|окна/.test(bk[0].body.text), "в теме брони нет данных гостя");
    assert.match(bk[0].body.text, /Позвоните гостю и подтвердите бронь/);
    const kb = bk[0].body.reply_markup.inline_keyboard;
    assert.equal(kb[0][0].callback_data, "bk:b1", "кнопка «Подтвердить бронь»");
    assert.equal(kb[0][0].style, "success", "«Подтвердить» — зелёная");
    const gUrl = kb[0][1].url;
    assert.match(gUrl, /\/bookingGuest\?t=A&r=b1&e=\d+&k=[0-9a-f]{32}$/);
    assert.ok(!/Мария|7900/.test(gUrl), "в ссылке нет данных гостя");
    // Страница гостя брони — имя и телефон, «Позвонить гостю».
    let pr = mkRes();
    await tg.handleBooking({ url: gUrl.replace(/^https?:\/\/[^/]+(\/saas)?/, "") }, pr);
    assert.equal(pr.code, 200);
    assert.match(String(pr.body), /Мария[\s\S]*\+79005556677[\s\S]*Позвонить гостю/);
    pr = mkRes();
    await tg.handleBooking({ url: gUrl.replace(/^https?:\/\/[^/]+(\/saas)?/, "").replace("r=b1", "r=b2") }, pr);
    assert.equal(pr.code, 403, "чужая бронь по той же подписи — нельзя");
    sent.length = 0;
    store.set("tenants/A/reservations/b1", { ...store.get("tenants/A/reservations/b1"), status: "confirmed" });
    fire(); await tick(); await tick();
    assert.ok(sent.some((m) => m.body.message_thread_id === topics.bookings && /Бронь подтверждена/.test(m.body.text || "")), "нет «подтверждена»");
    sent.length = 0;
    store.set("tenants/A/reservations/b1", { ...store.get("tenants/A/reservations/b1"), status: "cancelled", prepaidTotal: 1500 });
    fire(); await tick(); await tick();
    assert.ok(sent.some((m) => m.body.message_thread_id === topics.bookings && /Предоплата: 1\s?500[\s\S]*Верните её/.test(m.body.text || "")), "отменили бронь с предоплатой — напомнить: " + JSON.stringify(sent.map((m) => m.body.text)));
  }
  // Смену кассы закрыли Z-отчётом — итоги смены сразу владельцу и в тему
  // «Касса и отчёты»; утренние итоги за эти сутки не дублируются.
  {
    sent.length = 0;
    const opened = Date.now() - 3 * 3600 * 1000;
    store.set("tenants/A/sessions/zs1", { tableId: "t1", tableName: "1", status: "closed", closedAt: new TS(Date.now() - 3600 * 1000),
      orderItems: [{ name: "Кофе", price: 250, qty: 2 }], paymentCash: 500 });
    store.set("tenants/A/sessions/zs0", { tableId: "t1", tableName: "1", status: "closed", closedAt: new TS(opened - 3600 * 1000),
      orderItems: [{ name: "Чай", price: 999, qty: 1 }], paymentCash: 999 });
    store.set("tenants/A/shifts/z7", { status: "closed", zNumber: 7, openedAt: new TS(opened), closedAt: new TS(Date.now()) });
    fire(); await tick(); await tick(); await tick();
    const toOwner = sent.filter((m) => m.method === "sendMessage" && m.body.chat_id === 501 && /итоги смены · /.test(m.body.text || ""));
    assert.equal(toOwner.length, 1, "итоги смены не пришли владельцу: " + JSON.stringify(sent.map((m) => m.body.text)));
    assert.match(toOwner[0].body.text, /К оплате: 500 ₽\nОплачено картой: 0 ₽\nОплачено наличными: 500 ₽/);
    assert.ok(!/Чай/.test(toOwner[0].body.text), "чек до открытия смены попал в итоги смены");
    assert.ok(sent.some((m) => m.body.chat_id === -900 && m.body.message_thread_id === topics.cash && /итоги смены · /.test(m.body.text || "")), "нет итогов в «Касса и отчёты»");
    assert.ok(store.get("telegramBots/A").lastSummaryDay, "утренние итоги за эти сутки не отмечены");
    // Повторный снимок той же смены — второй раз не шлём.
    sent.length = 0;
    store.set("tenants/A/shifts/z7", { ...store.get("tenants/A/shifts/z7"), note: "x" });
    fire(); await tick(); await tick();
    assert.ok(!sent.some((m) => /итоги смены/.test(m.body.text || "")), "итоги смены повторились");
    store.delete("tenants/A/sessions/zs1"); store.delete("tenants/A/sessions/zs0"); store.delete("tenants/A/shifts/z7");
    fire(); await tick();
  }
  // Новая позиция за столом — в «Кухню», напиток — в «Бар»; старое не повторяется.
  sent.length = 0;
  store.set("tenants/A/sessions/h1", { tableId: "t5", tableName: "5", status: "active", orderItems: [{ menuItemId: "m1", name: "Борщ", price: 400, qty: 1, kind: "kitchen" }], startTime: new Date() });
  fire(); await tick(); await tick();
  store.set("tenants/A/sessions/h1", { ...store.get("tenants/A/sessions/h1"), orderItems: [
    { menuItemId: "m1", name: "Борщ", price: 400, qty: 2, kind: "kitchen", note: "без сметаны" },
    { menuItemId: "m2", name: "Морс", price: 150, qty: 1, kind: "bar" },
    { menuItemId: "timecafe", name: "Время в тайм-кафе", price: 300, qty: 1 }] });
  fire(); await tick(); await tick();
  const kitchen = sent.filter((m) => m.method === "sendMessage" && m.body.message_thread_id === topics.kitchen);
  const bar = sent.filter((m) => m.method === "sendMessage" && m.body.message_thread_id === topics.bar);
  assert.ok(kitchen.some((m) => /Стол «5»/.test(m.body.text) && /Борщ ×1/.test(m.body.text) && /без сметаны/.test(m.body.text)), "кухня не получила добавку");
  assert.ok(bar.some((m) => /Морс ×1/.test(m.body.text)), "бар не получил напиток");
  assert.ok(!sent.some((m) => /тайм-кафе/.test(m.body.text || "")), "время ушло на кухню");
  // Скриншот владельца 20.11.2026: в «Кухне» было «🆕 <b>Стол «VIP 1»</b>» — теги видны.
  // Заголовок жирный настоящей разметкой, экранированных тегов нет.
  const kMsg = kitchen.find((m) => /без сметаны/.test(m.body.text));
  assert.equal(kMsg.body.parse_mode, "HTML");
  assert.equal(kMsg.body.html, "<b>🆕 Стол «5»</b>\n• Борщ ×1 — без сметаны");
  assert.ok(!sent.some((m) => /&lt;\/?[bi]&gt;/.test(m.body.html || "")), "в чат ушли теги текстом");
  assert.ok(sent.every((m) => m.body.chat_id !== 777), "в чаты Б ничего не ушло");

  // Человек из группы, которого нет в списке, кнопку нажать не может
  sent.length = 0;
  await hookA({ callback_query: { id: "q0", from: { id: 700, first_name: "Гость группы" }, data: "s:s1abcd:accepted", message: { chat: { id: -900 }, message_id: 101 } } });
  assert.equal(store.get("tenants/A/sessions/s1abcd").deliveryStatus, "new", "чужое нажатие не меняет статус");
  const denied = sent.find((m) => m.method === "answerCallbackQuery");
  assert.ok(denied.body.show_alert && /700/.test(denied.body.text), "чужому — его ID во всплывающем окне");
  // Кнопка «Принять» из группы → статус в базе
  await hookA({ callback_query: { id: "q1", from: { id: 601, first_name: "Повар" }, data: "s:s1abcd:accepted", message: { chat: { id: -900 }, message_id: 101 } } });
  assert.equal(store.get("tenants/A/sessions/s1abcd").deliveryStatus, "accepted");
  // Повторное нажатие того же шага не проходит
  await hookA({ callback_query: { id: "q2", from: { id: 601, first_name: "Повар" }, data: "s:s1abcd:accepted", message: { chat: { id: -900 }, message_id: 101 } } });
  assert.equal(store.get("tenants/A/sessions/s1abcd").deliveryStatus, "accepted");
  const ans = sent.filter((m) => m.method === "answerCallbackQuery").pop();
  assert.match(ans.body.text, /уже/);
  // Кнопка из чужого чата — нет доступа
  await hookA({ callback_query: { id: "q3", from: { id: 601 }, data: "s:s1abcd:cooking", message: { chat: { id: 12345 }, message_id: 101 } } });
  // «Подтвердить бронь» из темы «Брони»: только люди из списка, повтор не ломает.
  store.set("tenants/A/reservations/b7", { status: "new", tableName: "7", guestsCount: 2, startTime: new TS(Date.now() + 5 * 3600 * 1000) });
  await hookA({ callback_query: { id: "bk0", from: { id: 700 }, data: "bk:b7", message: { chat: { id: -900 }, message_id: 150 } } });
  assert.equal(store.get("tenants/A/reservations/b7").status, "new", "посторонний не подтверждает бронь");
  await hookA({ callback_query: { id: "bk1", from: { id: 601 }, data: "bk:b7", message: { chat: { id: -900 }, message_id: 150 } } });
  assert.equal(store.get("tenants/A/reservations/b7").status, "confirmed", "бронь подтверждена из бота");
  assert.equal(store.get("tenants/A/reservations/b7").confirmedVia, "bot");
  await hookA({ callback_query: { id: "bk2", from: { id: 601 }, data: "bk:b7", message: { chat: { id: -900 }, message_id: 150 } } });
  assert.ok(sent.some((m) => m.method === "answerCallbackQuery" && /уже подтверждена/.test(m.body.text || "")), "повторное нажатие — «уже подтверждена»");
  assert.equal(store.get("tenants/A/sessions/s1abcd").deliveryStatus, "accepted");
  await tick(); await tick();
  assert.ok(sent.some((m) => m.method === "editMessageText" && /Принят/.test(m.body.text)), "карточка обновилась");

  // Отчёт «Посадка» владельцу А
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "🪑 Посадка" } });
  const rep = sent.find((m) => m.method === "sendMessage" && m.body.chat_id === 501);
  assert.match(rep.body.text, /занято 1 из 2/);

  // Выручка: те же цифры, что X-отчёт кассы. Чек пробит только что, а часы
  // кассы спешат на 2 минуты — он всё равно в отчёте. Отменённая доставка
  // выручкой не считается.
  const nowMs = Date.now();
  store.set("tenants/A/meta/shiftState", { openShiftId: "sh1" });
  store.set("tenants/A/shifts/sh1", { status: "open", openedAt: new TS(nowMs - 3600000) });
  store.set("tenants/A/sessions/paid1", { status: "closed", tableId: "t2", closedAt: new TS(nowMs + 120000),
    orderItems: [{ name: "чаша", price: 500, qty: 8 }], paymentCard: 1500, paymentCash: 2500 });
  store.set("tenants/A/sessions/cxl1", { status: "cancelled", tableId: "takeaway", orderType: "delivery", deliveryStatus: "cancelled",
    closedAt: new TS(nowMs - 60000), orderItems: [{ name: "Пицца", price: 700, qty: 1 }] });
  // Чеки приходят в копию на сервере подпиской.
  fire(); await tick();
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "💰 Выручка сегодня" } });
  const revText = sent.find((m) => m.body.chat_id === 501).body.text;
  assert.match(revText, /Кафе А/, "видно, какое заведение");
  assert.match(revText, /Оплачено \(закрытые чеки\): 4\s000 ₽/);
  assert.match(revText, /Всего с открытыми: /);
  assert.match(revText, /Чеков закрыто: 1/);
  assert.match(revText, /Наличные 2\s500 ₽ · карта 1\s500 ₽/);
  // Смена с прошлого дня (тест около полуночи) — с датой: «с 24.10 23:15».
  assert.match(revText, /Смена кассы с (\d\d\.\d\d )?\d\d:\d\d: 4\s000 ₽ · чеков 1/);
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "🧾 Средний чек" } });
  assert.match(sent.find((m) => m.body.chat_id === 501).body.text, /Средний чек сегодня: 4\s000 ₽ \(1 чек\.\)/);
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "🍽 Кухня · Бар · Кальяны" } });
  assert.match(sent.find((m) => m.body.chat_id === 501).body.text, /Кухня: 4\s000 ₽ · 100%/);
  for (const k of ["meta/shiftState", "shifts/sh1", "sessions/paid1", "sessions/cxl1"]) store.delete(`tenants/A/${k}`);
  fire(); await tick();
  // Посторонний в личке бота А отчёт не получит, а сотрудник из списка — тоже
  sent.length = 0;
  await hookA({ message: { chat: { id: 999, type: "private" }, from: { id: 999 }, text: "💰 Выручка сегодня" } });
  assert.ok(!/Выручка/.test(sent[0].body.text) && /999/.test(sent[0].body.text), "посторонний не видит выручку, видит свой ID");
  sent.length = 0;
  await hookA({ message: { chat: { id: 601, type: "private" }, from: { id: 601 }, text: "💰 Выручка сегодня" } });
  assert.ok(/сотрудников/.test(sent[0].body.text), "сотруднику отчёты не положены");
  // /id — любому, свой ID
  sent.length = 0;
  await hookA({ message: { chat: { id: 888, type: "private" }, from: { id: 888 }, text: "/id" } });
  assert.match(sent[0].body.text, /Ваш Telegram ID: 888/);

  // Закрытие заказа → карточка закрыта
  sent.length = 0;
  store.set("tenants/A/sessions/s1abcd", { ...store.get("tenants/A/sessions/s1abcd"), status: "closed" });
  fire(); await tick(); await tick();
  assert.ok(sent.some((m) => /закрыт на кассе/.test(m.body.text || "")));
  assert.ok(!store.has("telegramBots/A/cards/s1abcd"));
  // Сигнал журнала и начало смены — владельцу А
  sent.length = 0;
  store.set("tenants/A/employees/e1", { name: "Анна", position: "waiter" });
  await new Promise((r) => setTimeout(r, 5));
  store.set("tenants/A/meta/cameras", { cameras: [{ name: "Касса", pattern: "" }] });
  store.set("tenants/A/auditLog/a1", { action: "closed_without_payment", tableName: "Стол 1", amount: 1500, employeeName: "Анна", details: { reason: "ушли" }, createdAt: new TS(Date.now()) });
  store.set("tenants/A/staffShifts/sh1", { employeeId: "e1", employeeName: "Анна", status: "open", startedAt: new TS(Date.now()) });
  fire(); await tick(); await tick();
  assert.ok(sent.some((m) => m.body.chat_id === 501 && /закрыт без оплаты на 1\s500.*— официант/.test(m.body.text)), "сигнал о закрытии без оплаты — с должностью");
  const shiftMsg = sent.find((m) => m.body.chat_id === 501 && /Начал смену: официант в/.test(m.body.text));
  assert.ok(shiftMsg, "начало смены — должность вместо имени");
  assert.ok(sent.every((m) => !JSON.stringify(m.body).includes("Анна")), "имени сотрудника в Telegram нет");
  // «👤 Кто» — имя на странице нашего сервера по подписанной ссылке.
  const whoLink = shiftMsg.body.reply_markup.inline_keyboard[0][0].url;
  res = mkRes();
  await tg.handleWho({ url: whoLink.replace(/^https?:\/\/[^/]+(\/saas)?/, "") }, res);
  assert.equal(res.code, 200); assert.match(res.body, /Анна/); assert.match(res.body, /официант/);
  res = mkRes();
  await tg.handleWho({ url: whoLink.replace(/^https?:\/\/[^/]+(\/saas)?/, "").replace("t=A", "t=B") }, res);
  assert.equal(res.code, 403, "ссылка заведения А не открывает данные Б");
  const alertMsg = sent.find((m) => m.body.chat_id === 501 && /без оплаты/.test(m.body.text));
  res = mkRes();
  await tg.handleWho({ url: alertMsg.body.reply_markup.inline_keyboard[0][0].url.replace(/^https?:\/\/[^/]+(\/saas)?/, "") }, res);
  assert.equal(res.code, 200); assert.match(res.body, /<span>Сотрудник<\/span>[\s\S]*?class="name">Анна</);
  assert.match(res.body, /Zal<em>POS<\/em>/, "страница — в стиле ZalPOS");
  // «🎥 Момент» — рядом с «Кто», если у точки есть камеры: страница сервера
  // открывает кассу (zalpos://moment); в Telegram только номера, без имён и видео.
  const momentBtn = alertMsg.body.reply_markup.inline_keyboard[0][1];
  assert.equal(momentBtn.text, "🎥 Момент");
  assert.match(momentBtn.url, /\/staffMoment\?t=A&id=a1&e=\d+&k=[0-9a-f]{32}$/);
  assert.ok(!/rtsp|Анна|starttime/i.test(momentBtn.url), "в ссылке нет видео, имён и времени записи");
  res = mkRes();
  await tg.handleMoment({ url: momentBtn.url.replace(/^https?:\/\/[^/]+(\/saas)?/, "") }, res);
  assert.equal(res.code, 200);
  assert.match(res.body, /intent:\/\/moment\?t=A&amp;a=a1#Intent;scheme=zalpos;package=com\.hookahpossaas;S\.browser_fallback_url=/);
  assert.match(res.body, /zalpos:\/\/moment\?t=A&amp;a=a1/);
  assert.match(res.body, /закрыт без оплаты/);
  assert.ok(!/Анна/.test(res.body), "на странице момента имени нет");
  res = mkRes();
  await tg.handleMoment({ url: momentBtn.url.replace(/^https?:\/\/[^/]+(\/saas)?/, "").replace("id=a1", "id=a2") }, res);
  assert.equal(res.code, 403, "подпись не подходит к другому событию");
  res = mkRes();
  await tg.handleMoment({ url: momentBtn.url.replace(/^https?:\/\/[^/]+(\/saas)?/, "") + "&nf=1" }, res);
  assert.match(res.body, /Касса не открылась/);
  // Официальное приложение камеры: открывает касса, а без кассы — страница в магазине.
  const camsWas = store.get("tenants/A/meta/cameras");
  store.set("tenants/A/meta/cameras", { cameras: [{ name: "Бар", vendor: "tapo" }, { name: "Зал", vendor: "Tapo" }, { name: "Вход", vendor: "custom" }] });
  const momentUrl = momentBtn.url.replace(/^https?:\/\/[^/]+(\/saas)?/, "");
  res = mkRes();
  await tg.handleMoment({ url: momentUrl }, res);
  assert.equal(res.body.match(/Открыть приложение Tapo/g).length, 1, "одно приложение — одна кнопка");
  assert.match(res.body, /intent:\/\/moment\?t=A&amp;a=a1&amp;v=tapo#Intent;scheme=zalpos;package=com\.hookahpossaas/);
  assert.ok(!/rtsp|Бар|Зал/.test(res.body), "ни адресов камер, ни их названий");
  res = mkRes();
  await tg.handleMoment({ url: momentUrl + "&nf=1" }, res);
  assert.match(res.body, /play\.google\.com\/store\/apps\/details\?id=com\.tplink\.iot/);
  store.set("tenants/A/meta/cameras", camsWas);
  const dartApps = require("fs").readFileSync(require("path").join(__dirname, "../lib/services/camera_app_launcher.dart"), "utf8");
  const inDart = Object.fromEntries([...dartApps.matchAll(/'([\w-]+)': CameraOfficialApp\('([^']+)', '([^']+)'\)/g)].map((m) => [m[1], [m[2], m[3]]]));
  assert.deepEqual(require("./telegram").CAMERA_APPS, inDart, "список приложений камер — как в кассе");
  // Отчёт «Текущая смена» — должности и ссылка, без имён.
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "👥 Текущая смена" } });
  const team = sent.find((m) => m.method === "sendMessage" && m.body.chat_id === 501);
  assert.ok(/официант/.test(team.body.text) && /staffWho/.test(team.body.text) && !/Анна/.test(team.body.text), "смена без имён");
  // Курьер из группы: кнопки — должность и время смены, в карточке — без имени.
  store.set("tenants/A/sessions/s2zzzz", { tableId: "takeaway", status: "active", orderType: "delivery", deliveryStatus: "cooking",
    orderItems: [{ name: "Суп", price: 300, qty: 1 }], startTime: new Date() });
  fire(); await tick(); await tick();
  sent.length = 0;
  await hookA({ callback_query: { id: "c1", from: { id: 601, first_name: "Повар" }, data: "c:s2zzzz", message: { chat: { id: -900 }, message_id: 105 } } });
  const kb = sent.find((m) => m.method === "editMessageReplyMarkup");
  assert.ok(kb && /официант/.test(JSON.stringify(kb.body)) && !/Анна/.test(JSON.stringify(kb.body)), "в кнопках курьера нет имён");
  await hookA({ callback_query: { id: "c2", from: { id: 601, first_name: "Повар" }, data: "k:s2zzzz:e1", message: { chat: { id: -900 }, message_id: 105 } } });
  await tick(); await tick();
  assert.equal(store.get("tenants/A/sessions/s2zzzz").courierSet, true, "отметка «курьер назначен»");
  assert.ok(sent.some((m) => /Курьер назначен/.test(m.body.text || "")), "карточка: курьер назначен");
  assert.ok(sent.every((m) => !JSON.stringify(m.body).includes("Анна")), "имени курьера в Telegram нет");
  // ================= Курьеры приложения и цена доставки в карточке
  {
    const assigned = [];
    tg.setCourierApi({
      onShiftFor: async () => [{ id: "cr1", no: 3, busy: 1 }],
      assignFromBot: async (t, sid, cid) => {
        assigned.push([t, sid, cid]);
        store.set(`tenants/${t}/sessions/${sid}`, { ...store.get(`tenants/${t}/sessions/${sid}`), courierId: cid, courierNo: 3, courierStage: "toVenue", courierSet: true });
      },
    });
    store.set("tenants/A/sessions/s3cour", { tableId: "takeaway", status: "active", orderType: "delivery", deliveryStatus: "cooking", orderNo: 31,
      orderItems: [{ name: "Суп", price: 300, qty: 2 }, { menuItemId: "zalpos_delivery", name: "Доставка · Центр", price: 150, qty: 1, noPromo: true, kind: "kitchen", ready: 1 }],
      delivery: { fee: 150, zoneName: "Центр", etaMin: 45 }, startTime: new Date() });
    sent.length = 0;
    fire(); await tick(); await tick();
    const card = sent.find((m) => m.method === "sendMessage" && /№31/.test(m.body.text || ""));
    assert.ok(card, "карточка заказа с доставкой");
    assert.match(card.body.text, /Позиций: 2 · 750/, "доставка в сумме один раз, но не в числе позиций");
    assert.match(card.body.text, /🛵 Доставка: 150.₽ · Центр · обещали за 45 мин/);
    assert.ok(!/• Доставка/.test(card.body.text), "строка доставки — не блюдо в списке");
    sent.length = 0;
    await hookA({ callback_query: { id: "a1", from: { id: 601, first_name: "Повар" }, data: "c:s3cour", message: { chat: { id: -900 }, message_id: 106 } } });
    const kb = sent.find((m) => m.method === "editMessageReplyMarkup");
    const btn = kb.body.reply_markup.inline_keyboard.flat().find((b) => /Курьер №3/.test(b.text));
    assert.ok(btn && btn.text === "🛵 Курьер №3 · везёт 1" && btn.callback_data === "a:s3cour:cr1", "курьер приложения — номером, первым");
    sent.length = 0;
    await hookA({ callback_query: { id: "a2", from: { id: 601, first_name: "Повар" }, data: "a:s3cour:cr1", message: { chat: { id: -900 }, message_id: 106 } } });
    await tick(); await tick();
    assert.deepEqual(assigned, [["A", "s3cour", "cr1"]]);
    assert.ok(sent.some((m) => /🛵 Курьер №3 · едет в заведение/.test(m.body.text || "")), "карточка: номер курьера и стадия");
    assert.ok(sent.some((m) => m.method === "answerCallbackQuery" && /в приложении/.test(m.body.text)), "ответ на нажатие");
    // Событие курьера — ответом на карточку в той же группе.
    const cardRec = store.get("telegramBots/A/cards/s3cour");
    sent.length = 0;
    await tg.deliveryEvent("A", "s3cour", "📦 Курьер №3 забрал заказ — в пути");
    const ev = sent.find((m) => m.method === "sendMessage");
    assert.ok(ev && ev.body.chat_id === cardRec.chatId && ev.body.reply_to_message_id === cardRec.messageId, "событие — ответом на карточку");
    // Ссылка курьеру без приложения — только если курьер не из приложения.
    const kbApp = tgmod.deliveryKeyboard({ id: "x", orderType: "delivery", deliveryStatus: "courier", courierSet: true, courierId: "cr1" }, "https://a", "https://c");
    assert.ok(!kbApp.inline_keyboard.flat().some((b) => b.text === "🛵 Ссылка курьеру"));
    // Киоск и агрегаторы: пока касса не подтвердила, статус из чата не меняют — чек остался бы пустым.
    for (const source of ["kiosk", "yandex_eda", "kuper"]) {
      assert.deepEqual(tgmod.deliveryKeyboard({ id: "z", orderType: "takeaway", deliveryStatus: "new", source }).inline_keyboard, []);
      assert.equal(tgmod.deliveryKeyboard({ id: "z", orderType: "takeaway", deliveryStatus: "accepted", source }).inline_keyboard.length, 1);
    }
    const aggText = tgmod.deliveryCardText({ id: "w", orderNo: 5, orderType: "takeaway", deliveryStatus: "new", source: "yandex_eda", payMethod: "aggregator" }, "Europe/Moscow", [{ name: "Суп", price: 300, qty: 2 }]);
    assert.match(aggText, /№5 · Яндекс Еда[\s\S]*Позиций: 2 · 600[\s\S]*в агрегаторе[\s\S]*Подтвердите заказ на кассе/);
    // Гость заказал в старом приложении и цену не видел — напоминание при звонке.
    const legacyText = tgmod.deliveryCardText({ id: "y", orderType: "delivery", deliveryStatus: "new", source: "app", delivery: { fee: 200, feeUnseen: true } }, "Europe/Moscow", [{ name: "Суп", price: 300, qty: 1 }]);
    assert.match(legacyText, /Позиций: 1 · 500/);
    assert.match(legacyText, /не видел цену доставки — назовите её при звонке/);
    // Заказ по кнопке на сайте заведения — пометка канала в карточке.
    assert.match(tgmod.deliveryCardText({ id: "z", orderType: "takeaway", deliveryStatus: "new", source: "app", channel: "site" }, "Europe/Moscow", []), /№\S+ · 🌐 с сайта/);
  }
  // Управляющий из списка подключается без ссылки: открыл бота — «Запустить»
  await tg.handleAccess(mkReq({ tenantId: "A", allowed: [{ id: 501, name: "Олег", role: "owner" }, { id: 601, name: "Повар", role: "staff" }, { id: 503, name: "Ира", role: "owner" }] }), mkRes());
  await tick();
  sent.length = 0;
  await hookA({ message: { chat: { id: 503, type: "private", first_name: "Ира" }, from: { id: 503 }, text: "/start" } });
  await tick();
  assert.ok(store.get("telegramBots/A").ownerChats.some((c) => c.id === 503), "чат управляющего привязан по ID");
  assert.ok(sent.some((m) => m.body.chat_id === 503 && /подключено/.test(m.body.text)));
  // Сотрудник так не подключится к отчётам
  await hookA({ message: { chat: { id: 601, type: "private", first_name: "Повар" }, from: { id: 601 }, text: "/start" } });
  await tick();
  assert.ok(!store.get("telegramBots/A").ownerChats.some((c) => c.id === 601), "сотрудник не получает отчёты");

  // Владелец убрал себя из списка — личный чат больше ничего не получает
  res = mkRes();
  await tg.handleAccess(mkReq({ tenantId: "A", allowed: [{ id: 601, name: "Повар", role: "staff" }] }), res);
  await tick();
  assert.deepEqual(store.get("telegramBots/A").ownerChats, [], "чаты владельца и управляющей отвязаны");
  sent.length = 0;
  await hookA({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "💰 Выручка сегодня" } });
  assert.ok(!/Выручка сегодня:/.test(sent[0].body.text), "без доступа отчётов нет");
  // Бот, подключённый до списка доступа: владельцы чатов — в списке сами
  assert.deepEqual(tgmod.allowedList({ ownerChats: [{ id: 42, name: "Ира" }] }), [{ id: 42, name: "Ира", role: "owner" }]);

  // Страница адреса: верная подпись — адрес, неверная — 403
  const key = require("crypto").createHash("sha256").update("sim-key").digest();
  const exp = Date.now() + 60000;
  const k = tgmod.addressSig(key, "A", "s1abcd", exp);
  res = mkRes();
  await tg.handleAddress({ url: `/deliveryAddress?t=A&s=s1abcd&e=${exp}&k=${k}` }, res);
  assert.equal(res.code, 200); assert.match(res.body, /Ленина/);
  res = mkRes();
  await tg.handleAddress({ url: `/deliveryAddress?t=B&s=s1abcd&e=${exp}&k=${k}` }, res);
  assert.equal(res.code, 403, "подпись заведения А не открывает адрес в Б");

  // ================= Геолокация курьера: ссылка, страница, живая точка, карта
  {
    // Живая точка курьера в чате — только по настройке заведения (координаты уходят за рубеж).
    store.set("tenants/A/settings/delivery", { liveInTelegram: true });
    tg.forgetDeliverySettings(["A"]);
    // Свой заказ курьера: в работе, курьер назначен, карточка уже в группе доставок
    store.set("tenants/A/sessions/s2dlvr", { tableId: "takeaway", status: "active", orderType: "delivery", deliveryStatus: "courier", courierSet: true,
      courierName: "Николай", guestTag: "Пётр", deliveryAddress: "ул. Пушкина 2", orderItems: [{ name: "Кальян", price: 900, qty: 1 }], startTime: new Date() });
    fire(); await tick(); await tick();
    assert.ok(store.get("telegramBots/A/cards/s2dlvr"), "карточка заказа курьера создана");
    const exp2 = Date.now() + 60000;
    const k2 = tgmod.addressSig(key, "A", "s2dlvr", exp);
    const ck = tgmod.courierSig(key, "A", "s2dlvr", exp2);
    const q = `t=A&s=s2dlvr&e=${exp2}&k=${ck}`;
    // Страница курьера: свой скрипт по nonce; общая политика «всё запрещено» не мешает
    res = mkRes();
    await tg.handleCourierPage({ url: `/courierTrack?${q}` }, res);
    assert.equal(res.code, 200, "страница курьера открывается по верной ссылке");
    const nonce = (res.headers["Content-Security-Policy"].match(/nonce-([^']+)'/) || [])[1];
    assert.ok(nonce, "у страницы курьера есть своя политика с nonce");
    assert.ok(res.body.includes(`<script nonce="${nonce}">`), "скрипт страницы подписан тем же nonce");
    assert.ok(res.body.includes("/courierPing?t=A&s=s2dlvr"), "страница шлёт координаты на верный адрес");
    assert.ok(!/Ленина|\+7900/.test(res.body), "на странице курьера нет адреса и телефона гостя");
    res = mkRes();
    await tg.handleCourierPage({ url: `/courierTrack?t=B&s=s2dlvr&e=${exp2}&k=${ck}` }, res);
    assert.equal(res.code, 403, "подпись заведения А не открывает курьера в Б");
    // Ссылка курьеру — кнопка в карточке, только пока заказ в работе и курьер назначен
    const kb = tgmod.deliveryKeyboard({ id: "s2dlvr", orderType: "delivery", deliveryStatus: "courier", courierSet: true }, "https://a", "https://c");
    assert.ok(kb.inline_keyboard.flat().some((b) => b.text === "🛵 Ссылка курьеру" && b.url === "https://c"), "кнопка ссылки курьеру есть");
    const kbNoCourier = tgmod.deliveryKeyboard({ id: "s2dlvr", orderType: "delivery", deliveryStatus: "cooking" }, "https://a", "https://c");
    assert.ok(!kbNoCourier.inline_keyboard.flat().some((b) => b.text === "🛵 Ссылка курьеру"), "без курьера кнопки нет");
    // Неверная подпись — координаты не принимаются
    await assert.rejects(tg.handleCourierPing(mkReq({ lat: 55.75, lng: 37.6, acc: 10 }, {}, `/courierPing?t=A&s=s2dlvr&e=${exp2}&k=bad`), mkRes()),
      (e) => e.status === 403, "с неверной подписью координаты не принимаются");
    await assert.rejects(tg.handleCourierPing(mkReq({ lat: 999, lng: 37.6 }, {}, `/courierPing?${q}`), mkRes()),
      (e) => e.status === 400, "широта вне диапазона — отказ");
    // Верные координаты: пишем в заказ, открываем живую точку в топике доставок
    sent.length = 0;
    res = mkRes();
    await tg.handleCourierPing(mkReq({ lat: 55.7512345, lng: 37.6, acc: 12 }, {}, `/courierPing?${q}`), res);
    assert.equal(res.code, 200, "координаты курьера приняты");
    const pos = store.get("tenants/A/sessions/s2dlvr").courierPos;
    assert.ok(pos && Math.abs(pos.lat - 55.751235) < 1e-9 && pos.acc === 12, "позиция записана в заказ");
    await tick(); await tick();
    const live = sent.find((m) => m.method === "sendLocation");
    assert.ok(live && live.body.chat_id === -900 && live.body.live_period === 10800, "живая точка ушла в группу на 3 часа");
    const liveId = store.get("telegramBots/A/cards/s2dlvr").liveMessageId;
    assert.ok(liveId, "id живой точки сохранён в карточке");
    // Второе сообщение курьера в пределах 15 с — без правки живой точки
    sent.length = 0;
    await tg.handleCourierPing(mkReq({ lat: 55.752, lng: 37.61, acc: 9 }, {}, `/courierPing?${q}`), mkRes());
    await tick(); await tick();
    assert.ok(!sent.some((m) => m.method === "editMessageLiveLocation"), "чаще раза в 15 с точку не двигаем");
    // Прошло больше 15 с — точка двигается, новая не создаётся
    store.set("telegramBots/A/cards/s2dlvr", { ...store.get("telegramBots/A/cards/s2dlvr"), liveAt: Date.now() - 60000 });
    sent.length = 0;
    await tg.handleCourierPing(mkReq({ lat: 55.753, lng: 37.62, acc: 9 }, {}, `/courierPing?${q}`), mkRes());
    await tick(); await tick();
    const moved = sent.find((m) => m.method === "editMessageLiveLocation");
    assert.ok(moved && moved.body.message_id === liveId && moved.body.latitude === 55.753, "живая точка переехала на новые координаты");
    assert.ok(!sent.some((m) => m.method === "sendLocation"), "вторую точку не заводим");
    // Карта в адресе: позиция свежая — точка курьера есть; без свежей — честная подсказка
    res = mkRes();
    await tg.handleAddress({ url: `/deliveryAddress?t=A&s=s2dlvr&e=${exp}&k=${k2}` }, res);
    assert.ok(/data-zalmap="[^"]*&quot;lat&quot;:55\.753,&quot;lng&quot;:37\.62/.test(res.body) && /Курьер на карте/.test(res.body), "на странице адреса своя карта с курьером");
    assert.ok(/<script src="map\/zal-embed\.js"><\/script>/.test(res.body) && !/yandex\.ru\/map-widget/.test(res.body), "без виджета Яндекса с рекламой");
    assert.ok(/script-src 'self'/.test(res.headers["Content-Security-Policy"]) && !/frame-src/.test(res.headers["Content-Security-Policy"]), "скрипты карты — только с нашего адреса");
    store.set("tenants/A/sessions/s2dlvr", { ...store.get("tenants/A/sessions/s2dlvr"), courierPos: { lat: 55.7, lng: 37.6, at: new TS(Date.now() - 3600000) } });
    res = mkRes();
    await tg.handleAddress({ url: `/deliveryAddress?t=A&s=s2dlvr&e=${exp}&k=${k2}` }, res);
    assert.ok(!/data-zalmap/.test(res.body) && /не передаёт геолокацию/.test(res.body), "старая позиция на карте не показывается");
    // Заказ закрыт — передача не принимается; живая точка гаснет, геолокация убирается
    store.set("tenants/A/sessions/s2dlvr", { ...store.get("tenants/A/sessions/s2dlvr"), deliveryStatus: "done" });
    await assert.rejects(tg.handleCourierPing(mkReq({ lat: 55.75, lng: 37.6 }, {}, `/courierPing?${q}`), mkRes()),
      (e) => e.status === 410, "закрытый заказ больше не принимает координаты");
    sent.length = 0;
    fire(); await tick(); await tick();
    assert.ok(sent.some((m) => m.method === "stopMessageLiveLocation" && m.body.message_id === liveId), "живая точка погашена при закрытии заказа");
    assert.equal(store.get("tenants/A/sessions/s2dlvr").courierPos, null, "геолокация курьера убрана из заказа");
  }

  // ================= Сеть: один бот на все точки, переключение точек
  const H = 3600000;
  const TZ = "Europe/Moscow";
  store.set("chains/ch1", { name: "Ромашка" });
  store.set("tenants/C1", { name: "Центр", chainId: "ch1", timezone: TZ });
  store.set("tenants/C2", { name: "Арбат", chainId: "ch1", timezone: TZ });
  store.set("tenants/C1/tables/t1", { name: "Стол 1", activeSessionIds: [] });
  store.set("tenants/C2/tables/t1", { name: "Стол 1", activeSessionIds: ["z"] });
  store.set("tenants/C2/tables/t2", { name: "Стол 2", activeSessionIds: [] });
  res = mkRes();
  await tg.handleSetup(mkReq({ tenantId: "C1", token: "333333:" + "c".repeat(35) }), res);
  assert.equal(res.code, 200);
  await tick(); await tick();
  // Кабинет второй точки видит бота сети, второго бота не заводит
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "C2" }), res);
  assert.equal(res.body.configured, true);
  assert.deepEqual(res.body.chain, { name: "Ромашка", points: ["Арбат", "Центр"], home: "Центр", separate: [] });
  await assert.rejects(tg.handleStatus(mkReq({ tenantId: "C2" }, { authorization: "Bearer admin2" }), mkRes()), /другой точке/,
    "администратор одной точки не управляет ботом всей сети");
  await tg.handleAccess(mkReq({ tenantId: "C2", allowed: [{ id: 701, name: "Влад", role: "owner" }, { id: 702, name: "Повар", role: "staff" }] }), mkRes());
  await tick();
  assert.equal(store.get("telegramBots/C1").allowed.length, 2);
  assert.ok(!store.has("telegramBots/C2"), "у точки сети нет второго бота");
  const hookC = (update) => tg.handleHook(mkReq(update, { "x-telegram-bot-api-secret-token": store.get("telegramBots/C1").hookSecret }), mkRes(), "C1");
  const toOwner = () => sent.filter((m) => m.method === "sendMessage" && m.body.chat_id === 701);
  const ask = async (text) => {
    fire(); await tick();
    sent.length = 0;
    await hookC({ message: { chat: { id: 701, type: "private" }, from: { id: 701 }, text } });
    return toOwner().pop().body;
  };
  let body = await ask("/start");
  assert.match(body.text, /сеть «Ромашка» \(2 точки\)/);
  assert.equal(body.reply_markup.keyboard[0][0].text, "📍 Все точки", "сверху — выбор точки, по умолчанию вся сеть");

  // «Все точки»: выручка сети и по точкам; забытая смена кассы — предупреждение
  const nowC = Date.now();
  store.set("tenants/C1/sessions/p1", { status: "closed", tableId: "t1", closedAt: new TS(nowC - 60000), orderItems: [{ name: "Чай", price: 500, qty: 2 }], paymentCash: 1000 });
  store.set("tenants/C2/sessions/p2", { status: "closed", tableId: "t1", closedAt: new TS(nowC - 60000),
    orderItems: [{ name: "Чай", price: 500, qty: 3, kind: "bar" }, { name: "Суп", price: 1000, qty: 1 }], paymentCard: 2500 });
  store.set("tenants/C1/meta/shiftState", { openShiftId: "old" });
  store.set("tenants/C1/shifts/old", { status: "open", openedAt: new TS(nowC - 30 * H) });
  body = await ask("💰 Выручка сегодня");
  assert.match(body.text, /Сеть «Ромашка» — все точки/);
  assert.match(body.text, /Оплачено \(закрытые чеки\): 3\s500 ₽/);
  assert.match(body.text, /📍 Арбат: 2\s500 ₽ · 1 чек\. · открыто 0 · касса закрыта/);
  assert.match(body.text, /📍 Центр: 1\s000 ₽ · 1 чек\./);
  assert.match(body.text, /• Центр: смена кассы не закрыта с \d\d\.\d\d \d\d:\d\d/);
  body = await ask("🏆 нет такой");
  assert.match(body.text, /Выберите отчёт/);
  // Главное меню — карточкой с сеткой кнопок: широкая «Выручка», пары, цвета.
  assert.match(body.text, /главное меню/);
  const home = body.reply_markup.inline_keyboard;
  assert.equal(home[0][0].callback_data, "m:point", "у сети сверху — выбор точки");
  assert.equal(home[1][0].callback_data, "m:revenue");
  assert.equal(home[1][0].style, "primary");
  assert.equal(home[2].length, 2, "остальное — парами");
  assert.ok(home.flat().some((b) => b.callback_data === "m:voids" && b.style === "danger"));
  sent.length = 0;
  await hookC({ callback_query: { id: "m1", from: { id: 702 }, data: "m:revenue", message: { chat: { id: 701 }, message_id: 299 } } });
  await tick();
  assert.equal(toOwner().length, 0, "сотрудник меню владельца не нажмёт");
  await hookC({ callback_query: { id: "m2", from: { id: 701 }, data: "m:revenue", message: { chat: { id: 701 }, message_id: 299 } } });
  await tick();
  const fromMenu = toOwner().pop().body;
  assert.match(fromMenu.text, /Оплачено \(закрытые чеки\)/);
  assert.deepEqual(fromMenu.reply_markup.inline_keyboard[0].map((b) => b.callback_data), ["m:revenue", "m:home"]);
  sent.length = 0;
  await hookC({ callback_query: { id: "m3", from: { id: 701 }, data: "m:home", message: { chat: { id: 701 }, message_id: 299 } } });
  await tick();
  assert.match(toOwner().pop().body.text, /главное меню/);
  body = await ask("🧾 Средний чек");
  assert.match(body.text, /Средний чек сегодня: 1\s750 ₽ \(2 чек\.\)/);
  body = await ask("🍽 Кухня · Бар · Кальяны");
  assert.match(body.text, /Кухня: 2\s000 ₽ · 57%/);
  assert.match(body.text, /Бар: 1\s500 ₽ · 43%/);
  body = await ask("🪑 Посадка");
  assert.match(body.text, /📍 Арбат\n🪑 Посадка: занято 1 из 2/);
  assert.match(body.text, /📍 Центр\n🪑 Посадка: занято 0 из 1/);

  // Выбор точки: кнопка «📍», только владельцу
  body = await ask("📍 Все точки");
  assert.deepEqual(body.reply_markup.inline_keyboard.map((r) => r[0].callback_data), ["p:all", "p:C2", "p:C1"]);
  assert.match(body.reply_markup.inline_keyboard[0][0].text, /^✅/);
  sent.length = 0;
  await hookC({ callback_query: { id: "p0", from: { id: 702 }, data: "p:C2", message: { chat: { id: 701 }, message_id: 300 } } });
  assert.equal((store.get("telegramBots/C1").views || {})["701"], undefined, "сотрудник точку владельцу не переключит");
  await hookC({ callback_query: { id: "p1", from: { id: 701 }, data: "p:C2", message: { chat: { id: 701 }, message_id: 300 } } });
  await tick();
  assert.equal(store.get("telegramBots/C1").views["701"], "C2", "выбор точки запомнен");
  assert.equal(toOwner().pop().body.reply_markup.keyboard[0][0].text, "📍 Арбат");
  body = await ask("💰 Выручка сегодня");
  assert.match(body.text, /🏠 Арбат/);
  assert.match(body.text, /Оплачено \(закрытые чеки\): 2\s500 ₽/);
  assert.ok(!/3\s500/.test(body.text), "только выбранная точка");
  assert.match(body.text, /Касса закрыта/);
  body = await ask("/point");
  assert.match(body.reply_markup.inline_keyboard[1][0].text, /^✅ Арбат/);

  // «Ещё отчёты» по выбранной точке
  body = await ask("📊 Ещё отчёты");
  const moreKeys = body.reply_markup.inline_keyboard.flat().map((b) => b.callback_data);
  assert.deepEqual(moreKeys, ["r:yesterday", "r:week", "r:top", "r:stock", "r:bookings", "r:voids", "r:reviews"]);
  const more = async (key) => {
    fire(); await tick();
    sent.length = 0;
    await hookC({ callback_query: { id: `r-${key}`, from: { id: 701 }, data: `r:${key}`, message: { chat: { id: 701 }, message_id: 301 } } });
    return toOwner().pop().body.text;
  };
  let text = await more("top");
  assert.match(text, /^📍 Арбат\n🏆 Топ продаж сегодня:\n1\. Чай — 3 шт · 1\s500 ₽\n2\. Суп — 1 шт · 1\s000 ₽$/);
  store.set("tenants/C2/inventoryItems/i1", { name: "Молоко", quantity: 0.5, minQuantity: 2, unit: "l" });
  store.set("tenants/C2/inventoryItems/i2", { name: "Сахар", quantity: 5, minQuantity: 1, unit: "kg" });
  store.set("tenants/C2/inventoryItems/i3", { name: "Старое", quantity: 0, minQuantity: 1, unit: "pcs", active: false });
  text = await more("stock");
  assert.match(text, /Заканчивается \(1\):\n• Молоко: 0,5 л \(минимум 2 л\)/);
  // Бронь — в текущих рабочих сутках (06:00–06:00): за минуту до 6:00 «через минуту» — уже завтра.
  const dayEnd = tgmod.businessDayStart(new Date(), TZ).getTime() + 24 * 3600 * 1000;
  const soon = new TS(Date.now() + 60000 < dayEnd ? Date.now() + 60000 : Date.now() - 60000);
  store.set("tenants/C2/reservations/b1", { startTime: soon, status: "confirmed", guestsCount: 4, tableName: "Стол 2", guestName: "Пётр", phone: "+79005556677" });
  store.set("tenants/C2/reservations/b2", { startTime: soon, status: "new", guestsCount: 2 });
  store.set("tenants/C2/reservations/b3", { startTime: soon, status: "noShow", guestsCount: 3 });
  store.set("tenants/C2/reservations/b4", { startTime: soon, status: "cancelled", guestsCount: 5 });
  text = await more("bookings");
  assert.match(text, /Брони сегодня: 2 · гостей 6/);
  assert.match(text, /Ждут подтверждения: 1/);
  assert.match(text, /Стол 2 · 4 гост\. · подтверждена/);
  assert.ok(!/Пётр|7900555/.test(text), "в бронях нет имён и телефонов");
  body = await ask("🪑 Посадка");
  assert.match(body.text, /Броней сегодня: 2 · ближайшая в \d\d:\d\d/);
  store.set("tenants/C2/reviews/v1", { rating: 5, text: "Супер", createdAt: new TS(Date.now() - H) });
  store.set("tenants/C2/reviews/v2", { rating: 2, text: "Плохо, звоните 89001234567", createdAt: new TS(Date.now() - 2 * H) });
  store.set("tenants/C2/reviews/v3", { rating: 1, text: "Старый", createdAt: new TS(Date.now() - 10 * 24 * H) });
  text = await more("reviews");
  assert.match(text, /Отзывы за 7 дней: 2 · средняя оценка 3,5/);
  assert.match(text, /Оценок 3 и ниже: 1/);
  assert.ok(!/8900|Плохо/.test(text), "тексты отзывов — только в кабинете");

  // Касса сейчас: сколько должно быть наличных — как X-отчёт
  store.set("tenants/C2/meta/shiftState", { openShiftId: "s2" });
  // Смена — в пределах сегодняшних рабочих суток: открытая до 6:00 подтянула бы
  // в копию вчерашний день раньше, чем ниже появится вчерашний чек.
  store.set("tenants/C2/shifts/s2", { status: "open", openedAt: new TS(Math.max(Date.now() - 2 * H, tgmod.businessDayStart(new Date(), TZ).getTime())), openingCash: 5000 });
  store.set("tenants/C2/sessions/p3", { status: "closed", tableId: "t2", closedAt: new TS(Date.now() - 30000), orderItems: [{ name: "Пирог", price: 1200, qty: 1 }], paymentCash: 1200, tipsCash: 100 });
  store.set("tenants/C2/sessions/p4", { status: "closed", tableId: "t2", closedAt: new TS(Date.now() - 20000), orderItems: [{ name: "Пирог", price: 1200, qty: 1 }], paymentCash: 1200, refunded: true });
  store.set("tenants/C2/cashOps/o1", { shiftId: "s2", type: "collection", amount: 1000 });
  store.set("tenants/C2/cashOps/o2", { shiftId: "s2", type: "payout", amount: 200, cancelled: true });
  store.set("tenants/C2/cashOps/o3", { shiftId: "old", type: "deposit", amount: 9999 });
  body = await ask("💵 Касса сейчас");
  assert.match(body.text, /На начало смены: 5\s000 ₽/);
  assert.match(body.text, /\+ наличные продажи: 1\s200 ₽/);
  assert.match(body.text, /\+ чаевые наличными: 100 ₽/);
  assert.match(body.text, /− инкассация: 1\s000 ₽/);
  assert.ok(!/выплаты|внесения/.test(body.text), "отменённая выплата и чужая смена не считаются");
  assert.match(body.text, /= должно быть в кассе: 5\s300 ₽/);
  assert.match(body.text, /Безнал за смену: карта 2\s500 ₽/);

  // Неделя: по дням и сравнение с прошлой неделей
  const dayStart = tgmod.businessDayStart(new Date(), TZ).getTime();
  store.set("tenants/C2/sessions/w0", { status: "closed", tableId: "t2", closedAt: new TS(dayStart - 8 * 24 * H + H), orderItems: [{ name: "Чай", price: 1000, qty: 1 }], paymentCash: 1000 });
  store.set("tenants/C2/sessions/w1", { status: "closed", tableId: "t2", closedAt: new TS(dayStart - 24 * H + H), orderItems: [{ name: "Чай", price: 300, qty: 1 }], paymentCash: 300,
    guestTag: "Иван", customerPhone: "+79001112233", deliveryAddress: "ул. Ленина 1" });
  let before = closedReads;
  text = await more("week");
  assert.ok(closedReads > before, "прошедшие сутки — один раз из Firestore");
  // Как Z-отчёт: возвращённый чек — в продажах (3 чека), его сумма вычтена из выручки.
  assert.match(text, /\(сегодня\) — 3\s700 ₽ · 3 чек\./);
  assert.match(text, /Итого: 4\s000 ₽ · 4 чек\./);
  assert.match(text, /К прошлым 7 дням \(1\s000 ₽\): \+300%/);
  // Копия на сервере: повторные отчёты чеки из Firestore заново не читают.
  before = closedReads;
  assert.match(await more("week"), /Итого: 4\s000 ₽ · 4 чек\./);
  assert.match((await ask("💰 Выручка сегодня")).text, /Оплачено \(закрытые чеки\): 3\s700 ₽/);
  await more("top");
  await ask("💵 Касса сейчас");
  assert.equal(closedReads, before, "неделя, выручка, топ и касса — из копии на сервере");
  // Новый чек приходит в копию подпиской — отчёт видит его сразу.
  store.set("tenants/C2/sessions/p5", { status: "closed", tableId: "t2", closedAt: new TS(Date.now() - 10000), orderItems: [{ name: "Чай", price: 100, qty: 1 }], paymentCash: 100 });
  assert.match((await ask("💰 Выручка сегодня")).text, /Оплачено \(закрытые чеки\): 3\s800 ₽/);
  assert.equal(closedReads, before);
  // Возврат вчерашнего чека сегодня — как в Z-отчёте: вчера не меняется,
  // возврат — в сегодняшней выручке. Копия узнаёт о нём подпиской.
  store.set("tenants/C2/sessions/w1", { ...store.get("tenants/C2/sessions/w1"), refunded: true, refundedAt: new TS(Date.now()) });
  fire(); await tick();
  assert.match(await more("yesterday"), /Выручка: 300 ₽/, "вчерашние итоги задним числом не переписываются");
  let rev = (await ask("💰 Выручка сегодня")).text;
  assert.match(rev, /Оплачено \(закрытые чеки\): 3\s500 ₽/, "возврат вчерашнего чека вычтен сегодня");
  assert.match(rev, /Возвраты: 2 на 1\s500 ₽ \(уже вычтены\)/);
  store.set("tenants/C2/sessions/w1", { ...store.get("tenants/C2/sessions/w1"), refunded: false, refundedAt: null });
  fire(); await tick(); await tick();
  rev = (await ask("💰 Выручка сегодня")).text;
  assert.match(rev, /Оплачено \(закрытые чеки\): 3\s800 ₽/, "отмена возврата — тоже");
  assert.match(await more("yesterday"), /Выручка: 300 ₽/);
  // Из вчерашнего чека вернули одно блюдо на 100 ₽: чек разделён надвое —
  // вчера те же 300 ₽ и один чек, сегодня минус 100.
  const whole = store.get("tenants/C2/sessions/w1");
  store.set("tenants/C2/sessions/w1", { ...whole, orderItems: [{ name: "Чай", price: 200, qty: 1 }], paymentCash: 200 });
  store.set("tenants/C2/sessions/w1b", { ...whole, orderItems: [{ name: "Чай", price: 100, qty: 1 }], paymentCash: 100, refunded: true, refundedAt: new TS(Date.now()), refundOf: "w1" });
  fire(); await tick(); await tick();
  assert.match(await more("yesterday"), /Выручка: 300 ₽/, "вчера: остаток чека и возвращённое блюдо");
  rev = (await ask("💰 Выручка сегодня")).text;
  assert.match(rev, /Оплачено \(закрытые чеки\): 3\s700 ₽/, "возврат блюда вычтен сегодня");
  store.delete("tenants/C2/sessions/w1b");
  store.set("tenants/C2/sessions/w1", { ...whole, refunded: true, refundedAt: new TS(Date.now()) });
  fire(); await tick(); await tick();
  store.set("tenants/C2/sessions/w1", whole);
  fire(); await tick(); await tick();
  store.delete("tenants/C2/sessions/p5");
  // Прошедшие сутки — в файле на сервере, без имён, телефонов и адресов.
  await new Promise((r) => setTimeout(r, 1200));
  const saved = require("fs").readFileSync(require("path").join(cacheDir, "C2.json"), "utf8");
  assert.ok(JSON.parse(saved).days.length >= 13 && /"w0"/.test(saved), "прошедшие сутки — в файле");
  assert.ok(!/Иван|79001112233|Ленина/.test(saved), "в копии нет данных гостей");
  text = await more("yesterday");
  assert.match(text, /Арбат — итоги/);
  assert.match(text, /Выручка: 300 ₽/);

  // Сигналы и смены точки — владельцу сети, с названием точки
  sent.length = 0;
  store.set("tenants/C2/employees/e7", { name: "Ольга", position: "bartender" });
  store.set("tenants/C2/employees/e8", { name: "Игорь", position: "universal" });
  await new Promise((r) => setTimeout(r, 5));
  store.set("tenants/C2/auditLog/v1", { action: "order_item_voided", tableName: "Стол 1", amount: 300, employeeName: "Ольга",
    details: { item: "Суп", qty: 1, reason: "гость передумал" }, createdAt: new TS(Date.now()) });
  store.set("tenants/C2/staffShifts/w1", { employeeId: "e7", employeeName: "Ольга", status: "open", startedAt: new TS(Date.now() + 1000) });
  store.set("tenants/C2/staffShifts/w0", { employeeId: "e8", employeeName: "Игорь", status: "open", startedAt: new TS(Date.now() - 18 * H) });
  fire(); await tick(); await tick();
  assert.ok(toOwner().some((m) => /^⚠️ Арбат\. Стол 1: отменена позиция «Суп» ×1 на 300 ₽\. Причина: гость передумал — бармен$/.test(m.body.text)), "сигнал точки сети");
  assert.ok(toOwner().some((m) => /^🟢 Арбат — начал смену: бармен в \d\d:\d\d$/.test(m.body.text)), "смена точки сети");
  assert.ok(toOwner().every((m) => !/Игорь|Ольга/.test(m.body.text)), "старая смена — без сигнала, имён нет");
  assert.ok(store.get("telegramBots/C1").auditCursors.C2, "курсор журнала — свой у точки");
  text = await more("voids");
  assert.match(text, /Отменено позиций, которые уже готовили: 1 на 300 ₽/);
  assert.match(text, /Причины: гость передумал ×1/);
  body = await ask("👥 Текущая смена");
  // Открыта до полуночи (тест ночью) — с датой: «с 24.10 22:15».
  assert.match(body.text, /Касса открыта с (\d\d\.\d\d )?\d\d:\d\d/);
  assert.match(body.text, /• универсал, с [\d. :]+ ⚠️ не закрыта/);
  assert.match(body.text, /• бармен, с (\d\d\.\d\d )?\d\d:\d\d\n/);
  assert.match(body.text, /больше 16 часов/);
  assert.ok(!/Игорь|Ольга/.test(body.text));

  // Обратно на «Все точки»: разделы по точкам
  await hookC({ callback_query: { id: "p2", from: { id: 701 }, data: "p:all", message: { chat: { id: 701 }, message_id: 302 } } });
  await tick();
  body = await ask("💵 Касса сейчас");
  assert.match(body.text, /🏢 Сеть «Ромашка» — все точки/);
  assert.match(body.text, /📍 Арбат\n💵 Касса, смена с/);
  assert.match(body.text, /📍 Центр\n💵 Касса, смена с \d\d\.\d\d/);
  assert.match(body.text, /⚠️ Смена кассы не закрыта/);
  text = await more("top");
  assert.match(text, /Сеть «Ромашка» — топ продаж сегодня:\n1\. Чай — 5 шт · 2\s500 ₽\n2\. Пирог — 1 шт · 1\s200 ₽/);
  text = await more("week");
  assert.match(text, /Итого: 5\s000 ₽ · 5 чек\./); // возвращённый чек — тоже продажа, как в Z-отчёте
  assert.match(text, /📍 Арбат: 4\s000 ₽\n📍 Центр: 1\s000 ₽/);
  text = await more("yesterday");
  assert.match(text, /Сеть «Ромашка» — итоги/);
  assert.match(text, /📍 Арбат: 300 ₽ · 1 чек\./);
  assert.match(text, /📍 Центр: продаж не было/);
  assert.match(text, /• Центр: смена кассы не закрыта/);

  // Группы: общая группа сети и своя группа точки
  res = mkRes();
  await tg.handleLinkCode(mkReq({ tenantId: "C1", kind: "staff" }), res);
  sent.length = 0;
  await hookC({ message: { chat: { id: -951, type: "supergroup", title: "Кухня Центр" }, from: { id: 701 }, text: `/start ${res.body.link.split("startgroup=")[1]}` } });
  assert.ok(sent.some((m) => m.body.chat_id === -951 && /Центр.*\n*.*точек сети, у которых нет своей группы/s.test(m.body.text)));
  await tick(); await tick(); await tick();
  assert.equal(store.get("telegramBots/C1").staffChat.id, -951);
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "C2" }), res);
  assert.equal(res.body.staffChat, "Кухня Центр");
  assert.equal(res.body.staffChatShared, true, "у Арбата своей группы нет — общая");
  sent.length = 0;
  store.set("tenants/C2/sessions/d1", { tableId: "takeaway", status: "active", orderType: "delivery", deliveryStatus: "new",
    orderItems: [{ name: "Суп", price: 300, qty: 1 }], startTime: new Date() });
  fire(); await tick(); await tick();
  const cardD1 = sent.find((m) => m.method === "sendMessage" && m.body.chat_id === -951);
  assert.ok(cardD1 && /^📍 Арбат\n🛵 ДОСТАВКА · №/.test(cardD1.body.text), "заказ точки без группы — в общую, с названием точки");
  assert.equal(store.get("telegramBots/C1/cards/d1").tenantId, "C2");
  res = mkRes();
  await tg.handleLinkCode(mkReq({ tenantId: "C2", kind: "staff" }), res);
  await hookC({ message: { chat: { id: -952, type: "supergroup", title: "Кухня Арбат" }, from: { id: 701 }, text: `/start ${res.body.link.split("startgroup=")[1]}` } });
  await tick(); await tick(); await tick();
  assert.equal(store.get("telegramBots/C1").staffChats.C2.id, -952);
  assert.equal(store.get("telegramBots/C1").staffChat.id, -951, "общая группа на месте");
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "C2" }), res);
  assert.equal(res.body.staffChat, "Кухня Арбат");
  assert.equal(res.body.staffChatShared, false);
  sent.length = 0;
  store.set("tenants/C2/sessions/d2", { tableId: "takeaway", status: "active", orderType: "takeaway", deliveryStatus: "new",
    orderItems: [{ name: "Чай", price: 200, qty: 1 }], startTime: new Date() });
  store.set("tenants/C1/sessions/d3", { tableId: "takeaway", status: "active", orderType: "takeaway", deliveryStatus: "new",
    orderItems: [{ name: "Чай", price: 200, qty: 1 }], startTime: new Date() });
  fire(); await tick(); await tick();
  const cardsTo = (chat) => sent.filter((m) => m.method === "sendMessage" && m.body.chat_id === chat).map((m) => m.body.text);
  assert.ok(cardsTo(-952).some((t) => /^📍 Арбат\n🥡 САМОВЫВОЗ/.test(t)), "заказ Арбата — в группу Арбата");
  assert.ok(cardsTo(-951).some((t) => /^📍 Центр\n🥡 САМОВЫВОЗ/.test(t)), "заказ Центра — в группу Центра");
  assert.ok(!cardsTo(-951).some((t) => /Арбат/.test(t)), "в группу Центра заказы Арбата больше не идут");
  // Повар нажимает кнопку в группе Арбата — статус меняется в Арбате
  await hookC({ callback_query: { id: "d2a", from: { id: 702 }, data: "s:d2:accepted", message: { chat: { id: -952 }, message_id: 1 } } });
  assert.equal(store.get("tenants/C2/sessions/d2").deliveryStatus, "accepted");
  assert.equal(store.get("tenants/C1/sessions/d3").deliveryStatus, "new");

  // Сеть, где раньше у точек были свои боты: точка со своим ботом остаётся
  // за ним, точка без бота — за ботом с наименьшим id. Дублей нет.
  store.set("tenants/L1", { name: "Лес 1", timezone: TZ });
  store.set("tenants/L2", { name: "Лес 2", timezone: TZ });
  await tg.handleSetup(mkReq({ tenantId: "L1", token: "444444:" + "d".repeat(35) }), mkRes());
  await tg.handleSetup(mkReq({ tenantId: "L2", token: "555555:" + "e".repeat(35) }), mkRes());
  store.set("chains/ch2", { name: "Лес" });
  for (const t of ["L1", "L2"]) store.set(`tenants/${t}`, { ...store.get(`tenants/${t}`), chainId: "ch2" });
  store.set("tenants/L3", { name: "Лес 3", chainId: "ch2", timezone: TZ });
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L1" }), res);
  assert.deepEqual(res.body.chain, { name: "Лес", points: ["Лес 1", "Лес 3"], home: "Лес 1", separate: ["Лес 2"] });
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L2" }), res);
  assert.equal(res.body.chain, null, "у точки со своим ботом — свой бот, как раньше");
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L3" }), res);
  assert.equal(res.body.chain.home, "Лес 1");
  // Кабинет точки со своим ботом предлагает перейти на бот сети,
  // бот сети показывает, какие точки пока со своими ботами.
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L2" }), res);
  assert.deepEqual(res.body.chainBot, { username: "bot444_bot", home: "Лес 1", name: "Лес" });
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L1" }), res);
  assert.deepEqual(res.body.chain.separate, ["Лес 2"]);
  assert.equal(res.body.chainBot, null);
  await tg.handleAccess(mkReq({ tenantId: "L1", allowed: [{ id: 801, name: "Влад", role: "owner" }] }), mkRes());
  await tg.handleAccess(mkReq({ tenantId: "L2", allowed: [{ id: 801, name: "Влад", role: "staff" }, { id: 802, name: "Повар", role: "staff" }] }), mkRes());
  await assert.rejects(tg.handleJoinChain(mkReq({ tenantId: "L1" }), mkRes()), /и есть бот сети/);
  await assert.rejects(tg.handleJoinChain(mkReq({ tenantId: "L3" }), mkRes()), /уже на боте сети/);
  res = mkRes();
  await tg.handleJoinChain(mkReq({ tenantId: "L2" }), res);
  assert.deepEqual(res.body, { ok: true, username: "bot444_bot" });
  await tick(); await tick();
  assert.ok(!store.has("telegramBots/L2"), "бот точки отключён");
  assert.ok(sent.some((m) => m.token.startsWith("555") && m.method === "deleteWebhook"));
  assert.deepEqual(store.get("telegramBots/L1").allowed, [{ id: 801, name: "Влад", role: "owner" }, { id: 802, name: "Повар", role: "staff" }],
    "список доступа объединён, права бота сети не понижены");
  res = mkRes();
  await tg.handleStatus(mkReq({ tenantId: "L2" }), res);
  assert.equal(res.body.username, "bot444_bot");
  assert.deepEqual(res.body.chain, { name: "Лес", points: ["Лес 1", "Лес 2", "Лес 3"], home: "Лес 1", separate: [] });
  // Бот сети уже показывает точку — без ожидания пересчёта точек
  sent.length = 0;
  await tg.handleHook(mkReq({ message: { chat: { id: 801, type: "private" }, from: { id: 801 }, text: "/start" } },
    { "x-telegram-bot-api-secret-token": store.get("telegramBots/L1").hookSecret }), mkRes(), "L1");
  assert.ok(sent.some((m) => m.body.chat_id === 801 && /сеть «Лес» \(3 точки\)/.test(m.body.text)));

  // Итоги сети в 10:00 — чистая функция
  const cs = tgmod.buildChainSummary({ chainName: "Ромашка", label: "за 09.10", points: [
    { name: "Арбат", sessions: [{ status: "closed", orderItems: [{ name: "Чай", price: 100, qty: 2 }], paymentCash: 200 }], audit: [] },
    { name: "Центр", sessions: [], audit: [{ action: "order_item_voided", amount: 50 }], notes: ["смена кассы не закрыта с 02.10 12:57"] },
  ] });
  assert.match(cs, /^📊 Сеть «Ромашка» — итоги за 09\.10/);
  assert.match(cs, /Выручка: 200 ₽\nЧеков: 1 · средний чек 200 ₽\nОплаты: наличные 200 ₽/);
  assert.match(cs, /📍 Арбат: 200 ₽ · 1 чек\. · средний 200 ₽\n📍 Центр: продаж не было/);
  assert.match(cs, /• Центр: удалено позиций: 1 на 50 ₽\n• Центр: смена кассы не закрыта с 02\.10 12:57/);
  assert.equal(tgmod.staleCashText(new Date(Date.now() - 2 * H), TZ), null);
  assert.match(tgmod.staleCashText(new Date(Date.now() - 30 * H), TZ), /^смена кассы не закрыта с \d\d\.\d\d \d\d:\d\d/);
  assert.equal(tgmod.menuKeyboard().keyboard[0][0].text, "💰 Выручка сегодня", "у одиночного заведения — без кнопки точки");
  // Меню отчётов не закреплено: в Telegram у поля ввода значок-клавиатура —
  // меню можно свернуть и открыть снова (как у других ботов).
  assert.equal(tgmod.menuKeyboard().is_persistent, false);
  assert.equal(tgmod.menuKeyboard("Арбат").keyboard[0][0].text, "📍 Арбат");

  // Перезапуск сервера: прошедшие сутки берутся из файла, не из Firestore.
  const tg2 = tgmod.createTelegram(deps);
  tg2.start();
  await tick(); await tick(); await tick();
  before = closedReads;
  sent.length = 0;
  await tg2.handleHook(mkReq({ callback_query: { id: "rw", from: { id: 701 }, data: "r:week", message: { chat: { id: 701 }, message_id: 1 } } },
    { "x-telegram-bot-api-secret-token": store.get("telegramBots/C1").hookSecret }), mkRes(), "C1");
  const weekAfter = sent.filter((m) => m.method === "sendMessage" && m.body.chat_id === 701).pop().body.text;
  assert.match(weekAfter, /Итого: 5\s000 ₽ · 5 чек\./);
  assert.equal(closedReads, before, "после перезапуска неделя — из файла на сервере");
  require("fs").rmSync(cacheDir, { recursive: true, force: true });
  // Оформление: заголовок и подписи жирным, пользовательский текст экранирован.
  assert.equal(tgmod.fmtTg("📊 Кафе <А&Б> — итоги\n\nВыручка: 100 ₽\nТоп продаж:\n1. Чай <b> — 100 ₽"),
    "<b>📊 Кафе &lt;А&amp;Б&gt; — итоги</b>\n\n<b>Выручка:</b> 100 ₽\n<b>Топ продаж:</b>\n1. Чай &lt;b&gt; — 100 ₽");
  // Смена кассы закрыта с расхождением наличных — сигнал владельцу (следит сервер).
  {
    const ts = (ms) => ({ toMillis: () => ms });
    const at = Date.parse("2026-11-14T20:30:00Z");
    const base = { status: "closed", closedAt: ts(at), closingExpectedCash: 15000, zNumber: 12 };
    const opt = { venue: "Кафе", tz: "Europe/Moscow", since: at - 1000 };
    const short = tgmod.cashCloseAlert({ ...base, closingCountedCash: 13800 }, opt);
    assert.ok(/НЕДОСТАЧЕЙ 1\s200 ₽/.test(short) && /Z-отчёт №12/.test(short) && /23:30/.test(short), short);
    assert.ok(/излишком 500 ₽/.test(tgmod.cashCloseAlert({ ...base, closingCountedCash: 15500 }, opt)));
    assert.equal(tgmod.cashCloseAlert({ ...base, closingCountedCash: 14999.5 }, opt), null, "копейки округления — не сигнал");
    assert.equal(tgmod.cashCloseAlert({ ...base, closingCountedCash: 15000 }, opt), null, "сошлось — тишина");
    assert.equal(tgmod.cashCloseAlert({ ...base, status: "open", closingCountedCash: 0 }, opt), null, "смена открыта");
    assert.equal(tgmod.cashCloseAlert({ status: "closed", closedAt: ts(at) }, opt), null, "без пересчёта — не о чем сигналить");
    assert.equal(tgmod.cashCloseAlert({ ...base, closingCountedCash: 0 }, { ...opt, since: at + 1 }), null, "закрыта до запуска бота — не повторяем");
    assert.ok(/Точка 2 · смена/.test(tgmod.cashCloseAlert({ ...base, closingCountedCash: 0 }, { ...opt, label: "Точка 2" })));
  }
  // Подпись итогов смены и рабочие сутки.
  {
    const ts = (ms) => ({ toMillis: () => ms });
    const o = Date.parse("2026-11-20T11:02:00Z"); // 14:02 МСК
    const c = Date.parse("2026-11-20T23:15:00Z"); // 02:15 МСК 21.11
    assert.equal(tgmod.shiftSummaryLabel({ status: "closed", zNumber: 12, openedAt: ts(o), closedAt: ts(c) }, "Europe/Moscow").label, "смены · 20.11, 14:02–02:15");
    assert.equal(tgmod.shiftSummaryLabel({ status: "open", openedAt: ts(o) }, "Europe/Moscow"), null);
    // Образец владельца (22.11.2026) — слово в слово.
    const per = { from: 0, to: Date.now() + 1e6 };
    const ses = Object.assign([
      { status: "closed", closedAt: ts(1000), orderItems: [{ name: "Кальян", price: 12473, qty: 1 }], paymentCard: 12473 },
      { status: "closed", closedAt: ts(2000), orderItems: [{ name: "Чай", price: 2681, qty: 1 }], paymentCash: 2681 },
      { status: "closed", closedAt: ts(3000), orderItems: [{ name: "Пиво", price: 1210, qty: 1 }], paymentComp: 1210 },
    ], { period: per });
    const voids = [1000, 1000, 1000, 700].map((amount) => ({ action: "order_item_voided", amount }));
    assert.equal(tgmod.buildShiftSummary({ venueName: "Колибри", label: "смены · 21.11, 17:10–02:43", sessions: ses, audit: voids,
      shift: { closingCollected: 2681, closingLeftCash: 0 } }).replace(/\u00a0/g, " "), [
      "📊 Колибри — итоги смены · 21.11, 17:10–02:43",
      "",
      "К оплате: 16 364 ₽",
      "Оплачено картой: 12 473 ₽",
      "Оплачено наличными: 2 681 ₽",
      "Оплачено терминалом: 0 ₽",
      "За счёт заведения: 1 210 ₽",
      "Инкассация: 2 681 ₽",
      "Наличные в кассе: 0 ₽",
      "",
      "⚠️ Обратите внимание:",
      "• удалено позиций: 4 на 3 700 ₽",
    ].join("\n"));
    assert.equal(tgmod.businessDayKeyOf(new Date(c), "Europe/Moscow"), "2026-11-20", "закрытие в 02:15 — сутки 20.11");
    assert.equal(tgmod.businessDayKeyOf(new Date(Date.parse("2026-11-21T04:00:00Z")), "Europe/Moscow"), "2026-11-21", "07:00 — уже 21.11");
    // Смена 19.12 16:00 → 20.12 12:56: утром 20.12 ушли итоги за 19.12, днём —
    // итоги смены (отметка 20.12). Утренние итоги за 19.12 второй раз не идут.
    assert.equal(tgmod.summaryDone("2026-12-20", "2026-12-19"), true, "отметка следующих суток закрывает прошедшие");
    assert.equal(tgmod.summaryDone("2026-12-19", "2026-12-19"), true);
    assert.equal(tgmod.summaryDone("2026-12-18", "2026-12-19"), false);
    assert.equal(tgmod.summaryDone("", "2026-12-19"), false);
    assert.equal(tgmod.laterDay("2026-12-20", "2026-12-19"), "2026-12-20", "отметка не уезжает назад");
    assert.equal(tgmod.laterDay("2026-12-19", "2026-12-20"), "2026-12-20");
    assert.equal(tgmod.laterDay("", "2026-12-20"), "2026-12-20");
  }
  // Сторож 24-часовой смены ККТ: за час — предупреждение со сроком, после суток — тревога.
  {
    const ts = (ms) => ({ toMillis: () => ms });
    const opened = Date.parse("2026-11-14T07:00:00Z"); // 10:00 по Москве
    const sh = { status: "open", openedAt: ts(opened) };
    const o = (h) => ({ venue: "Кафе", tz: "Europe/Moscow", now: opened + h * 3600e3 });
    assert.equal(tgmod.longShiftAlert(sh, o(22.9)), null, "до 23 часов тишина");
    const soon = tgmod.longShiftAlert(sh, o(23.2));
    assert.equal(soon.level, "soon");
    assert.ok(/открыта 23 ч \(с 10:00\)/.test(soon.text) && /до 10:00/.test(soon.text), soon.text);
    const late = tgmod.longShiftAlert(sh, o(25));
    assert.equal(late.level, "expired");
    assert.ok(/больше 24 часов/.test(late.text) && /не пробивает/.test(late.text), late.text);
    assert.equal(tgmod.longShiftAlert({ ...sh, status: "closed" }, o(30)), null, "закрытая смена — не о чем");
    assert.equal(tgmod.longShiftAlert({ status: "open" }, o(30)), null, "без времени открытия — молчим");
    assert.ok(/Точка 2 · кассовая/.test(tgmod.longShiftAlert(sh, { ...o(23.5), label: "Точка 2" }).text));
  }

  // Токен отозван в BotFather: первое «Unauthorized» — отметка, дальше сообщения не уходят, в кабинете — предупреждение.
  {
    const tokB = "111111:" + "a".repeat(35);
    revokedTokens.add(tokB);
    // Владелец в личном чате — чтобы бот было куда писать.
    const cfgNow = store.get("telegramBots/A");
    cfgNow.ownerChats = [{ id: 777, title: "Владелец" }];
    cfgNow.allowed = [...(cfgNow.allowed || []), { id: 777, name: "Владелец", role: "owner" }];
    await tg.handleSetup(mkReq({ tenantId: "A", token: tokB }), mkRes()); // тот же бот — список людей сохраняется
    await new Promise((r) => setTimeout(r, 50));
    const before = sent.filter((x) => x.token === tokB && x.method === "sendMessage").length;
    await tg.ownerAlert("A", "проверка 1");
    await new Promise((r) => setTimeout(r, 50));
    const after1 = sent.filter((x) => x.token === tokB && x.method === "sendMessage").length;
    await tg.ownerAlert("A", "проверка 2");
    await tg.ownerAlert("A", "проверка 3");
    await new Promise((r) => setTimeout(r, 50));
    const after3 = sent.filter((x) => x.token === tokB && x.method === "sendMessage").length;
    assert.ok(after1 > before, "первое сообщение пробовали отправить");
    assert.equal(after3, after1, "после Unauthorized сообщения этому боту не уходят");
    assert.ok(store.get("telegramBots/A").tokenRevokedAt, "отметка в базе");
    const rs = mkRes();
    await tg.handleStatus(mkReq({ tenantId: "A" }), rs);
    assert.equal(rs.body.revoked, true, "кабинет знает, что бот отключён");
    revokedTokens.delete(tokB);
  }

  // Заведение удалили. Бот сети, подключённый в удалённой точке, переезжает к
  // живой — вместе с людьми, карточками и тем же секретом; последней точки не
  // стало (или заведение одно) — бот отключается, ключ и список людей стёрты.
  {
    const tokN = "987987:" + "n".repeat(35);
    store.set("tenants/N1", { name: "Север 1", chainId: "ch9", timezone: "Europe/Moscow" });
    store.set("tenants/N2", { name: "Север 2", chainId: "ch9", timezone: "Europe/Moscow" });
    await tg.handleSetup(mkReq({ tenantId: "N1", token: tokN }), mkRes());
    Object.assign(store.get("telegramBots/N1"), { allowed: [{ id: 501, name: "Хозяин", role: "owner" }], ownerChats: [{ id: 501, title: "Хозяин" }] });
    store.set("telegramBots/N1/cards/s1", { chat: 501, msg: 7 });
    const was = { ...store.get("telegramBots/N1") };
    await tick();
    store.set("tenants/N1", { ...store.get("tenants/N1"), status: "deleted" });
    assert.equal(await tg.forgetVenue("N1", { chainAlive: true }), "N2");
    await tick();
    const now = store.get("telegramBots/N2");
    assert.equal(store.get("telegramBots/N1"), undefined);
    assert.equal(store.get("telegramBots/N1/cards/s1"), undefined);
    assert.deepEqual([now.tokenEnc, now.hookSecret, now.allowed], [was.tokenEnc, was.hookSecret, was.allowed]);
    assert.deepEqual(store.get("telegramBots/N2/cards/s1"), { chat: 501, msg: 7 });
    const hook = sent.filter((x) => x.token === tokN && x.method === "setWebhook").pop();
    assert.ok(hook.body.url.endsWith("/tgHook/N2"), hook.body.url);
    const rh = mkRes();
    await tg.handleHook(mkReq({ message: { chat: { id: 501, type: "private" }, from: { id: 501 }, text: "/menu" } }, { "x-telegram-bot-api-secret-token": was.hookSecret }), rh, "N2");
    assert.equal(rh.code, 200, "бот отвечает на новом адресе");
    assert.equal(await tg.forgetVenue("N1", { chainAlive: true }), "", "второй раз делать нечего");
    assert.equal(await tg.forgetVenue("N2", { chainAlive: false }), "off");
    assert.equal(store.get("telegramBots/N2"), undefined);
    assert.ok(sent.some((x) => x.token === tokN && x.method === "deleteWebhook"), "вебхук снят");
  }

  console.log("SIM OK");
  process.exit(0);
})().catch((e) => { console.error("SIM FAIL", e); process.exit(1); });
