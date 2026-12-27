"use strict";
// Сверка расчётов склада: касса, сервер и кабинет на одних и тех же данных.
//
//   node saas-gateway/tools/stock-parity.js [сколько] [seed] [файл]
//
// Каждая строка файла — случайный склад с техкартами и цепочка действий
// (приход, заготовка, продажа, списание, возврат, пересчёт, разделка). Здесь
// их считают сервер (foodcost, stock, stock-recipes, stock-fifo) и кабинет
// (recipe-math, stock-processing, upd-import) и сверяют между собой, а касса
// повторяет то же в test/stock_parity_test.dart. Файл в репозитории —
// test/fixtures/stock_parity.jsonl (свежесть проверяет test.stock-parity.js).
//
// Данные нарочно бывают «кривыми», как в старых базах: нет единицы, нулевой
// вес, удалённый продукт, круг в заготовках, мл против г, 1,5 порции.
const fs = require("fs");
const path = require("path");
const { pathToFileURL } = require("url");
const foodcost = require("../foodcost");
const stockJs = require("../stock");
const recipes = require("../stock-recipes");
const fifo = require("../stock-fifo");

const FIXTURE = path.join(__dirname, "../../test/fixtures/stock_parity.jsonl");
const SIZE = 150;
const SEED = 20261226;
// Случаи, на которых расчёты когда-то расходились: 718913 — цена ровно в
// полкопейки (31,455 ₽), касса и сервер округляли её в разные стороны.
const CAUGHT = [718913];
const consoleFile = (f) => import(pathToFileURL(path.join(__dirname, "../../saas/console", f)).href);

function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const UNITS = ["g", "kg", "ml", "l", "pcs"];
const FAMILY = { g: ["g", "kg"], kg: ["g", "kg"], ml: ["ml", "l"], l: ["ml", "l"], pcs: ["pcs"] };
const r3 = (x) => Math.round(x * 1000) / 1000;
const r2 = (x) => Math.round(x * 100) / 100;
/** То же, что tidy в кассе и local-db.js: без двоичного хвоста. */
const tidy = (v) => {
  if (!Number.isFinite(v) || Number.isInteger(v)) return v;
  const k = Math.abs(v) < 1e6 ? 1e9 : 1e6;
  const r = Math.round(Math.abs(v) * k) / k * Math.sign(v);
  return r === 0 ? 0 : r;
};

function makeCase(seed) {
  const rnd = rng(seed);
  const int = (a, b) => a + Math.floor(rnd() * (b - a + 1));
  const pick = (a) => a[int(0, a.length - 1)];
  const odd = seed % 4 === 0; // каждый четвёртый склад — «кривой»
  const stock = {};
  const raws = int(3, 6);
  const preps = int(0, 4);
  const amount = (u) => (u === "g" || u === "ml" ? int(1, 400) : u === "pcs" ? int(1, 4) : r3(rnd() * 0.6 + 0.001));
  for (let i = 0; i < raws; i++) {
    const unit = pick(UNITS);
    stock[`r${i}`] = {
      name: `Продукт ${i}`, unit,
      quantity: rnd() < 0.12 ? 0 : r3(rnd() * (unit === "g" || unit === "ml" ? 9000 : 40)),
      costPrice: rnd() < 0.08 ? 0 : r2(rnd() * 1500 + 0.5),
    };
    if (odd && rnd() < 0.15) delete stock[`r${i}`].unit;
    if (odd && rnd() < 0.1) stock[`r${i}`].quantity = -r3(rnd() * 5);
  }
  const line = (ids) => {
    const id = pick(ids);
    const own = stock[id] && UNITS.includes(stock[id].unit) ? stock[id].unit : "pcs";
    const unit = odd && rnd() < 0.2 ? pick(UNITS) : pick(FAMILY[own]);
    const c = { inventoryItemId: id, weight: amount(unit), weightUnit: unit };
    if (rnd() < 0.35) c.lossPercent = pick([5, 12.5, 20, 33, 50, 95]);
    if (odd && rnd() < 0.08) c.weight = 0;
    if (odd && rnd() < 0.08) delete c.weightUnit;
    return c;
  };
  for (let i = 0; i < preps; i++) {
    const ids = Object.keys(stock);
    if (odd && rnd() < 0.25) ids.push(`p${i}`, `p${int(0, preps - 1)}`, "gone");
    const unit = pick(UNITS);
    stock[`p${i}`] = {
      name: `Заготовка ${i}`, unit, quantity: r3(rnd() * (unit === "g" || unit === "ml" ? 3000 : 10)),
      costPrice: rnd() < 0.5 ? 0 : r2(rnd() * 900 + 1),
      recipe: Array.from({ length: int(1, 4) }, () => line(ids)),
      recipeOutput: odd && rnd() < 0.1 ? 0 : unit === "g" || unit === "ml" ? int(100, 3000) : r3(rnd() * 5 + 0.1),
      madeToOrder: rnd() < 0.5,
    };
  }
  if (odd && preps && rnd() < 0.25) {
    // Все продукты заготовки удалили со склада.
    Object.assign(stock.p0, { recipe: [{ inventoryItemId: "gone", weight: 100, weightUnit: "g" }], recipeOutput: 100, madeToOrder: true });
  } else if (odd && preps > 1 && rnd() < 0.35) {
    // Круг: соус в тесте, тесто в соусе.
    stock.p0.recipe.push({ inventoryItemId: "p1", weight: 10, weightUnit: stock.p1.unit });
    stock.p1.recipe.push({ inventoryItemId: "p0", weight: 10, weightUnit: stock.p0.unit });
    for (const id of ["p0", "p1"]) Object.assign(stock[id], { madeToOrder: true, recipeOutput: 100 });
  }
  const ids = Object.keys(stock);
  const menu = {};
  for (let i = 0; i < 3; i++) {
    const m = { name: `Блюдо ${i}`, price: int(50, 1500) };
    if (rnd() < 0.75) {
      m.components = Array.from({ length: int(1, 5) }, () => line(odd && rnd() < 0.1 ? [...ids, "gone"] : ids));
      m.recipePortions = rnd() < 0.6 ? 1 : int(2, 12);
      if (odd && rnd() < 0.15) m.recipePortions = pick([0, 1.5, 2.6, -3]);
    } else {
      const l = line(ids);
      m.inventoryItemId = l.inventoryItemId;
      if (rnd() < 0.7) { m.weight = l.weight; if (l.weightUnit) m.weightUnit = l.weightUnit; }
    }
    menu[`d${i}`] = m;
  }
  // Цепочка: что происходило на складе.
  const ops = [];
  const n = int(6, 14);
  for (let i = 0; i < n; i++) {
    const t = rnd();
    const id = pick(ids);
    if (t < 0.25) ops.push({ op: "receipt", id, qty: r3(rnd() * 60 + 0.001), cost: rnd() < 0.06 ? 0 : r2(rnd() * 1600 + 0.01) });
    else if (t < 0.6) ops.push({ op: "sale", dish: pick(Object.keys(menu)), qty: int(1, 4) });
    else if (t < 0.68) ops.push({ op: "refund", dish: pick(Object.keys(menu)), qty: 1 });
    else if (t < 0.8 && preps) ops.push({ op: "produce", id: `p${int(0, preps - 1)}`, qty: r3(rnd() * 20 + 0.01) });
    else if (t < 0.9) ops.push({ op: "writeoff", id, qty: r3(rnd() * 3 + 0.001) });
    else ops.push({ op: "count", id, fact: r3(rnd() * 50) });
  }
  // Разделка: одно сырьё — несколько выходов.
  const raw = stock.r0;
  const fam = FAMILY[raw.unit] || ["pcs"];
  const take = raw.unit === "g" || raw.unit === "ml" ? int(500, 20000) : raw.unit === "pcs" || !raw.unit ? int(1, 30) : r3(rnd() * 20 + 0.5);
  const base = take * (raw.unit === "kg" || raw.unit === "l" ? 1000 : 1);
  const k = int(1, 5);
  const outs = Array.from({ length: k }, (_, i) => {
    const unit = pick(fam);
    const q = (base / k) * (0.3 + rnd() * 0.69) / (unit === "kg" || unit === "l" ? 1000 : 1);
    return { name: `Выход ${i}`, unit, qty: Math.max(0.001, unit === "pcs" ? Math.ceil(q) : r3(q)), coef: rnd() < 0.5 ? 1 : pick([0.5, 1.5, 2, 3]) };
  });
  return { seed, stock, menu, ops, processing: { take, outs } };
}

const near = (a, b) => (a === null || b === null ? a === b : Math.abs(a - b) <= 1e-7 * Math.max(1, Math.abs(a), Math.abs(b)));
const sameMap = (a, b) => [...new Set([...Object.keys(a), ...Object.keys(b)])].every((k) => near(a[k] || 0, b[k] || 0));

/** Посчитать всё на сервере и в кабинете; расхождения — в bad. */
async function solver() {
  const R = await consoleFile("recipe-math.js");
  const P = await consoleFile("stock-processing.js");
  const U = await consoleFile("upd-import.js");
  return function solve(c) {
    const bad = [];
    const check = (what, a, b, same = near) => { if (!same(a, b)) bad.push(`${what}: сервер ${JSON.stringify(a)}, кабинет ${JSON.stringify(b)}`); };
    const stock = JSON.parse(JSON.stringify(c.stock));
    const dishLines = (m) => {
      const d = recipes.dishRecipe(m, stock);
      return { lines: d.lines, portions: d.portions };
    };
    const cost = {};
    const needs = {};
    for (const [id, m] of Object.entries(c.menu)) {
      const pc = foodcost.portionCost(m, stock);
      cost[id] = pc ? pc.cost : null;
      needs[id] = stockJs.needsOf(m, stock);
      const d = dishLines(m);
      const live = d.lines.filter((l) => l.qty > 0);
      const whole = R.recipeCost(live, stock);
      check(`себестоимость ${id}`, cost[id], whole === null ? null : whole / d.portions);
      check(`расход ${id}`, needs[id], R.draws(live, stock, 1 / d.portions), sameMap);
      if (cost[id] !== null && !(Number.isFinite(cost[id]) && cost[id] > 0)) bad.push(`себестоимость ${id} = ${cost[id]}: ноль или не число, а должно быть «не посчитать»`);
    }
    const prepared = {};
    for (const [id, it] of Object.entries(stock)) {
      if (!Array.isArray(it.recipe)) continue;
      prepared[id] = recipes.preparedCost(it, stock, id);
      const rc = R.recipeCost(R.linesFrom(it.recipe).filter((l) => l.qty > 0 && l.itemId !== id), stock, id);
      const out = R.convert(Number(it.recipeOutput) || 0, R.unitOf(it.unit), R.priceUnit(R.unitOf(it.unit)));
      const own = it.recipe.some((l) => l.inventoryItemId === id && l.weight > 0);
      check(`заготовка ${id}`, prepared[id], own || rc === null || !(out > 0) ? null : rc / out);
    }
    // Цепочка.
    const start = Object.fromEntries(Object.entries(stock).map(([id, it]) => [id, Number(it.quantity) || 0]));
    const moved = {};
    const journal = [];
    let at = 1e12;
    const move = (id, d, extra) => {
      const it = stock[id];
      it.quantity = tidy((Number(it.quantity) || 0) + d);
      moved[id] = (moved[id] || 0) + d;
      journal.push({ itemId: id, unit: it.unit, delta: d, createdAt: at += 60000, ...extra });
    };
    const avg = (id, qty, price) => {
      const it = stock[id];
      const u = R.unitOf(it.unit);
      const a = stockJs.averageCost(it, qty, price);
      const b = U.averageCost(R.convert(Number(it.quantity) || 0, u, R.priceUnit(u)), Number(it.costPrice) || 0, R.convert(qty, u, R.priceUnit(u)), price);
      check(`средняя цена ${id}`, a, b);
      return a;
    };
    for (const o of c.ops) {
      if (o.op === "receipt") {
        const next = avg(o.id, o.qty, o.cost);
        move(o.id, o.qty, { type: "receipt", unitCost: o.cost });
        stock[o.id].costPrice = next;
      } else if (o.op === "sale" || o.op === "refund") {
        const k = (o.op === "sale" ? -1 : 1) * o.qty;
        for (const [id, q] of Object.entries(stockJs.needsOf(c.menu[o.dish], stock))) if (q) move(id, tidy(q * o.qty) * Math.sign(k), { type: o.op === "sale" ? "writeoff" : "refund", reason: o.op === "sale" ? "Продажа: x" : "Возврат: x" });
      } else if (o.op === "produce") {
        const it = stock[o.id];
        if (!(it.recipeOutput > 0) || !it.recipe.some((l) => l.weight > 0)) continue;
        const d = recipes.productionDraws(o.id, o.qty, stock);
        check(`«Приготовить» ${o.id}`, d, R.draws(R.linesFrom(it.recipe), stock, o.qty / it.recipeOutput, o.id), sameMap);
        const batch = recipes.preparedCost(it, stock, o.id);
        const next = batch ? avg(o.id, o.qty, batch) : null;
        for (const [id, q] of Object.entries(d)) if (q) move(id, -tidy(q), { type: "production" });
        move(o.id, o.qty, { type: "production", unitCost: batch || 0 });
        if (next !== null) it.costPrice = next;
      } else if (o.op === "writeoff") move(o.id, -o.qty, { type: "writeoff", reason: "Порча" });
      else if (o.op === "count") move(o.id, tidy(o.fact - (Number(stock[o.id].quantity) || 0)), { type: "count" });
    }
    const end = {};
    for (const [id, it] of Object.entries(stock)) {
      end[id] = [it.quantity, Number(it.costPrice) || 0];
      if (!near(it.quantity, start[id] + (moved[id] || 0))) bad.push(`${id}: остаток ${it.quantity} ≠ начало ${start[id]} + движения ${moved[id]}`);
      if (!(Number.isFinite(it.costPrice) && it.costPrice >= 0)) bad.push(`${id}: цена ${it.costPrice}`);
      // Партии: сколько пришло — столько ушло и лежит; деньги не появляются из воздуха.
      const f = fifo.fifoItem({ ...it, id }, journal.filter((m) => m.itemId === id), { now: at + 1, from: 0, to: at + 1 });
      if (!near(f.qty, r3(Math.max(0, it.quantity))) && Math.abs(f.qty - Math.max(0, it.quantity)) > 0.0011) bad.push(`${id}: по партиям ${f.qty}, на складе ${it.quantity}`);
      for (const [k, v] of Object.entries({ ...f.spent, value: f.fifoValue })) if (!Number.isFinite(v)) bad.push(`${id}: партии ${k} = ${v}`);
      if (f.fifoValue < 0) bad.push(`${id}: партии на ${f.fifoValue} ₽`);
    }
    let processing = null;
    try {
      const p = P.planProcessing({ ...c.stock.r0, id: "r0" }, c.processing.take, c.processing.outs);
      processing = { rawCost: p.rawCost, costs: p.outputs.map((o) => o.cost), unit: p.outputs.map((o) => o.unitCost), waste: p.waste };
      if (!near(r2(processing.costs.reduce((s, x) => s + x, 0)), p.rawCost)) bad.push(`разделка: выходы ${processing.costs} ≠ сырьё ${p.rawCost}`);
      if (processing.costs.some((x) => x < 0)) bad.push(`разделка: минус в ${processing.costs}`);
    } catch (e) { processing = { error: true }; }
    return { bad, want: { cost, needs, prepared, end, processing } };
  };
}

async function build(n, seed, more = []) {
  const solve = await solver();
  const lines = [];
  const bad = [];
  for (const s of [...Array.from({ length: n }, (_, i) => seed + i), ...more]) {
    const c = makeCase(s);
    const r = solve(c);
    if (r.bad.length) bad.push({ seed: c.seed, bad: r.bad });
    lines.push(JSON.stringify({ ...c, want: r.want }));
  }
  return { lines, bad };
}

module.exports = { build, makeCase, solver, FIXTURE, SIZE, SEED, CAUGHT };

if (require.main === module) {
  const n = Number(process.argv[2]) || SIZE;
  const seed = Number(process.argv[3]) || SEED;
  build(n, seed, process.argv[2] ? [] : CAUGHT).then(({ lines, bad }) => {
    fs.writeFileSync(process.argv[4] || FIXTURE, `${lines.join("\n")}\n`);
    const kinds = {};
    for (const b of bad) for (const x of b.bad) { const k = x.replace(/[rpd]\d+|[\d.,\-]+(e-?\d+)?/g, "#").slice(0, 60); (kinds[k] = kinds[k] || []).push(`${b.seed} ${x}`); }
    console.log(`складов ${n}, с расхождениями ${bad.length}`);
    for (const [, v] of Object.entries(kinds).sort((a, b) => b[1].length - a[1].length).slice(0, 12)) console.log(`×${v.length}  ${v[0].slice(0, 230)}`);
  });
}
