"use strict";

/**
 * Дилеры ZalPOS — партнёры, которые сами продают доступ к ZalPOS заведениям
 * от своего имени (сублицензионный договор, dealer-contract.js).
 *
 * Дилер — тот же партнёр (partners.js, коллекция partners), но kind: "dealer"
 * и оптовая скидка discountPct. Отличие от менеджера: менеджер получает
 * процент с оплат клиента, а клиента дилера оплачивает сам дилер — со своего
 * баланса по оптовой цене (розничная цена тарифа минус скидка).
 *
 * - Клиенты: владелец пришёл по ссылке или приглашению дилера → его
 *   заведения и сети получают dealerId (markVenue). У владельца в «Оплате»
 *   «Подписку оплачивает ваш дилер», своя оплата закрыта (server.js).
 * - Баланс: дилер выставляет себе счёт в кабинете (ИП/ООО платят переводом,
 *   чек в «Мой налог» с ИНН дилера), владелец платформы отмечает поступление
 *   в панели — баланс пополняется. Все движения — dealerOps (только
 *   дописываются), баланс — поле dealerBalance у дилера, меняется под замком.
 * - Продление: дилер выбирает тариф и период → оптовая цена списывается с
 *   баланса → подписка продлевается тем же applySubscriptionPayment, что и
 *   оплата картой (событие dealer_<операция> — повтор не задваивает).
 *   Сбой продления — деньги возвращаются на баланс той же операцией.
 * - Автопродление: за 2 дня до конца срока, если хватает баланса; не хватает —
 *   сигнал дилеру (бот, раз в сутки) за 7, 3 дня и в день окончания.
 * - Документы: договор, счёт, акт за месяц — Word (dealer-contract.js).
 *
 * Дилер видит о клиенте только название, тариф, срок и статус — данных гостей
 * и владельцев не видит (152-ФЗ).
 */

const crypto = require("crypto");
const docs = require("./dealer-contract");
const { createOnce, fingerprint } = require("./once");

const DAY_MS = 24 * 3600 * 1000;
const MIN_TOPUP = 1000;
// Годовой лимит дохода самозанятого (ст. 4 422-ФЗ).
const NPD_LIMIT = 2400000;
const MAX_TOPUP = 5_000_000;
const DEFAULT_DISCOUNT = 30;
const MAX_DISCOUNT = 70;
const PERIODS = ["monthly", "semiannual", "yearly"];
const PERIOD_LABEL = { monthly: "1 месяц", semiannual: "6 месяцев", yearly: "12 месяцев" };
const AUTO_RENEW_BEFORE_MS = 2 * DAY_MS;
const DEALER_TERMS_EDITION = "Редакция № 3 от 25 декабря 2026 г.";
const DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const toMs = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : v && v._seconds ? v._seconds * 1000 : 0);
const clip = (v, n) => String(v == null ? "" : v).replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, n);
const fmtRub = (n) => `${round2(n).toLocaleString("ru-RU", { minimumFractionDigits: 0, maximumFractionDigits: 2 })} ₽`;
const fmtDay = (ms) => new Date(ms).toLocaleDateString("ru-RU", { timeZone: "Europe/Moscow" });

/** Оптовая цена: розничная минус скидка, до копеек (не меньше 0). */
function wholesale(retail, discountPct) {
  const d = Math.min(MAX_DISCOUNT, Math.max(0, Number(discountPct) || 0));
  return Math.max(0, round2((Number(retail) || 0) * (100 - d) / 100));
}

/** Контрольные цифры ИНН (10 — организация, 12 — ИП). */
function innOk(inn) {
  const s = String(inn || "");
  const k = (w) => w.reduce((a, c, i) => a + c * Number(s[i]), 0) % 11 % 10;
  if (/^\d{10}$/.test(s)) return k([2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(s[9]);
  if (/^\d{12}$/.test(s)) {
    return k([7, 2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(s[10]) && k([3, 7, 2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(s[11]);
  }
  return false;
}

/** ОГРН (13) и ОГРНИП (15): последняя цифра — контрольная. */
function ogrnOk(v) {
  const s = String(v || "");
  if (!/^(\d{13}|\d{15})$/.test(s)) return false;
  return Number(BigInt(s.slice(0, -1)) % (s.length === 13 ? 11n : 13n) % 10n) === Number(s.at(-1));
}

/** Расчётный счёт и БИК: контрольный ключ (порядок Банка России). Ошибка в цифре — деньги ушли бы чужому. */
function accountOk(account, bik) {
  const a = String(account || "");
  const b = String(bik || "");
  if (!/^\d{20}$/.test(a) || !/^\d{9}$/.test(b)) return false;
  const head = /^(000|001|002)$/.test(b.slice(6)) ? `0${b.slice(4, 6)}` : b.slice(6);
  return Array.from(head + a).reduce((n, c, i) => n + Number(c) * [7, 1, 3][i % 3], 0) % 10 === 0;
}

/** Чего не хватает в реквизитах, чтобы в договоре было видно, кто его заключает. */
function legalGaps(l) {
  const x = l || {};
  const ooo = x.type === "ooo";
  return [
    ["name", ooo ? "название организации" : "ФИО предпринимателя"], ["inn", "ИНН"], ["ogrn", ooo ? "ОГРН" : "ОГРНИП"],
    ...(ooo ? [["kpp", "КПП"], ["signer", "кто подписывает"]] : []),
    ["address", "адрес"], ["account", "расчётный счёт"], ["bank", "банк"], ["bik", "БИК"],
  ].filter(([k]) => !String(x[k] || "").trim()).map(([, name]) => name);
}

/** Реквизиты дилера из кабинета: только известные поля, проверка форматов. */
function cleanLegal(b = {}) {
  const type = b.type === "ooo" ? "ooo" : "ip";
  const digits = (v, n) => String(v || "").replace(/\D/g, "").slice(0, n);
  const l = {
    type,
    name: clip(b.name, 160),
    inn: digits(b.inn, 12),
    ogrn: digits(b.ogrn, 15),
    kpp: type === "ooo" ? digits(b.kpp, 9) : "",
    signer: type === "ooo" ? clip(b.signer, 120) : "",
    basis: type === "ooo" ? clip(b.basis, 80) || "Устава" : "",
    address: clip(b.address, 240),
    account: digits(b.account, 20),
    bank: clip(b.bank, 120),
    bik: digits(b.bik, 9),
    corrAccount: digits(b.corrAccount, 20),
    email: clip(b.email, 120).toLowerCase(),
    phone: clip(b.phone, 30),
    // НДС дилера — для акта и назначения платежа: '' не указал, none — не платит.
    vat: ["none", "5", "7", "10", "22"].includes(String(b.vat || "")) ? String(b.vat) : "",
  };
  if (l.name.length < 3) throw Object.assign(new Error(type === "ooo" ? "Укажите название организации" : "Укажите ФИО предпринимателя"), { status: 400 });
  if (!innOk(l.inn)) throw Object.assign(new Error("Проверьте ИНН — не сходятся контрольные цифры"), { status: 400 });
  if (type === "ooo" && l.inn.length !== 10) throw Object.assign(new Error("У организации ИНН из 10 цифр"), { status: 400 });
  if (type === "ip" && l.inn.length !== 12) throw Object.assign(new Error("У ИП ИНН из 12 цифр"), { status: 400 });
  if (l.ogrn && l.ogrn.length !== (type === "ooo" ? 13 : 15)) throw Object.assign(new Error(type === "ooo" ? "ОГРН — 13 цифр" : "ОГРНИП — 15 цифр"), { status: 400 });
  if (l.ogrn && !ogrnOk(l.ogrn)) throw Object.assign(new Error(`Проверьте ${type === "ooo" ? "ОГРН" : "ОГРНИП"} — не сходится контрольная цифра`), { status: 400 });
  if (type === "ooo" && l.kpp && l.kpp.length !== 9) throw Object.assign(new Error("КПП — 9 цифр"), { status: 400 });
  if (l.bik && l.bik.length !== 9) throw Object.assign(new Error("БИК — 9 цифр"), { status: 400 });
  if (l.account && l.account.length !== 20) throw Object.assign(new Error("Расчётный счёт — 20 цифр"), { status: 400 });
  // Личный счёт: банк и налоговая увидят выплату физлицу, а не бизнесу.
  if (/^(40817|40820|423|426)/.test(l.account)) throw Object.assign(new Error("Это личный счёт физлица. Нужен расчётный счёт ИП или организации (у ИП начинается с 40802)"), { status: 400 });
  if (l.account && l.bik && !accountOk(l.account, l.bik)) throw Object.assign(new Error("Расчётный счёт и БИК не подходят друг к другу — проверьте цифры"), { status: 400 });
  if (l.corrAccount && l.corrAccount.length !== 20) throw Object.assign(new Error("Корр. счёт — 20 цифр"), { status: 400 });
  if (l.email && !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(l.email)) throw Object.assign(new Error("Проверьте почту для документов"), { status: 400 });
  return l;
}

/** Название дилера для владельца заведения. */
function dealerTitle(p) {
  const l = p.dealerLegal || {};
  if (l.name) return l.type === "ooo" ? l.name : `ИП ${l.name}`;
  return p.name || "дилер";
}

/** Контакты дилера для владельцев его заведений — только те, что дилер сам указал. */
function dealerContactOf(d) {
  const c = (d && d.dealerClientContact) || {};
  return c.phone || c.email ? { phone: c.phone || "", email: c.email || "" } : null;
}
function cleanClientContact(body) {
  const rawPhone = String(body.phone || "").trim();
  const digits = rawPhone.replace(/\D/g, "");
  let phone = "";
  if (digits) {
    if (digits.length < 10 || digits.length > 15) throw Object.assign(new Error("Телефон — 10–15 цифр, например +7 900 123-45-67"), { status: 400 });
    phone = rawPhone.replace(/[^\d+()\- ]/g, "").slice(0, 30);
  }
  const email = String(body.email || "").trim().toLowerCase().slice(0, 120);
  if (email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw Object.assign(new Error("Проверьте почту"), { status: 400 });
  return { phone, email };
}

function createDealers(deps) {
  const {
    store, db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireSuperAdmin,
    quoteSubscription, applyPayment, notify = async () => {}, notifyAdmins = () => {},
    platformLegal = async () => ({}), writeAuditLog = async () => {}, now = () => Date.now(),
  } = deps;
  const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  const once = createOnce();
  const col = (n) => store().collection(n);
  const partnersCol = () => col("partners");
  const opsCol = () => col("dealerOps");
  const invoicesCol = () => col("dealerInvoices");
  const refundsCol = () => col("dealerRefunds");
  // Вознаграждение дилера, когда клиент платит платформе сам (режим «direct»).
  const commissionsCol = () => col("dealerCommissions");
  const payoutsCol = () => col("dealerPayouts");
  // Кто, когда и какой текст принял: прошлые акцепты не затираются новым.
  const acceptancesCol = () => col("dealerAcceptances");
  const modeOf = (p) => (p && p.dealerMode === "direct" ? "direct" : "balance");
  const pctOf = (p, first) => Math.min(70, Math.max(0, Number(first ? p.firstPct ?? 30 : p.renewPct ?? 20) || 0));
  const err = (status, msg) => new HttpError(status, msg);
  const wrap = (fn) => async (...a) => {
    try {
      return await fn(...a);
    } catch (e) {
      if (e && e.status && !(e instanceof HttpError)) throw new HttpError(e.status, e.message);
      throw e;
    }
  };

  // Замок на дилера: баланс меняется строго по очереди (один процесс сервера).
  const locks = new Map();
  function withLock(id, fn) {
    const prev = locks.get(id) || Promise.resolve();
    const run = prev.then(fn);
    const tail = run.catch(() => {});
    locks.set(id, tail);
    tail.then(() => { if (locks.get(id) === tail) locks.delete(id); });
    return run;
  }

  async function partnerByUid(uid) {
    const snap = await partnersCol().where("uid", "==", uid).limit(1).get();
    return snap.empty ? null : { id: snap.docs[0].id, ...snap.docs[0].data() };
  }

  async function requireDealer(req) {
    const decoded = await verifyAuth(req);
    const p = await partnerByUid(decoded.uid);
    if (!p || p.status === "removed" || p.kind !== "dealer") throw err(403, "Вы не подключены как дилер ZalPOS — обратитесь к администратору");
    return { decoded, dealer: p };
  }

  const contractNumber = (p) => `ДЛ-${String(p.code || p.id).toUpperCase().slice(0, 16)}`;

  // ------------------------------------------------------------ клиенты

  /** Новое заведение или сеть владельца, закреплённого за дилером. */
  async function markVenue({ ownerUid, tenantId = null, chainId = null }) {
    if (!ownerUid || (!tenantId && !chainId)) return null;
    const client = (await col("partnerClients").doc(ownerUid).get()).data();
    if (!client) return null;
    const p = (await partnersCol().doc(client.partnerId).get()).data();
    if (!p || p.kind !== "dealer" || p.status === "removed") return null;
    const ref = db().collection(chainId ? "chains" : "tenants").doc(chainId || tenantId);
    const doc = (await ref.get()).data();
    // Точка сети своей подписки не имеет — платит сеть.
    if (!doc || (!chainId && doc.chainId)) return null;
    // Кто из сотрудников дилера привёл (для его отчёта); у сети — с первой точки.
    const staffId = client.staffId || doc.dealerStaffId || null;
    const direct = modeOf(p) === "direct";
    await ref.set({ dealerId: client.partnerId, dealerName: dealerTitle(p), dealerContact: dealerContactOf(p), dealerStaffId: staffId, dealerAt: ts(now()), dealerDirect: direct }, { merge: true });
    notify(client.partnerId, direct
      ? `🏪 Новое заведение клиента: «${doc.name || "заведение"}». Пробный период — бесплатно; оплачивает клиент сам, вам — ${pctOf(p, true)}% с первой оплаты и ${pctOf(p, false)}% с продлений.`
      : `🏪 Новое заведение клиента: «${doc.name || "заведение"}». Пробный период — бесплатно; продлить подписку можно в кабинете дилера.`).catch(() => {});
    return { dealerId: client.partnerId };
  }

  const TERM_FIELDS = { discountPct: DEFAULT_DISCOUNT, firstPct: 30, renewPct: 20 };
  const TERM_NAMES = { discountPct: "скидка с цен сайта", firstPct: "процент с первой оплаты", renewPct: "процент с продлений" };
  const termsText = (values) => Object.entries(values).map(([k, v]) => `${TERM_NAMES[k]} — ${String(v).replace(".", ",")}%`).join(", ");
  /**
   * Панель меняет скидку или проценты. Повысили — сразу; снизили дилеру с
   * договором — через 30 дней (п. 4.7), он видит это заранее. Меняет patch.
   */
  function planTerms(id, cur, patch) {
    if (cur.kind !== "dealer" || (patch.kind && patch.kind !== "dealer") || !cur.dealerTermsAcceptedAt) return null;
    const before = (cur.dealerNext && cur.dealerNext.values) || {};
    const soon = { ...before };
    const up = {};
    for (const [f, def] of Object.entries(TERM_FIELDS)) {
      if (patch[f] === undefined) continue;
      const old = Number(cur[f] ?? def);
      if (patch[f] < old) { soon[f] = patch[f]; delete patch[f]; } else {
        delete soon[f];
        if (patch[f] > old) up[f] = patch[f];
      }
    }
    const keys = Object.keys(soon);
    const same = keys.length === Object.keys(before).length && keys.every((k) => before[k] === soon[k]);
    if (!same) {
      const from = now() + 30 * DAY_MS;
      patch.dealerNext = keys.length ? { values: soon, from: ts(from), at: ts(now()) } : null;
      if (keys.length) notify(id, `📉 Условия изменятся с ${fmtDay(from)}: ${termsText(soon)}. До этого дня действуют прежние (договор, п. 4.7).`).catch(() => {});
    }
    if (Object.keys(up).length) notify(id, `📈 Условия стали лучше уже сейчас: ${termsText(up)}.`).catch(() => {});
    return patch.dealerNext || null;
  }
  /** Пришёл день изменения (или дилер согласился раньше). */
  async function applyNext(dealer) {
    const next = dealer.dealerNext;
    if (!next || !next.values) return false;
    const upd = { dealerNext: null };
    for (const f of Object.keys(TERM_FIELDS)) if (next.values[f] !== undefined) upd[f] = next.values[f];
    await partnersCol().doc(dealer.id).set(upd, { merge: true });
    Object.assign(dealer, upd);
    notify(dealer.id, `Новые условия действуют с сегодняшнего дня: ${termsText(next.values)}.`).catch(() => {});
    return true;
  }

  /** Сменился способ оплаты дилера — отметка у всех его заведений и сетей. */
  async function syncMode(dealerId, mode) {
    const firestore = db();
    const direct = mode === "direct";
    for (const c of ["tenants", "chains"]) {
      const snap = await firestore.collection(c).where("dealerId", "==", dealerId).get();
      for (const d of snap.docs) await d.ref.set({ dealerDirect: direct }, { merge: true });
    }
  }

  /**
   * Клиент дилера (режим «direct») оплатил подписку сам — дилеру начисляется
   * вознаграждение: firstPct с первой оплаты заведения, renewPct — с
   * продлений. Повтор уведомления о том же платеже не задваивает.
   */
  async function onDirectPayment({ invId, kind, id, amount, test = false, planName = "", at: paidMs = 0 }) {
    if (test || !invId || !(Number(amount) > 0)) return null;
    const target = (await db().collection(kind === "chain" ? "chains" : "tenants").doc(id).get()).data();
    if (!target || !target.dealerId) return null;
    const dealerId = target.dealerId;
    const p = (await partnersCol().doc(dealerId).get()).data();
    if (!p || p.kind !== "dealer" || p.status !== "active" || modeOf(p) !== "direct") return null;
    return withLock(dealerId, async () => {
      const ref = commissionsCol().doc(`c_${String(invId).replace(/[^\w-]/g, "_").slice(0, 80)}`);
      if ((await ref.get()).exists) return null;
      // Возвращённая клиенту оплата первой не считается.
      const first = (await commissionsCol().where("targetId", "==", id).get()).docs.every((x) => x.data().refundedAt || x.data().reversalOf);
      const pct = pctOf(p, first);
      const commission = round2(Number(amount) * pct / 100);
      const at = paidMs || now();
      // Начисленное — свежее: рядом могла пройти оплата другого клиента.
      const earned = Number(((await partnersCol().doc(dealerId).get()).data() || {}).dealerEarned) || 0;
      const batch = store().batch();
      batch.set(ref, {
        partnerId: dealerId, targetKind: kind === "chain" ? "chain" : "tenant", targetId: id, venueName: target.name || "",
        invId: String(invId), amount: round2(amount), pct, first, commission, planName: planName || "", at: ts(at), status: "accrued", paidOutAt: null,
      });
      batch.set(partnersCol().doc(dealerId), { dealerEarned: round2(earned + commission) }, { merge: true });
      await batch.commit();
      notify(dealerId, `💰 «${target.name || "Заведение"}» оплатило подписку ${fmtRub(amount)}. Ваше вознаграждение ${pct}% (${first ? "первая оплата" : "продление"}): <b>${fmtRub(commission)}</b>.`).catch(() => {});
      return { commission, pct, first };
    });
  }

  /**
   * Клиенту вернули деньги за подписку — вознаграждение с неё снимаем строкой
   * с минусом: ещё не выплаченное уменьшится сразу, выплаченное — в следующий раз.
   */
  async function reverseCommission(id, by) {
    const ref = commissionsCol().doc(id);
    const dealerId = ((await ref.get()).data() || {}).partnerId;
    if (!dealerId) throw err(404, "Начисление не найдено");
    return withLock(dealerId, async () => {
      const x = (await ref.get()).data();
      if (x.reversalOf) throw err(409, "Это уже строка возврата");
      if (x.refundedAt) throw err(409, "Возврат по этой оплате уже учтён");
      const earned = Number(((await partnersCol().doc(dealerId).get()).data() || {}).dealerEarned) || 0;
      const batch = store().batch();
      batch.set(ref, { refundedAt: ts(now()), refundedBy: by }, { merge: true });
      batch.set(commissionsCol().doc(`${id}_back`), {
        partnerId: dealerId, targetKind: x.targetKind, targetId: x.targetId, venueName: x.venueName || "", invId: x.invId,
        amount: round2(-x.amount), pct: x.pct, first: !!x.first, commission: round2(-x.commission), planName: x.planName || "",
        reversalOf: id, at: ts(now()), status: "accrued", paidOutAt: null,
      });
      batch.set(partnersCol().doc(dealerId), { dealerEarned: round2(earned - x.commission) }, { merge: true });
      await batch.commit();
      notify(dealerId, `↩️ Клиенту «${x.venueName || "заведение"}» вернули оплату ${fmtRub(x.amount)} — вознаграждение ${fmtRub(x.commission)} с неё снято (договор, п. 4.8.2).`).catch(() => {});
      return { commission: x.commission };
    });
  }

  // ------------------------------------------------------------ выплата вознаграждения

  const contractAtOf = (d) => toMs(d.dealerContractAt) || toMs(d.dealerTermsAcceptedAt) || 0;
  const payToOf = (l) => ({ name: l.type === "ooo" ? l.name || "" : l.name ? `ИП ${l.name}` : "", inn: l.inn || "", kpp: l.kpp || "", account: l.account || "", bank: l.bank || "", bik: l.bik || "", corrAccount: l.corrAccount || "" });
  const rowOfCommission = (x) => ({ at: toMs(x.at), venueName: x.venueName || "", first: !!x.first, base: x.amount, pct: x.pct, amount: x.commission });
  /** Всё для перевода: сколько, куда, с каким назначением, номер будущего акта, чего не хватает. */
  async function payoutPlan(d) {
    const [snap, done] = await Promise.all([
      commissionsCol().where("partnerId", "==", d.id).where("status", "==", "accrued").get(),
      payoutsCol().where("partnerId", "==", d.id).get(),
    ]);
    const items = snap.docs.map((x) => ({ id: x.id, ...x.data() })).sort((a, b) => toMs(a.at) - toMs(b.at));
    const l = d.dealerLegal || {};
    const total = round2(items.reduce((n, x) => n + (Number(x.commission) || 0), 0));
    const cn = contractNumber(d);
    const seq = done.size + 1;
    const actNumber = `${cn}-В${seq}`;
    const cAt = contractAtOf(d);
    const vat = docs.vatText(l.vat, total);
    const gaps = legalGaps(l);
    return {
      dealerId: d.id, dealer: dealerTitle(d), total, items, seq, actNumber, contractNumber: cn, contractAt: cAt, legal: l, payTo: payToOf(l),
      purpose: `Оплата услуг по договору № ${cn}${cAt ? ` от ${fmtDay(cAt)}` : ""}, акт № ${actNumber} от ${fmtDay(now())}.${vat ? ` ${vat[0].toUpperCase()}${vat.slice(1)}` : ""}`,
      vatKnown: !!l.vat, askedAt: toMs(d.dealerPayoutAskAt) || null,
      // Платить без стороны договора и расчётного счёта нельзя: основания нет.
      stop: gaps.length ? `дилер не заполнил реквизиты: ${gaps.join(", ")}` : !d.dealerTermsAcceptedAt ? "дилер не принял договор" : "",
    };
  }

  async function commissionsOf(dealerId) {
    const [snap, paySnap] = await Promise.all([commissionsCol().where("partnerId", "==", dealerId).get(), payoutsCol().where("partnerId", "==", dealerId).get()]);
    const payouts = paySnap.docs.map((d) => ({ id: d.id, number: d.data().actNumber, amount: d.data().amount, paidAt: toMs(d.data().paidAt) })).sort((a, b) => b.paidAt - a.paidAt);
    const list = snap.docs.map((d) => ({ id: d.id, ...d.data() })).map((x) => ({
      id: x.id, back: !!x.reversalOf, refunded: !!x.refundedAt,
      at: toMs(x.at), venue: x.venueName || "", amount: x.amount, pct: x.pct, first: !!x.first, commission: x.commission,
      status: x.status, paidOutAt: toMs(x.paidOutAt) || null, planName: x.planName || "",
    })).sort((a, b) => b.at - a.at);
    const sum = (f) => round2(list.filter(f).reduce((s, x) => s + x.commission, 0));
    return { list: list.slice(0, 300), payouts, accrued: sum((x) => x.status === "accrued"), paid: sum((x) => x.status === "paid") };
  }

  /** Заведения и сети дилера (без точек сетей). */
  async function targetsOf(dealerId) {
    const firestore = db();
    const [t, c] = await Promise.all([
      firestore.collection("tenants").where("dealerId", "==", dealerId).get(),
      firestore.collection("chains").where("dealerId", "==", dealerId).get(),
    ]);
    const list = [
      ...t.docs.filter((d) => !d.data().chainId).map((d) => ({ kind: "tenant", id: d.id, ...d.data() })),
      ...c.docs.map((d) => ({ kind: "chain", id: d.id, ...d.data() })),
    ].filter((x) => x.status !== "deleted" && x.status !== "dissolved");
    const subs = await Promise.all(list.map((x) => firestore.collection("subscriptions").doc(x.id).get().catch(() => null)));
    const planIds = [...new Set(subs.map((s) => s && s.data() && s.data().planId).filter(Boolean))];
    const plans = new Map((await Promise.all(planIds.map((id) => firestore.collection("plans").doc(id).get().catch(() => null))))
      .filter((d) => d && d.exists).map((d) => [d.id, d.data()]));
    const points = await Promise.all(list.map((x) => (x.kind === "chain"
      ? firestore.collection("tenants").where("chainId", "==", x.id).get().then((s) => s.docs.filter((d) => d.data().status !== "deleted").length).catch(() => 1)
      : 1)));
    return list.map((x, i) => {
      const sub = (subs[i] && subs[i].data()) || {};
      const end = toMs(sub.currentPeriodEnd) || toMs(sub.trialEndsAt) || 0;
      const status = sub.status === "trial" ? "trial" : sub.status === "active" && end > now() ? "active" : sub.status === "past_due" || (end && end <= now()) ? "expired" : sub.status || "trial";
      const ar = x.dealerAutoRenew || {};
      return {
        kind: x.kind, id: x.id, name: x.name || (x.kind === "chain" ? "Сеть" : "Заведение"), slug: x.slug || "",
        planId: sub.planId || x.planId || "", planName: (plans.get(sub.planId) || {}).name || "", billingPeriod: sub.billingPeriod || "monthly",
        status, paidUntil: end || null, points: points[i], blocked: x.status === "suspended" || x.status === "past_due",
        pastDueSince: toMs(sub.pastDueSince) || null,
        autoRenew: { on: ar.on === true, planId: ar.planId || sub.planId || "", billingPeriod: PERIODS.includes(ar.billingPeriod) ? ar.billingPeriod : sub.billingPeriod || "monthly" },
        dealerAt: toMs(x.dealerAt) || null, staffId: x.dealerStaffId || null,
      };
    }).sort((a, b) => (a.paidUntil || 0) - (b.paidUntil || 0));
  }

  /**
   * Заведение больше не за дилером: платит ZalPOS само. Оплаченный срок остаётся,
   * автопродление с баланса дилера и пометки о нём — нет.
   */
  async function release(kind, id, why = "") {
    const ref = db().collection(kind === "chain" ? "chains" : "tenants").doc(id);
    const doc = (await ref.get()).data();
    if (!doc || !doc.dealerId) return false;
    const del = admin.firestore.FieldValue.delete();
    await ref.set({ dealerId: del, dealerName: del, dealerContact: del, dealerAutoRenew: del, dealerDirect: del, dealerStaffId: del, dealerDetachedAt: ts(now()) }, { merge: true });
    notify(doc.dealerId, `↪️ «${doc.name || "заведение"}» ${why || "перешло на прямую оплату ZalPOS"} и больше не числится за вами. Оплаченный срок сохранён.`).catch(() => {});
    return true;
  }
  /** Дилера удаляют: его заведения не должны остаться без возможности заплатить. */
  async function releaseAll(dealerId) {
    let n = 0;
    for (const x of await targetsOf(dealerId)) if (await release(x.kind, x.id)) n++;
    return n;
  }
  /** Незакрытые расчёты: пока они есть, дилера нельзя удалить — это его деньги. */
  async function debtsOf(dealerId) {
    const p = (await partnersCol().doc(dealerId).get()).data() || {};
    const [refSnap, comSnap] = await Promise.all([
      refundsCol().where("partnerId", "==", dealerId).where("status", "==", "requested").get(),
      commissionsCol().where("partnerId", "==", dealerId).where("status", "==", "accrued").get(),
    ]);
    const owed = round2(comSnap.docs.reduce((n, x) => n + (Number(x.data().commission) || 0), 0));
    return [
      round2(p.dealerBalance || 0) > 0 ? `на балансе ${fmtRub(p.dealerBalance)}` : "",
      refSnap.size ? `не переведён возврат ${fmtRub(refSnap.docs.reduce((n, x) => n + (Number(x.data().amount) || 0), 0))}` : "",
      owed > 0 ? `начислено к выплате ${fmtRub(owed)}` : "",
    ].filter(Boolean);
  }

  async function targetOf(dealerId, kind, id) {
    if (!["tenant", "chain"].includes(kind) || !/^[\w-]{1,64}$/.test(String(id || ""))) throw err(400, "Не указано заведение");
    const ref = db().collection(kind === "chain" ? "chains" : "tenants").doc(id);
    const doc = (await ref.get()).data();
    if (!doc || doc.dealerId !== dealerId || doc.status === "deleted") throw err(404, "Это заведение не числится за вами");
    if (kind === "tenant" && doc.chainId) throw err(412, "Точка сети — продлевается вся сеть");
    return { ref, doc };
  }

  /** Цены для продления: розничная (как у владельца) и ваша. */
  async function quote(dealer, { kind, id, planId, billingPeriod }) {
    if (!PERIODS.includes(billingPeriod)) throw err(400, "Период — 1, 6 или 12 месяцев");
    if (typeof planId !== "string" || !/^[\w-]{1,64}$/.test(planId)) throw err(400, "Выберите тариф");
    await targetOf(dealer.id, kind, id);
    const q = await quoteSubscription({ isChain: kind === "chain", tenantId: kind === "tenant" ? id : null, chainId: kind === "chain" ? id : null, planId, billingPeriod });
    const discountPct = Number(dealer.discountPct ?? DEFAULT_DISCOUNT);
    const price = wholesale(q.price, discountPct);
    return { retail: round2(q.price), price, discountPct, planName: q.plan.name || planId, billingPeriod, locationCount: q.locationCount || 1, periodLabel: PERIOD_LABEL[billingPeriod] };
  }

  async function plansFor() {
    const snap = await db().collection("plans").get();
    return snap.docs.map((d) => ({ id: d.id, ...d.data() }))
      .filter((p) => p.archived !== true)
      .map((p) => ({ id: p.id, name: p.name || p.id, isChainPlan: !!p.isChainPlan, sortOrder: Number(p.sortOrder) || 0 }))
      .sort((a, b) => a.sortOrder - b.sortOrder);
  }

  // ------------------------------------------------------------ баланс

  /** Движение по балансу. delta < 0 — списание; нельзя уйти в минус. */
  async function move(dealerId, delta, op) {
    return withLock(dealerId, async () => {
      const ref = partnersCol().doc(dealerId);
      const cur = (await ref.get()).data();
      if (!cur) throw err(404, "Дилер не найден");
      const before = round2(cur.dealerBalance || 0);
      const after = round2(before + delta);
      if (after < -0.001) throw err(402, `Не хватает ${fmtRub(-after)} на балансе — пополните баланс`);
      const { id: opId, ...fields } = op;
      const opRef = opId ? opsCol().doc(opId) : opsCol().doc();
      if (opId && (await opRef.get()).exists) return { id: opRef.id, balance: before, duplicate: true };
      // Операция и баланс — одной записью: перезапуск сервера между ними
      // оставил бы «оплату», которой нет на балансе.
      const batch = store().batch();
      batch.set(opRef, { partnerId: dealerId, amount: round2(delta), balanceAfter: after, at: ts(now()), ...fields });
      batch.set(ref, { dealerBalance: after, dealerBalanceAt: ts(now()) }, { merge: true });
      await batch.commit();
      return { id: opRef.id, balance: after };
    });
  }

  /**
   * Заявление на возврат закрывают один раз: «Перевёл» в панели и «Отозвать» у
   * дилера в одну секунду иначе и вернули бы деньги на счёт, и оставили на балансе.
   */
  function closeRefund(ref, busy, patch) {
    return store().runTransaction(async (tx) => {
      if (((await tx.get(ref)).data() || {}).status !== "requested") throw err(409, busy);
      tx.set(ref, patch, { merge: true });
    });
  }

  /** Дошло ли продление до подписки (срок сдвинут), даже если дальше был сбой. */
  const renewalApplied = async (opId) => {
    const ev = (await db().collection("billingEvents").doc(`dealer_${opId}`).get()).data();
    return !!ev && (ev.periodApplied === true || ev.applied === true);
  };
  const applyCharge = (opId, o) => applyPayment({
    eventId: `dealer_${opId}`, provider: "dealer", status: "succeeded",
    tenantId: o.target.kind === "tenant" ? o.target.id : null, chainId: o.target.kind === "chain" ? o.target.id : null,
    planId: o.planId, billingPeriod: o.billingPeriod, amount: Math.abs(o.amount), purpose: "subscription", paidPoints: o.locationCount || 0,
    // Прежнее автосписание картой больше не действует: платит дилер.
    extra: { robokassaParentInvId: null, dealerId: o.partnerId, dealerOpId: opId },
  });
  const chargeDone = (opId) => opsCol().doc(opId).set({ pending: false }, { merge: true });
  /** Деньги обратно за непрошедшее продление. Номер операции свой — второй раз не вернётся. */
  const giveBack = async (opId, o) => {
    await move(o.partnerId, Math.abs(o.amount), { id: `refund_${opId}`, type: "refund", refundOf: opId, target: o.target, planName: o.planName || "", billingPeriod: o.billingPeriod || "", retail: o.retail || 0, note: "продление не прошло — деньги возвращены" });
    await chargeDone(opId);
  };

  /** Продлить клиенту: списать с баланса, продлить подписку; сбой — вернуть деньги. */
  async function renew(dealer, { kind, id, planId, billingPeriod, by = "dealer", auto = false, expect = null }) {
    const { doc } = await targetOf(dealer.id, kind, id);
    if (doc.status === "suspended") throw err(412, "Заведение заблокировано администратором ZalPOS — продление его не откроет. Напишите в поддержку");
    const q = await quote(dealer, { kind, id, planId, billingPeriod });
    if (q.price <= 0) throw err(412, "Для этого тарифа нет цены на выбранный период");
    // Пока окно было открыто, цена изменилась: списываем только то, что дилер видел.
    if (expect !== null && Math.abs(round2(expect) - q.price) > 0.005) throw err(409, `Цена изменилась: сейчас ${fmtRub(q.price)}, а было ${fmtRub(round2(expect))}. Проверьте и нажмите ещё раз`);
    const op = {
      type: "charge", target: { kind, id, name: doc.name || "" }, planId, planName: q.planName, billingPeriod,
      retail: q.retail, discountPct: q.discountPct, locationCount: q.locationCount, by, auto, pending: true,
    };
    const charge = await move(dealer.id, -q.price, op);
    const o = { ...op, partnerId: dealer.id, amount: -q.price };
    try {
      await applyCharge(charge.id, o);
      await chargeDone(charge.id);
    } catch (e) {
      // Срок уже сдвинут, споткнулись на мелочах после него — деньги не возвращаем,
      // остальное доделает фоновая проверка (recoverCharges).
      if (!(await renewalApplied(charge.id).catch(() => true))) {
        await giveBack(charge.id, o);
        throw err(500, `Продление не прошло, деньги вернулись на баланс: ${e.message || e}`);
      }
      console.error(`dealers: продление ${charge.id}: ${e.message || e}`);
    }
    await writeAuditLog({ tenantId: kind === "tenant" ? id : null, actorId: null, action: "dealerRenewed", metadata: { dealerId: dealer.id, chainId: kind === "chain" ? id : null, planId, billingPeriod, opId: charge.id, auto } }).catch(() => {});
    return { opId: charge.id, balance: charge.balance, ...q };
  }

  /**
   * Сервер остановился между списанием и продлением — довести до конца:
   * продлить (повтор срок не удвоит) или вернуть деньги.
   */
  async function recoverCharges() {
    const snap = await opsCol().where("pending", "==", true).get();
    for (const d of snap.docs) {
      const o = d.data();
      if (o.type !== "charge" || now() - toMs(o.at) < 5 * 60 * 1000) continue;
      try {
        if ((await opsCol().doc(`refund_${d.id}`).get()).exists) { await chargeDone(d.id); continue; }
        try {
          await applyCharge(d.id, o);
          await chargeDone(d.id);
        } catch (e) {
          if (await renewalApplied(d.id)) throw e;
          await giveBack(d.id, o);
          notify(o.partnerId, `Продление «${o.target.name || "заведение"}» не прошло — ${fmtRub(Math.abs(o.amount))} вернулись на баланс. Попробуйте ещё раз.`).catch(() => {});
        }
      } catch (e) {
        console.error(`dealers: продление ${d.id} не завершено: ${e.message || e}`);
      }
    }
  }

  /** Номер платежа → сколько заплатил дилер (возвращённые — нет). */
  async function chargeAmounts() {
    const amounts = {};
    const [ch, back] = await Promise.all([opsCol().where("type", "==", "charge").get(), opsCol().where("type", "==", "refund").get()]);
    for (const d of ch.docs) amounts[`dealer_${d.id}`] = Math.abs(d.data().amount);
    for (const d of back.docs) delete amounts[`dealer_${d.data().refundOf}`];
    return amounts;
  }

  // Начисление не записалось (сбой базы) — оплата клиента не теряется: повторим.
  const pendingCol = () => col("dealerPending");
  async function queueDirect(args) {
    const { invId, kind, id, amount, planName = "" } = args;
    await pendingCol().doc(String(invId)).set({ invId: String(invId), kind, id, amount: Number(amount) || 0, planName, at: ts(now()) });
  }
  async function retryDirect() {
    for (const d of (await pendingCol().get()).docs) {
      const x = d.data();
      try {
        await onDirectPayment({ ...x, at: toMs(x.at) });
        await d.ref.delete();
      } catch (e) {
        console.error(`dealers: начисление ${d.id}: ${e.message || e}`);
      }
    }
  }

  // ------------------------------------------------------------ счета

  async function nextInvoiceNumber() {
    return withLock("__invoice_no", async () => {
      const ref = col("dealerCounters").doc("main");
      const n = (Number(((await ref.get()).data() || {}).invoiceNo) || 0) + 1;
      await ref.set({ invoiceNo: n }, { merge: true });
      return `Д-${String(n).padStart(4, "0")}`;
    });
  }

  async function createInvoice(dealer, amount) {
    const a = round2(amount);
    if (!(a >= MIN_TOPUP) || a > MAX_TOPUP) throw err(400, `Сумма пополнения — от ${fmtRub(MIN_TOPUP)} до ${fmtRub(MAX_TOPUP)}`);
    if (!dealer.dealerLegal || !dealer.dealerLegal.inn) throw err(412, "Сначала заполните реквизиты дилера — они нужны для счёта и чека");
    // Счёт без реквизитов получателя оплатить нельзя — не выставляем.
    const platform = (await platformLegal().catch(() => ({}))) || {};
    if (!platform.inn || !platform.bankAccount || !platform.bik) {
      notifyAdmins("⚠️ Дилер не смог выставить счёт: в панели не заполнены реквизиты платформы (Панель → «Реквизиты»: ИНН, расчётный счёт, БИК).");
      throw err(503, "Счёт сейчас не выставить: ZalPOS дописывает свои банковские реквизиты. Попробуйте позже или напишите в поддержку.");
    }
    const open = (await invoicesCol().where("partnerId", "==", dealer.id).where("status", "==", "issued").get()).size;
    if (open >= 5) throw err(429, "У вас уже 5 неоплаченных счетов — оплатите или отмените их");
    const number = await nextInvoiceNumber();
    const ref = invoicesCol().doc();
    const inv = { partnerId: dealer.id, number, amount: a, status: "issued", createdAt: ts(now()), payer: dealer.dealerLegal };
    await ref.set(inv);
    notifyAdmins(`🧾 Дилер ${clip(dealerTitle(dealer), 80)} выставил себе счёт ${number} на ${fmtRub(a)} — после поступления отметьте «Оплата пришла» в панели («Дилеры» → «Счета дилеров»).`);
    return { id: ref.id, number, amount: a };
  }

  /**
   * Поступление денег по счёту. Сумма и день — из банковской выписки: по дню
   * поступления считается доход самозанятого и срок чека, а не по дню отметки.
   * Повтор — без двойного зачисления.
   */
  async function markInvoicePaid(invoiceId, by, { amount, date } = {}) {
    return withLock(`inv:${invoiceId}`, async () => {
      const ref = invoicesCol().doc(invoiceId);
      const inv = (await ref.get()).data();
      if (!inv) throw err(404, "Счёт не найден");
      if (inv.status === "paid") return { already: true, balance: null };
      const sum = amount === undefined || amount === null || amount === "" ? inv.amount : round2(amount);
      if (!(sum > 0) || sum > MAX_TOPUP) throw err(400, "Проверьте сумму поступления");
      const today = new Date(now() + 3 * 3600e3).toISOString().slice(0, 10);
      const day = /^\d{4}-\d{2}-\d{2}$/.test(String(date || "")) ? date : today;
      const issued = new Date(toMs(inv.createdAt) + 3 * 3600e3).toISOString().slice(0, 10);
      if (day > today) throw err(400, "День поступления ещё не наступил");
      if (day < issued) throw err(400, `Деньги не могли прийти раньше счёта (${fmtDay(toMs(inv.createdAt))})`);
      const at = day === today ? now() : Date.parse(`${day}T12:00:00+03:00`);
      const r = await move(inv.partnerId, sum, { id: `topup_${invoiceId}`, type: "topup", invoiceId, invoiceNumber: inv.number, by, at: ts(at) });
      await ref.set({ status: "paid", paidAmount: sum, paidAt: ts(at), markedAt: ts(now()), paidBy: by }, { merge: true });
      notify(inv.partnerId, `✅ Оплата по счёту ${inv.number} пришла: на баланс зачислено <b>${fmtRub(sum)}</b>${sum !== inv.amount ? ` (в счёте было ${fmtRub(inv.amount)})` : ""}.`).catch(() => {});
      return { balance: r.balance, amount: sum };
    });
  }
  /** Отмена счёта — под тем же замком, что и поступление. */
  async function cancelInvoice(invoiceId, by, owner = "") {
    return withLock(`inv:${invoiceId}`, async () => {
      const ref = invoicesCol().doc(invoiceId);
      const inv = (await ref.get()).data();
      if (!inv || (owner && inv.partnerId !== owner)) throw err(404, "Счёт не найден");
      if (inv.status !== "issued") throw err(409, "Отменить можно только неоплаченный счёт");
      await ref.set({ status: "cancelled", cancelledAt: ts(now()), cancelledBy: by }, { merge: true });
    });
  }

  // ------------------------------------------------------------ сводка кабинета

  // ------------------------------------------------------------ сотрудники дилера
  // Люди дилера со своими ссылками: заведение по ссылке — дилера, с пометкой
  // «кто привёл». Процент сотрудника назначает и платит дилер сам; программа
  // только считает отчёт. ZalPOS сотрудникам ничего не платит.
  const staffCol = () => col("dealerStaff");
  const STAFF_MAX = 50;
  const CODE_CHARS = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  async function staffByCode(code) {
    const c = String(code || "").trim().toUpperCase().replace(/[^A-Z0-9]/g, "").slice(0, 20);
    if (c.length < 6) return null;
    const snap = await staffCol().where("code", "==", c).limit(1).get();
    if (snap.empty) return null;
    const x = snap.docs[0].data();
    if (x.status !== "active") return null;
    return { id: snap.docs[0].id, dealerId: x.partnerId, name: x.name || "" };
  }
  async function newStaffCode() {
    for (let i = 0; i < 20; i++) {
      const c = `S${Array.from(require("crypto").randomBytes(7)).map((b) => CODE_CHARS[b % CODE_CHARS.length]).join("")}`;
      const [a, b] = await Promise.all([staffCol().where("code", "==", c).limit(1).get(), partnersCol().where("code", "==", c).limit(1).get()]);
      if (a.empty && b.empty) return c;
    }
    throw err(500, "Не удалось подобрать код — попробуйте ещё раз");
  }
  async function staffOf(dealerId) {
    return (await staffCol().where("partnerId", "==", dealerId).get()).docs.map((d) => ({ id: d.id, ...d.data() }))
      .map((x) => ({
        id: x.id, name: x.name || "", code: x.code, percent: Number(x.percent) || 0,
        // Процент с продлений; не задан — как с первой оплаты (старые записи).
        renewPercent: x.renewPercent == null ? Number(x.percent) || 0 : Number(x.renewPercent) || 0,
        status: x.status || "active", createdAt: toMs(x.createdAt) || null,
      }))
      .sort((a, b) => (a.createdAt || 0) - (b.createdAt || 0));
  }
  const cleanStaffName = (v) => clip(v, 60);
  const cleanPercent = (v) => {
    const n = Number(v);
    if (!Number.isFinite(n) || n < 0 || n > 100) throw err(400, "Процент — от 0 до 100");
    return round2(n);
  };
  /** Отчёт по сотрудникам за месяц: заведения, продления, сумма к выплате по их проценту. */
  async function staffReport(dealer, month) {
    const m = String(month || "").match(/^(\d{4})-(\d{2})$/);
    if (!m || Number(m[2]) < 1 || Number(m[2]) > 12) throw err(400, "Месяц — в виде 2026-12");
    const from = Date.parse(`${m[1]}-${m[2]}-01T00:00:00+03:00`);
    const to = Date.parse(`${Number(m[2]) === 12 ? Number(m[1]) + 1 : m[1]}-${String(Number(m[2]) === 12 ? 1 : Number(m[2]) + 1).padStart(2, "0")}-01T00:00:00+03:00`);
    const [staff, targets, opsSnap, comSnap] = await Promise.all([
      staffOf(dealer.id), targetsOf(dealer.id), opsCol().where("partnerId", "==", dealer.id).get(),
      commissionsCol().where("partnerId", "==", dealer.id).get(),
    ]);
    const byTarget = new Map(targets.map((t) => [`${t.kind}:${t.id}`, t]));
    const rows = new Map(staff.map((x) => [x.id, { ...x, venues: 0, newVenues: 0, renewals: 0, retail: 0, paid: 0, earn: 0, items: [] }]));
    const own = { id: "", name: "Без сотрудника (ваша ссылка)", percent: 0, renewPercent: 0, venues: 0, newVenues: 0, renewals: 0, retail: 0, paid: 0, earn: 0, items: [] };
    const rowOf = (staffId) => (staffId && rows.get(staffId)) || own;
    for (const t of targets) {
      const r = rowOf(t.staffId);
      r.venues++;
      if (t.dealerAt && t.dealerAt >= from && t.dealerAt < to) r.newVenues++;
    }
    // Все оплаты заведений за всё время: продления с баланса дилера и оплаты
    // клиентов напрямую. Первая оплата заведения — по проценту сотрудника за
    // первую оплату, следующие — по проценту за продления.
    const events = [];
    for (const d of opsSnap.docs) {
      const o = d.data();
      if ((o.type !== "charge" && o.type !== "refund") || !o.target) continue;
      events.push({ at: toMs(o.at), key: `${o.target.kind}:${o.target.id}`, sign: o.type === "refund" ? -1 : 1, retail: o.retail || 0, paid: -o.amount,
        venue: o.target.name || "", plan: o.planName || "", period: o.billingPeriod || "" });
    }
    for (const d of comSnap.docs) {
      const c = d.data();
      events.push({ at: toMs(c.at), key: `${c.targetKind}:${c.targetId}`, sign: c.reversalOf ? -1 : 1, retail: Math.abs(c.amount || 0), paid: 0, venue: c.venueName || "", plan: c.planName || "", period: "", direct: true, back: !!c.reversalOf, wasFirst: !!c.first });
    }
    events.sort((a, b) => a.at - b.at);
    const seen = new Set();
    for (const e of events) {
      const first = e.sign > 0 && !seen.has(e.key);
      if (e.sign > 0) seen.add(e.key);
      if (e.at < from || e.at >= to) continue;
      const t = byTarget.get(e.key);
      const r = rowOf(t ? t.staffId : null);
      const pct = (e.back ? e.wasFirst : first) ? r.percent || 0 : r.renewPercent || 0;
      const earn = round2(e.sign * e.retail * pct / 100);
      r.renewals += e.sign;
      r.paid = round2(r.paid + e.paid);
      r.retail = round2(r.retail + e.sign * e.retail);
      r.earn = round2(r.earn + earn);
      r.items.push({ at: e.at, venue: e.venue, plan: e.plan, period: e.period, retail: e.sign * e.retail, paid: e.paid, first, pct, earn, direct: !!e.direct });
    }
    const list = [...rows.values(), own].filter((r) => r.id || r.venues || r.renewals).map((r) => ({
      ...r, items: r.items.sort((a, b) => a.at - b.at),
    }));
    return { month: `${m[1]}-${m[2]}`, rows: list, total: round2(list.reduce((x, r) => x + r.earn, 0)) };
  }
  function staffCsv(rep) {
    const q = (v) => `"${String(v ?? "").replace(/"/g, '""')}"`;
    const num = (n) => (Math.round((Number(n) || 0) * 100) / 100).toFixed(2).replace(".", ",");
    const day = (ms) => new Date(ms).toLocaleDateString("ru-RU", { timeZone: "Europe/Moscow" });
    const lines = [["Сотрудник", "Заведение", "Дата продления", "Тариф", "Цена сайта, ₽", "Вы заплатили ZalPOS, ₽", "Процент сотрудника", "Сотруднику, ₽"].map(q).join(";")];
    for (const r of rep.rows) {
      for (const it of r.items) lines.push([r.name, `${it.venue}${it.first ? " (первая оплата)" : ""}`, day(it.at), it.plan, num(it.retail), num(it.paid), `${it.pct}%`, num(it.earn)].map(q).join(";"));
      lines.push([q(`Итого: ${r.name}`), "", "", "", q(num(r.retail)), q(num(r.paid)), q(`${r.percent}% / ${r.renewPercent}%`), q(num(r.earn))].join(";"));
    }
    lines.push("", [q("Всего сотрудникам за месяц"), "", "", "", "", "", "", q(num(rep.total))].join(";"));
    return Buffer.from(`\uFEFF${lines.join("\r\n")}\r\n`, "utf8");
  }

  async function dashboard(dealer) {
    const [targets, opsSnap, invSnap, plans, refSnap] = await Promise.all([
      targetsOf(dealer.id),
      opsCol().where("partnerId", "==", dealer.id).get(),
      invoicesCol().where("partnerId", "==", dealer.id).get(),
      plansFor(),
      refundsCol().where("partnerId", "==", dealer.id).get(),
    ]);
    const refunds = refSnap.docs.map((d) => ({ id: d.id, ...d.data() })).map((x) => ({
      id: x.id, amount: x.amount, status: x.status, requestedAt: toMs(x.requestedAt), paidAt: toMs(x.paidAt) || null, note: x.note || "",
    })).sort((a, b) => b.requestedAt - a.requestedAt);
    const ops = opsSnap.docs.map((d) => ({ id: d.id, ...d.data() })).map((o) => ({
      id: o.id, type: o.type, amount: o.amount, balanceAfter: o.balanceAfter, at: toMs(o.at),
      target: o.target ? { kind: o.target.kind, name: o.target.name } : null, planName: o.planName || "", billingPeriod: o.billingPeriod || "",
      retail: o.retail || 0, discountPct: o.discountPct ?? null, invoiceNumber: o.invoiceNumber || "", note: o.note || "", auto: !!o.auto,
    })).sort((a, b) => b.at - a.at);
    const invoices = invSnap.docs.map((d) => ({ id: d.id, ...d.data() })).map((x) => ({
      id: x.id, number: x.number, amount: x.paidAmount ?? x.amount, status: x.status, createdAt: toMs(x.createdAt), paidAt: toMs(x.paidAt) || null,
      receiptUrl: x.receiptUrl || "",
    })).sort((a, b) => b.createdAt - a.createdAt);
    const t = now();
    const monthStart = (() => { const d = new Date(t + 3 * 3600 * 1000); return Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1) - 3 * 3600 * 1000; })();
    const spentMonth = round2(ops.filter((o) => o.at >= monthStart && (o.type === "charge" || o.type === "refund")).reduce((s, o) => s - o.amount, 0));
    const soon = targets.filter((x) => x.paidUntil && x.paidUntil - t < 7 * DAY_MS);
    // Сколько понадобится на автопродления в ближайшие 30 дней (по прошлой цене периода).
    let need30 = 0;
    for (const x of targets) {
      if (!x.autoRenew.on || !x.paidUntil || x.paidUntil - t > 30 * DAY_MS) continue;
      try {
        need30 += (await quote(dealer, { kind: x.kind, id: x.id, planId: x.autoRenew.planId, billingPeriod: x.autoRenew.billingPeriod })).price;
      } catch (_) { /* тариф больше не продаётся — дилер увидит при продлении */ }
    }
    return {
      dealer: {
        name: dealer.name || "", title: dealerTitle(dealer), discountPct: Number(dealer.discountPct ?? DEFAULT_DISCOUNT),
        balance: round2(dealer.dealerBalance || 0), legal: dealer.dealerLegal || null, contractNumber: contractNumber(dealer),
        termsAcceptedAt: toMs(dealer.dealerTermsAcceptedAt) || null, termsEdition: DEALER_TERMS_EDITION, status: dealer.status,
        // Принял прежнюю редакцию — кабинет попросит подтвердить новую (работу не останавливаем).
        termsOutdated: !!dealer.dealerTermsAcceptedAt && (dealer.dealerTermsEdition !== DEALER_TERMS_EDITION
          // Сменился способ расчётов — в договоре другие пункты, их тоже подтверждают.
          || (!!dealer.dealerTermsMode && dealer.dealerTermsMode !== modeOf(dealer))),
        next: dealer.dealerNext && dealer.dealerNext.values ? { values: dealer.dealerNext.values, from: toMs(dealer.dealerNext.from), text: termsText(dealer.dealerNext.values) } : null,
        payoutAskedAt: toMs(dealer.dealerPayoutAskAt) || null,
        legalGaps: legalGaps(dealer.dealerLegal),
        clientContact: dealerContactOf(dealer),
        mode: modeOf(dealer), firstPct: pctOf(dealer, true), renewPct: pctOf(dealer, false),
      },
      commissions: await commissionsOf(dealer.id),
      targets, ops: ops.slice(0, 300), invoices: invoices.slice(0, 100), plans, refunds: refunds.slice(0, 50), staff: await staffOf(dealer.id),
      summary: {
        clients: targets.length, active: targets.filter((x) => x.status === "active").length, trial: targets.filter((x) => x.status === "trial").length,
        expired: targets.filter((x) => x.status === "expired").length, soon: soon.length, spentMonth, need30: round2(need30),
        shortfall: round2(Math.max(0, need30 - (dealer.dealerBalance || 0))), minTopup: MIN_TOPUP,
      },
    };
  }

  // ------------------------------------------------------------ обработчик кабинета

  const handle = wrap(async (req, res) => {
    const { decoded, dealer } = await requireDealer(req);
    const body = await parseJsonBody(req);
    const action = String(body.action || "dashboard");
    const active = () => { if (dealer.status !== "active") throw err(403, "Дилерская программа для вас приостановлена — обратитесь к администратору"); };
    const termsOk = () => { if (!dealer.dealerTermsAcceptedAt) throw err(412, "Сначала примите условия дилерской программы"); };
    if (action === "dashboard") return sendJson(res, 200, await dashboard(dealer));
    // Инструкция для дилеров — только дилерам (в общей инструкции и на сайте её нет).
    if (action === "guide") return sendJson(res, 200, { guide: require("./dealer-guide").DEALER_GUIDE });
    if (action === "acceptTerms") {
      if (body.accept !== true) throw err(400, "Отметьте, что принимаете условия");
      // Договор без стороны не заключить: сначала реквизиты, потом акцепт.
      const gaps = legalGaps(dealer.dealerLegal);
      if (gaps.length) throw err(412, `Сначала заполните реквизиты: ${gaps.join(", ")}`);
      // Доказательство акцепта (простая электронная подпись): кто, когда, откуда.
      const ip = String((req.headers && (req.headers["x-real-ip"] || req.headers["x-forwarded-for"])) || "").split(",")[0].trim().slice(0, 45);
      const patch = {
        // Дата договора — первая; новую редакцию дилер подтверждает позже.
        dealerContractAt: dealer.dealerContractAt || dealer.dealerTermsAcceptedAt || ts(now()),
        dealerTermsAcceptedAt: ts(now()), dealerTermsEdition: DEALER_TERMS_EDITION, dealerTermsMode: modeOf(dealer),
        dealerTermsIp: ip, dealerTermsEmail: String(decoded.email || dealer.email || "").slice(0, 120),
        dealerTermsUa: String((req.headers && req.headers["user-agent"]) || "").slice(0, 200),
      };
      const platform = (await platformLegal().catch(() => ({}))) || {};
      const text = JSON.stringify(docs.contractBlocks({ platform, dealer: { ...dealer, ...patch, dealerTermsAcceptedAtMs: now(), dealerContractAtMs: toMs(patch.dealerContractAt) }, number: contractNumber(dealer), now: new Date(now()) }));
      const batch = store().batch();
      batch.set(partnersCol().doc(dealer.id), patch, { merge: true });
      batch.set(acceptancesCol().doc(), {
        partnerId: dealer.id, at: ts(now()), edition: DEALER_TERMS_EDITION, mode: modeOf(dealer), ip, email: patch.dealerTermsEmail, ua: patch.dealerTermsUa, legal: dealer.dealerLegal,
        discountPct: Number(dealer.discountPct ?? DEFAULT_DISCOUNT), firstPct: pctOf(dealer, true), renewPct: pctOf(dealer, false),
        text, sha256: require("crypto").createHash("sha256").update(text).digest("hex"),
      });
      await batch.commit();
      return sendJson(res, 200, { ok: true });
    }
    if (action === "legal") {
      const legal = cleanLegal(body.legal || {});
      // Другой ИНН — другая сторона договора: чужие деньги ей не переходят,
      // и договор она принимает сама.
      const other = !!dealer.dealerTermsAcceptedAt && !!(dealer.dealerLegal || {}).inn && dealer.dealerLegal.inn !== legal.inn;
      if (other) {
        const open = (await refundsCol().where("partnerId", "==", dealer.id).where("status", "==", "requested").get()).size;
        const owed = (await commissionsCol().where("partnerId", "==", dealer.id).where("status", "==", "accrued").get()).size;
        if (round2(dealer.dealerBalance || 0) > 0 || open || owed) throw err(409, "Новый ИНН — это другая сторона договора. Сначала закройте расчёты по прежнему: верните остаток баланса и получите начисленное вознаграждение. Если в ИНН была опечатка — напишите в поддержку");
      }
      await partnersCol().doc(dealer.id).set({ dealerLegal: legal, dealerLegalAt: ts(now()), ...(other ? { dealerTermsAcceptedAt: null, dealerContractAt: null } : {}) }, { merge: true });
      // Новое название — заведениям в «Оплате».
      const title = dealerTitle({ ...dealer, dealerLegal: legal });
      if (title !== dealerTitle(dealer)) {
        for (const x of await targetsOf(dealer.id)) {
          await db().collection(x.kind === "chain" ? "chains" : "tenants").doc(x.id).set({ dealerName: title }, { merge: true }).catch(() => {});
        }
      }
      return sendJson(res, 200, { ok: true, legal });
    }
    if (action === "staffAdd") {
      termsOk(); active();
      const name = cleanStaffName(body.name);
      if (!name) throw err(400, "Укажите имя сотрудника");
      const list = await staffOf(dealer.id);
      if (list.filter((x) => x.status !== "removed").length >= STAFF_MAX) throw err(429, `Не больше ${STAFF_MAX} сотрудников`);
      const ref = staffCol().doc();
      const code = await newStaffCode();
      const pct = cleanPercent(body.percent ?? 0);
      await ref.set({ partnerId: dealer.id, name, code, percent: pct, renewPercent: body.renewPercent === undefined ? pct : cleanPercent(body.renewPercent), status: "active", createdAt: ts(now()) });
      return sendJson(res, 200, { ok: true, id: ref.id, code });
    }
    if (action === "staffUpdate") {
      const ref = staffCol().doc(String(body.id || "x"));
      const x = (await ref.get()).data();
      if (!x || x.partnerId !== dealer.id) throw err(404, "Сотрудник не найден");
      const upd = {};
      if (body.name !== undefined) { upd.name = cleanStaffName(body.name); if (!upd.name) throw err(400, "Укажите имя сотрудника"); }
      if (body.percent !== undefined) upd.percent = cleanPercent(body.percent);
      if (body.renewPercent !== undefined) upd.renewPercent = cleanPercent(body.renewPercent);
      // Выключенная ссылка новых заведений не приводит; уже приведённые остаются в отчёте.
      if (body.status !== undefined) upd.status = body.status === "active" ? "active" : "off";
      await ref.set({ ...upd, updatedAt: ts(now()) }, { merge: true });
      return sendJson(res, 200, { ok: true });
    }
    if (action === "staffReport") return sendJson(res, 200, await staffReport(dealer, body.month));
    if (action === "clientContacts") {
      // Дилер сам решает, какие контакты увидят владельцы его заведений.
      let c;
      try { c = cleanClientContact(body); } catch (e) { throw err(e.status || 400, e.message); }
      const val = c.phone || c.email ? { ...c, at: ts(now()) } : null;
      await partnersCol().doc(dealer.id).set({ dealerClientContact: val }, { merge: true });
      const show = val ? { phone: c.phone, email: c.email } : null;
      for (const x of await targetsOf(dealer.id)) {
        await db().collection(x.kind === "chain" ? "chains" : "tenants").doc(x.id).set({ dealerContact: show }, { merge: true }).catch(() => {});
      }
      return sendJson(res, 200, { ok: true, contact: show });
    }
    if (action === "quote") return sendJson(res, 200, await quote(dealer, body));
    if (action === "renew") {
      active(); termsOk();
      const go = () => renew(dealer, { kind: body.kind, id: body.id, planId: body.planId, billingPeriod: body.billingPeriod, by: decoded.uid, expect: Number.isFinite(body.expect) ? body.expect : null });
      // Ответ не дошёл и нажали «Продлить» ещё раз в том же окне — второй раз не списываем.
      const opId = /^[A-Za-z0-9]{8,40}$/.test(String(body.opId || "")) ? body.opId : "";
      return sendJson(res, 200, opId ? await once(fingerprint(dealer.id, opId, body.kind, body.id, body.planId, body.billingPeriod), go) : await go());
    }
    if (action === "autoRenew") {
      const { ref } = await targetOf(dealer.id, body.kind, body.id);
      const on = body.on === true;
      const upd = { on, by: decoded.uid, at: ts(now()) };
      if (on) {
        if (!PERIODS.includes(body.billingPeriod)) throw err(400, "Период — 1, 6 или 12 месяцев");
        await quote(dealer, { kind: body.kind, id: body.id, planId: body.planId, billingPeriod: body.billingPeriod });
        Object.assign(upd, { planId: body.planId, billingPeriod: body.billingPeriod });
      }
      await ref.set({ dealerAutoRenew: upd }, { merge: true });
      return sendJson(res, 200, { ok: true });
    }
    if (action === "topup") {
      active(); termsOk();
      return sendJson(res, 200, await createInvoice(dealer, Number(body.amount)));
    }
    // Согласен на новые условия раньше, чем через 30 дней.
    if (action === "acceptNext") {
      if (!(await applyNext(dealer))) throw err(409, "Изменений условий нет");
      return sendJson(res, 200, { ok: true });
    }
    if (action === "payoutRequest") {
      termsOk();
      const plan = await payoutPlan(dealer);
      if (plan.stop) throw err(412, "Сначала заполните реквизиты: на этот расчётный счёт придёт выплата");
      if (!(plan.total > 0)) throw err(409, "К выплате пока ничего нет");
      if (dealer.dealerPayoutAskAt) throw err(409, "Запрос уже отправлен — ждём перевод");
      await partnersCol().doc(dealer.id).set({ dealerPayoutAskAt: ts(now()) }, { merge: true });
      notifyAdmins(`💸 Дилер ${clip(dealerTitle(dealer), 80)} просит выплатить вознаграждение ${fmtRub(plan.total)}. Реквизиты и назначение платежа — в панели: «Дилеры» → «Выплаты дилерам».`);
      return sendJson(res, 200, { ok: true, amount: plan.total });
    }
    if (action === "refundRequest") {
      termsOk();
      if (!dealer.dealerLegal || !dealer.dealerLegal.account) throw err(412, "Укажите расчётный счёт во вкладке «Реквизиты» — на него вернём деньги");
      const open = (await refundsCol().where("partnerId", "==", dealer.id).where("status", "==", "requested").get()).size;
      if (open) throw err(409, "Заявление на возврат уже подано — дождитесь перевода или отзовите его");
      const bal = round2(dealer.dealerBalance || 0);
      const amount = body.amount === undefined || body.amount === null || body.amount === "" ? bal : round2(Number(body.amount));
      if (!(amount > 0)) throw err(400, "На балансе нечего возвращать");
      if (amount > bal + 0.001) throw err(400, `На балансе ${fmtRub(bal)} — больше вернуть нельзя`);
      const ref = refundsCol().doc();
      // Сумму сразу снимаем с баланса: на продления она уже не пойдёт.
      const r = await move(dealer.id, -amount, { id: `withdraw_${ref.id}`, type: "withdraw", refundId: ref.id, note: "заявление на возврат аванса" });
      await ref.set({ partnerId: dealer.id, amount, status: "requested", requestedAt: ts(now()), legal: dealer.dealerLegal, opId: r.id });
      notifyAdmins(`↩️ Дилер ${clip(dealerTitle(dealer), 80)} просит вернуть ${fmtRub(amount)} с баланса. Переведите на его расчётный счёт в течение 10 рабочих дней и отметьте в панели: «Дилеры» → «Возвраты дилерам».`);
      return sendJson(res, 200, { ok: true, id: ref.id, balance: r.balance });
    }
    if (action === "refundCancel") {
      const ref = refundsCol().doc(String(body.id || "x"));
      const x = (await ref.get()).data();
      if (!x || x.partnerId !== dealer.id) throw err(404, "Заявление не найдено");
      await closeRefund(ref, "Это заявление уже не отозвать", { status: "cancelled", cancelledAt: ts(now()), cancelledBy: "dealer" });
      const r = await move(dealer.id, x.amount, { id: `withdrawBack_${ref.id}`, type: "withdrawCancel", refundId: ref.id, note: "заявление на возврат отозвано" });
      return sendJson(res, 200, { ok: true, balance: r.balance });
    }
    if (action === "cancelInvoice") {
      await cancelInvoice(String(body.id || "x"), "dealer", dealer.id);
      return sendJson(res, 200, { ok: true });
    }
    throw err(400, "Неизвестное действие");
  });

  // ------------------------------------------------------------ документы (Word)

  function sendFile(res, file, name, type = DOCX) {
    res.writeHead(200, {
      "Content-Type": type,
      "Content-Disposition": `attachment; filename="file"; filename*=UTF-8''${encodeURIComponent(name)}`,
      "Content-Length": file.length,
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Expose-Headers": "Content-Disposition",
    });
    res.end(file);
  }

  async function docFor(dealer, body) {
    const platform = (await platformLegal().catch(() => ({}))) || {};
    const number = contractNumber(dealer);
    if (body.doc === "contract") {
      return { file: docs.buildDealerContract({ platform, dealer: { ...dealer, dealerTermsAcceptedAtMs: toMs(dealer.dealerTermsAcceptedAt) || 0, dealerContractAtMs: toMs(dealer.dealerContractAt) || 0 }, number, now: new Date(now()) }), name: `Договор_${number}.docx` };
    }
    if (body.doc === "invoice") {
      const inv = (await invoicesCol().doc(String(body.id || "x")).get()).data();
      if (!inv || inv.partnerId !== dealer.id) throw err(404, "Счёт не найден");
      return { file: docs.buildDealerInvoice({ platform, dealer, invoice: { ...inv, createdAt: toMs(inv.createdAt) }, contractNumber: number }), name: `Счёт_${inv.number}.docx` };
    }
    if (body.doc === "act") {
      const m = String(body.month || "").match(/^(\d{4})-(\d{2})$/);
      if (!m || Number(m[2]) < 1 || Number(m[2]) > 12) throw err(400, "Месяц — в виде 2026-12");
      const year = Number(m[1]);
      const month = Number(m[2]);
      const ops = (await opsCol().where("partnerId", "==", dealer.id).get()).docs.map((d) => d.data())
        .filter((o) => o.type === "charge" || o.type === "refund")
        .filter((o) => { const d = new Date(toMs(o.at) + 3 * 3600 * 1000); return d.getUTCFullYear() === year && d.getUTCMonth() + 1 === month; })
        .sort((a, b) => toMs(a.at) - toMs(b.at));
      const rows = ops.map((o) => ({
        venueName: (o.target && o.target.name) || "Заведение", planName: o.planName || "", billingPeriod: o.billingPeriod || "",
        at: toMs(o.at), retail: o.retail || 0, amount: Math.abs(o.amount), refund: o.type === "refund",
      }));
      return { file: docs.buildDealerAct({ platform, dealer, number, year, month, rows, now: now() }), name: `Акт_${number}-${m[2]}.docx` };
    }
    // Акт об услугах: по выплате или, до неё, по начисленному.
    if (body.doc === "commissionAct") {
      let a;
      if (body.payoutId) {
        const x = (await payoutsCol().doc(String(body.payoutId)).get()).data();
        if (!x || x.partnerId !== dealer.id) throw err(404, "Выплата не найдена");
        a = { legal: x.legal, contractAt: toMs(x.contractAt), contractNumber: x.contractNumber, actNumber: x.actNumber, at: toMs(x.paidAt), paid: true, rows: x.items.map((r) => ({ ...r, at: toMs(r.at) })) };
      } else {
        const p = await payoutPlan(dealer);
        if (!(p.total > 0)) throw err(409, "К выплате пока ничего нет");
        a = { ...p, at: now(), rows: p.items.map(rowOfCommission) };
      }
      return { file: docs.buildDealerCommissionAct({ platform, dealer, ...a }), name: `Акт_${a.actNumber}.docx` };
    }
    if (body.doc === "clientContract") {
      return { file: docs.buildClientContract({ dealer, contractNumber: number, contractAt: contractAtOf(dealer), now: now() }), name: "Договор_с_заведением_шаблон.docx" };
    }
    if (body.doc === "staff") {
      const rep = await staffReport(dealer, body.month);
      return { file: staffCsv(rep), name: `Сотрудники_${rep.month}.csv`, type: "text/csv; charset=utf-8" };
    }
    if (body.doc === "reconcile") {
      const { from, to } = periodOf(body);
      const all = (await opsCol().where("partnerId", "==", dealer.id).get()).docs.map((d) => d.data()).sort((a, b) => toMs(a.at) - toMs(b.at));
      const opening = round2(all.filter((o) => toMs(o.at) < from).reduce((x, o) => x + (Number(o.amount) || 0), 0));
      const rows = all.filter((o) => toMs(o.at) >= from && toMs(o.at) <= to).map((o) => ({ at: toMs(o.at), amount: round2(o.amount), text: opText(o) }));
      return { file: docs.buildDealerReconcile({ platform, dealer, number, from, to, opening, rows }), name: `Акт_сверки_${number}.docx` };
    }
    throw err(400, "Неизвестный документ");
  }

  /** Период «с … по …» (ГГГГ-ММ-ДД, по Москве), не больше 3 лет. */
  function periodOf(body) {
    const re = /^(\d{4})-(\d{2})-(\d{2})$/;
    if (!re.test(String(body.from || "")) || !re.test(String(body.to || ""))) throw err(400, "Период — даты в виде 2026-12-01");
    const from = Date.parse(`${body.from}T00:00:00+03:00`);
    const to = Date.parse(`${body.to}T23:59:59+03:00`);
    if (!Number.isFinite(from) || !Number.isFinite(to) || to < from || to - from > 3 * 366 * DAY_MS) throw err(400, "Проверьте период");
    return { from, to };
  }

  /** Строка операции для документов и реестров. */
  function opText(o) {
    const name = (o.target && o.target.name) || "заведение";
    if (o.type === "topup") return `Пополнение по счёту ${o.invoiceNumber || ""}`.trim();
    if (o.type === "charge") return `Продление: ${name} — ${o.planName || ""}, ${({ monthly: "1 мес.", semiannual: "6 мес.", yearly: "12 мес." })[o.billingPeriod] || ""}`;
    if (o.type === "refund") return `Возврат на баланс: ${name}`;
    if (o.type === "adjust") return `Корректировка: ${o.note || ""}`;
    if (o.type === "withdraw") return "Возврат неиспользованного аванса Дилеру";
    if (o.type === "withdrawCancel") return `Отмена возврата аванса${o.note ? ` (${o.note})` : ""}`;
    return o.note || o.type || "Операция";
  }

  /**
   * Бухгалтерия дилерской программы за год (панель платформы).
   * Доход для «Мой налог» — деньги, пришедшие на расчётный счёт (оплаченные
   * счета, по дате поступления); продления с баланса — зачёт аванса, не доход.
   */
  async function books(year) {
    const start = Date.parse(`${year}-01-01T00:00:00+03:00`);
    const end = Date.parse(`${year + 1}-01-01T00:00:00+03:00`);
    const [dealersSnap, paidSnap, opsSnap] = await Promise.all([
      partnersCol().where("kind", "==", "dealer").get(),
      invoicesCol().where("status", "==", "paid").get(),
      opsCol().get(),
    ]);
    const names = new Map(dealersSnap.docs.map((d) => [d.id, d.data()]));
    const paidOf = (x) => x.paidAmount ?? x.amount;
    const mOf = (ms) => new Date(ms + 3 * 3600 * 1000).getUTCMonth();
    const months = Array.from({ length: 12 }, (_, i) => ({ month: i + 1, received: 0, charged: 0, refunded: 0 }));
    const invoices = paidSnap.docs.map((d) => ({ id: d.id, ...d.data() })).filter((x) => toMs(x.paidAt) >= start && toMs(x.paidAt) < end)
      .sort((a, b) => toMs(a.paidAt) - toMs(b.paidAt))
      .map((x) => {
        months[mOf(toMs(x.paidAt))].received = round2(months[mOf(toMs(x.paidAt))].received + paidOf(x));
        const d = names.get(x.partnerId) || {};
        return { id: x.id, number: x.number, amount: paidOf(x), paidAt: toMs(x.paidAt), dealerId: x.partnerId, dealer: dealerTitle(d), inn: ((x.payer || d.dealerLegal) || {}).inn || "", receiptUrl: x.receiptUrl || "" };
      });
    const perDealer = new Map();
    for (const d of opsSnap.docs) {
      const o = d.data();
      const at = toMs(o.at);
      const row = perDealer.get(o.partnerId) || { opening: 0, received: 0, charged: 0, refunded: 0, adjusted: 0, withdrawn: 0 };
      if (at < start) row.opening = round2(row.opening + (Number(o.amount) || 0));
      else if (at < end) {
        const m = months[mOf(at)];
        if (o.type === "topup") row.received = round2(row.received + o.amount);
        else if (o.type === "charge") { row.charged = round2(row.charged - o.amount); m.charged = round2(m.charged - o.amount); }
        else if (o.type === "refund") { row.refunded = round2(row.refunded + o.amount); m.refunded = round2(m.refunded + o.amount); }
        else if (o.type === "withdraw" || o.type === "withdrawCancel") { row.withdrawn = round2(row.withdrawn - o.amount); m.returned = round2((m.returned || 0) - o.amount); }
        else row.adjusted = round2(row.adjusted + (Number(o.amount) || 0));
      }
      perDealer.set(o.partnerId, row);
    }
    const dealers = [...perDealer.entries()].filter(([id]) => names.has(id)).map(([id, r]) => ({
      id, title: dealerTitle(names.get(id)), inn: (names.get(id).dealerLegal || {}).inn || "", ...r,
      closing: round2(r.opening + r.received - r.charged + r.refunded + r.adjusted - r.withdrawn),
    })).sort((a, b) => b.received - a.received);
    const received = round2(invoices.reduce((x, i) => x + i.amount, 0));
    // Возвращено дилерам — уменьшает доход: чек на эту сумму в «Мой налог» нужно аннулировать.
    const returned = round2(months.reduce((x, m) => x + (m.returned || 0), 0));
    const charged = round2(months.reduce((x, m) => x + m.charged - m.refunded, 0));
    return {
      year, months, invoices, dealers, received, charged, returned, income: round2(received - returned),
      advanceLeft: round2(dealers.reduce((x, d) => x + d.closing, 0)),
      noReceipt: invoices.filter((i) => !i.receiptUrl).length,
      npdLimit: NPD_LIMIT,
    };
  }

  /** Реестр поступлений за год — CSV для «Мой налог» и бухгалтера. */
  function booksCsv(b) {
    const q = (v) => `"${String(v ?? "").replace(/"/g, '""')}"`;
    const num = (n) => (Math.round((Number(n) || 0) * 100) / 100).toFixed(2).replace(".", ",");
    const day = (ms) => new Date(ms).toLocaleDateString("ru-RU", { timeZone: "Europe/Moscow" });
    const lines = [["Дата поступления", "Счёт", "Дилер", "ИНН покупателя", "Сумма, ₽", "Назначение", "Чек «Мой налог»"].map(q).join(";")];
    for (const i of b.invoices) {
      lines.push([day(i.paidAt), i.number, i.dealer, i.inn, num(i.amount), "Аванс лицензионного вознаграждения за право использования программы ZalPOS", i.receiptUrl || "НЕТ ЧЕКА — сформируйте в «Мой налог»"].map(q).join(";"));
    }
    lines.push("", [q("Итого поступило за год"), "", "", "", q(num(b.received))].join(";"));
    lines.push([q("Зачтено в продления за год"), "", "", "", q(num(b.charged))].join(";"));
    lines.push([q("Неиспользованный аванс дилеров на конец года"), "", "", "", q(num(b.advanceLeft))].join(";"));
    return Buffer.from(`\uFEFF${lines.join("\r\n")}\r\n`, "utf8");
  }

  const handleDoc = wrap(async (req, res) => {
    const { dealer } = await requireDealer(req);
    const { file, name, type } = await docFor(dealer, await parseJsonBody(req));
    sendFile(res, file, name, type);
  });

  // ------------------------------------------------------------ панель платформы

  const handleAdmin = wrap(async (req, res) => {
    const decoded = await verifyAuth(req);
    await requireSuperAdmin(decoded);
    const body = await parseJsonBody(req);
    const action = String(body.action || "list");
    const dealerDoc = async (id) => {
      if (!/^[\w-]{1,64}$/.test(String(id || ""))) throw err(400, "Не указан дилер");
      const d = (await partnersCol().doc(id).get()).data();
      if (!d || d.kind !== "dealer") throw err(404, "Дилер не найден");
      return { id, ...d };
    };
    if (action === "books") {
      const y = Math.floor(Number(body.year) || new Date(now() + 3 * 3600 * 1000).getUTCFullYear());
      if (y < 2024 || y > 2100) throw err(400, "Год — например 2026");
      return sendJson(res, 200, await books(y));
    }
    if (action === "list") {
      const [dealersSnap, invSnap, paidSnap, refSnap] = await Promise.all([
        partnersCol().where("kind", "==", "dealer").get(),
        invoicesCol().where("status", "==", "issued").get(),
        invoicesCol().where("status", "==", "paid").get(),
        refundsCol().where("status", "==", "requested").get(),
      ]);
      // Оплаченные без чека из «Мой налог» (за 60 дней) — напоминание сделать чек.
      const noReceipt = paidSnap.docs.filter((d) => !d.data().receiptUrl && toMs(d.data().paidAt) > now() - 60 * DAY_MS);
      const names = new Map(dealersSnap.docs.map((d) => [d.id, dealerTitle(d.data())]));
      const owed = new Set((await commissionsCol().where("status", "==", "accrued").get()).docs.map((d) => d.data().partnerId));
      const payouts = [];
      for (const d of dealersSnap.docs) {
        if (!owed.has(d.id)) continue;
        const { items, legal, ...p } = await payoutPlan({ id: d.id, ...d.data() });
        if (p.total > 0 || items.some((x) => !x.reversalOf)) payouts.push({ ...p, items: items.map((x) => ({ id: x.id, back: !!x.reversalOf, refunded: !!x.refundedAt, planName: x.planName || "", ...rowOfCommission(x) })) });
      }
      return sendJson(res, 200, {
        payouts,
        dealers: dealersSnap.docs.map((d) => ({
          id: d.id, title: dealerTitle(d.data()), balance: round2(d.data().dealerBalance || 0), discountPct: Number(d.data().discountPct ?? DEFAULT_DISCOUNT),
          inn: (d.data().dealerLegal || {}).inn || "", termsAcceptedAt: toMs(d.data().dealerTermsAcceptedAt) || null,
          mode: modeOf(d.data()), firstPct: pctOf(d.data(), true), renewPct: pctOf(d.data(), false), earned: round2(d.data().dealerEarned || 0),
        })),
        invoices: [...invSnap.docs, ...noReceipt].map((d) => ({ id: d.id, ...d.data() })).map((x) => ({
          id: x.id, number: x.number, amount: x.paidAmount ?? x.amount, createdAt: toMs(x.createdAt), dealerId: x.partnerId, dealer: names.get(x.partnerId) || "",
          inn: (x.payer || {}).inn || "", status: x.status, paidAt: toMs(x.paidAt) || null,
        })).sort((a, b) => a.createdAt - b.createdAt),
        // Заявления дилеров на возврат аванса: куда переводить и с каким назначением.
        refunds: refSnap.docs.map((d) => ({ id: d.id, ...d.data() })).map((x) => {
          const l = x.legal || {};
          return {
            id: x.id, dealerId: x.partnerId, dealer: names.get(x.partnerId) || "", amount: x.amount, requestedAt: toMs(x.requestedAt),
            payTo: { name: l.name || "", inn: l.inn || "", kpp: l.kpp || "", account: l.account || "", bank: l.bank || "", bik: l.bik || "", corrAccount: l.corrAccount || "" },
            purpose: `Возврат неиспользованного аванса по договору № ${contractNumber({ id: x.partnerId, code: (dealersSnap.docs.find((d) => d.id === x.partnerId) || { data: () => ({}) }).data().code })}. Без НДС`,
            dueBy: toMs(x.requestedAt) + 14 * DAY_MS,
          };
        }).sort((a, b) => a.requestedAt - b.requestedAt),
      });
    }
    if (action === "dealer") {
      const d = await dealerDoc(body.id);
      return sendJson(res, 200, await dashboard(d));
    }
    if (action === "refundPaid" || action === "refundReject") {
      const ref = refundsCol().doc(String(body.id || "x"));
      const x = (await ref.get()).data();
      if (!x) throw err(404, "Заявление не найдено");
      if (action === "refundPaid") {
        await closeRefund(ref, "Заявление уже обработано", { status: "paid", paidAt: ts(now()), paidBy: decoded.uid });
        notify(x.partnerId, `↩️ Возврат аванса ${fmtRub(x.amount)} отправлен на ваш расчётный счёт. Он есть в акте сверки.`).catch(() => {});
        return sendJson(res, 200, { ok: true });
      }
      const note = clip(body.note, 200);
      if (!note) throw err(400, "Напишите причину — дилер её увидит");
      await closeRefund(ref, "Заявление уже обработано", { status: "rejected", rejectedAt: ts(now()), rejectedBy: decoded.uid, note });
      await move(x.partnerId, x.amount, { id: `withdrawBack_${ref.id}`, type: "withdrawCancel", refundId: ref.id, note: `возврат отклонён: ${note}` });
      notify(x.partnerId, `Заявление на возврат ${fmtRub(x.amount)} отклонено: ${note}. Деньги снова на балансе.`).catch(() => {});
      return sendJson(res, 200, { ok: true });
    }
    // Вознаграждение (режим «клиент платит сам») переведено дилеру.
    if (action === "commissionRefund") return sendJson(res, 200, { ok: true, ...(await reverseCommission(String(body.commissionId || "x"), decoded.uid)) });
    if (action === "commissionsPaid") {
      const d = await dealerDoc(body.id);
      const out = await withLock(d.id, async () => {
        const plan = await payoutPlan(d);
        const { items, total } = plan;
        if (!(total > 0)) throw err(409, "Начислений к выплате нет");
        if (plan.stop) throw err(412, `Платить пока нельзя — ${plan.stop}. Попросите дилера закончить это в его кабинете`);
        // Пока переводили, оплатил ещё один клиент: сумма в панели уже другая —
        // непереведённое «выплаченным» не станет.
        if (body.sum !== undefined && Math.abs(round2(body.sum) - total) > 0.005) {
          await partnersCol().doc(d.id).set({ dealerEarned: total }, { merge: true });
          throw err(409, `Сейчас к выплате ${fmtRub(total)}, а на экране было ${fmtRub(round2(body.sum))}. Обновите страницу, доплатите разницу и отметьте снова`);
        }
        // Выплата с составом и реквизитами на день перевода: акт потом не меняется.
        const ref = payoutsCol().doc();
        const batch = store().batch();
        batch.set(ref, {
          partnerId: d.id, seq: plan.seq, actNumber: plan.actNumber, contractNumber: plan.contractNumber, contractAt: plan.contractAt ? ts(plan.contractAt) : null,
          amount: total, legal: plan.legal, items: items.map((x) => { const r = rowOfCommission(x); return { ...r, at: ts(r.at) }; }), purpose: plan.purpose, paidAt: ts(now()), paidBy: decoded.uid,
        });
        for (const x of items) batch.set(commissionsCol().doc(x.id), { status: "paid", payoutId: ref.id, paidOutAt: ts(now()), paidOutBy: decoded.uid }, { merge: true });
        batch.set(partnersCol().doc(d.id), { dealerEarned: 0, dealerPayoutAskAt: null }, { merge: true });
        await batch.commit();
        return total;
      });
      notify(d.id, `✅ Вознаграждение ${fmtRub(out)} переведено на ваш расчётный счёт. Акт — в кабинете: «Документы».`).catch(() => {});
      return sendJson(res, 200, { ok: true, paid: out });
    }
    if (action === "invoicePaid") {
      const r = await markInvoicePaid(String(body.invoiceId || "x"), decoded.uid, { amount: body.amount, date: body.date });
      return sendJson(res, 200, { ok: true, ...r });
    }
    if (action === "invoiceReceipt") {
      const url = clip(body.url, 300);
      if (!/^https:\/\/lknpd\.nalog\.ru\//.test(url)) throw err(400, "Ссылка на чек — из «Мой налог» (lknpd.nalog.ru)");
      const ref = invoicesCol().doc(String(body.invoiceId || "x"));
      const inv = (await ref.get()).data();
      if (!inv || inv.status !== "paid") throw err(409, "Чек — к оплаченному счёту");
      await ref.set({ receiptUrl: url, receiptAt: ts(now()) }, { merge: true });
      notify(inv.partnerId, `🧾 Чек по счёту ${inv.number}: ${url}`).catch(() => {});
      return sendJson(res, 200, { ok: true });
    }
    if (action === "invoiceCancel") {
      await cancelInvoice(String(body.invoiceId || "x"), decoded.uid);
      return sendJson(res, 200, { ok: true });
    }
    // Сколько заплатил дилер за каждое продление — для выручки платформы: владельцу
    // заведения эта сумма не видна (в его истории платежей её нет).
    if (action === "amounts") {
      return sendJson(res, 200, { amounts: await chargeAmounts() });
    }
    if (action === "adjust") {
      const d = await dealerDoc(body.id);
      const amount = round2(Number(body.amount));
      const note = clip(body.note, 200);
      if (!Number.isFinite(amount) || amount === 0 || Math.abs(amount) > MAX_TOPUP) throw err(400, "Сумма — не ноль и не больше 5 млн ₽");
      if (note.length < 3) throw err(400, "Напишите, за что изменение баланса");
      const r = await move(d.id, amount, { type: "adjust", note, by: decoded.uid });
      notify(d.id, `💼 Баланс изменён администратором: ${amount > 0 ? "+" : ""}${fmtRub(amount)} — ${note}. Баланс: ${fmtRub(r.balance)}.`).catch(() => {});
      return sendJson(res, 200, { ok: true, balance: r.balance });
    }
    if (action === "detach" || action === "attach") {
      const kind = body.kind === "chain" ? "chain" : "tenant";
      if (!/^[\w-]{1,64}$/.test(String(body.targetId || ""))) throw err(400, "Не указано заведение");
      const ref = db().collection(kind === "chain" ? "chains" : "tenants").doc(body.targetId);
      const doc = (await ref.get()).data();
      if (!doc) throw err(404, "Заведение не найдено");
      if (action === "detach") {
        await release(kind, body.targetId);
        return sendJson(res, 200, { ok: true });
      }
      const d = await dealerDoc(body.id);
      if (kind === "tenant" && doc.chainId) throw err(412, "Точка сети — привяжите всю сеть");
      if (doc.dealerId === d.id) return sendJson(res, 200, { ok: true });
      // Автопродление и сотрудник прежнего дилера новому не переходят, способ оплаты — его.
      await ref.set({
        dealerId: d.id, dealerName: dealerTitle(d), dealerContact: dealerContactOf(d), dealerAt: ts(now()), dealerDirect: modeOf(d) === "direct",
        dealerAutoRenew: admin.firestore.FieldValue.delete(), dealerStaffId: admin.firestore.FieldValue.delete(),
      }, { merge: true });
      if (doc.dealerId) notify(doc.dealerId, `↪️ «${doc.name || "заведение"}» передано другому дилеру и больше не числится за вами. Оплаченный срок сохранён.`).catch(() => {});
      notify(d.id, `🏪 К вам привязано заведение «${doc.name || "заведение"}».`).catch(() => {});
      return sendJson(res, 200, { ok: true });
    }
    throw err(400, "Неизвестное действие");
  });

  const handleAdminDoc = wrap(async (req, res) => {
    await requireSuperAdmin(await verifyAuth(req));
    const body = await parseJsonBody(req);
    if (body.doc === "books") {
      const y = Math.floor(Number(body.year) || 0);
      if (y < 2024 || y > 2100) throw err(400, "Год — например 2026");
      return sendFile(res, booksCsv(await books(y)), `Реестр_поступлений_дилеров_${y}.csv`, "text/csv; charset=utf-8");
    }
    const id = String(body.id || "");
    const d = /^[\w-]{1,64}$/.test(id) ? (await partnersCol().doc(id).get()).data() : null;
    if (!d || d.kind !== "dealer") throw err(404, "Дилер не найден");
    if (body.doc === "invoice" && body.invoiceId) body.id = body.invoiceId;
    const { file, name } = await docFor({ id, ...d }, body);
    sendFile(res, file, name);
  });

  // ------------------------------------------------------------ фон: автопродление и напоминания

  /** Раз в час: автопродления за 2 дня до конца, сигналы о скором окончании. */
  async function runDaily() {
    const t = now();
    await recoverCharges();
    await retryDirect();
    const dealersSnap = await partnersCol().where("kind", "==", "dealer").get();
    for (const d of dealersSnap.docs) {
      const dealer = { id: d.id, ...d.data() };
      if (dealer.status === "removed") continue;
      if (dealer.dealerNext && toMs(dealer.dealerNext.from) <= t) await applyNext(dealer).catch((e) => console.error(`dealers: условия ${dealer.id}: ${e.message || e}`));
      let targets;
      try {
        targets = await targetsOf(dealer.id);
      } catch (e) {
        console.error(`dealers: клиенты ${dealer.id}: ${e.message || e}`);
        continue;
      }
      const state = dealer.dealerAlerts || {};
      const dayKey = new Date(t + 3 * 3600 * 1000).toISOString().slice(0, 10);
      const newState = { ...state };
      const short = [];
      for (const x of targets) {
        if (!x.paidUntil) continue;
        const left = x.paidUntil - t;
        // Автопродление: за 2 дня до конца (и после — пока не поздно удалить данные).
        if (x.autoRenew.on && dealer.status === "active" && dealer.dealerTermsAcceptedAt && left < AUTO_RENEW_BEFORE_MS) {
          const key = `auto:${x.id}:${x.paidUntil}`;
          if (!state[key] || (state[key] !== "ok" && state[key] !== dayKey)) {
            try {
              const r = await renew(dealer, { kind: x.kind, id: x.id, planId: x.autoRenew.planId, billingPeriod: x.autoRenew.billingPeriod, by: "auto", auto: true });
              newState[key] = "ok";
              notify(dealer.id, `🔁 Автопродление: «${x.name}» — ${r.planName}, ${r.periodLabel}, списано ${fmtRub(r.price)}. Баланс: ${fmtRub(r.balance)}.`).catch(() => {});
              continue;
            } catch (e) {
              newState[key] = dayKey;
              short.push(`«${x.name}» — ${e.message || e}`);
              continue;
            }
          }
        }
        // Напоминание: за 7, 3 дня и в день окончания — один раз на отметку.
        const mark = left <= 0 ? "0" : left <= 3 * DAY_MS ? "3" : left <= 7 * DAY_MS ? "7" : "";
        if (!mark || x.status === "trial" && left > 3 * DAY_MS) continue;
        const key = `end:${x.id}:${x.paidUntil}:${mark}`;
        if (state[key]) continue;
        newState[key] = dayKey;
        const when = left <= 0 ? `закончилась ${fmtDay(x.paidUntil)} — касса клиента заблокирована, данные удалятся через 14 дней после окончания` : `заканчивается ${fmtDay(x.paidUntil)}`;
        notify(dealer.id, `⏳ ${x.status === "trial" ? "Пробный период" : "Подписка"} «${x.name}» ${when}.${x.autoRenew.on ? " Включено автопродление — следите, чтобы хватило баланса." : modeOf(dealer) === "direct" ? " Клиент оплачивает сам — напомните ему." : " Продлите в кабинете дилера."}`).catch(() => {});
      }
      // Договор: вознаграждение — не реже раза в месяц. Лежит дольше — владельцу, раз в месяц.
      if (Number(dealer.dealerEarned) > 0) {
        const key = `payout:${dayKey.slice(0, 7)}`;
        const old = (await commissionsCol().where("partnerId", "==", dealer.id).where("status", "==", "accrued").get()).docs.some((x) => toMs(x.data().at) < t - 25 * DAY_MS);
        if (old && !state[key]) {
          newState[key] = dayKey;
          notifyAdmins(`💸 Дилеру ${clip(dealerTitle(dealer), 80)} пора выплатить вознаграждение ${fmtRub(dealer.dealerEarned)}: по договору — не реже раза в месяц. Панель → «Дилеры» → «Выплаты дилерам».`);
        }
      }
      if (short.length) {
        notify(dealer.id, `⚠️ Автопродление не прошло:\n${short.slice(0, 10).join("\n")}\nБаланс: ${fmtRub(dealer.dealerBalance || 0)}. Пополните баланс в кабинете дилера.`).catch(() => {});
      }
      // Старые отметки (больше 400) — чистим, чтобы документ не рос.
      const keys = Object.keys(newState);
      if (keys.length > 400) for (const k of keys.slice(0, keys.length - 400)) delete newState[k];
      if (JSON.stringify(newState) !== JSON.stringify(state)) {
        await partnersCol().doc(dealer.id).update({ dealerAlerts: newState }).catch(() => {});
      }
    }
  }

  let timer = null;
  function start() {
    if (timer) return;
    const tick = () => runDaily().catch((e) => console.error(`dealers: автопродление: ${e.message || e}`));
    setTimeout(tick, 5 * 60 * 1000).unref?.();
    timer = setInterval(tick, 60 * 60 * 1000);
    if (timer.unref) timer.unref();
  }

  return {
    start, markVenue, syncMode, planTerms, onDirectPayment, commissionsOf, targetsOf, staffByCode, staffReport, quote, renew, move, createInvoice, markInvoicePaid, dashboard, runDaily, recoverCharges, queueDirect, chargeAmounts, release, releaseAll, debtsOf,
    handle, handleDoc, handleAdmin, handleAdminDoc, dealerTitle, contractNumber,
  };
}

module.exports = { createDealers, wholesale, cleanLegal, legalGaps, innOk, ogrnOk, accountOk, dealerTitle, DEFAULT_DISCOUNT, MAX_DISCOUNT, MIN_TOPUP, DEALER_TERMS_EDITION };
