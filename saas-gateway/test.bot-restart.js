"use strict";
/**
 * Бот заведения и перезапуск сервера. Сервер обновляется по нескольку раз в
 * день, и каждый раз бот несколько секунд не слушает базу. Всё, что за это
 * время случилось (недостача, итоги смены, плохая оценка, новые блюда, отмена
 * брони), владелец обязан узнать — и ровно один раз.
 */
process.env.TELEGRAM_SECRET_KEY = "k";
const fs = require("fs"), os = require("os"), path = require("path");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bot-restart-"));
process.env.TELEGRAM_CACHE_DIR = path.join(dir, "cache");
const assert = require("node:assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const tgmod = require("./telegram");

const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const store = createLocalDb({ admin });
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const H = 3600e3;

// Слежение за базой, которое можно оборвать, — как будто процесс умер.
let offs = [];
const watchable = (q) => new Proxy(q, {
  get(t, k) {
    if (k === "onSnapshot") return (...a) => { const off = t.onSnapshot(...a); offs.push(off); return off; };
    const v = t[k];
    if (typeof v !== "function") return v;
    return (...a) => { const r = v.apply(t, a); return r && typeof r === "object" && typeof r.onSnapshot === "function" ? watchable(r) : r; };
  },
});
const sent = [];
let slow = 0;
let killed = false;
let life = 0; // который по счёту запуск: умерший процесс ничего не шлёт
const deps = {
  db: () => watchable(store), admin, publicUrl: "https://pii.zalpos.ru/saas", HttpError: Error,
  verifyAuth: async () => ({ uid: "u" }), parseJsonBody: async () => ({}), readBody: async () => "", sendJson: () => {}, requireTenantRole: async () => {},
  fetchImpl: async (url, o) => {
    const method = url.split("/").pop();
    const b = JSON.parse(o.body);
    const mine = life;
    if (slow && method === "sendMessage") await wait(slow);
    if (killed || mine !== life) return new Promise(() => {}); // процесс умер, не дождавшись ответа
    if (method === "sendMessage") sent.push(`${b.chat_id}${b.message_thread_id ? `/${b.message_thread_id}` : ""}: ${tgmod.stripHtml(b.text)}`);
    return { ok: true, json: async () => ({ ok: true, result: { message_id: 1, is_forum: true } }) };
  },
};
let bot;
const up = async () => { killed = false; life++; bot = tgmod.createTelegram(deps); bot.start(); await wait(200); };
/** polite — остановка по команде (обновление), иначе процесс убили. */
const down = async (polite) => {
  if (polite && bot.stop) bot.stop();
  else await wait(1100); // память пишется на диск раз в секунду
  for (const off of offs) { try { off(); } catch (_) { /* уже */ } }
  offs = [];
};
const t = store.collection("tenants").doc("v");
const take = (re) => { const a = sent.filter((x) => re.test(x)); for (const x of a) sent.splice(sent.indexOf(x), 1); return a; };

async function scenario(polite) {
  const p = polite ? "a" : "b";
  fs.rmSync(process.env.TELEGRAM_CACHE_DIR, { recursive: true, force: true }); // бот только что подключили
  const now = Date.now();
  const shift = (id, ago, extra) => t.collection("shifts").doc(p + id).set({ status: "closed", openedAt: T(now - ago - 10 * H), closedAt: T(now - ago), ...extra });
  const short = { closingExpectedCash: 5000, closingCountedCash: 3800 };
  const order = (lines) => lines.map(([menuItemId, qty]) => ({ menuItemId, name: menuItemId, qty, price: 100, kind: "kitchen" }));
  await shift("old", 5 * H, short); // ещё до запуска — молчим
  await t.collection("sessions").doc(p + "s1").set({ status: "active", tableId: "t1", tableName: "1", orderItems: order([["Суп", 1]]) });
  await t.collection("reservations").doc(p + "r1").set({ status: "new", startTime: T(now + 5 * H), guestsCount: 2, tableId: "t1", createdAt: T(now - H) });
  await t.collection("shifts").doc(p + "long").set({ status: "open", openedAt: T(now - 25 * H) });
  await wait(20);
  await up();
  assert.equal(take(/открыта больше 24/).length, 1, "смена больше суток — сигнал");
  assert.deepEqual(take(/НЕДОСТАЧ|итоги смены|🆕|[Бб]ронь/), [], "старое при первом запуске не шлём");
  await t.collection("sessions").doc(p + "s1").update({ orderItems: order([["Суп", 1], ["Чай", 1]]) });
  await t.collection("staffShifts").doc(p + "w1").set({ status: "open", startedAt: T(Date.now() + 50), employeeId: "e1" });
  await wait(150);
  assert.equal(take(/🆕[\s\S]*Чай ×1/).length, 1);
  assert.equal(take(/Начал смену/).length, 1);

  await down(polite);
  // Сервера нет — а заведение работает.
  await shift("z", 1000, short);
  await shift("late", 30 * H, { closingExpectedCash: 100, closingCountedCash: 900 }); // закрыли без интернета вчера, дошло сейчас
  await t.collection("sessions").doc(p + "s1").update({ orderItems: order([["Суп", 2], ["Чай", 1]]) });
  await t.collection("sessions").doc(p + "s2").set({ status: "active", tableId: "t2", tableName: "2", orderItems: order([["Паста", 3]]) });
  await t.collection("reservations").doc(p + "r1").update({ status: "cancelled" });
  await t.collection("reviews").doc(p + "v1").set({ rating: 1, comment: "холодно", createdAt: T(Date.now()) });
  await t.collection("staffShifts").doc(p + "w1").update({ status: "closed", endedAt: T(Date.now()) });
  await wait(20);
  await up();
  await wait(150);
  const got = JSON.stringify(sent, null, 1);
  const one = (re, what) => assert.equal(take(re).length, 1, `${what}: ${got}`);
  one(/НЕДОСТАЧЕЙ/, "недостача");
  one(/излишком/, "излишек смены, закрытой без интернета");
  assert.equal(take(/^501: .*итоги смены/).length, 2, `итоги обеих смен: ${got}`);
  take(/^-900.*итоги смены/);
  one(/🆕[\s\S]*Суп ×1/, "добавили вторую порцию");
  one(/🆕[\s\S]*Паста ×3/, "новый стол");
  one(/Бронь отменена/, "отмена брони");
  one(/Низкая оценка/, "плохая оценка");
  one(/Закончил смену/, "ушёл со смены");
  assert.deepEqual(take(/открыта больше 24/), [], "о той же смене второй раз не пишем");

  // Ещё два перезапуска подряд — ничего не повторяется.
  for (let i = 0; i < 2; i++) { await down(polite); await up(); }
  assert.deepEqual(take(/НЕДОСТАЧ|излишк|итоги смены|🆕|[Бб]ронь|холодно|смену|открыта/), [], "повторы после перезапуска");

  // Остановка в миг, когда сообщение уже уходит, но не ушло.
  slow = 60;
  await shift("mid", 500, { closingExpectedCash: 9000, closingCountedCash: 1000 });
  await wait(25);
  killed = true;
  await down(polite);
  slow = 0;
  await up();
  await wait(100);
  assert.equal(take(/НЕДОСТАЧЕЙ 8/).length, 1, "сообщение, которое не успело уйти, уходит после запуска");
  assert.equal(take(/^501: .*итоги смены/).length, 1, "и итоги этой смены");
  // Правка давно закрытой смены (сверка кассы) — не повод писать снова.
  await t.collection("shifts").doc(p + "z").update({ note: "сверено" });
  await t.collection("shifts").doc(p + "old").update({ note: "сверено" });
  await wait(150);
  assert.deepEqual(take(/НЕДОСТАЧ|^501: .*итоги смены/), [], "правка старой смены");
  await down(polite);
  sent.length = 0;
  for (const c of ["shifts", "sessions", "reservations", "reviews", "staffShifts"]) for (const d of (await t.collection(c).get()).docs) await d.ref.delete();
  await wait(20);
}

(async () => {
  await t.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  await store.collection("telegramBots").doc("v").set({
    tokenEnc: tgmod.encrypt(tgmod.secretKey(), "1:t"), allowed: [{ id: 501, role: "owner" }], ownerChats: [{ id: 501 }],
    staffChat: { id: -900, topics: { orders: 11, bookings: 12, kitchen: 13, bar: 14, hookah: 15, cash: 16 }, topicsCheckedAt: Date.now() },
  });
  await scenario(true);
  console.log("  ✓ обновление сервера: ничего не потеряно и не повторено");
  await scenario(false);
  console.log("  ✓ процесс убили: то же самое");
  fs.rmSync(dir, { recursive: true, force: true });
  process.exit(0);
})().catch((e) => { console.error(e); fs.rmSync(dir, { recursive: true, force: true }); process.exit(1); });
