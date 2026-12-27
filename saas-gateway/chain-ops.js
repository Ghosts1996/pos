"use strict";
// Сеть заведений: общее меню и перемещения товара между точками.
//
// POST /chainOps {chainId, action}:
//   points                         — точки сети (id, название);
//   stock     {tenantId}           — склад точки для перемещения;
//   menuSync  {from, to[], prices} — разослать меню точки на другие точки сети:
//              разделы с подкатегориями, позиции, добавки и техкарты; продукты склада подбираются
//              по названию, недостающие создаются с остатком 0; цены у уже
//              существующих позиций — «keep» (оставить) или «copy» (как в точке);
//              стоп-лист и остатки точек не трогаются;
//   transfer  {from, to, lines[{itemId, qty}], note} — перемещение со склада
//              одной точки на склад другой: у отправителя минус, у получателя
//              плюс (продукт подбирается по названию или создаётся), цена —
//              средняя закупочная отправителя, обе строки журнала «Перемещение».
// Права — владелец или администратор сети. Все точки — только этой сети.

// Перемещение пишется одной пачкой (≤400 операций, по 5 на строку): либо
// всё, либо ничего — иначе при сбое второй пачки у отправителя списано, а
// у получателя не пришло.
const { codesOf } = require("./stock");

const MAX_TRANSFER_LINES = 80;
const MAX_TARGETS = 50;
const ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const r3 = (n) => Math.round(n * 1000) / 1000;
// Количество: 0,4 г — это 0,0004 кг, до третьего знака оно пропало бы.
const r6 = (n) => Math.round(n * 1e6) / 1e6;
// Ровно полкопейки округляем вверх всегда — как costKop в кассе.
const r2 = (n) => Math.round(n * (100 + 1e-10)) / 100;
const key = (s) => String(s || "").toLowerCase().replace(/ё/g, "е").replace(/\s+/g, " ").trim();

// Единицы склада: количество — в своей единице, цена (costPrice) — за кг/л/шт.
const UNITS = new Set(["g", "kg", "ml", "l", "pcs"]);
const unitOf = (u) => (UNITS.has(u) ? u : "pcs");
const familyOf = (u) => (u === "g" || u === "kg" ? "w" : u === "ml" || u === "l" ? "v" : "p");
const priceUnit = (u) => (u === "g" ? "kg" : u === "ml" ? "l" : u);
/** Перевод количества между единицами одного вида (г↔кг, мл↔л). */
function convertQty(v, from, to) {
  if (from === to) return v;
  if (from === "g" && to === "kg") return v / 1000;
  if (from === "kg" && to === "g") return v * 1000;
  if (from === "ml" && to === "l") return v / 1000;
  if (from === "l" && to === "ml") return v * 1000;
  return v;
}

/**
 * Тот же продукт на складе другой точки: по названию, а назвали иначе — по
 * штрихкоду (иначе завёлся бы двойник с тем же кодом, и сканер выбирал бы
 * случайного). Вид единиц по коду обязан совпасть: г и кг — да, шт и л — нет.
 */
function finder(docs) {
  const live = docs.filter((d) => d.data.active !== false);
  const byName = new Map([...docs, ...live].map((d) => [key(d.data.name), d]));
  const byCode = new Map(live.flatMap((d) => codesOf(d.data).map((c) => [c, d])));
  return {
    find: (s) => byName.get(key(s.name))
      || codesOf(s).map((c) => byCode.get(c)).find((d) => d && familyOf(unitOf(d.data.unit)) === familyOf(unitOf(s.unit))),
    add(d) { byName.set(key(d.data.name), d); for (const c of codesOf(d.data)) byCode.set(c, d); },
    owner: (c) => byCode.get(c),
  };
}
/** Коды, которых у получателя ещё нет: касса узнает там ту же упаковку. */
function learnCodes(s, d, idx) {
  const fresh = codesOf(s).filter((c) => !idx.owner(c));
  if (!fresh.length) return {};
  const from = unitOf(s.unit), to = unitOf(d.data.unit);
  const packs = Object.fromEntries(fresh.filter((c) => num(s.codeQty?.[c]) > 0).map((c) => [c, r6(convertQty(num(s.codeQty[c]), from, to))]));
  const out = { codes: [...codesOf(d.data), ...fresh] };
  if (!d.data.gtin && s.gtin) out.gtin = s.gtin;
  if (Object.keys(packs).length) out.codeQty = { ...(d.data.codeQty || {}), ...packs };
  Object.assign(d.data, out);
  idx.add(d);
  return out;
}

/** Подмена ссылок в позиции меню / заготовке: продукты склада — по карте map,
 *  блюда комбо в добавках — по карте dishes (старый id → новый). */
function remapItem(data, map, dishes = {}) {
  const out = { ...data };
  const sw = (id) => (id && map[id] ? map[id] : id);
  if (out.inventoryItemId) out.inventoryItemId = sw(out.inventoryItemId);
  if (Array.isArray(out.components)) out.components = out.components.map((c) => ({ ...c, inventoryItemId: sw(c.inventoryItemId) }));
  if (Array.isArray(out.recipe)) out.recipe = out.recipe.map((c) => ({ ...c, inventoryItemId: sw(c.inventoryItemId) }));
  if (Array.isArray(out.modifierGroups)) {
    out.modifierGroups = out.modifierGroups.map((g) => ({
      ...g,
      options: Array.isArray(g.options)
        ? g.options.map((o) => ({
          ...o,
          ...(o.inventoryItemId ? { inventoryItemId: sw(o.inventoryItemId) } : {}),
          ...(o.menuItemId ? { menuItemId: dishes[o.menuItemId] || o.menuItemId } : {}),
        }))
        : g.options,
    }));
  }
  return out;
}

// Касса пишет эти поля только со значением: в точке-образце их нет (сняли «За
// час», убрали процент) — не должно остаться и у остальных.
const OPTIONAL_ITEM = ["hourly", "staffBonusPct", "fiscalName", "exciseKind", "deliveryOff"];

/** Номера разделов образца → номера у точки: тот же номер, иначе то же имя (у
 *  подкатегории — в том же разделе: «Кофе» бывает и в «Напитках», и в «Десертах»). */
function categoryMap(src, dst) {
  const top = (list) => list.filter((c) => !c.data.parentId), subs = (list) => list.filter((c) => c.data.parentId);
  const ids = new Set(dst.map((c) => c.id));
  const map = {};
  const place = (list, pathOf) => {
    const byPath = new Map(list.dst.map((c) => [pathOf.dst(c), c.id]));
    for (const c of list.src) map[c.id] = ids.has(c.id) ? c.id : byPath.get(pathOf.src(c)) || c.id;
  };
  place({ src: top(src), dst: top(dst) }, { src: (c) => key(c.data.name), dst: (c) => key(c.data.name) });
  place({ src: subs(src), dst: subs(dst) }, {
    src: (c) => `${map[c.data.parentId] || c.data.parentId}/${key(c.data.name)}`,
    dst: (c) => `${c.data.parentId}/${key(c.data.name)}`,
  });
  return map;
}

function createChainOps(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireChainRole, requireTenantRole = null } = deps;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const ts = () => admin.firestore.FieldValue.serverTimestamp();
  const inc = (n) => admin.firestore.FieldValue.increment(n);

  async function pointsOf(chainId) {
    const snap = await db().collection("tenants").where("chainId", "==", chainId).get();
    return snap.docs
      .filter((d) => !d.data().deleted && d.data().status !== "deleted")
      .map((d) => ({ id: d.id, name: String(d.data().name || d.id) }));
  }

  async function commit(ops) {
    for (let i = 0; i < ops.length; i += 400) {
      const b = db().batch();
      for (const op of ops.slice(i, i + 400)) op(b);
      await b.commit();
    }
  }

  /** Склад точки-получателя по названию; недостающие продукты — с остатком 0. */
  async function stockMap(srcItems, dstTid, ops) {
    const dst = (await tenant(dstTid).collection("inventoryItems").get()).docs;
    const idx = finder(dst.map((d) => ({ id: d.id, data: d.data() || {} })));
    const ids = new Set(dst.map((d) => d.id));
    const map = {};
    let created = 0;
    for (const s of srcItems) {
      const found = idx.find(s.data);
      if (found) { map[s.id] = found.id; continue; }
      const id = ids.has(s.id) ? tenant(dstTid).collection("inventoryItems").doc().id : s.id;
      map[s.id] = id;
      ids.add(id);
      created++;
      const copy = { ...s.data, quantity: 0, updatedAt: ts() };
      delete copy.lastCountAt;
      delete copy.zones; // остатки по цехам — тоже остатки образца
      idx.add({ id, data: copy });
      ops.push({ item: copy, id });
    }
    return { map, created };
  }

  async function menuSync(chainId, from, to, prices) {
    const [cats, items, inv] = await Promise.all([
      tenant(from).collection("menuCategories").get(),
      tenant(from).collection("menuItems").get(),
      tenant(from).collection("inventoryItems").get(),
    ]);
    const DEL = admin.firestore.FieldValue.delete();
    const list = (snap) => snap.docs.map((d) => ({ id: d.id, data: d.data() || {} }));
    const srcInv = list(inv);
    const srcCats = list(cats);
    const result = [];
    for (const tid of to) {
      const ops = [];
      const newStock = [];
      const { map, created } = await stockMap(srcInv, tid, newStock);
      for (const n of newStock) {
        const data = remapItem(n.item, map);
        ops.push((b) => b.set(tenant(tid).collection("inventoryItems").doc(n.id), data));
      }
      const dCats = list(await tenant(tid).collection("menuCategories").get());
      const catMap = categoryMap(srcCats, dCats);
      const hadCat = new Set(dCats.map((c) => c.id));
      for (const c of srcCats) {
        const id = catMap[c.id];
        const parent = c.data.parentId ? catMap[c.data.parentId] || c.data.parentId : "";
        const data = { ...c.data, ...(parent ? { parentId: parent } : hadCat.has(id) ? { parentId: DEL } : {}),
          // Часы подачи сняли в образце — снимаем и в точке (merge сам не уберёт).
          ...(!c.data.serve && hadCat.has(id) ? { serve: DEL } : {}) };
        ops.push((b) => b.set(tenant(tid).collection("menuCategories").doc(id), data, { merge: true }));
      }
      // Позиции: тот же id или то же название; стоп-лист и (по выбору) цены точки остаются.
      const dItems = list(await tenant(tid).collection("menuItems").get());
      const itemById = new Map(dItems.map((d) => [d.id, d.data]));
      const itemByName = new Map(dItems.map((d) => [key(d.data.name), d.id]));
      const itemMap = Object.fromEntries(items.docs.map((m) => [m.id, itemById.has(m.id) ? m.id : itemByName.get(key(m.data().name)) || m.id]));
      let added = 0, updated = 0;
      for (const m of items.docs) {
        const id = itemMap[m.id];
        const cur = itemById.get(id);
        const data = remapItem({ ...m.data(), id }, map, itemMap);
        if (data.categoryId) data.categoryId = catMap[data.categoryId] || data.categoryId;
        // Стоп-лист у каждой точки свой: образец снял блюдо сам, потому что
        // кончился его продукт, — у остальных это ничего не значит.
        const autoStopped = !!data.autoStoppedBy;
        delete data.autoStoppedBy;
        if (cur) {
          if ("available" in cur) data.available = cur.available;
          if (prices !== "copy" && "price" in cur) data.price = cur.price;
          if (prices !== "copy" && "deliveryPrice" in cur) data.deliveryPrice = cur.deliveryPrice;
          for (const k of OPTIONAL_ITEM) if (k in cur && !(k in data)) data[k] = DEL;
          updated++;
        } else {
          if (autoStopped) data.available = true;
          added++;
        }
        data.chainMenuFrom = from;
        data.chainMenuAt = ts();
        ops.push((b) => b.set(tenant(tid).collection("menuItems").doc(id), data, { merge: true }));
      }
      await commit(ops);
      result.push({ tenantId: tid, added, updated, stockCreated: created });
    }
    return result;
  }

  /** opId — номер перемещения от экрана: ответ не дошёл и нажали ещё раз —
   *  второй раз не списываем. */
  async function transfer(chainId, from, to, lines, note, uid, points, opId = "") {
    const srcName = points.find((p) => p.id === from)?.name || from;
    const dstName = points.find((p) => p.id === to)?.name || to;
    const ids = [...new Set(lines.map((l) => l.itemId))];
    const srcDocs = await Promise.all(ids.map((id) => tenant(from).collection("inventoryItems").doc(id).get()));
    const src = new Map(srcDocs.filter((d) => d.exists).map((d) => [d.id, d.data()]));
    const missing = ids.filter((id) => !src.has(id));
    if (missing.length) throw new HttpError(400, "Часть продуктов не найдена на складе отправителя — обновите список");
    const dst = (await tenant(to).collection("inventoryItems").get()).docs;
    const idx = finder(dst.map((d) => ({ id: d.id, data: d.data() || {} })));
    const at = admin.firestore.Timestamp.now();
    const actId = `tr_${opId || Date.now().toString(36) + Math.random().toString(36).slice(2, 6)}`;
    const first = tenant(from).collection("inventoryMovements").doc(actId);
    const ops = [];
    const out = [];
    for (const l of lines) {
      const s = src.get(l.itemId);
      const qty = r6(l.qty);
      const cost = num(s.costPrice);
      const name = String(s.name || "");
      const srcU = unitOf(s.unit);
      let d = idx.find(s);
      if (d && familyOf(unitOf(d.data.unit)) !== familyOf(srcU)) {
        throw new HttpError(400, `«${name}»: у «${dstName}» этот продукт в других единицах (${unitOf(d.data.unit)}, а здесь ${srcU}) — переименуйте или поправьте единицу`);
      }
      if (!d) {
        const id = tenant(to).collection("inventoryItems").doc().id;
        const copy = { ...s, quantity: 0, updatedAt: ts() };
        // Раскладка по цехам и «под заказ» — у каждой точки свои.
        for (const k of ["recipe", "recipeOutput", "madeToOrder", "zones", "lastCountAt"]) delete copy[k];
        ops.push((b) => b.set(tenant(to).collection("inventoryItems").doc(id), copy));
        d = { id, data: copy, created: true };
        idx.add(d);
      }
      const dstU = unitOf(d.data.unit);
      // У получателя — в его единицах (2 кг → 2000 г).
      const dstQty = r6(convertQty(qty, srcU, dstU));
      const dq = num(d.data.quantity);
      const dc = num(d.data.costPrice);
      // Средняя цена у получателя за кг/л/шт: прежний остаток по своей цене +
      // пришедшее по цене отправителя (обе — за одну и ту же единицу цены).
      const pu = priceUnit(dstU);
      const dqP = convertQty(dq, dstU, pu);
      const inP = convertQty(qty, srcU, pu);
      const newCost = cost > 0 ? r2(dqP > 0 && dc > 0 ? (dqP * dc + inP * cost) / (dqP + inP) : cost) : dc;
      const codes = d.created ? {} : learnCodes(s, d, idx);
      const base = { itemName: name, type: "transfer", createdAt: at, actId, employeeId: uid, chainId };
      ops.push((b) => b.update(tenant(from).collection("inventoryItems").doc(l.itemId), { quantity: inc(-qty), updatedAt: ts() }));
      const move = out.length ? tenant(from).collection("inventoryMovements").doc() : first;
      ops.push((b) => b.set(move, {
        ...base, unit: srcU, itemId: l.itemId, delta: -qty, resultingQty: r6(num(s.quantity) - qty),
        reason: `Перемещение в «${dstName}»${note ? `: ${note}` : ""}`, transferTo: to,
        ...(cost > 0 ? { unitCost: cost } : {}),
      }));
      ops.push((b) => b.set(tenant(to).collection("inventoryItems").doc(d.id), {
        quantity: inc(dstQty), ...(newCost > 0 ? { costPrice: newCost } : {}), ...codes, updatedAt: ts(),
      }, { merge: true }));
      ops.push((b) => b.set(tenant(to).collection("inventoryMovements").doc(), {
        ...base, unit: dstU, itemId: d.id, delta: dstQty, resultingQty: r6(dq + dstQty),
        reason: `Перемещение из «${srcName}»${note ? `: ${note}` : ""}`, transferFrom: from, supplier: `Точка сети «${srcName}»`,
        ...(cost > 0 ? { unitCost: cost } : {}),
      }));
      d.data = { ...d.data, quantity: dq + dstQty, costPrice: newCost };
      // Сумма — по цене за кг/л/шт: 500 г × 800 ₽/кг = 400 ₽, а не 400 000.
      out.push({ name, qty, unit: srcU, sum: r2(convertQty(qty, srcU, priceUnit(srcU)) * cost), created: !!d.created });
    }
    if (ops.length > 400) throw new HttpError(400, `За один раз — не больше ${MAX_TRANSFER_LINES} строк`);
    // Одна запись: перемещение целиком или никак, и только один раз.
    const again = await db().runTransaction(async (tx) => {
      if ((await tx.get(first)).exists) return true;
      for (const op of ops) op(tx);
      return false;
    });
    return { actId, lines: out, total: r2(out.reduce((a, x) => a + x.sum, 0)), ...(again ? { again } : {}) };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    let chainId = typeof body.chainId === "string" ? body.chainId.trim() : "";
    const action = String(body.action || "points");
    // Касса точки (сотрудник или устройство): только свой склад и только
    // отправка со своей точки. Сеть берём из самой точки, а не из запроса.
    let pointOnly = null;
    const tidIn = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (ID_RE.test(tidIn) && requireTenantRole && ["points", "stock", "transfer"].includes(action)) {
      const own = (await tenant(tidIn).get()).data() || {};
      if (own.chainId && (!chainId || chainId === own.chainId)) {
        let chainOk = true;
        try { await requireChainRole(own.chainId, decoded.uid, ["owner", "admin"]); } catch { chainOk = false; }
        if (!chainOk) {
          await requireTenantRole(tidIn, decoded.uid, ["owner", "admin", "manager", "employee"]);
          pointOnly = tidIn;
        }
        chainId = own.chainId;
      }
    }
    if (!ID_RE.test(chainId)) throw new HttpError(400, "Это заведение не в сети — перемещать некуда");
    if (!pointOnly) await requireChainRole(chainId, decoded.uid, ["owner", "admin"]);
    const points = await pointsOf(chainId);
    const own = new Set(points.map((p) => p.id));
    const pick = (v) => {
      const id = typeof v === "string" ? v.trim() : "";
      if (!ID_RE.test(id) || !own.has(id)) throw new HttpError(403, "Эта точка не из вашей сети");
      return id;
    };
    if (pointOnly && action === "stock" && body.tenantId !== pointOnly) throw new HttpError(403, "Склад другой точки смотрит владелец сети");
    if (pointOnly && action === "transfer" && body.from !== pointOnly) throw new HttpError(403, "С кассы можно отправлять только со своего склада");
    if (action === "points") return sendJson(res, 200, { points });
    if (action === "stock") {
      const tid = pick(body.tenantId);
      const snap = await tenant(tid).collection("inventoryItems").get();
      const items = snap.docs.map((d) => ({ id: d.id, name: String(d.data().name || ""), unit: d.data().unit || "pcs", quantity: r3(num(d.data().quantity)), costPrice: num(d.data().costPrice) }))
        .filter((x) => x.name).sort((a, b) => a.name.localeCompare(b.name, "ru"));
      return sendJson(res, 200, { items });
    }
    if (action === "menuSync") {
      const from = pick(body.from);
      const to = [...new Set((Array.isArray(body.to) ? body.to : []).map(pick))].filter((t) => t !== from);
      if (!to.length) throw new HttpError(400, "Выберите точки, куда разослать меню");
      if (to.length > MAX_TARGETS) throw new HttpError(400, "Слишком много точек за раз");
      const prices = body.prices === "copy" ? "copy" : "keep";
      return sendJson(res, 200, { ok: true, result: await menuSync(chainId, from, to, prices) });
    }
    if (action === "transfer") {
      const from = pick(body.from);
      const to = pick(body.to);
      if (from === to) throw new HttpError(400, "Отправитель и получатель — одна точка");
      const raw = Array.isArray(body.lines) ? body.lines : [];
      if (!raw.length || raw.length > MAX_TRANSFER_LINES) throw new HttpError(400, `Добавьте от 1 до ${MAX_TRANSFER_LINES} строк`);
      const lines = raw.map((l) => ({ itemId: String(l?.itemId || ""), qty: num(l?.qty) }));
      if (lines.some((l) => !ID_RE.test(l.itemId) || !(l.qty > 0) || l.qty > 1e6)) throw new HttpError(400, "Количество — больше нуля");
      const note = String(body.note || "").replace(/[\u0000-\u001f]/g, " ").trim().slice(0, 120);
      const opId = /^[A-Za-z0-9]{8,40}$/.test(String(body.opId || "")) ? body.opId : "";
      return sendJson(res, 200, { ok: true, ...(await transfer(chainId, from, to, lines, note, decoded.uid, points, opId)) });
    }
    throw new HttpError(400, "Неизвестное действие");
  }

  return { handle, menuSync, transfer, pointsOf };
}

module.exports = { createChainOps, remapItem };
