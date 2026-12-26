"use strict";
// «Прибыль и деньги» (finance.js): P&L за месяц — выручка как у бухгалтера,
// себестоимость и потери по партиям склада, зарплата, комиссия банка, расходы;
// ДДС — поступления и выплаты; регулярные расходы и платёжный календарь; права.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const F = require("./finance");

const TID = "t1";
const store = createLocalDb({ admin });
const clock = Date.UTC(2026, 11, 20, 9); // 20 декабря, 12:00 по Москве
const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager" };
const fin = F.createFinance({
  db: () => store, admin, now: () => clock, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
});
const call = async (uid, body) => {
  const res = {};
  try { await fin.handle({ uid, body: { tenantId: TID, month: "2026-12", ...body } }, res); } catch (e) { res.code = e.status; res.body = { error: e.message }; }
  return res;
};
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const msk = (m, d, h = 12) => Date.UTC(2026, m - 1, d, h - 3);
const t = store.collection("tenants").doc(TID);

(async () => {
  await t.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  // Два чека в декабре (10 000 наличными, 20 000 картой), один учебный, один в ноябре, возврат 2 000.
  const S = t.collection("sessions");
  await S.doc("s1").set({ status: "closed", closedAt: ts(msk(12, 5)), orderItems: [{ name: "Стейк", price: 5000, qty: 2 }], paymentCash: 10000 });
  await S.doc("s2").set({ status: "closed", closedAt: ts(msk(12, 6)), orderItems: [{ name: "Ужин", price: 20000, qty: 1 }], paymentCard: 20000 });
  // Октябрь: заказ агрегатора, он переведёт меньше на свою комиссию.
  await S.doc("s9").set({ status: "closed", closedAt: ts(msk(10, 10)), orderItems: [{ name: "Пицца", price: 1000, qty: 1 }], paymentAggregator: 1000, aggregatorCommission: 25 });
  await S.doc("s3").set({ status: "closed", closedAt: ts(msk(12, 6)), training: true, orderItems: [{ name: "Учебный", price: 999, qty: 1 }], paymentCash: 999 });
  await S.doc("s4").set({ status: "closed", closedAt: ts(msk(11, 28)), orderItems: [{ name: "Ноябрь", price: 7000, qty: 1 }], paymentCash: 7000 });
  await S.doc("s5").set({ status: "closed", closedAt: ts(msk(11, 29)), refunded: true, refundedAt: ts(msk(12, 2)), orderItems: [{ name: "Вернули", price: 2000, qty: 1 }], paymentCash: 2000 });
  // Склад: говядина 10 кг по 800 ₽ (приход 1 декабря), продано 4 кг, испорчено 0,5 кг.
  await t.collection("inventoryItems").doc("beef").set({ name: "Говядина", unit: "kg", quantity: 5.5, costPrice: 800 });
  const M = t.collection("inventoryMovements");
  await M.doc("m1").set({ itemId: "beef", type: "receipt", delta: 10, unitCost: 800, createdAt: ts(msk(12, 1)) });
  await M.doc("m2").set({ itemId: "beef", type: "writeoff", delta: -4, reason: "Продажа: Стейк ×2", createdAt: ts(msk(12, 5)) });
  await M.doc("m3").set({ itemId: "beef", type: "writeoff", delta: -0.5, reason: "Порча / истёк срок", createdAt: ts(msk(12, 7)) });
  // Зарплата: выплата 15 000 и аванс 5 000, отменённая премия не считается.
  const A = t.collection("payrollAdjustments");
  await A.doc("a1").set({ type: "payout", amount: 15000, at: ts(msk(12, 10)) });
  await A.doc("a2").set({ type: "advance", amount: 5000, at: ts(msk(12, 3)) });
  await A.doc("a3").set({ type: "payout", amount: 9999, at: ts(msk(12, 3)), cancelled: true });
  // Касса: выплата поставщику 1 000 из кассы, внесение 500.
  await t.collection("cashOps").doc("c1").set({ type: "payout", amount: 1000, createdAt: ts(msk(12, 8)) });
  // Аванс выдали из ящика — он уже в зарплате, второй раз в расход не идёт.
  await t.collection("cashOps").doc("c3").set({ type: "payout", amount: 5000, comment: "Аванс (зарплата)", createdAt: ts(msk(12, 3)) });
  await t.collection("cashOps").doc("c2").set({ type: "deposit", amount: 500, createdAt: ts(msk(12, 8)) });

  // Права: менеджеру деньги не показываем.
  assert.equal((await call("mgr", {})).code, 403);

  // Регулярная аренда 50 000 каждое 25-е с ноября и разовая реклама 3 000.
  let r = await call("owner", { action: "add", expense: { amount: 50000, date: "2026-11-25", category: "Аренда", title: "Аренда зала", monthly: true, day: 25 } });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  r = await call("owner", { action: "add", expense: { amount: 3000, date: "2026-12-12", category: "Реклама", title: "Листовки" } });
  assert.equal((await call("owner", { action: "add", expense: { amount: -5, date: "2026-12-12" } })).code, 400);
  r = await call("owner", { action: "settings", settings: { acquiringPct: 2 } });
  const p = r.body.pnl;
  assert.equal(p.revenue, 30000, "учебный и ноябрьский чеки не входят");
  assert.equal(p.refunded, 2000);
  assert.equal(p.netRevenue, 28000);
  assert.equal(p.cogs, 3200, "4 кг × 800");
  assert.equal(p.losses, 400, "0,5 кг × 800");
  assert.equal(p.salary, 20000);
  assert.equal(p.acquiring, 400, "2 % от 20 000 безнала");
  assert.equal(p.expenses, 53000);
  assert.equal(p.profit, 28000 - 3200 - 400 - 20000 - 400 - 53000);
  assert.equal(p.checks, 2);
  assert.deepEqual(p.byCat, { "Аренда": 50000, "Реклама": 3000 });
  const c = r.body.cash;
  assert.equal(c.in.cash, 10000);
  assert.equal(c.in.card, 20000);
  assert.equal(c.in.cashIn, 500);
  assert.equal(c.out.purchases, 8000, "закупка 10 кг × 800");
  assert.equal(c.out.cashPayouts, 1000);
  assert.equal(c.net, c.inflow - c.outflow);
  // Календарь: аренда 25 декабря попадает в 30 дней от 20 декабря.
  assert.ok(r.body.calendar.some((x) => x.on === "2026-12-25" && x.amount === 50000), JSON.stringify(r.body.calendar));
  assert.equal(r.body.regular.length, 1);

  // Август: товар на 1 000 взяли в долг, 400 отдали из ящика, остальное ещё должны.
  await M.doc("d1").set({ itemId: "oil", type: "receipt", unit: "kg", delta: 10, unitCost: 100, createdAt: ts(msk(8, 5)), onCredit: true, creditOpen: true, pays: [{ amount: 400, at: ts(msk(8, 9)), by: "" }] });
  await M.doc("d2").set({ itemId: "oil", type: "receipt", unit: "kg", delta: 1, unitCost: 250, createdAt: ts(msk(8, 6)) });
  await t.collection("cashOps").doc("c9").set({ type: "payout", amount: 400, comment: "Оплата поставщику Луг", supplierPay: true, createdAt: ts(msk(8, 9)) });
  r = await call("owner", { month: "2026-08" });
  assert.equal(r.body.cash.out.purchases, 650, "оплачено сразу 250 + 400 по долгу, а не весь приход");
  assert.equal(r.body.cash.out.cashPayouts, 0, "выплата поставщику из ящика второй раз не считается");
  // Предоплата — деньги в день, когда отдали; её зачёт и перенос переплаты — уже не деньги.
  await t.collection("supplierOps").doc("p1").set({ type: "advance", supplier: "Луг", amount: 300, used: 100, createdAt: ts(msk(8, 10)) });
  await t.collection("supplierOps").doc("p2").set({ type: "advance", supplier: "Луг", amount: 70, used: 0, createdAt: ts(msk(8, 11)), fromOver: true });
  await t.collection("supplierOps").doc("p3").set({ type: "advance", supplier: "Луг", amount: 90, createdAt: ts(msk(8, 11)), cancelled: true });
  await t.collection("supplierOps").doc("p4").set({ type: "oldDebt", supplier: "Луг", unit: "pcs", delta: 1, unitCost: 500, createdAt: ts(msk(8, 1)), onCredit: true, creditOpen: true, payUntil: "2026-12-22", pays: [{ amount: 200, at: ts(msk(8, 12)), by: "" }] });
  await M.doc("d1").update({ pays: [{ amount: 400, at: ts(msk(8, 9)), by: "" }, { amount: 100, at: ts(msk(8, 10)), by: "", adv: "p1" }] });
  r = await call("owner", { month: "2026-08" });
  assert.equal(r.body.cash.out.purchases, 1150, "650 + предоплата 300 + старый долг 200");
  await M.doc("d2").update({ onCredit: true, creditOpen: false, pays: [{ amount: 250, at: ts(msk(8, 6)), by: "" }, { amount: -50, at: ts(msk(8, 7)), by: "" }] });
  await t.collection("cashOps").doc("c10").set({ type: "deposit", amount: 50, comment: "Поставщик вернул деньги", supplierPay: true, createdAt: ts(msk(8, 7)) });
  r = await call("owner", { month: "2026-08" });
  assert.deepEqual([r.body.cash.out.purchases, r.body.cash.in.cashIn], [1100, 0], "вернули 50 — закупки меньше, а не выручка больше");
  assert.ok(r.body.calendar.some((x) => x.on === "2026-12-22" && x.amount === 300 && x.category === "Закупки"), "срок оплаты поставщику — в календаре");
  r = await call("owner", { month: "2026-10" });
  assert.deepEqual([r.body.pnl.revenue, r.body.pnl.aggregatorFee, r.body.pnl.profit], [1000, 250, 750], "комиссия агрегатора уменьшает прибыль");
  assert.deepEqual([r.body.cash.in.aggregator, r.body.cash.out.aggregatorFee, r.body.cash.net], [1000, 250, 750]);

  // Прекратить аренду с января: в январе её нет, в декабре осталась.
  const rentId = r.body.regular[0].id;
  r = await call("owner", { action: "stop", id: rentId, until: "2026-12" });
  assert.equal(r.body.pnl.expenses, 53000);
  r = await call("owner", { month: "2027-01" });
  assert.equal(r.body.pnl.expenses, 0);
  // Удалить разовый расход.
  r = await call("owner", {});
  const ads = r.body.expenses.find((e) => e.category === "Реклама");
  r = await call("owner", { action: "delete", id: ads.id });
  assert.equal(r.body.pnl.expenses, 50000);
  assert.equal((await call("owner", { action: "delete", id: "nope" })).code, 404);

  // Чистые функции: регулярный расход 31-го в феврале — последний день месяца.
  const ex = F.expensesOf([{ amount: 100, date: "2026-01-31", monthly: true, day: 31 }], "2026-02", 28);
  assert.equal(ex[0].on, "2026-02-28");
  console.log("finance: все проверки прошли");
  process.exit(0);
})().catch((e) => { console.error("FAIL finance", e); process.exit(1); });
