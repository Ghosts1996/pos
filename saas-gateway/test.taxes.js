"use strict";
// Налоги без бухгалтера (taxes.js): УСН 6 % и 15 %, взносы ИП, НДС на УСН, АУСН, патент, календарь.
const assert = require("assert");
const T = require("./taxes");

const near = (a, b, msg) => assert.ok(Math.abs(a - b) < 1, `${msg}: ${a} ≠ ${b}`);
const flat = (income, expenses = 0, payroll = 0) => Array.from({ length: 12 }, (_, i) => ({ ym: `2026-${String(i + 1).padStart(2, "0")}`, income, expenses, payroll }));

// Взносы ИП 2026: 57 390 + 1 % свыше 300 000, не больше 321 818.
near(T.ipContributions(2026, 1200000).total, 57390 + 9000, "взносы ИП при 1,2 млн");
near(T.ipContributions(2026, 1e9).onePct, 321818, "потолок 1 %");
near(T.ipContributions(2026, 200000).onePct, 0, "до 300 тыс. — без 1 %");

// Выходной → понедельник: 25.04.2026 — суббота.
assert.equal(T.workday("2026-04-25"), "2026-04-27");
assert.equal(T.workday("2026-04-28"), "2026-04-28");

// Настройки: ставка в пределах режима, патент без дат — ошибка.
assert.equal(T.cleanSettings({ regime: "usn6", rate: 10 }).rate, 6);
assert.equal(T.cleanSettings({ regime: "usn6", rate: 0.2 }).rate, 1);
assert.equal(T.cleanSettings({ regime: "usn15" }).rate, 15);
assert.equal(T.cleanSettings({ regime: "evil" }).regime, "");
assert.equal(T.cleanSettings({ regime: "usn6", prevYearIncome: -5 }).prevYearIncome, 0);
assert.throws(() => T.cleanSettings({ regime: "usn6", psn: { cost: 50000 } }), /даты/);

// ИП на УСН 6 % без работников, 100 000 ₽ в месяц: налог за год 72 000 − взносы (57 390 + 9 000).
let r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ip" }), months: flat(100000), year: 2026, today: "2026-01-10" });
near(r.totals.income, 1200000, "доход");
near(r.totals.tax, 72000 - 66390, "УСН 6 % минус взносы");
near(r.quarters[0].tax, 18000 - 57390 / 4, "аванс 1 кв.: 6 % минус четверть фиксированных взносов");
near(r.quarters[3].tax, 0, "за год доплачивать не нужно");
near(r.totals.overpaid, 3 * (18000 - 57390 / 4) - 5610, "переплата авансов");
assert.ok(r.warnings.some((w) => /переплата/.test(w)));
assert.equal(r.totals.vatRate, 0, "доход прошлого года не указан — НДС нет");
assert.ok(r.events.some((e) => e.title.startsWith("Декларация по УСН") && e.date === "2027-04-26"), "декларация ИП 25.04.2027 (вс → пн)");
assert.ok(r.events.some((e) => /1 % с дохода/.test(e.title) && e.date === "2027-07-01"));

// С работниками налог уменьшается не больше чем наполовину.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ip", employees: true }), months: flat(100000, 0, 20000), year: 2026, today: "2026-01-10" });
near(r.totals.tax, 36000, "уменьшение до 50 %");

// ООО на УСН 15 %: (доходы − расходы) × 15 %; минимальный налог 1 %.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn15", form: "ooo" }), months: flat(500000, 300000), year: 2026, today: "2026-01-10" });
near(r.totals.tax, (6e6 - 3.6e6) * 0.15, "УСН 15 %");
assert.ok(r.events.some((e) => e.title === "Налог по УСН за 2026 год" && e.date === "2027-03-29"), "ООО — до 28 марта (вс → пн)");
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn15", form: "ooo" }), months: flat(500000, 499000), year: 2026, today: "2026-01-10" });
near(r.totals.tax, 60000, "минимальный налог 1 %");

// НДС на УСН: прошлый год 30 млн → 5 %, налог УСН — с дохода без НДС.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ooo", prevYearIncome: 30e6 }), months: flat(2.1e6), year: 2026, today: "2026-01-10" });
assert.equal(r.totals.vatRate, 5);
near(r.totals.vat, (25.2e6 * 5) / 105, "НДС 5 % в цене");
assert.equal(r.events.filter((e) => /^НДС за 1 кв\./.test(e.title)).length, 3, "НДС тремя платежами");
// Превысили 20 млн в этом году — НДС со следующего месяца.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ip", prevYearIncome: 5e6 }), months: flat(3e6), year: 2026, today: "2026-01-10" });
assert.equal(r.totals.vatFrom, 8, "21 млн к июлю — НДС с августа");
assert.ok(r.warnings.some((w) => /НДС 5 %/.test(w)));

// АУСН 8 %: взносов за себя нет, платёж до 25 числа следующего месяца.
r = T.taxYear({ settings: T.cleanSettings({ regime: "ausn8", form: "ip" }), months: flat(100000), year: 2026, today: "2026-01-10" });
near(r.totals.tax, 96000, "АУСН 8 %");
assert.equal(r.totals.ipContrib.total, 0);
assert.equal(r.events.filter((e) => /^АУСН/.test(e.title)).length, 12);
// Работники на АУСН: страховых взносов нет, «травматизм» — 2 959 ₽ за год, РСВ не сдают.
r = T.taxYear({ settings: T.cleanSettings({ regime: "ausn20", form: "ip", staff: [{ id: "a", salary: 50000 }, { id: "b", salary: 50000 }] }), months: flat(300000), year: 2026, today: "2026-01-10" });
assert.equal(r.totals.payroll.contrib, 0);
assert.equal(r.totals.payroll.injury, 2959);
assert.equal(r.payroll[0].injury, 246.5);
near(r.totals.payroll.ndfl, 156000, "НДФЛ как у всех");
assert.ok(!r.events.some((e) => /РСВ|страховые взносы|травматизм\) за/.test(e.title)));

// 1 % взносов ИП: «доходы минус расходы» — с разницы, патент — с возможного дохода (стоимость / 6 %).
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn15", form: "ip" }), months: flat(500000, 400000), year: 2026, today: "2026-01-10" });
near(r.totals.ipContrib.onePct, 9000, "1 % с 1,2 млн, а не с 6 млн");
r = T.taxYear({ settings: T.cleanSettings({ regime: "psn", form: "ip", psn: { cost: 60000, from: "2026-01-01", to: "2026-12-31" } }), months: flat(1e6), year: 2026, today: "2026-01-10" });
near(r.totals.ipContrib.onePct, 7000, "возможный доход 1 млн, а не выручка 12 млн");

// Патент на год: 1/3 за 90 дней, остальное — до конца; часть выручки под патентом.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ip", psn: { cost: 90000, from: "2026-01-01", to: "2026-12-31", share: 50 } }), months: flat(100000), year: 2026, today: "2026-01-10" });
near(r.totals.income, 600000, "под УСН — половина выручки");
assert.ok(r.events.some((e) => e.title === "Патент — 1/3 стоимости" && e.amount === 30000));
// Только патент.
r = T.taxYear({ settings: T.cleanSettings({ regime: "psn", form: "ip", psn: { cost: 60000, from: "2026-01-01", to: "2026-06-30" } }), months: flat(100000), year: 2026, today: "2026-01-10" });
assert.ok(r.events.some((e) => e.title === "Патент — оплата полностью" && e.amount === 60000));
near(r.totals.tax, 0, "УСН нет");

// Зарплата по окладам: МСП-общепит — 30 % до 1,5 МРОТ (40 639,50) и 15 % сверх; НДФЛ 13 %.
let pm = T.payrollMonth([{ id: "e1", salary: 60000 }], 2026, 1, { msp: true, injuryPct: 0.2 });
near(pm.ndfl, 7800, "НДФЛ 13 %");
near(pm.contrib, 40639.5 * 0.3 + (60000 - 40639.5) * 0.15, "взносы МСП");
near(pm.injury, 120, "травматизм 0,2 %");
pm = T.payrollMonth([{ id: "e1", salary: 300000 }], 2026, 11, { msp: false });
near(pm.ndfl, (2.4e6 - 3e6 > 0 ? 0 : 0) + 300000 * 0.15, "свыше 2,4 млн за год — 15 %");
near(pm.contrib, 300000 * 0.151, "не МСП: сверх предельной базы 15,1 %");
// Работники в календаре, взносы уменьшают УСН 6 % (до 50 %), зарплата — в расходах УСН 15 %.
r = T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ooo", staff: [{ id: "e1", salary: 50000 }, { id: "../x", salary: 1 }] }), months: flat(400000), year: 2026, today: "2026-01-10" });
assert.equal(r.settings, undefined);
assert.ok(r.events.some((e) => /^6-НДФЛ за год/.test(e.title) && e.date === "2027-02-25"));
assert.ok(r.events.some((e) => /^РСВ/.test(e.title)));
near(r.totals.payroll.gross, 600000, "оклад за год");
assert.equal(T.cleanSettings({ staff: [{ id: "../x", salary: 5 }, { id: "e1", salary: -1 }] }).staff.length, 0, "плохие строки отброшены");
// Декларация УСН 6 %: строки 110–143, 020–110.
let decl = T.usnDeclaration(T.taxYear({ settings: T.cleanSettings({ regime: "usn6", form: "ip" }), months: flat(100000), year: 2026, today: "2026-01-10" }), { regime: "usn6", rate: 6 });
const line = (rows, sec, l) => (rows.find((x) => x[0] === sec && x[1] === l) || [])[3];
assert.equal(line(decl, "2.1.1", "113"), 1200000);
assert.equal(line(decl, "2.1.1", "133"), 72000);
assert.equal(line(decl, "2.1.1", "143"), 66390);
assert.equal(line(decl, "1.1", "100"), 0);
assert.equal(line(decl, "1.1", "110"), Math.round(3 * (18000 - 57390 / 4) - 5610), "к уменьшению за год — переплата авансов");
// УСН 15 %: минимальный налог в строке 120.
decl = T.usnDeclaration(T.taxYear({ settings: T.cleanSettings({ regime: "usn15", form: "ooo" }), months: flat(500000, 499000), year: 2026, today: "2026-01-10" }), { regime: "usn15", rate: 15 });
assert.equal(line(decl, "2.2", "280"), 60000);
assert.ok(line(decl, "1.2", "120") > 0, "минимальный налог к уплате");

// Без системы налогообложения — просим выбрать.
r = T.taxYear({ settings: {}, months: [], year: 2026 });
assert.ok(r.warnings[0].includes("Выберите"));

// Ближайшие сроки — за 5 дней.
assert.equal(T.dueSoon([{ date: "2026-04-28" }, { date: "2026-05-10" }], "2026-04-25").length, 1);

// ---- Сервер: права, настройки, расчёт по данным кассы, напоминания в бот.
(async () => {
  const admin = require("firebase-admin");
  const { createLocalDb } = require("./local-db");
  const { HttpError } = require("./test-helpers");
  const F = require("./finance");
  const store = createLocalDb({ admin });
  let clock = Date.UTC(2026, 3, 23, 9); // 23 апреля 2026
  const roles = { t1_owner: "owner", t1_mgr: "manager", t2_owner: "owner" };
  const base = {
    db: () => store, admin, now: () => clock, HttpError,
    verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
    sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
    requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  };
  const alerts = [];
  const taxes = T.createTaxes({ ...base, finance: F.createFinance(base), ownerAlert: async (tid, text) => { alerts.push({ tid, text }); return true; } });
  const call = async (uid, body, tid = "t1") => {
    const res = {};
    try { await taxes.handle({ uid, body: { tenantId: tid, ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; }
    return res;
  };
  const t = store.collection("tenants").doc("t1");
  await t.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  await store.collection("tenants").doc("t2").set({ name: "Чужое", status: "active" });
  const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  await t.collection("sessions").doc("s1").set({ status: "closed", closedAt: ts(Date.UTC(2026, 0, 15, 9)), orderItems: [{ name: "Ужин", price: 300000, qty: 1 }], paymentCard: 300000 });
  await t.collection("sessions").doc("s2").set({ status: "closed", closedAt: ts(Date.UTC(2026, 1, 15, 9)), training: true, orderItems: [{ name: "Учебный", price: 999999, qty: 1 }], paymentCash: 999999 });

  assert.equal((await call("mgr", {})).code, 403, "управляющему — нельзя");
  assert.equal((await call("owner", {}, "t2")).code, 200, "своё заведение — можно");
  assert.equal((await call("t2owner", {}, "t1")).code, 403, "чужое заведение — нельзя");
  assert.equal((await call("owner", {}, "../x")).code, 400);
  let r = await call("owner", {});
  assert.equal(r.code, 200);
  assert.equal(r.body.regime, "", "без настроек — просим выбрать");
  assert.equal((await call("owner", { action: "settings", settings: { regime: "" } })).code, 400);
  assert.equal((await call("owner", { action: "settings", settings: { regime: "usn6", psn: { cost: 1 } } })).code, 400);
  r = await call("owner", { action: "settings", settings: { regime: "usn6", form: "ip", rate: 6, extra: "<script>" } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.settings.extra, undefined, "лишние поля не сохраняются");
  near(r.body.quarters[0].income, 300000, "доход 1 кв. — оплаченный чек, без учебного");
  near(r.body.quarters[0].tax, 18000 - 57390 / 4, "аванс 1 кв.");
  const led = (await store.collection("tenants").doc("t1").collection("ledgerSettings").doc("main").get()).data();
  assert.deepEqual(led.tax, { system: "usn6", ratePct: 6 }, "бухгалтерия берёт систему из налогов");
  const pp = await call("owner", { action: "papers" });
  assert.equal(pp.code, 200, JSON.stringify(pp.body));
  assert.equal(pp.body.kudir.rows.length, 1, "КУДиР: одна строка — выручка 15.01");
  assert.equal(pp.body.kudir.rows[0].income, 300000);
  assert.equal(pp.body.kudir.rows[0].date, "2026-01-15");
  assert.ok(pp.body.declaration.some((x) => x[1] === "110" && x[3] === 300000));
  // 23 апреля: через 2 дня уведомление (25.04 — суббота → 27.04), 28.04 — аванс.
  assert.equal(await taxes.remindAll(), 2);
  assert.ok(alerts.every((a) => a.tid === "t1" && /Налоги и календарь/.test(a.text)));
  assert.equal(await taxes.remindAll(), 0, "второй раз то же не шлём");
  clock = Date.UTC(2026, 3, 28, 9);
  taxes._cache.clear();
  assert.equal(await taxes.remindAll(), 1, "в последний день — ещё раз");
  assert.ok(/Сегодня последний день/.test(alerts[alerts.length - 1].text));
  console.log("taxes: все проверки прошли");
})().catch((e) => { console.error(e); process.exit(1); });
