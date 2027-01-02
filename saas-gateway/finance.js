"use strict";
// «Прибыль и деньги» (Кабинет · «Обзор»): P&L, движение денег (ДДС) и
// платёжный календарь за месяц.
//
//   Прибыль (P&L, по начислению):
//     выручка по чекам − возвраты
//     − себестоимость продаж по партиям склада (stock-fifo.js)
//     − потери склада (порча, бой, питание персонала…)
//     − зарплата (выплаты и авансы в кассе, payrollAdjustments)
//     − комиссия банка за эквайринг (процент из настроек × безнал)
//     − расходы заведения (аренда, коммунальные, реклама… — вводит владелец)
//     = прибыль, маржа.
//   Деньги (ДДС, по факту): поступления по видам оплаты и внесения в кассу;
//     выплаты — закупки по накладным (цена партии × количество), зарплата,
//     выплаты из кассы, возвраты гостям наличными, расходы, комиссия банка.
//   Календарь: регулярные расходы (каждый месяц N-го) на 30 дней вперёд.
//
// Выручка считается той же функцией, что выгрузка для бухгалтера
// (accounting-export.js checkTotal). Учебные чеки и «без оплаты» не входят.
// Расходы — tenants/{t}/finExpenses (пишет только сервер, правилами закрыто),
// настройки — tenants/{t}/finSettings/main (тоже только сервер). Только суммы, без ПДн.

const { createSupplierDebts, calendarOf, lineSum } = require("./supplier-debts");
const fifo = require("./stock-fifo");
const { collect, accountingExport, venueTz } = require("./accounting-mail");
const { midnightIn } = require("./open-api");
const { bankMonth } = require("./bank");
const { payrollMonth } = require("./taxes");

const DAY = 86400000;
const CATEGORIES = ["Аренда", "Коммунальные", "Зарплата вне кассы", "Налоги и взносы", "Реклама", "Ремонт и оборудование", "Хозтовары", "Связь и сервисы", "Банк", "Прочее"];
const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const r2 = (x) => Math.round(num(x) * 100) / 100;
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : t instanceof Date ? t.getTime() : num(t));
const pad = (n) => String(n).padStart(2, "0");
const YM_RE = /^\d{4}-(0[1-9]|1[0-2])$/;
const YMD_RE = /^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$/;

function monthBounds(ym, tz) {
  const [y, m] = ym.split("-").map(Number);
  const next = m === 12 ? `${y + 1}-01` : `${y}-${pad(m + 1)}`;
  return { from: midnightIn(tz, `${ym}-01`), to: midnightIn(tz, `${next}-01`), days: new Date(Date.UTC(y, m, 0)).getUTCDate() };
}

/** Регулярный расход приходится на этот месяц? (с месяца начала, до месяца конца). */
function recurringIn(e, ym) {
  if (!e.monthly) return false;
  const start = String(e.date || "").slice(0, 7);
  const until = String(e.until || "").slice(0, 7);
  return start <= ym && (!until || until >= ym);
}

/** Сумма расходов месяца: разовые по дате + регулярные. */
function expensesOf(list, ym, days) {
  const out = [];
  for (const e of list) {
    if (!e || e.deleted) continue;
    if (e.monthly) {
      if (!recurringIn(e, ym)) continue;
      const d = Math.min(days, Math.max(1, num(e.day) || Number(String(e.date).slice(8, 10)) || 1));
      out.push({ ...e, on: `${ym}-${pad(d)}` });
    } else if (String(e.date || "").slice(0, 7) === ym) {
      out.push({ ...e, on: e.date });
    }
  }
  return out.sort((a, b) => (a.on < b.on ? -1 : 1));
}

/** Платёжный календарь: регулярные расходы с даты fromYmd на 30 дней. */
function calendar(list, fromYmd) {
  const [y, m, d] = fromYmd.split("-").map(Number);
  const start = Date.UTC(y, m - 1, d);
  const out = [];
  for (let i = 0; i < 31; i++) {
    const t = new Date(start + i * DAY);
    const ym = `${t.getUTCFullYear()}-${pad(t.getUTCMonth() + 1)}`;
    const dim = new Date(Date.UTC(t.getUTCFullYear(), t.getUTCMonth() + 1, 0)).getUTCDate();
    for (const e of list) {
      if (!e || e.deleted || !recurringIn(e, ym)) continue;
      const day = Math.min(dim, Math.max(1, num(e.day) || 1));
      if (day === t.getUTCDate()) out.push({ on: t.toISOString().slice(0, 10), title: e.title || e.category, category: e.category, amount: r2(e.amount) });
    }
  }
  return out;
}

/**
 * Свести месяц. data — collect() из accounting-mail; fifoRep — fifoReport за
 * месяц; cashOps, expenses — строки; settings — {acquiringPct}; X — accounting-export.
 */
const SALARY_RE = /зарплат|аванс|оклад/i; // как cashOpPosting в ledger.js

function summarize({ data, excludeTobacco, X, fifoRep, cashOps, expenses, settings, receipts, paidReceipts = receipts }) {
  const sessions = (data.sessions || []).filter((s) => s && s.status === "closed" && !s.closedWithoutPayment && s.training !== true);
  const refunds = (data.refunds || []).filter((s) => s && s.refunded === true && !s.closedWithoutPayment && s.training !== true);
  const total = (s) => X.checkTotal(s, excludeTobacco, X.BILL_TOBACCO_RE);
  const revenue = r2(sessions.reduce((a, s) => a + total(s), 0));
  const sold = sessions.filter((s) => !s.refundOf).length; // возврат отдельных блюд — не ещё одна продажа
  const refunded = r2(refunds.reduce((a, s) => a + total(s), 0));
  const pay = (f) => r2(sessions.reduce((a, s) => a + num(s[f]), 0));
  const cash = pay("paymentCash");
  const card = r2(pay("paymentCard") + pay("paymentTerminal"));
  const online = pay("paymentOnline");
  const aggregator = pay("paymentAggregator");
  const comp = pay("paymentComp");
  const deposit = pay("paymentDeposit");
  const debt = pay("paymentDebt");
  const pct = Math.max(0, Math.min(10, num(settings.acquiringPct)));
  const acquiring = r2(((card + online) * pct) / 100);
  // Агрегатор переводит деньги за вычетом комиссии: её касса пишет в каждый чек.
  const aggregatorFee = r2(sessions.reduce((a, s) => a + num(s.paymentAggregator) * Math.max(0, Math.min(100, num(s.aggregatorCommission))) / 100, 0));
  const adj = (data.adjustments || []).filter((a) => a && !a.cancelled && !a.cancelledAt);
  const salary = r2(adj.filter((a) => a.type === "payout" || a.type === "advance").reduce((s, a) => s + Math.abs(num(a.amount)), 0));
  const ops = (cashOps || []).filter((o) => o && o.cancelled !== true);
  const opSum = (t) => r2(ops.filter((o) => o.type === t).reduce((s, o) => s + num(o.amount), 0));
  // Зарплата из ящика уже в «зарплате» — второй раз не считаем (так же в проводках).
  const cashPayouts = r2(ops.filter((o) => o.type === "payout" && !o.supplierPay && !SALARY_RE.test(String(o.comment || ""))).reduce((s, o) => s + num(o.amount), 0));
  const cashRefunds = opSum("refund");
  const cashIn = r2(ops.filter((o) => o.type === "deposit" && !o.supplierPay).reduce((s, o) => s + num(o.amount), 0)); // возврат от поставщика уже вычтен из закупок
  const exp = expenses;
  const expTotal = r2(exp.reduce((s, e) => s + num(e.amount), 0));
  const byCat = {};
  for (const e of exp) byCat[e.category || "Прочее"] = r2((byCat[e.category || "Прочее"] || 0) + num(e.amount));
  const cogs = r2(fifoRep.totals.sale);
  const losses = r2(fifoRep.totals.loss);
  const netRevenue = r2(revenue - refunded);
  const gross = r2(netRevenue - cogs);
  // Угощение — в выручке по цене меню, но денег за него не пришло: расход, как и
  // в «Бухгалтерии» (Дт 44 Кт 90.01).
  const profit = r2(gross - losses - comp - salary - acquiring - aggregatorFee - expTotal);
  // Деньги за товар: оплаченное сразу и оплаты накладных, взятых в долг.
  const purchases = r2(paidReceipts);
  const inflow = r2(cash + card + online + aggregator + cashIn);
  const outflow = r2(purchases + salary + cashPayouts + cashRefunds + expTotal + acquiring + aggregatorFee);
  return {
    pnl: {
      revenue, refunded, netRevenue, cogs, gross, losses, salary, acquiring, acquiringPct: pct, aggregatorFee, expenses: expTotal, byCat, profit,
      margin: netRevenue > 0 ? Math.round((profit / netRevenue) * 1000) / 10 : null,
      foodcost: netRevenue > 0 ? Math.round((cogs / netRevenue) * 1000) / 10 : null,
      checks: sold, avgCheck: sold ? r2(revenue / sold) : 0,
      comp, deposit, debt,
    },
    cash: {
      inflow, outflow, net: r2(inflow - outflow),
      in: { cash, card, online, aggregator, cashIn },
      out: { purchases, salary, cashPayouts, cashRefunds, expenses: expTotal, acquiring, aggregatorFee },
    },
  };
}

function cleanExpense(b) {
  const amount = r2(b.amount);
  if (!(amount > 0) || amount > 100000000) throw new Error("Сумма расхода — больше нуля");
  const date = String(b.date || "");
  if (!YMD_RE.test(date)) throw new Error("Укажите дату");
  const category = CATEGORIES.includes(b.category) ? b.category : "Прочее";
  const title = String(b.title || "").replace(/[<>]/g, "").trim().slice(0, 80);
  const monthly = b.monthly === true;
  const day = monthly ? Math.max(1, Math.min(31, Math.round(num(b.day) || Number(date.slice(8, 10)) || 1))) : null;
  const until = monthly && YM_RE.test(String(b.until || "")) ? String(b.until) : "";
  return { amount, date, category, title, monthly, day, until };
}

function createFinance(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, now = () => Date.now() } = deps;
  const { Timestamp, FieldValue } = admin.firestore;
  const supplierDebts = createSupplierDebts({ db });
  const tenant = (tid) => db().collection("tenants").doc(tid);

  async function loadExpenses(tid) {
    const snap = await tenant(tid).collection("finExpenses").get();
    return snap.docs.map((d) => ({ id: d.id, ...d.data() })).filter((e) => !e.deleted);
  }

  // Данные месяца: свод (summarize) и то, из чего он собран, — для бухгалтерии (ledger.js).
  async function monthData(tid, ym, basis = "all") {
    const tsnap = await tenant(tid).get();
    const tz = await venueTz(db, tid, tsnap.data() || {});
    const { from, to, days } = monthBounds(ym, tz);
    const X = await accountingExport();
    const [{ data, excludeTobacco, unfiscal }, stockSnap, movesSnap, opsSnap, settingsSnap, list, bankSnap, taxSnap, supSnap] = await Promise.all([
      collect(db, admin, tid, from, to, basis),
      tenant(tid).collection("inventoryItems").get(),
      tenant(tid).collection("inventoryMovements").where("createdAt", ">=", Timestamp.fromMillis(Math.min(from, now()) - fifo.HISTORY_DAYS * DAY)).get(),
      tenant(tid).collection("cashOps").where("createdAt", ">=", Timestamp.fromMillis(from)).get(),
      tenant(tid).collection("finSettings").doc("main").get(),
      loadExpenses(tid),
      tenant(tid).collection("bankOps").where("ym", "==", ym).get().catch(() => ({ docs: [] })),
      tenant(tid).collection("taxSettings").doc("main").get().catch(() => null),
      tenant(tid).collection("supplierOps").get().catch(() => ({ docs: [] })),
    ]);
    const stock = {};
    stockSnap.docs.forEach((d) => { stock[d.id] = d.data() || {}; });
    const moves = movesSnap.docs.map((d) => d.data() || {});
    const fifoRep = fifo.fifoReport(stock, moves, { now: Math.min(to, now()), from, to });
    const cashOps = opsSnap.docs.map((d) => d.data() || {}).filter((o) => ms(o.createdAt) < to);
    const settings = { acquiringPct: 0, ...(settingsSnap.exists ? settingsSnap.data() : {}) };
    // Закупки: приходы с ценой партии за месяц.
    let receipts = 0, paidReceipts = 0;
    const inMonth = (v) => ms(v) >= from && ms(v) < to;
    // Зачёт предоплаты (adv) — не деньги: их отдали раньше.
    const paysOf = (m) => (Array.isArray(m.pays) ? m.pays : []).reduce((a, p) => a + (p && !p.adv && inMonth(p.at) ? num(p.amount) : 0), 0);
    for (const d of supSnap.docs) {
      const o = d.data() || {};
      paidReceipts += paysOf(o);
      if (o.type === "advance" && o.cancelled !== true && o.fromOver !== true && inMonth(o.createdAt)) paidReceipts += num(o.amount);
    }
    for (const m of moves) {
      const at = ms(m.createdAt);
      paidReceipts += paysOf(m);
      if (m.type !== "receipt" || at < from || at >= to || !(num(m.delta) > 0) || !fifo.isLive(m)) continue;
      // Единица строки, а не позиции: её могли сменить с граммов на килограммы.
      const cost = lineSum({ ...m, unit: m.unit || (stock[m.itemId] || {}).unit });
      receipts += cost;
      if (m.onCredit !== true) paidReceipts += cost;
    }
    const expenses = expensesOf(list, ym, days);
    const sum = summarize({ data, excludeTobacco, X, fifoRep, cashOps, expenses, settings, receipts, paidReceipts });
    // Банковская выписка (bank.js): проводки по расчётному счёту и суммы для налога.
    const bank = bankMonth(bankSnap.docs.map((d) => d.data() || {}), expenses);
    // Официальная зарплата по окладам (taxes.js): начисление, НДФЛ, взносы — для бухгалтерии и налога.
    const tx = taxSnap && taxSnap.exists ? taxSnap.data() || {} : {};
    const payroll = Array.isArray(tx.staff) && tx.staff.length
      ? payrollMonth(tx.staff, Number(ym.slice(0, 4)), Number(ym.slice(5, 7)), { msp: tx.msp !== false, injuryPct: num(tx.injuryPct) || 0.2, regime: tx.regime }) : null;
    return { tz, from, to, days, X, data, excludeTobacco, unfiscal, bank, payroll, fifoRep, cashOps, settings, receipts, expenses, list, sum, stock };
  }

  async function report(tid, ym) {
    const { tz, settings, expenses, list, sum, fifoRep } = await monthData(tid, ym);
    const todayYmd = new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(now()));
    return {
      month: ym, tz, settings: { acquiringPct: num(settings.acquiringPct) }, categories: CATEGORIES,
      ...sum,
      expenses: expenses.map((e) => ({ id: e.id, on: e.on, amount: r2(e.amount), category: e.category, title: e.title || "", monthly: !!e.monthly, day: e.day || null, until: e.until || "" })),
      regular: list.filter((e) => e.monthly).map((e) => ({ id: e.id, amount: r2(e.amount), category: e.category, title: e.title || "", day: e.day, date: e.date, until: e.until || "" })),
      calendar: [...calendar(list, todayYmd), ...calendarOf(await supplierDebts.debts(tid), todayYmd)].sort((a, b) => a.on.localeCompare(b.on)),
      noPrices: fifoRep.items.filter((x) => x.batches.some((b) => b.estimated)).length,
    };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "accountant"]);
    const action = String(body.action || "summary");
    const ym = YM_RE.test(String(body.month || "")) ? String(body.month) : null;
    if (action === "add" || action === "update") {
      let e;
      try { e = cleanExpense(body.expense || {}); } catch (err) { throw new HttpError(400, err.message); }
      const col = tenant(tid).collection("finExpenses");
      if (action === "add") {
        const n = (await col.get()).docs.filter((d) => !d.data().deleted).length;
        if (n >= 2000) throw new HttpError(400, "Слишком много расходов — удалите старые");
        await col.add({ ...e, createdAt: Timestamp.fromMillis(now()), by: decoded.uid });
      } else {
        const id = String(body.id || "");
        if (!/^[A-Za-z0-9_-]{1,64}$/.test(id)) throw new HttpError(400, "Нет такого расхода");
        const ref = col.doc(id);
        if (!(await ref.get()).exists) throw new HttpError(404, "Нет такого расхода");
        await ref.set({ ...e, updatedAt: Timestamp.fromMillis(now()) }, { merge: true });
      }
    } else if (action === "delete" || action === "stop") {
      const id = String(body.id || "");
      if (!/^[A-Za-z0-9_-]{1,64}$/.test(id)) throw new HttpError(400, "Нет такого расхода");
      const ref = tenant(tid).collection("finExpenses").doc(id);
      const snap = await ref.get();
      if (!snap.exists) throw new HttpError(404, "Нет такого расхода");
      if (action === "stop") {
        // Регулярный расход прекращается с текущего месяца — прошлые месяцы не меняются.
        const until = YM_RE.test(String(body.until || "")) ? String(body.until) : "";
        if (!until) throw new HttpError(400, "Укажите месяц");
        await ref.set({ until }, { merge: true });
      } else {
        await ref.set({ deleted: true, deletedAt: Timestamp.fromMillis(now()) }, { merge: true });
      }
    } else if (action === "settings") {
      const pct = Math.max(0, Math.min(10, Math.round(num((body.settings || {}).acquiringPct) * 100) / 100));
      await tenant(tid).collection("finSettings").doc("main").set({ acquiringPct: pct, updatedAt: FieldValue.serverTimestamp() }, { merge: true });
    } else if (action !== "summary") {
      throw new HttpError(400, "Неизвестное действие");
    }
    if (!ym) throw new HttpError(400, "Укажите месяц");
    sendJson(res, 200, await report(tid, ym));
  }

  return { handle, report, monthData };
}

module.exports = { createFinance, summarize, expensesOf, calendar, monthBounds, cleanExpense, recurringIn, CATEGORIES };
