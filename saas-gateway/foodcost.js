"use strict";
// Фудкост-сторож и заявка на закупку (Кабинет · «Склад»).
//
// Себестоимость порции считается так же, как в кассе (lib/models/menu_models.dart
// MenuItem.perPortion / portionCost, lib/models/inventory_models.dart costOf):
// техкарта (брутто с отходом, делённое на число порций рецепта) или простая
// привязка к товару × цена закупки продукта (₽ за кг, литр или штуку).
//
//   • Сторож (раз в час): блюдо, у которого себестоимость выросла и стала
//     выше порога от цены (по умолчанию 35%), — владельцу в бот заведения:
//     было → стало и какой продукт подорожал. По одному разу на повышение.
//   • Заявка на закупку: средний расход за 14 дней (списания по продажам и
//     заготовкам) и остаток → чего не хватит на N дней (по умолчанию 3) и
//     что ниже минимума; сколько заказать. В кабинете — по кнопке, в бот —
//     по настройке раз в день вечером.
//
// Только цифры склада и меню: персональных данных здесь нет.

const DAY = 86400000;
const fifo = require("./stock-fifo");
const HISTORY_DAYS = 14;
const DEFAULTS = { alerts: true, threshold: 35, coverDays: 3, orderDaily: false, orderHour: 16 };

const UNITS = new Set(["g", "kg", "ml", "l", "pcs"]);
const unitOf = (u) => (UNITS.has(u) ? u : "g");
const priceUnit = (u) => (u === "g" ? "kg" : u === "ml" ? "l" : u);

function convert(v, from, to) {
  const f = unitOf(from);
  const t = unitOf(to);
  if (f === t) return v;
  if (f === "g" && t === "kg") return v / 1000;
  if (f === "kg" && t === "g") return v * 1000;
  if (f === "ml" && t === "l") return v / 1000;
  if (f === "l" && t === "ml") return v * 1000;
  return v; // несовместимые единицы — как в кассе: число как есть
}

const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const round2 = (x) => Math.round(num(x) * 100) / 100;

/** Стоимость amount (в единицах unit) продукта склада, ₽. */
function costOf(inv, amount, unit) {
  const price = num(inv && inv.costPrice);
  return price <= 0 ? 0 : convert(amount, unit, priceUnit(unitOf(inv.unit))) * price;
}

const gross = (c) => {
  const loss = Math.max(0, Math.min(95, num(c.lossPercent)));
  return loss <= 0 ? num(c.weight) : num(c.weight) / (1 - loss / 100);
};

/** Строки списания на одну порцию: [{id, weight, unit}]. Продукт привязали, а
 *  количество не вписали: штучный товар — одна штука (linesFor в кассе). */
function perPortion(m, stock) {
  const comps = Array.isArray(m.components) ? m.components : [];
  if (comps.length) {
    const n = Math.max(1, Math.round(num(m.recipePortions) || 1));
    return comps.filter((c) => c && c.inventoryItemId && num(c.weight) > 0)
      .map((c) => ({ id: String(c.inventoryItemId), weight: gross(c) / n, unit: unitOf(c.weightUnit) }));
  }
  if (!m.inventoryItemId) return [];
  const id = String(m.inventoryItemId);
  if (num(m.weight) > 0) return [{ id, weight: num(m.weight), unit: unitOf(m.weightUnit) }];
  return stock && stock[id] && unitOf(stock[id].unit) === "pcs" ? [{ id, weight: 1, unit: "pcs" }] : [];
}

const MAX_DEPTH = 8;
const isPrepared = (inv) => Array.isArray(inv.recipe) && inv.recipe.length > 0 && num(inv.recipeOutput) > 0;

/**
 * Вложенные техкарты (как recipe_math.dart): заготовка без своей цены или
 * «под заказ» (madeToOrder) раскладывается по рецепту до продуктов.
 * Возвращает [{id, amount, unit}] или null — петля/нет продукта.
 */
function expand(id, amount, unit, stock, depth = 0, path = new Set()) {
  const inv = stock[id];
  if (!inv) return null;
  const needsExpand = isPrepared(inv) && (num(inv.costPrice) <= 0 || inv.madeToOrder === true);
  if (!needsExpand) return [{ id, amount, unit }];
  if (depth >= MAX_DEPTH || path.has(id)) return null;
  const k = convert(amount, unit, unitOf(inv.unit)) / num(inv.recipeOutput);
  const next = new Set(path).add(id);
  const out = [];
  for (const c of inv.recipe) {
    if (!c || !c.inventoryItemId || num(c.weight) <= 0 || String(c.inventoryItemId) === id) continue;
    const sub = expand(String(c.inventoryItemId), gross(c) * k, unitOf(c.weightUnit), stock, depth + 1, next);
    if (!sub) return null;
    out.push(...sub);
  }
  return out;
}

/** Себестоимость порции, ₽, и вклад каждого продукта. null — не всё посчитать (нет цены). */
function portionCost(m, stock) {
  const lines = perPortion(m, stock);
  if (!lines.length) return null;
  let sum = 0;
  const parts = {};
  for (const l of lines) {
    const flat = expand(l.id, l.weight, l.unit, stock);
    if (!flat) return null;
    for (const f of flat) {
      const inv = stock[f.id];
      if (!inv || num(inv.costPrice) <= 0) return null;
      const c = costOf(inv, f.amount, f.unit);
      parts[f.id] = (parts[f.id] || 0) + c;
      sum += c;
    }
  }
  return { cost: sum, parts };
}

/** Из чего складывается порция: [{id, name, qty, unit, price, cost}] — заготовки
 *  «под заказ» раскрыты до продуктов; cost null — у продукта нет цены закупки. */
function portionLines(m, stock) {
  const by = new Map();
  for (const l of perPortion(m, stock)) {
    for (const f of expand(l.id, l.weight, l.unit, stock) || [{ id: l.id, amount: l.weight, unit: l.unit }]) {
      const inv = stock[f.id];
      const unit = unitOf(inv ? inv.unit : f.unit);
      const row = by.get(f.id) || { id: f.id, name: String((inv && inv.name) || "Продукт удалён"), unit, qty: 0, price: num(inv && inv.costPrice), gone: !inv };
      row.qty += convert(f.amount, f.unit, unit);
      by.set(f.id, row);
    }
  }
  return [...by.values()].map((r) => ({
    ...r, qty: Math.round(r.qty * 1e6) / 1e6, cost: r.price > 0 ? round2(costOf(stock[r.id], r.qty, r.unit)) : null,
  }));
}

/** Фудкост всех блюд: [{id, name, price, cost, pct, parts}]. */
function menuCosts(menu, stock) {
  const out = [];
  for (const [id, m] of Object.entries(menu)) {
    const price = num(m.price);
    if (price <= 0 || m.archived === true) continue;
    const pc = portionCost(m, stock);
    if (!pc) continue;
    out.push({ id, name: String(m.name || ""), price, cost: round2(pc.cost), pct: Math.round((pc.cost / price) * 1000) / 10, parts: pc.parts });
  }
  return out.sort((a, b) => b.pct - a.pct);
}

/**
 * Что сообщить: блюда выше порога, у которых себестоимость выросла с прошлой
 * проверки (≥ 3% и ≥ 1 ₽). prev — { dishes: {id: {cost, pct}}, prices: {id: costPrice} }.
 */
function costAlerts(costs, prev, stock, { threshold = DEFAULTS.threshold } = {}) {
  const was = (prev && prev.dishes) || {};
  const wasPrice = (prev && prev.prices) || {};
  const out = [];
  for (const d of costs) {
    const p = was[d.id];
    if (!p || d.pct < threshold) continue;
    if (!(d.cost >= p.cost * 1.03 && d.cost - p.cost >= 1)) continue;
    // Главная причина — продукт, чья доля подорожала сильнее всего.
    let reason = null;
    for (const id of Object.keys(d.parts)) {
      const inv = stock[id] || {};
      const before = num(wasPrice[id]);
      const now = num(inv.costPrice);
      if (before > 0 && now > before && (!reason || now / before > reason.now / reason.before)) {
        reason = { name: String(inv.name || ""), before, now, unit: priceUnit(unitOf(inv.unit)) };
      }
    }
    out.push({ ...d, wasCost: p.cost, wasPct: p.pct, reason });
  }
  return out;
}

const UNIT_LABEL = { g: "г", kg: "кг", ml: "мл", l: "л", pcs: "шт" };
const rub = (n) => `${Math.round(num(n)).toLocaleString("ru-RU")} ₽`;
const pctText = (x) => `${String(Math.round(num(x) * 10) / 10).replace(".", ",")}%`;

function alertText(list, { venue = "Заведение", label = "" } = {}) {
  if (!list.length) return null;
  const lines = [`📈 Себестоимость выросла — ${label || venue}`];
  for (const d of list.slice(0, 8)) {
    lines.push(`• ${d.name}: ${pctText(d.wasPct)} → ${pctText(d.pct)} от цены (${rub(d.wasCost)} → ${rub(d.cost)} при цене ${rub(d.price)})`
      + (d.reason ? `\n  подорожал продукт «${d.reason.name}»: ${rub(d.reason.before)} → ${rub(d.reason.now)} за ${UNIT_LABEL[d.reason.unit] || d.reason.unit}` : ""));
  }
  if (list.length > 8) lines.push(`…и ещё ${list.length - 8}`);
  lines.push("", "Поднимите цену или поправьте техкарту. Все блюда — Кабинет · «Склад» → «Фудкост».");
  return lines.join("\n");
}

/**
 * Заявка на закупку. stock — {id: item}, used — {id: расход за HISTORY_DAYS
 * дней, в единицах позиции}. → [{id, name, unit, quantity, perDay, daysLeft, order, why}]
 */
function purchaseList(stock, used, { coverDays = DEFAULTS.coverDays, days = HISTORY_DAYS } = {}) {
  const out = [];
  for (const [id, it] of Object.entries(stock)) {
    if (it.active === false) continue;
    const q = Math.max(0, num(it.quantity));
    const perDay = num(used[id]) / days;
    const min = num(it.minQuantity);
    const need = Math.max(perDay * coverDays, min);
    if (need <= 0 || q >= need) continue;
    const unit = unitOf(it.unit);
    // Округляем заказ вверх до удобного: штуки — до целых, г/мл — до 100, кг/л — до 0,5.
    const raw = Math.max(need - q, 0);
    const step = unit === "pcs" ? 1 : unit === "g" || unit === "ml" ? 100 : 0.5;
    const order = Math.ceil(raw / step) * step;
    if (order <= 0) continue;
    out.push({
      id, name: String(it.name || ""), unit, quantity: round2(q), perDay: round2(perDay),
      daysLeft: perDay > 0 ? Math.floor(q / perDay) : null, order: round2(order),
      cost: num(it.costPrice) > 0 ? round2(costOf(it, order, unit)) : null,
      why: q <= min && min > 0 ? "ниже минимума" : `хватит на ${perDay > 0 ? Math.floor(q / perDay) : 0} дн.`,
    });
  }
  return out.sort((a, b) => (a.daysLeft ?? 99) - (b.daysLeft ?? 99) || a.name.localeCompare(b.name, "ru"));
}

function orderText(list, { venue = "Заведение", label = "", coverDays = DEFAULTS.coverDays } = {}) {
  if (!list.length) return null;
  const total = list.reduce((s, x) => s + (x.cost || 0), 0);
  return [
    `🛒 Заявка на закупку — ${label || venue} (запас на ${coverDays} дн.)`,
    ...list.slice(0, 25).map((x) => `• ${x.name} — ${String(x.order).replace(".", ",")} ${UNIT_LABEL[x.unit] || x.unit} (осталось ${String(x.quantity).replace(".", ",")}, ${x.why})`),
    list.length > 25 ? `…и ещё ${list.length - 25}` : "",
    total > 0 ? `Примерно на ${rub(total)} по последним ценам закупки.` : "",
  ].filter(Boolean).join("\n");
}

/** Текст сигнала о сроках годности. */
function expiryText(list, { venue = "Заведение", label = "" } = {}) {
  if (!list.length) return null;
  const dm = (ymd) => `${ymd.slice(8, 10)}.${ymd.slice(5, 7)}`;
  const when = (h) => (h < 0 ? "срок вышел" : h < 24 ? "истекает сегодня" : "истекает завтра");
  return [
    `⏳ Срок годности — ${label || venue}`,
    ...list.slice(0, 20).map((x) => `• ${x.name} — ${String(x.left).replace(".", ",")} ${UNIT_LABEL[x.unit] || x.unit}, годен до ${dm(x.expires)} (${when(x.hoursLeft)})${x.value > 0 ? `, ${rub(x.value)}` : ""}`),
    list.length > 20 ? `…и ещё ${list.length - 20}` : "",
    "Пустите в работу первыми или в спецпредложение; что испортилось — спишите на кассе.",
  ].filter(Boolean).join("\n");
}

function createFoodcost(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, ownerAlert = async () => false, now = () => Date.now() } = deps;
  const Timestamp = admin.firestore.Timestamp;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const stateRef = (tid) => db().collection("foodcostState").doc(tid);

  async function settingsOf(tid) {
    const d = (await tenant(tid).collection("settings").doc("foodcost").get().catch(() => null))?.data?.() || {};
    return {
      alerts: d.alerts !== false,
      threshold: Math.max(10, Math.min(90, Math.round(num(d.threshold) || DEFAULTS.threshold))),
      coverDays: Math.max(1, Math.min(14, Math.round(num(d.coverDays) || DEFAULTS.coverDays))),
      orderDaily: d.orderDaily === true,
      orderHour: Math.max(0, Math.min(23, Number.isInteger(d.orderHour) ? d.orderHour : DEFAULTS.orderHour)),
    };
  }

  async function load(tid) {
    const [menuSnap, stockSnap] = await Promise.all([tenant(tid).collection("menuItems").get(), tenant(tid).collection("inventoryItems").get()]);
    const menu = {};
    menuSnap.docs.forEach((d) => { menu[d.id] = d.data() || {}; });
    const stock = {};
    stockSnap.docs.forEach((d) => { stock[d.id] = d.data() || {}; });
    return { menu, stock };
  }

  async function usage(tid, stock = {}) {
    const since = Timestamp.fromMillis(now() - HISTORY_DAYS * DAY);
    const snap = await tenant(tid).collection("inventoryMovements").where("createdAt", ">=", since).get();
    const used = {};
    for (const d of snap.docs) {
      const m = d.data() || {};
      if (!["writeoff", "production", "processing"].includes(m.type) || !(num(m.delta) < 0) || !m.itemId || !fifo.isLive(m)) continue;
      used[m.itemId] = (used[m.itemId] || 0) - fifo.deltaIn(m, unitOf((stock[m.itemId] || m).unit));
    }
    return used;
  }

  /** Проверка одной точки: сигналы о подорожании. Возвращает число блюд в сигнале. */
  async function checkTenant(tid, { venue, label } = {}) {
    const cfg = await settingsOf(tid);
    const { menu, stock } = await load(tid);
    const costs = menuCosts(menu, stock);
    const prev = (await stateRef(tid).get()).data() || null;
    const alerts = prev && cfg.alerts ? costAlerts(costs, prev, stock, cfg) : [];
    const dishes = {};
    for (const d of costs) dishes[d.id] = { cost: d.cost, pct: d.pct };
    const prices = {};
    for (const [id, it] of Object.entries(stock)) if (num(it.costPrice) > 0) prices[id] = num(it.costPrice);
    await stateRef(tid).set({ dishes, prices, at: Timestamp.fromMillis(now()) });
    const text = alertText(alerts, { venue, label });
    if (text) await ownerAlert(tid, text);
    return alerts.length;
  }

  /**
   * Сроки годности: партии с остатком, у которых срок кончается в 48 часов
   * (или уже кончился), — владельцу в бот, каждая партия один раз.
   * Читаем журнал целиком только если в нём вообще есть сроки за последние дни.
   */
  const expiryRef = (tid) => db().collection("expiryState").doc(tid);
  async function expiringOf(tid) {
    const t = now();
    const recent = new Date(t - 45 * DAY).toISOString().slice(0, 10);
    const hint = await tenant(tid).collection("inventoryMovements").where("expiresAt", ">=", recent).limit(1).get().catch(() => null);
    if (!hint || !hint.docs || !hint.docs.length) return [];
    const { stock } = await load(tid);
    const since = Timestamp.fromMillis(t - fifo.HISTORY_DAYS * DAY);
    const snap = await tenant(tid).collection("inventoryMovements").where("createdAt", ">=", since).get();
    const moves = snap.docs.map((d) => ({ ...(d.data() || {}), id: d.id }));
    return fifo.expiringBatches(fifo.fifoReport(stock, moves, { now: t }));
  }
  async function checkExpiry(tid, { venue, label } = {}) {
    const list = await expiringOf(tid);
    if (!list.length) return 0;
    const st = (await expiryRef(tid).get().catch(() => null))?.data?.() || {};
    const alerted = st.alerted && typeof st.alerted === "object" ? { ...st.alerted } : {};
    const fresh = list.filter((x) => x.moveId && !alerted[x.moveId]);
    if (!fresh.length) return 0;
    const t = now();
    for (const x of fresh) alerted[x.moveId] = t;
    // Старые отметки (больше 60 дней) убираем — документ не растёт.
    for (const [k, v] of Object.entries(alerted)) if (t - num(v) > 60 * DAY) delete alerted[k];
    await expiryRef(tid).set({ alerted, at: Timestamp.fromMillis(t) });
    const text = expiryText(fresh, { venue, label });
    if (text) await ownerAlert(tid, text);
    return fresh.length;
  }

  /** Вечерняя заявка в бот — по настройке, раз в день в выбранный час заведения. */
  async function dailyOrder(tid, { tz = "Europe/Moscow", venue, label } = {}) {
    const cfg = await settingsOf(tid);
    if (!cfg.orderDaily) return false;
    const parts = new Intl.DateTimeFormat("ru-RU", { timeZone: tz, hour: "numeric", hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit" }).formatToParts(new Date(now()));
    const get = (t) => (parts.find((p) => p.type === t) || {}).value;
    const day = `${get("year")}-${get("month")}-${get("day")}`;
    if (Number(get("hour")) !== cfg.orderHour) return false;
    const st = (await stateRef(tid).get()).data() || {};
    if (st.orderDay === day) return false;
    await stateRef(tid).set({ orderDay: day }, { merge: true });
    const { stock } = await load(tid);
    const text = orderText(purchaseList(stock, await usage(tid, stock), cfg), { venue, label, coverDays: cfg.coverDays });
    if (text) await ownerAlert(tid, text);
    return !!text;
  }

  /** Все точки со складом: раз в час. */
  async function runAll() {
    const snap = await db().collection("tenants").where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const d of snap.docs) {
      const t = d.data() || {};
      if (t.demo === true || t.isDemo === true) continue;
      try {
        await checkTenant(d.id, { venue: t.name || "Заведение" });
        await dailyOrder(d.id, { tz: t.timezone || "Europe/Moscow", venue: t.name || "Заведение" });
        await checkExpiry(d.id, { venue: t.name || "Заведение" }).catch((e) => console.error(`expiry ${d.id}:`, e.message || e));
        n++;
      } catch (e) {
        console.error(`foodcost ${d.id}:`, e.message || e);
      }
    }
    return n;
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    const action = String(body.action || "summary");
    if (action === "settings") {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
      const s = body.settings || {};
      const patch = {
        alerts: s.alerts !== false,
        threshold: Math.max(10, Math.min(90, Math.round(num(s.threshold) || DEFAULTS.threshold))),
        coverDays: Math.max(1, Math.min(14, Math.round(num(s.coverDays) || DEFAULTS.coverDays))),
        orderDaily: s.orderDaily === true,
        orderHour: Math.max(0, Math.min(23, Math.round(num(s.orderHour) || DEFAULTS.orderHour))),
      };
      await tenant(tid).collection("settings").doc("foodcost").set(patch, { merge: true });
    } else if (action === "fifo") {
      // Партии и FIFO: журнал склада за HISTORY_DAYS → партии и себестоимость расхода.
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager"]);
      const days = [7, 30, 90].includes(Number(body.days)) ? Number(body.days) : 30;
      const t = now();
      const { stock } = await load(tid);
      const since = Timestamp.fromMillis(t - fifo.HISTORY_DAYS * DAY);
      const snap = await tenant(tid).collection("inventoryMovements").where("createdAt", ">=", since).get();
      const moves = snap.docs.map((d) => ({ ...(d.data() || {}), id: d.id }));
      const report = fifo.fifoReport(stock, moves, { now: t, from: t - days * DAY, to: t, staleDays: 30 });
      sendJson(res, 200, { days, historyDays: fifo.HISTORY_DAYS, ...report });
      return;
    } else if (action !== "summary") {
      throw new HttpError(400, "Неизвестное действие");
    } else {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager"]);
    }
    const cfg = await settingsOf(tid);
    const { menu, stock } = await load(tid);
    const costs = menuCosts(menu, stock).map(({ parts, ...d }, i) => { void parts; return i < 60 ? { ...d, lines: portionLines(menu[d.id], stock).slice(0, 40) } : d; });
    const withRecipe = Object.values(menu).filter((m) => perPortion(m, stock).length).length;
    // Продукты без цены закупки, из-за которых блюда не посчитать.
    const noPrice = new Map();
    for (const m of Object.values(menu)) {
      if (m.archived === true) continue;
      for (const l of portionLines(m, stock)) {
        if (l.cost !== null || l.gone) continue;
        const x = noPrice.get(l.id) || { id: l.id, name: l.name, unit: l.unit, dishes: 0 };
        x.dishes++;
        noPrice.set(l.id, x);
      }
    }
    const order = purchaseList(stock, await usage(tid, stock), cfg);
    sendJson(res, 200, {
      settings: cfg, dishes: costs, withRecipe, uncosted: withRecipe - costs.length,
      noPrice: [...noPrice.values()].sort((a, b) => b.dishes - a.dishes || a.name.localeCompare(b.name, "ru")).slice(0, 60),
      over: costs.filter((d) => d.pct >= cfg.threshold).length, order,
      orderTotal: round2(order.reduce((s, x) => s + (x.cost || 0), 0)),
    });
  }

  /** Срез для советов кабинета (advisor.js): настройки, меню, склад, фудкост, заявка. */
  async function snapshot(tid) {
    const cfg = await settingsOf(tid);
    const { menu, stock } = await load(tid);
    return { cfg, menu, stock, costs: menuCosts(menu, stock), order: purchaseList(stock, await usage(tid, stock), cfg) };
  }

  return { handle, checkTenant, dailyOrder, runAll, settingsOf, snapshot, checkExpiry, expiringOf };
}

module.exports = { createFoodcost, convert, costOf, perPortion, portionCost, portionLines, menuCosts, costAlerts, alertText, purchaseList, orderText, expiryText, DEFAULTS };
