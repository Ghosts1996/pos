"use strict";
// Рецепты (техкарты) блюд и заготовок в кабинете — действия адреса /stock:
//
//   recipes {}  — блюда меню со строками рецепта и разделами (заготовки
//                 кабинет видит вместе с продуктами склада);
//   recipe  {kind: "dish" | "prepared", id, lines: [{itemId, qty, unit, loss}],
//            portions | output, madeToOrder, rev, force} — сохранить рецепт.
//            Пустой список — рецепт убрать;
//   produce {itemId, qty, opId, force} — «Приготовить»: продукты рецепта
//            списать, заготовку поставить на остаток.
//
// Хранится там же и в том же виде, что в кассе (menuItems.components /
// recipePortions, inventoryItems.recipe / recipeOutput), расчёты — общие с
// фудкост-сторожем (foodcost.js) и кассой (lib/utils/recipe_math.dart).
//
// rev — отпечаток рецепта, который открыли в кабинете (считает
// recipe-math.js, revOf): если рецепт за это время поменяли на кассе,
// сохранение отвечает 409, а не затирает чужую правку.

const { portionCost, perPortion, convert } = require("./foodcost");

const MAX_LINES = 100;
const MAX_DEPTH = 8;
const EPS = 1e-6;
const UNIT_LABEL = { g: "г", kg: "кг", ml: "мл", l: "л", pcs: "шт" };
const unitOf = (u) => (Object.prototype.hasOwnProperty.call(UNIT_LABEL, u) ? u : "g");
const familyOf = (u) => (u === "g" || u === "kg" ? "w" : u === "ml" || u === "l" ? "v" : "p");
const priceUnit = (u) => (u === "g" ? "kg" : u === "ml" ? "l" : u);
const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const r2 = (n) => Math.round(n * 100) / 100;
const r4 = (n) => Math.round(n * 1e4) / 1e4;
const r6 = (n) => Math.round(n * 1e6) / 1e6;
const lossOf = (v) => Math.max(0, Math.min(95, num(v)));
const gross = (c) => (lossOf(c.lossPercent) <= 0 ? num(c.weight) : num(c.weight) / (1 - lossOf(c.lossPercent) / 100));
const qtyText = (q, u) => `${String(Math.round(q * 1000) / 1000).replace(".", ",")} ${UNIT_LABEL[unitOf(u)]}`;

const isPrepared = (it) => !!it && Array.isArray(it.recipe) && it.recipe.length > 0 && num(it.recipeOutput) > 0;
const expandsOnSale = (it) => isPrepared(it) && it.madeToOrder === true;

const lineOf = (c) => ({ itemId: String(c.inventoryItemId), qty: num(c.weight), unit: unitOf(c.weightUnit), loss: lossOf(c.lossPercent) });
const linesOf = (list) => (Array.isArray(list) ? list : []).filter((c) => c && c.inventoryItemId).map(lineOf);

/** Рецепт блюда, как его видит кабинет. simple — блюдо привязано к одному
 *  продукту склада без техкарты (бутылка пива, бокал вина). Количество не
 *  вписали: у штучного — одна штука, у остальных строка пустая, и кабинет
 *  просит её заполнить. */
function dishRecipe(m, stock) {
  const lines = linesOf(m.components);
  if (lines.length) return { lines, portions: Math.max(1, Math.round(num(m.recipePortions) || 1)), simple: false };
  if (m.inventoryItemId) {
    const itemId = String(m.inventoryItemId);
    const it = stock && stock[itemId];
    const [l] = perPortion(m, stock);
    if (l || it) return { lines: [{ itemId, qty: l ? l.weight : 0, unit: l ? l.unit : unitOf(it.unit), loss: 0 }], portions: 1, simple: true };
  }
  return { lines: [], portions: 1, simple: false };
}

const preparedRecipe = (it) => ({ lines: linesOf(it.recipe), output: num(it.recipeOutput), madeToOrder: it.madeToOrder === true });

const revOf = (r) => JSON.stringify([
  r.lines.map((l) => [l.itemId, l.qty, l.unit, l.loss]), r.portions === undefined ? r.output : r.portions, r.madeToOrder === true,
]);

/** Есть ли target в рецепте заготовки id — на любой глубине. */
function contains(id, target, stock, depth = 0) {
  const it = stock[id];
  if (!isPrepared(it) || depth >= MAX_DEPTH) return false;
  return it.recipe.some((c) => c && c.inventoryItemId && (String(c.inventoryItemId) === target
    || (String(c.inventoryItemId) !== id && contains(String(c.inventoryItemId), target, stock, depth + 1))));
}

/** Что спишется при приготовлении qty заготовки: { id: сколько в единице
 *  продукта }; заготовки «под заказ» внутри — до продуктов (productionDraws). */
function productionDraws(itemId, qty, stock) {
  const out = {};
  const add = (id, amount, unit, depth, path) => {
    const it = stock[id];
    if (!it) return;
    const need = convert(amount, unit, unitOf(it.unit));
    if (expandsOnSale(it) && depth < MAX_DEPTH && !path.has(id)) {
      const k = need / num(it.recipeOutput);
      const next = new Set(path).add(id);
      for (const c of it.recipe) {
        if (c && c.inventoryItemId && num(c.weight) > 0 && String(c.inventoryItemId) !== id) add(String(c.inventoryItemId), gross(c) * k, unitOf(c.weightUnit), depth + 1, next);
      }
      return;
    }
    out[id] = (out[id] || 0) + need;
  };
  const top = stock[itemId];
  const k = qty / num(top.recipeOutput);
  for (const c of top.recipe) {
    if (c && c.inventoryItemId && num(c.weight) > 0 && String(c.inventoryItemId) !== itemId) add(String(c.inventoryItemId), gross(c) * k, unitOf(c.weightUnit), 0, new Set([itemId]));
  }
  return out;
}

/** Себестоимость заготовки, ₽ за кг, л или шт; null — у продукта нет цены. */
function preparedCost(it, stock) {
  const pc = portionCost({ components: it.recipe, recipePortions: 1 }, stock);
  const out = convert(num(it.recipeOutput), unitOf(it.unit), priceUnit(unitOf(it.unit)));
  return pc && out > 0 ? pc.cost / out : null;
}

function createRecipes({ db, HttpError, tenant, itemsCol, movesCol, loadAll, stopAfter, audit, opRef, moveDoc, ts, FieldValue, idOf, numberOf, averageCost, minNeedsOf }) {
  const bad = (msg) => new HttpError(400, msg);

  async function list(tid) {
    const [menu, cats, items] = await Promise.all([
      tenant(tid).collection("menuItems").get(), tenant(tid).collection("menuCategories").get(), itemsCol(tid).get(),
    ]);
    const stock = Object.fromEntries(items.docs.map((d) => [d.id, d.data() || {}]));
    const dishes = menu.docs.map((d) => [d.id, d.data() || {}]).filter(([, m]) => m.archived !== true).map(([id, m]) => ({
      id, name: String(m.name || ""), categoryId: String(m.categoryId || ""), price: num(m.price),
      available: m.available !== false, byWeight: m.byWeight === true, ...dishRecipe(m, stock),
    }));
    const categories = cats.docs.map((d) => ({ id: d.id, name: String((d.data() || {}).name || ""), parentId: String((d.data() || {}).parentId || ""), order: num((d.data() || {}).order) }));
    return { dishes, categories };
  }

  /** Строки из запроса, сверенные со складом. */
  function readLines(src, stock) {
    if (!Array.isArray(src)) throw bad("Не указаны строки техкарты");
    if (src.length > MAX_LINES) throw bad(`В техкарте — до ${MAX_LINES} продуктов`);
    return src.map((l) => {
      const itemId = idOf(l && l.itemId);
      const it = stock[itemId];
      if (!it) throw new HttpError(409, "Один из продуктов техкарты уже удалили со склада — уберите его и сохраните ещё раз");
      const name = String(it.name || "Продукт");
      const qty = numberOf(l.qty);
      if (qty === null || !(qty > 0)) throw bad(`«${name}»: укажите количество больше нуля`);
      if (qty > 1e6) throw bad(`«${name}»: слишком большое количество — проверьте единицу`);
      const unit = l.unit === undefined || l.unit === "" ? unitOf(it.unit) : l.unit;
      if (!Object.prototype.hasOwnProperty.call(UNIT_LABEL, unit)) throw bad(`«${name}»: выберите единицу`);
      if (familyOf(unit) !== familyOf(unitOf(it.unit))) throw bad(`«${name}» на складе в «${UNIT_LABEL[unitOf(it.unit)]}» — в техкарте нельзя указать «${UNIT_LABEL[unit]}»`);
      const loss = l.loss === undefined || l.loss === null || l.loss === "" ? 0 : numberOf(l.loss);
      if (loss === null || loss < 0 || loss > 95) throw bad(`«${name}»: отход — от 0 до 95 %`);
      return { itemId, qty: r6(qty), unit, loss: r2(loss) };
    });
  }

  const toDb = (lines) => lines.map((l) => ({ inventoryItemId: l.itemId, weight: l.qty, weightUnit: l.unit, ...(l.loss > 0 ? { lossPercent: l.loss } : {}) }));
  const changed = () => new HttpError(409, "Эту техкарту уже изменили — на кассе или в другом окне. Откройте его заново, чтобы не потерять чужую правку");
  const revCheck = (body, now) => { if (typeof body.rev === "string" && body.rev && body.rev !== revOf(now)) throw changed(); };

  async function saveDish(tid, uid, body) {
    const id = idOf(body.id, "Блюдо");
    const { stock } = await loadAll(tid);
    const lines = readLines(body.lines, stock);
    const portions = body.portions === undefined || body.portions === "" ? 1 : numberOf(body.portions);
    if (portions === null || !Number.isInteger(portions) || portions < 1 || portions > 10000) throw bad("На сколько порций техкарта — целое число от 1 до 10 000");
    const ref = tenant(tid).collection("menuItems").doc(id);
    const was = await db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      if (!snap.exists || snap.data().archived === true) throw new HttpError(404, "Блюдо не найдено — возможно, его уже удалили из меню");
      const m = snap.data() || {};
      const before = dishRecipe(m, stock);
      revCheck(body, before);
      // Бутылка или бокал — одна строка без отхода: остаётся простой
      // привязкой к продукту, как её завели в карточке блюда.
      const link = before.simple && lines.length === 1 && lines[0].loss === 0 && portions === 1;
      // Выход порции (weight), который видит гость, рецепт не меняет.
      const patch = link
        ? { inventoryItemId: lines[0].itemId, weight: lines[0].qty, weightUnit: lines[0].unit }
        : { components: toDb(lines), recipePortions: lines.length ? portions : 1, inventoryItemId: "" };
      // Блюдо сняла касса, потому что кончился продукт, а в новом рецепте всё
      // есть — вернуть. Снимать с меню правка рецепта не должна.
      const stopped = m.available === false && !!m.autoStoppedBy;
      const short = stopped ? Object.entries(minNeedsOf({ ...m, ...patch }, stock)).find(([k, need]) => num(stock[k].quantity) < need - EPS) : null;
      tx.update(ref, { ...patch, ...(!stopped ? {} : short ? { autoStoppedBy: short[0] } : { available: true, autoStoppedBy: FieldValue.delete() }) });
      return { name: String(m.name || ""), before, back: stopped && !short };
    });
    await audit(tid, uid, "recipe_changed", { kind: "dish", itemId: id, item: was.name, lines: lines.length, was: was.before.lines.length });
    return { id, stop: { on: was.back ? [was.name] : [], off: [] } };
  }

  async function savePrepared(tid, uid, body) {
    const id = idOf(body.id, "Заготовка");
    const { stock } = await loadAll(tid);
    const own = stock[id];
    if (!own) throw new HttpError(404, "Заготовка не найдена — возможно, её уже удалили");
    const lines = readLines(body.lines, stock);
    for (const l of lines) {
      if (l.itemId === id) throw bad("Заготовка не может входить в свою техкарту");
      if (contains(l.itemId, id, stock)) throw bad(`«${stock[l.itemId].name}» сама готовится из «${own.name}» — получился бы круг`);
    }
    const unit = unitOf(own.unit);
    const output = lines.length ? numberOf(body.output) : 0;
    if (lines.length && (output === null || !(output > 0) || output > 1e6)) throw bad(`Сколько получается по техкарте — число больше нуля, в «${UNIT_LABEL[unit]}»`);
    const toOrder = lines.length > 0 && (body.madeToOrder === undefined ? own.madeToOrder === true : body.madeToOrder === true);
    const ref = itemsCol(tid).doc(id);
    const was = await db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      if (!snap.exists) throw new HttpError(404, "Заготовка не найдена — возможно, её уже удалили");
      const it = snap.data() || {};
      const before = preparedRecipe(it);
      revCheck(body, before);
      if (toOrder && !before.madeToOrder && num(it.quantity) > EPS && body.force !== true) {
        throw new HttpError(409, `На складе ещё ${qtyText(num(it.quantity), unit)}. «Под заказ» списывает продукты техкарты, а этот остаток останется лежать — потом его нужно будет списать`);
      }
      tx.update(ref, { recipe: toDb(lines), recipeOutput: output, madeToOrder: toOrder, updatedAt: ts() });
      return { name: String(it.name || ""), before };
    });
    await audit(tid, uid, "recipe_changed", { kind: "prepared", itemId: id, item: was.name, lines: lines.length, was: was.before.lines.length });
    return { id, stop: await stopAfter(tid, [id, ...was.before.lines.map((l) => l.itemId), ...lines.map((l) => l.itemId)], { onlyBack: true }) };
  }

  async function produce(tid, uid, body) {
    const itemId = idOf(body.itemId, "Заготовка");
    const qty = numberOf(body.qty);
    if (qty === null || !(qty > 0) || qty > 1e6) throw bad("Сколько приготовили — число больше нуля");
    const { stock } = await loadAll(tid);
    if (!stock[itemId]) throw new HttpError(404, "Заготовка не найдена — возможно, её уже удалили");
    if (!isPrepared(stock[itemId])) throw new HttpError(409, "У этой позиции нет техкарты");
    const move = opRef(tid, body);
    const res = await db().runTransaction(async (tx) => {
      if ((await tx.get(move)).exists) return { already: true };
      // Свежие остатки — внутри транзакции: касса продаёт в эту же секунду.
      const ids = Object.keys(productionDraws(itemId, qty, stock));
      const live = { ...stock };
      for (const id of [itemId, ...ids]) {
        const snap = await tx.get(itemsCol(tid).doc(id));
        if (!snap.exists) throw new HttpError(409, "Техкарта или склад только что изменили — откройте заготовку заново");
        live[id] = snap.data() || {};
      }
      const top = live[itemId];
      if (!isPrepared(top)) throw new HttpError(409, "Техкарту только что убрали — откройте заготовку заново");
      const draws = productionDraws(itemId, qty, live);
      if (Object.keys(draws).some((id) => !live[id] || !ids.includes(id))) throw new HttpError(409, "Техкарту только что изменили — откройте заготовку заново");
      const unit = unitOf(top.unit);
      const short = Object.entries(draws).filter(([id, need]) => num(live[id].quantity) < need - EPS)
        .map(([id, need]) => `${live[id].name}: нужно ${qtyText(need, live[id].unit)}, есть ${qtyText(num(live[id].quantity), live[id].unit)}`);
      if (short.length && body.force !== true) {
        throw new HttpError(409, `Не хватает продуктов — остаток уйдёт в минус. ${short.slice(0, 4).join("; ")}${short.length > 4 ? ` и ещё ${short.length - 4}` : ""}`);
      }
      const label = `Заготовка: ${String(top.name || "")} ${qtyText(qty, unit)}`;
      let n = 0;
      for (const [id, need] of Object.entries(draws)) {
        const after = r6(num(live[id].quantity) - need);
        tx.update(itemsCol(tid).doc(id), { quantity: after, updatedAt: ts() });
        tx.set(movesCol(tid).doc(`${move.id}_p${n++}`), moveDoc(uid, id, live[id], { type: "writeoff", delta: r6(-need), resultingQty: after, reason: label }));
      }
      // Цена заготовки — средняя между остатком и новой партией, как приход.
      const batch = preparedCost(top, live) || 0;
      const old = num(top.costPrice);
      const cost = batch > 0 ? averageCost(top, qty, batch) : old;
      const after = r6(num(top.quantity) + qty);
      tx.update(itemsCol(tid).doc(itemId), { quantity: after, ...(Math.abs(cost - old) > 0.005 ? { costPrice: cost } : {}), updatedAt: ts() });
      const unitCost = batch > 0 ? batch : old;
      tx.set(move, moveDoc(uid, itemId, top, {
        type: "production", delta: r6(qty), resultingQty: after, reason: "Приготовили по техкарте", ...(unitCost > 0 ? { unitCost: r4(unitCost) } : {}),
      }));
      return { quantity: after, costPrice: cost, used: Object.keys(draws) };
    });
    if (res.already) return { itemId, already: true, stop: { on: [], off: [] } };
    return { itemId, quantity: res.quantity, costPrice: res.costPrice, stop: await stopAfter(tid, [itemId, ...res.used]) };
  }

  const save = (tid, uid, body) => {
    if (body.kind === "dish") return saveDish(tid, uid, body);
    if (body.kind === "prepared") return savePrepared(tid, uid, body);
    throw bad("Что сохраняем — блюдо или заготовку");
  };

  return { list, save, produce };
}

module.exports = { createRecipes, dishRecipe, preparedRecipe, productionDraws, preparedCost, contains, revOf };
