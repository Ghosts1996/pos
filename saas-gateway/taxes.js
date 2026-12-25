"use strict";
// Налоги заведения без бухгалтера: система налогообложения, расчёт налога и
// взносов по кварталам из данных ZalPOS, календарь платежей и уведомлений,
// напоминания владельцу в бот.
//
// Кабинет · «Бухгалтерия» → «Налоги и календарь» (/taxes: get/settings — owner/admin).
// Настройки — tenants/{t}/taxSettings/main, журнал напоминаний — taxState/{t}
// (обе коллекции закрыты правилами: пишет только сервер).
//
// Правила 2026 года (НК РФ в ред. 425-ФЗ от 28.11.2025, постановление № 1705):
//  • УСН «доходы» 6 % (регион может снизить до 1 %), «доходы − расходы» 15 %
//    (до 5 %), минимальный налог 1 % дохода; лимит дохода 490,5 млн ₽.
//    Авансы: уведомление до 25 апреля/июля/октября, уплата до 28-го;
//    за год: ООО — декларация до 25 марта, налог до 28 марта; ИП — 25 и 28 апреля.
//  • НДС на УСН: доход за прошлый год ≤ 20 млн ₽ — освобождение; иначе
//    5 % (до 272,5 млн ₽) или 7 % (до 490,5 млн ₽), либо общая ставка 22 % с вычетами.
//    Превысили 20 млн ₽ в текущем году — НДС с 1-го числа следующего месяца.
//    Декларация до 25 числа после квартала, уплата 1/3 до 28-го трёх месяцев.
//  • АУСН: 8 % доходов или 20 % (доходы − расходы, не меньше 3 % доходов),
//    налог считает ФНС, уплата до 25 числа следующего месяца; взносов за себя нет.
//  • Патент: стоимость из калькулятора ФНС; срок до 6 мес — оплата до конца срока,
//    6–12 мес — 1/3 в течение 90 дней, остальное — до конца срока; лимит 20 млн ₽.
//  • Взносы ИП за себя: 57 390 ₽ до 28 декабря + 1 % с дохода свыше 300 000 ₽
//    (не больше 321 818 ₽) до 1 июля следующего года. ИП на УСН 6 % без
//    работников уменьшает налог на всю сумму взносов, с работниками — до 50 %.
//  • ОСНО: оценка — налог на прибыль 25 % (ООО) / НДФЛ (ИП) и НДС 22 %.
// Сроки, попавшие на субботу или воскресенье, переносятся на понедельник
// (праздники производственного календаря — нет: в календаре написано «проверьте»).
// Это расчёт программы по данным кассы, склада и расходов: сдаёт отчёты и
// отвечает за них заведение (оферта п. 7.11).

const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const r2 = (x) => Math.round(num(x) * 100) / 100;
const rub = (x) => Math.round(num(x));
const pad = (n) => String(n).padStart(2, "0");

const RULES = {
  2026: {
    ipFixed: 57390, ipOnePctBase: 300000, ipOnePctMax: 321818,
    usnLimit: 490.5e6, vatFree: 20e6, vat5: 272.5e6, vat7: 490.5e6, psnLimit: 20e6,
    mrot: 27093, insBase: 2979000,
    ausnInjury: 2959, // взносы «на травматизм» на АУСН — твёрдая сумма в год, сколько бы ни было работников
  },
};
const rulesFor = (y) => RULES[y] || RULES[Math.max(...Object.keys(RULES).map(Number))];

const REGIMES = {
  usn6: { name: "УСН «доходы»", rate: 6, min: 1, max: 6 },
  usn15: { name: "УСН «доходы минус расходы»", rate: 15, min: 5, max: 15 },
  ausn8: { name: "АУСН «доходы» 8 %", rate: 8, min: 8, max: 8 },
  ausn20: { name: "АУСН «доходы минус расходы» 20 %", rate: 20, min: 20, max: 20 },
  osno: { name: "Общая система (ОСНО)", rate: 25, min: 13, max: 25 },
  psn: { name: "Только патент (ПСН)", rate: 0, min: 0, max: 0 },
};
const VAT_MODES = ["auto", "exempt", "5", "7", "22"];

/**
 * Зарплата месяца по официальным окладам: НДФЛ и взносы.
 * month — номер месяца 1..12 (база взносов и НДФЛ — нарастающим итогом с начала года).
 * МСП в общепите: 30 % с части до 1,5 МРОТ и 15 % сверх; не МСП — 30 % до предельной
 * базы и 15,1 % сверх. НДФЛ 13 %, с дохода свыше 2,4 млн ₽ за год — 15 %.
 */
function payrollMonth(staff, year, month, { msp = true, injuryPct = 0.2, regime = "" } = {}) {
  const R = rulesFor(year);
  // АУСН: страховые взносы за работников по тарифу 0, «травматизм» — твёрдая сумма.
  const ausn = String(regime).startsWith("ausn");
  const mrot15 = R.mrot * 1.5;
  let gross = 0, ndfl = 0, contrib = 0, injury = 0;
  for (const p of staff || []) {
    const sal = num(p.salary);
    if (!(sal > 0)) continue;
    const before = sal * (month - 1);
    gross += sal;
    const n13 = Math.max(0, Math.min(sal, 2.4e6 - before));
    ndfl += Math.round(n13 * 0.13 + (sal - n13) * 0.15);
    if (ausn) continue;
    if (msp) {
      const low = Math.min(sal, mrot15);
      contrib += low * 0.3 + (sal - low) * 0.15;
    } else {
      const inBase = Math.max(0, Math.min(sal, R.insBase - before));
      contrib += inBase * 0.3 + (sal - inBase) * 0.151;
    }
    injury += (sal * injuryPct) / 100;
  }
  if (ausn && gross > 0) injury = Math.floor((R.ausnInjury / 12) * 2) / 2 + (month === 12 ? R.ausnInjury - Math.floor((R.ausnInjury / 12) * 2) * 6 : 0);
  return { gross: r2(gross), ndfl: r2(ndfl), contrib: r2(contrib), injury: r2(injury), net: r2(gross - ndfl), people: (staff || []).filter((p) => num(p.salary) > 0).length };
}

/** Настройки из тела запроса → чистый вид. */
function cleanSettings(b = {}) {
  const regime = REGIMES[b.regime] ? b.regime : "";
  const R = REGIMES[regime] || { rate: 0, min: 0, max: 0 };
  let rate = num(b.rate) || R.rate;
  rate = Math.max(R.min, Math.min(R.max, Math.round(rate * 10) / 10));
  const psn = b.psn && typeof b.psn === "object" && num(b.psn.cost) > 0 ? {
    cost: Math.min(10e6, r2(b.psn.cost)),
    from: /^\d{4}-\d{2}-\d{2}$/.test(String(b.psn.from || "")) ? String(b.psn.from) : "",
    to: /^\d{4}-\d{2}-\d{2}$/.test(String(b.psn.to || "")) ? String(b.psn.to) : "",
    share: Math.max(0, Math.min(100, Math.round(num(b.psn.share)))), // доля выручки под патентом, %
  } : null;
  if (psn && (!psn.from || !psn.to || psn.to < psn.from)) throw new Error("У патента укажите даты начала и конца");
  return {
    form: b.form === "ooo" ? "ooo" : "ip",
    regime, rate,
    vatMode: VAT_MODES.includes(String(b.vatMode)) ? String(b.vatMode) : "auto",
    prevYearIncome: Math.max(0, Math.min(1e11, r2(b.prevYearIncome))),
    employees: b.employees === true || (Array.isArray(b.staff) && b.staff.some((x) => num(x && x.salary) > 0)),
    // Официальные оклады по трудовым договорам: только номер сотрудника кассы и сумма (без имён — ПДн).
    staff: (Array.isArray(b.staff) ? b.staff : []).filter((x) => x && /^[A-Za-z0-9_-]{1,64}$/.test(String(x.id || "")) && num(x.salary) > 0)
      .slice(0, 300).map((x) => ({ id: String(x.id), salary: Math.min(10e6, r2(x.salary)) })),
    msp: b.msp !== false,           // в реестре МСП и общепит (ОКВЭД 56) — 15 % взносов сверх 1,5 МРОТ
    injuryPct: Math.max(0.2, Math.min(8.5, Math.round(num(b.injuryPct || 0.2) * 10) / 10)), // взносы «на травматизм»
    ipQuarterly: b.ipQuarterly !== false, // взносы ИП платим поквартально — авансы меньше
    otherIncome: Math.max(0, Math.min(1e10, r2(b.otherIncome))), // доходы вне кассы за год (аренда, банк)
    psn,
  };
}

/** Срок, попавший на выходной, — следующий понедельник. */
function workday(ymd) {
  const d = new Date(`${ymd}T00:00:00Z`);
  const wd = d.getUTCDay();
  if (wd === 6) d.setUTCDate(d.getUTCDate() + 2);
  else if (wd === 0) d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString().slice(0, 10);
}
const addDaysYmd = (ymd, n) => { const d = new Date(`${ymd}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };

/** Взносы ИП за себя за год: { fixed, onePct, total }. */
function ipContributions(year, income) {
  const R = rulesFor(year);
  const onePct = Math.min(R.ipOnePctMax, Math.max(0, (num(income) - R.ipOnePctBase) * 0.01));
  return { fixed: R.ipFixed, onePct: r2(onePct), total: r2(R.ipFixed + onePct) };
}

/** Ставка НДС на УСН по доходу прошлого года (и превышению порога в этом году). */
function usnVatRate(year, prevIncome, mode) {
  const R = rulesFor(year);
  if (mode === "exempt") return 0;
  if (mode === "5" || mode === "7" || mode === "22") return Number(mode);
  if (prevIncome <= R.vatFree) return 0;
  return prevIncome <= R.vat5 ? 5 : 7;
}

/**
 * Налоги за год. months — [{ym, income, expenses, payroll}] (payroll — взносы за
 * работников, уплаченные в месяце). Возвращает кварталы, итоги, календарь и предупреждения.
 */
function taxYear({ settings, months, year, today }) {
  const s = settings || {};
  const R = rulesFor(year);
  const reg = s.regime;
  const out = { year, regime: reg, regimeName: (REGIMES[reg] || {}).name || "", quarters: [], events: [], warnings: [], totals: {} };
  if (!reg) { out.warnings.push("Выберите систему налогообложения — без неё налоги не считаются."); return out; }
  const byM = {};
  for (const m of months || []) byM[m.ym] = m;
  const mon0 = (i) => byM[`${year}-${pad(i)}`] || { income: 0, expenses: 0, payroll: 0 };
  // Взносы за работников по официальным окладам уменьшают УСН (6 % — до 50 %).
  const staffContrib = (i) => ((s.staff || []).length ? (() => { const p = payrollMonth(s.staff, year, i, s); return p.contrib + p.injury; })() : 0);
  const mon = (i) => { const m = mon0(i); return { ...m, payroll: num(m.payroll) + staffContrib(i) }; };
  // Доля выручки под патентом не облагается УСН/АУСН.
  const psnShare = s.psn && reg !== "psn" ? num(s.psn.share) / 100 : reg === "psn" ? 1 : 0;
  const otherPerMonth = num(s.otherIncome) / 12;
  const monthIncome = (i) => r2(mon(i).income * (1 - psnShare) + otherPerMonth);
  // Зарплата в расходах: по официальным окладам, если они вписаны (иначе — выплаты из кассы, уже в expenses).
  const staffGross = (i) => ((s.staff || []).length ? payrollMonth(s.staff, year, i, s).gross : 0);
  const monthExpense = (i) => r2((mon(i).expenses + staffGross(i)) * (1 - psnShare));
  const totalIncomeAll = Array.from({ length: 12 }, (_, i) => mon(i + 1).income).reduce((a, b) => a + b, 0) + num(s.otherIncome);
  const ip = s.form !== "ooo";
  const ev = (date, title, amount, kind, extra = {}) => out.events.push({ date: workday(date), title, amount: amount == null ? null : rub(amount), kind, ...extra });

  // ---- НДС на УСН: ставка и месяц, с которого платить.
  let vatRate = 0;
  let vatFrom = 13;
  if (reg === "usn6" || reg === "usn15") {
    vatRate = usnVatRate(year, num(s.prevYearIncome), s.vatMode);
    if (vatRate) vatFrom = 1;
    else if (s.vatMode === "auto") {
      let cum = 0;
      for (let i = 1; i <= 12; i++) {
        cum += monthIncome(i);
        if (cum > R.vatFree) { vatRate = 5; vatFrom = i + 1; break; }
      }
      if (vatFrom <= 12) out.warnings.push(`Доход превысил ${(R.vatFree / 1e6).toFixed(0)} млн ₽ — с ${pad(vatFrom)}.${year} нужно платить НДС 5 %. Выставляйте счета и чеки с НДС.`);
    }
  } else if (reg === "osno") vatRate = 22;
  const vatOf = (i) => (vatRate && i >= vatFrom ? r2((monthIncome(i) * vatRate) / (100 + vatRate)) : 0);

  // 1 % — с дохода по своей системе: «доходы минус расходы» и общая — за вычетом
  // расходов (без взносов за себя), под патентом — с возможного дохода (стоимость / 6 %).
  const onePctBase = () => {
    let own = 0;
    for (let i = 1; i <= 12; i++) own += monthIncome(i) - vatOf(i) - (reg === "usn15" || reg === "osno" ? monthExpense(i) + num(mon(i).payroll) : 0);
    return Math.max(0, own) + (s.psn ? num(s.psn.cost) / 0.06 : 0);
  };
  const yearContrib = ip && !reg.startsWith("ausn") ? ipContributions(year, onePctBase()) : { fixed: 0, onePct: 0, total: 0 };

  // ---- Кварталы
  let cumIncome = 0, cumExp = 0, cumPaid = 0, cumContrib = 0, liability = 0, ausnSum = 0;
  for (let q = 1; q <= 4; q++) {
    const ms = [q * 3 - 2, q * 3 - 1, q * 3];
    const vat = r2(ms.reduce((a, i) => a + vatOf(i), 0));
    // Доход для УСН — без НДС (с НДС налоговая база считается без налога).
    const inc = r2(ms.reduce((a, i) => a + monthIncome(i), 0) - (reg.startsWith("usn") ? vat : 0));
    const exp = r2(ms.reduce((a, i) => a + monthExpense(i), 0));
    const payroll = r2(ms.reduce((a, i) => a + num(mon(i).payroll), 0));
    cumIncome += inc; cumExp += exp;
    // 1 % за год уменьшает налог этого же года, хотя платится до 1 июля следующего (с 2024 г.).
    const ipPart = (ip && s.ipQuarterly !== false ? yearContrib.fixed / 4 : q === 4 ? yearContrib.fixed : 0) + (q === 4 ? yearContrib.onePct : 0);
    cumContrib += ipPart + payroll;
    let tax = 0;
    let detail = "";
    let decl = {};
    if (reg === "usn6") {
      const gross = (cumIncome * num(s.rate)) / 100;
      const limit = ip && !s.employees ? gross : gross / 2;
      const cut = Math.min(limit, cumContrib);
      liability = Math.max(0, r2(gross - cut));
      decl = { income: r2(cumIncome), gross: r2(gross), cut: r2(cut) };
      detail = `${num(s.rate)} % × ${rub(cumIncome)} ₽ − взносы ${rub(cut)} ₽`;
    } else if (reg === "usn15") {
      const base = Math.max(0, cumIncome - cumExp - cumContrib);
      let gross = (base * num(s.rate)) / 100;
      if (q === 4) gross = Math.max(gross, cumIncome * 0.01); // минимальный налог
      liability = Math.max(0, r2(gross));
      decl = { income: r2(cumIncome), expenses: r2(cumExp + cumContrib), base: r2(base), gross: r2((base * num(s.rate)) / 100), min: r2(cumIncome * 0.01) };
      detail = `${num(s.rate)} % × (${rub(cumIncome)} − ${rub(cumExp + cumContrib)}) ₽${q === 4 && gross === cumIncome * 0.01 ? " — минимальный налог 1 %" : ""}`;
    } else if (reg === "ausn8") {
      tax = r2((inc * 8) / 100);
      detail = "8 % доходов, налог считает ФНС";
    } else if (reg === "ausn20") {
      tax = r2(Math.max(((inc - exp) * 20) / 100, inc * 0.03));
      detail = "20 % (доходы − расходы), не меньше 3 % доходов; считает ФНС";
    } else if (reg === "osno") {
      const profit = Math.max(0, cumIncome - vatOfSum(vatOf, q * 3) - cumExp - cumContrib);
      liability = Math.max(0, r2((profit * (ip ? 13 : 25)) / 100));
      detail = ip ? "НДФЛ 13 % с прибыли (оценка)" : "налог на прибыль 25 % (оценка)";
    }
    if (reg.startsWith("ausn")) { ausnSum += tax; liability = ausnSum; }
    else tax = Math.max(0, r2(liability - cumPaid)); // к уплате за квартал: нарастающим итогом минус уже уплаченные авансы
    cumPaid += tax;
    out.quarters.push({ q, income: inc, expenses: exp, payroll, vat, tax, detail, decl, liability });
    const next = q === 4 ? `${year + 1}` : `${year}`;
    // ---- Календарь квартала
    if (reg === "usn6" || reg === "usn15") {
      if (q < 4) {
        ev(`${year}-${pad(q * 3 + 1)}-25`, `Уведомление об исчисленном авансе УСН за ${q} кв.`, tax, "notice");
        ev(`${year}-${pad(q * 3 + 1)}-28`, `Аванс по УСН за ${q} кв.`, tax, "pay");
      } else {
        ev(`${next}-${ip ? "04" : "03"}-25`, `Декларация по УСН за ${year} год`, null, "report");
        ev(`${next}-${ip ? "04" : "03"}-28`, `Налог по УСН за ${year} год`, tax, "pay");
      }
    }
    if (reg === "osno" && !ip) {
      if (q < 4) ev(`${year}-${pad(q * 3 + 1)}-28`, `Налог на прибыль за ${q} кв. (с декларацией до 25-го)`, tax, "pay");
      else ev(`${next}-03-28`, `Налог на прибыль за ${year} год`, tax, "pay");
    }
    if (vat > 0) {
      const y2 = q === 4 ? year + 1 : year;
      const m0 = q === 4 ? 1 : q * 3 + 1;
      ev(`${y2}-${pad(m0)}-25`, `Декларация по НДС за ${q} кв. ${year}`, null, "report");
      for (let k = 0; k < 3; k++) ev(`${y2}-${pad(m0 + k)}-28`, `НДС за ${q} кв. — ${k + 1}/3`, vat / 3, "pay");
    }
  }
  if (reg.startsWith("ausn")) {
    for (let i = 1; i <= 12; i++) {
      const y2 = i === 12 ? year + 1 : year;
      const m2 = i === 12 ? 1 : i + 1;
      const inc = monthIncome(i);
      const t = reg === "ausn8" ? inc * 0.08 : Math.max((inc - monthExpense(i)) * 0.2, inc * 0.03);
      ev(`${y2}-${pad(m2)}-25`, `АУСН за ${pad(i)}.${year} (сумму пришлёт ФНС)`, t, "pay");
    }
  }
  if (s.psn) {
    const { from, to, cost } = s.psn;
    const months = (Date.parse(to) - Date.parse(from)) / (30.44 * 86400e3);
    if (months <= 6) ev(to, "Патент — оплата полностью", cost, "pay");
    else {
      ev(addDaysYmd(from, 90), "Патент — 1/3 стоимости", cost / 3, "pay");
      ev(to, "Патент — оставшиеся 2/3", (cost * 2) / 3, "pay");
    }
    if (totalIncomeAll * psnShare > R.psnLimit) out.warnings.push(`Доход под патентом больше ${(R.psnLimit / 1e6).toFixed(0)} млн ₽ — право на патент теряется.`);
  }
  if (yearContrib.total) {
    if (s.ipQuarterly !== false) for (let q = 1; q <= 4; q++) ev(`${year}-${pad(q * 3)}-28`, `Взносы ИП за себя — ${q}/4 фиксированной части`, yearContrib.fixed / 4, "pay");
    else ev(`${year}-12-28`, "Фиксированные взносы ИП за себя", yearContrib.fixed, "pay");
    if (yearContrib.onePct > 0) ev(`${year + 1}-07-01`, `Взнос ИП 1 % с дохода свыше 300 000 ₽ за ${year}`, yearContrib.onePct, "pay");
  }
  if (cumPaid - liability >= 1) out.warnings.push(`Авансы за год (${rub(cumPaid)} ₽) больше налога за год (${rub(liability)} ₽): за год доплачивать не нужно, переплата ${rub(cumPaid - liability)} ₽ останется на едином налоговом счёте и зачтётся.`);
  // ---- Работники: НДФЛ и взносы каждый месяц, отчёты по кварталам.
  const staff = s.staff || [];
  if (staff.length) {
    const pay = [];
    const ausn = reg.startsWith("ausn"); // РСВ и «травматизм» в ЕФС-1 не сдают
    for (let i = 1; i <= 12; i++) pay.push(payrollMonth(staff, year, i, s));
    out.payroll = pay;
    for (let i = 1; i <= 12; i++) {
      const y2 = i === 12 ? year + 1 : year;
      const m2 = i === 12 ? 1 : i + 1;
      const p = pay[i - 1];
      if (!ausn) ev(`${y2}-${pad(m2)}-25`, `НДФЛ и взносы за ${pad(i)}.${year}; персонифицированные сведения в ФНС`, null, "notice");
      ev(`${y2}-${pad(m2)}-28`, ausn ? `НДФЛ за ${pad(i)}.${year} (обычно перечисляет банк)` : `НДФЛ и страховые взносы за ${pad(i)}.${year}`, p.ndfl + p.contrib, "pay");
      ev(`${y2}-${pad(m2)}-15`, `Взносы «на травматизм» в СФР за ${pad(i)}.${year}`, p.injury, "pay");
    }
    for (let q = 1; q <= 4 && !ausn; q++) {
      const y2 = q === 4 ? year + 1 : year;
      const m0 = q === 4 ? 1 : q * 3 + 1;
      ev(`${y2}-${pad(m0)}-25`, `РСВ (расчёт по страховым взносам) за ${q === 4 ? "год" : `${q} кв.`}`, null, "report");
      ev(`${y2}-${pad(m0)}-25`, `ЕФС-1 в СФР (травматизм) за ${q === 4 ? "год" : `${q} кв.`}`, null, "report");
      ev(q === 4 ? `${year + 1}-02-25` : `${y2}-${pad(m0)}-25`, `6-НДФЛ за ${q === 4 ? "год" : `${q} кв.`}`, null, "report");
    }
    ev(`${year + 1}-01-26`, `ЕФС-1 в СФР: стаж работников за ${year}`, null, "report");
    out.totals.payroll = pay.reduce((a, p) => ({ gross: r2(a.gross + p.gross), ndfl: r2(a.ndfl + p.ndfl), contrib: r2(a.contrib + p.contrib), injury: r2(a.injury + p.injury) }), { gross: 0, ndfl: 0, contrib: 0, injury: 0 });
  }
  if ((reg === "usn6" || reg === "usn15") && totalIncomeAll > R.usnLimit) out.warnings.push(`Доход за год больше ${(R.usnLimit / 1e6).toFixed(1)} млн ₽ — право на УСН теряется, переход на общую систему.`);
  if (reg === "osno") out.warnings.push("На общей системе нужны книги покупок и продаж и вычеты НДС — здесь только оценка, сверьте с бухгалтером.");
  out.events.sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
  out.events = out.events.map((e) => ({ ...e, past: today ? e.date < today : false }));
  out.totals = {
    ...(out.totals || {}),
    income: r2(cumIncome), expenses: r2(cumExp), tax: r2(liability), paid: r2(cumPaid), overpaid: r2(Math.max(0, cumPaid - liability)), vat: r2(out.quarters.reduce((a, q) => a + q.vat, 0)),
    ipContrib: yearContrib, vatRate, vatFrom: vatFrom <= 12 ? vatFrom : null,
  };
  return out;
}
const vatOfSum = (vatOf, upTo) => { let s = 0; for (let i = 1; i <= upTo; i++) s += vatOf(i); return s; };

/**
 * Значения строк декларации по УСН (форма КНД 1152017) из расчёта taxYear.
 * Возвращает [[раздел, строка, что это, значение]] — их переносят в декларацию
 * в личном кабинете налогоплательщика («Заполнить онлайн») или в программу оператора ЭДО.
 */
function usnDeclaration(r, settings = {}) {
  const rows = [];
  const Q = r.quarters || [];
  const L = (sec, line, what, v) => rows.push([sec, line, what, v == null ? "" : Math.round(num(v))]);
  const pays = Q.map((q) => q.liability || 0);
  const due = (i) => pays[i] - (i ? pays[i - 1] : 0);
  if (r.regime === "usn6") {
    L("2.1.1", "101", "Признак: 1 — есть работники, 2 — нет", settings.employees || (settings.staff || []).length ? 1 : 2);
    ["110", "111", "112", "113"].forEach((l, i) => L("2.1.1", l, `Доходы нарастающим итогом: ${["1 кв.", "полугодие", "9 мес.", "год"][i]}`, Q[i] && Q[i].decl.income));
    ["120", "121", "122", "123"].forEach((l, i) => L("2.1.1", l, `Ставка, %: ${["1 кв.", "полугодие", "9 мес.", "год"][i]}`, settings.rate));
    ["130", "131", "132", "133"].forEach((l, i) => L("2.1.1", l, `Исчисленный налог: ${["1 кв.", "полугодие", "9 мес.", "год"][i]}`, Q[i] && Q[i].decl.gross));
    ["140", "141", "142", "143"].forEach((l, i) => L("2.1.1", l, `Взносы, уменьшающие налог: ${["1 кв.", "полугодие", "9 мес.", "год"][i]}`, Q[i] && Q[i].decl.cut));
    L("1.1", "020", "Аванс к уплате за 1 кв.", Math.max(0, due(0)));
    L("1.1", "040", "Аванс к уплате за полугодие", Math.max(0, due(1)));
    L("1.1", "050", "Аванс к уменьшению за полугодие", Math.max(0, -due(1)));
    L("1.1", "070", "Аванс к уплате за 9 мес.", Math.max(0, due(2)));
    L("1.1", "080", "Аванс к уменьшению за 9 мес.", Math.max(0, -due(2)));
    L("1.1", "100", "Налог к доплате за год", Math.max(0, due(3)));
    L("1.1", "110", "Налог к уменьшению за год", Math.max(0, -due(3)));
  } else if (r.regime === "usn15") {
    const per = ["1 кв.", "полугодие", "9 мес.", "год"];
    ["210", "211", "212", "213"].forEach((l, i) => L("2.2", l, `Доходы: ${per[i]}`, Q[i] && Q[i].decl.income));
    ["220", "221", "222", "223"].forEach((l, i) => L("2.2", l, `Расходы: ${per[i]}`, Q[i] && Q[i].decl.expenses));
    ["240", "241", "242", "243"].forEach((l, i) => L("2.2", l, `Налоговая база: ${per[i]}`, Q[i] && Q[i].decl.base));
    ["260", "261", "262", "263"].forEach((l, i) => L("2.2", l, `Ставка, %: ${per[i]}`, settings.rate));
    ["270", "271", "272", "273"].forEach((l, i) => L("2.2", l, `Исчисленный налог: ${per[i]}`, Q[i] && Q[i].decl.gross));
    L("2.2", "280", "Минимальный налог (1 % доходов)", Q[3] && Q[3].decl.min);
    L("1.2", "020", "Аванс к уплате за 1 кв.", Math.max(0, due(0)));
    L("1.2", "040", "Аванс к уплате за полугодие", Math.max(0, due(1)));
    L("1.2", "050", "Аванс к уменьшению за полугодие", Math.max(0, -due(1)));
    L("1.2", "070", "Аванс к уплате за 9 мес.", Math.max(0, due(2)));
    L("1.2", "080", "Аванс к уменьшению за 9 мес.", Math.max(0, -due(2)));
    const minTax = Q[3] && Q[3].decl.min > Q[3].decl.gross;
    L("1.2", "100", "Налог к доплате за год", minTax ? 0 : Math.max(0, due(3)));
    L("1.2", "110", "Налог к уменьшению за год", minTax ? 0 : Math.max(0, -due(3)));
    L("1.2", "120", "Минимальный налог к уплате", minTax ? Math.max(0, Q[3].decl.min - pays[2]) : 0);
  }
  return rows;
}

/** Ближайшие сроки для напоминания: события за `days` дней до даты (и в сам день). */
function dueSoon(events, today, days = 5) {
  const lim = addDaysYmd(today, days);
  return (events || []).filter((e) => e.date >= today && e.date <= lim);
}

function createTaxes(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, finance, ownerAlert = null, onSettings = null, now = () => Date.now() } = deps;
  const { Timestamp } = admin.firestore;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const cache = new Map(); // `${tid}|${ym}` → {at, val}
  const papersBusy = new Set();

  async function settingsOf(tid) {
    const s = await tenant(tid).collection("taxSettings").doc("main").get().catch(() => null);
    return s && s.exists ? { ...cleanSettingsSafe(s.data()), configuredAt: s.data().updatedAt ? 1 : 0 } : { regime: "", form: "ip", rate: 0, vatMode: "auto", prevYearIncome: 0, employees: false, ipQuarterly: true, otherIncome: 0, psn: null };
  }
  function cleanSettingsSafe(d) { try { return cleanSettings(d); } catch (_) { return cleanSettings({ ...d, psn: null }); } }

  /** Данные месяца для налога: доход (деньги от гостей) и расходы. */
  async function monthFor(tid, ym, curYm, official = false) {
    const key = `${tid}|${ym}|${official ? 1 : 0}`;
    const ttl = ym >= curYm ? 10 * 60e3 : 12 * 3600e3;
    const hit = cache.get(key);
    if (hit && now() - hit.at < ttl) return hit.val;
    let val = { ym, income: 0, expenses: 0, payroll: 0 };
    if (ym <= curYm) {
      const md = await finance.monthData(tid, ym);
      const c = md.sum.cash;
      const bank = md.bank || { loaded: false, taxIncome: 0, taxExpense: 0 };
      // УСН — кассовый метод: деньги, которые пришли (касса, карта, онлайн, агрегаторы),
      // минус то, что вернули гостям, плюс прочие доходы на расчётный счёт из выписки.
      // Расходы — зарплата, комиссия банка, выплаты из кассы, расходы заведения и
      // оплаты по выписке; без выписки — закупки по накладным (оценка).
      val = {
        ym,
        income: r2(c.in.cash + c.in.card + c.in.online + c.in.aggregator - c.out.cashRefunds + bank.taxIncome),
        // Официальные оклады вписаны — зарплата считается по ним (в taxYear), выплаты из кассы не берём.
        expenses: r2((bank.loaded ? bank.taxExpense - (official ? bank.salary || 0 : 0) : c.out.purchases) + (official ? 0 : c.out.salary) + c.out.acquiring + num(c.out.aggregatorFee) + c.out.expenses + c.out.cashPayouts),
        payroll: r2(num(md.payrollTaxes)),
        bank: bank.loaded,
      };
    }
    cache.set(key, { at: now(), val });
    if (cache.size > 2000) cache.delete(cache.keys().next().value);
    return val;
  }

  function todayIn(tz) {
    return new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(now()));
  }

  async function report(tid, year) {
    const st = await settingsOf(tid);
    const { venueTz } = require("./accounting-mail");
    const tz = await venueTz(db, tid);
    const today = todayIn(tz);
    const curYm = today.slice(0, 7);
    const months = [];
    if (st.regime) for (let i = 1; i <= 12; i++) months.push(await monthFor(tid, `${year}-${pad(i)}`, curYm, (st.staff || []).length > 0));
    const r = taxYear({ settings: st, months, year, today });
    return { ...r, settings: st, regimes: Object.entries(REGIMES).map(([id, x]) => ({ id, name: x.name, rate: x.rate, min: x.min, max: x.max })), rules: rulesFor(year), today, months };
  }

  /** КУДиР (раздел I) за год: доходы по дням из кассы и выписки; расходы — для УСН 15 %. */
  async function kudir(tid, year) {
    const st = await settingsOf(tid);
    const { venueTz } = require("./accounting-mail");
    const { CATS } = require("./bank");
    const tz = await venueTz(db, tid);
    const today = todayIn(tz);
    const dayOf = (v) => { const ms = v && typeof v.toMillis === "function" ? v.toMillis() : v instanceof Date ? v.getTime() : num(v); return ms ? new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(ms)) : ""; };
    const share = st.psn && st.regime !== "psn" ? 1 - num(st.psn.share) / 100 : st.regime === "psn" ? 0 : 1;
    const withExp = st.regime === "usn15" || st.regime === "ausn20" || st.regime === "osno";
    const official = (st.staff || []).length > 0;
    const rows = [];
    const add = (date, doc, text, income, expense) => { if (Math.abs(num(income)) >= 0.01 || Math.abs(num(expense)) >= 0.01) rows.push({ date, doc, text, income: r2(income), expense: r2(expense) }); };
    for (let m = 1; m <= 12; m++) {
      const ym = `${year}-${pad(m)}`;
      if (ym > today.slice(0, 7)) break;
      const md = await finance.monthData(tid, ym);
      const last = `${ym}-${pad(md.days)}`;
      const byDay = {};
      for (const x of (md.data.sessions || []).filter((x) => x.status === "closed" && !x.closedWithoutPayment && x.training !== true)) {
        const d = dayOf(x.closedAt);
        if (!d) continue;
        byDay[d] = (byDay[d] || 0) + num(x.paymentCash) + num(x.paymentCard) + num(x.paymentTerminal) + num(x.paymentOnline) + num(x.paymentAggregator);
      }
      for (const [d, v] of Object.entries(byDay).sort()) add(d, `Сводка смен кассы за ${d.split("-").reverse().join(".")}`, "Выручка: наличные, карта, онлайн, агрегаторы", v * share, 0);
      for (const o of (md.cashOps || []).filter((o) => o && o.cancelled !== true)) {
        const d = dayOf(o.createdAt);
        if (o.type === "refund") add(d, "Чек возврата", "Возврат денег покупателю", -num(o.amount) * share, 0);
        else if (o.type === "payout" && withExp) add(d, "Расходный кассовый ордер", `Выплата из кассы${o.comment ? `: ${String(o.comment).slice(0, 60)}` : ""}`, 0, num(o.amount));
      }
      const bankOps = (await tenant(tid).collection("bankOps").where("ym", "==", ym).get().catch(() => ({ docs: [] }))).docs.map((d) => d.data());
      for (const o of bankOps.sort((a, b) => (a.date < b.date ? -1 : 1))) {
        const c = CATS[o.category] || {};
        const doc = `Выписка банка, п/п № ${o.number || "—"} от ${o.date.split("-").reverse().join(".")}`;
        if (c.taxIncome) add(o.date, doc, `${c.name}: ${o.who || ""}`.slice(0, 120), o.amount, 0);
        if (withExp && c.taxExpense && !(official && o.category === "salary") && !c.fin) add(o.date, doc, `${c.name}: ${o.who || ""}`.slice(0, 120), 0, o.amount);
        if (withExp && c.taxRefund) add(o.date, doc, `Возврат от поставщика: ${o.who || ""}`, 0, -o.amount);
      }
      if (withExp) {
        for (const e of md.expenses || []) add(e.on, "Расход заведения", `${e.category || "Расход"}${e.title ? `: ${e.title}` : ""}`, 0, num(e.amount));
        // Расходы со статьёй «Прибыли и денег», которых нет среди внесённых вручную, — из выписки.
        const used = new Set();
        for (const o of bankOps) {
          const c = CATS[o.category] || {};
          if (!c.fin || !c.taxExpense) continue;
          const k = (md.expenses || []).findIndex((e, i) => !used.has(i) && (e.category || "Прочее") === c.fin && Math.abs(num(e.amount) - o.amount) <= 1);
          if (k >= 0) { used.add(k); continue; }
          add(o.date, `Выписка банка, п/п № ${o.number || "—"}`, `${c.name}: ${o.who || ""}`.slice(0, 120), 0, o.amount);
        }
        if (!bankOps.length && md.sum.cash.out.purchases > 0) add(last, "Накладные поставщиков за месяц", "Закупки (по приходам склада; загрузите выписку банка — будет по оплатам)", 0, md.sum.cash.out.purchases);
        if (md.sum.cash.out.acquiring > 0) add(last, "Отчёт банка по эквайрингу", "Комиссия банка за эквайринг", 0, md.sum.cash.out.acquiring);
        if (md.sum.cash.out.aggregatorFee > 0) add(last, "Отчёты агрегаторов доставки", "Комиссия агрегаторов", 0, md.sum.cash.out.aggregatorFee);
        if (official && md.payroll) add(last, "Расчётная ведомость", `Зарплата по окладам и взносы (${md.payroll.people} чел.)`, 0, md.payroll.gross + md.payroll.contrib + md.payroll.injury);
        else if (md.sum.cash.out.salary > 0) add(last, "Ведомость выплат", "Зарплата, выданная из кассы", 0, md.sum.cash.out.salary);
      }
    }
    rows.sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
    return { year, regime: st.regime, withExpenses: withExp, rows, psnShare: share < 1 ? Math.round((1 - share) * 100) : 0 };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "accountant"]);
    const action = String(body.action || "get");
    const year = Number(body.year) >= 2025 && Number(body.year) <= 2100 ? Math.round(Number(body.year)) : new Date(now()).getUTCFullYear();
    if (action === "people") {
      // Кого показать в окладах тому, кто не видит карточек сотрудников (бухгалтер).
      const list = await tenant(tid).collection("employees").get();
      return sendJson(res, 200, { people: list.docs.map((d) => ({ id: d.id, active: d.data().active !== false, name: String(d.data().name || "") })) });
    }
    if (action === "settings") {
      let s;
      try { s = cleanSettings(body.settings || {}); } catch (e) { throw new HttpError(400, e.message); }
      if (!s.regime) throw new HttpError(400, "Выберите систему налогообложения");
      await tenant(tid).collection("taxSettings").doc("main").set({ ...s, updatedAt: Timestamp.fromMillis(now()), updatedBy: decoded.uid });
      // «Бухгалтерия» берёт систему и ставку отсюда — одна настройка на всё.
      const LED = { usn6: "usn6", usn15: "usn15", ausn8: "usn6", ausn20: "usn15", osno: "osno", psn: "psn" };
      const ledRate = s.regime === "psn" ? 0 : s.regime === "osno" ? (s.form === "ooo" ? 25 : 13) : s.rate;
      await tenant(tid).collection("ledgerSettings").doc("main").set({ tax: { system: LED[s.regime] || "none", ratePct: ledRate } }, { merge: true });
      invalidate(tid);
      if (typeof onSettings === "function") { try { onSettings(tid); } catch (_) { /* не мешаем ответу */ } }
    } else if (action === "papers") {
      // Бумаги за год: КУДиР, строки декларации УСН, итоги зарплаты для 6-НДФЛ и РСВ.
      // Тяжёлый расчёт (год данных) — не больше одного за раз на заведение.
      if (papersBusy.has(tid)) throw new HttpError(429, "Бумаги уже собираются — подождите минуту");
      papersBusy.add(tid);
      try {
        const r = await report(tid, year);
        return sendJson(res, 200, { year, regime: r.regime, regimeName: r.regimeName, kudir: await kudir(tid, year), declaration: usnDeclaration(r, r.settings), quarters: r.quarters, payroll: r.payroll || null, totals: r.totals });
      } finally { papersBusy.delete(tid); }
    } else if (action !== "get") throw new HttpError(400, "Неизвестное действие");
    sendJson(res, 200, await report(tid, year));
  }

  /** Раз в день: сроки через 5 дней и сегодня — владельцу в бот, каждое событие один раз на каждый из двух шагов. */
  async function remindAll() {
    if (typeof ownerAlert !== "function") return 0;
    const tenants = await db().collection("tenants").where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const t of tenants.docs) {
      const tid = t.id;
      if (t.data().demo === true || t.data().isDemo === true) continue;
      try {
        const sd = await tenant(tid).collection("taxSettings").doc("main").get();
        if (!sd.exists || !sd.data().regime) continue;
        const r = await report(tid, new Date(now()).getUTCFullYear());
        const stRef = db().collection("taxState").doc(tid);
        const sent = ((await stRef.get()).data() || {}).sent || {};
        const fresh = {};
        for (const e of dueSoon(r.events, r.today, 5)) {
          const step = e.date === r.today ? "day" : "soon";
          const key = `${e.date}|${e.title}|${step}`.slice(0, 200);
          if (sent[key]) continue;
          const sum = e.amount ? ` — ${e.amount.toLocaleString("ru-RU")} ₽` : "";
          await ownerAlert(tid, `🧾 ${step === "day" ? "Сегодня последний день" : `Срок ${e.date.split("-").reverse().join(".")}`}: ${e.title}${sum}. Кабинет · «Бухгалтерия» → «Налоги и календарь».`);
          fresh[key] = now();
          n++;
        }
        if (Object.keys(fresh).length) {
          const keep = Object.fromEntries(Object.entries({ ...sent, ...fresh }).sort((a, b) => b[1] - a[1]).slice(0, 200));
          await stRef.set({ sent: keep }, { merge: false });
        }
      } catch (e) {
        console.error(`saas-gateway: налоги ${tid}:`, e.message || e);
      }
    }
    return n;
  }

  /** Сбросить расчёт месяцев заведения (новая выписка, новые настройки). */
  function invalidate(tid) { for (const k of [...cache.keys()]) if (k.startsWith(`${tid}|`)) cache.delete(k); }

  return { handle, report, remindAll, settingsOf, invalidate, _cache: cache };
}

module.exports = { createTaxes, taxYear, payrollMonth, usnDeclaration, cleanSettings, ipContributions, usnVatRate, workday, dueSoon, REGIMES, RULES, rulesFor };
