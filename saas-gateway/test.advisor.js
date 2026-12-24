"use strict";
// «Что сделать сегодня» (advisor.js): советы по цифрам заведения без ИИ —
// поднять цену при высоком фудкосте (с отменой), заявка на закупку в бот,
// стоп-лист для позиций без продаж 30 дней (с отменой; новые блюда не
// трогаем), подозрительные действия, старые долги, плохие оценки; «Скрыть»
// на 7 дней; права и защита от устаревшего совета.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createFoodcost } = require("./foodcost");
const { createAntifraud } = require("./antifraud");
const A = require("./advisor");

const TID = "t1";
const DAY = 86400000;
const store = createLocalDb({ admin });
// Позиции меню «созданы» сейчас, а часы сервиса — на 40 дней вперёд: так
// они старше 30 дней, и «ни разу не продавались» становится заметно.
let clock = Date.now() + 40 * DAY;
const sent = [];
let botOn = true;
const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager", [`${TID}_emp`]: "employee" };
const deps = {
  db: () => store, admin, now: () => clock, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  ownerAlert: async (tid, text) => { if (!botOn) return false; sent.push(text); return true; },
};
const foodcost = createFoodcost(deps);
const antifraud = createAntifraud(deps);
const wallet = { summary: async () => ({ settings: { remindDays: 14 }, debt: { overdue: 2, overdueSum: 3500, count: 3, total: 4200 }, deposit: { total: 0, count: 0 } }) };
const reviews = { summary: async () => ({ week: { days: 7, count: 6, avg: 3.7, low: 2 } }) };
const adv = A.createAdvisor({ ...deps, foodcost, antifraud, wallet, reviews });
const call = async (uid, body) => {
  const res = {};
  try { await adv.handle({ uid, body: { tenantId: TID, ...body } }, res); } catch (e) { res.code = e.status; res.body = { error: e.message }; }
  return res;
};
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const t = store.collection("tenants").doc(TID);

(async () => {
  // Чистые правила.
  assert.equal(A.suggestPrice(189, 450, 35), 600, "фудкост 32%: 189 / 0,32 = 590,6 → вверх до кратного 10 ₽");
  assert.equal(A.suggestPrice(100, 500, 35), null, "цена уже выше нужной — совета нет");
  assert.equal(A.suggestPrice(900, 2400, 35) % 50, 0, "дорогие блюда — шаг 50 ₽");
  const sales = A.lastSales([
    { status: "closed", closedAt: ts(1000), orderItems: [{ menuItemId: "a", qty: 1 }] },
    { status: "closed", closedAt: ts(2000), training: true, orderItems: [{ menuItemId: "b", qty: 1 }] },
    { status: "closed", closedAt: ts(3000), refunded: true, orderItems: [{ menuItemId: "c", qty: 1 }] },
  ]);
  assert.deepEqual(Object.keys(sales.last), ["a"], "учебные и возвращённые чеки — не продажи");

  // Данные заведения.
  await t.set({ name: "Колибри", status: "active" });
  await t.collection("settings").doc("foodcost").set({ threshold: 35 });
  await t.collection("inventoryItems").doc("flour").set({ name: "Мука", unit: "g", quantity: 200, minQuantity: 1000, costPrice: 60 });
  await t.collection("inventoryItems").doc("beef").set({ name: "Говядина", unit: "g", quantity: 5000, costPrice: 900 });
  await t.collection("inventoryItems").doc("salt").set({ name: "Соль", unit: "g", quantity: 3000, costPrice: 0 });
  const menu = {
    pasta: { name: "Паста", price: 450, components: [{ inventoryItemId: "beef", weight: 200, weightUnit: "g" }] }, // 180 ₽ → 40%
    steak: { name: "Стейк", price: 300, components: [{ inventoryItemId: "beef", weight: 300, weightUnit: "g" }] }, // 270 ₽ → 90% — проверить техкарту
    bread: { name: "Хлеб", price: 100, components: [{ inventoryItemId: "flour", weight: 100, weightUnit: "g" }] }, // 6 ₽ → 6%
    soup: { name: "Суп дня", price: 250, components: [{ inventoryItemId: "salt", weight: 5, weightUnit: "g" }] }, // нет цены соли
    tea: { name: "Чай", price: 150, modifierGroups: [{ name: "Первое", options: [{ name: "Борщ", menuItemId: "inside" }] }] },
    old: { name: "Морс клюквенный", price: 120 },
    inside: { name: "Борщ из комбо", price: 300 },
    gone: { name: "Сезонный салат", price: 390, available: false },
  };
  for (const [id, m] of Object.entries(menu)) await t.collection("menuItems").doc(id).set(m);
  // Продажи: всё, кроме «Морса», продавалось на этой неделе (≥ 30 чеков); «Морс» — 45 дней назад.
  for (let i = 0; i < 32; i++) {
    await t.collection("sessions").doc(`s${i}`).set({ status: "closed", closedAt: ts(clock - (i % 7 + 1) * DAY),
      orderItems: ["pasta", "steak", "bread", "soup", "tea"].map((id) => ({ menuItemId: id, qty: 1, price: menu[id].price })) });
  }
  await t.collection("sessions").doc("old1").set({ status: "closed", closedAt: ts(clock - 45 * DAY), orderItems: [{ menuItemId: "old", qty: 2, price: 120 }, { menuItemId: "inside", qty: 1, price: 300 }] });
  // Мука уходит быстро — закупка.
  for (let i = 0; i < 10; i++) await t.collection("inventoryMovements").doc(`mv${i}`).set({ itemId: "flour", type: "writeoff", delta: -300, reason: "Продажа", createdAt: ts(clock - i * DAY) });
  // Подозрительное — закрытие без оплаты.
  await t.collection("auditLog").doc("a1").set({ action: "closed_without_payment", createdAt: ts(clock - 3600e3), employeeName: "staff:e1", amount: 2400 });

  // Права.
  assert.equal((await call("emp", {})).code, 403, "сотруднику советов нет");
  const mgr = await call("mgr", {});
  assert.equal(mgr.code, 200);
  assert.equal(mgr.body.canAct, false, "управляющий видит, но не делает");
  assert.equal((await call("mgr", { action: "do", key: "x" })).code, 403);

  const r = await call("owner", { fresh: true });
  assert.equal(r.code, 200);
  assert.equal(r.body.canAct, true);
  const keys = r.body.cards.map((c) => c.key);
  const card = (pre) => r.body.cards.find((c) => c.key.startsWith(pre));
  assert.ok(keys[0] === "fraud", `подозрительное — первым: ${keys.join(", ")}`);
  assert.match(card("fraud").title, /1 подозрительное действие/);
  assert.match(card("fraud").text, /1 закрытие без оплаты — на 2\s400\s₽/);
  const price = card("price:pasta");
  assert.ok(price, "совет поднять цену пасты");
  assert.deepEqual([price.action.type, price.action.from, price.action.to], ["price", 450, 570]);
  assert.match(price.text, /Фудкост 40% — выше вашего порога 35%/);
  assert.ok(card("check:steak"), "стейк 90%: поднимать вдвое — нет, проверить техкарту");
  assert.equal(card("check:steak").action.type, "nav");
  assert.ok(card("order:"), "закупка муки");
  assert.match(card("order:").text, /Мука/);
  assert.ok(card("uncosted:"), "у супа нет себестоимости");
  const stop = card("stop:");
  assert.ok(stop, "стоп-лист для непродающихся");
  assert.deepEqual(stop.items, ["Морс клюквенный"], "чай продаётся, выключенный салат не предлагаем");
  assert.ok(card("debts:") && /3\s500\s₽/.test(card("debts:").title));
  assert.ok(card("reviews:"));
  assert.ok(r.body.cards.length <= 8);

  // «Сделать»: цена.
  assert.equal((await call("owner", { action: "do", key: "price:pasta:999" })).code, 409, "устаревший совет");
  let d = await call("owner", { action: "do", key: price.key });
  assert.equal(d.code, 200, JSON.stringify(d.body));
  assert.equal((await t.collection("menuItems").doc("pasta").get()).data().price, 570);
  let l = await call("owner", {});
  assert.ok(!l.body.cards.some((c) => c.key.startsWith("price:pasta")), "сделанный совет пропал");
  assert.match(l.body.done[0].title, /Цена «Паста»: 450\s₽ → 570\s₽/);
  assert.equal(l.body.done[0].canUndo, true);
  // Отмена — цена назад; повторно — нельзя.
  assert.equal((await call("owner", { action: "undo", id: l.body.done[0].id })).code, 200);
  assert.equal((await t.collection("menuItems").doc("pasta").get()).data().price, 450);
  assert.equal((await call("owner", { action: "undo", id: l.body.done[0].id })).code, 409);
  // Цену поменяли на кассе после совета — отмена не затирает её.
  d = await call("owner", { action: "do", key: price.key });
  l = await call("owner", {});
  await t.collection("menuItems").doc("pasta").update({ price: 600 });
  assert.equal((await call("owner", { action: "undo", id: l.body.done[0].id })).code, 409);
  assert.equal((await t.collection("menuItems").doc("pasta").get()).data().price, 600);

  // «Сделать»: стоп-лист и отмена.
  d = await call("owner", { action: "do", key: stop.key });
  assert.equal(d.code, 200);
  assert.equal((await t.collection("menuItems").doc("old").get()).data().available, false);
  l = await call("owner", {});
  assert.match(l.body.done[0].title, /В стоп-лист: Морс клюквенный/);
  await call("owner", { action: "undo", id: l.body.done[0].id });
  assert.equal((await t.collection("menuItems").doc("old").get()).data().available, true);

  // «Сделать»: заявка — в бот; без бота — текст для копирования.
  const order = (await call("owner", { fresh: true })).body.cards.find((c) => c.key.startsWith("order:"));
  d = await call("owner", { action: "do", key: order.key });
  assert.equal(d.body.ok, true);
  assert.match(sent.pop(), /Заявка на закупку — Колибри[\s\S]*Мука/);
  botOn = false;
  d = await call("owner", { action: "do", key: order.key });
  assert.equal(d.body.ok, false);
  assert.match(d.body.copy, /Мука/);
  botOn = true;

  // Переход в раздел — не действие на сервере.
  assert.equal((await call("owner", { action: "do", key: "reviews:2" })).code, 400);

  // «Скрыть» на 7 дней.
  assert.equal((await call("owner", { action: "hide", key: "reviews:2" })).code, 200);
  assert.ok(!(await call("owner", {})).body.cards.some((c) => c.key === "reviews:2"));
  clock += 8 * DAY;
  assert.ok((await call("owner", { fresh: true })).body.cards.some((c) => c.key === "reviews:2"), "через неделю совет снова виден");

  // Источник упал — остальные советы на месте.
  const broken = A.createAdvisor({ ...deps, foodcost, antifraud, wallet: { summary: async () => { throw new Error("сбой"); } }, reviews });
  const res = {};
  const origErr = console.error;
  console.error = () => {};
  await broken.handle({ uid: "owner", body: { tenantId: TID } }, res);
  console.error = origErr;
  assert.equal(res.code, 200);
  assert.ok(res.body.cards.some((c) => c.key.startsWith("check:")) && !res.body.cards.some((c) => c.key.startsWith("debts:")), "без долгов, но остальное на месте");

  // Срок годности кончается — совет «в работу первыми» ведёт к партиям.
  {
    const { buildCards } = require("./advisor");
    const cards = buildCards({ fifo: { items: [{ id: "cr", name: "Сливки", unit: "l", qty: 1, oldestDays: 2,
      batches: [{ left: 1, value: 400, days: 2, expires: "2026-12-06", hoursLeft: 30, moveId: "m1" }] }] } });
    const c = cards.find((x) => x.key.startsWith("expiry:"));
    assert.ok(c, "есть совет о сроке годности");
    assert.match(c.title, /Срок годности кончается: 1 продукт на 400/);
    assert.equal(c.action.anchor, "f-fifo-sec");
  }

  console.log("ok: советы с кнопкой «Сделать» — цена, закупка, стоп-лист, отмена, скрыть, права");
})().catch((e) => { console.error(e); process.exit(1); });
