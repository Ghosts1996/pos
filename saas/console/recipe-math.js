// Техкарта в браузере: себестоимость порции, сколько продуктов уйдёт, на
// сколько порций хватит. Те же правила, что в кассе (lib/utils/recipe_math.dart)
// и на сервере (saas-gateway/foodcost.js, stock-recipes.js) — сверяет
// saas-gateway/test.recipes.js на случайных рецептах.
//
// Строка рецепта: { itemId, qty, unit, loss } — нетто и отход в процентах.
// stock — { id: продукт склада }, как в базе (recipe, recipeOutput, madeToOrder).

export const UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
export const FAMILY = { g: ['g', 'kg'], kg: ['g', 'kg'], ml: ['ml', 'l'], l: ['ml', 'l'], pcs: ['pcs'] };
export const MAX_DEPTH = 8;

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
export const unitOf = (u) => (UNIT[u] ? u : 'pcs'); // нет единицы — «шт», как в кассе
export const priceUnit = (u) => (u === 'g' ? 'kg' : u === 'ml' ? 'l' : u);
export const compatible = (a, b) => FAMILY[unitOf(a)].includes(unitOf(b));

export function convert(v, from, to) {
  const f = unitOf(from);
  const t = unitOf(to);
  if (f === t) return v;
  if ((f === 'g' && t === 'kg') || (f === 'ml' && t === 'l')) return v / 1000;
  if ((f === 'kg' && t === 'g') || (f === 'l' && t === 'ml')) return v * 1000;
  return v;
}

/** Живые строки рецепта: пустые и нулевые касса не читает. */
const recipeOf = (x) => (x && Array.isArray(x.recipe) ? x.recipe : []).filter((c) => c && c.inventoryItemId && num(c.weight) > 0);
export const isPrepared = (x) => num(x && x.recipeOutput) > 0 && recipeOf(x).length > 0;
export const expandsOnSale = (x) => isPrepared(x) && x.madeToOrder === true;

/** Брутто: нетто с учётом отхода. */
export function gross(qty, loss) {
  const l = Math.max(0, Math.min(95, num(loss)));
  return l <= 0 ? num(qty) : num(qty) / (1 - l / 100);
}

/** Строки из базы → строки редактора. */
export const linesFrom = (list) => (Array.isArray(list) ? list : []).filter((c) => c && c.inventoryItemId)
  .map((c) => ({ itemId: String(c.inventoryItemId), qty: num(c.weight), unit: unitOf(c.weightUnit), loss: Math.max(0, Math.min(95, num(c.lossPercent))) }));

/** Отпечаток рецепта, который открыли: сервер сверяет его при сохранении —
 *  рецепт за это время могли поменять на кассе. {lines, portions} или
 *  {lines, output, madeToOrder}. */
export const revOf = (r) => JSON.stringify([
  r.lines.map((l) => [l.itemId, l.qty, l.unit, l.loss]), r.portions === undefined ? r.output : r.portions, r.madeToOrder === true,
]);
/** Рецепт заготовки — из живого продукта склада. */
export const preparedRecipe = (it) => ({ lines: linesFrom(it.recipe), output: num(it.recipeOutput), madeToOrder: it.madeToOrder === true });

/** Разложить количество продукта на то, у чего есть цена: заготовка без своей
 *  цены или «под заказ» раскрывается по рецепту. null — петля или нет продукта. */
function expand(id, amount, unit, stock, depth = 0, path = new Set(), budget = { left: 5000 }) {
  const it = stock[id];
  if (!it) return null;
  if (!(isPrepared(it) && (num(it.costPrice) <= 0 || it.madeToOrder === true))) return [{ id, amount, unit }];
  if (depth >= MAX_DEPTH || path.has(id) || --budget.left < 0) return null;
  const k = convert(amount, unit, it.unit) / num(it.recipeOutput);
  const next = new Set(path).add(id);
  const out = [];
  for (const c of recipeOf(it)) {
    if (String(c.inventoryItemId) === id) return null; // сама в себе — не посчитать
    const sub = expand(String(c.inventoryItemId), gross(c.weight, c.lossPercent) * k, unitOf(c.weightUnit), stock, depth + 1, next, budget);
    if (!sub) return null;
    out.push(...sub);
  }
  return out;
}

/** Стоимость одной строки рецепта, ₽; null — у какого-то продукта нет цены.
 *  self — заготовка, чей рецепт считаем: круг через неё — тоже null. */
export function lineCost(line, stock, self = '') {
  if (!(num(line.qty) > 0)) return 0;
  const flat = expand(line.itemId, gross(line.qty, line.loss), line.unit, stock, 0, new Set(self ? [self] : []));
  if (!flat) return null;
  let sum = 0;
  for (const f of flat) {
    const it = stock[f.id];
    const price = num(it && it.costPrice);
    if (price <= 0) return null;
    // Сначала в единицу склада (столько спишется), потом в единицу цены.
    sum += convert(convert(f.amount, f.unit, it.unit), it.unit, priceUnit(unitOf(it.unit))) * price;
  }
  return sum;
}

/** Стоимость всех строк (на весь рецепт), ₽; null — не всё можно посчитать. */
export function recipeCost(lines, stock, self = '') {
  let sum = 0;
  for (const l of lines) {
    const c = lineCost(l, stock, self);
    if (c === null) return null;
    sum += c;
  }
  return lines.length ? sum : null;
}

/** Продукты без цены закупки, из-за которых себестоимость не посчитать: [id]. */
export function noPriceItems(lines, stock) {
  const out = new Set();
  const walk = (id, depth, path) => {
    const it = stock[id];
    if (!it) return;
    if (isPrepared(it) && (num(it.costPrice) <= 0 || it.madeToOrder === true)) {
      if (depth >= MAX_DEPTH || path.has(id)) return;
      for (const c of recipeOf(it)) if (String(c.inventoryItemId) !== id) walk(String(c.inventoryItemId), depth + 1, new Set(path).add(id));
    } else if (num(it.costPrice) <= 0) out.add(id);
  };
  lines.forEach((l) => walk(l.itemId, 0, new Set()));
  return [...out];
}

/** Что уйдёт со склада: { id: количество в единице продукта } на весь рецепт. */
export function draws(lines, stock, k = 1, self = '') {
  const budget = { left: 5000 };
  // Один в один flattenStock в кассе и на сервере: круг, слишком глубоко или
  // рецепт из удалённых продуктов — списывается сама заготовка.
  const flat = (id, amount, depth, path) => {
    const it = stock[id];
    if (!it || !(amount > 0)) return {};
    if (!expandsOnSale(it) || depth >= MAX_DEPTH || path.has(id) || --budget.left < 0) return { [id]: amount };
    const f = amount / num(it.recipeOutput);
    const next = new Set(path).add(id);
    const sum = {};
    for (const c of recipeOf(it)) {
      const sid = String(c.inventoryItemId);
      if (!stock[sid] || sid === id) continue;
      const need = convert(gross(c.weight, c.lossPercent), c.weightUnit, stock[sid].unit) * f;
      for (const [q, v] of Object.entries(flat(sid, need, depth + 1, next))) sum[q] = (sum[q] || 0) + v;
    }
    return Object.keys(sum).length ? sum : { [id]: amount };
  };
  const out = {};
  for (const l of lines) {
    if (!(num(l.qty) > 0) || l.itemId === self || !stock[l.itemId]) continue;
    const need = convert(gross(l.qty, l.loss) * k, l.unit, stock[l.itemId].unit);
    for (const [id, q] of Object.entries(flat(l.itemId, need, 0, new Set(self ? [self] : [])))) out[id] = (out[id] || 0) + q;
  }
  return out;
}

/** На сколько таких рецептов хватит остатков и какой продукт кончится первым:
 *  { n, id } | null — рецепт пуст или в нём продукт, которого уже нет. */
export function enoughFor(lines, stock, self = '') {
  if (!lines.length || lines.some((l) => !stock[l.itemId])) return null;
  let best = null;
  for (const [id, need] of Object.entries(draws(lines, stock, 1, self))) {
    if (!(need > 0)) continue;
    const n = (Math.max(0, num(stock[id].quantity)) / need) + 1e-9;
    if (best === null || n < best.n) best = { n, id };
  }
  return best;
}

/** Есть ли продукт target в рецепте заготовки id (на любой глубине). */
export function contains(id, target, stock, depth = 0, seen = new Set()) {
  const it = stock[id];
  if (!isPrepared(it) || depth >= MAX_DEPTH || seen.has(id)) return false;
  seen.add(id);
  return recipeOf(it).some((c) => String(c.inventoryItemId) === target || contains(String(c.inventoryItemId), target, stock, depth + 1, seen));
}

/** Что не так со строкой: '' | текст для человека. */
export function lineProblem(line, stock) {
  const it = stock[line.itemId];
  if (!it) return 'продукт удалён со склада — замените или уберите строку';
  if (!(num(line.qty) > 0)) return 'не указано, сколько списывать на порцию — склад не меняется';
  if (!compatible(line.unit, it.unit)) return `на складе ${UNIT[unitOf(it.unit)]}, в техкарте ${UNIT[unitOf(line.unit)]}`;
  if (it.active === false) return 'продукт выключен на складе';
  return '';
}
