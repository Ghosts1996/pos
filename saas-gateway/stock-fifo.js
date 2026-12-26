"use strict";
// Партии склада и учёт по FIFO (Кабинет · «Склад» → «Партии и FIFO»).
//
// Касса и кабинет пишут остаток приращениями и строки журнала
// inventoryMovements. Партии не хранятся отдельно — их собирает этот модуль
// из журнала: каждый приход (type receipt, с ценой unitCost ₽ за кг/л/шт —
// её пишут касса и проведение накладной) — новая партия; любой расход
// (продажа, списание, заготовка, минус по ревизии) забирает из самой
// старой. Так нет гонок между кассами: учёт по партиям — расчёт, а не запись.
//
//   • Остаток каждой позиции — по партиям: когда пришла, сколько осталось,
//     по какой цене, сколько дней лежит.
//   • Стоимость остатка по FIFO и по средней цене закупки.
//   • Себестоимость расхода за период по FIFO: продажи отдельно, потери
//     (порча, бой, питание персонала…) отдельно.
//
// Журнал читается за HISTORY_DAYS. Что было на складе раньше — «начальный
// остаток»: разница между остатком позиции и суммой движений, по самой
// ранней известной цене. Расход сверх партий (продали в минус) — по цене
// закупки позиции. Только цифры склада, персональных данных нет.
//
// Срок годности: у строки прихода может быть expiresAt («ГГГГ-ММ-ДД», его
// пишет приход по накладной в кабинете) — партия знает, до какого дня она
// годна; expiringBatches() — партии с остатком, у которых срок кончается
// в ближайшие 48 часов или уже кончился (сигнал владельцу и совет в кабинете).
// Разделка (акт переработки, type processing): сырьё уходит строкой с минусом,
// выходы приходят строками с плюсом и своей ценой — каждая своя партия.

const DAY = 86400000;
const HISTORY_DAYS = 180;
const EPS = 1e-9;

const UNITS = new Set(["g", "kg", "ml", "l", "pcs"]);
const unitOf = (u) => (UNITS.has(u) ? u : "pcs"); // нет единицы — «шт», как в кассе
const priceUnit = (u) => (u === "g" ? "kg" : u === "ml" ? "l" : u);
const toPriceUnit = (q, u) => (u === "g" || u === "ml" ? q / 1000 : q);
/** Отменённая строка журнала и её отмена: вместе дают ноль — в учёт не идут. */
const isLive = (m) => !(m && (m.cancelled === true || m.cancelOf));
/** Количество строки журнала в единице позиции: после смены «г» на «кг»
 *  старые строки остаются в граммах. */
function deltaIn(m, unit) {
  const d = Number.isFinite(Number(m.delta)) ? Number(m.delta) : 0;
  const from = UNITS.has(m.unit) ? m.unit : unit;
  if (from === unit) return d;
  if ((from === "g" && unit === "kg") || (from === "ml" && unit === "l")) return d / 1000;
  if ((from === "kg" && unit === "g") || (from === "l" && unit === "ml")) return d * 1000;
  return d;
}
const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const round2 = (x) => Math.round(num(x) * 100) / 100;
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : t instanceof Date ? t.getTime() : num(t));
/** «ГГГГ-ММ-ДД» срока годности или "" — только настоящая дата. */
function ymdOf(v) {
  const s = String(v || "").slice(0, 10);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(s)) return "";
  const d = new Date(`${s}T00:00:00Z`);
  return Number.isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== s ? "" : s;
}
/** Конец дня срока годности по Москве (сроки на упаковке — по дню). */
const expiryEnd = (ymd) => Date.parse(`${ymd}T23:59:59+03:00`);

/** Продажа или потеря: по строке журнала. */
function outKind(m) {
  if (m.type === "production" || m.type === "processing" || /^Заготовка:/.test(String(m.reason || ""))) return "production";
  // «Отмена возврата» снова списывает то, что вернули на склад, — это продажа.
  if (/^(Продажа|Отмена возврата)/.test(String(m.reason || ""))) return "sale";
  if (m.type === "count" || m.type === "correction") return "count";
  return "loss";
}

/**
 * Партии одной позиции по журналу. moves — строки журнала этой позиции
 * (в любом порядке). from/to — период для себестоимости расхода.
 */
function fifoItem(item, moves, { now = Date.now(), from = now - 30 * DAY, to = now } = {}) {
  const unit = unitOf(item.unit);
  const avg = num(item.costPrice);
  const list = moves
    .filter(isLive)
    .map((m) => ({ ...m, at: ms(m.createdAt), delta: deltaIn(m, unit) }))
    .filter((m) => Math.abs(m.delta) > EPS && m.at > 0)
    .sort((a, b) => a.at - b.at);
  const firstCost = (list.find((m) => m.delta > 0 && num(m.unitCost) > 0) || {}).unitCost;
  const batches = [];
  const known = list.reduce((s, m) => s + m.delta, 0);
  const opening = num(item.quantity) - known;
  if (opening > EPS) {
    batches.push({ at: list.length ? list[0].at - 1 : null, qty: opening, left: opening, cost: num(firstCost) || avg, source: "Начальный остаток", estimated: !num(firstCost) });
  }
  let lastCost = num(firstCost) || avg;
  const spent = { sale: 0, loss: 0, production: 0, count: 0 };
  const spentQty = { sale: 0, loss: 0, production: 0, count: 0 };
  let uncovered = 0; // расход сверх партий (в минус), в единицах позиции
  for (const m of list) {
    if (m.delta > 0) {
      const own = num(m.unitCost);
      const cost = own > 0 ? own : m.type === "receipt" ? avg || lastCost : lastCost || avg;
      if (own > 0) lastCost = own;
      // Чек вернули или открыли заново — продукты снова на складе, и продажи не
      // было: иначе у переоткрытого чека себестоимость считалась дважды.
      if (m.type === "refund" && m.at >= from && m.at <= to) {
        spent.sale -= toPriceUnit(m.delta, unit) * cost;
        spentQty.sale -= m.delta;
      }
      batches.push({
        at: m.at, qty: m.delta, left: m.delta, cost,
        source: m.type === "receipt" ? (m.supplier || m.reason || "Приход") : m.type === "refund" ? "Возврат на склад"
          : m.type === "production" ? "Приготовили" : m.type === "processing" ? "Разделка" : m.type === "transfer" ? (m.supplier || "Перемещение") : "Излишек",
        estimated: !(own > 0),
        expires: ymdOf(m.expiresAt), moveId: typeof m.id === "string" ? m.id : "",
      });
      continue;
    }
    let need = -m.delta;
    let value = 0;
    for (const b of batches) {
      if (need <= EPS) break;
      if (b.left <= EPS) continue;
      const take = Math.min(b.left, need);
      b.left -= take;
      need -= take;
      value += toPriceUnit(take, unit) * b.cost;
      lastCost = b.cost;
    }
    if (need > EPS) {
      uncovered += need;
      value += toPriceUnit(need, unit) * (avg || lastCost);
    }
    if (m.at >= from && m.at <= to) {
      const k = outKind(m);
      spent[k] += value;
      spentQty[k] += -m.delta;
    }
  }
  // Остаток в журнале больше, чем на складе (журнал неполный) — лишнее из старых партий.
  let extra = batches.reduce((s, b) => s + b.left, 0) - Math.max(0, num(item.quantity));
  for (const b of batches) {
    if (extra <= EPS) break;
    const take = Math.min(b.left, extra);
    b.left -= take;
    extra -= take;
  }
  const left = batches.filter((b) => b.left > EPS);
  const qty = left.reduce((s, b) => s + b.left, 0);
  const fifoValue = left.reduce((s, b) => s + toPriceUnit(b.left, unit) * b.cost, 0);
  const dated = left.filter((b) => b.at != null);
  const oldest = dated.length ? dated[0].at : null;
  const hoursLeft = (b) => (b.expires ? Math.floor((expiryEnd(b.expires) - now) / 3600000) : null);
  const withExpiry = left.filter((b) => b.expires).sort((a, b) => a.expires.localeCompare(b.expires));
  return {
    id: item.id, name: String(item.name || ""), unit, priceUnit: priceUnit(unit),
    quantity: num(item.quantity), qty: Math.round(qty * 1000) / 1000,
    avgCost: avg, fifoValue: round2(fifoValue), avgValue: round2(toPriceUnit(Math.max(0, num(item.quantity)), unit) * avg),
    oldestDays: oldest == null ? null : Math.floor((now - oldest) / DAY),
    batches: left.map((b) => ({
      at: b.at, days: b.at == null ? null : Math.floor((now - b.at) / DAY), qty: Math.round(b.qty * 1000) / 1000, left: Math.round(b.left * 1000) / 1000,
      cost: round2(b.cost), value: round2(toPriceUnit(b.left, unit) * b.cost), source: String(b.source || "").slice(0, 120), estimated: !!b.estimated,
      expires: b.expires || null, hoursLeft: hoursLeft(b), moveId: b.moveId || "",
    })),
    // Ближайший срок годности среди того, что лежит (null — сроков нет).
    expires: withExpiry.length ? withExpiry[0].expires : null,
    expiresHours: withExpiry.length ? hoursLeft(withExpiry[0]) : null,
    spent: { sale: round2(spent.sale), loss: round2(spent.loss), production: round2(spent.production), count: round2(spent.count) },
    spentQty,
    uncovered: Math.round(uncovered * 1000) / 1000,
  };
}

/** Отчёт по всем позициям: stock — {id: item}, moves — строки журнала. */
function fifoReport(stock, moves, opts = {}) {
  const byItem = {};
  for (const m of moves) {
    if (!m || !m.itemId) continue;
    (byItem[m.itemId] = byItem[m.itemId] || []).push(m);
  }
  const items = [];
  // Продукт выключили или удалили — его остатка в списке нет, но то, что уже
  // продали, стоило денег: без него прибыль за прошлые дни «вырастала» бы сама.
  const gone = [];
  for (const [id, it] of Object.entries(stock)) {
    if (!it) continue;
    (it.active === false ? gone : items).push(fifoItem({ ...it, id }, byItem[id] || [], opts));
  }
  for (const [id, list] of Object.entries(byItem)) {
    if (stock[id]) continue;
    const unit = (list.find((m) => m.unit) || {}).unit;
    gone.push(fifoItem({ id, name: String((list.find((m) => m.itemName) || {}).itemName || ""), unit, quantity: 0 }, list, opts));
  }
  items.sort((a, b) => b.fifoValue - a.fifoValue);
  const sum = (f, list = items) => round2(list.reduce((s, x) => s + f(x), 0));
  const all = [...items, ...gone];
  return {
    items,
    totals: {
      fifoValue: sum((x) => x.fifoValue),
      avgValue: sum((x) => x.avgValue),
      sale: sum((x) => x.spent.sale, all),
      loss: sum((x) => x.spent.loss, all),
      production: sum((x) => x.spent.production, all),
      count: sum((x) => x.spent.count, all),
      stale: items.filter((x) => x.oldestDays != null && x.oldestDays >= (opts.staleDays || 30) && x.qty > 0).length,
      expiring: items.filter((x) => x.expiresHours != null && x.expiresHours <= EXPIRY_WARN_HOURS).length,
    },
  };
}

const EXPIRY_WARN_HOURS = 48;

/**
 * Партии с остатком, у которых срок годности кончается в ближайшие
 * EXPIRY_WARN_HOURS часов или уже кончился: [{itemId, name, unit, left,
 * expires, hoursLeft, value, moveId}] — по возрастанию срока.
 */
function expiringBatches(report, hours = EXPIRY_WARN_HOURS) {
  const out = [];
  for (const it of (report && report.items) || []) {
    for (const b of it.batches || []) {
      if (!b.expires || b.hoursLeft == null || b.hoursLeft > hours || !(b.left > 0)) continue;
      out.push({ itemId: it.id, name: it.name, unit: it.unit, left: b.left, expires: b.expires, hoursLeft: b.hoursLeft, value: b.value, moveId: b.moveId });
    }
  }
  return out.sort((a, b) => a.expires.localeCompare(b.expires) || b.value - a.value);
}

module.exports = { isLive, deltaIn, fifoItem, fifoReport, outKind, expiringBatches, ymdOf, HISTORY_DAYS, EXPIRY_WARN_HOURS };
