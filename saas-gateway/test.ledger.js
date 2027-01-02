"use strict";
// Бухгалтерия (ledger.js): проводки из данных кассы, двойная запись (дебет =
// кредит), закрытие месяца, ОСВ, баланс сходится, движение денег, косвенные
// затраты по цехам, второе юрлицо, ручные проводки, закрытый период, права,
// проводки из внешней системы без повторов, сводный отчёт сети.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const F = require("./finance");
const L = require("./ledger");

const TID = "t1";
const TID2 = "t2";
const store = createLocalDb({ admin });
const clock = Date.UTC(2026, 11, 20, 9);
const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager", [`${TID2}_owner`]: "owner" };
const chainRoles = { "ch1_owner": "owner" };
const base = {
  db: () => store, admin, now: () => clock, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  requireChainRole: async (cid, uid, r) => { if (!r.includes(chainRoles[`${cid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
};
const fin = F.createFinance(base);
const led = L.createLedger({ ...base, finance: fin });
const call = async (uid, body, tid = TID) => {
  const res = {};
  try { await led.handle({ uid, body: { tenantId: tid, ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; }
  return res;
};
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const msk = (m, d, h = 12) => Date.UTC(2026, m - 1, d, h - 3);
const near = (a, b, msg) => assert.ok(Math.abs(a - b) < 0.011, `${msg}: ${a} ≠ ${b}`);
const balanced = (ps, msg) => {
  // Каждая проводка — дебет и кредит на одну сумму; обороты по всем счетам равны.
  for (const p of ps) assert.ok(p.amount > 0 && p.debit !== p.credit && L.validAcc(p.debit) && L.validAcc(p.credit), `${msg}: ${JSON.stringify(p)}`);
};

(async () => {
  // ---- чистые функции
  assert.equal(L.lastDay("2026-02"), "2026-02-28");
  assert.equal(L.addMonths("2026-12", 1), "2027-01");
  assert.deepEqual(L.monthList("2026-11", "2027-01"), ["2026-11", "2026-12", "2027-01"]);
  assert.deepEqual(L.spread(100, { a: 1, b: 2 }), { a: 33.33, b: 66.67 });
  assert.equal(L.validAcc("90.01"), true);
  assert.equal(L.validAcc("13"), false);
  assert.equal(L.validAcc("90.1"), false);
  assert.throws(() => L.cleanEntry({ date: "2026-12-01", debit: "51", credit: "51", amount: 10 }), /разными/);
  assert.throws(() => L.cleanEntry({ date: "2026-12-01", debit: "51", credit: "60", amount: -1 }), /больше нуля/);
  assert.throws(() => L.cleanEntry({ date: "2026-13-01", debit: "51", credit: "60", amount: 1 }), /дату/);
  assert.equal(L.cleanEntry({ date: "2026-12-01", debit: "60", credit: "51", amount: 10.005, text: "<b>x</b>" }).text, "bx/b");
  assert.equal(L.cashOpPosting({ type: "payout", comment: "Поставщику за овощи" }).debit, "60");
  assert.equal(L.cashOpPosting({ type: "payout", comment: "Аванс Ивану" }), null, "зарплата уже в выплатах");
  assert.equal(L.cashOpPosting({ type: "deposit", comment: "Депозит гостя" }).credit, "62.02");
  {
    // Предоплата банкета пришла и вернулась — следа не остаётся.
    const a = L.cashOpPosting({ type: "deposit", comment: "Предоплата банкета 05.01" }), b = L.cashOpPosting({ type: "payout", comment: "Возврат предоплаты гостю" });
    assert.deepEqual([a.debit, a.credit], [b.credit, b.debit]);
  }
  assert.equal(L.cashOpPosting({ type: "collection" }, "75").debit, "75");

  // Баланс сходится на произвольных сбалансированных проводках.
  const ps = [
    { debit: "51", credit: "80", amount: 100000 }, { debit: "10", credit: "60", amount: 30000 },
    { debit: "50", credit: "90.01", amount: 50000 }, { debit: "90.02", credit: "10", amount: 20000 },
    { debit: "44", credit: "70", amount: 15000 }, { debit: "62.01", credit: "90.01", amount: 3000 },
    { debit: "50", credit: "62.02", amount: 7000 },
  ];
  const closed = [...ps, ...L.closingPostings("2026-12", ps.map((p) => ({ ...p, entity: "1" })))];
  const tb = L.trialBalance([], closed);
  near(tb.totals.turnD, tb.totals.turnC, "обороты дебета = кредита");
  near(tb.totals.closeD, tb.totals.closeC, "сальдо дебета = кредита");
  const bs = L.balanceSheet(tb);
  assert.ok(bs.ok, JSON.stringify(bs));
  near(bs.totalAssets, 100000 + 30000 - 20000 + 50000 + 3000 + 7000, "актив");
  const cap = bs.liabilities.find((x) => /Капитал/.test(x.name)).amount;
  near(cap, 100000 + (53000 - 20000 - 15000), "капитал = уставный + прибыль");
  const pay = bs.liabilities.find((x) => /Кредиторская/.test(x.name)).amount;
  near(pay, 30000 + 15000 + 7000, "поставщики + зарплата + депозиты гостей не свёрнуты с долгом гостя");
  // Убыток уменьшает капитал (без «прочих активов»).
  const loss = [{ debit: "51", credit: "80", amount: 1000 }, { debit: "44", credit: "51", amount: 3000 }];
  const bsl = L.balanceSheet(L.trialBalance([], [...loss, ...L.closingPostings("2026-12", loss)]));
  assert.ok(bsl.ok);
  near(bsl.liabilities[0].amount, -2000, "капитал после убытка");
  // Движение денег: между кассой и счётом — не движение.
  const cf = L.cashFlow([{ debit: "50", credit: "90.01", amount: 100 }, { debit: "51", credit: "50", amount: 80 }, { debit: "60", credit: "51", amount: 30 }, { debit: "01", credit: "51", amount: 20 }], 10);
  near(cf.net, 50, "чистое движение");
  near(cf.closing, 60, "остаток денег");
  assert.equal(cf.lines.find((l) => l.id === "op_in").inflow, 100);
  assert.equal(cf.lines.find((l) => l.id === "inv").outflow, 20);
  // Косвенные затраты: сумма по цехам = общей.
  const al = L.allocate({ kitchen: 6000, bar: 3000, hookah: 1000 }, 3000, 1000.01, "revenue");
  near(al.rows.reduce((s, r) => s + r.overhead, 0), 1000.01, "косвенные распределены без потери копеек");
  near(al.rows.find((r) => r.centre === "kitchen").overhead, 600.01, "кухня — 60 %, копейка в самую большую");
  const eq = L.allocate({ kitchen: 6000, bar: 3000 }, 0, 1000, "equal");
  near(eq.rows.find((r) => r.centre === "bar").overhead, 500, "поровну");
  const man = L.allocate({ kitchen: 6000, bar: 3000 }, 0, 1000, "manual", { kitchen: 80, bar: 20 });
  near(man.rows.find((r) => r.centre === "bar").overhead, 200, "вручную");

  // ---- данные заведения
  const t = store.collection("tenants").doc(TID);
  await t.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow", chainId: "ch1" });
  await t.collection("settings").doc("integrations").set({ kassa2: { enabled: true, name: "ООО Бар", kinds: ["bar"] } });
  const S = t.collection("sessions");
  await S.doc("s1").set({ status: "closed", closedAt: ts(msk(12, 5)), orderItems: [{ name: "Стейк", price: 5000, qty: 2, kind: "kitchen" }], paymentCash: 10000, fiscalReceiptPrinted: true });
  await S.doc("s2").set({ status: "closed", closedAt: ts(msk(12, 6)), orderItems: [{ name: "Ужин", price: 15000, qty: 1, kind: "kitchen" }, { name: "Вино", price: 5000, qty: 1, kind: "bar" }], paymentCard: 20000 });
  await S.doc("s3").set({ status: "closed", closedAt: ts(msk(12, 6)), training: true, orderItems: [{ name: "Учебный", price: 999, qty: 1 }], paymentCash: 999 });
  await S.doc("s4").set({ status: "closed", closedAt: ts(msk(11, 28)), orderItems: [{ name: "Ноябрь", price: 7000, qty: 1, kind: "kitchen" }], paymentCash: 7000 });
  await S.doc("s5").set({ status: "closed", closedAt: ts(msk(11, 29)), refunded: true, refundedAt: ts(msk(12, 2)), orderItems: [{ name: "Вернули", price: 2000, qty: 1 }], paymentCash: 2000 });
  await S.doc("s6").set({ status: "closed", closedAt: ts(msk(12, 9)), orderItems: [{ name: "Чай", price: 1500, qty: 1, kind: "bar" }], paymentDeposit: 1000, paymentDebt: 500 });
  await t.collection("inventoryItems").doc("beef").set({ name: "Говядина", unit: "kg", quantity: 5.5, costPrice: 800 });
  const M = t.collection("inventoryMovements");
  await M.doc("m1").set({ itemId: "beef", type: "receipt", delta: 10, unitCost: 800, createdAt: ts(msk(12, 1)) });
  await M.doc("m2").set({ itemId: "beef", type: "writeoff", delta: -4, reason: "Продажа: Стейк ×2", createdAt: ts(msk(12, 5)) });
  await M.doc("m3").set({ itemId: "beef", type: "writeoff", delta: -0.5, reason: "Порча / истёк срок", createdAt: ts(msk(12, 7)) });
  await t.collection("payrollAdjustments").doc("a1").set({ type: "payout", amount: 15000, at: ts(msk(12, 10)) });
  await t.collection("cashOps").doc("c1").set({ type: "payout", amount: 1000, comment: "поставщику", createdAt: ts(msk(12, 8)) });
  await t.collection("cashOps").doc("c2").set({ type: "refund", amount: 2000, createdAt: ts(msk(12, 2)) });
  await t.collection("cashOps").doc("c3").set({ type: "collection", amount: 5000, createdAt: ts(msk(12, 11)) });
  await t.collection("finSettings").doc("main").set({ acquiringPct: 2 });
  await t.collection("finExpenses").doc("e1").set({ amount: 50000, date: "2026-11-25", category: "Аренда", title: "Зал", monthly: true, day: 25 });

  // Права: менеджер — нет; чужое заведение — нет.
  assert.equal((await call("mgr", { from: "2026-12", to: "2026-12" })).code, 403);
  assert.equal((await call("owner", { from: "2026-12", to: "2026-12" }, "t3")).code, 403);
  assert.equal((await call("owner", { from: "2026-12" }, "../x")).code, 400);

  // Настройки: начало учёта — ноябрь, остатки (касса 5 000, счёт 100 000, капитал).
  assert.equal((await call("owner", { action: "settings", settings: { opening: { "13": 1 } } })).code, 400);
  let r = await call("owner", { action: "settings", settings: {
    startMonth: "2026-11", opening: { "50": 5000, "51": 100000, "80": -105000 },
    tax: { system: "usn6", ratePct: 6 }, allocation: { base: "revenue" },
    assets: [{ name: "Кофемашина", cost: 120000, months: 24, month: "2026-11" }],
  } });
  assert.equal(r.code, 200, JSON.stringify(r.body));

  r = await call("owner", { from: "2026-12", to: "2026-12" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const rep = r.body;
  balanced(rep.journal, "журнал");
  near(rep.trial.totals.turnD, rep.trial.totals.turnC, "ОСВ: обороты");
  near(rep.trial.totals.closeD, rep.trial.totals.closeC, "ОСВ: сальдо");
  near(rep.trial.totals.openD, rep.trial.totals.openC, "ОСВ: начало");
  assert.ok(rep.balance.ok, JSON.stringify(rep.balance));
  assert.deepEqual(rep.warnings, []);
  // P&L декабря: выручка 31 500 (учебный и ноябрь — нет), возврат 2 000.
  near(rep.pnl.revenue, 31500 - 2000, "выручка за вычетом возврата");
  near(rep.pnl.cogs, 3200, "себестоимость по партиям");
  // Расходы на продажу: потери 400 + зарплата 15 000 + аренда 50 000 + амортизация 5 000.
  near(rep.pnl.selling, 400 + 15000 + 50000 + 5000, "расходы на продажу");
  near(rep.pnl.otherOut, 400, "эквайринг 2 % от 20 000");
  near(rep.pnl.tax, (31500 - 2000) * 0.06, "УСН 6 % (оценка)");
  // Счета: депозит и долг гостя, агрегатор.
  const row = (a) => rep.trial.rows.find((x) => x.acc === a) || {};
  near(row("62.02").turnD, 1000, "оплата с депозита");
  near(row("62.01").turnD, 500, "в долг");
  near(row("01").closeD, 120000, "оборудование");
  near(row("02").closeC, 5000, "амортизация за декабрь");
  // Возврат наличными, инкассация в пути.
  near(rep.journal.filter((p) => p.debit === "90.01" && p.credit === "50").reduce((s, p) => s + p.amount, 0), 2000, "возврат наличными (по юрлицам)");
  assert.ok(rep.journal.some((p) => p.debit === "57" && p.credit === "50" && p.amount === 5000), "инкассация");
  assert.ok(rep.journal.some((p) => p.debit === "60" && p.credit === "50" && p.amount === 1000), "поставщику из кассы");
  // Закрытие месяца: 90 и 91 и 44 на конец декабря в ноль.
  const parentClose = (p) => rep.trial.rows.filter((x) => x.parent === p).reduce((s, x) => s + x.close, 0);
  near(parentClose("90"), 0, "90 закрыт");
  near(parentClose("91"), 0, "91 закрыт");
  near(parentClose("44"), 0, "44 закрыт");
  // Деньги: движение по проводкам денежных счетов.
  assert.ok(rep.cashflow.lines.length > 0);
  near(rep.cashflow.closing, row("50").close + row("51").close + row("57").close, "остаток денег = сальдо денежных счетов");
  // Цеха: кухня 25 000, бар 6 500, сумма косвенных = распределённым.
  const k = rep.allocation.rows.find((x) => x.centre === "kitchen");
  const b = rep.allocation.rows.find((x) => x.centre === "bar");
  near(k.revenue, 25000, "кухня");
  near(b.revenue, 6500, "бар");
  near(rep.allocation.rows.reduce((s, x) => s + x.overhead, 0), rep.allocation.indirect, "косвенные без потерь");
  // Второе юрлицо — бар: своя выручка, итог юрлиц = общему.
  const e2 = (await call("owner", { from: "2026-12", to: "2026-12", entity: "2" })).body;
  const e1 = (await call("owner", { from: "2026-12", to: "2026-12", entity: "1" })).body;
  assert.ok(e2.pnl.revenue > 0 && e1.pnl.revenue > 0);
  near(e1.pnl.revenue + e2.pnl.revenue, rep.pnl.revenue, "выручка юрлиц = общей");
  near(e1.pnl.cogs + e2.pnl.cogs, rep.pnl.cogs, "себестоимость юрлиц = общей");
  assert.ok(rep.settings.hasEntity2 && rep.settings.entity2 === "ООО Бар");

  // Ручная проводка: оплата поставщику с расчётного счёта.
  r = await call("owner", { action: "add", entry: { date: "2026-12-15", debit: "60", credit: "51", amount: 8000, text: "Оплата за говядину" } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const id = r.body.id;
  const after = (await call("owner", { from: "2026-12", to: "2026-12", account: "60" })).body;
  assert.ok(after.journal.every((p) => p.debit.startsWith("60") || p.credit.startsWith("60")), "журнал по счёту");
  near(after.trial.rows.find((x) => x.acc === "60").close, 1000 - 8000 + 8000, "поставщик оплачен: долг 8 000 закрыт, 1 000 из кассы — аванс");
  assert.ok(after.balance.ok);
  // Ноябрь в отчёте за декабрь — во входящем сальдо.
  near(after.trial.rows.find((x) => x.acc === "01").openD, 120000, "оборудование куплено в ноябре");
  // Закрытый период: проводки до него нельзя.
  assert.equal((await call("owner", { action: "settings", settings: { closedUntil: "2026-11" } })).code, 200);
  assert.equal((await call("owner", { action: "add", entry: { date: "2026-11-30", debit: "60", credit: "51", amount: 1 } })).code, 409);
  assert.equal((await call("owner", { action: "delete", id })).code, 200);
  assert.equal((await call("owner", { action: "delete", id })).code, 404);
  // Внешняя система (коннектор): одна и та же проводка дважды — одна запись.
  const x1 = await led.addExternal(TID, { date: "2026-12-16", debit: "44", credit: "51", amount: 700, text: "Связь" }, { connectorId: "c1", extId: "op-1" });
  const x2 = await led.addExternal(TID, { date: "2026-12-16", debit: "44", credit: "51", amount: 700, text: "Связь" }, { connectorId: "c1", extId: "op-1" });
  assert.equal(x1.created, true);
  assert.equal(x2.created, false);
  await assert.rejects(led.addExternal(TID, { date: "2026-11-16", debit: "44", credit: "51", amount: 1 }, { connectorId: "c1", extId: "op-2" }), /закрыт/);
  const ext = (await call("owner", { from: "2026-12", to: "2026-12" })).body;
  assert.equal(ext.journal.filter((p) => p.text === "Связь").length, 1);
  assert.ok(ext.balance.ok);
  assert.equal(ext.basis, "all");

  // Только кассовые чеки: в декабре пробит один чек (10 000), остальные — в предупреждении.
  const fis = (await call("owner", { from: "2026-12", to: "2026-12", basis: "fiscal" })).body;
  assert.equal(fis.basis, "fiscal");
  near(fis.pnl.revenue, 10000, "выручка только по кассовым чекам");
  assert.ok(fis.balance.ok, JSON.stringify(fis.balance));
  assert.equal(fis.unfiscal.count, 2);
  assert.ok(fis.warnings.some((w) => /не пробито на кассе чеков: 2/.test(w)), JSON.stringify(fis.warnings));
  near((await call("owner", { from: "2026-12", to: "2026-12" })).body.pnl.revenue, 31500 - 2000, "общая — без изменений (кэш по основе свой)");

  // Слишком длинный период и отчёт за 13 месяцев — нельзя.
  assert.equal((await call("owner", { from: "2026-01", to: "2027-01" })).code, 400);

  // Сеть: сводный отчёт по точкам (вторая точка без данных).
  await store.collection("tenants").doc(TID2).set({ name: "Точка 2", status: "active", chainId: "ch1" });
  const ch = {};
  await led.handle({ uid: "owner", body: { action: "chain", chainId: "ch1", from: "2026-12", to: "2026-12" } }, ch);
  assert.equal(ch.code, 200);
  assert.equal(ch.body.points.length, 2);
  near(ch.body.pnl.revenue, ext.pnl.revenue, "сводная выручка");
  assert.ok(ch.body.balance.ok);
  const ch403 = {};
  await led.handle({ uid: "mgr", body: { action: "chain", chainId: "ch1", from: "2026-12", to: "2026-12" } }, ch403).catch((e) => { ch403.code = e.status; });
  assert.equal(ch403.code, 403);

  console.log("ledger: все проверки прошли");
})().catch((e) => { console.error(e); process.exit(1); });
