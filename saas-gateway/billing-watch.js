"use strict";
/**
 * Чтобы оплата подписки не терялась и касса не закрывалась внезапно.
 *
 *  reconcile — «деньги списаны, а подписка не продлена»: уведомление
 *    Робокассы могло не дойти (сервер обновлялся, пропала связь). Неоплаченные
 *    счета за трое суток спрашиваем у самой Робокассы (OpStateExt, подпись
 *    паролем №2); оплаченный зачисляем тем же путём, что и уведомление, —
 *    второй раз срок не продлится (billingEvents).
 *  notices — письмо и сообщение в бот владельцу за три дня до конца срока и
 *    сразу после закрытия кассы. С автопродлением предупреждает отдельное
 *    письмо (runRenewalReminders); если списать не вышло — об этом скажет
 *    письмо о закрытии. Каждое — один раз на срок.
 */
const crypto = require("crypto");
const { xmlCode, robokassaMismatch } = require("./guest-pay");
const { onExtraDay } = require("./extra-day");

const STATE_URL = "https://auth.robokassa.ru/Merchant/WebService/Service.asmx/OpStateExt";
const MIN = 60000;
const DAY = 86400000;
const FRESH_MS = 2 * 60 * MIN; // первые два часа — при каждом проходе, дальше раз в час
const WATCH_MS = 3 * DAY;
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : Number(t) || 0);

function createBillingWatch({
  db, admin, config, settle, quote, ownerEmail, sendMail, letter, ownerAlert = async () => false,
  notifyAdmins = () => {}, graceDays = 14, siteUrl = "https://zalpos.ru/", fetchImpl = fetch,
}) {
  const asked = new Map(); // номер счёта → когда спрашивали
  let busy = false;

  /** Состояние счёта в Робокассе: { state, xml } или null — не ответила. */
  async function stateOf(c, invId) {
    const sig = crypto.createHash(c.algo).update(`${c.login}:${invId}:${c.password2}`, "utf8").digest("hex");
    const q = new URLSearchParams({ MerchantLogin: c.login, InvoiceID: String(invId), Signature: sig });
    const r = await fetchImpl(`${STATE_URL}?${q}`, { signal: AbortSignal.timeout(15000) });
    const xml = await r.text();
    return xmlCode(xml, "Result") === 0 ? { state: xmlCode(xml, "State"), xml } : null;
  }

  /** → сколько потерянных оплат зачислили. */
  async function reconcile(now = Date.now()) {
    if (busy) return 0;
    busy = true;
    let found = 0;
    try {
      const since = admin.firestore.Timestamp.fromMillis(now - WATCH_MS);
      const docs = (await db().collection("billingInvoices").where("createdAt", ">=", since).get()).docs;
      const due = docs.map((d) => ({ id: d.id, ...d.data() })).filter((x) => {
        if (x.status !== "pending" || x.provider !== "robokassa" || x.test === true) return false;
        const age = now - ms(x.createdAt);
        return age > 2 * MIN && now - (asked.get(x.id) || 0) >= (age < FRESH_MS ? 0 : 60 * MIN);
      });
      for (const id of asked.keys()) if (!docs.some((d) => d.id === id)) asked.delete(id);
      if (!due.length) return 0;
      let c;
      try { c = config(); } catch (_) { return 0; }
      for (const inv of due.slice(0, 60)) {
        asked.set(inv.id, now);
        try {
          const st = await stateOf(c, inv.id);
          if (!st || st.state !== 100) continue;
          const why = robokassaMismatch(st.xml, { amount: Number(inv.amount) || 0 });
          if (why) {
            if (!inv.mismatchAlerted) {
              await db().collection("billingInvoices").doc(inv.id).set({ mismatchAlerted: true }, { merge: true });
              notifyAdmins(`❗ <b>Оплата подписки не сошлась</b>\nСчёт ${inv.id}: ${why}. Срок не продлён — проверьте в кабинете Робокассы.`);
            }
            continue;
          }
          await settle(inv.id, inv, {});
          found++;
          console.log(`saas-gateway: оплата ${inv.id} зачислена проверкой — уведомление Робокассы не приходило`);
          notifyAdmins(`💳 <b>Оплата подписки зачислена проверкой</b>\nСчёт ${inv.id} на ${inv.outSum} ₽ оплачен, а уведомление Робокассы не дошло. Срок продлён, делать ничего не нужно. Повторяется часто — нажмите в панели «Проверить Робокассу».`);
        } catch (e) {
          console.error(`saas-gateway: проверка счёта ${inv.id}:`, e.message || e);
        }
      }
    } finally {
      busy = false;
    }
    return found;
  }

  /** Кому писать о сроке: { stage, end } или null. */
  function stageOf(sub, now) {
    if (!sub) return null;
    const auto = sub.status === "active" && sub.provider === "robokassa" && !!sub.robokassaParentInvId && !sub.cancelAtPeriodEnd;
    if (onExtraDay(sub, now)) return null; // сутки «доработать смену»: на кассе своя строка
    if (sub.status === "trial" || sub.status === "active") {
      const end = ms(sub.status === "trial" ? sub.trialEndsAt : sub.currentPeriodEnd);
      if (auto || !end || end <= now || end - now > 3 * DAY) return null;
      return { stage: "soon", end };
    }
    if (sub.status === "past_due") {
      const since = ms(sub.pastDueSince);
      if (!since || now - since > DAY) return null;
      // Оплаченный срок важнее: пробный мог кончиться давным-давно.
      return { stage: "ended", end: ms(sub.currentPeriodEnd) || ms(sub.trialEndsAt) || since };
    }
    return null;
  }

  async function notices(now = Date.now()) {
    const hour = new Date(now + 3 * 3600000).getUTCHours();
    if (hour < 9 || hour >= 22) return 0; // ночью никого не будим
    const subs = db().collection("subscriptions");
    const till = admin.firestore.Timestamp.fromMillis(now + 3 * DAY);
    const T = (x) => admin.firestore.Timestamp.fromMillis(x);
    const found = await Promise.all([
      subs.where("status", "==", "trial").where("trialEndsAt", "<=", till).get(),
      subs.where("status", "==", "active").where("currentPeriodEnd", "<=", till).get(),
      subs.where("status", "==", "past_due").where("pastDueSince", ">=", T(now - DAY)).get(),
    ]);
    let sent = 0;
    for (const d of found.flatMap((s) => s.docs)) {
      const sub = d.data();
      const st = stageOf(sub, now);
      if (!st) continue;
      const key = `${st.stage}:${st.end}`;
      if (sub.endNotice === key) continue;
      const isChain = !!sub.chainId;
      try {
        const t = (await db().collection(isChain ? "chains" : "tenants").doc(d.id).get()).data();
        // Демо, удалённые, точки сети (платит сеть). Клиентам дилера заранее не пишем
        // (продлевает он, ему пишет dealers.js), но если срок вышел — владелец должен знать.
        if (!t || t.demo === true || t.isDemo === true || t.deletedAt || ["deleted", "dissolved", "suspended"].includes(t.status)
          || (!isChain && t.chainId) || (t.dealerId && t.dealerDirect !== true && st.stage === "soon")) continue;
        const q = await quote(sub, d.id).catch(() => null);
        const plan = (q && q.plan && q.plan.name) || "";
        const price = q && q.price > 0 ? `${q.price.toLocaleString("ru-RU")} ₽ за ${q.periodLabel}` : "";
        const endDate = new Date(st.end).toLocaleString("ru-RU", { day: "numeric", month: "long", hour: "2-digit", minute: "2-digit", timeZone: "Europe/Moscow" });
        const info = { stage: st.stage, venueName: t.name || "", planName: plan, price, endDate, graceDays, siteUrl,
          trial: st.stage === "soon" ? sub.status === "trial" : !sub.currentPeriodEnd,
          chargeFailed: st.stage === "ended" && !!sub.robokassaParentInvId && !sub.cancelAtPeriodEnd && !!sub.renewalAttemptedAt };
        const to = await ownerEmail(isChain, d.id);
        if (to) await sendMail(to, letter(info));
        await d.ref.set({ endNotice: key }, { merge: true });
        sent++;
        if (!isChain) {
          await ownerAlert(d.id, st.stage === "soon"
            ? `⏳ ${info.trial ? "Пробный период" : "Подписка"} до ${endDate} (МСК). Чтобы касса не остановилась, продлите в кабинете: «Оплата».`
            : `⛔ ${info.trial ? "Пробный период" : "Подписка"} закончилась — касса не принимает новые чеки. Оплатите в кабинете: «Оплата» — откроется сразу. Данные хранятся ${graceDays} дней.`).catch(() => false);
        }
      } catch (e) {
        console.error(`saas-gateway: письмо о сроке ${d.id}:`, e.message || e);
      }
    }
    return sent;
  }

  return { reconcile, notices, stageOf };
}

module.exports = { createBillingWatch };
