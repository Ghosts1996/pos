"use strict";
// Склад под нагрузкой: случайные цепочки через настоящие действия /stock —
// приход, списание, пересчёт, «Приготовить», правка и отмена прихода — с
// двойными нажатиями, одновременными окнами кабинета и продажами касс
// (касса пишет приращением и строкой журнала). После каждой цепочки:
//   • остаток = начало + все строки журнала, у каждого продукта;
//   • повтор с тем же номером ничего не провёл второй раз;
//   • цена закупки — число ≥ 0; партии и остаток сходятся.
// Больше: CHAINS=20000 SEED=5 node test.stock-chains.js
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createStock, needsOf } = require("./stock");
const fifo = require("./stock-fifo");

const CHAINS = Number(process.env.CHAINS) || 250;
let seed = Number(process.env.SEED) || 26;
const rnd = () => { seed = (seed + 0x6d2b79f5) >>> 0; let t = seed; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const int = (a, b) => a + Math.floor(rnd() * (b - a + 1));
const pick = (a) => a[int(0, a.length - 1)];
const r3 = (x) => Math.round(x * 1000) / 1000;

const store = createLocalDb({ admin });
let clock = Date.parse("2026-12-20T10:00:00Z");
const api = createStock({
  db: () => store, admin, HttpError, now: () => (clock += 1000),
  verifyAuth: async () => ({ uid: "owner" }), parseJsonBody: async (req) => req.body,
  sendJson: (res, code, body) => Object.assign(res, { code, body }), requireTenantRole: async () => {},
});
const { FieldValue, Timestamp } = admin.firestore;

async function chain(n) {
  const tid = `t${n}`;
  const T = store.collection("tenants").doc(tid);
  const items = T.collection("inventoryItems");
  const moves = T.collection("inventoryMovements");
  const start = {};
  const base = {
    a: { unit: "kg", quantity: r3(rnd() * 20), costPrice: pick([0, 120.5, 999.99]) }, b: { unit: "ml", quantity: int(0, 5000), costPrice: 80 },
    c: { unit: "pcs", quantity: int(0, 40), costPrice: 12.34 },
    soup: { unit: "l", quantity: int(0, 3), costPrice: 0, recipeOutput: 2.5, recipe: [{ inventoryItemId: "a", weight: 400, weightUnit: "g", lossPercent: 12.5 }, { inventoryItemId: "mix", weight: 0.1, weightUnit: "l" }] },
    mix: { unit: "ml", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 300, recipe: [{ inventoryItemId: "b", weight: 0.25, weightUnit: "l" }, { inventoryItemId: "c", weight: 1, weightUnit: "pcs" }] },
  };
  const dish = { name: "Суп", price: 400, available: true, components: [{ inventoryItemId: "soup", weight: 300, weightUnit: "ml" }, { inventoryItemId: "mix", weight: 40, weightUnit: "ml" }], recipePortions: 1 };
  for (const [id, it] of Object.entries(base)) { await items.doc(id).set({ name: id, active: true, ...it }); start[id] = it.quantity; }
  await T.collection("menuItems").doc("d").set(dish);

  const run = async (body) => {
    const res = {};
    try { await api.handle({ body: { tenantId: tid, ...body } }, res); } catch (e) {
      if (!(e instanceof HttpError) && !e.status) throw e;
      return { code: e.status };
    }
    return res;
  };
  let sale = 0;
  /** Продажа кассы: приращения и журнал одной записью. */
  const sell = async (qty) => {
    const batch = store.batch();
    for (const [id, q] of Object.entries(needsOf(dish, base))) {
      batch.update(items.doc(id), { quantity: FieldValue.increment(-q * qty) });
      batch.set(moves.doc(`sale${sale++}`), { itemId: id, itemName: id, unit: base[id].unit, type: "writeoff", delta: -q * qty, reason: `Продажа: Суп ×${qty}`, createdAt: Timestamp.fromMillis(clock += 1000) });
    }
    await batch.commit();
  };
  const live = ["a", "b", "c", "soup"];
  const receiptIds = [];
  let op = 0;
  const next = () => {
    const opId = `chain_${n}_${op++}`;
    const itemId = pick(live);
    const t = rnd();
    if (t < 0.22) { receiptIds.push(`w_${opId}`); return { action: "receipt", itemId, qty: String(r3(rnd() * 30 + 0.001)).replace(".", ","), price: pick([0, 0.01, 55.5, "1 250,75"]), opId }; }
    if (t < 0.4) return { action: "writeoff", itemId, qty: r3(rnd() * 4 + 0.001), reason: "Порча", force: rnd() < 0.5, opId };
    if (t < 0.46) return { action: "writeoff", itemId: "mix", qty: int(1, 200), reason: "Бой", force: rnd() < 0.7, opId };
    if (t < 0.56) return { action: "count", lines: [{ itemId, qty: r3(rnd() * 30) }], opId };
    if (t < 0.68) return { action: "produce", itemId: "soup", qty: r3(rnd() * 6 + 0.01), force: rnd() < 0.7, opId };
    if (t < 0.74) return { action: "price", itemId, price: r3(rnd() * 500) };
    if (!receiptIds.length) return { action: "price", itemId, price: 100 };
    if (t < 0.88) return { action: "move", moveId: pick(receiptIds), qty: r3(rnd() * 25 + 0.001), price: r3(rnd() * 900 + 0.02), force: rnd() < 0.7 };
    return { action: "cancel", moveId: pick(receiptIds), force: rnd() < 0.7 };
  };
  for (let i = 0; i < int(5, 11); i++) {
    const a = next();
    const wave = [run(a)];
    if (rnd() < 0.35) wave.push(run({ ...a })); // двойное нажатие
    if (rnd() < 0.4) wave.push(run(next())); // второе окно кабинета
    if (rnd() < 0.5) wave.push(sell(int(1, 3)));
    if (rnd() < 0.2) wave.push(sell(1));
    await Promise.all(wave);
    if (a.opId && rnd() < 0.15) await run({ ...a }); // повтор после обрыва
  }
  const all = (await moves.get()).docs.map((d) => ({ id: d.id, ...d.data() }));
  const byOp = {};
  for (const m of all) { const k = m.id; assert.ok(!byOp[k]); byOp[k] = 1; }
  for (const d of (await items.get()).docs) {
    const it = d.data();
    const mine = all.filter((m) => m.itemId === d.id);
    const sum = mine.reduce((s, m) => s + m.delta, start[d.id]);
    assert.ok(Math.abs(sum - it.quantity) < 1e-5, `цепочка ${n}, ${d.id}: по журналу ${sum}, на складе ${it.quantity}\n${JSON.stringify(mine.map((m) => [m.id, m.delta, m.resultingQty, m.cancelled]))}`);
    assert.ok(Number.isFinite(it.costPrice) && it.costPrice >= 0, `цепочка ${n}, ${d.id}: цена ${it.costPrice}`);
    const f = fifo.fifoItem({ ...it, id: d.id }, mine, { now: clock + 1, from: 0, to: clock + 1 });
    assert.ok(Math.abs(f.qty - Math.max(0, it.quantity)) < 0.0011, `цепочка ${n}, ${d.id}: партии ${f.qty}, склад ${it.quantity}`);
    assert.ok(f.fifoValue >= 0 && Object.values(f.spent).every(Number.isFinite));
  }
}

/** Крайние случаи прихода: ничтожное количество с суммой и смена единицы. */
async function edges() {
  const T = store.collection("tenants").doc("edge");
  const ref = T.collection("inventoryItems").doc("x");
  const call = async (body) => {
    const res = {};
    try { await api.handle({ body: { tenantId: "edge", itemId: "x", ...body } }, res); } catch (e) { return { code: e.status || 500, error: e.message }; }
    return res;
  };
  for (const [qty, sum] of [[1e-9, 100], ["0,0000001", 100], [0.0004, 100], [1, 1e7]]) {
    await ref.set({ name: "Соль", unit: "g", quantity: 5, costPrice: 40, active: true });
    assert.equal((await call({ action: "receipt", qty, sum })).code, 400, `${qty} за ${sum}`);
    assert.deepEqual([(await ref.get()).data().quantity, (await ref.get()).data().costPrice], [5, 40], "остаток и цена целы");
  }
  assert.equal((await call({ action: "writeoff", qty: 1e-9, reason: "Порча" })).code, 400, "списать «ничего» нельзя");
  // Приход записан в граммах, а продукт с тех пор ведут в килограммах.
  await ref.set({ name: "Соль", unit: "g", quantity: 0, costPrice: 0, active: true });
  await call({ action: "receipt", qty: 1500, price: 40, opId: "edge_receipt_1" });
  await ref.update({ unit: "kg", quantity: 1.5 });
  assert.equal((await call({ action: "cancel", moveId: "w_edge_receipt_1" })).code, 200);
  assert.equal((await ref.get()).data().quantity, 0, "отмена 1500 г — это 1,5 кг, а не 1500 кг");
}

(async () => {
  const t = Date.now();
  await edges();
  for (let i = 0; i < CHAINS; i++) await chain(i);
  console.log(`склад: ${CHAINS} цепочек с гонками и повторами — остаток = начало + журнал (${Date.now() - t} мс)`);
  process.exit(0);
})().catch((e) => { console.error(e.stack); process.exit(1); });
