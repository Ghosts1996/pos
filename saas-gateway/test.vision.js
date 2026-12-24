"use strict";
// ZalPOS Vision AI (vision.js): 8 правил риска и их границы, время события
// при отложенной отправке с кассы (occurred_at_utc), без дублей (ключ
// идемпотентности), точность «−7 секунд», галочка 152-ФЗ (IP, время, кто),
// шифрование ключей облака (в базе нет открытого токена, наружу — ****1234),
// приём событий камер с подписью HMAC-SHA256 и без файлов, доставка тревог с
// повтором, поиск камер Ivideon и TRASSIR, права, ничего про запись видео в коде.
const assert = require("assert/strict");
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { encrypt, decrypt } = require("./telegram");
const V = require("./vision");
const A = require("./antifraud");

process.env.WEBHOOKS_ALLOW_HTTP = "1";
const TID = "t1";
const KEY = crypto.randomBytes(32);
const store = createLocalDb({ admin });
let clock = Date.UTC(2026, 11, 5, 17, 30, 0); // 5 декабря, 20:30 по Москве
const tg = [];
const mx = [];
const mails = [];
let tgUp = true;
const roles = { [`${TID}_owner`]: "owner", [`${TID}_kassa`]: "employee", [`${TID}_mgr`]: "manager" };
const vision = V.createVision({
  db: () => store, admin, HttpError, now: () => clock, allowPrivate: true, allowHttp: true, backoffMs: 30000,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  readBody: async (req) => req.raw || "",
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  clientIp: (req) => req.ip || "203.0.113.7",
  encrypt: (v) => encrypt(KEY, v), decrypt: (v) => decrypt(KEY, v),
  ownerAlertTelegram: async (tid, text) => { if (!tgUp) return false; tg.push(text); return true; },
  ownerAlertMax: async (tid, text) => { mx.push(text); return true; },
  getMailer: () => ({ send: async (m) => { mails.push(m); } }),
});
const call = async (uid, body, extra = {}) => {
  const res = {};
  try { await vision.handle({ uid, body: { tenantId: TID, ...body }, headers: {}, ...extra }, res); } catch (e) { res.code = e.status; res.body = { error: e.message }; }
  return res;
};
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const t = store.collection("tenants").doc(TID);
const sec = 1000;
const min = 60000;

(async () => {
  // ------------------------------------------------------------ 1. правила и границы
  const R = V.RULE_DEFAULTS;
  const s = (a) => V.scoreAudit(a, R);
  // PHANTOM_SALE: > 300 ₽ и > 15 с, без чека.
  assert.equal(s({ action: "cart_cleared", amount: 300, details: { openSec: 40 } }), null, "ровно 300 ₽ — не фантом");
  assert.equal(s({ action: "cart_cleared", amount: 301, details: { openSec: 15 } }), null, "ровно 15 с — не фантом");
  assert.equal(s({ action: "cart_cleared", amount: 301, details: { openSec: 16, receipt: true } }), null, "с чеком — не фантом");
  const ph = s({ action: "cart_cleared", amount: 301, details: { openSec: 16, items: 2 } });
  assert.equal(ph.code, "PHANTOM_SALE");
  assert.deepEqual([V.CODES.PHANTOM_SALE.score, V.CODES.PHANTOM_SALE.severity], [95, "CRITICAL"]);
  // ITEM_REMOVED_AFTER_PRECHECK: только после предчека.
  assert.equal(s({ action: "order_item_removed", amount: 500, details: { item: "Стейк" } }), null);
  assert.equal(s({ action: "order_item_voided", amount: 500, details: { item: "Стейк", afterPrecheck: true } }).code, "ITEM_REMOVED_AFTER_PRECHECK");
  assert.equal(V.CODES.ITEM_REMOVED_AFTER_PRECHECK.score, 90);
  // CASH_DRAWER_OPENED_NO_SALE: ящик не продажей и не возвратом.
  for (const reason of ["cash_sale", "refund", "change", "cash_in", "cash_out"]) assert.equal(s({ action: "drawer_opened", details: { reason } }), null, reason);
  assert.equal(s({ action: "drawer_opened", details: { reason: "manual" } }).code, "CASH_DRAWER_OPENED_NO_SALE");
  assert.equal(s({ action: "drawer_opened", details: {} }).code, "CASH_DRAWER_OPENED_NO_SALE", "без причины — тоже");
  // TABLE_TIMER_MANIPULATION: уменьшили или сбросили; добавили — нормально.
  assert.equal(s({ action: "timer_changed", details: { minutes: 30 } }), null);
  assert.equal(s({ action: "timer_changed", details: { minutes: -1 } }).code, "TABLE_TIMER_MANIPULATION");
  assert.equal(s({ action: "timer_changed", details: { minutes: 0, reset: true } }).code, "TABLE_TIMER_MANIPULATION");
  // MANUAL_DISCOUNT_ABUSE: > 15 % без карты.
  assert.equal(s({ action: "discount_applied", details: { percent: 15 } }), null, "ровно 15 % — порог не превышен");
  assert.equal(s({ action: "discount_applied", details: { percent: 16, card: "777" } }), null, "по карте гостя — нормально");
  assert.equal(s({ action: "discount_applied", details: { percent: 16 } }).code, "MANUAL_DISCOUNT_ABUSE");
  assert.equal(V.CODES.MANUAL_DISCOUNT_ABUSE.score, 75);
  // SERIAL_VOID_CASHIER: > 3 отмен или > 5 % выручки смены.
  const voids = (n, amount) => Array.from({ length: n }, (_, i) => ({ action: "order_item_voided", employeeId: "e1", amount, createdAt: ts(clock - i * min) }));
  assert.deepEqual(V.serialVoids(voids(3, 10), 10000, R), [], "3 мелкие отмены — не серия");
  assert.equal(V.serialVoids(voids(4, 10), 10000, R).length, 1, "4 отмены — серия");
  assert.deepEqual(V.serialVoids(voids(9, 10).map((v) => ({ ...v, details: { draft: true } })), 10000, R), [], "поправил набор до отправки на кухню — не отмены");
  assert.equal(V.serialVoids(voids(4, 10).map((v) => ({ ...v, details: { draft: true, afterPrecheck: true } })), 10000, R).length, 1, "после предчека — отмены");
  assert.deepEqual(V.serialVoids(voids(2, 250), 10000, R), [], "ровно 5 % — не серия");
  assert.deepEqual(V.serialVoids(voids(1, 900), 10000, R), [], "одна крупная отмена — не серия (её ловят другие правила)");
  const big = V.serialVoids(voids(2, 250.5), 10000, R);
  assert.deepEqual([big.length, big[0].pct], [1, 5.01], "две отмены больше 5 % выручки — серия");
  // Пересидка: оплаченное время кончилось > 15 мин назад и после него ничего не заказывали.
  const end = clock - 16 * min;
  assert.equal(V.overstays([{ id: "s1", status: "active", plannedEnd: ts(clock - 15 * min), orderItems: [] }], clock, R).length, 0, "ровно 15 мин — ещё нет");
  assert.equal(V.overstays([{ id: "s1", status: "active", plannedEnd: ts(end), orderItems: [] }], clock, R).length, 1);
  assert.equal(V.overstays([{ id: "s1", status: "active", plannedEnd: ts(end), orderItems: [{ since: end + min }] }], clock, R).length, 0, "дозаказали — не пересидка");
  assert.equal(V.overstays([{ id: "s1", status: "active", orderType: "takeaway", plannedEnd: ts(end), orderItems: [] }], clock, R).length, 0, "с собой — без таймера");
  // Движение у ящика: наличный чек в окне ±10 с — нормально.
  const at = clock;
  assert.equal(V.cashNear(at, { sessions: [{ status: "closed", paymentCash: 500, closedAt: ts(at + 10 * sec) }] }, R), true, "+10 с — в окне");
  assert.equal(V.cashNear(at, { sessions: [{ status: "closed", paymentCash: 500, closedAt: ts(at - 11 * sec) }] }, R), false, "−11 с — вне окна");
  assert.equal(V.cashNear(at, { sessions: [{ status: "closed", paymentCash: 0, paymentCard: 500, closedAt: ts(at) }] }, R), false, "оплата картой — ящик не нужен");
  assert.equal(V.cashNear(at, { logs: [{ action: "drawer_opened", details: { reason: "cash_sale" }, createdAt: ts(at - 5 * sec) }] }, R), true);
  assert.equal(V.cashNear(at, { ops: [{ type: "payout", createdAt: ts(at + 3 * sec) }] }, R), true, "выплата из кассы — законное открытие");
  assert.equal(V.CODES.UNREGISTERED_DRAWER_MOTION.score, 90);
  assert.deepEqual([V.CODES.RECEIPT_SUBTITLES_STREAM.score, V.CODES.RECEIPT_SUBTITLES_STREAM.severity], [0, "INFO"]);
  assert.equal(Object.keys(V.CODES).length, 8);

  // ------------------------------------------------------------ 2. ссылки −7 секунд
  const cams = V.cleanVisionCameras([
    { name: "Касса", vendor: "hikvision", host: "admin:pw@192.168.1.64", channel: 1 },
    { name: "Облако", provider: "custom_cloud", cameraId: "cam-7", pattern: "https://video.example.ru/archive/{camera}?from={start:unixms}&to={end:unixms}", liveUrl: "https://video.example.ru/live/cam-7.m3u8", bind: { kind: "pos", id: "k1", name: "Касса 1" } },
    { name: "Ivideon", provider: "ivideon", cameraId: "100-abc:0" },
  ]);
  assert.equal(cams.length, 3);
  assert.equal(cams[0].host, "192.168.1.64", "логин и пароль из адреса не храним");
  assert.equal(cams[1].liveKind, "hls");
  const links = V.deepLinks(cams, at, "Europe/Moscow");
  assert.equal(links[0].url, "rtsp://192.168.1.64:554/Streaming/tracks/101?starttime=20261205T202953Z&endtime=20261205T203200Z", "регистратор: местное время, −7 с");
  assert.equal(links[1].url, `https://video.example.ru/archive/cam-7?from=${at - 7000}&to=${at + 120000}`, "облако: миллисекунды UTC, −7 с");
  assert.equal(links[1].start_utc, new Date(at - 7000).toISOString());
  assert.equal(links[1].preroll_sec, 7);
  assert.equal(links[2].local_time, "05.12.2026 20:29:53", "пояс заведения");
  assert.deepEqual([links[2].exact, links[2].url], [false, "https://my.ivideon.com/"], "без шаблона — облако и точное время");
  assert.equal(V.deepLinks(cams, at, "Asia/Novosibirsk")[2].local_time, "06.12.2026 00:29:53", "другой пояс — другое местное время");
  // Ссылки просмотра: http — только в сети заведения, без паролей.
  assert.equal(V.cleanLiveUrl("http://192.168.1.64/mjpeg"), "http://192.168.1.64/mjpeg");
  assert.equal(V.cleanLiveUrl("http://example.ru/live"), null, "внешний http — нет");
  assert.equal(V.cleanLiveUrl("https://u:p@example.ru/live"), "https://example.ru/live", "логин и пароль из ссылки не хранятся");
  // RTSP — касса играет сама; пароль из вставленной ссылки (почта с «@», «#» в пароле) отрезается.
  assert.equal(V.cleanLiveUrl("rtsp://192.168.0.154:554/stream1"), "rtsp://192.168.0.154:554/stream1");
  assert.equal(V.cleanLiveUrl("rtsp://me@mail.ru:#x7Pass@192.168.0.154:554/stream1"), "rtsp://192.168.0.154:554/stream1");
  assert.equal(V.liveKindOf("rtsp://192.168.0.154:554/stream1"), "rtsp");
  assert.equal(V.cleanLiveUrl("https://video.example.ru/@kafe/live?u=a@b.ru"), "https://video.example.ru/@kafe/live?u=a@b.ru", "«@» в пути страницы — не логин");
  assert.equal(V.cleanRemoteUrl("rtsp://kafe.keenetic.pro:5554/stream1"), "rtsp://kafe.keenetic.pro:5554/stream1");
  assert.equal(V.cleanRemoteUrl("rtsp://a:b@kafe.keenetic.pro:5554/s"), "rtsp://kafe.keenetic.pro:5554/s");
  assert.equal(V.cleanRemoteUrl("http://kafe.ru/x"), null, "снаружи — только rtsp/https");
  {
    const cams = V.cleanVisionCameras([{ name: "Касса", provider: "local", vendor: "tapo", host: "192.168.0.154",
      liveUrl: "rtsp://me@mail.ru:secret@192.168.0.154:554/stream1", remoteUrl: "rtsp://kafe.keenetic.pro:5554/stream1" }]);
    assert.equal(cams.length, 1);
    assert.equal(cams[0].liveUrl, "rtsp://192.168.0.154:554/stream1");
    assert.ok(!JSON.stringify(cams).includes("secret"), "пароль камеры не попадает в базу");
    const pub = V.publicCameras(cams)[0];
    assert.equal(pub.remoteUrl, "rtsp://kafe.keenetic.pro:5554/stream1");
    assert.equal(pub.vendor, "tapo");
    assert.equal(pub.liveKind, "rtsp");
  }
  assert.equal(V.cleanLiveUrl("javascript:alert(1)"), null);
  assert.equal(V.liveKindOf("http://10.0.0.5/video.cgi"), "mjpeg");
  assert.equal(V.liveKindOf("https://x.ru/snapshot.jpg"), "jpeg");
  assert.equal(V.liveKindOf("https://open.ivideon.com/embed/v3/?camera=1"), "embed");
  assert.equal(V.cleanVisionCameras([{ provider: "custom_cloud", pattern: "https://x.ru/{cmd}" }]).length, 0, "неизвестная метка — не сохраняем");
  // Касса и старый адрес видят то же самое (antifraud.cameraLink).
  assert.equal(A.cameraLink(cams[1], at, "Europe/Moscow"), links[1].url);

  // ------------------------------------------------------------ 3. подпись и разбор событий камер
  const secret = "vsec_test_secret_123456";
  const body = JSON.stringify({ event: "motion", zone: "drawer", camera: "Касса", occurred_at: new Date(at).toISOString(), id: "ev-1" });
  const tsec = Math.floor(clock / 1000);
  const good = `t=${tsec},v1=${crypto.createHmac("sha256", secret).update(`${tsec}.${body}`).digest("hex")}`;
  assert.equal(V.verifySignature(secret, body, { "x-zalpos-signature": good }, clock), "");
  assert.equal(V.verifySignature(secret, body + " ", { "x-zalpos-signature": good }, clock), "mismatch", "тело подменили");
  assert.equal(V.verifySignature(secret, body, { "x-zalpos-signature": good }, clock + 301 * sec), "expired", "повтор старого события");
  assert.equal(V.verifySignature(secret, body, { "x-signature": `sha256=${crypto.createHmac("sha256", secret).update(body).digest("hex")}` }, clock), "");
  assert.equal(V.verifySignature(secret, body, {}, clock), "missing");
  const pe = V.parseInbound(JSON.parse(body), clock);
  assert.deepEqual([pe.kind, pe.at, pe.id], ["drawer_motion", at, "ev-1"]);
  assert.equal(V.parseInbound({ event: "motion", zone: "hall", ts: Math.floor(at / 1000) }, clock).kind, "motion");
  assert.equal(V.parseInbound({ event: "motion", zone: "drawer", ts: clock + 10 * 86400000 }, clock).at, clock + 60000, "время из будущего обрезаем");
  assert.equal(V.mask("tok_abcdef1234"), "****1234");
  assert.equal(V.mask("abc"), "****");

  // ------------------------------------------------------------ 4. настройки: галочка 152-ФЗ, шифр, маска
  await t.set({ name: "Лаунж «Тест»", status: "active", timezone: "Europe/Moscow" });
  await t.collection("settings").doc("sessionDuration").set({ unlimited: false, minutes: 120 });
  let r = await call("kassa", { action: "saveCameras", cameras: [{ name: "Касса", vendor: "hikvision", host: "192.168.1.64", channel: 1 }] });
  assert.equal(r.code, 412, "без галочки 152-ФЗ камеры не сохраняются");
  assert.match(r.body.error, /152-ФЗ/);
  r = await call("kassa", { action: "saveCameras", legalAccepted: true, employeeName: "Аня", cameras: [
    { name: "Касса", vendor: "hikvision", host: "admin:pw@192.168.1.64", channel: 1, bind: { kind: "pos", id: "k1", name: "Касса 1" }, liveUrl: "http://192.168.1.64/mjpeg" },
    { name: "Облако", provider: "custom_cloud", cameraId: "cam-7", pattern: "https://video.example.ru/archive/{camera}?from={start:unixms}" },
  ] }, { ip: "198.51.100.10" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.cameras.length, 2);
  assert.equal(r.body.legal.acceptedIp, "198.51.100.10");
  assert.equal(r.body.legal.acceptedUserId, "kassa");
  assert.equal(r.body.legal.acceptedAt, clock);
  const cfgDoc = (await t.collection("antifraudSettings").doc("main").get()).data();
  assert.equal(cfgDoc.vision.legal_accepted_ip, "198.51.100.10");
  const meta = (await t.collection("meta").doc("cameras").get()).data();
  assert.equal(meta.cameras[1].pattern, "https://video.example.ru/archive/cam-7?from={start:unixms}", "касса получает готовый шаблон");
  assert.equal(meta.cameras[0].liveKind, "mjpeg");
  assert.ok(!JSON.stringify(meta).includes("pw"), "пароль регистратора кассе не уходит");
  // Повторное сохранение — галочка уже стоит, второй раз не спрашиваем.
  r = await call("kassa", { action: "saveCameras", cameras: r.body.cameras });
  assert.equal(r.code, 200);
  // Ключ облака: в базе — только шифр AES-256-GCM, наружу — маска.
  const TOKEN = "ivd_live_9f8e7d6c5b4a1234";
  r = await call("owner", { action: "settings", settings: { provider: "ivideon", apiKey: TOKEN, enabled: true, channels: { telegram: true, max: true, email: "owner@example.ru" } } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.apiKeyMask, "****1234");
  assert.ok(!JSON.stringify(r.body).includes(TOKEN), "ключ не возвращается");
  const raw = JSON.stringify((await t.collection("antifraudSettings").doc("main").get()).data());
  assert.ok(!raw.includes(TOKEN), "в базе нет открытого ключа");
  const enc = (await t.collection("antifraudSettings").doc("main").get()).data().vision.apiKeyEnc;
  assert.match(enc, /^v1:/);
  assert.equal(decrypt(KEY, enc), TOKEN, "шифр расшифровывается ключом сервера");
  // Права: касса не меняет правила и каналы; посторонний — ничего.
  assert.equal((await call("kassa", { action: "settings", settings: { enabled: false } })).code, 403);
  assert.equal((await call("stranger", { action: "get" })).code, 403);

  // ------------------------------------------------------------ 5. журнал кассы → события (офлайн, без дублей)
  const L = t.collection("auditLog");
  // Касса была без связи 2 часа: запись пришла сейчас, а время — момент нажатия.
  const offlineAt = clock - 2 * 3600 * 1000;
  await L.doc("a1").set({ action: "cart_cleared", employeeName: "staff:e1", tableName: "Стол 4", amount: 1250, sessionId: "s-4",
    details: { openSec: 95, items: 3, deviceId: "dev-1", employeeId: "e1", tableId: "tb4" }, createdAt: ts(offlineAt), occurredAt: offlineAt });
  await vision.handleAudit(TID, "a1", (await L.doc("a1").get()).data());
  await vision.handleAudit(TID, "a1", (await L.doc("a1").get()).data()); // повтор отправки
  let evs = (await t.collection("fraudEvents").get()).docs.map((d) => d.data());
  assert.equal(evs.length, 1, "повтор с кассы не задваивает событие");
  const e1 = evs[0];
  assert.equal(e1.event_code, "PHANTOM_SALE");
  assert.equal(e1.occurred_at_utc, new Date(offlineAt).toISOString(), "время события — момент нажатия на кассе");
  assert.deepEqual([e1.risk_score, e1.severity, e1.financial_impact, e1.pos_terminal_id, e1.employee_id, e1.receipt_id], [95, "CRITICAL", 1250, "dev-1", "e1", "s-4"]);
  assert.equal(e1.delivery_status, "pending");
  assert.equal(e1.is_reviewed, false);
  const pos = e1.video_deep_links.find((l) => l.camera === "Касса");
  assert.equal(pos.start_utc, new Date(offlineAt - 7000).toISOString(), "ссылка — с 7 секунд до события");
  assert.match(e1.idempotency_key, /^audit:a1:PHANTOM_SALE$/);
  // Обычное действие — не событие.
  await L.doc("a2").set({ action: "timer_changed", employeeName: "staff:e1", amount: 0, details: { minutes: 30 }, createdAt: ts(clock) });
  await vision.handleAudit(TID, "a2", (await L.doc("a2").get()).data());
  assert.equal((await t.collection("fraudEvents").get()).size, 1);

  // ------------------------------------------------------------ 6. доставка: TG + MAX + почта, повтор с паузой
  tgUp = false;
  const mxBefore = mx.length;
  await vision.dispatchTenant(TID);
  evs = (await t.collection("fraudEvents").get()).docs.map((d) => d.data());
  assert.equal(evs[0].delivery_status, "sent", "MAX и почта дошли — событие доставлено");
  assert.equal(mx.length, mxBefore + 1);
  assert.equal(mails.length, 1);
  assert.equal(mails[0].to, "owner@example.ru");
  assert.ok(!/staff:e1|Аня/.test(mx[mx.length - 1]), "в мессенджер — без имён сотрудников");
  assert.match(mx[mx.length - 1], /Фантомная продажа[\s\S]*риск 95\/100[\s\S]*1\s250 ₽/);
  assert.match(mx[mx.length - 1], /Смотреть момент \(−7 с\): https:\/\/video\.example\.ru/, "в MAX — ссылка на момент");
  assert.match(mails[0].text, /Смотреть момент/, "на почту — ссылка на момент");
  // Всё недоступно — повтор через 30 с, потом 60 с; после 8 попыток — «не доставлено».
  await t.collection("antifraudSettings").doc("main").set({ vision: { channels: { telegram: true, max: false, email: "" } } }, { merge: true });
  await vision.scanTenant(TID); // перечитать настройки
  await L.doc("a3").set({ action: "drawer_opened", employeeName: "staff:e2", amount: 0, details: { reason: "manual", deviceId: "dev-1" }, createdAt: ts(clock) });
  await vision.handleAudit(TID, "a3", (await L.doc("a3").get()).data());
  const drawerRef = (await t.collection("fraudEvents").where("event_code", "==", "CASH_DRAWER_OPENED_NO_SALE").get()).docs[0].ref;
  await vision.dispatchTenant(TID);
  let dr = (await drawerRef.get()).data();
  assert.deepEqual([dr.delivery_status, dr.attempts, dr.next_attempt_at], ["pending", 1, clock + 30000]);
  await vision.dispatchTenant(TID);
  assert.equal((await drawerRef.get()).data().attempts, 1, "до времени повтора не шлём");
  clock += 30000;
  await vision.dispatchTenant(TID);
  dr = (await drawerRef.get()).data();
  assert.deepEqual([dr.attempts, dr.next_attempt_at], [2, clock + 60000], "пауза растёт: 30 с → 60 с");
  tgUp = true;
  clock += 60000;
  await vision.dispatchTenant(TID);
  assert.equal((await drawerRef.get()).data().delivery_status, "sent");
  assert.match(tg[tg.length - 1], /Денежный ящик открыт без продажи/);
  // Telegram — иностранный сервис: только сухая сводка, ни ссылок на архив, ни камер, ни времени записи.
  for (const m of tg) {
    assert.ok(!/https?:|rtsp:|Смотреть момент|Запись:|Касса,|video\.example/.test(m), `в Telegram без ссылок на видео: ${m}`);
  }

  // ------------------------------------------------------------ 7. вход событий камер: подпись, без файлов
  r = await call("owner", { action: "inbound" });
  const { token, secret: vsec, path } = r.body;
  assert.match(token, /^[A-Za-z0-9]{32}$/);
  assert.match(vsec, /^vsec_/);
  assert.equal(path, `/api/v1/vision/inbound/${token}`);
  r = await call("owner", { action: "get" });
  assert.equal(r.body.inbound.secretMask, `****${vsec.slice(-4)}`, "секрет показывается один раз, потом — маска");
  assert.ok(!JSON.stringify((await t.collection("antifraudSettings").doc("main").get()).data()).includes(vsec), "секрет в базе — шифром");
  const inbound = async (raw, headers = {}) => {
    const res = {};
    await vision.handleInbound({ raw, headers: { "content-type": "application/json", ...headers } }, res, token);
    return res;
  };
  const sig = (b, tt = Math.floor(clock / 1000)) => `t=${tt},v1=${crypto.createHmac("sha256", vsec).update(`${tt}.${b}`).digest("hex")}`;
  const motionAt = clock - 20 * sec;
  const mBody = JSON.stringify({ event: "motion", zone: "drawer", camera: "Касса", occurred_at: new Date(motionAt).toISOString(), id: "m-1", snapshot: "data:image/jpeg;base64,AAAA" });
  let res = {};
  await vision.handleInbound({ raw: mBody, headers: { "content-type": "image/jpeg" } }, res, token);
  assert.equal(res.code, 415, "картинки и видео не принимаем");
  assert.equal((await inbound(mBody)).code, 401, "без подписи — нет");
  assert.equal((await inbound(mBody, { "x-zalpos-signature": sig(mBody + "x") })).code, 401, "подпись не того тела");
  res = {};
  await vision.handleInbound({ raw: mBody, headers: { "content-type": "application/json", "x-zalpos-signature": sig(mBody) } }, res, "WRONGTOKENWRONGTOKENWRONGTOKEN12");
  assert.equal(res.code, 404, "чужой адрес");
  r = await inbound(mBody, { "x-zalpos-signature": sig(mBody) });
  assert.deepEqual([r.code, r.body.accepted], [202, true]);
  assert.ok(!JSON.stringify(vision.pendingMotion.get(TID)).includes("base64"), "кадр из события не сохраняем");
  r = await inbound(JSON.stringify({ event: "test" }), { "x-zalpos-signature": sig(JSON.stringify({ event: "test" })) });
  assert.deepEqual([r.code, r.body.test], [200, true], "проверка связи от камеры");
  // Через минуту: наличного чека рядом нет → событие «движение у ящика».
  clock += 61 * sec;
  await vision.settleMotion(TID, { rules: R, cams: V.cleanVisionCameras(cfgDoc.cameras), tz: "Europe/Moscow" });
  const mv = (await t.collection("fraudEvents").where("event_code", "==", "UNREGISTERED_DRAWER_MOTION").get()).docs.map((d) => d.data());
  assert.equal(mv.length, 1);
  assert.equal(mv[0].occurred_at_utc, new Date(motionAt).toISOString());
  assert.equal(mv[0].video_deep_links[0].camera, "Касса", "движение у ящика — камера, привязанная к кассе");
  // Движение, а рядом наличный чек (+4 с) — не подозрительно.
  const m2At = clock - 30 * sec;
  await t.collection("sessions").doc("paid1").set({ status: "closed", paymentCash: 900, closedAt: ts(m2At + 4 * sec), tableName: "Стол 1" });
  const m2 = JSON.stringify({ event: "motion", zone: "cash_drawer", occurred_at: m2At, id: "m-2" });
  assert.equal((await inbound(m2, { "x-zalpos-signature": sig(m2) })).code, 202);
  clock += 61 * sec;
  await vision.settleMotion(TID, { rules: R, cams: [], tz: "Europe/Moscow" });
  assert.equal((await t.collection("fraudEvents").where("event_code", "==", "UNREGISTERED_DRAWER_MOTION").get()).size, 1, "с наличным чеком — без события");
  // Лимит: 120 событий в минуту на адрес.
  let last;
  for (let i = 0; i < 121; i++) last = await inbound("{}", {});
  assert.equal(last.code, 429);

  // ------------------------------------------------------------ 8. пересидка и серия отмен (проход раз в 30 с)
  clock += 61 * sec;
  await t.collection("sessions").doc("open1").set({ status: "active", tableId: "tb2", tableName: "Стол 2", plannedEnd: ts(clock - 20 * min), orderItems: [{ name: "Чай", qty: 1, since: clock - 90 * min }] });
  const sh0 = clock - 5 * 3600 * 1000;
  await t.collection("shifts").doc("sh1").set({ openedAt: ts(sh0), closedAt: ts(clock - min) });
  for (let i = 0; i < 4; i++) await L.doc(`v${i}`).set({ action: "order_item_voided", employeeName: "staff:e3", employeeId: "e3", amount: 100, details: { item: "Латте" }, createdAt: ts(sh0 + (i + 1) * 30 * min) });
  await vision.scanTenant(TID);
  await vision.scanTenant(TID); // второй проход ничего не задваивает
  const codes = (await t.collection("fraudEvents").get()).docs.map((d) => d.data().event_code).sort();
  assert.equal(codes.filter((c) => c === "TABLE_TIMER_MANIPULATION").length, 1, "пересидка — одно событие");
  assert.equal(codes.filter((c) => c === "SERIAL_VOID_CASHIER").length, 1, "серия отмен — одно событие");
  const tm = (await t.collection("fraudEvents").where("event_code", "==", "TABLE_TIMER_MANIPULATION").get()).docs[0].data();
  assert.equal(tm.details.overMin, 20);

  // ------------------------------------------------------------ 9. лента, KPI, «проверено», тестовое событие
  r = await call("owner", { action: "events", days: 7 });
  assert.equal(r.code, 200);
  assert.ok(r.body.kpi.critical >= 2);
  assert.equal(r.body.kpi.loss, 1250 + 400);
  assert.ok(r.body.people.length >= 2);
  assert.ok(r.body.events.every((e) => e.video_deep_links.every((l) => l.preroll_sec === 7)));
  r = await call("owner", { action: "events", days: 7, severity: "CRITICAL" });
  assert.ok(r.body.events.every((e) => e.severity === "CRITICAL"));
  const id0 = r.body.events[0].id;
  r = await call("owner", { action: "review", eventId: id0, comment: "Посмотрели запись — гость отказался" });
  assert.equal(r.code, 200);
  r = await call("owner", { action: "events", days: 7, unreviewed: true });
  assert.ok(!r.body.events.some((e) => e.id === id0));
  assert.equal((await call("kassa", { action: "review", eventId: id0 })).code, 403, "отмечает владелец или администратор");
  assert.equal((await call("kassa", { action: "testEvent" })).code, 200, "«Проверить связь» на кассе пишет тестовое событие");
  r = await call("owner", { action: "testEvent" });
  assert.equal(r.code, 200);
  assert.equal(r.body.event.video_deep_links[0].start_utc, new Date(clock - 5000 - 7000).toISOString(), "тестовое событие: −7 с");
  // Матрица сговора: пара e3 + e4 в одной смене, инциденты чаще нормы в 2,5+ раза.
  const H = 3600000;
  const base0 = clock - 30 * H;
  const shifts = [
    { employee: "e3", from: base0, to: base0 + 8 * H }, { employee: "e4", from: base0, to: base0 + 8 * H },
    { employee: "e5", from: base0 + 8 * H, to: base0 + 24 * H }, { employee: "e6", from: base0 + 8 * H, to: base0 + 24 * H },
  ];
  const incid = [1, 2, 3, 4, 5, 6].map((h) => ({ at: base0 + h * H })).concat([{ at: base0 + 12 * H }]);
  const cl = V.collusion(incid, shifts);
  assert.deepEqual(cl.map((p) => [p.a, p.b, p.incidents]), [["e3", "e4", 6]], "сговор — только пара с частыми инцидентами");
  assert.ok(cl[0].ratio >= 2.5);
  assert.deepEqual(V.collusion(incid.slice(0, 2), shifts), [], "меньше 3 инцидентов — не сговор");
  await t.collection("staffShifts").doc("ss1").set({ employeeId: "e3", startedAt: ts(clock - 6 * H), endedAt: ts(clock) });
  await t.collection("staffShifts").doc("ss2").set({ employeeId: "e4", startedAt: ts(clock - 6 * H), endedAt: ts(clock) });
  r = await call("owner", { action: "events", days: 7 });
  assert.ok(Array.isArray(r.body.collusion));
  // ИИ-разборы: события и сговор одной точки, сотрудники — номерами, события — метками [E1].
  const ctx = await vision.aiContext(TID, 7);
  assert.match(ctx.text, /\[E1\]/);
  assert.ok(!/staff:e|Аня/.test(ctx.text), "имена и номера сотрудников в ИИ не уходят");
  assert.ok(Object.keys(ctx.aliases).every((k) => /^Сотрудник №\d+$/.test(k)));
  assert.ok(ctx.refs.E1.video_deep_links.length > 0, "у метки — ссылки −7 с для кнопки на кассе");

  // Чек кассы: «Смотреть момент» по номеру чека.
  r = await call("kassa", { action: "events", days: 7, receiptId: "s-4" });
  assert.deepEqual(r.body.events.map((e) => e.event_code), ["PHANTOM_SALE"]);
  assert.ok(!r.body.people && !r.body.collusion && !r.body.kpi, "касса не видит риск по сотрудникам и сговор");
  // Вся лента нарушений — только владельцу и администратору.
  r = await call("kassa", { action: "events", days: 7 });
  assert.equal(r.code, 403, "лента нарушений без номера чека — не для кассы");

  // ------------------------------------------------------------ 10. поиск камер в облаках (подставные Ivideon и TRASSIR)
  const fake = http.createServer((req, res) => {
    const u = new URL(req.url, "http://x");
    res.setHeader("Content-Type", "application/json");
    if (u.pathname === "/cameras" && u.searchParams.get("op") === "FIND") {
      if (u.searchParams.get("access_token") !== TOKEN) { res.statusCode = 401; return res.end("{}"); }
      return res.end(JSON.stringify({ success: true, result: { items: [{ id: "100-abc:0", name: "Касса", online: true }, { id: "100-abc:1", name: "Зал", online: false }] } }));
    }
    if (u.pathname === "/login") return res.end(JSON.stringify(u.searchParams.get("password") === "trpass" ? { success: 1, sid: "S1" } : { success: "0", error_code: "invalid username or password" }));
    if (u.pathname === "/channels") return res.end(JSON.stringify({ channels: [{ guid: "thwfBTDO", name: "Касса" }], remote_channels: [{ guid: "Ab12Cd34", name: "Бар", server_name: "S2" }], zombies: [] }));
    if (u.pathname === "/health") return res.end(JSON.stringify({ channels_total: "2", channels_online: "2" }));
    res.statusCode = 404;
    res.end("{}");
  });
  await new Promise((ok) => fake.listen(0, "127.0.0.1", ok));
  const base = `http://127.0.0.1:${fake.address().port}`;
  process.env.VISION_IVIDEON_URL = base;
  r = await call("owner", { action: "discover", provider: "ivideon" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.cameras, [{ cameraId: "100-abc:0", name: "Касса", status: "online" }, { cameraId: "100-abc:1", name: "Зал", status: "offline" }]);
  r = await call("owner", { action: "discover", provider: "ivideon", apiKey: "wrong" });
  assert.equal(r.code, 400, "неверный токен — понятная ошибка");
  r = await call("owner", { action: "discover", provider: "trassir_cloud", trassirAddress: base, trassirLogin: "admin", apiKey: "trpass" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.cameras.map((c) => [c.cameraId, c.status]), [["thwfBTDO", "online"], ["Ab12Cd34", "online"]]);
  r = await call("owner", { action: "discover", provider: "trassir_cloud", trassirAddress: base, trassirLogin: "admin", apiKey: "bad" });
  assert.equal(r.code, 400);
  // Удачный поиск с новым ключом сохраняет облако и ключ (шифром) — «подключение в 2 клика».
  const saved = (await t.collection("antifraudSettings").doc("main").get()).data().vision;
  assert.deepEqual([saved.provider, saved.trassirLogin, saved.apiKeyMask], ["trassir_cloud", "admin", "****"]);
  assert.equal(decrypt(KEY, saved.apiKeyEnc), "trpass");
  r = await call("owner", { action: "test" });
  assert.deepEqual([r.body.cloud.ok, r.body.cloud.count, r.body.cloud.online], [true, 2, 2]);
  // Неудачный поиск ключ не меняет.
  await call("owner", { action: "discover", provider: "ivideon", apiKey: "wrong" });
  assert.equal((await t.collection("antifraudSettings").doc("main").get()).data().vision.provider, "trassir_cloud");
  fake.close();

  // ------------------------------------------------------------ 11. Zero-Video Footprint: в коде нет записи и обработки видео
  for (const f of ["vision.js", "antifraud.js"]) {
    const src = fs.readFileSync(`${__dirname}/${f}`, "utf8");
    assert.ok(!/ffmpeg|child_process|createWriteStream|writeFileSync|\.mp4|\.h264|getUserMedia/i.test(src), `${f}: никакой записи и обработки видео`);
  }
  const pkg = JSON.parse(fs.readFileSync(`${__dirname}/package.json`, "utf8"));
  assert.ok(!Object.keys({ ...pkg.dependencies, ...pkg.devDependencies }).some((d) => /ffmpeg|fluent|rtsp|opencv|face/i.test(d)), "нет библиотек видео и распознавания лиц");

  // Уборка: титры чеков (INFO) старше 7 дней и события старше 180 дней удаляются, свежие остаются.
  await t.collection("fraudEvents").doc("oldinfo").set({ severity: "INFO", occurredAt: ts(clock - 8 * 86400000) });
  await t.collection("fraudEvents").doc("oldcrit").set({ severity: "CRITICAL", occurredAt: ts(clock - 181 * 86400000) });
  await t.collection("fraudEvents").doc("midcrit").set({ severity: "CRITICAL", occurredAt: ts(clock - 30 * 86400000) });
  assert.equal(await vision.cleanup(TID), 2);
  assert.ok((await t.collection("fraudEvents").doc("midcrit").get()).exists, "событие месяц назад остаётся");

  // Табличка для кассы: SVG A4/A5 без данных заведения.
  assert.match(V.signSvg("a4"), /видеоконтроль[\s\S]*КАССОВЫХ ОПЕРАЦИЙ/);
  assert.match(V.signSvg("a4", "dark"), /#15120F/);
  assert.match(V.signSvg("a5"), /width="148mm"/);
  assert.match(V.signHtml(), /Сохранить как PDF/);

  // Старый адрес /antifraud cameras/saveCameras идёт через ту же базу и тоже требует галочку.
  console.log("vision: все проверки прошли");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
