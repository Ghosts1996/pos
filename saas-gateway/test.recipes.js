"use strict";
// Рецепты в кабинете (stock-recipes.js): сохранение техкарт блюд и заготовок,
// «Приготовить», права, чужая правка, круг в заготовках. И сверка расчёта в
// браузере (saas/console/recipe-math.js) с сервером на случайных рецептах.
const assert = require("assert/strict");
const path = require("path");
const { pathToFileURL } = require("url");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createStock, needsOf } = require("./stock");
const { productionDraws, preparedCost, contains, dishRecipe, preparedRecipe, revOf: serverRev } = require("./stock-recipes");
const { portionCost, perPortion } = require("./foodcost");

const store = createLocalDb({ admin });
const roles = { t1_owner: "owner", t1_adm: "admin", t1_mgr: "manager", t1_kassa: "employee", t2_other: "owner" };
const deps = {
  db: () => store, admin, HttpError, now: () => Date.parse("2026-12-24T10:00:00Z"),
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
};
const api = createStock(deps);
const call = async (uid, body) => {
  const res = {};
  try { await api.handle({ uid, body: { tenantId: "t1", ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message, stack: e.stack }; }
  if (res.code === 500) throw new Error(res.body.stack);
  return res;
};
const ok = async (body, uid = "owner") => { const r = await call(uid, body); assert.equal(r.code, 200, JSON.stringify(r.body)); return r.body; };
const no = async (code, re, body, uid = "owner") => { const r = await call(uid, body); assert.equal(r.code, code, JSON.stringify(r.body)); assert.match(r.body.error, re); };
const T = store.collection("tenants").doc("t1");
const item = async (id) => (await T.collection("inventoryItems").doc(id).get()).data();
const dish = async (id) => (await T.collection("menuItems").doc(id).get()).data();
const moves = async () => (await T.collection("inventoryMovements").get()).docs.map((d) => ({ id: d.id, ...d.data() }));
let passed = 0;
const test = async (name, fn) => { try { await fn(); passed++; } catch (e) { console.error(`✗ ${name}\n${e.stack}`); process.exitCode = 1; } };

const line = (itemId, qty, unit, loss) => ({ itemId, qty, unit, ...(loss === undefined ? {} : { loss }) });

(async () => {
  const math = await import(pathToFileURL(path.join(__dirname, "..", "saas", "console", "recipe-math.js")).href);
  const inv = (id, d) => T.collection("inventoryItems").doc(id).set({ active: true, minQuantity: 0, ...d });
  await inv("tomato", { name: "Томаты", unit: "kg", quantity: 10, costPrice: 200 });
  await inv("oil", { name: "Масло", unit: "l", quantity: 2, costPrice: 600 });
  await inv("egg", { name: "Яйцо", unit: "pcs", quantity: 30, costPrice: 12 });
  await inv("gin", { name: "Джин", unit: "l", quantity: 1, costPrice: 2400 });
  await inv("salt", { name: "Соль", unit: "kg", quantity: 1, costPrice: 0 });
  await inv("sauce", { name: "Соус томатный", unit: "kg", quantity: 1, costPrice: 300, recipeOutput: 2,
    recipe: [{ inventoryItemId: "tomato", weight: 2.4, weightUnit: "kg", lossPercent: 20 }, { inventoryItemId: "oil", weight: 100, weightUnit: "ml" }] });
  await inv("base", { name: "Основа пиццы", unit: "kg", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 1,
    recipe: [{ inventoryItemId: "sauce", weight: 500, weightUnit: "g" }] });
  await T.collection("menuCategories").doc("hot").set({ name: "Горячее", order: 1 });
  await T.collection("menuItems").doc("omlet").set({ name: "Омлет", price: 320, categoryId: "hot", available: true, weight: 180, weightUnit: "g",
    components: [{ inventoryItemId: "egg", weight: 3, weightUnit: "pcs" }] });
  await T.collection("menuItems").doc("shot").set({ name: "Джин 50 мл", price: 350, categoryId: "bar", available: true, inventoryItemId: "gin", weight: 50, weightUnit: "ml" });
  await T.collection("menuItems").doc("pizza").set({ name: "Пицца", price: 590, categoryId: "hot", available: true, components: [], recipePortions: 1 });
  await T.collection("menuItems").doc("old").set({ name: "Снятое", archived: true });

  const listed = async () => Object.fromEntries((await ok({ action: "recipes" })).dishes.map((d) => [d.id, d]));
  // Отпечаток считает браузер по тому, что открыл: блюдо — из списка, заготовка — из остатков.
  const dishRev = async (id) => math.revOf((await listed())[id]);
  const prepRev = async (id) => math.revOf(math.preparedRecipe(await item(id)));

  await test("список: строки рецепта, простая привязка, разделы, без архивных", async () => {
    const r = await ok({ action: "recipes" }, "mgr");
    assert.deepEqual(r.dishes.map((d) => d.id).sort(), ["omlet", "pizza", "shot"]);
    const by = Object.fromEntries(r.dishes.map((d) => [d.id, d]));
    assert.deepEqual(by.omlet.lines, [{ itemId: "egg", qty: 3, unit: "pcs", loss: 0 }]);
    assert.equal(by.shot.simple, true);
    assert.deepEqual(by.shot.lines, [{ itemId: "gin", qty: 50, unit: "ml", loss: 0 }]);
    assert.deepEqual(by.pizza.lines, []);
    assert.equal(r.categories[0].name, "Горячее");
    for (const [id, m] of [["omlet", await dish("omlet")], ["shot", await dish("shot")], ["pizza", await dish("pizza")]]) assert.equal(math.revOf(by[id]), serverRev(dishRecipe(m)), "отпечаток в браузере = на сервере");
    for (const id of ["sauce", "base"]) assert.equal(await prepRev(id), serverRev(preparedRecipe(await item(id))));
  });

  await test("права: управляющий смотрит, кассе и чужим нельзя", async () => {
    for (const uid of ["mgr", "kassa", "other", "nobody"]) {
      await no(403, /прав/, { action: "recipe", kind: "dish", id: "omlet", lines: [] }, uid);
      await no(403, /прав/, { action: "produce", itemId: "sauce", qty: 1 }, uid);
    }
    for (const uid of ["kassa", "other"]) await no(403, /прав/, { action: "recipes" }, uid);
    assert.equal((await dish("omlet")).components.length, 1);
  });

  await test("рецепт блюда: сохраняется как в кассе, выход порции для гостя цел", async () => {
    await ok({ action: "recipe", kind: "dish", id: "omlet", rev: await dishRev("omlet"), portions: "2",
      lines: [line("egg", "6", "pcs"), line("tomato", "120", "g", "15"), line("oil", 10, "ml")] });
    const m = await dish("omlet");
    assert.deepEqual(m.components, [
      { inventoryItemId: "egg", weight: 6, weightUnit: "pcs" },
      { inventoryItemId: "tomato", weight: 120, weightUnit: "g", lossPercent: 15 },
      { inventoryItemId: "oil", weight: 10, weightUnit: "ml" },
    ]);
    assert.equal(m.recipePortions, 2);
    assert.equal(m.weight, 180, "граммовку видит гость — рецепт её не трогает");
    await ok({ action: "recipe", kind: "dish", id: "omlet", rev: await dishRev("omlet"), portions: 1, lines: [line("egg", 3, "pcs")] });
  });

  await test("простая привязка (бокал, бутылка): меняем объём — остаётся привязкой; добавили продукт — техкарта", async () => {
    await ok({ action: "recipe", kind: "dish", id: "shot", portions: 1, lines: [line("gin", 40, "ml")] });
    let m = await dish("shot");
    assert.equal(m.inventoryItemId, "gin");
    assert.equal(m.weight, 40);
    assert.equal(m.components, undefined);
    await ok({ action: "recipe", kind: "dish", id: "shot", portions: 1, lines: [line("gin", 40, "ml"), line("salt", 1, "g")] });
    m = await dish("shot");
    assert.equal(m.inventoryItemId, "");
    assert.equal(m.components.length, 2);
    assert.equal(m.weight, 40);
    assert.deepEqual(needsOf(m, { gin: await item("gin"), salt: await item("salt") }), { gin: 0.04, salt: 0.001 });
  });

  await test("пустой рецепт — блюдо больше не списывает склад", async () => {
    await ok({ action: "recipe", kind: "dish", id: "shot", lines: [] });
    assert.deepEqual(perPortion(await dish("shot")), []);
  });

  await test("чужая правка с кассы не затирается", async () => {
    const seen = await dishRev("omlet");
    await T.collection("menuItems").doc("omlet").update({ components: [{ inventoryItemId: "egg", weight: 4, weightUnit: "pcs" }] });
    await no(409, /уже изменили/, { action: "recipe", kind: "dish", id: "omlet", rev: seen, lines: [line("egg", 2, "pcs")] });
    assert.equal((await dish("omlet")).components[0].weight, 4);
    const rev = await prepRev("sauce");
    await T.collection("inventoryItems").doc("sauce").update({ recipeOutput: 2.5 });
    await no(409, /уже изменили/, { action: "recipe", kind: "prepared", id: "sauce", rev, output: 2, lines: [line("tomato", 1, "kg")] });
    await T.collection("inventoryItems").doc("sauce").update({ recipeOutput: 2 });
  });

  await test("неверное не сохраняется и объясняется словами", async () => {
    const d = (lines, extra) => ({ action: "recipe", kind: "dish", id: "omlet", lines, ...extra });
    await no(400, /«Яйцо»: укажите количество/, d([line("egg", 0, "pcs")]));
    await no(400, /«Яйцо»: укажите количество/, d([line("egg", "-5", "pcs")]));
    await no(400, /«Яйцо»: укажите количество/, d([line("egg", "1e400", "pcs")]));
    await no(400, /слишком большое/, d([line("tomato", 5e6, "g")]));
    await no(400, /«Томаты» на складе в «кг»/, d([line("tomato", 1, "ml")]));
    await no(400, /отход — от 0 до 95/, d([line("tomato", 1, "kg", 96)]));
    await no(400, /выберите единицу/, d([line("tomato", 1, "constructor")]));
    await no(400, /целое число от 1 до 10 000/, d([line("egg", 1, "pcs")], { portions: 1.5 }));
    await no(400, /до 100 продуктов/, d(Array.from({ length: 101 }, () => line("egg", 1, "pcs"))));
    await no(400, /строки техкарты/, d("x"));
    await no(400, /не указан/, d([{ itemId: "../../x", qty: 1 }]));
    await no(409, /удалили со склада/, d([line("ghost", 1, "g")]));
    await no(404, /Блюдо не найдено/, { action: "recipe", kind: "dish", id: "nope", lines: [] });
    await no(404, /Блюдо не найдено/, { action: "recipe", kind: "dish", id: "old", lines: [] });
    await no(400, /блюдо или заготовку/, { action: "recipe", kind: "x", id: "omlet", lines: [] });
    assert.equal((await dish("omlet")).components[0].weight, 4);
  });

  await test("заготовка: круг, свой рецепт внутри себя, выход, «под заказ» с остатком", async () => {
    const p = (body) => ({ action: "recipe", kind: "prepared", ...body });
    await no(400, /не может входить в свою техкарту/, p({ id: "sauce", output: 2, lines: [line("sauce", 1, "kg")] }));
    await no(400, /«Основа пиццы» сама готовится из «Соус томатный»/, p({ id: "sauce", output: 2, lines: [line("base", 1, "kg")] }));
    await no(400, /Сколько получается/, p({ id: "sauce", output: 0, lines: [line("tomato", 1, "kg")] }));
    await no(409, /ещё 1 кг/, p({ id: "sauce", output: 2, madeToOrder: true, lines: [line("tomato", 1, "kg")] }));
    assert.equal((await item("sauce")).madeToOrder, undefined);
    await ok(p({ id: "sauce", output: 2, madeToOrder: true, force: true, lines: [line("tomato", 2.4, "kg", 20), line("oil", 100, "ml")] }));
    assert.equal((await item("sauce")).madeToOrder, true);
    await ok(p({ id: "sauce", output: "2", madeToOrder: false, lines: [line("tomato", 2.4, "kg", 20), line("oil", 100, "ml")] }));
    const s = await item("sauce");
    assert.equal(s.recipeOutput, 2);
    assert.equal(s.recipe.length, 2);
    assert.equal(s.madeToOrder, false);
  });

  await test("«Приготовить»: продукты списаны с отходом, заготовка пришла, цена средняя, повтор не удваивает", async () => {
    // 2 кг: 2,4 кг нетто / 0,8 = 3 кг томатов (600 ₽) + 0,1 л масла (60 ₽) = 330 ₽/кг.
    const opId = "op_make_sauce_1";
    const r = await ok({ action: "produce", itemId: "sauce", qty: "2", opId });
    assert.equal(r.quantity, 3);
    assert.equal(r.costPrice, 320, "1 кг по 300 и 2 кг по 330");
    assert.equal((await item("tomato")).quantity, 7);
    assert.equal((await item("oil")).quantity, 1.9);
    const again = await ok({ action: "produce", itemId: "sauce", qty: "2", opId });
    assert.equal(again.already, true);
    assert.equal((await item("sauce")).quantity, 3);
    const log = await moves();
    const out = log.find((m) => m.type === "production");
    assert.equal(out.delta, 2);
    assert.equal(out.unitCost, 330);
    const used = log.filter((m) => m.type === "writeoff");
    assert.equal(used.length, 2);
    assert.ok(used.every((m) => m.reason === "Заготовка: Соус томатный 2 кг" && m.byUid === "owner"), "та же подпись, что у кассы: в расход и прибыль попадает так же");
    // Заготовка «под заказ» внутри рецепта — до продуктов; её саму не списываем.
    assert.deepEqual(productionDraws("base", 2, { base: await item("base"), sauce: await item("sauce") }), { sauce: 1 });
  });

  await test("не хватает продуктов — предупреждение, по кнопке «всё равно» — в минус", async () => {
    await no(409, /Томаты: нужно 15 кг, есть 7 кг/, { action: "produce", itemId: "sauce", qty: 10 });
    assert.equal((await item("sauce")).quantity, 3);
    await ok({ action: "produce", itemId: "sauce", qty: 10, force: true });
    assert.equal((await item("tomato")).quantity, -8);
    await no(409, /нет техкарты/, { action: "produce", itemId: "tomato", qty: 1 });
    await no(400, /больше нуля/, { action: "produce", itemId: "sauce", qty: "-1" });
    await no(404, /не найдена/, { action: "produce", itemId: "ghost", qty: 1 });
  });

  await test("стоп-лист: в новом рецепте всё есть — блюдо возвращается; сама правка рецепта с меню не снимает", async () => {
    const D = T.collection("menuItems").doc("pizza");
    const save = (lines) => ok({ action: "recipe", kind: "dish", id: "pizza", lines });
    await D.update({ available: false, autoStoppedBy: "tomato", components: [{ inventoryItemId: "tomato", weight: 200, weightUnit: "g" }] });
    assert.deepEqual((await save([line("egg", 1, "pcs")])).stop.on, ["Пицца"]);
    assert.equal((await dish("pizza")).available, true);
    assert.equal((await dish("pizza")).autoStoppedBy, undefined);
    // Томатов минус 8 кг: рецепты заводят и до того, как внесли остатки.
    assert.deepEqual((await save([line("tomato", 200, "g")])).stop, { on: [], off: [] });
    assert.equal((await dish("pizza")).available, true);
    // Не хватает уже другого продукта — остаётся в стоп-листе с новой причиной.
    await D.update({ available: false, autoStoppedBy: "egg" });
    await save([line("tomato", 200, "g")]);
    assert.deepEqual([(await dish("pizza")).available, (await dish("pizza")).autoStoppedBy], [false, "tomato"]);
    // Рецепт убрали совсем — списывать нечего, держать в стоп-листе незачем.
    await save([]);
    assert.equal((await dish("pizza")).available, true);
    // Сняли руками — рецепт не возвращает.
    await D.update({ available: false, autoStoppedBy: "" });
    await save([line("egg", 1, "pcs")]);
    assert.equal((await dish("pizza")).available, false);
    // Заготовка «под заказ»: убрали из неё закончившийся продукт — блюда с ней вернулись.
    await inv("dip", { name: "Дип", unit: "kg", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 1, recipe: [{ inventoryItemId: "tomato", weight: 1, weightUnit: "kg" }] });
    await D.update({ available: false, autoStoppedBy: "tomato", components: [{ inventoryItemId: "dip", weight: 50, weightUnit: "g" }] });
    const r = await ok({ action: "recipe", kind: "prepared", id: "dip", output: 1, lines: [line("egg", 2, "pcs")] });
    assert.deepEqual(r.stop, { on: ["Пицца"], off: [] });
    const back = await ok({ action: "recipe", kind: "prepared", id: "dip", output: 1, lines: [line("tomato", 1, "kg")] });
    assert.deepEqual(back.stop, { on: [], off: [] });
    assert.equal((await dish("pizza")).available, true);
  });

  await test("журнал: видно, что менялся рецепт, без лишних данных", async () => {
    const log = (await T.collection("auditLog").get()).docs.map((d) => d.data()).filter((x) => x.action === "recipe_changed");
    assert.ok(log.length >= 6);
    assert.deepEqual(Object.keys(log[0].details).sort(), ["byUid", "item", "itemId", "kind", "lines", "was"]);
  });

  await test("одновременно: два «Приготовить» и правка рецепта — остаток точный", async () => {
    await inv("dough", { name: "Тесто", unit: "kg", quantity: 0, costPrice: 0, recipeOutput: 1, recipe: [{ inventoryItemId: "flour", weight: 600, weightUnit: "g" }] });
    await inv("flour", { name: "Мука", unit: "kg", quantity: 100, costPrice: 50 });
    const runs = await Promise.all(Array.from({ length: 10 }, (_, i) => call("owner", { action: "produce", itemId: "dough", qty: 1, opId: `op_dough_${i}00` })));
    assert.ok(runs.every((r) => r.code === 200));
    assert.equal((await item("dough")).quantity, 10);
    assert.equal((await item("flour")).quantity, 94);
    assert.equal((await item("dough")).costPrice, 30);
  });

  // ------------------------------------------------- браузер = сервер
  await test("расчёт в браузере совпадает с сервером на 400 случайных рецептах", () => {
    let seed = 7;
    const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };
    const pick = (a) => a[Math.floor(rnd() * a.length)];
    const near = (a, b, what) => {
      if (a === null || b === null) return assert.equal(a, b, what);
      return assert.ok(Math.abs(a - b) <= 1e-6 * Math.max(1, Math.abs(a), Math.abs(b)), `${what}: ${a} ≠ ${b}`);
    };
    const fam = { g: ["g", "kg"], kg: ["g", "kg"], ml: ["ml", "l"], l: ["ml", "l"], pcs: ["pcs"] };
    for (let n = 0; n < 400; n++) {
      const stock = {};
      const ids = [];
      for (let i = 0; i < 8; i++) {
        const unit = pick(["g", "kg", "ml", "l", "pcs"]);
        const it = { name: `П${i}`, unit, quantity: Math.round(rnd() * 5000) / 100, costPrice: rnd() < 0.1 ? 0 : Math.round(rnd() * 90000) / 100 };
        if (i > 3 && rnd() < 0.7) {
          it.recipeOutput = Math.round(rnd() * 500 + 1) / 100;
          it.madeToOrder = rnd() < 0.5;
          if (rnd() < 0.4) it.costPrice = 0;
          it.recipe = Array.from({ length: 1 + Math.floor(rnd() * 3) }, () => {
            const id = pick(ids);
            return { inventoryItemId: id, weight: Math.round(rnd() * 900 + 1) / 10, weightUnit: pick(fam[stock[id].unit]), lossPercent: rnd() < 0.5 ? 0 : Math.round(rnd() * 60) };
          });
        }
        stock[`i${i}`] = it;
        ids.push(`i${i}`);
      }
      const components = Array.from({ length: 1 + Math.floor(rnd() * 4) }, () => {
        const id = pick(ids);
        return { inventoryItemId: id, weight: Math.round(rnd() * 900 + 1) / 10, weightUnit: pick(fam[stock[id].unit]), lossPercent: rnd() < 0.6 ? 0 : Math.round(rnd() * 90) };
      });
      const m = { components, recipePortions: 1 };
      const lines = math.linesFrom(components);
      const server = portionCost(m, stock);
      near(math.recipeCost(lines, stock), server ? server.cost : null, `себестоимость №${n}`);
      const need = needsOf(m, stock);
      const web = math.draws(lines, stock);
      assert.deepEqual(Object.keys(web).sort(), Object.keys(need).sort(), `что спишется №${n}`);
      for (const k of Object.keys(need)) near(web[k], need[k], `сколько спишется №${n} ${k}`);
      for (const id of ids.filter((x) => math.isPrepared(stock[x]))) {
        const own = math.linesFrom(stock[id].recipe);
        const made = math.draws(own, stock, 3 / stock[id].recipeOutput, id);
        const srv = productionDraws(id, 3, stock);
        assert.deepEqual(Object.keys(made).sort(), Object.keys(srv).sort());
        for (const k of Object.keys(srv)) near(made[k], srv[k], `приготовить №${n}`);
        const c = math.recipeCost(own, stock);
        const out = math.convert(stock[id].recipeOutput, stock[id].unit, math.priceUnit(stock[id].unit));
        near(c === null ? null : c / out, preparedCost(stock[id], stock), `цена заготовки №${n}`);
        for (const x of ids) assert.equal(math.contains(id, x, stock), contains(id, x, stock));
      }
    }
  });

  console.log(`recipes: ${passed} групп проверок`);
})();
