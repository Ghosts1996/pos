"use strict";
/**
 * Бонусы гостя по расписанию (settings/loyalty): касса только хранит
 * настройку, а дарит и сжигает сервер — касса в нужный день может быть
 * выключена.
 *
 *   birthdayBonus  — подарок ко дню рождения; 0 — выключен. За 3 дня до
 *                    праздника, раз в год, гостю, который уже был. Сообщение —
 *                    полем promo: карточка и уведомление в приложении гостя.
 *                    В сам день — поздравление.
 *   birthdayDays   — сколько дней действует подарок; 0 — не сгорает.
 *   bonusDays      — все бонусы сгорают, если гость не был столько дней; 0 — никогда.
 *   bonusDaysAt    — когда настройку включили: раньше этого дня срок не идёт.
 *   birthdayGift   — в профиле гостя: подарок {amount, at, until}.
 *
 * Гость предупреждён всегда: сначала в профиле появляется bonusBurnAt («сгорят
 * такого-то», не меньше чем за WARN_DAYS дней), и только после этого дня бонусы
 * списываются. Пришёл, получил новые бонусы, срок отключили — отметка снимается.
 */

const { localParts } = require("./guest-marketing");

const DAY = 24 * 60 * 60 * 1000;
const WARN_DAYS = 7;
const MIN_DAYS = 14;
const MAX_DAYS = 1095;
const DAYS_BEFORE = 3; // за сколько дней до праздника приходит подарок
const MAX_GIFT = 10000;
const HOURS = [11, 21]; // поздравляем днём, а не ночью

const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);
const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const r2 = (v) => Math.round(v * 100) / 100;

/** Срок в днях из настройки; что-то непонятное — не сжигаем. */
function daysOf(v) {
  const n = Math.round(num(v));
  return n >= MIN_DAYS && n <= MAX_DAYS ? n : 0;
}

/** Правило гостей сети: бонусы общие, поэтому из точек берём самое мягкое. */
function ruleOf(list) {
  let days = 0, since = 0;
  for (const s of list) {
    const d = daysOf(s && s.bonusDays);
    if (!d) continue;
    days = Math.max(days, d);
    since = Math.max(since, ms(s.bonusDaysAt));
  }
  return since > 0 ? { days, since } : { days: 0, since: 0 };
}

/** Подарок ко дню рождения; у сети — самый щедрый из точек. */
function giftOf(list) {
  let best = { bonus: 0, days: 0 };
  for (const s of list) {
    const bonus = Math.round(Math.min(MAX_GIFT, Math.max(0, num(s && s.birthdayBonus))));
    if (bonus > best.bonus) best = { bonus, days: Math.round(Math.min(365, Math.max(0, num(s.birthdayDays)))) };
  }
  return best;
}

/** Сколько подарка ещё не потрачено: списания после подарка идут сначала с него. */
function giftLeft(gift, ops) {
  const at = ms(gift.at);
  let spent = 0;
  for (const o of ops) {
    if (ms(o.createdAt) < at) continue;
    if (o.type === "redeem") spent += num(o.amount);
    if (o.type === "redeem_cancelled") spent -= num(o.amount);
  }
  return r2(Math.min(num(gift.amount), Math.max(0, num(gift.amount) - spent)));
}

function createGuestBonuses({ db, admin, isOperational = async () => true, now = () => Date.now(), log = console }) {
  const { Timestamp, FieldValue } = admin.firestore;

  /** Списать до [amount] бонусов; баланс поменялся, гость за столом — в другой раз. */
  async function burn(root, uid, seen, amount, patch) {
    const ref = root.collection("clients").doc(uid);
    return db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      const d = snap.exists ? snap.data() : null;
      if (!d || d.activeSessionId || num(d.bonusBalance) !== num(seen.bonusBalance) || ms(d.lastVisitAt) !== ms(seen.lastVisitAt)) return 0;
      const take = r2(Math.min(num(d.bonusBalance), Math.max(0, amount)));
      tx.update(ref, { ...patch, ...(take > 0 ? { bonusBalance: r2(num(d.bonusBalance) - take) } : {}) });
      if (take > 0) {
        tx.set(root.collection("bonusOperations").doc(), {
          clientUid: uid, type: "redeem", amount: take, reason: "expired", createdAt: Timestamp.fromMillis(now()),
        });
      }
      return take;
    });
  }

  async function checkGuest(root, doc, rule) {
    const d = doc.data(), t = now();
    const ref = root.collection("clients").doc(doc.id);
    if (d.activeSessionId || d.anonymized === true) return 0;
    const ops = async () => (await root.collection("bonusOperations").where("clientUid", "==", doc.id).get()).docs.map((o) => o.data());

    const gift = d.birthdayGift;
    if (gift && ms(gift.until) > 0 && ms(gift.until) <= t) {
      return burn(root, doc.id, d, giftLeft(gift, await ops()), { birthdayGift: FieldValue.delete() });
    }

    const mark = ms(d.bonusBurnAt);
    const clear = async () => { if (mark) await ref.update({ bonusBurnAt: FieldValue.delete() }); return 0; };
    if (!rule.days || num(d.bonusBalance) <= 0) return clear();
    const quick = Math.max(ms(d.lastVisitAt), rule.since) + rule.days * DAY;
    if (quick - t > WARN_DAYS * DAY) return clear();
    // Новые бонусы (подарок, начисление вручную, код друга) тоже продлевают срок.
    const last = (await ops()).filter((o) => o.type !== "redeem").reduce((m, o) => Math.max(m, ms(o.createdAt)), 0);
    const until = Math.max(quick, last + rule.days * DAY);
    if (until - t > WARN_DAYS * DAY) return clear();
    if (mark && until <= mark) {
      if (mark > t) return 0;
      return burn(root, doc.id, d, num(d.bonusBalance), { bonusBurnAt: FieldValue.delete(), birthdayGift: FieldValue.delete() });
    }
    await ref.update({ bonusBurnAt: Timestamp.fromMillis(Math.max(until, t + WARN_DAYS * DAY)) });
    return 0;
  }

  /** Заведения и сети с их настройками; у сети гости и бонусы общие. */
  async function allRoots() {
    const roots = new Map(); // «t_<id>» / «c_<id>» → { root, settings[], ids[] }
    for (const t of (await db().collection("tenants").get()).docs) {
      const v = t.data();
      if (v.status === "deleted") continue;
      const key = v.chainId ? `c_${v.chainId}` : `t_${t.id}`;
      if (!roots.has(key)) roots.set(key, { root: db().collection(v.chainId ? "chains" : "tenants").doc(v.chainId || t.id), settings: [], ids: [], name: v.name, tz: v.timezone });
      const r = roots.get(key);
      r.ids.push(t.id);
      r.settings.push((await t.ref.collection("settings").doc("loyalty").get()).data() || {});
    }
    return roots;
  }

  // Касса закрыта за неоплату — гость прийти не может, бонусы не трогаем.
  const works = async (r) => (await Promise.all(r.ids.map((id) => isOperational(id)))).some(Boolean);

  /** Подарить и поздравить: true — подарок начислен. */
  async function greet(r, uid, gift, { left, year, from }) {
    const ref = r.root.collection("clients").doc(uid), t = now();
    return db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      const d = snap.exists ? snap.data() : null;
      if (!d || !(num(d.visits) > 0) || d.anonymized === true) return false;
      const until = gift.days ? t + gift.days * DAY : 0;
      const till = (at) => (at ? ` Подарок действует до ${localParts(r.tz, at).ymd.split("-").reverse().join(".")}.` : "");
      const promo = (id, title, text, bonus) => ({
        id: `birthday-${id}-${year}`, kind: "birthday", title, text, bonus, from,
        at: Timestamp.fromMillis(t), until: Timestamp.fromMillis(t + (left + 7) * DAY),
      });
      if (num(d.birthdayGreetedYear) === year) {
        if (left > 0 || num(d.birthdayWishedYear) === year) return false;
        tx.update(ref, {
          birthdayWishedYear: year,
          promo: promo("day", "С днём рождения!", `Поздравляем от всей души!${till(d.birthdayGift ? ms(d.birthdayGift.until) : 0)}`, 0),
        });
        return false;
      }
      tx.update(ref, {
        bonusBalance: r2(num(d.bonusBalance) + gift.bonus),
        birthdayGreetedYear: year,
        ...(left > 0 ? {} : { birthdayWishedYear: year }),
        ...(until ? { birthdayGift: { amount: gift.bonus, at: Timestamp.fromMillis(t), until: Timestamp.fromMillis(until) } } : {}),
        promo: promo("gift", left > 0 ? "С наступающим днём рождения!" : "С днём рождения!", `Поздравляем и дарим вам бонусы.${till(until)}`, gift.bonus),
      });
      tx.set(r.root.collection("bonusOperations").doc(), {
        clientUid: uid, type: "accrual", amount: gift.bonus, reason: "birthday", createdAt: Timestamp.fromMillis(t),
      });
      return true;
    });
  }

  async function runBirthdays() {
    let total = 0;
    for (const [key, r] of await allRoots()) {
      const gift = giftOf(r.settings);
      if (!gift.bonus) continue;
      const { ymd, hour } = localParts(r.tz || "Europe/Moscow", now());
      if (hour < HOURS[0] || hour >= HOURS[1] || !(await works(r))) continue;
      const brand = (await r.root.collection("branding").doc("config").get()).data();
      const from = String((brand && brand.appName) || r.name || "").slice(0, 60);
      let given = 0;
      // Не только «ровно через три дня»: гость мог вписать дату вчера.
      for (let left = DAYS_BEFORE; left >= 0; left--) {
        const day = new Date(Date.parse(`${ymd}T00:00:00Z`) + left * DAY);
        const snap = await r.root.collection("clients")
          .where("birthdayMonth", "==", day.getUTCMonth() + 1).where("birthdayDay", "==", day.getUTCDate()).get();
        const docs = snap.docs;
        // 29 февраля в обычный год — вместе с 28-м.
        if (day.getUTCMonth() === 1 && day.getUTCDate() === 28 && new Date(day.getTime() + DAY).getUTCMonth() === 2) {
          docs.push(...(await r.root.collection("clients").where("birthdayMonth", "==", 2).where("birthdayDay", "==", 29).get()).docs);
        }
        for (const doc of docs) {
          try {
            if (await greet(r, doc.id, gift, { left, year: day.getUTCFullYear(), from })) given += 1;
          } catch (e) {
            log.error(`guest-bonuses ${key}: ${e.message || e}`);
          }
        }
      }
      if (!given) continue;
      total += given;
      for (const id of r.ids) {
        await db().collection("tenants").doc(id).collection("staffNotes").add({
          title: "Именинники", text: `Скоро день рождения — гостей: ${given}. Подарочные бонусы начислены, гости получат уведомление в приложении.`,
          priority: "info", source: "birthday", read: false, createdAt: Timestamp.fromMillis(now()),
        });
      }
    }
    return total;
  }

  async function runExpiry() {
    let burned = 0;
    for (const [key, r] of await allRoots()) {
      const rule = ruleOf(r.settings);
      // Не включали ни срок, ни подарок — гостей не читаем. Настройку убрали —
      // отметки у гостей снимутся: bonusDaysAt в документе остаётся.
      if (!r.settings.some((s) => ms(s.bonusDaysAt) || num(s.birthdayDays) > 0)) continue;
      if (!(await works(r))) continue;
      for (const doc of (await r.root.collection("clients").where("bonusBalance", ">", 0).get()).docs) {
        try {
          if (await checkGuest(r.root, doc, rule) > 0) burned += 1;
        } catch (e) {
          log.error(`guest-bonuses ${key}: ${e.message || e}`);
        }
      }
    }
    if (burned) log.log(`guest-bonuses: бонусы сгорели у ${burned} гостей`);
    return burned;
  }

  return { runExpiry, runBirthdays };
}

module.exports = { createGuestBonuses, daysOf, ruleOf, giftOf, giftLeft, WARN_DAYS, MIN_DAYS, MAX_DAYS };
