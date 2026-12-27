"use strict";
// Склад: сервер и кабинет считают одинаково, а образец, по которому касса
// сверяет свой расчёт (test/stock_parity_test.dart), — свежий.
// Обновить: node saas-gateway/tools/stock-parity.js
const assert = require("assert/strict");
const fs = require("fs");
const { build, FIXTURE, SIZE, SEED, CAUGHT } = require("./tools/stock-parity");
const foodcost = require("./foodcost");
const stock = require("./stock");
const recipes = require("./stock-recipes");

(async () => {
  let failed = 0;
  const test = async (name, fn) => {
    try { await fn(); console.log(`  ok   ${name}`); } catch (e) { failed += 1; console.error(`  FAIL ${name}\n${e.stack}`); }
  };
  await test("сервер и кабинет: одна себестоимость, один расход, остаток = начало + движения", async () => {
    const { bad } = await build(3000, 7_000_000);
    assert.deepEqual(bad.slice(0, 3), []);
  });
  await test("образец для кассы свежий", async () => {
    const { lines, bad } = await build(SIZE, SEED, CAUGHT);
    assert.deepEqual(bad, []);
    assert.equal(fs.readFileSync(FIXTURE, "utf8"), `${lines.join("\n")}\n`, "пересоберите: node saas-gateway/tools/stock-parity.js");
  });
  await test("нет цены, рецепт из нулей, круг в заготовках — «не посчитать», а не 0 ₽", () => {
    const st = {
      a: { unit: "g", costPrice: 0 },
      zero: { unit: "g", recipeOutput: 100, recipe: [{ inventoryItemId: "a", weight: 0, weightUnit: "g" }] },
      self: { unit: "g", recipeOutput: 100, recipe: [{ inventoryItemId: "self", weight: 10, weightUnit: "g" }] },
    };
    for (const id of Object.keys(st)) assert.equal(foodcost.portionCost({ inventoryItemId: id, weight: 10, weightUnit: "g" }, st), null, id);
    assert.equal(recipes.preparedCost(st.self, st, "self"), null);
  });
  await test("100 мл продукта, который лежит в граммах, стоят как 100 г, а не как 100 кг", () => {
    const st = { sauce: { unit: "g", costPrice: 500 } };
    const m = { components: [{ inventoryItemId: "sauce", weight: 100, weightUnit: "ml" }] };
    assert.equal(stock.needsOf(m, st).sauce, 100);
    assert.equal(foodcost.portionCost(m, st).cost, 50);
  });
  await test("заготовки «каждая в каждой» сервер не держат", () => {
    const st = { x: { unit: "g", quantity: 1, costPrice: 10 } };
    const M = 20; const L = 8;
    for (let l = 0; l < L; l++) {
      for (let i = 0; i < M; i++) {
        st[`p${l}_${i}`] = {
          unit: "g", quantity: 1, madeToOrder: true, recipeOutput: 100,
          recipe: Array.from({ length: M }, (_, k) => ({ inventoryItemId: l === L - 1 ? "x" : `p${l + 1}_${k}`, weight: 1, weightUnit: "g" })),
        };
      }
    }
    const m = { price: 1, components: [{ inventoryItemId: "p0_0", weight: 1, weightUnit: "g" }] };
    const t = Date.now();
    assert.equal(foodcost.portionCost(m, st), null);
    stock.needsOf(m, st);
    foodcost.portionLines(m, st);
    foodcost.purchaseList(st, { p0_0: 500 }, { menu: { m } });
    assert.equal(recipes.contains("p0_0", "нет", st), false);
    assert.ok(Date.now() - t < 2000, `${Date.now() - t} мс`);
  });
  console.log(failed ? `\n${failed} упало` : "\nсклад: сверка — ок");
  process.exit(failed ? 1 : 0);
})();
