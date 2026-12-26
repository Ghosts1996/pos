"use strict";
// Долги поставщикам: свод по накладным, календарь, напоминание — один раз и без имён.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createSupplierDebts, openDebts, calendarOf, reminder, lineSum } = require("./supplier-debts");

(async () => {
  assert.equal(lineSum({ unit: "kg", delta: 7, unitCost: 142.86, lineTotal: 1000 }), 1000, "сумма из накладной, а не 1000,02");
  assert.equal(lineSum({ unit: "g", delta: 5000, unitCost: 142.86, lineTotal: 1000 }), 714.3, "приход исправили — считаем заново");
  // Кабинет и сервер считают строку одинаково, и сумма с бумаги не теряется (касса — test/invoice_sums_test.dart).
  const J = await import("../saas/console/receipts-journal.js"), U = await import("../saas/console/upd-import.js");
  const rnd = (n) => Math.floor(Math.random() * n);
  for (let n = 0; n < 50000; n++) {
    const unit = ["kg", "g", "l", "ml", "pcs"][rnd(5)];
    const qty = unit === "pcs" ? 1 + rnd(400) : (1 + rnd(50000)) / (unit === "kg" || unit === "l" ? 1000 : 1), sum = (1 + rnd(5e6)) / 100;
    const line = { name: "Товар", unit, qty, price: Math.round((sum / qty) * 100) / 100, sum };
    const m = { unit, delta: qty, unitCost: U.costPerPriceUnit(line, unit), lineTotal: U.lineTotalOf(line) };
    assert.equal(lineSum(m), sum, JSON.stringify(m));
    assert.equal(J.lineSum(m), sum);
    const own = { ...m, lineTotal: 0 };
    assert.equal(J.lineSum(own), lineSum(own));
  }
  const at = admin.firestore.Timestamp.fromMillis(Date.UTC(2026, 11, 10));
  const row = (id, o) => ({ id, type: "receipt", supplier: "ИП Петров", unit: "pcs", delta: 1, unitCost: 100, invoiceKey: "k1", createdAt: at, creditOpen: true, payUntil: "2026-12-25", ...o });
  const rows = [row("a", { pays: [{ amount: 30 }] }), row("b", { unitCost: 50 }), row("c", { unitCost: 900, cancelled: true }), row("d", { invoiceKey: "", payUntil: "" })];
  const debts = openDebts(rows);
  assert.deepEqual(debts.map((d) => [d.debt, d.payUntil]), [[120, "2026-12-25"], [100, ""]]);
  assert.deepEqual(calendarOf(debts, "2026-12-26").map((x) => [x.on, x.amount]), [["2026-12-26", 120]], "просроченное — сегодня, без срока — не в календаре");
  assert.equal(calendarOf(debts, "2026-11-01").length, 0, "дальше месяца не показываем");
  assert.deepEqual(reminder(debts, "2026-12-24").lines, ["Заплатить завтра: 120 ₽, накладных: 1"]);

  const db = createLocalDb({ admin });
  const T = db.collection("tenants").doc("s1");
  await T.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  const sent = [];
  const s = createSupplierDebts({ db: () => db, ownerAlert: async (_tid, text) => { sent.push(text); } });
  const at11 = (d) => Date.UTC(2026, 11, d, 8, 0); // 11:00 в Москве
  assert.equal(await s.runAll(at11(24)), 0, "долгов нет — молчим");
  for (const r of rows) await T.collection("inventoryMovements").doc(r.id).set(r);
  await T.collection("supplierOps").doc("o").set({ type: "oldDebt", supplier: "Луг", unit: "pcs", delta: 1, unitCost: 1000, createdAt: at, creditOpen: true, payUntil: "2026-12-26" });
  assert.equal(await s.runAll(at11(24) - 4 * 3600e3), 0, "в семь утра рано");
  assert.equal(await s.runAll(at11(24)), 1);
  assert.equal(await s.runAll(at11(24) + 1800e3), 0, "второй раз о том же не пишем");
  assert.equal(await s.runAll(at11(25)), 1);
  assert.match(sent[1], /Заплатить сегодня: 120 ₽, накладных: 1\nЗаплатить завтра: 1.000 ₽, накладных: 1/);
  assert.equal(await s.runAll(at11(26)), 1);
  assert.match(sent[2], /Срок прошёл: 120 ₽/);
  assert.equal(await s.runAll(at11(29)), 1, "старый долг просрочен — один раз");
  assert.equal(await s.runAll(at11(30)), 0, "каждый день о просроченном не пишем");
  assert.ok(!sent.join().includes("Петров") && !sent.join().includes("Луг"), "имён поставщиков в мессенджер не шлём");
  // Срок перенесли — напомним заново; оплатили — молчим и забываем.
  await T.collection("supplierOps").doc("o").update({ payUntil: "2026-12-31" });
  assert.equal(await s.runAll(at11(30)), 1);
  for (const c of ["inventoryMovements", "supplierOps"]) for (const d of (await T.collection(c).get()).docs) await d.ref.update({ creditOpen: false });
  assert.equal(await s.runAll(at11(31)), 0);
  console.log("supplier-debts: ok");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
