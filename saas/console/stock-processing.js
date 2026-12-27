// Акт разделки (переработки): одно сырьё → несколько выходов
// (Кабинет · «Склад» → «Разделка и переработка»).
//
// Пример: курица целая 10 кг → филе 4 кг, бедро 3 кг, кости на бульон 2 кг,
// отход 1 кг. Себестоимость сырья целиком (вместе с отходом) делится между
// выходами пропорционально весу × коэффициенту ценности (по умолчанию 1:
// «по весу»; филе можно оценить дороже — коэффициент 2). Сумма выходов =
// стоимости сырья до копейки: копейки округления — в самый дорогой выход.
//
// Чистые расчёты без записи — кабинет пишет остатки и строки журнала
// (type processing), учёт по партиям (saas-gateway/stock-fifo.js) берёт
// цену каждого выхода из строки журнала.

const BASE = { g: ['mass', 1], kg: ['mass', 1000], ml: ['vol', 1], l: ['vol', 1000], pcs: ['pcs', 1] };
const PRICE_DIV = { g: 1000, kg: 1, ml: 1000, l: 1, pcs: 1 };
// Ровно полкопейки округляем вверх всегда — как costKop в кассе.
const r2 = (x) => Math.round((Number(x) || 0) * (100 + 1e-10)) / 100;
const r3 = (x) => Math.round((Number(x) || 0) * 1000) / 1000;
const unitOk = (u) => (BASE[u] ? u : 'pcs'); // нет единицы — «шт», как в кассе

/** Количество в единицах цены склада (кг, л, шт) — как costPrice. */
export const inPriceUnit = (qty, unit) => (Number(qty) || 0) / PRICE_DIV[unitOk(unit)];
/** Количество в базовых единицах семейства (г, мл, шт). */
export const inBase = (qty, unit) => (Number(qty) || 0) * BASE[unitOk(unit)][1];
export const familyOf = (unit) => BASE[unitOk(unit)][0];

/**
 * План акта. raw = {id, name, unit, costPrice, quantity}, qty — сколько сырья
 * берём (в единицах сырья), outputs = [{key, name, unit, qty, coef}].
 * → { rawCost, family, outputs: [{...out, cost, unitCost}], waste, wastePct }
 * Ошибка — Error с понятным текстом.
 */
export function planProcessing(raw, qty, outputs) {
  if (!raw || !raw.id) throw new Error('Выберите, что разделываете');
  const take = Number(qty);
  if (!(take > 0) || take > 1e7) throw new Error('Укажите, сколько сырья взяли');
  const rows = (outputs || []).filter((o) => o && Number(o.qty) > 0);
  if (!rows.length) throw new Error('Добавьте хотя бы один выход');
  if (rows.length > 30) throw new Error('Не больше 30 выходов в одном акте');
  const fam = familyOf(raw.unit);
  for (const o of rows) {
    if (!String(o.name || '').trim()) throw new Error('У выхода нет названия');
    if (familyOf(o.unit) !== fam) {
      throw new Error(fam === 'pcs'
        ? `«${o.name}»: сырьё в штуках — выходы тоже в штуках`
        : `«${o.name}»: выход должен быть в ${fam === 'mass' ? 'весе (г или кг)' : 'объёме (мл или л)'}, как сырьё`);
    }
    if (Number(o.qty) > 1e7) throw new Error(`«${o.name}»: слишком большое количество`);
    if (o.key && o.key === raw.id) throw new Error('Выход не может быть тем же продуктом, что и сырьё');
  }
  const rawBase = inBase(take, raw.unit);
  const outBase = rows.reduce((s, o) => s + inBase(o.qty, o.unit), 0);
  // В штуках (1 тушка → 2 филе + 2 крыла) выходов может быть больше штук сырья.
  if (fam !== 'pcs' && outBase > rawBase * 1.0005) {
    throw new Error('Выходов по весу больше, чем сырья — проверьте количества');
  }
  const rawCost = r2(inPriceUnit(take, raw.unit) * (Number(raw.costPrice) || 0));
  const weights = rows.map((o) => inBase(o.qty, o.unit) * Math.max(0.01, Math.min(100, Number(o.coef) > 0 ? Number(o.coef) : 1)));
  const wsum = weights.reduce((s, w) => s + w, 0);
  const costs = weights.map((w) => r2((rawCost * w) / wsum));
  // Копейки округления — в самый дорогой выход: сумма выходов = стоимость сырья.
  const diff = r2(rawCost - costs.reduce((s, c) => s + c, 0));
  if (diff !== 0) {
    const big = costs.indexOf(Math.max(...costs));
    costs[big] = r2(costs[big] + diff);
  }
  const waste = fam === 'pcs' ? 0 : Math.max(0, rawBase - outBase);
  return {
    rawCost,
    family: fam,
    outputs: rows.map((o, i) => ({
      ...o, qty: r3(o.qty), coef: Number(o.coef) > 0 ? Number(o.coef) : 1,
      cost: costs[i],
      unitCost: r2(costs[i] / inPriceUnit(o.qty, o.unit)),
    })),
    waste: r3(waste), // в базовых единицах (г или мл)
    wastePct: fam === 'pcs' || !rawBase ? 0 : Math.round((waste / rawBase) * 1000) / 10,
  };
}

/**
 * Изменение цены закупки к прошлой, %: новая цена строки накладной против
 * цены закупки позиции склада. null — сравнить не с чем.
 */
export function priceJump(oldCost, newCost) {
  const a = Number(oldCost) || 0;
  const b = Number(newCost) || 0;
  if (!(a > 0) || !(b > 0)) return null;
  return Math.round(((b - a) / a) * 1000) / 10;
}
