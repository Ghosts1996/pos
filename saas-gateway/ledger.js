"use strict";
// Бухгалтерия внутри ZalPOS (Кабинет · «Бухгалтерия» → «Проводки и баланс»).
//
// Двойная запись по упрощённому плану счетов (приказ Минфина № 94н):
// каждая операция — проводка «Дебет — Кредит — сумма». Проводки строятся сами
// из данных кассы и склада за месяц (finance.monthData: чеки, оплаты, возвраты,
// партии склада, приходы, зарплата, кассовые операции, расходы заведения) и
// дополняются ручными проводками владельца или бухгалтера.
//
// Отчёты: оборотно-сальдовая ведомость, баланс (упрощённая форма), прибыли и
// убытки по месяцам, движение денег (прямой метод — по проводкам денежных
// счетов), распределение косвенных затрат по цехам (кухня, бар, лаунж-зона),
// журнал проводок. Несколько юрлиц: второе юрлицо заведения (касса второго
// юрлица по цехам) — своя колонка; у сети — сводный отчёт по точкам.
//
// Закрытие месяца — тоже проводками: 44 → 90.07, сальдо 91 → 99, сальдо 90 → 99.
// Месяцы до «закрытого периода» менять ручными проводками нельзя.
//
// Хранение: ручные проводки — tenants/{t}/ledgerEntries, настройки —
// tenants/{t}/ledgerSettings/main. Обе коллекции закрыты правилами (пишет
// только сервер). Только суммы и счета, без персональных данных.

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const YM_RE = /^\d{4}-(0[1-9]|1[0-2])$/;
const YMD_RE = /^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$/;
const MAX_SPAN = 24; // месяцев от начала учёта до конца отчёта
const MAX_ENTRIES = 5000;

// ---------------------------------------------------------------- план счетов
// type: A — активный, P — пассивный, AP — активно-пассивный.
const CHART = {
  "01": { name: "Основные средства", type: "A" },
  "02": { name: "Амортизация основных средств", type: "P" },
  "08": { name: "Вложения во внеоборотные активы", type: "A" },
  "10": { name: "Продукты и материалы", type: "A" },
  "41": { name: "Товары для перепродажи", type: "A" },
  "44": { name: "Расходы на продажу", type: "A" },
  "50": { name: "Касса", type: "A" },
  "51": { name: "Расчётные счета", type: "A" },
  "52": { name: "Валютные счета", type: "A" },
  "55": { name: "Специальные счета в банках", type: "A" },
  "57": { name: "Переводы в пути (эквайринг, инкассация)", type: "A" },
  "60": { name: "Расчёты с поставщиками", type: "AP" },
  "62": { name: "Расчёты с гостями и агрегаторами", type: "AP" },
  "66": { name: "Краткосрочные кредиты и займы", type: "P" },
  "67": { name: "Долгосрочные кредиты и займы", type: "P" },
  "68": { name: "Расчёты по налогам", type: "AP" },
  "69": { name: "Расчёты по страховым взносам", type: "AP" },
  "70": { name: "Расчёты с персоналом по оплате труда", type: "AP" },
  "71": { name: "Расчёты с подотчётными лицами", type: "AP" },
  "73": { name: "Расчёты с персоналом по прочим операциям", type: "AP" },
  "75": { name: "Расчёты с учредителями", type: "AP" },
  "76": { name: "Расчёты с разными дебиторами и кредиторами", type: "AP" },
  "80": { name: "Уставный капитал", type: "P" },
  "84": { name: "Нераспределённая прибыль (непокрытый убыток)", type: "AP" },
  "90": { name: "Продажи", type: "AP" },
  "91": { name: "Прочие доходы и расходы", type: "AP" },
  "94": { name: "Недостачи и потери от порчи", type: "A" },
  "97": { name: "Расходы будущих периодов", type: "A" },
  "99": { name: "Прибыли и убытки", type: "AP" },
};
const SUB = {
  "62.01": "Расчёты с гостями (долг гостя, прочие оплаты)",
  "62.02": "Авансы гостей (депозиты)",
  "62.03": "Расчёты с агрегаторами",
  "90.01": "Выручка",
  "90.02": "Себестоимость продаж",
  "90.07": "Расходы на продажу",
  "90.09": "Прибыль/убыток от продаж",
  "91.01": "Прочие доходы",
  "91.02": "Прочие расходы",
  "91.09": "Сальдо прочих доходов и расходов",
  "99.02": "Налог на прибыль (доход) — оценка",
};
const MONEY = new Set(["50", "51", "52", "55", "57"]);
const parentOf = (acc) => String(acc).split(".")[0];
const accName = (acc) => SUB[acc] || (CHART[parentOf(acc)] || {}).name || acc;
const validAcc = (acc) => {
  const s = String(acc || "");
  if (!/^\d{2}(\.\d{2})?$/.test(s)) return false;
  return !!CHART[parentOf(s)];
};

const CENTRES = { kitchen: "Кухня", bar: "Бар", hookah: "Лаунж-зона", other: "Прочее" };
const centreOf = (kind) => (kind === "kitchen" || kind === "bar" || kind === "hookah" ? kind : "other");

// Категории расходов заведения (finance.js) → счёт дебета.
const EXPENSE_ACC = { "Банк": "91.02", "Ремонт и оборудование": "44", "Налоги и взносы": "44" };

function lastDay(ym) {
  const [y, m] = ym.split("-").map(Number);
  return `${ym}-${String(new Date(Date.UTC(y, m, 0)).getUTCDate()).padStart(2, "0")}`;
}
function addMonths(ym, k) {
  const [y, m] = ym.split("-").map(Number);
  const d = new Date(Date.UTC(y, m - 1 + k, 1));
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, "0")}`;
}
function monthsBetween(a, b) {
  const [y1, m1] = a.split("-").map(Number);
  const [y2, m2] = b.split("-").map(Number);
  return (y2 - y1) * 12 + (m2 - m1);
}
function monthList(a, b) {
  const out = [];
  for (let k = 0; k <= monthsBetween(a, b); k++) out.push(addMonths(a, k));
  return out;
}

// ---------------------------------------------------------------- проводки месяца

/**
 * Доли выручки по цехам и юрлицам за месяц (по позициям чеков, со скидкой).
 * kinds2 — цеха второго юрлица (касса второго юрлица) или пусто.
 */
function revenueShares(sessions, X, excludeTobacco, kinds2) {
  const by = { centre: {}, entity: { 1: 0, 2: 0 } };
  for (const s of sessions) {
    const total = X.checkTotal(s, excludeTobacco, X.BILL_TOBACCO_RE);
    const items = Array.isArray(s.orderItems) ? s.orderItems : [];
    const raw = items.reduce((a, i) => a + num(i.price) * num(i.qty), 0);
    if (!(raw > 0)) continue;
    for (const i of items) {
      const part = (total * num(i.price) * num(i.qty)) / raw;
      const c = centreOf(i.kind);
      by.centre[c] = (by.centre[c] || 0) + part;
      const e = kinds2 && kinds2.has(String(i.kind || "")) ? 2 : 1;
      by.entity[e] += part;
    }
  }
  return by;
}

/** Разнести сумму по долям (копейки — в самую большую часть). */
function spread(amount, weights) {
  const keys = Object.keys(weights).filter((k) => weights[k] > 0);
  const totalW = keys.reduce((a, k) => a + weights[k], 0);
  const out = {};
  if (!keys.length || !(totalW > 0)) return out;
  let left = r2(amount);
  let big = keys[0];
  for (const k of keys) {
    out[k] = r2((amount * weights[k]) / totalW);
    left = r2(left - out[k]);
    if (weights[k] > weights[big]) big = k;
  }
  out[big] = r2(out[big] + left);
  return out;
}

/** Куда идёт кассовая операция (по типу и комментарию). */
function cashOpPosting(op, collectionTo) {
  const t = op.type;
  const c = String(op.comment || "").toLowerCase();
  if (t === "collection") return { debit: collectionTo === "75" ? "75" : "57", credit: "50", text: "Инкассация из кассы" };
  if (t === "deposit") {
    if (op.supplierPay) return { debit: "50", credit: "60", text: "Поставщик вернул деньги" };
    if (/депозит/.test(c)) return { debit: "50", credit: "62.02", text: "Депозит гостя наличными" };
    return { debit: "50", credit: "51", text: "Внесение в кассу (размен)" };
  }
  if (t === "payout") {
    if (op.supplierPay) return { debit: "60", credit: "50", text: "Оплата поставщику из кассы" };
    if (/зарплат|аванс|оклад/.test(c)) return null; // зарплата уже в выплатах по зарплате
    if (/поставщ|накладн|закупк/.test(c)) return { debit: "60", credit: "50", text: "Оплата поставщику из кассы" };
    if (/депозит/.test(c)) return { debit: "62.02", credit: "50", text: "Возврат депозита гостю" };
    // Обратно «Предоплате банкета»: она пришла в кассу как внесение.
    if (/возврат предоплаты гост/.test(c)) return { debit: "51", credit: "50", text: "Возврат предоплаты гостю" };
    return { debit: "76", credit: "50", text: "Выплата из кассы (разнесите при необходимости)" };
  }
  return null; // refund — по возвратам чеков
}

/**
 * Автоматические проводки за месяц. md — finance.monthData(); opts —
 * {kinds2: Set|null, collectionTo, tax: {system, ratePct}, assets: []}.
 * Возвращает { postings, centres: {kitchen: {revenue}}, entityShare }.
 */
function autoPostings(ym, md, opts = {}) {
  const date = lastDay(ym);
  const out = [];
  const P = (debit, credit, amount, text, extra = {}) => {
    const a = r2(amount);
    if (Math.abs(a) < 0.005) return;
    if (a < 0) out.push({ date, debit: credit, credit: debit, amount: -a, text: `${text} (сторно)`, src: "auto", entity: "1", ...extra });
    else out.push({ date, debit, credit, amount: a, text, src: "auto", entity: "1", ...extra });
  };
  const { sum, data, X, excludeTobacco } = md;
  const pnl = sum.pnl;
  const cin = sum.cash.in;
  const sessions = (data.sessions || []).filter((s) => s && s.status === "closed" && !s.closedWithoutPayment && s.training !== true);
  const shares = revenueShares(sessions, X, excludeTobacco, opts.kinds2 || null);
  const totalRev = shares.entity[1] + shares.entity[2];
  const share2 = totalRev > 0 ? shares.entity[2] / totalRev : 0;
  // Выручка и себестоимость делятся между юрлицами по доле выручки.
  const PE = (debit, credit, amount, text) => {
    if (!(share2 > 0)) return P(debit, credit, amount, text);
    const parts = spread(amount, { 1: 1 - share2, 2: share2 });
    if (parts[1]) P(debit, credit, parts[1], text, { entity: "1" });
    if (parts[2]) P(debit, credit, parts[2], text, { entity: "2" });
  };

  // 1) Выручка по видам оплаты.
  const card = r2(cin.card + cin.online);
  PE("50", "90.01", cin.cash, "Выручка: наличные");
  PE("57", "90.01", card, "Выручка: карта, СБП, онлайн");
  PE("62.03", "90.01", cin.aggregator, "Выручка: агрегаторы");
  PE("62.02", "90.01", pnl.deposit, "Выручка: оплата с депозита гостя");
  PE("62.01", "90.01", pnl.debt, "Выручка: в долг гостю");
  PE("44", "90.01", pnl.comp, "Выручка: за счёт заведения (угощение)");
  const known = r2(cin.cash + card + cin.aggregator + pnl.deposit + pnl.debt + pnl.comp);
  PE("62.01", "90.01", r2(pnl.revenue - known), "Выручка: прочие оплаты и округления");

  // 2) Возвраты гостям: наличные — из кассы, остальное — через банк.
  const cashRefunds = Math.min(r2(sum.cash.out.cashRefunds), r2(pnl.refunded));
  PE("90.01", "50", cashRefunds, "Возвраты гостям наличными");
  PE("90.01", "57", r2(pnl.refunded - cashRefunds), "Возвраты гостям на карту");

  // 3) Эквайринг и зачисление на расчётный счёт.
  P("91.02", "57", pnl.acquiring, "Комиссия банка за эквайринг");
  P("51", "57", r2(card - pnl.acquiring - (pnl.refunded - cashRefunds)), "Зачисление безнала на расчётный счёт");

  // Комиссия агрегатора доставки: удержал из наших денег.
  P("44", "62.03", pnl.aggregatorFee || 0, "Комиссия агрегаторов доставки", { cat: "Комиссия агрегаторов" });

  // 4) Себестоимость продаж и потери по партиям склада.
  PE("90.02", "10", pnl.cogs, "Себестоимость проданного (по партиям склада)");
  P("94", "10", pnl.losses, "Потери и списания склада");
  P("44", "94", pnl.losses, "Потери склада — в расходы");

  // 5) Закупки по накладным (оплату поставщику — проводкой Дт 60 Кт 51).
  P("10", "60", md.receipts, "Приход продуктов по накладным");

  // 6) Зарплата: начислена и выдана.
  if (md.payroll && md.payroll.gross > 0) {
    // Официальные оклады (Налоги → работники): начисление, НДФЛ и взносы; выплаты из кассы гасят 70.
    P("44", "70", md.payroll.gross, `Начислена зарплата по окладам (${md.payroll.people} чел.)`);
    P("70", "68", md.payroll.ndfl, "НДФЛ удержан из зарплаты");
    P("44", "69", r2(md.payroll.contrib + md.payroll.injury), "Страховые взносы с зарплаты");
  } else {
    P("44", "70", pnl.salary, "Зарплата и авансы (начислено)");
  }
  P("70", "50", pnl.salary, "Зарплата и авансы выданы из кассы");

  // 7) Кассовые операции.
  for (const op of md.cashOps || []) {
    if (op.cancelled === true) continue;
    const p = cashOpPosting(op, opts.collectionTo);
    if (p) P(p.debit, p.credit, num(op.amount), p.text);
  }

  // 8) Расходы заведения (аренда, коммунальные…) — оплачены с расчётного счёта.
  for (const e of md.expenses || []) {
    const acc = EXPENSE_ACC[e.category] || "44";
    P(acc, opts.expensesFrom === "50" ? "50" : "51", num(e.amount), `${e.category || "Расход"}${e.title ? `: ${e.title}` : ""}`, { cat: e.category || "Прочее" });
  }

  // 8б) Банковская выписка: поставщикам, налоги, аренда (если не вписана вручную), прочий доход…
  for (const p of (md.bank && md.bank.postings) || []) P(p.debit, p.credit, p.amount, p.text, p.debit === "44" ? { cat: p.cat } : {});

  // 9) Амортизация основных средств (линейно, со следующего месяца после ввода).
  for (const a of opts.assets || []) {
    if (!YM_RE.test(a.month) || !(num(a.cost) > 0) || !(num(a.months) > 0)) continue;
    const k = monthsBetween(a.month, ym);
    if (k === 0 && opts.startMonth && monthsBetween(opts.startMonth, a.month) >= 0) P("01", "51", a.cost, `Покупка: ${a.name}`);
    if (k >= 1 && k <= a.months) P("44", "02", num(a.cost) / num(a.months), `Амортизация: ${a.name}`, { cat: "Амортизация" });
  }

  const centres = {};
  for (const [c, v] of Object.entries(shares.centre)) centres[c] = r2(v);
  return { postings: out, centres, entityShare: r2(share2 * 100) / 100 };
}

/** Проводки закрытия месяца по уже собранным проводкам месяца (по юрлицам). */
function closingPostings(ym, postings, tax = {}) {
  const date = lastDay(ym);
  const out = [];
  const entities = [...new Set(postings.map((p) => p.entity || "1"))];
  for (const entity of entities) {
    const ps = postings.filter((p) => (p.entity || "1") === entity);
    const bal = (acc) => ps.reduce((s, p) => s + (accMatch(p.debit, acc) ? p.amount : 0) - (accMatch(p.credit, acc) ? p.amount : 0), 0);
    const add = (debit, credit, amount, text) => {
      const a = r2(amount);
      if (Math.abs(a) < 0.005) return;
      if (a > 0) out.push({ date, debit, credit, amount: a, text, src: "close", entity });
      else out.push({ date, debit: credit, credit: debit, amount: -a, text, src: "close", entity });
    };
    // 44 → 90.07
    add("90.07", "44", bal("44"), "Закрытие месяца: расходы на продажу");
    const after = [...ps, ...out.filter((p) => p.entity === entity)];
    const bal2 = (acc) => after.reduce((s, p) => s + (accMatch(p.debit, acc) ? p.amount : 0) - (accMatch(p.credit, acc) ? p.amount : 0), 0);
    // Сальдо 90 (кредит — прибыль) → 99.
    const sales = -bal2("90");
    add("90.09", "99", sales, "Закрытие месяца: результат от продаж");
    const other = -bal2("91");
    add("91.09", "99", other, "Закрытие месяца: прочие доходы и расходы");
    // Налог (оценка), если задан режим.
    const rate = Math.max(0, Math.min(30, num(tax.ratePct)));
    const revenue = ps.filter((p) => p.credit === "90.01").reduce((s, p) => s + p.amount, 0) - ps.filter((p) => p.debit === "90.01").reduce((s, p) => s + p.amount, 0);
    let taxAmt = 0;
    if (rate > 0 && (tax.system === "usn6" || tax.system === "npd" || tax.system === "psn")) taxAmt = (revenue * rate) / 100;
    if (rate > 0 && (tax.system === "usn15" || tax.system === "osno")) taxAmt = Math.max(0, ((sales + other) * rate) / 100);
    if (taxAmt > 0) out.push({ date, debit: "99.02", credit: "68", amount: r2(taxAmt), text: "Налог (оценка по ставке из настроек)", src: "close", entity });
  }
  return out;
}

function accMatch(acc, target) {
  const a = String(acc);
  return a === target || a.startsWith(`${target}.`);
}

// ---------------------------------------------------------------- отчёты

/** Обороты и сальдо по счетам. opening — {счёт: сальдо (+дебет / −кредит)}. */
function trialBalance(postingsBefore, postingsIn, opening = {}) {
  const acc = new Map();
  const get = (a) => { if (!acc.has(a)) acc.set(a, { acc: a, open: 0, td: 0, tc: 0 }); return acc.get(a); };
  for (const [a, v] of Object.entries(opening)) if (validAcc(a)) get(a).open += num(v);
  for (const p of postingsBefore) { get(p.debit).open += p.amount; get(p.credit).open -= p.amount; }
  for (const p of postingsIn) { get(p.debit).td += p.amount; get(p.credit).tc += p.amount; }
  const rows = [...acc.values()].map((x) => {
    const close = x.open + x.td - x.tc;
    return {
      acc: x.acc, name: accName(x.acc), parent: parentOf(x.acc),
      openD: r2(Math.max(0, x.open)), openC: r2(Math.max(0, -x.open)),
      turnD: r2(x.td), turnC: r2(x.tc),
      closeD: r2(Math.max(0, close)), closeC: r2(Math.max(0, -close)),
      close: r2(close),
    };
  }).filter((r) => r.openD || r.openC || r.turnD || r.turnC || r.closeD || r.closeC)
    .sort((a, b) => a.acc.localeCompare(b.acc, "ru", { numeric: true }));
  const tot = (f) => r2(rows.reduce((s, r) => s + r[f], 0));
  return { rows, totals: { openD: tot("openD"), openC: tot("openC"), turnD: tot("turnD"), turnC: tot("turnC"), closeD: tot("closeD"), closeC: tot("closeC") } };
}

/**
 * Упрощённый баланс на конец периода. Расчётные счета (60, 62, 68…76) — по
 * субсчетам: долг гостя и депозит гостя не сворачиваются. Капитал (80, 84, 99)
 * — со знаком, убыток уменьшает капитал. Стороны сходятся до копейки, если
 * проводки и начальные остатки сбалансированы.
 */
const SETTLE = new Set(["60", "62", "68", "69", "70", "71", "73", "75", "76"]);
const CAPITAL = new Set(["80", "82", "83", "84", "99"]);
function balanceSheet(trial) {
  const bal = new Map();
  for (const r of trial.rows) {
    const key = SETTLE.has(r.parent) ? r.acc : r.parent;
    bal.set(key, (bal.get(key) || 0) + r.close);
  }
  const A = { fixed: 0, stock: 0, recv: 0, money: 0, other: 0 };
  const L = { capital: 0, loans: 0, pay: 0, other: 0 };
  for (const [key, n] of bal) {
    const p = parentOf(key);
    if (CAPITAL.has(p)) { L.capital -= n; continue; }
    if (p === "01" || p === "02" || p === "08") { A.fixed += n; continue; }
    if (n > 0) {
      if (p === "10" || p === "41" || p === "43" || p === "94") A.stock += n;
      else if (MONEY.has(p)) A.money += n;
      else if (SETTLE.has(p)) A.recv += n;
      else A.other += n;
    } else if (n < 0) {
      if (p === "66" || p === "67") L.loans -= n;
      else if (SETTLE.has(p)) L.pay -= n;
      else L.other -= n;
    }
  }
  const assets = [
    ["Основные средства (остаточная стоимость)", A.fixed], ["Запасы (продукты, товары)", A.stock],
    ["Дебиторская задолженность и авансы выданные", A.recv], ["Денежные средства", A.money], ["Прочие активы", A.other],
  ].map(([name, v]) => ({ name, amount: r2(v) }));
  const liabilities = [
    ["Капитал и нераспределённая прибыль", L.capital], ["Кредиты и займы", L.loans],
    ["Кредиторская задолженность и авансы полученные", L.pay], ["Отрицательные остатки (касса, склад) — проверьте", L.other],
  ].map(([name, v]) => ({ name, amount: r2(v) })).filter((x, i) => i < 3 || Math.abs(x.amount) >= 0.01);
  const ta = r2(assets.reduce((s, x) => s + x.amount, 0));
  const tl = r2(liabilities.reduce((s, x) => s + x.amount, 0));
  return { assets, liabilities, totalAssets: ta, totalLiabilities: tl, ok: Math.abs(ta - tl) < 0.02 };
}

const CF_GROUPS = [
  ["op_in", "Поступления от гостей и агрегаторов", (a) => /^(90|62)/.test(a)],
  ["op_sup", "Оплата поставщикам", (a) => /^(60|10|41)/.test(a)],
  ["op_pay", "Зарплата", (a) => /^(70|73)/.test(a)],
  ["op_tax", "Налоги и взносы", (a) => /^(68|69)/.test(a)],
  ["inv", "Покупка оборудования и вложения", (a) => /^(01|08)/.test(a)],
  ["fin", "Займы и деньги собственника", (a) => /^(66|67|75|80|84)/.test(a)],
  ["op_other", "Прочие операции", () => true],
];

/** Движение денег (прямой метод): проводки, где одна сторона — денежный счёт. */
function cashFlow(postings, opening = 0) {
  const lines = {};
  for (const [id, name] of CF_GROUPS) lines[id] = { id, name, inflow: 0, outflow: 0 };
  for (const p of postings) {
    const dm = MONEY.has(parentOf(p.debit));
    const cm = MONEY.has(parentOf(p.credit));
    if (dm === cm) continue; // между своими кассами и счетами — не движение
    const other = dm ? p.credit : p.debit;
    const g = CF_GROUPS.find(([, , f]) => f(other));
    if (dm) lines[g[0]].inflow += p.amount;
    else lines[g[0]].outflow += p.amount;
  }
  const list = Object.values(lines).map((l) => ({ ...l, inflow: r2(l.inflow), outflow: r2(l.outflow), net: r2(l.inflow - l.outflow) })).filter((l) => l.inflow || l.outflow);
  const net = r2(list.reduce((s, l) => s + l.net, 0));
  const opNet = r2(list.filter((l) => l.id.startsWith("op_")).reduce((s, l) => s + l.net, 0));
  return { lines: list, operating: opNet, net, opening: r2(opening), closing: r2(opening + net) };
}

/** Прибыли и убытки по месяцу (до закрытия). */
function pnlOf(ps) {
  const sum = (f) => r2(ps.filter(f).reduce((s, p) => s + p.amount, 0));
  const revenue = r2(sum((p) => p.credit === "90.01") - sum((p) => p.debit === "90.01"));
  const cogs = r2(sum((p) => p.debit === "90.02") - sum((p) => p.credit === "90.02"));
  const selling = r2(sum((p) => accMatch(p.debit, "44")) - sum((p) => accMatch(p.credit, "44") && p.src !== "close"));
  const otherIn = r2(sum((p) => p.credit === "91.01"));
  const otherOut = r2(sum((p) => p.debit === "91.02"));
  const tax = r2(sum((p) => p.debit === "99.02"));
  const gross = r2(revenue - cogs);
  const sales = r2(gross - selling);
  const before = r2(sales + otherIn - otherOut);
  return { revenue, cogs, gross, selling, sales, otherIn, otherOut, before, tax, net: r2(before - tax) };
}

/**
 * Косвенные затраты (счёт 44, кроме угощения гостей) — по цехам.
 * base: revenue | equal | manual ({kitchen: %, ...}).
 */
function allocate(centresRevenue, cogsTotal, indirect, base = "revenue", manual = {}) {
  const keys = Object.keys(centresRevenue).filter((k) => centresRevenue[k] > 0);
  const totalRev = keys.reduce((s, k) => s + centresRevenue[k], 0);
  let weights = {};
  if (base === "equal") keys.forEach((k) => { weights[k] = 1; });
  else if (base === "manual") Object.keys(CENTRES).forEach((k) => { if (num(manual[k]) > 0) weights[k] = num(manual[k]); });
  else weights = { ...centresRevenue };
  const ind = spread(indirect, weights);
  const cogs = spread(cogsTotal, centresRevenue);
  const all = new Set([...keys, ...Object.keys(ind)]);
  const rows = [...all].map((k) => {
    const revenue = r2(centresRevenue[k] || 0);
    const direct = r2(cogs[k] || 0);
    const overhead = r2(ind[k] || 0);
    return { centre: k, name: CENTRES[k] || k, revenue, cogs: direct, margin: r2(revenue - direct), overhead, profit: r2(revenue - direct - overhead),
      share: totalRev > 0 ? Math.round((revenue / totalRev) * 1000) / 10 : 0 };
  }).sort((a, b) => b.revenue - a.revenue);
  return { base, rows, indirect: r2(indirect), totalRevenue: r2(totalRev) };
}

/** Проверка ручной проводки. */
function cleanEntry(b) {
  const date = String(b.date || "");
  if (!YMD_RE.test(date)) throw new Error("Укажите дату проводки");
  const debit = String(b.debit || "").trim();
  const credit = String(b.credit || "").trim();
  if (!validAcc(debit)) throw new Error("Нет такого счёта дебета в плане счетов");
  if (!validAcc(credit)) throw new Error("Нет такого счёта кредита в плане счетов");
  if (debit === credit) throw new Error("Дебет и кредит должны быть разными счетами");
  const amount = r2(b.amount);
  if (!(amount > 0) || amount > 1e9) throw new Error("Сумма — больше нуля и не больше миллиарда");
  const text = String(b.text || "").replace(/[<>]/g, "").replace(/\s+/g, " ").trim().slice(0, 200);
  const entity = String(b.entity || "1") === "2" ? "2" : "1";
  return { date, debit, credit, amount, text, entity };
}

function cleanSettings(b, cur = {}) {
  const out = {};
  if (b.startMonth !== undefined) {
    if (!YM_RE.test(String(b.startMonth))) throw new Error("Месяц начала учёта — в виде ГГГГ-ММ");
    out.startMonth = String(b.startMonth);
  }
  if (b.closedUntil !== undefined) {
    if (b.closedUntil !== "" && !YM_RE.test(String(b.closedUntil))) throw new Error("Закрытый период — в виде ГГГГ-ММ");
    out.closedUntil = String(b.closedUntil || "");
  }
  if (b.opening !== undefined) {
    const op = {};
    for (const [a, v] of Object.entries(b.opening || {}).slice(0, 80)) {
      if (!validAcc(a)) throw new Error(`Нет такого счёта: ${a}`);
      const n = r2(v);
      if (Math.abs(n) > 1e10) throw new Error("Слишком большая сумма");
      if (n) op[a] = n;
    }
    out.opening = op;
  }
  if (b.tax !== undefined) {
    const sys = ["none", "usn6", "usn15", "npd", "psn", "osno"].includes(b.tax.system) ? b.tax.system : "none";
    out.tax = { system: sys, ratePct: Math.max(0, Math.min(30, r2(b.tax.ratePct))) };
  }
  if (b.allocation !== undefined) {
    const base = ["revenue", "equal", "manual"].includes(b.allocation.base) ? b.allocation.base : "revenue";
    const manual = {};
    for (const k of Object.keys(CENTRES)) { const v = Math.max(0, Math.min(100, r2((b.allocation.manual || {})[k]))); if (v) manual[k] = v; }
    out.allocation = { base, manual };
  }
  if (b.entity2 !== undefined) out.entity2 = String(b.entity2 || "").replace(/[<>]/g, "").trim().slice(0, 80);
  if (b.entity1 !== undefined) out.entity1 = String(b.entity1 || "").replace(/[<>]/g, "").trim().slice(0, 80);
  if (b.collectionTo !== undefined) out.collectionTo = b.collectionTo === "75" ? "75" : "57";
  if (b.expensesFrom !== undefined) out.expensesFrom = b.expensesFrom === "50" ? "50" : "51";
  if (b.assets !== undefined) {
    out.assets = (Array.isArray(b.assets) ? b.assets : []).slice(0, 50).map((a) => ({
      name: String(a.name || "").replace(/[<>]/g, "").trim().slice(0, 80) || "Оборудование",
      cost: Math.max(0, Math.min(1e9, r2(a.cost))),
      months: Math.max(1, Math.min(600, Math.round(num(a.months) || 36))),
      month: YM_RE.test(String(a.month)) ? String(a.month) : cur.startMonth || "",
    })).filter((a) => a.cost > 0 && a.month);
  }
  return out;
}

/**
 * Собрать отчёт по готовым проводкам месяцев. months — [{ym, postings, centres}]
 * с начала учёта по конец периода; from/to — границы отчёта; entity — "all"|"1"|"2".
 */
function buildReport({ months, from, to, opening = {}, entity = "all", allocation = {}, journalAcc = "", journalLimit = 1500 }) {
  const pick = (ps) => (entity === "all" ? ps : ps.filter((p) => (p.entity || "1") === entity));
  const before = [];
  const inside = [];
  const monthly = [];
  const centres = {};
  for (const m of months) {
    const ps = pick(m.postings);
    if (m.ym < from) { before.push(...ps); continue; }
    if (m.ym > to) continue;
    inside.push(...ps);
    monthly.push({ ym: m.ym, ...pnlOf(ps) });
    for (const [c, v] of Object.entries(m.centres || {})) centres[c] = (centres[c] || 0) + v;
  }
  const op = entity === "2" ? {} : opening;
  const trial = trialBalance(before, inside, op);
  const balance = balanceSheet(trial);
  const moneyOpen = Object.entries(op).filter(([a]) => MONEY.has(parentOf(a))).reduce((s, [, v]) => s + num(v), 0)
    + before.reduce((s, p) => s + (MONEY.has(parentOf(p.debit)) ? p.amount : 0) - (MONEY.has(parentOf(p.credit)) ? p.amount : 0), 0);
  const cash = cashFlow(inside, moneyOpen);
  const pnl = pnlOf(inside);
  const indirect = r2(inside.filter((p) => accMatch(p.debit, "44") && !/угощение/.test(p.text)).reduce((s, p) => s + p.amount, 0)
    - inside.filter((p) => accMatch(p.credit, "44") && p.src !== "close").reduce((s, p) => s + p.amount, 0));
  const alloc = allocate(centres, pnl.cogs, Math.max(0, indirect), allocation.base, allocation.manual);
  const journalAll = inside.filter((p) => !journalAcc || accMatch(p.debit, journalAcc) || accMatch(p.credit, journalAcc))
    .sort((a, b) => a.date.localeCompare(b.date) || String(a.src).localeCompare(String(b.src)));
  return {
    from, to, entity, trial, balance, cashflow: cash, pnl, monthly, allocation: alloc,
    journal: journalAll.slice(-journalLimit).map((p) => ({ ...p, debitName: accName(p.debit), creditName: accName(p.credit) })),
    journalTotal: journalAll.length,
  };
}

/** Сложить отчёты точек сети (сводный). */
function mergeTrials(trials) {
  const acc = new Map();
  for (const t of trials) for (const r of t.rows) {
    const x = acc.get(r.acc) || { ...r, openD: 0, openC: 0, turnD: 0, turnC: 0, closeD: 0, closeC: 0, close: 0, open: 0 };
    x.open += r.openD - r.openC; x.turnD += r.turnD; x.turnC += r.turnC; x.close += r.close;
    acc.set(r.acc, x);
  }
  const rows = [...acc.values()].map((x) => ({
    acc: x.acc, name: x.name, parent: x.parent,
    openD: r2(Math.max(0, x.open)), openC: r2(Math.max(0, -x.open)), turnD: r2(x.turnD), turnC: r2(x.turnC),
    closeD: r2(Math.max(0, x.close)), closeC: r2(Math.max(0, -x.close)), close: r2(x.close),
  })).sort((a, b) => a.acc.localeCompare(b.acc, "ru", { numeric: true }));
  const tot = (f) => r2(rows.reduce((s, r) => s + r[f], 0));
  return { rows, totals: { openD: tot("openD"), openC: tot("openC"), turnD: tot("turnD"), turnC: tot("turnC"), closeD: tot("closeD"), closeC: tot("closeC") } };
}

// ---------------------------------------------------------------- сервер

function createLedger(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, requireChainRole = null,
    finance, now = () => Date.now(),
  } = deps;
  const { Timestamp } = admin.firestore;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const cache = new Map(); // `${tid}|${ym}` → {at, val}

  function currentYm(tz = "Europe/Moscow") {
    const p = new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit" }).format(new Date(now()));
    return p.slice(0, 7);
  }

  async function settingsOf(tid) {
    const s = await tenant(tid).collection("ledgerSettings").doc("main").get().catch(() => null);
    return { opening: {}, tax: { system: "none", ratePct: 0 }, allocation: { base: "revenue", manual: {} }, assets: [], ...(s && s.exists ? s.data() : {}) };
  }

  async function kinds2Of(tid) {
    const s = await tenant(tid).collection("settings").doc("integrations").get().catch(() => null);
    const k = s && s.exists ? s.data().kassa2 : null;
    if (!k || k.enabled !== true || !Array.isArray(k.kinds) || !k.kinds.length) return null;
    return { kinds: new Set(k.kinds.map(String)), name: String(k.name || "Второе юрлицо") };
  }

  async function monthAuto(tid, ym, st, k2, basis = "all") {
    const key = `${tid}|${ym}|${basis}|${JSON.stringify([st.collectionTo, st.expensesFrom, st.assets, st.startMonth, st.tax])}`;
    const cur = currentYm();
    const ttl = ym >= addMonths(cur, -1) ? 5 * 60e3 : 6 * 3600e3;
    const hit = cache.get(key);
    if (hit && now() - hit.at < ttl) return hit.val;
    const md = await finance.monthData(tid, ym, basis);
    const val = autoPostings(ym, md, { kinds2: k2 ? k2.kinds : null, collectionTo: st.collectionTo, expensesFrom: st.expensesFrom, assets: st.assets, startMonth: st.startMonth });
    val.unfiscal = md.unfiscal || { count: 0, sum: 0 };
    cache.set(key, { at: now(), val });
    if (cache.size > 500) cache.delete(cache.keys().next().value);
    return val;
  }

  async function manualEntries(tid) {
    const snap = await tenant(tid).collection("ledgerEntries").get();
    return snap.docs.map((d) => ({ id: d.id, ...d.data() })).filter((e) => !e.deleted)
      .map((e) => ({ id: e.id, date: e.date, debit: e.debit, credit: e.credit, amount: r2(e.amount), text: e.text || "", entity: e.entity || "1", src: e.extId ? "connector" : "manual" }));
  }

  /** Все проводки по месяцам с начала учёта по `to`. */
  async function monthsFor(tid, to, st, k2, basis = "all") {
    const start = st.startMonth || addMonths(to, -2);
    if (monthsBetween(start, to) < 0) return { start, months: [] };
    if (monthsBetween(start, to) >= MAX_SPAN) throw new HttpError(400, `Отчёт — не дальше ${MAX_SPAN} месяцев от начала учёта. Перенесите начало учёта в настройках (остатки — на эту дату).`);
    const manual = await manualEntries(tid);
    const months = [];
    for (const ym of monthList(start, to)) {
      const auto = await monthAuto(tid, ym, st, k2, basis);
      const man = manual.filter((e) => e.date.slice(0, 7) === ym);
      const ps = [...auto.postings, ...man];
      const close = closingPostings(ym, ps, st.tax);
      months.push({ ym, postings: [...ps, ...close], centres: auto.centres, entityShare: auto.entityShare, unfiscal: auto.unfiscal });
    }
    return { start, months };
  }

  async function report(tid, from, to, opts = {}) {
    const st = await settingsOf(tid);
    const k2 = await kinds2Of(tid);
    // Основа учёта: «all» — все чеки (общая), «fiscal» — только пробитые на кассе.
    const basis = opts.basis === "fiscal" ? "fiscal" : "all";
    const { start, months } = await monthsFor(tid, to, st, k2, basis);
    const rep = buildReport({ months, from: from < start ? start : from, to, opening: st.opening, entity: opts.entity || "all", allocation: st.allocation, journalAcc: opts.account || "" });
    const openSum = r2(Object.values(st.opening || {}).reduce((s, v) => s + num(v), 0));
    const warnings = [];
    if (Math.abs(openSum) >= 0.01) warnings.push(`Начальные остатки не сходятся на ${openSum} ₽: дебет должен равняться кредиту (разницу отнесите на счёт 84).`);
    if (!rep.balance.ok && !warnings.length) warnings.push("Баланс не сошёлся — проверьте начальные остатки.");
    // Сколько оплаченных чеков за период не пробито на кассе — в «фискальную» бухгалтерию они не вошли.
    const nf = months.filter((m) => m.ym >= from && m.ym <= to && m.unfiscal)
      .reduce((a, m) => ({ count: a.count + (m.unfiscal.count || 0), sum: r2(a.sum + num(m.unfiscal.sum)) }), { count: 0, sum: 0 });
    if (basis === "fiscal" && nf.count) warnings.push(`За период не пробито на кассе чеков: ${nf.count} на ${nf.sum.toLocaleString("ru-RU")} ₽ — в эту бухгалтерию они не вошли. По 54-ФЗ на каждую оплату нужен кассовый чек: пробейте чек коррекции.`);
    return {
      ...rep, basis, unfiscal: nf, startMonth: start, settings: { ...st, entity2: k2 ? st.entity2 || k2.name : "", hasEntity2: !!k2 },
      chart: Object.entries(CHART).map(([acc, x]) => ({ acc, name: x.name, type: x.type })),
      sub: Object.entries(SUB).map(([acc, name]) => ({ acc, name })),
      centres: CENTRES, warnings,
    };
  }

  /** Сводный отчёт сети: каждая точка — своё юрлицо. */
  async function chainReport(chainId, from, to, basis = "all") {
    const pts = await db().collection("tenants").where("chainId", "==", chainId).get();
    const points = pts.docs.filter((d) => !["deleted", "dissolved"].includes(String(d.data().status || ""))).slice(0, 30);
    const parts = [];
    for (const p of points) {
      try {
        const r = await report(p.id, from, to, { basis });
        const st = r.settings || {};
        parts.push({ tenantId: p.id, name: st.entity1 || String(p.data().name || p.id), pnl: r.pnl, balance: r.balance, cashflow: { net: r.cashflow.net, closing: r.cashflow.closing }, trial: r.trial });
      } catch (e) {
        parts.push({ tenantId: p.id, name: String(p.data().name || p.id), error: e.message || String(e) });
      }
    }
    const ok = parts.filter((p) => !p.error);
    const sumPnl = {};
    for (const p of ok) for (const [k, v] of Object.entries(p.pnl)) sumPnl[k] = r2((sumPnl[k] || 0) + v);
    const trial = mergeTrials(ok.map((p) => p.trial));
    return { from, to, basis, points: parts.map(({ trial: _t, ...rest }) => rest), pnl: sumPnl, trial, balance: balanceSheet(trial) };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const action = String(body.action || "report");
    const from = YM_RE.test(String(body.from || "")) ? String(body.from) : null;
    const to = YM_RE.test(String(body.to || "")) ? String(body.to) : from;
    if (action === "chain") {
      const chainId = typeof body.chainId === "string" ? body.chainId.trim() : "";
      if (!/^[A-Za-z0-9_-]{1,64}$/.test(chainId) || !requireChainRole) throw new HttpError(400, "Не указана сеть");
      await requireChainRole(chainId, decoded.uid, ["owner", "admin"]);
      if (!from || !to || to < from || monthsBetween(from, to) > 11) throw new HttpError(400, "Период — от 1 до 12 месяцев");
      return sendJson(res, 200, await chainReport(chainId, from, to, body.basis === "fiscal" ? "fiscal" : "all"));
    }
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "accountant"]);
    const st = await settingsOf(tid);
    const col = tenant(tid).collection("ledgerEntries");
    if (action === "add") {
      let e;
      try { e = cleanEntry(body.entry || {}); } catch (err) { throw new HttpError(400, err.message); }
      if (st.closedUntil && e.date.slice(0, 7) <= st.closedUntil) throw new HttpError(409, `Период по ${st.closedUntil} закрыт — проводки в нём менять нельзя. Откройте период в настройках.`);
      const n = (await col.get()).docs.filter((d) => !d.data().deleted).length;
      if (n >= MAX_ENTRIES) throw new HttpError(400, "Слишком много ручных проводок");
      const ref = await col.add({ ...e, by: decoded.uid, createdAt: Timestamp.fromMillis(now()) });
      cache.clear();
      return sendJson(res, 200, { ok: true, id: ref.id });
    }
    if (action === "delete") {
      const id = String(body.id || "");
      if (!/^[A-Za-z0-9_-]{1,64}$/.test(id)) throw new HttpError(400, "Нет такой проводки");
      const ref = col.doc(id);
      const snap = await ref.get();
      if (!snap.exists || snap.data().deleted) throw new HttpError(404, "Нет такой проводки");
      if (st.closedUntil && String(snap.data().date || "").slice(0, 7) <= st.closedUntil) throw new HttpError(409, `Период по ${st.closedUntil} закрыт`);
      await ref.set({ deleted: true, deletedAt: Timestamp.fromMillis(now()), deletedBy: decoded.uid }, { merge: true });
      return sendJson(res, 200, { ok: true });
    }
    if (action === "settings") {
      let patch;
      try { patch = cleanSettings(body.settings || {}, st); } catch (err) { throw new HttpError(400, err.message); }
      await tenant(tid).collection("ledgerSettings").doc("main").set({ ...patch, updatedAt: Timestamp.fromMillis(now()), updatedBy: decoded.uid }, { merge: true });
      cache.clear();
      return sendJson(res, 200, { ok: true });
    }
    if (action !== "report") throw new HttpError(400, "Неизвестное действие");
    if (!from || !to || to < from || monthsBetween(from, to) > 11) throw new HttpError(400, "Период — от 1 до 12 месяцев");
    const account = body.account && validAcc(body.account) ? String(body.account) : "";
    const entity = ["1", "2"].includes(String(body.entity)) ? String(body.entity) : "all";
    sendJson(res, 200, await report(tid, from, to, { entity, account, basis: body.basis }));
  }

  /** Для коннекторов: внешняя бухгалтерия добавляет проводку (с номером, без повторов). */
  async function addExternal(tid, raw, { connectorId, extId }) {
    const st = await settingsOf(tid);
    const e = cleanEntry(raw);
    if (st.closedUntil && e.date.slice(0, 7) <= st.closedUntil) throw new HttpError(409, `Период по ${st.closedUntil} закрыт`);
    const id = `x_${require("crypto").createHash("sha1").update(`${connectorId}|${extId}`).digest("hex").slice(0, 24)}`;
    const ref = tenant(tid).collection("ledgerEntries").doc(id);
    const created = await db().runTransaction(async (tx) => {
      const s = await tx.get(ref);
      if (s.exists) return false;
      tx.set(ref, { ...e, extId: String(extId).slice(0, 80), connectorId, createdAt: Timestamp.fromMillis(now()) });
      return true;
    });
    if (created) cache.clear();
    return { id, created };
  }

  function invalidate(tid) { for (const k of [...cache.keys()]) if (k.startsWith(`${tid}|`)) cache.delete(k); }
  return { handle, report, chainReport, addExternal, settingsOf, invalidate, _cache: cache };
}

module.exports = {
  createLedger, autoPostings, closingPostings, trialBalance, balanceSheet, cashFlow, pnlOf, allocate, buildReport,
  cleanEntry, cleanSettings, mergeTrials, revenueShares, spread, cashOpPosting, validAcc, accName, lastDay, addMonths, monthList,
  CHART, SUB, CENTRES, MONEY,
};
