"use strict";
// «Нам доверяют» (showcase.js): включает только владелец, один раз и с
// галочкой; выключить из кабинета нельзя; на сайте — пока подписка действует
// и ещё 14 дней после; без демо, удалённых, названий 18+ и ФИО ИП; убрать —
// только из панели платформы.
const fs = require("fs");
const os = require("os");
const path = require("path");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "showcase-"));
Object.assign(process.env, {
  PORT: "8101", DATA_BACKEND: "local", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0",
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const { createShowcase, subscriptionShows, publicName } = require("./showcase");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const DAY = 86400000;
const now = Date.now();
const tests = [];
const test = (n, f) => tests.push([n, f]);
const doc = (p) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop());
const set = (p, d) => doc(p).set(d);
const get = async (p) => (await doc(p).get()).data() || {};

class HttpError extends Error { constructor(status, msg) { super(msg); this.status = status; } }
let bodyOf = {};
const sc = createShowcase({
  db: () => store, admin, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }),
  parseJsonBody: async (req) => bodyOf[req.uid] || {},
  sendJson: (res, code, data) => { res.code = code; res.data = data; },
  requireTenantRole: async (t, uid, roles) => {
    const m = await get(`tenantMembers/${t}_${uid}`);
    if (m.status !== "active" || !roles.includes(m.role)) throw new HttpError(403, "нет прав");
  },
  requireChainRole: async (c, uid, roles) => {
    const m = await get(`chainMembers/${c}_${uid}`);
    if (m.status !== "active" || !roles.includes(m.role)) throw new HttpError(403, "нет прав");
  },
  requireSuperAdmin: async (d) => { if (d.uid !== "root") throw new HttpError(403, "не админ"); },
  writeAuditLog: async () => {}, clientIp: () => "203.0.113.7", graceDays: 14,
  publicUrl: "https://pii.zalpos.ru/saas",
});
const call = async (fn, uid, body) => {
  bodyOf[uid] = body;
  const res = { setHeader() {} };
  await fn({ uid, headers: { "user-agent": "test" } }, res);
  return res;
};
const venue = async (id, owner, extra = {}, sub = { status: "active", currentPeriodEnd: T(now + 20 * DAY) }) => {
  await set(`tenants/${id}`, { status: "active", ownerUserId: owner, name: `Кафе ${id}`, ...extra });
  await set(`tenantMembers/${id}_${owner}`, { tenantId: id, userId: owner, role: "owner", status: "active" });
  await set(`subscriptions/${id}`, { tenantId: id, ...sub });
};

test("подписка: действует, просрочка до 14 дней видна, дальше — нет", () => {
  assert.ok(subscriptionShows({ status: "active" }, now, 14));
  assert.ok(subscriptionShows({ status: "trial", trialEndsAt: T(now + DAY) }, now, 14));
  assert.ok(subscriptionShows({ status: "past_due", pastDueSince: T(now - 13 * DAY) }, now, 14));
  assert.ok(!subscriptionShows({ status: "past_due", pastDueSince: T(now - 15 * DAY) }, now, 14));
  assert.ok(!subscriptionShows({ status: "cancelled" }, now, 14));
  assert.ok(!subscriptionShows(null, now, 14));
  assert.equal(server.GRACE_PERIOD_DAYS, 14, "данные хранятся 14 дней");
});

test("название: без 18+ и без ФИО предпринимателя", () => {
  assert.equal(publicName("  Кофейня  Зерно "), "Кофейня Зерно");
  assert.equal(publicName("Кальянная №1"), "");
  assert.equal(publicName("Hookah Place"), "");
  assert.equal(publicName("ИП Иванов И.И."), "");
  assert.equal(publicName("ООО Ромашка"), "");
  assert.equal(publicName("Ипподром"), "Ипподром", "«Ип» в начале слова — не ИП");
});

test("включает только владелец, с галочкой; повтор не меняет первое согласие; выключить нельзя", async () => {
  await venue("A", "uA");
  await set("tenantMembers/A_uM", { tenantId: "A", userId: "uM", role: "manager", status: "active" });
  await assert.rejects(call(sc.handle, "uM", { tenantId: "A", action: "enable", consent: true }), /нет прав/);
  await assert.rejects(call(sc.handle, "uA", { tenantId: "A", action: "enable" }), /галочку/);
  let r = await call(sc.handle, "uA", { tenantId: "A", action: "get" });
  assert.equal(r.data.on, false, "по умолчанию выключено");
  r = await call(sc.handle, "uA", { tenantId: "A", action: "enable", consent: true, edition: "Редакция № 15 от 14 декабря 2026 г." });
  assert.equal(r.data.on, true);
  const first = await get("showcase/t_A");
  assert.equal(first.acceptedIp, "203.0.113.7");
  assert.equal(first.acceptedUid, "uA");
  assert.match(first.edition, /Редакция № 15/);
  await call(sc.handle, "uA", { tenantId: "A", action: "enable", consent: true });
  assert.equal((await get("showcase/t_A")).acceptedAt.toMillis(), first.acceptedAt.toMillis(), "дата согласия не перезаписывается");
  await assert.rejects(call(sc.handle, "uA", { tenantId: "A", action: "disable" }), /Неизвестное действие/);
  await assert.rejects(call(sc.handle, "uA", { tenantId: "A", action: "remove" }), /Неизвестное действие/);
});

test("сайт: только с согласием, без демо и удалённых; после окончания подписки — ещё 14 дней", async () => {
  await set("tenants/A/branding/config", { logoUrl: "https://pii.zalpos.ru/branding/A/logo.png?v=5", appName: "Кофейня Зерно" });
  await set("tenants/A/meta/venueProfile", { address: "г. Санкт-Петербург, Невский пр., 28" });
  await venue("B", "uB"); // без согласия
  await venue("D", "uD", { demo: true });
  await set("showcase/t_D", { billingId: "D", isChain: false, on: true, acceptedAt: T(now) });
  await venue("K", "uK", { name: "Кальянная Дым" });
  await set("showcase/t_K", { billingId: "K", isChain: false, on: true, acceptedAt: T(now) });
  await venue("P", "uP", {}, { status: "past_due", pastDueSince: T(now - 10 * DAY) });
  await set("showcase/t_P", { billingId: "P", isChain: false, on: true, acceptedAt: T(now) });
  await venue("Q", "uQ", {}, { status: "past_due", pastDueSince: T(now - 20 * DAY) });
  await set("showcase/t_Q", { billingId: "Q", isChain: false, on: true, acceptedAt: T(now) });
  await venue("X", "uX", { status: "deleted" });
  await set("showcase/t_X", { billingId: "X", isChain: false, on: true, acceptedAt: T(now) });
  sc.resetCache();
  const res = await call(sc.handlePublic, "anon", {});
  const names = res.data.venues.map((v) => v.name).sort();
  assert.deepEqual(names, ["Кафе P", "Кофейня Зерно"]);
  const a = res.data.venues.find((v) => v.name === "Кофейня Зерно");
  assert.equal(a.logo, "https://pii.zalpos.ru/saas/brandingLogoFile?tenantId=A", "логотип — через сервер");
  assert.equal(a.city, "Санкт-Петербург", "город — из адреса, без улицы");
  assert.ok(!JSON.stringify(res.data).match(/uA|203\.0\.113|ownerUserId/), "наружу — без служебных данных");
});

test("сеть: включает владелец сети, на сайте — название сети", async () => {
  await set("chains/C1", { status: "active", ownerUserId: "uC", name: "Сеть Пекарни" });
  await set("chainMembers/C1_uC", { chainId: "C1", userId: "uC", role: "owner", status: "active" });
  await set("subscriptions/C1", { chainId: "C1", status: "active" });
  await set("tenants/C1p", { status: "active", chainId: "C1", name: "Пекарня на Невском" });
  await set("tenantMembers/C1p_uO", { tenantId: "C1p", userId: "uO", role: "owner", status: "active" });
  await assert.rejects(call(sc.handle, "uO", { tenantId: "C1p", action: "enable", consent: true }), /нет прав/, "владелец точки — не владелец сети");
  await call(sc.handle, "uC", { tenantId: "C1p", action: "enable", consent: true });
  sc.resetCache();
  const res = await call(sc.handlePublic, "anon", {});
  assert.ok(res.data.venues.some((v) => v.name === "Сеть Пекарни"));
});

test("панель: убрать по заявлению и вернуть — только администратор платформы", async () => {
  await assert.rejects(call(sc.handleAdmin, "uA", { action: "remove", id: "t_A" }), /не админ/);
  const list = await call(sc.handleAdmin, "root", { action: "list" });
  assert.ok(list.data.rows.find((r) => r.id === "t_A" && r.shown));
  await call(sc.handleAdmin, "root", { action: "remove", id: "t_A", reason: "Заявление от 14.12" });
  let pub = await call(sc.handlePublic, "anon", {});
  assert.ok(!pub.data.venues.some((v) => v.name === "Кофейня Зерно"), "убрано сразу");
  const r = await call(sc.handle, "uA", { tenantId: "A", action: "get" });
  assert.equal(r.data.removed, true);
  await call(sc.handleAdmin, "root", { action: "restore", id: "t_A" });
  pub = await call(sc.handlePublic, "anon", {});
  assert.ok(pub.data.venues.some((v) => v.name === "Кофейня Зерно"));
  await assert.rejects(call(sc.handleAdmin, "root", { action: "remove", id: "../x" }), /Неверная запись/);
});

test("отзыв: пишет владелец, на сайте — только после проверки; правка снова ждёт проверки", async () => {
  await assert.rejects(call(sc.handle, "uB", { tenantId: "B", action: "review", text: "Хорошая касса, перешли за вечер без проблем." }), /Сначала включите/);
  await assert.rejects(call(sc.handle, "uA", { tenantId: "A", action: "review", text: "Лучшая касса в городе, всем советуем!" }), /Уберите «Лучшая»/);
  await assert.rejects(call(sc.handle, "uA", { tenantId: "A", action: "review", text: "Пишите на shop@mail.ru, всё расскажем" }), /Уберите «shop@mail.ru»/);
  const r = await call(sc.handle, "uA", { tenantId: "A", action: "review", text: "Перешли за один вечер, касса работает и без интернета." });
  assert.equal(r.data.review.status, "pending");
  sc.resetCache();
  let pub = await call(sc.handlePublic, "anon", {});
  assert.equal(pub.data.venues.find((v) => v.name === "Кофейня Зерно").review, null, "до проверки отзыва на сайте нет");
  await assert.rejects(call(sc.handleAdmin, "uA", { action: "approveReview", id: "t_A" }), /не админ/);
  await call(sc.handleAdmin, "root", { action: "approveReview", id: "t_A" });
  pub = await call(sc.handlePublic, "anon", {});
  assert.match(pub.data.venues.find((v) => v.name === "Кофейня Зерно").review, /за один вечер/);
  await call(sc.handle, "uA", { tenantId: "A", action: "review", text: "Перешли за один вечер, персонал освоил кассу за день." });
  pub = await call(sc.handlePublic, "anon", {});
  assert.equal(pub.data.venues.find((v) => v.name === "Кофейня Зерно").review, null, "изменённый отзыв снова ждёт проверки");
  await call(sc.handleAdmin, "root", { action: "rejectReview", id: "t_A", reason: "Уточните" });
  const g = await call(sc.handle, "uA", { tenantId: "A", action: "get" });
  assert.equal(g.data.review.status, "rejected");
  assert.equal(g.data.review.reason, "Уточните");
  await call(sc.handle, "uA", { tenantId: "A", action: "review", text: "" });
  assert.equal((await call(sc.handle, "uA", { tenantId: "A", action: "get" })).data.review, null, "отзыв можно удалить");
  assert.equal((await call(sc.handle, "uA", { tenantId: "A", action: "get" })).data.on, true, "а показ заведения остаётся");
});

(async () => {
  let ok = 0;
  for (const [name, fn] of tests) {
    try { await fn(); ok++; } catch (e) { console.error("FAIL", name, e); process.exitCode = 1; }
  }
  try {
    const { cleanPlace } = require("./showcase.js");
    assert.deepStrictEqual(cleanPlace("  Санкт-Петербург,   Шушары "), { text: "Санкт-Петербург, Шушары" });
    assert.deepStrictEqual(cleanPlace(""), { text: "" });
    assert.ok(cleanPlace("Шушары, ул. Пушкинская").error);
    assert.ok(cleanPlace("Шушары, Пушкинская 5").error);
    assert.ok(cleanPlace("СПб, д. Шушары").error);
    assert.ok(cleanPlace("https://x.ru").error);
    assert.ok(cleanPlace("а".repeat(61)).error);
    console.log("showcase: город и район — ок");
  } catch (e) { console.error("FAIL город и район", e); process.exitCode = 1; }
  console.log(`showcase: ${ok} из ${tests.length} проверок`);
  process.exit(process.exitCode || 0);
})();

