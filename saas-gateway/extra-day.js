"use strict";
/**
 * «Продлить на 24 часа»: подписка закончилась посреди смены — касса работает
 * ещё сутки, чтобы доработать, закрыться и оплатить утром. Один раз до
 * следующей оплаты. Оплата в эти сутки их не съедает: остаток — в начало
 * нового срока. Удаление данных считается от конца подписки, как и раньше.
 */

const DAY = 86400000;
const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);

/** Идут ли дополнительные сутки: срок подписки — это они и есть. */
function onExtraDay(sub, now = Date.now()) {
  const until = ms(sub && sub.extraDayUntil);
  if (!until || until <= now || !["trial", "active"].includes(sub.status)) return false;
  return ms(sub.status === "trial" ? sub.trialEndsAt : sub.currentPeriodEnd) === until;
}

function createExtraDay({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, writeAuditLog, onOpen = () => {}, ownerAlert = async () => {}, now = () => Date.now() }) {
  /** POST /extraDay {tenantId} — касса заведения или его сотрудник. */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId } = await parseJsonBody(req);
    if (!tenantId) throw new HttpError(400, "Не указано заведение");
    const member = (await db().collection("tenantMembers").doc(`${tenantId}_${decoded.uid}`).get()).data();
    if (!member || member.status !== "active") throw new HttpError(403, "Эта касса не подключена к заведению");
    const at = now();
    const done = await db().runTransaction(async (tx) => {
      const tRef = db().collection("tenants").doc(tenantId);
      const t = (await tx.get(tRef)).data();
      if (!t || t.status === "deleted") throw new HttpError(404, "Заведение не найдено");
      const id = String(t.chainId || tenantId);
      const ref = t.chainId ? db().collection("chains").doc(id) : tRef;
      const subRef = db().collection("subscriptions").doc(id);
      const owner = t.chainId ? (await tx.get(ref)).data() : t;
      const sub = (await tx.get(subRef)).data();
      // Нажали на двух кассах сразу — вторая получает тот же ответ.
      if (onExtraDay(sub, at)) return { until: ms(sub.extraDayUntil), fresh: false };
      if (!owner || !sub || owner.status !== "past_due" || sub.status !== "past_due") throw new HttpError(409, "Продлевать нечего: касса закрыта не из-за срока подписки");
      if (sub.extraDayAt) throw new HttpError(409, "Сутки уже использованы. Чтобы касса заработала, оплатите подписку");
      const until = admin.firestore.Timestamp.fromMillis(at + DAY);
      const paid = ms(sub.currentPeriodEnd) > 0;
      // Заведение без пробного срока (он у владельца уже был) ещё не работало.
      if (!paid && ms(sub.trialEndsAt) - ms(sub.startedAt) < DAY) throw new HttpError(409, "Чтобы касса заработала, оплатите подписку");
      const status = paid ? "active" : "trial";
      tx.set(subRef, {
        status, extraDayAt: admin.firestore.Timestamp.fromMillis(at), extraDayUntil: until, extraDayBy: decoded.uid,
        ...(paid ? { currentPeriodEnd: until, freeUntil: until } : { trialEndsAt: until }),
      }, { merge: true });
      tx.set(ref, { status, updatedAt: admin.firestore.FieldValue.serverTimestamp() }, { merge: true });
      return { until: until.toMillis(), fresh: true };
    });
    onOpen();
    if (done.fresh) {
      await writeAuditLog({ tenantId, actorId: decoded.uid, action: "extraDay", metadata: { until: done.until } });
      ownerAlert(tenantId, "⏳ Подписка закончилась. С кассы нажали «Продлить на 24 часа» — касса работает ещё сутки. Второй раз до оплаты продлить нельзя: оплатите подписку в кабинете, раздел «Оплата».").catch(() => {});
    }
    sendJson(res, 200, { until: done.until });
  }
  return { handle };
}

module.exports = { createExtraDay, onExtraDay };
