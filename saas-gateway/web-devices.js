"use strict";
/**
 * Касса в браузере айфона: чем она отличается от Android и Windows для сервера.
 *
 * Память приложения на Android без взлома телефона не прочитать, а память
 * страницы — можно (инспектор Safari с компьютера). Поэтому:
 *   • секрет PIN заведения веб-касса не получает (pin-pepper.js), PIN
 *     проверяет сервер (/pinCheck) и сам считает неверные попытки;
 *   • PIN, права и должности сотрудников с неё не меняются (firestore.rules,
 *     isWebKassa);
 *   • один вход работает на одном телефоне: открыли на втором (память
 *     скопирована или восстановлена из копии) — первый закрывается
 *     (data-server.js, «replaced»);
 *   • о каждом новом айфоне владелец получает сообщение в бот.
 *
 * Место по тарифу айфон занимает, как любая касса. Заменили телефон или
 * переставили значок — касса спрашивает, и прежнее место переходит к новой
 * записи (/webDeviceReplace).
 */
const crypto = require("crypto");

const FREE_TRIES = 5; // как PinGuard на кассе
const LOCK_STEP = 3 * 60 * 1000;
const LOCK_MAX = 30 * 60 * 1000;
/** Неверных PIN со всех айфонов заведения за час: десять телефонов не должны
 *  перебирать вдесятеро быстрее. */
const VENUE_TRIES = 60;
const HOUR = 3600 * 1000;
/** Заменить прежний айфон можно только сразу после подключения. */
const REPLACE_MS = 30 * 60 * 1000;

const lockFor = (fails) => (fails < FREE_TRIES ? 0 : Math.min(LOCK_MAX, LOCK_STEP * (fails - FREE_TRIES + 1)));
const isWeb = (d) => !!d && d.platform === "web";
const alive = (d) => !!d && !["removed", "disabled"].includes(d.status);

/** Прежний хеш PIN — без секрета заведения (касса: PinHash.hashSync). */
const pinHash1 = (pin, tenantId) => crypto.pbkdf2Sync(String(pin), `zalpos-pin:${tenantId}`, 20000, 32, "sha256").toString("hex");

function createWebDevices({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, pepperOf, pinHash2, absorb, ownerAlert = async () => {}, now = () => Date.now() }) {
  const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);
  const deviceRef = (t, uid) => db().collection("tenants").doc(t).collection("devices").doc(uid);
  const venueFails = new Map(); // заведение → времена неверных PIN

  /** Подключённая веб-касса заведения — и только она. */
  async function own(req) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tenantId = typeof body.tenantId === "string" ? body.tenantId : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
    const [dev, member] = await Promise.all([
      deviceRef(tenantId, decoded.uid).get(),
      db().collection("tenantMembers").doc(`${tenantId}_${decoded.uid}`).get(),
    ]);
    const d = dev.data(), m = member.data();
    if (!isWeb(d) || !alive(d) || !m || m.status !== "active") throw new HttpError(403, "Касса не подключена к заведению");
    return { uid: decoded.uid, tenantId, body, device: d };
  }

  // Счётчик одного телефона меняется по очереди: сто запросов разом не
  // должны успеть проверить сто PIN до первой блокировки.
  const chains = new Map();
  function inTurn(key, job) {
    const next = (chains.get(key) || Promise.resolve()).then(job, job);
    const tail = next.catch(() => {}).then(() => { if (chains.get(key) === tail) chains.delete(key); });
    chains.set(key, tail);
    return next;
  }

  async function handlePinCheck(req, res) {
    const { uid, tenantId, body } = await own(req);
    const pin = typeof body.pin === "string" ? body.pin : "";
    if (!/^\d{4,8}$/.test(pin)) throw new HttpError(400, "PIN — 4–6 цифр");
    const out = await inTurn(`${tenantId}/${uid}`, async () => {
      const ref = db().collection("pinTries").doc(`${tenantId}_${uid}`); // закрыто правилами
      const t = now();
      const st = (await ref.get()).data() || {};
      const left = (Number(st.until) || 0) - t;
      if (left > 0) return { locked: true, waitMs: Math.min(left, LOCK_MAX), fails: st.fails || 0 };
      const recent = (venueFails.get(tenantId) || []).filter((x) => t - x < HOUR);
      if (recent.length >= VENUE_TRIES) return { locked: true, waitMs: recent[0] + HOUR - t, fails: st.fails || 0 };

      const emps = await db().collection("tenants").doc(tenantId).collection("employees").get();
      const { pepper } = await pepperOf(tenantId);
      const h2 = pinHash2(pin, tenantId, pepper);
      const docs = emps.docs.map((d) => ({ id: d.id, d: d.data() || {} }));
      let hit = docs.find((e) => e.d.pinHash2 === h2);
      if (!hit && docs.some((e) => e.d.pinHash && !e.d.pinHash2)) {
        const h1 = pinHash1(pin, tenantId);
        hit = docs.find((e) => !e.d.pinHash2 && e.d.pinHash === h1);
        if (hit) await db().collection("tenants").doc(tenantId).collection("employees").doc(hit.id).update({ pinHash2: h2 });
      }
      if (!hit) hit = docs.find((e) => e.d.pinCode && e.d.pinCode === pin);
      if (hit) {
        if (st.fails) await ref.delete();
        return { ok: true, employeeId: hit.id };
      }
      const fails = (Number(st.fails) || 0) + 1;
      const lock = lockFor(fails);
      await ref.set({ tenantId, uid, fails, until: t + lock, at: admin.firestore.Timestamp.fromMillis(t) });
      venueFails.set(tenantId, [...recent, t]);
      if (fails === FREE_TRIES) ownerAlert(tenantId, "🔐 На айфоне с кассой подбирают PIN: пять неверных подряд. Касса на нём заблокирована на 3 минуты.");
      return { ok: false, fails, waitMs: lock };
    });
    sendJson(res, 200, out);
  }

  /** Другие айфоны заведения — для вопроса «новый или вместо прежнего». */
  async function handleList(req, res) {
    const { uid, tenantId } = await own(req);
    const all = await db().collection("tenants").doc(tenantId).collection("devices").get();
    const devices = all.docs.filter((d) => d.id !== uid && isWeb(d.data()) && alive(d.data())).map((d) => {
      const x = d.data();
      return { id: d.id, name: String(x.deviceName || "").slice(0, 60), model: String(x.model || "").slice(0, 20), seenAt: Math.max(ms(x.seenAt), ms(x.lastSeenAt), ms(x.createdAt)) };
    }).sort((a, b) => b.seenAt - a.seenAt).slice(0, 30);
    sendJson(res, 200, { devices });
  }

  /** Этот айфон — вместо прежнего: его место, название и очередь переходят сюда. */
  async function handleReplace(req, res) {
    const { uid, tenantId, body, device } = await own(req);
    const old = typeof body.device === "string" ? body.device : "";
    if (!/^[A-Za-z0-9_-]{1,128}$/.test(old) || old === uid) throw new HttpError(400, "Не указано прежнее устройство");
    // Иначе любой айфон с кассой мог бы когда угодно выключать остальные.
    if (now() - ms(device.createdAt) > REPLACE_MS || device.replacedOld) throw new HttpError(409, "Заменить прежний айфон можно только при подключении. Удалите его в кабинете: «Устройства»");
    const twin = await deviceRef(tenantId, old).get();
    if (!isWeb(twin.data()) || !alive(twin.data())) throw new HttpError(404, "Прежнее устройство уже отключено");
    const name = String(twin.data().deviceName || device.deviceName || "").slice(0, 60);
    await absorb({ tenantRef: db().collection("tenants").doc(tenantId), tenantId, uid, own: device, twins: [twin], extra: { replacedOld: true } });
    ownerAlert(tenantId, `📱 Касса на айфоне «${name}» переставлена заново или на другой телефон, прежняя запись убрана. Если это были не вы — удалите устройство в кабинете: «Устройства».`);
    sendJson(res, 200, { ok: true });
  }

  /** Подключили айфон — владелец узнаёт сразу. */
  function joined(tenantId, d) {
    if (!isWeb(d) || d.replacedOld) return;
    const name = String(d.deviceName || "").slice(0, 60);
    ownerAlert(tenantId, `📱 К кассе подключён ${d.model === "iPad" ? "айпад" : d.model === "Mac" ? "компьютер Mac" : "айфон"}${name ? ` «${name}»` : ""}. Он занял одно место в тарифе. Если это были не вы — удалите его в кабинете («Устройства») и смените код приглашения.`);
  }

  return { handlePinCheck, handleList, handleReplace, joined };
}

module.exports = { createWebDevices, isWeb, lockFor, pinHash1, FREE_TRIES, VENUE_TRIES };
