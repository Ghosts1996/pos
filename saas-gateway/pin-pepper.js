"use strict";
/**
 * Секрет заведения для хеша PIN (pinHash2).
 *
 * PIN сотрудника — 4–6 цифр. Хеш без секрета (pinHash, соль — номер
 * заведения) лежит в документе сотрудника, а его читает любой участник
 * заведения, в том числе управляющий со входом в кабинет: 10 000 вариантов
 * перебираются за секунды, и чужой PIN администратора открывал возвраты,
 * долги и отмены на кассе.
 *
 * Теперь касса считает pinHash2 = PBKDF2(PIN, «zalpos-pin2:<заведение>:<секрет>»).
 * Секрет сервер отдаёт только подключённым кассам заведения и владельцу или
 * администратору (кабинет ставит PIN). Касса держит его в памяти устройства —
 * вход по PIN без интернета работает как раньше.
 *
 * Старый pinHash остаётся, пока в заведении есть кассы без новой версии
 * (иначе они не пустят сотрудника). Когда все живые кассы получили секрет
 * (devices.pinV2At), сервер убирает pinHash у сотрудников, у которых уже есть
 * pinHash2, и ставит v1Off — новые PIN больше не пишутся старым хешем.
 */
const crypto = require("crypto");

const DAY = 86400000;
/** Касса, которую не видели дольше, не держит старые хеши (её обновит раскатка). */
const STALE_DEVICE_MS = 30 * DAY;

function createPinPepper({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, now = () => Date.now() }) {
  const tenantRef = (t) => db().collection("tenants").doc(t);
  // Коллекция закрыта правилами (нет match) — читает только сервер.
  const pepperRef = (t) => db().collection("pinPeppers").doc(t);
  const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : 0);

  async function pepperOf(tenantId) {
    return db().runTransaction(async (tx) => {
      const ref = pepperRef(tenantId);
      const d = (await tx.get(ref)).data();
      if (d && typeof d.pepper === "string" && d.pepper.length >= 32) return d;
      const fresh = { pepper: crypto.randomBytes(32).toString("hex"), v1Off: false, createdAt: admin.firestore.Timestamp.fromMillis(now()) };
      tx.set(ref, fresh);
      return fresh;
    });
  }

  /** Кто может получить секрет: владелец/администратор или подключённая касса заведения. */
  async function allowed(tenantId, uid) {
    const [member, device] = await Promise.all([
      db().collection("tenantMembers").doc(`${tenantId}_${uid}`).get(),
      tenantRef(tenantId).collection("devices").doc(uid).get(),
    ]);
    const m = member.data();
    if (!m || m.status !== "active") {
      // Владелец или администратор сети ставит PIN в точке своей сети.
      const chainId = ((await tenantRef(tenantId).get()).data() || {}).chainId;
      if (!chainId) return null;
      const cm = (await db().collection("chainMembers").doc(`${chainId}_${uid}`).get()).data();
      return cm && cm.status === "active" && ["owner", "admin"].includes(cm.role) ? { kind: "admin" } : null;
    }
    if (["owner", "admin"].includes(m.role)) return { kind: "admin" };
    const d = device.data();
    // Веб-касса секрета не получает: PIN с неё проверяет сервер (web-devices.js).
    if (d && d.platform === "web") return { kind: "web" };
    if (d && !["removed", "disabled"].includes(d.status)) return { kind: "device", ref: device.ref };
    return null;
  }

  /** Все живые кассы уже знают секрет → старые хеши убираем. */
  async function maybeDropV1(tenantId, state) {
    const devs = await tenantRef(tenantId).collection("devices").get();
    const t = now();
    const live = devs.docs.map((d) => d.data() || {}).filter((d) => !["removed", "disabled"].includes(d.status) && d.platform !== "web")
      .filter((d) => Math.max(ms(d.lastSeenAt), ms(d.createdAt), ms(d.pinV2At)) > t - STALE_DEVICE_MS);
    const waiting = live.filter((d) => !d.pinV2At);
    // Старые хеши убираем, только когда хоть одна касса уже получила секрет
    // и ждущих нет. Касс ещё нет (новое заведение) — пишем оба хеша: иначе
    // PIN из кабинета не проверит касса, которая ключ ещё не получила.
    // Появилась новая касса без секрета — снова пишем оба.
    if (!live.length || waiting.length) {
      if (state.v1Off) await pepperRef(tenantId).set({ v1Off: false }, { merge: true });
      return false;
    }
    if (state.v1Off) return true;
    const emps = await tenantRef(tenantId).collection("employees").get();
    const del = admin.firestore.FieldValue.delete();
    let batch = db().batch();
    let n = 0;
    for (const e of emps.docs) {
      const d = e.data() || {};
      if (d.pinHash && d.pinHash2) {
        batch.update(e.ref, { pinHash: del });
        if (++n % 400 === 0) { await batch.commit(); batch = db().batch(); }
      }
    }
    if (n % 400) await batch.commit();
    // Сотрудники без pinHash2 (PIN не вводили с обновления) пока со старым
    // хешем — их переведёт касса при первом входе; v1Off только когда таких нет.
    const left = emps.docs.some((e) => { const d = e.data() || {}; return d.pinHash && !d.pinHash2; });
    if (!left) await pepperRef(tenantId).set({ v1Off: true, v1OffAt: admin.firestore.Timestamp.fromMillis(t) }, { merge: true });
    return !left;
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tenantId = typeof body.tenantId === "string" ? body.tenantId : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
    const who = await allowed(tenantId, decoded.uid);
    // Заголовок Sec-Fetch-Mode ставит сам браузер — касса на Android и Windows
    // его не шлёт. Назвалась Android-кассой, а работает в браузере — то же «нет».
    if (who && (who.kind === "web" || (who.kind === "device" && req.headers["sec-fetch-mode"]))) throw new HttpError(403, "Касса в браузере проверяет PIN на сервере");
    if (!who) throw new HttpError(403, "Секрет PIN выдаётся только кассам заведения, владельцу и администратору");
    const st = await pepperOf(tenantId);
    if (who.kind === "device") {
      await who.ref.set({ pinV2At: admin.firestore.Timestamp.fromMillis(now()) }, { merge: true });
    }
    let v1Off = st.v1Off === true;
    try { v1Off = await maybeDropV1(tenantId, st); } catch (e) { console.warn(`pin-pepper: ${tenantId}: ${e.message}`); }
    sendJson(res, 200, { pepper: st.pepper, v1Off });
  }

  return { handle, pepperOf, maybeDropV1 };
}

/** Тот же расчёт, что в кассе (PinHash.hashSync2) и кабинете. */
function pinHash2(pin, tenantId, pepper) {
  return crypto.pbkdf2Sync(String(pin), `zalpos-pin2:${tenantId}:${pepper}`, 20000, 32, "sha256").toString("hex");
}

module.exports = { createPinPepper, pinHash2 };
