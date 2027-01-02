"use strict";
// Антифрод (antifraud.js): какие действия подозрительны и сколько весят,
// повторы за день, недостача и выплаты без комментария, сводка по людям,
// ссылки на запись камер (Hikvision, Dahua, свой шаблон; без паролей),
// сигнал в бот один раз, права.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const A = require("./antifraud");

const TID = "t1";
const store = createLocalDb({ admin });
let clock = Date.UTC(2026, 11, 4, 18); // 4 декабря, 21:00 по Москве
const sent = [];
const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager", [`${TID}_kassa`]: "employee" };
const af = A.createAntifraud({
  db: () => store, admin, now: () => clock, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  ownerAlert: async (tid, text) => { sent.push(text); return true; },
});
const call = async (uid, body) => {
  const res = {};
  try { await af.handle({ uid, body: { tenantId: TID, ...body } }, res); } catch (e) { res.code = e.status; res.body = { error: e.message }; }
  return res;
};
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const min = 60000;
const t = store.collection("tenants").doc(TID);

(async () => {
  // Чистые правила
  assert.equal(A.classify({ action: "discount_applied", details: { percent: 10 } }), null, "10% — ниже порога");
  assert.equal(A.classify({ action: "discount_applied", details: { percent: 20, card: "123" } }), null, "по карте гостя — нормально");
  assert.equal(A.classify({ action: "discount_applied", details: { percent: 30 } }).weight, 3);
  assert.equal(A.classify({ action: "order_item_voided", details: { approvedBy: "staff:a" } }).weight, 1);
  assert.equal(A.classify({ action: "timer_changed", details: { minutes: 30 } }), null, "добавили время — не подозрительно");
  assert.equal(A.classify({ action: "timer_changed", details: { minutes: -30 } }).kind, "timer");
  const pinc = A.classify({ action: "pin_bruteforce", details: { fails: 7, where: "login" } });
  assert.deepEqual([pinc.kind, pinc.weight], ["pin", 3], "подбор PIN — важное, в бот");
  assert.match(pinc.note, /7 неверных подряд · вход в кассу/);

  // Камеры: любая марка — готовые шаблоны, свой шаблон, «только время»; пароль из адреса отрезается.
  const cams = A.cleanCameras([
    { name: "Касса", host: "rtsp://admin:pass@192.168.1.64", vendor: "hikvision", channel: 2 },
    { name: "Зал", host: "10.0.0.5:8554", vendor: "dahua", channel: 1 },
    { name: "Бар", host: "192.168.1.70", vendor: "uniview", channel: 3 },
    { name: "Сервер", host: "192.168.1.10", vendor: "macroscop", channel: "3f2a-9b" },
    { name: "Своя", vendor: "template", template: "http://nvr.local:81/playback?cam=5&from={start:iso}&to={end:iso}" },
    { name: "Старая", vendor: "timeonly" },
    { name: "Плохая", host: "evil host/../", vendor: "hikvision" },
    { name: "С паролем в шаблоне", vendor: "template", template: "rtsp://u:p@x.local/{start}" },
    { name: "Чужая метка", vendor: "template", template: "rtsp://x.local/{cmd}" },
    { name: "Не тот протокол", vendor: "template", template: "javascript:alert(1)//{start}" },
  ]);
  assert.deepEqual(cams.map((c) => c.name), ["Касса", "Зал", "Бар", "Сервер", "Своя", "Старая"]);
  assert.equal(cams[0].host, "192.168.1.64", "логин и пароль не храним");
  // 05.12.2026: любые марки — Xiaomi и другие облачные «только время», адрес не обязателен;
  // LTV — семейство Hikvision; список марок отдаётся кабинету с семейством и подсказкой.
  const more = A.cleanCameras([
    { name: "Кухня", vendor: "xiaomi" },
    { name: "Вход", vendor: "tapo", host: "192.168.1.90" },
    { name: "Склад", vendor: "ltv", host: "192.168.1.50", channel: 2 },
    { name: "Без адреса", vendor: "ltv" },
  ]);
  assert.deepEqual(more.map((c) => [c.name, c.vendor, c.host || "", c.pattern ? "link" : "time"]), [
    ["Кухня", "xiaomi", "", "time"], ["Вход", "tapo", "192.168.1.90", "time"], ["Склад", "ltv", "192.168.1.50", "link"]]);
  assert.match(more[2].pattern, /^rtsp:\/\/192\.168\.1\.50:554\/Streaming\/tracks\/201/);
  assert.ok(Object.keys(A.CAMERA_VENDORS).length >= 30, "больше 30 марок");
  assert.equal(A.CAMERA_VENDORS.xiaomi.app, "приложение Mi Home (Xiaomi Home)");
  const at = Date.UTC(2026, 11, 4, 17, 30, 0); // 20:30 по Москве
  const link = (k) => A.cameraLink(cams[k], at, "Europe/Moscow");
  // Преролл: запись с 7 секунд до события (Vision AI), конец — через 2 минуты.
  assert.equal(link(0), "rtsp://192.168.1.64:554/Streaming/tracks/201?starttime=20261204T202953Z&endtime=20261204T203200Z");
  assert.equal(link(1), "rtsp://10.0.0.5:8554/cam/playback?channel=1&subtype=0&starttime=2026_12_04_20_29_53&endtime=2026_12_04_20_32_00");
  assert.equal(link(2), `rtsp://192.168.1.70:554/c3/b${(at - 7000) / 1000}/e${(at + 120000) / 1000}/replay/`);
  assert.equal(link(3), "http://192.168.1.10:8080/mobile?channelid=3f2a-9b&mode=archive&starttime=04.12.2026%2020%3A29%3A53&isForward=true");
  assert.equal(link(4), "http://nvr.local:81/playback?cam=5&from=2026-12-04T20:29:53&to=2026-12-04T20:32:00");
  assert.equal(link(5), "", "только время — без ссылки");
  // Тот же образец проверяет касса (test/camera_links_test.dart) — форматы должны совпадать.
  assert.equal(A.fillPattern("x/{start:ru}/{end:date}/{start:time}/{start}", at, "Europe/Moscow"), "x/04.12.2026%2020%3A29%3A53/2026-12-04/20:29:53/20261204T202953");
  // Заведение выбрало «за 15 секунд»: начало записи сдвигается, конец — нет.
  assert.equal(A.fillPattern("{start:time}", at, "Europe/Moscow", 15), "20:29:45");
  assert.equal(A.fillPattern("{start:time}", at, "Europe/Moscow", 10), "20:29:50");
  assert.equal(A.fillPattern("{start:time}", at, "Europe/Moscow", 99), "20:29:53", "непонятное — 7 с");
  assert.deepEqual(A.PREROLLS, [7, 10, 15]);

  // Данные заведения
  await t.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  const L = t.collection("auditLog");
  let n = 0;
  const log = (action, whoId, over = {}) => L.doc(`l${n++}`).set({ action, employeeName: `staff:${whoId}`, tableName: "Стол 5", amount: 0, details: {}, createdAt: ts(clock - 30 * min), ...over });
  await log("closed_without_payment", "ivan", { amount: 2400, details: { reason: "гость ушёл" } });
  for (let i = 0; i < 3; i++) await log("order_item_voided", "ivan", { amount: 350, details: { item: "Латте", reason: "ошибка" }, createdAt: ts(clock - (40 + i) * min) });
  await log("discount_applied", "olga", { details: { percent: 50 } });
  await log("discount_applied", "olga", { details: { percent: 5 } });
  await log("order_item_voided", "olga", { amount: 100, details: { item: "Чай", approvedBy: "staff:boss" }, createdAt: ts(clock - 9 * 86400000) });
  await t.collection("shifts").doc("s1").set({ status: "closed", closedAt: ts(clock - 60 * min), closingExpectedCash: 10000, closingCountedCash: 8500, closedBy: "staff:ivan", zNumber: 12 });
  await t.collection("cashOps").doc("c1").set({ type: "payout", amount: 3000, comment: "", employeeId: "olga", createdAt: ts(clock - 20 * min) });
  await t.collection("cashOps").doc("c2").set({ type: "payout", amount: 500, comment: "поставщик хлеба", employeeId: "olga", createdAt: ts(clock - 20 * min) });

  assert.equal((await call("mgr", {})).code, 403, "управляющему — нет");
  let r = await call("owner", { days: 7 });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const kinds = r.body.incidents.map((i) => i.kind).sort();
  assert.deepEqual(kinds, ["discount", "nopay", "payout", "shortage", "void", "void", "void"]);
  const ivan = r.body.people.find((p) => p.who === "staff:ivan");
  assert.equal(ivan.count, 5);
  // nopay 4 + 3 отмены по 2 + повтор +2 + недостача 1500 ₽ → 4 = 16
  assert.equal(ivan.score, 16);
  assert.equal(r.body.people[0].who, "staff:ivan", "сверху — у кого больше");
  assert.equal(r.body.totals.shortage, 1500);
  assert.equal(r.body.totals.nopay, 2400);
  assert.ok(r.body.incidents.find((i) => i.kind === "void" && i.repeat === 3), "третий раз за день помечен");

  // Камеры в настройках → у события ссылки на запись.
  r = await call("owner", { action: "settings", days: 7, settings: { alerts: true, discountPct: 15, cameras: [{ name: "Касса", host: "192.168.1.64", vendor: "hikvision", channel: 1 }] } });
  assert.equal(r.body.settings.cameras.length, 1);
  assert.match(r.body.incidents[0].cameras[0].url, /^rtsp:\/\/192\.168\.1\.64:554\/Streaming\/tracks\/101\?starttime=/);
  assert.deepEqual((await t.collection("meta").doc("cameras").get()).data(), { cameras: [{ name: "Касса", pattern: "rtsp://192.168.1.64:554/Streaming/tracks/101?starttime={start:hik}&endtime={end:hik}" }] }, "касса получает только шаблон");
  r = await call("owner", { days: 30 });
  assert.equal(r.body.incidents.length, 8, "за 30 дней — и старая отмена");

  // Сигнал в бот: важные новые — один раз, без имён.
  assert.ok((await af.checkTenant(TID, { venue: "Кафе" })) >= 3);
  assert.match(sent[0], /Закрыт без оплаты · Стол 5 · 2\s400 ₽/);
  assert.match(sent[0], /Недостача при закрытии смены/);
  assert.ok(!/ivan|olga|staff:/.test(sent[0]), "без имён и номеров сотрудников");
  clock += 10 * min;
  assert.equal(await af.checkTenant(TID, { venue: "Кафе" }), 0, "повторно о тех же — нет");
  await log("refund", "olga", { amount: 900, createdAt: ts(clock - min) });
  assert.equal(await af.checkTenant(TID, { venue: "Кафе" }), 1);
  assert.match(sent[1], /Возврат чека/);
  clock += 10 * min;
  await log("bill_receipt_cancelled", "olga", { amount: 700, createdAt: ts(clock - min) });
  assert.equal(await af.checkTenant(TID, { venue: "Кафе" }), 1);
  assert.match(sent[2], /Отменён кассовый чек до оплаты/);
  // Камеры с кассы (Админ → «Камеры»): касса — устройство-сотрудник.
  r = await call("kassa", { action: "cameras" });
  assert.equal(r.code, 200);
  assert.equal(r.body.cameras[0].name, "Касса");
  assert.ok(r.body.vendors.some((v) => v.id === "dahua"));
  assert.equal(r.body.incidents, undefined, "касса не видит сводку по людям");
  r = await call("kassa", { action: "summary" });
  assert.equal(r.code, 403, "сводка — только владельцу и администратору");
  r = await call("kassa", { action: "saveCameras", employeeName: "Анна", cameras: [
    { name: "Бар", vendor: "dahua", host: "admin:secret@192.168.1.70", channel: "2" },
    { name: "Вход", vendor: "timeonly" },
  ] });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.cameras.map((c) => c.name), ["Бар", "Вход"]);
  assert.equal(r.body.cameras[0].host, "192.168.1.70", "логин и пароль из адреса не сохраняем");
  assert.deepEqual((await t.collection("meta").doc("cameras").get()).data().cameras[1], { name: "Вход", pattern: "" });
  const logged = (await t.collection("auditLog").where("action", "==", "cameras_changed").get()).docs.map((d) => d.data());
  assert.equal(logged.length, 1, "изменение камер — в журнал действий");
  assert.equal(logged[0].employeeName, "Анна");
  r = await call("kassa", { action: "saveCameras", cameras: [{ name: "X", vendor: "template", template: "rtsp://1.2.3.4/{cmd}" }] });
  assert.equal(r.code, 400, "непонятный шаблон — не сохраняем молча");
  r = await call("stranger", { action: "cameras" });
  assert.equal(r.code, 403, "чужой — нет");
  console.log("antifraud: все проверки прошли");
  process.exit(0);
})().catch((e) => { console.error("FAIL antifraud", e); process.exit(1); });
