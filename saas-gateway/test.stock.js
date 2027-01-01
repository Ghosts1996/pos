"use strict";
// Склад в кабинете (stock.js): приход, списание, пересчёт, цена закупки,
// исправление и отмена прихода, стоп-лист, права, повтор запроса.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createStock, stopChanges, averageCost, numberOf, gtinOf, codesFrom } = require("./stock");
const fifo = require("./stock-fifo");
const { createFoodcost, portionLines } = require("./foodcost");

const store = createLocalDb({ admin });
const roles = { t1_owner: "owner", t1_adm: "admin", t1_mgr: "manager", t1_kassa: "employee", t2_other: "owner" };
let clock = Date.parse("2026-12-20T10:00:00Z");
let changed = 0;
const deps = {
  db: () => store, admin, HttpError, now: () => clock,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
};
const api = createStock({ ...deps, onChange: () => { changed++; } });
const call = async (uid, body) => {
  const res = {};
  try { await api.handle({ uid, body: { tenantId: "t1", ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message, stack: e.stack }; }
  if (res.code === 500) throw new Error(res.body.stack);
  return res;
};
const ok = async (body, uid = "owner") => { const r = await call(uid, body); assert.equal(r.code, 200, JSON.stringify(r.body)); return r.body; };
const T = store.collection("tenants").doc("t1");
const item = async (id) => (await T.collection("inventoryItems").doc(id).get()).data();
const dish = async (id) => (await T.collection("menuItems").doc(id).get()).data();
const moves = async (id) => (await T.collection("inventoryMovements").where("itemId", "==", id).get()).docs.map((d) => ({ id: d.id, ...d.data() }));
const op = () => `op_${Math.random().toString(36).slice(2, 14)}`;
let passed = 0;
const test = async (name, fn) => { try { await fn(); passed++; } catch (e) { console.error(`✗ ${name}\n${e.stack}`); process.exitCode = 1; } };

(async () => {
  await T.set({ name: "Кафе" });
  await T.collection("inventoryItems").doc("milk").set({ name: "Молоко", unit: "l", quantity: 10, costPrice: 80, minQuantity: 2, category: "Молочка", active: true });
  await T.collection("inventoryItems").doc("beans").set({ name: "Зерно", unit: "kg", quantity: 1, costPrice: 1500 });
  await T.collection("inventoryItems").doc("free").set({ name: "Соль", unit: "kg", quantity: 3, costPrice: 40 });
  await T.collection("inventoryItems").doc("sauce").set({ name: "Соус", unit: "l", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 1,
    recipe: [{ inventoryItemId: "milk", weight: 500, weightUnit: "ml" }] });
  await T.collection("menuItems").doc("cap").set({ name: "Капучино", price: 250, available: true, categoryId: "c",
    components: [{ inventoryItemId: "milk", weight: 150, weightUnit: "ml" }, { inventoryItemId: "beans", weight: 18, weightUnit: "g" }] });
  await T.collection("menuItems").doc("pasta").set({ name: "Паста", price: 500, available: true, components: [{ inventoryItemId: "sauce", weight: 100, weightUnit: "ml" }] });

  await test("числа из формы: запятая, пробелы, мусор", () => {
    assert.equal(numberOf("1 250,5"), 1250.5);
    assert.equal(numberOf("350 ₽"), 350);
    for (const v of ["", "abc", "1e400", "Infinity", "NaN", NaN, Infinity, null, {}, []]) assert.equal(numberOf(v), null, String(v));
    assert.equal(gtinOf("4601234567890"), "4601234567890");
    assert.equal(gtinOf("0104601234567893215abcDEF\u001d93abcd"), "04601234567893");
    assert.equal(gtinOf("12"), null);
    assert.equal(gtinOf(""), "");
  });

  await test("права: смотрит управляющий, меняют владелец и администратор", async () => {
    assert.equal((await call("mgr", { action: "card", itemId: "milk" })).code, 200);
    for (const uid of ["mgr", "kassa", "other", "nobody"]) {
      for (const a of ["create", "edit", "receipt", "writeoff", "count", "price", "move", "cancel", "remove", "sync"]) {
        assert.equal((await call(uid, { action: a, itemId: "milk", qty: 1, price: 1, reason: "x", lines: [{ itemId: "milk", qty: 0 }] })).code, 403, `${uid} ${a}`);
      }
    }
    assert.equal((await call("other", { tenantId: "t1", action: "card", itemId: "milk" })).code, 403);
    assert.equal((await call("owner", { action: "drop" })).code, 400);
    assert.equal((await call("owner", { tenantId: "../x", action: "card" })).code, 400);
    assert.equal((await item("milk")).quantity, 10, "ничего не изменилось");
  });

  await test("приход: остаток, средняя цена, партия, повтор запроса", async () => {
    const opId = op();
    const r = await ok({ action: "receipt", itemId: "milk", qty: "10", price: "100", supplier: "Молочный двор", expiresAt: "2026-12-28", opId });
    assert.equal(r.quantity, 20);
    assert.equal(r.costPrice, 90, "(10×80 + 10×100) / 20");
    const again = await ok({ action: "receipt", itemId: "milk", qty: "10", price: "100", opId });
    assert.equal(again.already, true, "повтор не проводится");
    assert.equal((await item("milk")).quantity, 20);
    const [m] = await moves("milk");
    assert.equal(m.type, "receipt");
    assert.equal(m.unitCost, 100);
    assert.equal(m.prevCost, 80);
    assert.equal(m.supplier, "Молочный двор");
    assert.equal(m.expiresAt, "2026-12-28");
    assert.equal(m.resultingQty, 20);
    assert.ok(!/@/.test(JSON.stringify(m)), "без почты");
    // Сумма за всё вместо цены; количество — в граммах у продукта в кг.
    const b = await ok({ action: "receipt", itemId: "beans", qty: 500, unit: "g", sum: 900, opId: op() });
    assert.equal(b.quantity, 1.5);
    assert.equal(b.costPrice, 1600, "(1×1500 + 0,5×1800) / 1,5");
    assert.equal((await call("owner", { action: "receipt", itemId: "beans", qty: 1, unit: "l" })).code, 400, "литры зерна — нет");
    for (const q of [0, -1, "x", 1e9, "Infinity"]) assert.equal((await call("owner", { action: "receipt", itemId: "milk", qty: q })).code, 400, String(q));
    assert.equal((await call("owner", { action: "receipt", itemId: "milk", qty: 1, price: -5 })).code, 400);
    assert.equal((await call("owner", { action: "receipt", itemId: "milk", qty: 1, expiresAt: "завтра" })).code, 400);
    assert.equal((await call("owner", { action: "receipt", itemId: "none", qty: 1 })).code, 404);
    assert.ok(changed > 0, "кэш бухгалтерии сбрасывается");
  });

  await test("приход без цены — по прежней цене закупки", async () => {
    clock += 60000;
    await ok({ action: "receipt", itemId: "free", qty: 1, opId: op() });
    assert.equal((await item("free")).costPrice, 40);
    assert.equal((await moves("free"))[0].unitCost, 40);
  });

  await test("списание: причина обязательна, минус — только с подтверждением, стоп-лист", async () => {
    assert.equal((await call("owner", { action: "writeoff", itemId: "milk", qty: 1 })).code, 400, "без причины");
    const over = await call("owner", { action: "writeoff", itemId: "beans", qty: 5, reason: "Порча" });
    assert.equal(over.code, 409);
    assert.match(over.body.error, /1,5 кг/);
    clock += 60000;
    const r = await ok({ action: "writeoff", itemId: "beans", qty: 1.49, reason: "Порча", opId: op() });
    assert.equal(r.quantity, 0.01);
    assert.deepEqual(r.stop.off, ["Капучино"], "на порцию нужно 18 г");
    assert.equal((await dish("cap")).available, false);
    assert.equal((await dish("cap")).autoStoppedBy, "beans");
    clock += 60000;
    const back = await ok({ action: "receipt", itemId: "beans", qty: 2, price: 1600, opId: op() });
    assert.deepEqual(back.stop.on, ["Капучино"]);
    assert.equal((await dish("cap")).available, true);
    assert.equal((await dish("cap")).autoStoppedBy, undefined);
    const minus = await ok({ action: "writeoff", itemId: "free", qty: 100, reason: "Бой", force: true, opId: op() });
    assert.equal(minus.quantity, -96);
    await ok({ action: "count", single: true, lines: [{ itemId: "free", qty: 4 }], opId: op() });
  });

  await test("стоп-лист: снял человек — не возвращаем; не хватает другого — тоже", () => {
    const stock = { a: { unit: "g", quantity: 100 }, b: { unit: "g", quantity: 0 } };
    const comp = (...ids) => ids.map((id) => ({ inventoryItemId: id, weight: 10, weightUnit: "g" }));
    const c = stopChanges({
      hand: { name: "Рукой", available: false, components: comp("a") },
      two: { name: "Два", available: false, autoStoppedBy: "a", components: comp("a", "b") },
      one: { name: "Один", available: false, autoStoppedBy: "a", components: comp("a") },
      off: { name: "Без b", available: true, components: comp("b") },
      other: { name: "Другое", available: true, components: comp("zz") },
    }, stock, ["a", "b"]);
    assert.deepEqual(c.map((x) => [x.id, !!x.on, !!x.off, x.by || ""]), [["two", false, false, "b"], ["one", true, false, ""], ["off", false, true, "b"]]);
    const d = stopChanges({ two: { name: "Два", available: false, autoStoppedBy: "a", components: comp("a", "b") } }, stock, ["a"]);
    assert.deepEqual(d, [{ id: "two", name: "Два", by: "b" }], "пришёл один продукт, второго нет — ждём второй");
  });

  await test("весовой товар продаётся, пока лежит хоть немного, а не целый килограмм", () => {
    const menu = (available, by) => ({ cheese: { name: "Сыр на вес", byWeight: true, available, ...(by ? { autoStoppedBy: by } : {}), inventoryItemId: "ch", weight: 1, weightUnit: "kg" } });
    assert.deepEqual(stopChanges(menu(true), { ch: { unit: "kg", quantity: 0.9 } }, ["ch"]), []);
    assert.deepEqual(stopChanges(menu(true), { ch: { unit: "g", quantity: 4 } }, ["ch"]), [{ id: "cheese", name: "Сыр на вес", off: true, by: "ch" }]);
    assert.deepEqual(stopChanges(menu(false, "ch"), { ch: { unit: "kg", quantity: 0.3 } }, ["ch"]), [{ id: "cheese", name: "Сыр на вес", on: true }]);
  });

  await test("заготовка «под заказ»: блюдо зависит от её продуктов", async () => {
    clock += 60000;
    const r = await ok({ action: "count", single: true, lines: [{ itemId: "milk", qty: 0 }], opId: op() });
    assert.deepEqual(r.stop.off.sort(), ["Капучино", "Паста"]);
    clock += 60000;
    const b = await ok({ action: "count", single: true, lines: [{ itemId: "milk", qty: 20 }], opId: op() });
    assert.deepEqual(b.stop.on.sort(), ["Капучино", "Паста"]);
  });

  await test("пересчёт: продажи после подсчёта не теряются, повтор не проводится", async () => {
    const opId = op();
    // Считали при остатке 20 → насчитали 18; пока вводили, касса продала 1 л.
    await T.collection("inventoryItems").doc("milk").update({ quantity: 19 });
    clock += 60000;
    const r = await ok({ action: "count", lines: [{ itemId: "milk", qty: "18", was: 20 }, { itemId: "free", qty: 4, was: 4 }], opId });
    assert.equal((await item("milk")).quantity, 17, "18 посчитали − 1 продали");
    assert.equal(r.changed, 1);
    assert.equal(r.same, 1);
    assert.equal(r.minus, 180, "2 л × 90 ₽");
    const again = await ok({ action: "count", lines: [{ itemId: "milk", qty: "18", was: 20 }], opId });
    assert.equal(again.already, 1);
    assert.equal((await item("milk")).quantity, 17);
    const m = (await moves("milk")).find((x) => x.type === "count");
    assert.equal(m.delta, -2);
    assert.equal(m.reason, "Ревизия");
    assert.equal((await call("owner", { action: "count", lines: [] })).code, 400);
    assert.equal((await call("owner", { action: "count", lines: [{ itemId: "milk", qty: -1 }] })).code, 400);
    assert.equal((await call("owner", { action: "count", lines: [{ itemId: "milk", qty: 1 }, { itemId: "milk", qty: 2 }] })).code, 400);
    assert.equal((await call("owner", { action: "count", lines: Array.from({ length: 401 }, (_, i) => ({ itemId: `i${i}`, qty: 1 })) })).code, 400);
  });

  await test("пересчёт длинным списком — все строки, удалённая не мешает", async () => {
    const big = store.collection("tenants").doc("t1").collection("inventoryItems");
    for (let i = 0; i < 130; i++) await big.doc(`p${i}`).set({ name: `Продукт ${i}`, unit: "pcs", quantity: 5, costPrice: 10 });
    const r = await ok({ action: "count", lines: [...Array.from({ length: 130 }, (_, i) => ({ itemId: `p${i}`, qty: 7, was: 5 })), { itemId: "ghost", qty: 1 }], opId: op() });
    assert.equal(r.changed, 130);
    assert.equal(r.missing, 1);
    assert.equal(r.plus, 2600);
    assert.equal((await item("p129")).quantity, 7);
    for (let i = 0; i < 130; i++) await big.doc(`p${i}`).delete();
  });

  await test("цена закупки: исправить, в том числе в приходе; след в журнале", async () => {
    clock += 60000;
    await ok({ action: "price", itemId: "milk", price: "95,5" });
    assert.equal((await item("milk")).costPrice, 95.5);
    assert.equal((await item("milk")).quantity, 17, "остаток не меняется");
    const m = (await moves("milk")).find((x) => x.type === "receipt");
    assert.equal(m.unitCost, 100, "приход не тронут");
    await ok({ action: "price", itemId: "milk", price: 110, moveId: m.id });
    assert.equal((await moves("milk")).find((x) => x.id === m.id).unitCost, 110);
    const log = (await T.collection("auditLog").get()).docs.map((d) => d.data()).filter((x) => x.action === "stock_price_changed");
    assert.equal(log.length, 2);
    assert.deepEqual([log[0].details.from, log[0].details.to, log[0].details.unit], [90, 95.5, "l"]);
    assert.equal(log[1].details.receipt, true);
    for (const p of [-1, "x", "", "1e999", 1e9]) assert.equal((await call("owner", { action: "price", itemId: "milk", price: p })).code, 400, String(p));
    const beans = (await moves("beans"))[0];
    assert.equal((await call("owner", { action: "price", itemId: "milk", price: 5, moveId: beans.id })).code, 404, "приход другого продукта");
    const w = (await moves("beans")).find((x) => x.type === "writeoff");
    assert.equal((await call("owner", { action: "move", moveId: w.id, price: 5 })).code, 409, "списание — не приход");
    await ok({ action: "move", moveId: m.id, price: 120, supplier: "Ферма", expiresAt: "", setPrice: true });
    const fixed = (await moves("milk")).find((x) => x.id === m.id);
    assert.deepEqual([fixed.unitCost, fixed.supplier, fixed.expiresAt], [120, "Ферма", undefined]);
    assert.equal((await item("milk")).costPrice, 120);
  });

  await test("отмена прихода: остаток и цена как были, второй раз — нет, FIFO не видит", async () => {
    await T.collection("inventoryItems").doc("tea").set({ name: "Чай", unit: "g", quantity: 1000, costPrice: 2000 });
    clock += 60000;
    await ok({ action: "receipt", itemId: "tea", qty: 1, unit: "kg", price: 20000, opId: op() });
    assert.equal((await item("tea")).costPrice, 11000);
    const m = (await moves("tea"))[0];
    clock += 60000;
    const c = await ok({ action: "cancel", moveId: m.id });
    assert.equal(c.quantity, 1000);
    assert.equal(c.costPrice, 2000, "цена вернулась");
    assert.equal((await call("owner", { action: "cancel", moveId: m.id })).body.already, true);
    assert.equal((await item("tea")).quantity, 1000);
    const list = await moves("tea");
    assert.equal(list.length, 2);
    const undo = list.find((x) => x.cancelOf);
    assert.equal(undo.delta, -1000);
    assert.equal((await call("owner", { action: "cancel", moveId: undo.id })).code, 409, "отмену не отменить");
    assert.equal((await call("owner", { action: "move", moveId: m.id, price: 5 })).code, 409, "отменённый приход не правят");
    const f = fifo.fifoItem({ id: "tea", ...(await item("tea")) }, list, { now: clock + 1000 });
    assert.equal(f.batches.length, 1);
    assert.equal(f.batches[0].source, "Начальный остаток");
    assert.equal(f.spent ? f.spent.count || 0 : 0, 0);
    // Продажу и заготовку отсюда не отменить.
    await T.collection("inventoryMovements").doc("sale1").set({ itemId: "tea", type: "writeoff", delta: -5, unit: "g", reason: "Продажа: чек", createdAt: admin.firestore.Timestamp.fromMillis(clock) });
    await T.collection("inventoryMovements").doc("prod1").set({ itemId: "tea", type: "production", delta: 5, unit: "g", createdAt: admin.firestore.Timestamp.fromMillis(clock) });
    assert.equal((await call("owner", { action: "cancel", moveId: "sale1" })).code, 409);
    assert.equal((await call("owner", { action: "cancel", moveId: "prod1" })).code, 409);
    assert.equal((await call("owner", { action: "cancel", moveId: "nope" })).code, 404);
  });

  await test("отмена израсходованного прихода — с подтверждением; цену меняли — не трогаем", async () => {
    await T.collection("inventoryItems").doc("ice").set({ name: "Лёд", unit: "kg", quantity: 0, costPrice: 10 });
    clock += 60000;
    await ok({ action: "receipt", itemId: "ice", qty: 5, price: 50, opId: op() });
    const m = (await moves("ice"))[0];
    await ok({ action: "price", itemId: "ice", price: 33 });
    await ok({ action: "writeoff", itemId: "ice", qty: 4, reason: "Растаял", opId: op() });
    const no = await call("owner", { action: "cancel", moveId: m.id });
    assert.equal(no.code, 409);
    assert.match(no.body.error, /минус/);
    const yes = await ok({ action: "cancel", moveId: m.id, force: true });
    assert.equal(yes.quantity, -4);
    assert.equal(yes.costPrice, 33);
    assert.equal(yes.priceKept, true);
  });

  await test("новый продукт: приход с ценой, повтор — тот же продукт", async () => {
    const opId = op();
    const body = { action: "create", name: "  Сироп   ваниль ", unit: "l", category: "Бар", qty: "2", costPrice: "600", minQuantity: "0,5", gtin: "4601234567890", opId };
    const a = await ok(body);
    const b = await ok(body);
    assert.equal(a.itemId, b.itemId);
    assert.equal(b.already, true);
    const it = await item(a.itemId);
    assert.deepEqual([it.name, it.unit, it.quantity, it.costPrice, it.minQuantity, it.gtin, it.active], ["Сироп ваниль", "l", 2, 600, 0.5, "4601234567890", true]);
    assert.equal((await moves(a.itemId)).length, 1);
    assert.equal((await call("owner", { action: "create", name: "", unit: "l" })).code, 400);
    assert.equal((await call("owner", { action: "create", name: "X", unit: "bucket" })).code, 400);
    assert.equal((await call("owner", { action: "create", name: "X", unit: "l", gtin: "abc" })).code, 400);
    const zero = await ok({ action: "create", name: "Без остатка", unit: "pcs", opId: op() });
    assert.equal((await moves(zero.itemId)).length, 0);
    const long = await ok({ action: "create", name: "я".repeat(500), unit: "pcs", note: "<script>", opId: op() });
    assert.equal((await item(long.itemId)).name.length, 120);
  });

  await test("списание заготовки «под заказ» — уходят продукты её рецепта, одной записью", async () => {
    const inv = (id) => T.collection("inventoryItems").doc(id);
    await inv("cr").set({ name: "Сливки", unit: "l", quantity: 2, costPrice: 400 });
    await inv("sg").set({ name: "Сахар п/ф", unit: "kg", quantity: 0.1, costPrice: 90 });
    await inv("crs").set({ name: "Крем", unit: "l", quantity: 0, madeToOrder: true, recipeOutput: 1,
      recipe: [{ inventoryItemId: "cr", weight: 800, weightUnit: "ml" }, { inventoryItemId: "sg", weight: 100, weightUnit: "g" }] });
    const opId = op();
    const short = await call("owner", { action: "writeoff", itemId: "crs", qty: "2", reason: "Порча", opId });
    assert.equal(short.code, 409);
    assert.match(short.body.error, /Не хватает продуктов: Сахар п\/ф/);
    assert.equal((await item("cr")).quantity, 2, "ничего не списано наполовину");
    const r = await ok({ action: "writeoff", itemId: "crs", qty: "500", unit: "ml", reason: "Порча", opId });
    assert.equal(r.parts.length, 2);
    await ok({ action: "writeoff", itemId: "crs", qty: "500", unit: "ml", reason: "Порча", opId });
    assert.deepEqual([(await item("cr")).quantity, (await item("sg")).quantity, (await item("crs")).quantity], [1.6, 0.05, 0], "повтор не задвоил, у крема минуса нет");
    assert.match((await moves("cr"))[0].reason, /^Порча — Крем, 0,5 л$/);
    for (const id of ["cr", "sg", "crs"]) await inv(id).delete();
  });
  await test("штрихкоды: несколько у продукта, чужой не берём, количество в упаковке уходит с кодом", async () => {
    assert.deepEqual(codesFrom("4601234567893, 14601234567890;04601234567893"), ["04601234567893", "14601234567890"]);
    // одинаково с кассой — те же пары в test/stock_codes_test.dart
    assert.deepEqual(codesFrom("4607001234562 46000128 036000291452 14607001234569"), ["04607001234562", "00000046000128", "00036000291452", "14607001234569"]);
    assert.equal(codesFrom("4601234567893, абв"), null);
    assert.deepEqual(codesFrom(""), []);
    await T.collection("inventoryItems").doc("cd1").set({ name: "Кола", unit: "pcs", quantity: 5, gtin: "4601111111113", codes: ["04601111111113", "14601111111110"], codeQty: { "14601111111110": 24 } });
    await T.collection("inventoryItems").doc("cd2").set({ name: "Квас", unit: "pcs", quantity: 1 });
    const edit = (itemId, codes) => call("owner", { action: "edit", itemId, patch: { codes } });
    const r = await edit("cd2", "4601111111113");
    assert.equal(r.code, 409);
    assert.match(JSON.stringify(r.body || r), /Кола/);
    assert.equal((await edit("cd2", "12")).code, 400);
    assert.equal((await edit("cd1", "4601111111113, 4602222222226")).code, 200);
    let d = (await T.collection("inventoryItems").doc("cd1").get()).data();
    assert.deepEqual([d.gtin, d.codes, d.codeQty], ["4601111111113", ["04601111111113", "04602222222226"], {}]);
    assert.equal((await edit("cd2", "14601111111110")).code, 200, "код освободился");
    assert.equal((await edit("cd1", "")).code, 200);
    d = (await T.collection("inventoryItems").doc("cd1").get()).data();
    assert.deepEqual([d.gtin, d.codes], ["", []]);
    await T.collection("inventoryItems").doc("cd1").delete();
    await T.collection("inventoryItems").doc("cd2").delete();
  });
  await test("правка карточки: лишние поля не проходят, единица пересчитывает всё", async () => {
    await ok({ action: "edit", itemId: "milk", patch: { name: "Молоко 3,2 %", minQuantity: "3", quantity: 999, costPrice: 1, recipe: [1], active: false } });
    const m = await item("milk");
    assert.deepEqual([m.name, m.minQuantity, m.quantity, m.costPrice, m.recipe, m.active, m.category], ["Молоко 3,2 %", 3, 17, 120, undefined, false, "Молочка"]);
    await ok({ action: "edit", itemId: "milk", patch: { active: true } });
    await T.collection("inventoryItems").doc("dough").set({ name: "Тесто", unit: "kg", quantity: 2, minQuantity: 1, costPrice: 90, recipeOutput: 10, recipe: [{ inventoryItemId: "free", weight: 1, weightUnit: "kg" }], zones: { kitchen: 0.5 } });
    await ok({ action: "edit", itemId: "dough", patch: { unit: "g" } });
    const d = await item("dough");
    assert.deepEqual([d.unit, d.quantity, d.minQuantity, d.recipeOutput, d.zones.kitchen, d.costPrice], ["g", 2000, 1000, 10000, 500, 90]);
    assert.equal((await call("owner", { action: "edit", itemId: "milk", patch: { unit: "pcs" } })).code, 409, "литры в штуки — нет");
    assert.equal((await call("owner", { action: "edit", itemId: "milk", patch: { name: " " } })).code, 400);
  });

  await test("удалить: есть в техкартах — отказ с названиями, иначе удаляется, история остаётся", async () => {
    const no = await call("owner", { action: "remove", itemId: "milk" });
    assert.equal(no.code, 409);
    assert.match(no.body.error, /Капучино/);
    assert.match((await call("owner", { action: "remove", itemId: "free" })).body.error, /Тесто/);
    await ok({ action: "remove", itemId: "ice" });
    assert.equal(await item("ice"), undefined);
    assert.ok((await moves("ice")).length > 0);
    assert.equal((await ok({ action: "remove", itemId: "ice" })).already, true);
  });

  await test("карточка: история страницами, где используется, без лишнего", async () => {
    for (let i = 0; i < 95; i++) {
      await T.collection("inventoryMovements").doc(`h${i}`).set({ itemId: "milk", type: "writeoff", delta: -0.1, unit: "l", resultingQty: 1, reason: "Продажа: Стол 1", employeeName: "Сотрудник", sessionId: "s", createdAt: admin.firestore.Timestamp.fromMillis(clock - 86400000 - i * 1000) });
    }
    const c = await ok({ action: "card", itemId: "milk" }, "mgr");
    assert.equal(c.moves.length, 40);
    assert.equal(c.more, true);
    assert.deepEqual(c.dishes.map((d) => d.name), ["Капучино"], "паста — через заготовку");
    assert.deepEqual(c.prepared.map((d) => d.name), ["Соус"]);
    assert.ok(c.dishes[0].cost > 0);
    const seen = new Set(c.moves.map((m) => m.id));
    let before = c.moves[39].at;
    let more = true;
    while (more) {
      const p = await ok({ action: "card", itemId: "milk", before });
      const was = seen.size;
      p.moves.forEach((m) => seen.add(m.id));
      more = p.more && seen.size > was;
      if (p.moves.length) before = p.moves[p.moves.length - 1].at;
    }
    assert.equal(seen.size, (await moves("milk")).length, "вся история");
    const main = await ok({ action: "card", itemId: "milk", view: "main" });
    assert.ok(main.moves.length && main.moves.every((m) => !/^Продажа/.test(m.reason)), "без продаж");
    assert.ok(main.moves.some((m) => m.type === "receipt" && m.canFix));
    assert.ok(!("byUid" in c.moves[0]) && !("sessionId" in c.moves[0]));
  });

  await test("смена единицы: партии и расход считаются в единице строки", async () => {
    const at = (d) => admin.firestore.Timestamp.fromMillis(clock - d * 86400000);
    const it = { id: "x", unit: "kg", quantity: 3, costPrice: 100 };
    const list = [
      { itemId: "x", type: "receipt", unit: "g", delta: 5000, unitCost: 100, createdAt: at(5) },
      { itemId: "x", type: "writeoff", unit: "g", delta: -3000, reason: "Продажа: чек", createdAt: at(4) },
      { itemId: "x", type: "receipt", unit: "kg", delta: 1, unitCost: 200, createdAt: at(3) },
    ];
    const f = fifo.fifoItem(it, list, { now: clock });
    assert.equal(f.fifoValue, 400, "2 кг по 100 + 1 кг по 200");
    const fc = createFoodcost({ ...deps, ownerAlert: async () => {} });
    const res = {};
    await fc.handle({ uid: "owner", body: { tenantId: "t1" } }, res);
    assert.equal(res.code, 200);
    assert.ok(res.body.dishes.find((d) => d.name === "Капучино").lines.length === 2);
  });

  await test("состав порции: заготовка «под заказ» раскрыта, без цены — видно", () => {
    const stock = { m: { name: "Молоко", unit: "l", costPrice: 100 }, s: { name: "Соус", unit: "l", madeToOrder: true, recipeOutput: 1, recipe: [{ inventoryItemId: "m", weight: 500, weightUnit: "ml" }] }, z: { name: "Соль", unit: "kg" } };
    const l = portionLines({ components: [{ inventoryItemId: "s", weight: 100, weightUnit: "ml" }, { inventoryItemId: "z", weight: 5, weightUnit: "g" }] }, stock);
    assert.deepEqual(l.map((x) => [x.name, x.qty, x.price, x.cost]), [["Молоко", 0.05, 100, 5], ["Соль", 0.005, 0, null]]);
  });

  await test("средняя цена: нет остатка или прежней цены — цена прихода", () => {
    assert.equal(averageCost({ unit: "kg", quantity: -5, costPrice: 100 }, 10, 200), 200);
    assert.equal(averageCost({ unit: "g", quantity: 1000, costPrice: 0 }, 1000, 300), 300);
    assert.equal(averageCost({ unit: "g", quantity: 1000, costPrice: 100 }, 1000, 0), 100);
    let s = 7;
    const rnd = () => (s = (s * 16807) % 2147483647) / 2147483647;
    for (let i = 0; i < 2000; i++) {
      const a = 1 + rnd() * 5000;
      const b = 1 + rnd() * 5000;
      const c = averageCost({ unit: "g", quantity: rnd() * 1e5, costPrice: a }, 1 + rnd() * 1e5, b);
      assert.ok(c >= Math.min(a, b) - 0.01 && c <= Math.max(a, b) + 0.01, `${a} ${b} → ${c}`);
    }
  });

  await test("журнал поступлений: накладная одной записью, правка количества и цены, поставщик, отмена", async () => {
    const day = admin.firestore.Timestamp.fromMillis(clock - 5 * 86400000);
    const I = T.collection("inventoryItems");
    const M = T.collection("inventoryMovements");
    await I.doc("ap").set({ name: "Апельсины", unit: "kg", quantity: 2.358, costPrice: 180.76 });
    await I.doc("an").set({ name: "Ананас", unit: "g", quantity: 5150, costPrice: 200 });
    const doc = { type: "receipt", invoiceKey: "scan|77", supplier: "ИП Овощи", reason: "Приход (сканером), ИП Овощи", createdAt: day, employeeName: "Кассир" };
    await M.doc("ja").set({ ...doc, itemId: "ap", itemName: "Апельсины", unit: "kg", delta: 1.288, resultingQty: 2.358, unitCost: 149, prevCost: 219 });
    await M.doc("jb").set({ ...doc, itemId: "an", itemName: "Ананас", unit: "g", delta: 2350, resultingQty: 5150, unitCost: 229, prevCost: 188 });
    const list = await ok({ action: "receipts" });
    const d = list.docs.find((x) => x.supplier === "ИП Овощи");
    assert.deepEqual([d.lines.length, d.lines.map((l) => l.name), d.at], [2, ["Ананас", "Апельсины"], day.toMillis()]);
    assert.equal(list.more, false);

    // Ошиблись в количестве: 12,88, а не 1,288. Средняя цена — как если бы сразу верно.
    let r = await ok({ action: "move", moveId: "ja", qty: "12,88", refit: true });
    assert.equal(r.quantity, 13.95);
    assert.equal((await item("ap")).quantity, 13.95);
    assert.equal((await item("ap")).costPrice, averageCost({ unit: "kg", quantity: 1.07, costPrice: 219 }, 12.88, 149));
    let m = (await M.doc("ja").get()).data();
    assert.deepEqual([m.delta, m.resultingQty, m.wasQty], [12.88, 13.95, 1.288]);
    // Вторая правка помнит самое первое количество; цена и срок — вместе.
    r = await ok({ action: "move", moveId: "ja", qty: 2, price: 100, expiresAt: "2027-01-05", refit: true });
    m = (await M.doc("ja").get()).data();
    assert.deepEqual([m.delta, m.unitCost, m.wasQty, m.expiresAt, r.priceKept], [2, 100, 1.288, "2027-01-05", false]);
    assert.equal((await item("ap")).costPrice, averageCost({ unit: "kg", quantity: 1.07, costPrice: 219 }, 2, 100));

    // Цену закупки с тех пор поменяли — её не трогаем, количество исправляем.
    r = await ok({ action: "move", moveId: "jb", qty: 2000, price: 210, refit: true });
    assert.equal(r.priceKept, true);
    assert.deepEqual([(await item("an")).quantity, (await item("an")).costPrice], [4800, 200]);

    // Часть уже продали: уменьшить до минуса — только с согласия.
    await I.doc("an").update({ quantity: 500 });
    await assert.rejects(() => ok({ action: "move", moveId: "jb", qty: 100, refit: true }), /минус/);
    await ok({ action: "move", moveId: "jb", qty: 100, refit: true, force: true });
    assert.equal((await item("an")).quantity, -1400);
    for (const bad of [0, -3, "abc", 1e12]) await assert.rejects(() => ok({ action: "move", moveId: "jb", qty: bad, refit: true }), undefined, String(bad));

    await ok({ action: "docSupplier", moveIds: ["ja", "jb"], supplier: "ООО «Фрукты»" });
    m = (await M.doc("jb").get()).data();
    assert.deepEqual([m.supplier, m.reason], ["ООО «Фрукты»", "Приход (сканером), ООО «Фрукты»"]);
    await ok({ action: "docSupplier", moveIds: ["ja", "jb"], supplier: "" });
    assert.equal((await M.doc("jb").get()).data().reason, "Приход (сканером)");

    // Отмена накладной: обе строки, один раз; остатки — как до прихода.
    await assert.rejects(() => ok({ action: "cancelDoc", moveIds: ["ja", "jb"] }), /минус/);
    r = await ok({ action: "cancelDoc", moveIds: ["ja", "jb"], force: true });
    assert.equal(r.cancelled, 2);
    assert.deepEqual([(await item("ap")).quantity, (await item("ap")).costPrice, (await item("an")).quantity], [1.07, 219, -1500]);
    assert.equal((await ok({ action: "cancelDoc", moveIds: ["ja", "jb"], force: true })).cancelled, 0);
    await assert.rejects(() => ok({ action: "move", moveId: "ja", qty: 5, refit: true }), /нельзя/);
    await assert.rejects(() => ok({ action: "cancelDoc", moveIds: [] }), /не указана/);

    // Накладную правят, а не отменяют: строка возвращается, новый товар
    // дописывается — и всё это та же накладная с тем же временем.
    const back = { action: "docAdd", moveId: "ja", itemId: "ap", qty: 2, price: 100, expiresAt: "2027-01-05", opId: "back0001" };
    r = await ok(back);
    assert.deepEqual([r.quantity, (await item("ap")).quantity], [3.07, 3.07]);
    assert.equal((await item("ap")).costPrice, averageCost({ unit: "kg", quantity: 1.07, costPrice: 219 }, 2, 100), "как у прихода, проведённого сразу верно");
    assert.equal((await ok(back)).already, true, "повтор после обрыва связи");
    assert.equal((await item("ap")).quantity, 3.07);
    await I.doc("kv").set({ name: "Квас", unit: "l", quantity: 0, costPrice: 0 });
    await ok({ action: "docAdd", moveId: "ja", itemId: "kv", qty: "1,5", price: 80, opId: "add00001" });
    const one = (await ok({ action: "receipts" })).docs.filter((x) => x.at === day.toMillis());
    assert.equal(one.length, 1, "накладная по-прежнему одна");
    assert.deepEqual(one[0].lines.filter((l) => !l.cancelled).map((l) => [l.name, l.delta, l.unitCost]), [["Апельсины", 2, 100], ["Квас", 1.5, 80]]);
    for (const bad of [{ qty: 0 }, { qty: -1 }, { itemId: "нет" }, { moveId: "net_takoy" }, { price: -5 }]) {
      await assert.rejects(() => ok({ ...back, opId: "bad00001", ...bad }), undefined, JSON.stringify(bad));
    }
    // «Вернуть» одну и ту же строку с двух экранов — на склад она вернётся раз.
    const again = { ...back, restores: "jb", itemId: "an", qty: 1, unit: "g", price: 300 };
    const before = (await item("an")).quantity;
    const both = await Promise.allSettled(["twice001", "twice002", "twice003"].map((opId) => ok({ ...again, opId })));
    assert.deepEqual([both.filter((x) => x.status === "fulfilled").length, (await item("an")).quantity], [1, before + 1]);
    assert.match(both.find((x) => x.status === "rejected").reason.message, /уже вернули/);
    await assert.rejects(() => ok({ ...again, opId: "live0001", restores: "net_stroki" }), /не найдена/);
    await assert.rejects(() => ok({ ...again, opId: "other001", itemId: "kv" }), undefined, "строка другого товара");
    // Взята в долг и оплачена: дописали товар — долг снова открыт, оплаты
    // остаются у своей строки.
    await M.doc("da").set({ ...doc, invoiceKey: "", itemId: "kv", itemName: "Квас", unit: "l", delta: 1, resultingQty: 1, unitCost: 80, prevCost: 0, onCredit: true, creditOpen: false, pays: [{ amount: 80, at: day }] });
    await ok({ action: "docAdd", moveId: "da", itemId: "ap", qty: 1, price: 50, opId: "debt0001" });
    const debt = await M.where("invoiceKey", "==", "manual|da").get();
    assert.deepEqual(debt.docs.map((x) => [x.data().creditOpen, !!x.data().pays]), [[true, true], [true, false]]);
    assert.ok(debt.docs[1].id > debt.docs[0].id);
    // Сервер перезапустился, не успев открыть долг, — доделает повтор.
    for (const x of debt.docs) await x.ref.update({ creditOpen: false });
    assert.equal((await ok({ action: "docAdd", moveId: "da", itemId: "ap", qty: 1, price: 50, opId: "debt0001" })).already, true);
    assert.deepEqual((await M.where("invoiceKey", "==", "manual|da").get()).docs.map((x) => x.data().creditOpen), [true, true]);
    // Смену поставщика видно в журнале действий.
    await ok({ action: "docSupplier", moveIds: ["da"], supplier: "ООО «Новый»" });
    assert.ok((await T.collection("auditLog").get()).docs.some((x) => x.data().action === "stock_supplier_changed" && x.data().details.to === "ООО «Новый»"));
    // Продажу приходом не исправить.
    await M.doc("sale1").set({ itemId: "ap", unit: "kg", type: "writeoff", delta: -1, reason: "Продажа: Стол 1", createdAt: day });
    await assert.rejects(() => ok({ action: "move", moveId: "sale1", qty: 5 }), /нельзя/);
  });

  await test("журнал поступлений: страницы — ни одна накладная не теряется и не режется", async () => {
    const M = T.collection("inventoryMovements");
    for (let n = 0; n < 9; n++) {
      const at = admin.firestore.Timestamp.fromMillis(clock - (100 + n) * 86400000);
      for (let i = 0; i < 100; i++) await M.doc(`pg${n}_${i}`).set({ itemId: "milk", itemName: "Молоко", unit: "l", type: "receipt", delta: 1, resultingQty: 1, invoiceKey: `k${n}`, supplier: `П${n}`, createdAt: at });
    }
    const got = new Map();
    let before = 0;
    for (let i = 0; i < 12; i++) {
      const p = await ok({ action: "receipts", before });
      for (const d of p.docs) got.set(d.id, d.lines.length);
      if (!p.more) break;
      before = p.next;
    }
    assert.deepEqual([...got].filter(([id]) => /^k\d@/.test(id)).map(([, n]) => n), Array(9).fill(100));
  });

  await test("одновременные приходы и списания — ни одного не потеряно", async () => {
    await T.collection("inventoryItems").doc("race").set({ name: "Гонка", unit: "pcs", quantity: 0, costPrice: 10 });
    await Promise.all(Array.from({ length: 60 }, (_, i) => (i % 3 ? ok({ action: "receipt", itemId: "race", qty: 2, price: 10, opId: op() }) : ok({ action: "writeoff", itemId: "race", qty: 1, reason: "Бой", force: true, opId: op() }))));
    assert.equal((await item("race")).quantity, 60);
    assert.equal((await moves("race")).reduce((n, m) => n + m.delta, 0), 60);
  });

  console.log(`stock: ${passed} проверок${process.exitCode ? ", есть ошибки" : ""}`);
})().catch((e) => { console.error(e); process.exit(1); });
