"use strict";
// Сеть: общее меню и перемещения между точками (chain-ops.js).
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createChainOps } = require("./chain-ops");

const store = createLocalDb({ admin });
const chainRoles = { ch1_owner: "owner", ch1_mgr: "manager", ch2_owner: "owner" };
const ops = createChainOps({
  db: () => store, admin, HttpError,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(({ a_kassa: "employee" })[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  requireChainRole: async (cid, uid, r) => { if (!r.includes(chainRoles[`${cid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
});
const call = async (uid, body) => {
  const res = {};
  try { await ops.handle({ uid, body }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; }
  return res;
};
const T = (t) => store.collection("tenants").doc(t);

(async () => {
  for (const [id, chainId, name] of [["a", "ch1", "Центр"], ["b", "ch1", "Север"], ["x", "ch2", "Чужая"]]) await T(id).set({ chainId, name });
  await T("a").collection("inventoryItems").doc("milk").set({ name: "Молоко", unit: "l", quantity: 20, costPrice: 80 });
  await T("a").collection("inventoryItems").doc("beans").set({ name: "Зерно", unit: "kg", quantity: 5, costPrice: 1500 });
  await T("b").collection("inventoryItems").doc("m2").set({ name: "молоко", unit: "l", quantity: 10, costPrice: 100 });
  // Разделы — там же, где их держит касса (menuCategories), с подкатегориями.
  const cats = (t) => T(t).collection("menuCategories");
  await cats("a").doc("c1").set({ name: "Кофе", order: 1, kind: "bar", imageUrl: "" });
  await cats("a").doc("c2").set({ name: "С молоком", order: 2, kind: "bar", imageUrl: "", parentId: "c1" });
  await cats("a").doc("c3").set({ name: "Десерты", order: 3, kind: "kitchen", imageUrl: "" });
  await cats("a").doc("c4").set({ name: "С молоком", order: 4, kind: "kitchen", imageUrl: "", parentId: "c3" });
  await cats("b").doc("kofe").set({ name: "кофе", order: 9, kind: "bar", imageUrl: "" });
  await cats("b").doc("sub").set({ name: "С молоком", order: 1, kind: "bar", imageUrl: "", parentId: "kofe" });
  await T("a").collection("menuItems").doc("cap").set({ name: "Капучино", price: 250, categoryId: "c2", available: true,
    components: [{ inventoryItemId: "milk", weight: 150, weightUnit: "ml" }, { inventoryItemId: "beans", weight: 18, weightUnit: "g" }] });
  // Образец снял торт сам (кончился его продукт), в комбо — капучино; у «Севера»
  // капучино когда-то продавалось по часам с процентом — больше не должно.
  await T("a").collection("menuItems").doc("cake").set({ name: "Торт", price: 300, categoryId: "c4", available: false, autoStoppedBy: "beans", staffBonusPct: 5,
    modifierGroups: [{ name: "С напитком", min: 0, max: 1, options: [{ name: "Капучино", price: 200, menuItemId: "cap" }] }] });
  await T("b").collection("menuItems").doc("old").set({ name: "капучино", price: 270, available: false, hourly: true, staffBonusPct: 7, fiscalName: "Время" });

  // Права: чужая сеть, менеджер, чужая точка.
  assert.equal((await call("mgr", { chainId: "ch1", action: "points" })).code, 403);
  assert.equal((await call("owner", { chainId: "ch1", action: "menuSync", from: "a", to: ["x"] })).code, 403);
  const pts = await call("owner", { chainId: "ch1", action: "points" });
  assert.deepEqual(pts.body.points.map((p) => p.id).sort(), ["a", "b"]);

  // Общее меню: цена и стоп-лист точки остаются, техкарта — на продукты точки.
  const sync = await call("owner", { chainId: "ch1", action: "menuSync", from: "a", to: ["b"] });
  assert.equal(sync.code, 200, JSON.stringify(sync.body));
  assert.deepEqual(sync.body.result[0], { tenantId: "b", added: 1, updated: 1, stockCreated: 1 });
  const cap = (await T("b").collection("menuItems").doc("old").get()).data();
  assert.equal(cap.price, 270);
  assert.equal(cap.available, false);
  assert.equal(cap.components[0].inventoryItemId, "m2", "молоко точки по названию");
  const beansB = (await T("b").collection("inventoryItems").doc(cap.components[1].inventoryItemId).get()).data();
  assert.equal(beansB.name, "Зерно");
  assert.equal(beansB.quantity, 0, "новый продукт — с остатком 0");
  // Разделы: одноимённые — на месте, недостающие созданы, «С молоком» — в своём разделе каждая.
  const bCats = Object.fromEntries((await cats("b").get()).docs.map((d) => [d.id, d.data()]));
  assert.deepEqual(Object.keys(bCats).sort(), ["c3", "c4", "kofe", "sub"]);
  assert.deepEqual([bCats.sub.parentId, bCats.c4.parentId, bCats.c3.parentId, bCats.kofe.parentId], ["kofe", "c3", undefined, undefined]);
  assert.equal(cap.categoryId, "sub", "позиция — в разделе, который есть у точки");
  assert.deepEqual([cap.hourly, cap.staffBonusPct, cap.fiscalName], [undefined, undefined, undefined], "чего нет в образце, не остаётся");
  const cake = (await T("b").collection("menuItems").doc("cake").get()).data();
  assert.deepEqual([cake.categoryId, cake.available, cake.autoStoppedBy, cake.staffBonusPct], ["c4", true, undefined, 5], "стоп-лист образца не переносится");
  assert.equal(cake.modifierGroups[0].options[0].menuItemId, "old", "комбо — на блюдо этой точки");
  await call("owner", { chainId: "ch1", action: "menuSync", from: "a", to: ["b"], prices: "copy" });
  assert.equal((await T("b").collection("menuItems").doc("old").get()).data().price, 250, "цены как в точке-образце");

  // Перемещение: минус у отправителя, плюс у получателя, средняя цена.
  const bad = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "milk", qty: -3 }] });
  assert.equal(bad.code, 400);
  for (const q of ["Infinity", "1e400", "NaN"]) {
    const r = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "milk", qty: q }] });
    assert.equal(r.code, 400, `количество ${q} не принимается`);
  }
  assert.equal((await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "x", lines: [{ itemId: "milk", qty: 1 }] })).code, 403);
  const tr = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "milk", qty: 5 }], note: "на выходные" });
  assert.equal(tr.code, 200, JSON.stringify(tr.body));
  assert.equal(tr.body.total, 400);
  assert.equal((await T("a").collection("inventoryItems").doc("milk").get()).data().quantity, 15);
  const m2 = (await T("b").collection("inventoryItems").doc("m2").get()).data();
  assert.equal(m2.quantity, 15);
  assert.equal(m2.costPrice, 93.33, "(10×100 + 5×80) / 15");
  const movA = (await T("a").collection("inventoryMovements").get()).docs.map((d) => d.data());
  const movB = (await T("b").collection("inventoryMovements").get()).docs.map((d) => d.data());
  assert.equal(movA[0].type, "transfer"); assert.equal(movA[0].delta, -5);
  assert.equal(movB[0].delta, 5); assert.equal(movB[0].unitCost, 80);
  assert.ok(/Центр/.test(movB[0].reason));
  // Касса точки: только свой склад и отправка со своей точки; меню — нельзя.
  const kp = await call("kassa", { tenantId: "a", action: "points" });
  assert.equal(kp.code, 200); assert.equal(kp.body.points.length, 2);
  assert.equal((await call("kassa", { tenantId: "a", action: "stock" })).code, 200);
  assert.equal((await call("kassa", { tenantId: "b", action: "stock" })).code, 403, "чужая касса");
  assert.equal((await call("kassa", { tenantId: "a", action: "menuSync", chainId: "ch1", from: "a", to: ["b"] })).code, 403);
  assert.equal((await call("kassa", { tenantId: "a", action: "transfer", from: "b", to: "a", lines: [{ itemId: "m2", qty: 1 }] })).code, 403);
  assert.equal((await call("kassa", { tenantId: "a", chainId: "ch2", action: "points" })).code, 403, "чужая сеть в запросе");
  // Ответ не дошёл, нажали ещё раз (и дважды разом) — переместили один раз.
  const qtyOf = async (t, id) => (await T(t).collection("inventoryItems").doc(id).get()).data().quantity;
  const wasA = await qtyOf("a", "milk");
  const send = (opId) => call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "milk", qty: 0.5 }], opId });
  const same = [...await Promise.all([send("op00000001"), send("op00000001")]), await send("op00000001")];
  assert.deepEqual(same.map((x) => x.code), [200, 200, 200]);
  assert.equal(same.filter((x) => x.body.again).length, 2);
  assert.equal(await qtyOf("a", "milk"), wasA - 0.5);
  await send("op00000002");
  assert.equal(await qtyOf("a", "milk"), wasA - 1, "другое перемещение — другое");
  await T("a").collection("inventoryItems").doc("milk").update({ quantity: wasA });
  const kt = await call("kassa", { tenantId: "a", action: "transfer", from: "a", to: "b", lines: [{ itemId: "milk", qty: 1 }] });
  assert.equal(kt.code, 200, JSON.stringify(kt.body));
  assert.equal((await T("a").collection("inventoryItems").doc("milk").get()).data().quantity, 14);

  // Единицы: у отправителя кг, у получателя тот же продукт в граммах — 2 кг → 2000 г,
  // средняя цена — за кг, сумма — 2 × 1500 = 3000 ₽ (а не 2 × 1500 × 1000).
  await T("b").collection("inventoryItems").doc("b2").set({ name: "зерно", unit: "g", quantity: 1000, costPrice: 1200 });
  const u = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "beans", qty: 2 }] });
  assert.equal(u.code, 200, JSON.stringify(u.body));
  assert.equal(u.body.total, 3000);
  const b2 = (await T("b").collection("inventoryItems").doc("b2").get()).data();
  assert.equal(b2.quantity, 3000, "2 кг пришли как 2000 г");
  assert.equal(b2.costPrice, 1400, "средняя: (1 кг × 1200 + 2 кг × 1500) / 3 кг");
  // Разные виды единиц (штуки и килограммы) — отказ, ничего не списано.
  await T("b").collection("inventoryItems").doc("m3").set({ name: "Сахар", unit: "pcs", quantity: 5 });
  await T("a").collection("inventoryItems").doc("sug").set({ name: "сахар", unit: "kg", quantity: 4, costPrice: 90 });
  const mix = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "sug", qty: 1 }] });
  assert.equal(mix.code, 400);
  assert.match(mix.body.error, /других единицах/);
  assert.equal((await T("a").collection("inventoryItems").doc("sug").get()).data().quantity, 4);
  // Назвали иначе, а штрихкод тот же — это один продукт, а не двойник.
  await T("a").collection("inventoryItems").doc("cola").set({ name: "Кола 0,33", unit: "pcs", quantity: 48, costPrice: 60, gtin: "4607001234562", codes: ["04607001234562", "14607001234569"], codeQty: { "14607001234569": 24 } });
  await T("b").collection("inventoryItems").doc("bcola").set({ name: "Кола 0,33 ж/б", unit: "pcs", quantity: 2, costPrice: 60, codes: ["04607001234562"] });
  const before = (await T("b").collection("inventoryItems").get()).size;
  const co = await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: [{ itemId: "cola", qty: 24 }] });
  assert.equal(co.code, 200, JSON.stringify(co.body));
  assert.equal((await T("b").collection("inventoryItems").get()).size, before, "нового продукта нет");
  const bc = (await T("b").collection("inventoryItems").doc("bcola").get()).data();
  assert.deepEqual([bc.name, bc.quantity, bc.codes, bc.codeQty], ["Кола 0,33 ж/б", 26, ["04607001234562", "14607001234569"], { "14607001234569": 24 }], "и код короба теперь знает");
  // Общее меню — то же правило.
  const ms = await call("owner", { chainId: "ch1", action: "menuSync", from: "a", to: ["b"] });
  assert.equal(ms.code, 200, JSON.stringify(ms.body));
  assert.equal((await T("b").collection("inventoryItems").get()).docs.filter((d) => /^Кола 0,33/.test(d.data().name)).length, 1);
  // Строк больше, чем помещается в одну запись — отказ заранее, а не перемещение наполовину.
  const many = Array.from({ length: 81 }, () => ({ itemId: "milk", qty: 0.01 }));
  assert.equal((await call("owner", { chainId: "ch1", action: "transfer", from: "a", to: "b", lines: many })).code, 400);
  console.log("chain-ops: ok");
})().catch((e) => { console.error(e); process.exit(1); });
