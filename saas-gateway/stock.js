"use strict";
// Склад в кабинете: всё, что умеет склад кассы, — с компьютера и телефона.
//
// POST /stock {tenantId, action}:
//   card     {itemId, view, before} — карточка продукта: цена, история
//              движений (по 40 строк, before — не позже этого времени, мс;
//              view: "main" — без продаж), в каких блюдах и заготовках он есть
//              и сколько в них стоит;
//   create   {name, unit, category, minQuantity, costPrice, gtin, note, qty,
//              supplier, expiresAt} — новый продукт (остаток — приходом);
//   edit     {itemId, patch}    — название, категория, единица, порог,
//              штрихкод, заметка, включён или нет;
//   receipt  {itemId, qty, unit, price | sum, supplier, reason, expiresAt};
//   writeoff {itemId, qty, unit, reason, force};
//   count    {lines: [{itemId, qty, was}], reason, single} — фактический
//              остаток. was — остаток по учёту в момент, когда считали:
//              продажи, прошедшие после этого, не теряются;
//   price    {itemId, price, moveId} — цена закупки; moveId — исправить её и
//              в этом приходе (прибыль считается по партиям);
//   move     {moveId, qty, price, supplier, expiresAt, setPrice, refit, force} — исправить
//              приход; refit — пересчитать среднюю цену закупки, как если бы его
//              сразу провели правильно (если с тех пор её не меняли);
//   receipts {before}           — журнал поступлений: приходы накладными;
//   docSupplier {moveIds, supplier}, cancelDoc {moveIds, force} — поставщик всей
//              накладной, отменить её целиком;
//   docAdd {moveId, itemId, qty, price, expiresAt, restores, opId} — дописать
//              товар в проведённую накладную или вернуть отменённую строку
//              (restores — её номер);
//   cancel   {moveId, force}    — отменить приход, списание или корректировку;
//   remove   {itemId}           — удалить (если продукт есть в техкартах — нет);
//   recipes, recipe, produce    — рецепты блюд и заготовок, «Приготовить»
//              (stock-recipes.js);
//   sync     {itemIds}          — стоп-лист по остаткам после прихода накладной.
//
// Меняют владелец и администратор, управляющий смотрит. Каждое изменение
// остатка — одной записью с журналом движений; повтор того же запроса
// (opId) второй раз не проводится. Остаток меняется в транзакции: продажи
// касс в эту же секунду не теряются. Данных гостей и сотрудников здесь нет.

const { perPortion, portionCost, convert, unitOf, priceUnit, isPrepared, expandsOnSale, drawsOf } = require("./foodcost");
const { ymdOf } = require("./stock-fifo");
const { createRecipes } = require("./stock-recipes");

const ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const PAGE = 40;
const RECEIPTS = 400; // строк журнала поступлений за раз
const MAIN_SCAN = 5000; // сколько последних строк просмотреть, чтобы найти приходы среди продаж
const MAX_LINES = 400;
const TX_LINES = 50;
const EPS = 1e-6;
const UNIT_LABEL = { g: "г", kg: "кг", ml: "мл", l: "л", pcs: "шт" };
const familyOf = (u) => (u === "g" || u === "kg" ? "w" : u === "ml" || u === "l" ? "v" : "p");

const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
// Ровно полкопейки округляем вверх всегда — как costKop в кассе.
const r2 = (n) => Math.round(n * (100 + 1e-10)) / 100;
const r6 = (n) => Math.round(n * 1e6) / 1e6;
const clip = (v, n) => (typeof v === "string" ? v : "").replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : num(t));
const qtyText = (q, u) => `${String(Math.round(q * 1000) / 1000).replace(".", ",")} ${UNIT_LABEL[u] || ""}`.trim();

/** Число из запроса: 1.5, «1,5», «1 250». null — не число, NaN, бесконечность. */
function numberOf(v) {
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v !== "string") return null;
  const s = v.replace(/[\s\u00a0\u202f₽]/g, "").replace(",", ".");
  return s.length <= 40 && /^[+-]?(\d+\.?\d*|\.\d+)$/.test(s) ? Number(s) : null;
}

/** Штрихкод упаковки: 8–14 цифр; из кода «Честного знака» — его GTIN. */
function gtinOf(v) {
  const s = String(v || "").replace(/\s/g, "");
  if (!s) return "";
  const mark = s.match(/^(?:\]d2)?\(?01\)?(\d{14})/);
  if (mark && s.length > 16) return mark[1];
  return /^\d{8,14}$/.test(s) ? s : null;
}

const codeKey = (s) => (/^\d{8,14}$/.test(s) ? s.padStart(14, "0") : s);
/** Все коды продукта, как их хранит касса: 14 цифр с нулями, алкокод — 19. */
const codesOf = (d) => [...new Set([gtinOf(d.gtin) ? codeKey(gtinOf(d.gtin)) : "", ...(Array.isArray(d.codes) ? d.codes : [])]
  .filter((c) => typeof c === "string" && c))];

/**
 * Поле «Штрихкоды»: коды через запятую, пробел или с новой строки. Прежние
 * коды продукта остаются, какими бы они ни были. null — есть непонятный.
 */
function codesFrom(raw, item = {}) {
  const was = new Set(codesOf(item));
  const keys = [];
  for (const t of String(raw || "").split(/[\s,;]+/).filter(Boolean)) {
    const g = gtinOf(t);
    const key = was.has(t) || /^\d{19}$/.test(t) ? t : g ? codeKey(g) : null;
    if (!key) return null;
    if (!keys.includes(key)) keys.push(key);
  }
  return keys;
}

/** Средняя цена закупки после прихода — как в приходе по накладной. */
function averageCost(item, addQty, addCost) {
  const unit = unitOf(item.unit);
  const old = num(item.costPrice);
  const have = Math.max(0, convert(num(item.quantity), unit, priceUnit(unit)));
  const add = convert(addQty, unit, priceUnit(unit));
  if (!(addCost > 0)) return old;
  if (!(have > 0) || !(old > 0)) return r2(addCost);
  return r2((have * old + add * addCost) / (have + add));
}

/** Сколько каждого продукта склада нужно на порцию (в единицах склада);
 *  заготовки «под заказ» раскрываются до продуктов — как в кассе. */
function needsOf(m, stock) {
  return expandLines(perPortion(m, stock), stock);
}
/** Строки [{id, weight, unit}] → продукты склада с раскрытыми заготовками «под заказ». */
const expandLines = (lines, stock) => drawsOf(lines, stock);

/** Продуктов на самую маленькую продажу: порция блюда, а у весового товара
 *  (рецепт — на 1 кг) — 10 г: пока лежит 900 г, его можно продавать. */
function minNeedsOf(m, stock) {
  const needs = needsOf(m, stock);
  if (m.byWeight === true) for (const k of Object.keys(needs)) needs[k] *= 0.01;
  return needs;
}

/**
 * Стоп-лист после изменения остатков продуктов ids — те же правила, что у
 * кассы (syncStopLists): не хватает на порцию — блюдо снимается с пометкой
 * autoStoppedBy; хватает и снимала его касса, а не человек, — возвращается.
 * Возвращаем блюдо, только когда хватает всех его продуктов.
 */
function stopChanges(menu, stock, ids) {
  const touched = new Set(ids);
  const out = [];
  for (const [id, m] of Object.entries(menu)) {
    if (m.archived === true) continue;
    const needs = minNeedsOf(m, stock);
    const keys = Object.keys(needs);
    if (!keys.some((k) => touched.has(k))) continue;
    // Товар привязан без количества, а остаток в минусе — прихода по нему не
    // было: из-за такого блюдо не снимаем.
    const bare = !(num(m.weight) > 0) && !(Array.isArray(m.components) && m.components.length);
    const lacks = (k) => num(stock[k].quantity) < needs[k] - EPS && !(bare && num(stock[k].quantity) < 0);
    const short = keys.find((k) => touched.has(k) && lacks(k)) || null;
    const by = String(m.autoStoppedBy || "");
    const ours = !!by && (touched.has(by) || expandsOnSale(stock[by]));
    const available = m.available !== false;
    if (short && available) out.push({ id, name: String(m.name || ""), off: true, by: short });
    else if (short && ours && by !== short) out.push({ id, name: String(m.name || ""), by: short });
    else if (!short && !available && ours) {
      const other = keys.find(lacks);
      out.push(other ? { id, name: String(m.name || ""), by: other } : { id, name: String(m.name || ""), on: true });
    }
  }
  return out;
}

/** Где продукт используется: блюда (с модификаторами) и заготовки. */
function usageOf(itemId, menu, stock) {
  const dishes = [];
  for (const [id, m] of Object.entries(menu)) {
    if (m.archived === true) continue;
    const inOptions = (Array.isArray(m.modifierGroups) ? m.modifierGroups : [])
      .some((g) => g && Array.isArray(g.options) && g.options.some((o) => o && o.inventoryItemId === itemId));
    if (!inOptions && !perPortion(m, stock).some((l) => l.id === itemId)) continue;
    const pc = portionCost(m, stock);
    const price = num(m.price);
    dishes.push({ id, name: String(m.name || ""), price, cost: pc ? r2(pc.cost) : null, pct: pc && price > 0 ? Math.round((pc.cost / price) * 1000) / 10 : null });
  }
  const prepared = [];
  for (const [id, it] of Object.entries(stock)) {
    if (id !== itemId && Array.isArray(it.recipe) && it.recipe.some((c) => c && c.inventoryItemId === itemId)) prepared.push({ id, name: String(it.name || "") });
  }
  dishes.sort((a, b) => a.name.localeCompare(b.name, "ru"));
  return { dishes, prepared };
}

// Проводит человек (в отличие от продажи, заготовки, разделки, перемещения).
const MANUAL = new Set(["receipt", "writeoff", "correction", "count"]);
const isManual = (m) => MANUAL.has(m.type) && !/^(Продажа|Возврат|Заготовка:|Отмена позиции)/.test(String(m.reason || ""));

const isSale = (m) => m.type === "writeoff" && /^Продажа/.test(String(m.reason || ""));

const publicItem = (id, d) => ({
  id, name: String(d.name || ""), category: String(d.category || ""), unit: unitOf(d.unit), quantity: num(d.quantity),
  minQuantity: num(d.minQuantity), active: d.active !== false, note: String(d.note || ""), gtin: String(d.gtin || ""),
  costPrice: num(d.costPrice), isMarked: d.isMarked === true, ware: d.ware === true, prepared: isPrepared(d), madeToOrder: expandsOnSale(d),
});

const publicMove = (id, m) => ({
  id, itemId: String(m.itemId || ""), name: String(m.itemName || ""), type: String(m.type || ""), delta: num(m.delta), unit: unitOf(m.unit),
  wasQty: m.wasQty === undefined ? null : num(m.wasQty), left: m.resultingQty === undefined ? null : num(m.resultingQty),
  reason: String(m.reason || ""), supplier: String(m.supplier || ""), unitCost: num(m.unitCost), lineTotal: num(m.lineTotal), expiresAt: ymdOf(m.expiresAt), at: ms(m.createdAt),
  who: String(m.employeeName || ""), byId: String(m.employeeId || ""), cancelled: m.cancelled === true, cancels: !!m.cancelOf, restores: String(m.restores || ""),
  canCancel: isManual(m) && m.cancelled !== true && !m.cancelOf,
  canFix: m.type === "receipt" && num(m.delta) > 0 && m.cancelled !== true && !m.cancelOf,
});

/** Приход исправляют задним числом: сколько станет на складе и какой была бы
 *  средняя цена закупки. Цену не трогаем, если после этого прихода её уже
 *  меняли, — тогда costPrice не возвращаем. */
function fixPlan(m, item, { qty, price }) {
  const unit = unitOf(item.unit);
  const mu = unitOf(m.unit);
  const lot = { unit: mu, quantity: num(m.resultingQty) - num(m.delta), costPrice: num(m.prevCost) };
  const was = averageCost(lot, num(m.delta), num(m.unitCost));
  const next = averageCost(lot, qty, price);
  const quantity = r6(num(item.quantity) + convert(qty - num(m.delta), mu, unit));
  return { quantity, ...(next > 0 && Math.abs(was - num(item.costPrice)) < 0.006 && next !== num(item.costPrice) ? { costPrice: next } : {}) };
}

/** Одна накладная — строки с одним ключом, проведённые разом. */
const docIdOf = (id, m) => (m.invoiceKey ? `${m.invoiceKey}@${ms(m.createdAt)}` : id);
/** Поставщика поменяли — и в подписи «Накладная № 15 от …, ООО «Вода»». */
const reasonFor = (reason, was, now) => {
  const s = String(reason || "");
  if (!was || !s.includes(was)) return s;
  return now ? s.replace(was, () => now) : s.replace(`, ${was}`, "").replace(was, "").trim();
};

function createStock({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, onChange = () => {}, now = () => Date.now() }) {
  const Timestamp = admin.firestore.Timestamp;
  const FieldValue = admin.firestore.FieldValue;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const itemsCol = (tid) => tenant(tid).collection("inventoryItems");
  const movesCol = (tid) => tenant(tid).collection("inventoryMovements");
  const ts = () => Timestamp.fromMillis(now());
  const bad = (msg) => new HttpError(400, msg);

  const idOf = (v, what = "Продукт") => {
    if (typeof v !== "string" || !ID_RE.test(v)) throw bad(`${what} не указан`);
    return v;
  };
  const quantity = (v, { zero = false } = {}) => {
    const n = numberOf(v);
    if (n === null || n < 0 || (!zero && !(n > 0))) throw bad(zero ? "Остаток — число от нуля" : "Количество — число больше нуля");
    if (n > 1e7) throw bad("Слишком большое количество — проверьте единицу измерения");
    return n;
  };
  const money = (v) => {
    const n = numberOf(v);
    if (n === null || n < 0) throw bad("Цена — число от нуля");
    if (n > 1e7) throw bad("Слишком большая цена — проверьте, что это цена за кг, литр или штуку");
    return r2(n);
  };
  const expiry = (v) => {
    if (v === undefined || v === null || v === "") return "";
    const d = ymdOf(v);
    if (!d) throw bad("Срок годности — дата");
    return d;
  };

  async function loadAll(tid) {
    const [menuSnap, stockSnap] = await Promise.all([tenant(tid).collection("menuItems").get(), itemsCol(tid).get()]);
    const menu = {};
    const stock = {};
    menuSnap.docs.forEach((d) => { menu[d.id] = d.data() || {}; });
    stockSnap.docs.forEach((d) => { stock[d.id] = d.data() || {}; });
    return { menu, stock };
  }

  /** Стоп-лист по новым остаткам; { on: [названия], off: [названия] }. */
  /** onlyBack — только вернуть блюда в продажу: правка рецепта с меню их не
   *  снимает (рецепты заводят, когда остатков на складе ещё нет). */
  async function syncStop(tid, ids, { onlyBack = false } = {}) {
    const list = [...new Set(ids)].filter(Boolean);
    if (!list.length) return { on: [], off: [] };
    const { menu, stock } = await loadAll(tid);
    const changes = stopChanges(menu, stock, list.filter((id) => stock[id])).filter((c) => !onlyBack || !c.off);
    for (let i = 0; i < changes.length; i += 300) {
      const batch = db().batch();
      for (const c of changes.slice(i, i + 300)) {
        const ref = tenant(tid).collection("menuItems").doc(c.id);
        if (c.on) batch.update(ref, { available: true, autoStoppedBy: FieldValue.delete() });
        else batch.update(ref, { ...(c.off ? { available: false } : {}), autoStoppedBy: c.by });
      }
      await batch.commit();
    }
    return { on: changes.filter((c) => c.on).map((c) => c.name), off: changes.filter((c) => c.off).map((c) => c.name) };
  }
  // Склад уже изменён: сбой стоп-листа не должен показать «не проведено».
  const stopAfter = (tid, ids, opts) => syncStop(tid, ids, opts).catch((e) => {
    console.warn(`stock: стоп-лист ${tid}: ${e.message}`);
    return { on: [], off: [] };
  });

  const audit = (tid, uid, action, details) => tenant(tid).collection("auditLog").add({
    action, employeeName: "Кабинет", sessionId: "", tableName: "", amount: 0,
    details: { ...details, byUid: uid }, createdAt: ts(), occurredAt: now(),
  }).catch((e) => console.warn(`stock: журнал ${tid}: ${e.message}`));

  async function getItem(tx, tid, itemId) {
    const ref = itemsCol(tid).doc(itemId);
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpError(404, "Продукт не найден — возможно, его уже удалили");
    return { ref, item: snap.data() || {} };
  }

  /** Номер операции от кабинета: повтор запроса не проведёт её второй раз. */
  const opRef = (tid, body, suffix = "") => {
    const op = typeof body.opId === "string" && /^[A-Za-z0-9_-]{8,64}$/.test(body.opId) ? body.opId : "";
    return op ? movesCol(tid).doc(`w_${op}${suffix}`) : movesCol(tid).doc();
  };

  const moveDoc = (uid, itemId, item, fields) => ({
    itemId, itemName: String(item.name || ""), unit: unitOf(item.unit), employeeName: "Кабинет", byUid: uid, createdAt: ts(), ...fields,
  });

  // ---------------------------------------------------------------- карточка
  async function card(tid, body) {
    const itemId = idOf(body.itemId);
    const snap = await itemsCol(tid).doc(itemId).get();
    if (!snap.exists) throw new HttpError(404, "Продукт не найден — возможно, его уже удалили");
    let q = movesCol(tid).where("itemId", "==", itemId);
    const before = num(body.before);
    // «Не позже», а не «раньше»: строки одной секунды не теряются на границе
    // страниц (повторы кабинет отбрасывает по номеру).
    if (before > 0) q = q.where("createdAt", "<=", Timestamp.fromMillis(before));
    const main = body.view === "main";
    const list = await q.orderBy("createdAt", "desc").limit(main ? MAIN_SCAN : PAGE + 1).get();
    const docs = main ? list.docs.filter((d) => !isSale(d.data() || {})) : list.docs;
    const moves = docs.slice(0, PAGE).map((d) => publicMove(d.id, d.data() || {}));
    const out = { item: publicItem(itemId, snap.data() || {}), moves, more: docs.length > PAGE };
    if (before > 0) return out;
    const { menu, stock } = await loadAll(tid);
    const use = usageOf(itemId, menu, stock);
    return { ...out, dishes: use.dishes.slice(0, 60), dishCount: use.dishes.length, prepared: use.prepared.slice(0, 30) };
  }

  // ------------------------------------------------------------- изменения
  function itemFields(src, { partial = false } = {}) {
    const out = {};
    const has = (k) => Object.prototype.hasOwnProperty.call(src, k) && src[k] !== undefined;
    if (has("name") || !partial) {
      out.name = clip(src.name, 120);
      if (!out.name) throw bad("Укажите название продукта");
    }
    if (has("category") || !partial) out.category = clip(src.category, 60);
    if (has("note") || !partial) out.note = clip(src.note, 500);
    if (has("minQuantity") || !partial) out.minQuantity = src.minQuantity === "" || src.minQuantity == null ? 0 : quantity(src.minQuantity, { zero: true });
    if (has("gtin") || !partial) {
      const g = gtinOf(src.gtin);
      if (g === null) throw bad("Штрихкод — от 8 до 14 цифр");
      out.gtin = g;
    }
    // Посуда и инвентарь — свой раздел склада.
    if (has("ware")) out.ware = src.ware === true;
    if (has("active")) out.active = src.active !== false;
    return out;
  }

  /** Коды из формы → поля продукта. Чужой код не забираем: скан выбрал бы не тот товар. */
  async function codeFields(tid, raw, itemId = "", item = {}) {
    const keys = codesFrom(raw, item);
    if (!keys) throw bad("Штрихкод — от 8 до 14 цифр. Несколько кодов — через запятую");
    if (keys.length > 30) throw bad("Не больше 30 кодов у одного продукта");
    const fresh = keys.filter((k) => !codesOf(item).includes(k));
    if (fresh.length) {
      for (const d of (await itemsCol(tid).get()).docs) {
        const other = d.data() || {};
        const hit = d.id !== itemId && other.active !== false && codesOf(other).find((k) => fresh.includes(k));
        if (hit) throw new HttpError(409, `Код ${hit.replace(/^0(?=\d{13}$)/, "")} уже у продукта «${clip(other.name, 80)}»`);
      }
    }
    const old = gtinOf(item.gtin);
    const main = old && keys.includes(codeKey(old)) ? old : (keys.find((k) => k.length === 14) || "").replace(/^0(?=\d{13}$)/, "");
    return { gtin: main, codes: keys };
  }

  async function create(tid, uid, body) {
    const f = itemFields(body);
    if (body.codes !== undefined) Object.assign(f, await codeFields(tid, body.codes));
    if (unitOf(body.unit) !== body.unit) throw bad("Выберите единицу измерения");
    const price = body.costPrice === "" || body.costPrice == null ? 0 : money(body.costPrice);
    const qty = body.qty === "" || body.qty == null ? 0 : quantity(body.qty, { zero: true });
    const exp = expiry(body.expiresAt);
    const move = opRef(tid, body);
    // Номер операции — и номер продукта: повтор запроса не заведёт второй.
    const ref = itemsCol(tid).doc(move.id);
    const res = await db().runTransaction(async (tx) => {
      const was = await tx.get(ref);
      if (was.exists) return { already: true };
      const item = { ...f, unit: body.unit, quantity: qty, active: true, updatedAt: ts(), isMarked: false, costPrice: price, recipe: [], recipeOutput: 0 };
      tx.set(ref, item);
      if (qty > 0) {
        tx.set(move, moveDoc(uid, ref.id, item, {
          type: "receipt", delta: qty, resultingQty: qty, reason: "Новый продукт", ...(price > 0 ? { unitCost: price } : {}),
          supplier: clip(body.supplier, 120), ...(exp ? { expiresAt: exp } : {}),
        }));
      }
      return {};
    });
    return { ...res, itemId: ref.id };
  }

  async function edit(tid, body) {
    const itemId = idOf(body.itemId);
    const src = body.patch && typeof body.patch === "object" ? body.patch : {};
    const patch = itemFields(src, { partial: true });
    const unit = src.unit;
    if (unit !== undefined && unitOf(unit) !== unit) throw bad("Выберите единицу измерения");
    // Смена вида единицы (кг → шт) сломала бы техкарты с этим продуктом.
    let used = null;
    if (unit !== undefined) {
      const { menu, stock } = await loadAll(tid);
      used = usageOf(itemId, menu, stock);
    }
    if (src.codes !== undefined) {
      const now = (await itemsCol(tid).doc(itemId).get()).data() || {};
      Object.assign(patch, await codeFields(tid, src.codes, itemId, now));
    }
    await db().runTransaction(async (tx) => {
      const { ref, item } = await getItem(tx, tid, itemId);
      const from = unitOf(item.unit);
      const packs = item.codeQty && typeof item.codeQty === "object" ? item.codeQty : null;
      // Код убрали — «сколько в упаковке» для него больше не нужно.
      if (patch.codes && packs) item.codeQty = patch.codeQty = Object.fromEntries(Object.entries(packs).filter(([k]) => patch.codes.includes(k)));
      if (unit !== undefined && unit !== from) {
        if (familyOf(unit) !== familyOf(from)) {
          if (Math.abs(num(item.quantity)) > EPS || used.dishes.length || used.prepared.length || isPrepared(item)) {
            throw new HttpError(409, `«${UNIT_LABEL[from]}» нельзя перевести в «${UNIT_LABEL[unit]}»: у продукта есть остаток или он в техкартах. Заведите новый продукт с нужной единицей`);
          }
          patch.costPrice = 0;
        }
        patch.unit = unit;
        patch.quantity = r6(convert(num(item.quantity), from, unit));
        // Порог из формы — уже в новой единице; не прислали — пересчитываем.
        if (patch.minQuantity === undefined) patch.minQuantity = r6(convert(num(item.minQuantity), from, unit));
        if (num(item.recipeOutput) > 0) patch.recipeOutput = r6(convert(num(item.recipeOutput), from, unit));
        if (item.zones && typeof item.zones === "object") {
          patch.zones = Object.fromEntries(Object.entries(item.zones).map(([k, v]) => [k, r6(convert(num(v), from, unit))]));
        }
        // «Пачка — 500 г»: в килограммах это 0,5, а не 500. Другой вид единицы —
        // прежнее количество в упаковке ничего не значит.
        if (item.codeQty && typeof item.codeQty === "object") {
          patch.codeQty = familyOf(unit) !== familyOf(from) ? {}
            : Object.fromEntries(Object.entries(item.codeQty).map(([k, v]) => [k, r6(convert(num(v), from, unit))]));
        }
      }
      if (Object.keys(patch).length) tx.update(ref, { ...patch, updatedAt: ts() });
    });
    return { itemId };
  }

  /** Количество из формы в единице склада: «500 г» продукта, который в кг. */
  function inStockUnit(body, item) {
    const q = quantity(body.qty);
    const unit = unitOf(item.unit);
    const real = (v) => {
      if (!(r6(v) > 0)) throw bad("Слишком маленькое количество — проверьте единицу измерения");
      return r6(v);
    };
    if (!body.unit || body.unit === unit) return real(q);
    if (unitOf(body.unit) !== body.unit || familyOf(body.unit) !== familyOf(unit)) throw bad(`Количество укажите в «${UNIT_LABEL[unit]}»`);
    return real(convert(q, body.unit, unit));
  }

  async function receipt(tid, uid, body) {
    const itemId = idOf(body.itemId);
    const exp = expiry(body.expiresAt);
    const move = opRef(tid, body);
    const res = await db().runTransaction(async (tx) => {
      if ((await tx.get(move)).exists) return { already: true };
      const { ref, item } = await getItem(tx, tid, itemId);
      const unit = unitOf(item.unit);
      const qty = inStockUnit(body, item);
      const old = num(item.costPrice);
      let price = old;
      if (body.sum !== undefined && body.sum !== null && body.sum !== "") price = money(money(body.sum) / convert(qty, unit, priceUnit(unit)));
      else if (body.price !== undefined && body.price !== null && body.price !== "") price = money(body.price);
      const cost = averageCost(item, qty, price);
      const after = r6(num(item.quantity) + qty);
      tx.update(ref, { quantity: after, ...(cost !== old ? { costPrice: cost } : {}), updatedAt: ts() });
      tx.set(move, moveDoc(uid, itemId, item, {
        type: "receipt", delta: qty, resultingQty: after, reason: clip(body.reason, 300), supplier: clip(body.supplier, 120),
        ...(price > 0 ? { unitCost: price } : {}), ...(numberOf(body.sum) > 0 ? { lineTotal: r2(numberOf(body.sum)) } : {}), prevCost: old, ...(exp ? { expiresAt: exp } : {}),
      }));
      return { quantity: after, costPrice: cost };
    });
    return { ...res, itemId, stop: res.already ? { on: [], off: [] } : await stopAfter(tid, [itemId]) };
  }

  async function writeoff(tid, uid, body) {
    const itemId = idOf(body.itemId);
    const reason = clip(body.reason, 300);
    if (!reason) throw bad("Укажите причину списания");
    const move = opRef(tid, body);
    const seen = (await itemsCol(tid).doc(itemId).get()).data();
    if (expandsOnSale(seen)) return writeoffParts(tid, uid, body, itemId, seen, reason, move);
    const res = await db().runTransaction(async (tx) => {
      if ((await tx.get(move)).exists) return { already: true };
      const { ref, item } = await getItem(tx, tid, itemId);
      const qty = inStockUnit(body, item);
      const have = num(item.quantity);
      if (qty > Math.max(0, have) + EPS && body.force !== true) {
        throw new HttpError(409, `На складе ${qtyText(have, unitOf(item.unit))}, а списываете ${qtyText(qty, unitOf(item.unit))} — остаток уйдёт в минус`);
      }
      const after = r6(have - qty);
      tx.update(ref, { quantity: after, updatedAt: ts() });
      tx.set(move, moveDoc(uid, itemId, item, { type: "writeoff", delta: -qty, resultingQty: after, reason }));
      return { quantity: after };
    });
    return { ...res, itemId, stop: res.already ? { on: [], off: [] } : await stopAfter(tid, [itemId]) };
  }

  /**
   * Заготовка «под заказ» своего остатка не имеет: испортили литр соуса —
   * уходят продукты на литр соуса, одной записью.
   */
  async function writeoffParts(tid, uid, body, itemId, made, reason, move) {
    const { stock } = await loadAll(tid);
    const qty = inStockUnit(body, made);
    const parts = Object.entries(expandLines([{ id: itemId, weight: qty, unit: unitOf(made.unit) }], stock)).filter(([, q]) => r6(q) > 0);
    if (!parts.length) throw new HttpError(409, `У «${clip(made.name, 80)}» в техкарте нет продуктов — списывать нечего`);
    const res = await db().runTransaction(async (tx) => {
      if ((await tx.get(move)).exists) return { already: true };
      const rows = [];
      for (const [id, q] of parts) rows.push({ ...(await getItem(tx, tid, id)), id, q: r6(q) });
      const short = rows.filter((r) => r.q > Math.max(0, num(r.item.quantity)) + EPS);
      if (short.length && body.force !== true) {
        throw new HttpError(409, `Не хватает продуктов: ${short.map((r) => `${clip(r.item.name, 60)} — есть ${qtyText(num(r.item.quantity), unitOf(r.item.unit))}, нужно ${qtyText(r.q, unitOf(r.item.unit))}`).join("; ")}`);
      }
      rows.forEach((r, k) => {
        const after = r6(num(r.item.quantity) - r.q);
        tx.update(r.ref, { quantity: after, updatedAt: ts() });
        tx.set(k ? movesCol(tid).doc(`${move.id}_${k}`) : move,
          moveDoc(uid, r.id, r.item, { type: "writeoff", delta: -r.q, resultingQty: after, reason: `${reason} — ${clip(made.name, 80)}, ${qtyText(qty, unitOf(made.unit))}` }));
      });
      return { parts: rows.map((r) => ({ name: String(r.item.name || ""), qty: r.q, unit: unitOf(r.item.unit) })) };
    });
    return { ...res, itemId, stop: res.already ? { on: [], off: [] } : await stopAfter(tid, parts.map(([id]) => id)) };
  }

  async function count(tid, uid, body) {
    const src = Array.isArray(body.lines) ? body.lines : [];
    if (!src.length) throw bad("Нет ни одной посчитанной позиции");
    if (src.length > MAX_LINES) throw bad(`За один раз — до ${MAX_LINES} позиций`);
    const single = body.single === true;
    const reason = clip(body.reason, 300) || (single ? "" : "Ревизия");
    const seen = new Set();
    const lines = src.map((l) => {
      const itemId = idOf(l && l.itemId);
      if (seen.has(itemId)) throw bad("Одна позиция указана дважды");
      seen.add(itemId);
      const was = l.was === undefined || l.was === null ? null : numberOf(l.was);
      return { itemId, qty: quantity(l.qty, { zero: true }), was };
    });
    let changed = 0;
    let missing = 0;
    let already = 0;
    const totals = { plus: 0, minus: 0 };
    for (let i = 0; i < lines.length; i += TX_LINES) {
      const part = lines.slice(i, i + TX_LINES);
      const r = await db().runTransaction(async (tx) => {
        const rows = [];
        const sum = { changed: 0, missing: 0, already: 0, plus: 0, minus: 0 };
        for (let j = 0; j < part.length; j++) {
          const move = opRef(tid, body, `_${i + j}`);
          if ((await tx.get(move)).exists) { sum.already++; continue; }
          rows.push({ line: part[j], move, snap: await tx.get(itemsCol(tid).doc(part[j].itemId)) });
        }
        for (const { line, move, snap } of rows) {
          if (!snap.exists) { sum.missing++; continue; }
          const item = snap.data() || {};
          const have = num(item.quantity);
          const delta = r6(line.qty - (line.was === null ? have : line.was));
          if (Math.abs(delta) < EPS) continue;
          const after = r6(have + delta);
          tx.update(itemsCol(tid).doc(line.itemId), { quantity: after, updatedAt: ts() });
          tx.set(move, moveDoc(uid, line.itemId, item, { type: single ? "correction" : "count", delta, resultingQty: after, reason }));
          const unit = unitOf(item.unit);
          const cost = convert(Math.abs(delta), unit, priceUnit(unit)) * num(item.costPrice);
          if (delta > 0) sum.plus += cost; else sum.minus += cost;
          sum.changed++;
        }
        return sum;
      });
      changed += r.changed;
      missing += r.missing;
      already += r.already;
      totals.plus += r.plus;
      totals.minus += r.minus;
    }
    return {
      changed, missing, already, same: lines.length - changed - missing - already, plus: r2(totals.plus), minus: r2(totals.minus),
      stop: changed ? await stopAfter(tid, lines.map((l) => l.itemId)) : { on: [], off: [] },
    };
  }

  /** Приход, который правят: свой, не отменённый. */
  async function receiptOf(tx, tid, moveId, itemId = "") {
    const ref = movesCol(tid).doc(idOf(moveId, "Приход"));
    const snap = await tx.get(ref);
    const m = snap.exists ? snap.data() || {} : null;
    if (!m || (itemId && m.itemId !== itemId)) throw new HttpError(404, "Приход не найден");
    if (!publicMove(moveId, m).canFix) throw new HttpError(409, "Эту строку истории исправить нельзя");
    return { ref, m };
  }

  async function price(tid, uid, body) {
    const itemId = idOf(body.itemId);
    const value = money(body.price);
    const res = await db().runTransaction(async (tx) => {
      const { ref, item } = await getItem(tx, tid, itemId);
      const fix = body.moveId ? await receiptOf(tx, tid, body.moveId, itemId) : null;
      if (fix && !(value > 0)) throw bad("Цена прихода — больше нуля");
      tx.update(ref, { costPrice: value, updatedAt: ts() });
      if (fix) tx.update(fix.ref, { unitCost: value });
      return { from: num(item.costPrice), name: String(item.name || ""), unit: unitOf(item.unit), lotFrom: fix ? num(fix.m.unitCost) : null };
    });
    if (res.from !== value || res.lotFrom !== null) {
      await audit(tid, uid, "stock_price_changed", {
        itemId, item: res.name, unit: priceUnit(res.unit), from: res.from, to: value, ...(res.lotFrom !== null ? { receipt: true, receiptFrom: res.lotFrom } : {}),
      });
    }
    return { itemId, costPrice: value };
  }

  async function fixMove(tid, uid, body) {
    const patch = {};
    if (body.price !== undefined && body.price !== null && body.price !== "") {
      patch.unitCost = money(body.price);
      if (!(patch.unitCost > 0)) throw bad("Цена прихода — больше нуля");
    }
    if (body.supplier !== undefined) patch.supplier = clip(body.supplier, 120);
    const exp = body.expiresAt === undefined ? null : expiry(body.expiresAt);
    if (exp !== null) patch.expiresAt = exp || FieldValue.delete();
    const newQty = body.qty === undefined || body.qty === null || body.qty === "" ? null : quantity(body.qty);
    if (newQty === null && !Object.keys(patch).length) throw bad("Нечего исправлять");
    const res = await db().runTransaction(async (tx) => {
      const { ref, m } = await receiptOf(tx, tid, body.moveId);
      const item = await tx.get(itemsCol(tid).doc(String(m.itemId || "")));
      const from = num(m.delta);
      const to = newQty === null ? from : r6(newQty);
      const out = { itemId: String(m.itemId || ""), name: String(m.itemName || ""), unit: unitOf(m.unit), from: num(m.unitCost), fromQty: from, toQty: to };
      const move = { ...patch };
      if (patch.supplier !== undefined) move.reason = reasonFor(m.reason, String(m.supplier || ""), patch.supplier);
      const stock = {};
      // Из журнала поступлений: остаток и средняя цена — как если бы приход
      // сразу провели правильно.
      if (to !== from || (body.refit === true && item.exists)) {
        if (!item.exists) throw new HttpError(409, "Этого продукта уже нет на складе — исправить количество нельзя");
        const plan = fixPlan(m, item.data() || {}, { qty: to, price: patch.unitCost === undefined ? num(m.unitCost) : patch.unitCost });
        if (to < from && plan.quantity < -EPS && body.force !== true) {
          throw new HttpError(409, `Остаток уйдёт в минус: ${qtyText(plan.quantity, unitOf(item.data().unit))} — часть прихода уже израсходована`);
        }
        if (to !== from) {
          Object.assign(move, { delta: to, resultingQty: r6(num(m.resultingQty) + to - from), wasQty: m.wasQty === undefined ? from : num(m.wasQty), fixedAt: ts() });
          stock.quantity = plan.quantity;
        }
        if (plan.costPrice !== undefined) stock.costPrice = plan.costPrice;
        out.priceKept = plan.costPrice === undefined && patch.unitCost !== undefined && patch.unitCost !== num(m.unitCost);
        Object.assign(out, { quantity: plan.quantity, costPrice: plan.costPrice === undefined ? num(item.data().costPrice) : plan.costPrice });
      }
      if (body.setPrice === true && patch.unitCost > 0 && item.exists) stock.costPrice = patch.unitCost;
      tx.update(ref, move);
      if (Object.keys(stock).length) tx.update(itemsCol(tid).doc(String(m.itemId)), { ...stock, updatedAt: ts() });
      return out;
    });
    if (patch.unitCost !== undefined && patch.unitCost !== res.from) {
      await audit(tid, uid, "stock_price_changed", {
        itemId: res.itemId, item: res.name, unit: priceUnit(res.unit), from: res.from, to: patch.unitCost, receipt: true,
      });
    }
    if (res.toQty !== res.fromQty) {
      await audit(tid, uid, "stock_receipt_fixed", { itemId: res.itemId, item: res.name, unit: res.unit, from: res.fromQty, to: res.toQty });
      return { ...res, stop: await stopAfter(tid, [res.itemId]) };
    }
    return res;
  }

  /** Журнал поступлений: приходы накладными, свежие сверху. */
  async function receipts(tid, body) {
    let q = movesCol(tid).where("type", "==", "receipt");
    const before = num(body.before);
    if (before > 0) q = q.where("createdAt", "<=", Timestamp.fromMillis(before));
    const snap = await q.orderBy("createdAt", "desc").limit(RECEIPTS + 1).get();
    const byId = new Map();
    for (const d of snap.docs) {
      const m = d.data() || {};
      const id = docIdOf(d.id, m);
      if (!byId.has(id)) byId.set(id, { id, at: ms(m.createdAt), supplier: String(m.supplier || ""), reason: String(m.reason || ""), who: String(m.employeeName || ""), byId: String(m.employeeId || ""), lines: [] });
      byId.get(id).lines.push(publicMove(d.id, m));
    }
    const docs = [...byId.values()];
    const more = snap.docs.length > RECEIPTS;
    // Последняя накладная могла поместиться не целиком — её отдаст следующая страница.
    if (more && docs.length > 1) docs.pop();
    for (const x of docs) x.lines.sort((a, b) => a.name.localeCompare(b.name, "ru"));
    return { docs, more, next: docs.length ? docs[docs.length - 1].at : 0 };
  }

  const lineIds = (body) => {
    const ids = [...new Set(Array.isArray(body.moveIds) ? body.moveIds : [])];
    if (!ids.length || ids.length > RECEIPTS) throw bad("Накладная не указана");
    return ids.map((id) => idOf(id, "Приход"));
  };

  /** Поставщик у всей накладной. */
  async function docSupplier(tid, uid, body) {
    const ids = lineIds(body);
    const supplier = clip(body.supplier, 120);
    const from = await db().runTransaction(async (tx) => {
      const rows = [];
      for (const id of ids) rows.push(await receiptOf(tx, tid, id));
      for (const { ref, m } of rows) tx.update(ref, { supplier, reason: reasonFor(m.reason, String(m.supplier || ""), supplier) });
      return String(rows[0].m.supplier || "");
    });
    if (from !== supplier) await audit(tid, uid, "stock_supplier_changed", { from, to: supplier, lines: ids.length });
    return { supplier };
  }

  /**
   * Дописать в проведённую накладную ещё один товар или вернуть отменённую
   * строку: {moveId — любая строка накладной, itemId, qty, price, expiresAt,
   * opId}. Накладная остаётся одной — время, номер и поставщик прежние.
   * То же, что ReceiptsJournal.addLine в кассе.
   */
  async function docAdd(tid, uid, body) {
    const itemId = idOf(body.itemId);
    const exp = expiry(body.expiresAt);
    const head = movesCol(tid).doc(idOf(body.moveId, "Приход"));
    // Оплаты лежат у строки с наименьшим номером — дописанная идёт последней.
    const move = movesCol(tid).doc(`zzz${opRef(tid, body).id}`.slice(0, 128));
    const back = body.restores ? movesCol(tid).doc(idOf(body.restores, "Строка")) : null;
    const res = await db().runTransaction(async (tx) => {
      const was = (await tx.get(move)).data();
      if (was) return { already: true, credit: was.onCredit === true };
      const h = (await tx.get(head)).data();
      if (!h || h.type !== "receipt") throw new HttpError(404, "Накладная не найдена");
      // «Вернуть» — один раз: два экрана не поставят ту же строку на склад дважды.
      if (back) {
        const old = (await tx.get(back)).data();
        if (!old || old.type !== "receipt" || old.itemId !== itemId) throw new HttpError(404, "Строка накладной не найдена");
        if (old.cancelled !== true || old.restoredBy) throw new HttpError(409, "Эту строку уже вернули в накладную — обновите журнал");
      }
      const { ref, item } = await getItem(tx, tid, itemId);
      const qty = inStockUnit(body, item);
      const price = body.price === undefined || body.price === null || body.price === "" ? 0 : money(body.price);
      const old = num(item.costPrice);
      const cost = price > 0 ? averageCost(item, qty, price) : old;
      const after = r6(num(item.quantity) + qty);
      const key = h.invoiceKey || `manual|${head.id}`;
      if (!h.invoiceKey) tx.update(head, { invoiceKey: key });
      const same = {};
      for (const k of ["supplier", "supplierCode", "onCredit", "creditOpen", "payUntil"]) if (h[k] !== undefined) same[k] = h[k];
      tx.update(ref, { quantity: after, ...(cost !== old ? { costPrice: cost } : {}), updatedAt: ts() });
      if (back) tx.update(back, { restoredBy: move.id });
      tx.set(move, {
        ...moveDoc(uid, itemId, item, { type: "receipt", delta: qty, resultingQty: after, reason: String(h.reason || "") }),
        ...same, createdAt: h.createdAt, addedAt: ts(), invoiceKey: key, unitCost: price, prevCost: old, ...(exp ? { expiresAt: exp } : {}), ...(back ? { restores: back.id } : {}),
      });
      return { quantity: after, costPrice: cost, name: String(item.name || ""), unit: unitOf(item.unit), qty, credit: h.onCredit === true };
    });
    // Накладная подорожала — если её брали в долг, долг снова открыт. И при
    // повторе: первый раз сервер мог не успеть.
    if (res.credit) {
      const batch = db().batch();
      const key = (await move.get()).data();
      const rows = await movesCol(tid).where("invoiceKey", "==", key.invoiceKey).get();
      for (const d of rows.docs) if (ms(d.data().createdAt) === ms(key.createdAt)) batch.update(d.ref, { creditOpen: true });
      await batch.commit();
    }
    if (res.already) return { already: true };
    await audit(tid, uid, "stock_receipt_added", { itemId, item: res.name, unit: res.unit, from: 0, to: res.qty });
    return { ...res, itemId, stop: await stopAfter(tid, [itemId]) };
  }

  /** Отменить накладную целиком: все её строки, которые ещё не отменили. */
  async function cancelDoc(tid, uid, body) {
    const ids = lineIds(body);
    const rows = [];
    for (const id of ids) {
      const s = await movesCol(tid).doc(id).get();
      if (s.exists && publicMove(id, s.data() || {}).canFix) rows.push({ id, m: s.data() });
    }
    const left = {};
    for (const { m } of rows) {
      const itemId = String(m.itemId || "");
      if (!left[itemId]) { const it = await itemsCol(tid).doc(itemId).get(); left[itemId] = it.exists ? { unit: unitOf(it.data().unit), qty: num(it.data().quantity), name: String(it.data().name || "") } : null; }
      if (left[itemId]) left[itemId].qty = r6(left[itemId].qty - convert(num(m.delta), unitOf(m.unit), left[itemId].unit));
    }
    const minus = Object.values(left).filter((x) => x && x.qty < -EPS);
    if (minus.length && body.force !== true) {
      throw new HttpError(409, `Остаток уйдёт в минус: ${minus.slice(0, 3).map((x) => `${x.name} ${qtyText(x.qty, x.unit)}`).join(", ")}${minus.length > 3 ? ` и ещё ${minus.length - 3}` : ""} — часть прихода уже израсходована`);
    }
    // Продукта уже нет — остаток возвращать некуда, такую строку пропускаем.
    const live = rows.filter(({ m }) => left[String(m.itemId || "")]);
    for (const { id } of live.reverse()) await cancel(tid, uid, { moveId: id, force: true }, { quiet: true });
    return { cancelled: live.length, stop: live.length ? await stopAfter(tid, [...new Set(live.map(({ m }) => String(m.itemId)))]) : { on: [], off: [] } };
  }

  async function cancel(tid, uid, body, { quiet = false } = {}) {
    const moveId = idOf(body.moveId, "Движение");
    const ref = movesCol(tid).doc(moveId);
    const back = movesCol(tid).doc(`cancel_${moveId}`.slice(0, 128));
    const res = await db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      if (!snap.exists) throw new HttpError(404, "Движение не найдено");
      const m = snap.data() || {};
      if (m.cancelled === true) return { already: true, itemId: String(m.itemId || "") };
      if (!publicMove(moveId, m).canCancel) throw new HttpError(409, "Продажи, заготовки и перемещения отсюда не отменяются");
      const { ref: itemRef, item } = await getItem(tx, tid, String(m.itemId || ""));
      const unit = unitOf(item.unit);
      const delta = r6(-convert(num(m.delta), unitOf(m.unit), unit));
      const have = num(item.quantity);
      const after = r6(have + delta);
      if (after < -EPS && delta < 0 && body.force !== true) {
        throw new HttpError(409, `После отмены остаток уйдёт в минус: ${qtyText(after, unit)} — часть прихода уже израсходована`);
      }
      // Цена закупки возвращается, если после этого прихода её не меняли.
      let costPrice;
      if (m.type === "receipt" && m.prevCost !== undefined && num(m.prevCost) > 0) {
        const wasAvg = averageCost({ unit, quantity: num(m.resultingQty) - num(m.delta), costPrice: num(m.prevCost) }, num(m.delta), num(m.unitCost));
        if (Math.abs(wasAvg - num(item.costPrice)) < 0.006) costPrice = num(m.prevCost);
      }
      tx.update(itemRef, { quantity: after, ...(costPrice !== undefined ? { costPrice } : {}), updatedAt: ts() });
      tx.update(ref, { cancelled: true, cancelledAt: ts() });
      const what = { receipt: "приход", writeoff: "списание", count: "ревизия" }[m.type] || "корректировка";
      tx.set(back, moveDoc(uid, String(m.itemId), item, { type: "correction", delta, resultingQty: after, reason: `Отмена: ${what}`, cancelOf: moveId }));
      return { itemId: String(m.itemId), name: String(item.name || ""), type: m.type, delta: num(m.delta), unit, quantity: after, costPrice: costPrice !== undefined ? costPrice : num(item.costPrice), priceKept: m.type === "receipt" && costPrice === undefined };
    });
    if (res.already) return res;
    await audit(tid, uid, "stock_move_cancelled", { itemId: res.itemId, item: res.name, type: res.type, qty: Math.abs(res.delta), unit: res.unit });
    return quiet ? res : { ...res, stop: await stopAfter(tid, [res.itemId]) };
  }

  async function remove(tid, uid, body) {
    const itemId = idOf(body.itemId);
    const { menu, stock } = await loadAll(tid);
    if (!stock[itemId]) return { itemId, already: true };
    const use = usageOf(itemId, menu, stock);
    const names = [...use.dishes, ...use.prepared].map((x) => x.name);
    if (names.length) {
      throw new HttpError(409, `«${stock[itemId].name}» есть в техкартах: ${names.slice(0, 5).join(", ")}${names.length > 5 ? ` и ещё ${names.length - 5}` : ""}. Уберите продукт из них или выключите его — история останется`);
    }
    await itemsCol(tid).doc(itemId).delete();
    await audit(tid, uid, "stock_item_deleted", { itemId, item: String(stock[itemId].name || ""), qty: num(stock[itemId].quantity), unit: unitOf(stock[itemId].unit) });
    return { itemId };
  }

  const recipes = createRecipes({ db, HttpError, tenant, itemsCol, movesCol, loadAll, stopAfter, audit, opRef, moveDoc, ts, FieldValue, idOf, numberOf, averageCost, minNeedsOf });

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw bad("Не указано заведение");
    const action = String(body.action || "card");
    if (action === "card" || action === "recipes" || action === "receipts") {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager"]);
      sendJson(res, 200, action === "card" ? await card(tid, body) : action === "receipts" ? await receipts(tid, body) : await recipes.list(tid));
      return;
    }
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    const run = {
      create: () => create(tid, decoded.uid, body), edit: () => edit(tid, body), receipt: () => receipt(tid, decoded.uid, body),
      writeoff: () => writeoff(tid, decoded.uid, body), count: () => count(tid, decoded.uid, body), price: () => price(tid, decoded.uid, body),
      move: () => fixMove(tid, decoded.uid, body), cancel: () => cancel(tid, decoded.uid, body), remove: () => remove(tid, decoded.uid, body),
      docSupplier: () => docSupplier(tid, decoded.uid, body), docAdd: () => docAdd(tid, decoded.uid, body), cancelDoc: () => cancelDoc(tid, decoded.uid, body),
      recipe: () => recipes.save(tid, decoded.uid, body), produce: () => recipes.produce(tid, decoded.uid, body),
      sync: async () => ({ stop: await syncStop(tid, (Array.isArray(body.itemIds) ? body.itemIds : []).filter((x) => typeof x === "string" && ID_RE.test(x)).slice(0, 1000)) }),
    };
    if (!Object.prototype.hasOwnProperty.call(run, action)) throw bad("Неизвестное действие");
    const out = await run[action]();
    try { onChange(tid); } catch (_) { /* кэш отчётов обновится сам */ }
    sendJson(res, 200, { ok: true, ...out });
  }

  return { handle, syncStop };
}

module.exports = { createStock, fixPlan, stopChanges, needsOf, minNeedsOf, usageOf, averageCost, numberOf, gtinOf, codesFrom, codesOf };
