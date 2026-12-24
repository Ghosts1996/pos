"use strict";
// Фудкост-сторож и заявка на закупку (foodcost.js): себестоимость как в
// кассе (брутто с отходом / порции рецепта × цена за кг/л/шт), сигнал о
// подорожании с причиной — один раз, заявка по расходу и минимуму.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "foodcost-"));
const PORT = 8092;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: process.env.TELEGRAM_SECRET_KEY || "foodcost-secret-key-0123456789ab",
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const fc = require("./foodcost");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const doc = (p) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop());
const set = (p, d) => doc(p).set(d);
const DAY = 86400000;

function call(p, token, body) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method: "POST",
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => { let j = null; try { j = JSON.parse(raw); } catch (_) {} resolve({ status: res.statusCode, json: j }); });
    });
    req.on("error", reject);
    req.end(JSON.stringify(body || {}));
  });
}

const tests = [];
const test = (n, f) => tests.push([n, f]);
const stock = {
  beef: { name: "Говядина", unit: "kg", costPrice: 600, quantity: 2, minQuantity: 0 },
  beet: { name: "Свёкла", unit: "g", costPrice: 50, quantity: 5000, minQuantity: 1000 },
  milk: { name: "Молоко", unit: "l", costPrice: 90, quantity: 0.5, minQuantity: 1 },
  cup: { name: "Стакан", unit: "pcs", costPrice: 4, quantity: 30, minQuantity: 0 },
};
const menu = {
  borsch: { name: "Борщ", price: 400, recipePortions: 10, components: [
    { inventoryItemId: "beef", weight: 2, weightUnit: "kg", lossPercent: 20 }, // брутто 2,5 кг на 10 порций
    { inventoryItemId: "beet", weight: 1500, weightUnit: "g" },
  ] },
  latte: { name: "Латте", price: 200, components: [{ inventoryItemId: "milk", weight: 200, weightUnit: "ml" }, { inventoryItemId: "cup", weight: 1, weightUnit: "pcs" }] },
  cola: { name: "Кола", price: 150, inventoryItemId: "cup", weight: 1, weightUnit: "pcs" },
  tea: { name: "Чай", price: 100 },
};

test("себестоимость порции — как в кассе", () => {
  const b = fc.portionCost(menu.borsch, stock);
  // говядина 2,5 кг × 600 / 10 = 150 ₽; свёкла 1,5 кг × 50 / 10 = 7,5 ₽
  assert.equal(Math.round(b.cost * 100) / 100, 157.5);
  assert.equal(Math.round(fc.portionCost(menu.latte, stock).cost * 100) / 100, 22);
  assert.equal(fc.portionCost(menu.tea, stock), null, "без техкарты — не считаем");
  assert.equal(fc.portionCost(menu.borsch, { ...stock, beet: { ...stock.beet, costPrice: 0 } }), null, "нет цены продукта — не считаем");
  const list = fc.menuCosts(menu, stock);
  assert.equal(list[0].name, "Борщ");
  assert.equal(list[0].pct, 39.4);
});

test("вложенные техкарты: заготовка «под заказ» и заготовка без цены — по продуктам", () => {
  const stock = {
    flour: { name: "Мука", unit: "kg", costPrice: 60 },
    butter: { name: "Масло", unit: "g", costPrice: 1000 },
    sugar: { name: "Сахар", unit: "g", costPrice: 90 },
    egg: { name: "Яйцо", unit: "pcs", costPrice: 12 },
    dough: { name: "Тесто", unit: "g", madeToOrder: true, recipeOutput: 800, costPrice: 999,
      recipe: [{ inventoryItemId: "flour", weight: 500, weightUnit: "g" }, { inventoryItemId: "butter", weight: 200, weightUnit: "g" }, { inventoryItemId: "egg", weight: 2, weightUnit: "pcs" }] },
    cream: { name: "Крем", unit: "g", recipeOutput: 200,
      recipe: [{ inventoryItemId: "butter", weight: 100, weightUnit: "g" }, { inventoryItemId: "sugar", weight: 100, weightUnit: "g" }] },
    cake: { name: "Корж", unit: "g", madeToOrder: true, recipeOutput: 500,
      recipe: [{ inventoryItemId: "dough", weight: 400, weightUnit: "g" }, { inventoryItemId: "cream", weight: 100, weightUnit: "g" }] },
    loopA: { name: "A", unit: "g", madeToOrder: true, recipeOutput: 100, recipe: [{ inventoryItemId: "loopB", weight: 100, weightUnit: "g" }] },
    loopB: { name: "B", unit: "g", madeToOrder: true, recipeOutput: 100, recipe: [{ inventoryItemId: "loopA", weight: 100, weightUnit: "g" }] },
  };
  const nap = { name: "Наполеон", price: 350, components: [{ inventoryItemId: "cake", weight: 125, weightUnit: "g" }] };
  const pc = fc.portionCost(nap, stock);
  assert.equal(Math.round(pc.cost * 1000) / 1000, 45.375);
  assert.equal(Math.round(pc.parts.butter * 100) / 100, 37.5, "масло из теста и крема — одной строкой");
  assert.equal(fc.portionCost({ name: "Петля", price: 100, components: [{ inventoryItemId: "loopA", weight: 10, weightUnit: "g" }] }, stock), null, "петля — не считаем");
});

test("FIFO: расход из самой старой партии, потери отдельно, начальный остаток", () => {
  const fifo = require("./stock-fifo");
  const now = Date.UTC(2026, 11, 4);
  const at = (d) => T(now - d * DAY);
  // Масло, г: было 1000 г до журнала (по 800 ₽/кг), пришло 2000 г по 1000 ₽/кг, потом 1000 г по 1200 ₽/кг.
  const item = { id: "butter", name: "Масло", unit: "g", quantity: 2300, costPrice: 1050 };
  const moves = [
    { itemId: "butter", type: "receipt", delta: 2000, unitCost: 1000, createdAt: at(20), supplier: "ООО Молоко" },
    { itemId: "butter", type: "writeoff", delta: -1500, reason: "Продажа: Наполеон ×12", createdAt: at(10) },
    { itemId: "butter", type: "receipt", delta: 1000, unitCost: 1200, createdAt: at(5) },
    { itemId: "butter", type: "writeoff", delta: -200, reason: "Порча / истёк срок", createdAt: at(2) },
  ];
  // начальный остаток = 2300 − (2000 − 1500 + 1000 − 200) = 1000 г; цена — первая известная (1000 ₽/кг)
  const r = fifo.fifoItem(item, moves, { now, from: now - 30 * DAY, to: now });
  // Продажа 1500 г: 1000 г начального по 1000 + 500 г прихода по 1000 = 1500 ₽
  assert.equal(r.spent.sale, 1500);
  // Порча 200 г — из партии 20 дней (осталось 1500 г по 1000) = 200 ₽
  assert.equal(r.spent.loss, 200);
  assert.equal(r.batches.length, 2);
  assert.deepEqual(r.batches.map((b) => [b.left, b.cost, b.days]), [[1300, 1000, 20], [1000, 1200, 5]]);
  assert.equal(r.fifoValue, 1300 + 1200);
  assert.equal(r.avgValue, 2.3 * 1050);
  assert.equal(r.batches[0].source, "ООО Молоко");
  assert.equal(r.oldestDays, 20);
  // Продали в минус: сверх партий — по цене закупки.
  const minus = fifo.fifoItem({ id: "x", name: "X", unit: "pcs", quantity: -2, costPrice: 50 },
    [{ itemId: "x", type: "receipt", delta: 3, unitCost: 40, createdAt: at(3) }, { itemId: "x", type: "writeoff", delta: -5, reason: "Продажа: X ×5", createdAt: at(1) }],
    { now, from: now - 7 * DAY, to: now });
  assert.equal(minus.spent.sale, 3 * 40 + 2 * 50);
  assert.equal(minus.uncovered, 2);
  assert.equal(minus.batches.length, 0);
  const rep = fifo.fifoReport({ butter: item, off: { name: "Выкл", unit: "g", active: false, quantity: 5 } }, moves, { now, from: now - 30 * DAY, to: now });
  assert.equal(rep.items.length, 1, "выключенные позиции не считаем");
  assert.equal(rep.totals.fifoValue, 2500);
});

test("себестоимость продаж: выключенный и удалённый продукт, возврат и переоткрытый чек", () => {
  const fifo = require("./stock-fifo");
  const now = Date.UTC(2026, 11, 20);
  const at = (d) => now - d * 86400000;
  const opts = { now, from: now - 30 * 86400000, to: now };
  const m = (itemId, type, delta, d, x = {}) => ({ itemId, type, delta, unit: "pcs", createdAt: at(d), ...x });
  const moves = [
    m("off", "receipt", 10, 20, { unitCost: 100 }), m("off", "writeoff", -4, 10, { reason: "Продажа: Чай" }),
    m("del", "receipt", 5, 20, { unitCost: 60 }), m("del", "writeoff", -5, 9, { reason: "Продажа: Сок" }),
    m("on", "receipt", 10, 20, { unitCost: 50 }), m("on", "writeoff", -2, 8, { reason: "Продажа: Кофе" }),
    m("on", "refund", 2, 7, { reason: "Чек открыт заново" }), m("on", "writeoff", -2, 6, { reason: "Продажа: Кофе" }),
  ];
  const stock = { off: { name: "Чай", unit: "pcs", active: false, quantity: 6 }, on: { name: "Кофе", unit: "pcs", quantity: 8, costPrice: 50 } };
  const r = fifo.fifoReport(stock, moves, opts);
  assert.equal(r.items.length, 1, "в остатках — только действующий");
  assert.equal(r.totals.sale, 400 + 300 + 100);
  assert.equal(fifo.outKind({ type: "writeoff", reason: "Отмена возврата" }), "sale");
});

test("сигнал: подорожало и выше порога — с причиной; не подорожало — тишина", () => {
  const prev = { dishes: { borsch: { cost: 120, pct: 30 }, latte: { cost: 22, pct: 11 } }, prices: { beef: 450, beet: 50 } };
  const a = fc.costAlerts(fc.menuCosts(menu, stock), prev, stock, { threshold: 35 });
  assert.equal(a.length, 1);
  assert.equal(a[0].reason.name, "Говядина");
  const text = fc.alertText(a, { venue: "Кафе" });
  assert.match(text, /Борщ: 30% → 39,4%/);
  assert.match(text, /подорожал продукт «Говядина»: 450 ₽ → 600 ₽ за кг/);
  assert.equal(fc.costAlerts(fc.menuCosts(menu, stock), { dishes: { borsch: { cost: 157.5, pct: 39.4 } }, prices: {} }, stock).length, 0);
});

test("заявка на закупку: расход за 14 дней и минимум", () => {
  const used = { beef: 14, beet: 2800, milk: 7 }; // 1 кг/день, 200 г/день, 0,5 л/день
  const list = fc.purchaseList(stock, used, { coverDays: 3 });
  const by = Object.fromEntries(list.map((x) => [x.id, x]));
  assert.equal(by.beef.order, 1, "нужно 3 кг, есть 2 → 1 кг");
  // Ниже порога берём до двойного, как в кассе: до порога — и продукт остался бы в «мало».
  assert.equal(by.milk.order, 1.5, "нужно max(1,5; 1 × 2) = 2 л, есть 0,5 → 1,5 л");
  assert.ok(!by.beet, "свёклы 5 кг хватает (нужно 1 кг минимум)");
  assert.ok(!by.cup, "стаканы без расхода и минимума — не заказываем");
  assert.match(fc.orderText(list, { venue: "Кафе" }), /Говядина — 1 кг/);
});

test("заявка на закупку: блюда в стопе — все недостающие продукты, без порога и расхода", () => {
  const st = {
    cream: { name: "Сливки", unit: "l", quantity: 0 }, pasta: { name: "Паста", unit: "kg", quantity: 0.05 },
    tom: { name: "Томаты", unit: "kg", quantity: -2 },
    sauce: { name: "Соус", unit: "l", quantity: 0, recipeOutput: 1, recipe: [{ inventoryItemId: "tom", weight: 2, weightUnit: "kg" }] },
    foam: { name: "Пена", unit: "ml", quantity: 0, madeToOrder: true, recipeOutput: 100, recipe: [{ inventoryItemId: "cream", weight: 100, weightUnit: "ml" }] },
    oyster: { name: "Устрицы", unit: "pcs", quantity: 0 },
  };
  const c = (id, weight, weightUnit) => ({ inventoryItemId: id, weight, weightUnit });
  const mn = {
    a: { name: "Карбонара", available: false, autoStoppedBy: "cream", components: [c("cream", 100, "ml"), c("pasta", 120, "g")] },
    b: { name: "Паста с соусом", components: [c("sauce", 100, "ml")] },
    d: { name: "Капучино", components: [c("foam", 150, "ml")] },
    e: { name: "Устрицы на льду", available: false, components: [c("oyster", 6, "pcs")] },
  };
  const list = fc.purchaseList(st, {}, { menu: mn });
  assert.deepEqual(Object.fromEntries(list.map((x) => [x.name, x.order])), { Паста: 1.5, Сливки: 1.5, Томаты: 2 }, "заготовку не покупают, снятое руками не докупаем");
  assert.match(list.find((x) => x.id === "cream").why, /^в стопе: Карбонара, Капучино$/);
  assert.deepEqual(list.find((x) => x.id === "tom").dishes, ["Паста с соусом"]);
});

test("заказанное поставщику второй раз не просим", () => {
  const now = Date.UTC(2026, 11, 24);
  const at = (d) => T(now - d * DAY);
  const st = { milk: { name: "Молоко", unit: "l", quantity: 0 }, beef: { name: "Говядина", unit: "g", quantity: 0 } };
  const line = (itemId, qty, unit) => ({ itemId, qty, unit });
  const orders = [
    { status: "sent", createdAt: at(1), lines: [line("milk", 10, "l")] },
    { status: "sent", createdAt: at(3), lines: [line("milk", 5, "l"), line("beef", 5, "kg")] },
    { status: "sent", createdAt: at(12), lines: [line("milk", 100, "l")] },
    { status: "cancelled", createdAt: at(1), lines: [line("milk", 7, "l")] },
  ];
  const come = (itemId, delta, unit, d, extra) => ({ itemId, delta, unit, type: "receipt", createdAt: at(d), ...extra });
  const moves = [come("milk", 8, "l", 0), come("milk", 50, "l", 13), come("milk", 9, "l", 0, { cancelled: true }), come("beef", 4600, "g", 0)];
  const recent = orders.filter((o) => o.createdAt.toMillis() > now - 10 * DAY);
  assert.deepEqual(fc.orderedOnWay(recent, moves, st, now), { milk: 7 }, "приход закрыл старый заказ; недовес говядины — приехала");
  assert.deepEqual(fc.orderedOnWay([orders[2]], [], st, now), {}, "12 дней не едет — больше не ждём");
  assert.deepEqual(fc.orderedOnWay([orders[3]], [], st, now), {});
  const list = (onWay) => fc.purchaseList(st, { milk: 28 }, { coverDays: 5, days: 14, onWay }).map((x) => x.order);
  assert.deepEqual([list({}), list({ milk: 7 }), list({ milk: 10 })], [[10], [3], []]);
});

test("кабинет: сводка и настройки; сторож шлёт один раз; чужому — 403", async () => {
  const sign = async (email) => (await call("/auth/signup", null, { email, password: "secret-123456" })).json;
  const me = await sign("owner-fc@test.ru");
  const other = await sign("other-fc@test.ru");
  await set("tenants/f1", { name: "Кафе", status: "active", ownerUserId: me.uid, timezone: "Europe/Moscow" });
  await set(`tenantMembers/f1_${me.uid}`, { tenantId: "f1", userId: me.uid, role: "owner", status: "active" });
  for (const [id, x] of Object.entries(stock)) await set(`tenants/f1/inventoryItems/${id}`, { ...x, costPrice: id === "beef" ? 450 : x.costPrice });
  for (const [id, x] of Object.entries(menu)) await set(`tenants/f1/menuItems/${id}`, x);
  await set("tenants/f1/inventoryMovements/m1", { itemId: "beef", type: "writeoff", delta: -14, createdAt: T(Date.now() - 2 * DAY) });
  await set("tenants/f1/inventoryMovements/m2", { itemId: "beef", type: "receipt", delta: 50, createdAt: T(Date.now() - DAY) });

  let r = await call("/foodcost", me.idToken, { tenantId: "f1" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.equal(r.json.dishes.length, 3);
  assert.ok(r.json.order.some((x) => x.id === "beef"), "говядина в заявке (приход не считается расходом)");
  await set("tenants/f1/purchaseOrders/o1", { status: "sent", createdAt: T(Date.now()), lines: [{ itemId: "beef", qty: 5000, unit: "kg" }] });
  r = await call("/foodcost", me.idToken, { tenantId: "f1" });
  assert.ok(!r.json.order.some((x) => x.id === "beef"), "говядину уже заказали на кассе — в заявке её нет");
  await doc("tenants/f1/purchaseOrders/o1").delete();
  r = await call("/foodcost", me.idToken, { tenantId: "f1", action: "settings", settings: { threshold: 35, coverDays: 5, orderDaily: true, orderHour: 16 } });
  assert.equal(r.json.settings.coverDays, 5);
  assert.equal(r.json.settings.orderDaily, true);
  assert.equal((await call("/foodcost", other.idToken, { tenantId: "f1" })).status, 403);
  r = await call("/foodcost", me.idToken, { tenantId: "f1", action: "fifo", days: 30 });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  const beefF = r.json.items.find((x) => x.id === "beef");
  assert.ok(beefF && beefF.batches.length >= 1, "у говядины есть партии");
  assert.equal((await call("/foodcost", other.idToken, { tenantId: "f1", action: "fifo" })).status, 403);

  const sent = [];
  const mod = fc.createFoodcost({ db: () => store, admin, verifyAuth: null, parseJsonBody: null, sendJson: null, HttpError: Error, requireTenantRole: null,
    ownerAlert: async (tid, text) => { sent.push(text); return true; } });
  assert.equal(await mod.checkTenant("f1", { venue: "Кафе" }), 0, "первая проверка только запоминает");
  await doc("tenants/f1/inventoryItems/beef").set({ costPrice: 600 }, { merge: true });
  assert.equal(await mod.checkTenant("f1", { venue: "Кафе" }), 1);
  assert.match(sent[0], /подорожал продукт «Говядина»/);
  assert.equal(await mod.checkTenant("f1", { venue: "Кафе" }), 0, "повторно о том же — нет");
});

(async () => {
  await new Promise((r) => setTimeout(r, 300));
  let ok = 0;
  for (const [name, fn] of tests) {
    try { await fn(); ok++; } catch (e) { console.error("FAIL", name, e); process.exitCode = 1; }
  }
  console.log(`foodcost: ${ok} из ${tests.length} проверок`);
  process.exit(process.exitCode || 0);
})();
