"use strict";
const { fullCategoryName } = require("./menu-tree");
const { serveOf, servedAt } = require("./menu-hours");
// Заказы Яндекс Еды и Купера — сразу в кассу.
//
// Кабинет · «Настройки» → «Яндекс Еда и Купер» (владелец, админ) выдаёт:
//  • Яндекс Еда — интеграция «касса как сервер»: адрес
//    https://pii.zalpos.ru/saas/agg/yandex/<ключ>, client_id и client_secret.
//    Менеджер Яндекс Еды вписывает их у себя; дальше Яндекс сам берёт токен
//    (POST /security/oauth/token), меню (GET /menu/{id}/composition),
//    стоп-лист (GET /menu/{id}/availability), присылает заказ (POST /order),
//    спрашивает статус (GET /order/{id}/status) и отменяет (DELETE /order/{id}).
//  • Купер — адрес для уведомлений о заказах …/agg/kuper/<ключ> и токен
//    (заголовок Authorization: Bearer <токен>); заказ — POST, статус — GET
//    …/orders/<номер>. Формат Купер согласует при подключении; разбор гибкий.
//
// Заказ становится заказом «с собой» на кассе (как с киоска): источник
// yandex_eda / kuper, номер — общий счётчик, оплата — «Оплачено в
// агрегаторе». Кассир жмёт «Подтвердить» — позиции встают в чек и уходят на
// кухню; статусы «Принят → Готовится → Готов → Выдан» агрегатор видит сам.
// Цены — из меню заведения (не из заказа), с наценкой, если её задали:
// в меню агрегатора и в чек уходит одна и та же цена. Заказ уже оплачен,
// поэтому из-за одной позиции (сняли с меню, стоп-лист) его не отклоняем —
// кассир видит, чего не хватает. Имени и телефона гостя не храним:
// курьер агрегатора забирает заказ сам; комментарий — через вычистку ПДн.
// Табак, кальяны, алкоголь и весовой товар в меню для агрегаторов не уходят.
// С настоящими кабинетами Яндекс Еды и Купера не проверено — первое
// подключение вместе с их менеджером, на тестовом заказе.

const crypto = require("crypto");
const { remoteSaleBanned, priceItems, pricedLines, localNow } = require("./guest-delivery");
const { scrubText } = require("./pii-scrub");

const KEY_RE = /^[A-Za-z0-9]{24}$/;
const ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
const TAKEAWAY_TABLE = "takeaway";
const TOKEN_TTL = 3600;
const PER_HOUR = 300;
const MAX_LINES = 60;
const MAX_LINE_QTY = 30; // больше за раз priceItems не считает — делим
const SOURCES = { yandex: "yandex_eda", kuper: "kuper" };
const NAMES = { yandex_eda: "Яндекс Еда", kuper: "Купер" };
const didBy = (source, verb) => `${NAMES[source]} ${verb}${source === "kuper" ? "" : "а"}`;
// Статус заказа на кассе → статус для Яндекс Еды.
const YANDEX_STATUS = { new: "NEW", accepted: "ACCEPTED_BY_RESTAURANT", cooking: "COOKING", ready: "READY", courier: "READY",
  done: "TAKEN_BY_COURIER", cancelled: "CANCELLED" };

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const sha = (s) => crypto.createHash("sha256").update(String(s)).digest("hex");
function randomKey(n = 24) {
  const limit = 256 - (256 % ALPHABET.length);
  let out = "";
  while (out.length < n) for (const b of crypto.randomBytes(n * 2)) if (b < limit && out.length < n) out += ALPHABET[b % ALPHABET.length];
  return out;
}
const safeEq = (a, b) => {
  const x = Buffer.from(String(a)); const y = Buffer.from(String(b));
  return x.length === y.length && crypto.timingSafeEqual(x, y);
};

/** id добавки для агрегатора: «<позиция>~<группа>~<вариант>». */
const modId = (itemId, gi, oi) => `${itemId}~${gi}~${oi}`;

/** Цена для агрегатора: наценка — вверх до рубля, без наценки — как в меню. */
function marked(price, pct) {
  const v = Math.max(0, Number(price) || 0);
  return pct > 0 ? Math.ceil(Math.round(v * (100 + pct)) / 100 - 1e-9) : round2(v);
}
const cleanPct = (v) => Math.max(0, Math.min(100, Math.round((Number(v) || 0) * 10) / 10));

/** Ставка НДС позиции (или ставка кассы по умолчанию) в числах агрегатора: −1 — без НДС. */
const vatOf = (vat, byDefault) => ({ vat22: 22, vat20: 20, vat10: 10, vat7: 7, vat5: 5, vat0: 0, none: -1 })[vat || byDefault || "none"] ?? -1;

/**
 * Выход порции, как его принимает Яндекс: целое число в «г» или «мл», других
 * единиц нет. Выход не указан или в штуках — 1 г (поле обязательное); сколько
 * таких позиций, видно в кабинете.
 */
function measureOf(m) {
  const w = Number(m.weight);
  const unit = String(m.weightUnit || "g");
  const k = { g: 1, kg: 1000, ml: 1, l: 1000 }[unit];
  if (!(w > 0) || !k) return { measure: 1, measureUnit: "г", known: false };
  return { measure: Math.max(1, Math.round(w * k)), measureUnit: unit === "ml" || unit === "l" ? "мл" : "г", known: true };
}

/** Меню заведения в формате Яндекс Еды (composition, v2). */
function yandexComposition(cats, items, { pct = 0, vat = "none" } = {}) {
  const used = new Set(items.map((m) => m.categoryId || "other"));
  return {
    categories: [
      ...cats.filter((c) => used.has(c.id)).map((c, i) => ({ id: c.id, name: fullCategoryName(c, cats) || "Меню", sortOrder: Number(c.order) || i })),
      ...(used.has("other") ? [{ id: "other", name: "Меню", sortOrder: 999 }] : []),
    ],
    items: items.map((m, i) => ({
      id: m.id,
      categoryId: m.categoryId || "other",
      name: String(m.name || ""),
      description: String(m.description || "").slice(0, 500),
      price: marked(m.price, pct),
      // «Без НДС» — поля нет: отрицательных ставок в описании Яндекса не бывает.
      ...(vatOf(m.vat, vat) >= 0 ? { vat: vatOf(m.vat, vat) } : {}),
      measure: measureOf(m).measure,
      measureUnit: measureOf(m).measureUnit,
      sortOrder: i,
      images: /^https:\/\//.test(m.imageUrl || "") ? [{ url: m.imageUrl, hash: crypto.createHash("sha1").update(m.imageUrl).digest("hex") }] : [],
      modifierGroups: (Array.isArray(m.modifierGroups) ? m.modifierGroups : []).filter((g) => g && Array.isArray(g.options) && g.options.length)
        .map((g, gi) => ({
          id: `${m.id}~${gi}`, name: String(g.name || "Добавки"),
          minSelectedModifiers: Number(g.min) || 0, maxSelectedModifiers: Number(g.max ?? 1) || g.options.length,
          modifiers: g.options.map((o, oi) => ({ id: modId(m.id, gi, oi), name: String(o.name || ""), price: marked(o.price, pct), minAmount: 0, maxAmount: 1 })),
        })),
    })),
  };
}

const list = (v) => (Array.isArray(v) ? v : []);
const fmtSum = (v) => `${round2(v).toLocaleString("ru-RU")} ₽`;

/**
 * Строки заказа агрегатора → [{ menuItemId, qty, mods: [названия] }].
 * lost — что не узнали (позиция или добавка), doubt — добавка с другим именем:
 * кассир увидит это в заказе, а не узнает от гостя, которому не довезли соус.
 */
function linesOf(items, menuMap, lost = [], doubt = []) {
  const out = [];
  for (const it of list(items)) {
    if (!it || typeof it !== "object") continue;
    const id = String(it.id ?? it.itemId ?? it.external_id ?? it.externalId ?? it.sku ?? it.product_id ?? "").trim();
    const qty = Math.floor(Number(it.quantity ?? it.qty ?? it.amount ?? 1));
    const title = String(it.name || id || "позиция").slice(0, 60);
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(id) || !(qty >= 1)) {
      lost.push(`${title}${qty > 1 ? ` ×${qty}` : ""}`);
      continue;
    }
    const m = menuMap[id] || {};
    const groups = list(m.modifierGroups);
    const names = new Set(groups.flatMap((g) => list(g && g.options).map((o) => String(o.name || ""))));
    const mods = [];
    for (const md of [...list(it.modifications), ...list(it.modifiers), ...list(it.options)]) {
      const [, gi, oi] = String((md && (md.id ?? md.external_id)) || "").split("~");
      const o = list((groups[Number(gi)] || {}).options)[Number(oi)];
      // Номер добавки — её место в списке: после правки меню на нём может
      // стоять другая. Название из заказа надёжнее; не сошлось — по номеру,
      // но кассир проверит.
      const said = String((md && md.name) || "").trim();
      const times = Math.floor(Number((md && (md.quantity ?? md.amount)) ?? 1));
      if (times > 1) doubt.push(`${title}: «${(said || String((o && o.name) || "добавка")).slice(0, 60)}» ×${times}, в чеке одна`);
      if (said && names.has(said)) mods.push(said);
      else if (o) {
        mods.push(String(o.name));
        if (said) doubt.push(`${title}: в заказе «${said.slice(0, 60)}», в чеке «${o.name}»`);
      } else if (said) lost.push(`${title}: ${said.slice(0, 60)}`);
    }
    out.push({ menuItemId: id, qty, mods, name: String(it.name || "") });
  }
  return out;
}

/**
 * Позиции заказа по ценам меню (с наценкой агрегатора). Каждая строка —
 * отдельно: то, что продать нельзя, попадает в lost, спорное — в doubt.
 */
function priceOrder(lines, menuMap, catMap, pct, lost, doubt) {
  const out = [];
  for (const l of lines) {
    const m = menuMap[l.menuItemId];
    const title = String((m || {}).name || l.name || "позиция").slice(0, 60);
    const miss = () => lost.push(`${title} ×${l.qty}`);
    if (!m || m.archived === true || m.byWeight === true || (catMap[m.categoryId] || {}).kind === "hookah") { miss(); continue; }
    if (m.available === false) doubt.push(`«${title}» сейчас в стоп-листе`);
    const base = { ...m, available: true };
    const groups = list(m.modifierGroups).map((g) => ({ ...g, min: 0, max: 0 }));
    for (let left = l.qty; left > 0; left -= MAX_LINE_QTY) {
      const line = { ...l, qty: Math.min(left, MAX_LINE_QTY) };
      let r;
      try { r = priceItems([line], { [l.menuItemId]: base }, catMap); } catch (_) {
        // Не выбрана обязательная добавка или их больше, чем можно.
        doubt.push(`«${title}»: проверьте добавки`);
        try { r = priceItems([line], { [l.menuItemId]: { ...base, modifierGroups: groups } }, catMap); } catch (_) { miss(); break; }
      }
      if (!r.items.length) { miss(); break; }
      for (const i of r.items) {
        const options = list(m.modifierGroups).flatMap((g) => list(g && g.options)).filter((o) => o && (i.mods || []).includes(String(o.name || "").trim()));
        out.push({ ...i, price: pct > 0 ? marked(m.price, pct) + options.reduce((a, o) => a + marked(o.price, pct), 0) : i.price });
      }
    }
  }
  return out;
}

/** Тело запроса агрегатора: не объект — как пустое (ответим понятной ошибкой). */
function parse(raw) {
  try {
    const b = JSON.parse(raw || "{}");
    return b && typeof b === "object" && !Array.isArray(b) ? b : {};
  } catch (_) {
    return {};
  }
}

function createAggregators(deps) {
  const { db, admin, verifyAuth, parseJsonBody, readBody, sendJson, HttpError, requireTenantRole,
    now = () => Date.now(), publicUrl = (process.env.SAAS_GATEWAY_PUBLIC_URL || "https://pii.zalpos.ru/saas").replace(/\/+$/, "") } = deps;
  const Timestamp = admin.firestore.Timestamp;
  const keys = () => db().collection("aggregatorKeys");
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const settingsRef = (tid) => tenant(tid).collection("settings").doc("aggregatorLinks");
  const tokens = new Map(); // токен → { tid, exp }
  const hits = new Map();

  async function current(tid) {
    return (await settingsRef(tid).get()).data() || {};
  }

  // ------------------------------------------------ кабинет

  async function handleLink(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    const kind = body.kind === "kuper" ? "kuper" : "yandex";
    const action = String(body.action || "get");
    if (!["get", "create", "rotate", "disable", "settings"].includes(action)) throw new HttpError(400, "Неизвестное действие");
    const cur = await current(tid);
    const c = cur[kind] || {};
    let secretShown = "";
    if (action === "create" || action === "rotate") {
      const key = randomKey();
      const secret = randomKey(32);
      await keys().doc(key).set({ tenantId: tid, kind, createdAt: Timestamp.fromMillis(now()), createdBy: decoded.uid });
      if (c.key) await keys().doc(c.key).delete().catch(() => {});
      await settingsRef(tid).set({ [kind]: { key, secretHash: sha(secret), enabled: true, markupPct: cleanPct(c.markupPct), createdAt: Timestamp.fromMillis(now()) } }, { merge: true });
      for (const [t, v] of tokens) if (v.key === c.key) tokens.delete(t);
      secretShown = secret;
    } else if (action === "disable") {
      if (c.key) await keys().doc(c.key).delete().catch(() => {});
      await settingsRef(tid).set({ [kind]: admin.firestore.FieldValue.delete() }, { merge: true });
    }
    if (action === "settings") {
      if (!c.key) throw new HttpError(409, "Сначала подключите агрегатор");
      const pct = Number(body.markupPct);
      if (!Number.isFinite(pct) || pct < 0 || pct > 100) throw new HttpError(400, "Наценка — от 0 до 100 %");
      await settingsRef(tid).set({ [kind]: { markupPct: cleanPct(pct) } }, { merge: true });
    }
    const fresh = (await current(tid))[kind] || {};
    const venue = (await tenant(tid).collection("meta").doc("venueProfile").get()).data() || {};
    const sold = kind === "yandex" && fresh.key ? (await menuOf(tid)).sellable : [];
    sendJson(res, 200, {
      kind,
      connected: !!fresh.key,
      url: fresh.key ? `${publicUrl}/agg/${kind}/${fresh.key}` : "",
      clientId: fresh.key || "",
      secret: secretShown, // только сразу после создания
      markupPct: cleanPct(fresh.markupPct),
      takeawayOn: venue.deliveryEnabled === true,
      // Яндекс показывает гостю вес порции: позиции без выхода и без фото.
      menuCount: sold.length, noMeasure: sold.filter((m) => !measureOf(m).known).length, noPhoto: sold.filter((m) => !/^https:\/\//.test(m.imageUrl || "")).length,
      lastOrderAt: fresh.lastOrderAt && typeof fresh.lastOrderAt.toMillis === "function" ? fresh.lastOrderAt.toMillis() : null,
    });
  }

  async function venueByKey(kind, key) {
    if (!KEY_RE.test(key)) return null;
    const k = await keys().doc(key).get();
    if (!k.exists || k.data().kind !== kind) return null;
    const tid = k.data().tenantId;
    const [t, cfg] = await Promise.all([tenant(tid).get(), current(tid)]);
    const c = cfg[kind] || {};
    if (!t.exists || c.key !== key || ["deleted", "suspended", "past_due"].includes((t.data() || {}).status)) return null;
    if (deps.isOperational && !(await deps.isOperational(tid))) return null; // подписка заведения или сети не оплачена
    return { tid, t: t.data() || {}, c, key };
  }

  // ------------------------------------------------ меню

  async function menuOf(tid) {
    const [items, cats, integ] = await Promise.all([tenant(tid).collection("menuItems").get(), tenant(tid).collection("menuCategories").get(),
      tenant(tid).collection("settings").doc("integrations").get()]);
    const vat = String((integ.data() || {}).kassaVat || "none");
    const catMap = Object.fromEntries(cats.docs.map((d) => [d.id, d.data() || {}]));
    const categories = cats.docs.map((d) => ({ id: d.id, ...(d.data() || {}) }))
      .filter((c) => c.hidden !== true && c.kind !== "hookah")
      .sort((a, b) => (Number(a.order) || 0) - (Number(b.order) || 0));
    const all = items.docs.map((d) => ({ id: d.id, ...(d.data() || {}) }));
    const sellable = all.filter((m) => m.archived !== true && m.byWeight !== true && m.deliveryOff !== true && Number(m.price) > 0
      && !remoteSaleBanned(m, String((catMap[m.categoryId] || {}).name || "")) && (catMap[m.categoryId] || {}).kind !== "hookah"
      && (catMap[m.categoryId] || {}).deliveryOff !== true && (catMap[m.categoryId] || {}).hidden !== true);
    return { vat, catMap, categories, sellable, menuMap: Object.fromEntries(all.map((m) => [m.id, m])) };
  }

  // ------------------------------------------------ заказ

  async function createOrder(v, source, { extId, items, comment = "", total = 0, pickupAt = null, hints = [], extra = {} }) {
    const { tid } = v;
    const h = hits.get(tid) || { n: 0, reset: now() + 3600e3 };
    if (h.reset <= now()) { h.n = 0; h.reset = now() + 3600e3; }
    if (++h.n > PER_HOUR) throw new HttpError(429, "Слишком много заказов за час");
    hits.set(tid, h);
    const venue = (await tenant(tid).collection("meta").doc("venueProfile").get()).data() || {};
    if (venue.deliveryEnabled !== true) throw new HttpError(409, "Заведение сейчас не принимает заказы с собой");
    const ext = String(extId || "").slice(0, 80);
    if (!ext) throw new HttpError(400, "Нет номера заказа");
    const tf = tenant(tid);
    const extRef = tf.collection("aggregatorOrders").doc(`${source}_${crypto.createHash("sha1").update(ext).digest("hex").slice(0, 24)}`);
    const seen = await extRef.get();
    if (seen.exists) return { orderId: seen.data().sessionId, dup: true };
    const { catMap, menuMap } = await menuOf(tid);
    const lost = [];
    const doubt = [];
    const lines = linesOf(items, menuMap, lost, doubt);
    if (!lines.length) throw new HttpError(400, "В заказе нет позиций из меню заведения");
    if (lines.length > MAX_LINES) throw new HttpError(400, "Слишком много позиций");
    const kind = source === "kuper" ? "kuper" : "yandex";
    const sellItems = priceOrder(lines, menuMap, catMap, cleanPct(v.c.markupPct), lost, doubt);
    if (!sellItems.length) throw new HttpError(409, "Этих позиций нет в продаже через агрегатор");
    const ourTotal = round2(sellItems.reduce((a, i) => a + i.price * i.qty, 0));
    const theirs = round2(total);
    if (theirs > 0 && !lost.length && Math.abs(theirs - ourTotal) > 0.5) doubt.push(`гость заплатил ${fmtSum(theirs)}, в чеке ${fmtSum(ourTotal)}`);
    const name = NAMES[source];
    const label = `${name} · ${ext.slice(-8)}`;
    const sessionRef = tf.collection("sessions").doc();
    const tableRef = tf.collection("tables").doc(TAKEAWAY_TABLE);
    const counterRef = tf.collection("settings").doc("orderCounter");
    const nowTs = Timestamp.fromMillis(now());
    const said = scrubText(String(comment || "")).replace(/\s+/g, " ").trim().slice(0, 300);
    const brief = (l) => [...new Set(l)].join("; ").slice(0, 300);
    const note = [
      lost.length ? `⚠️ Нет в этом чеке, свяжитесь с ${name === "Купер" ? "Купером" : "Яндекс Едой"}: ${brief(lost)}` : "",
      doubt.length ? `⚠️ Проверьте: ${brief(doubt)}` : "", ...hints, said,
    ].filter(Boolean).join(" · ");
    let orderNo = 0;
    await db().runTransaction(async (tx) => {
      const dup = await tx.get(extRef);
      if (dup.exists) return;
      const table = (await tx.get(tableRef)).data();
      const counter = (await tx.get(counterRef)).data();
      orderNo = (Math.trunc(Number(counter?.last)) || 0) + 1;
      tx.set(counterRef, { last: orderNo }, { merge: true });
      const active = Array.isArray(table?.activeSessionIds) ? table.activeSessionIds.map(String) : [];
      tx.set(sessionRef, {
        tableId: TAKEAWAY_TABLE, tableName: label, employeeName: name, employeeId: "", guestTag: "",
        orderType: "takeaway", orderNo, deliveryStatus: "new", source, clientUid: "", payMethod: "aggregator",
        aggregatorOrderId: ext, aggregatorTotal: theirs || ourTotal, deliveryOpen: true, pricedLines: pricedLines(sellItems), ...extra,
        ...(note ? { deliveryComment: note } : {}),
        ...(pickupAt ? { pickupAt: Timestamp.fromMillis(pickupAt) } : {}),
        appTotal: ourTotal, startTime: nowTs, plannedEnd: Timestamp.fromMillis(now() + 3 * 3600e3),
        refillCount: 0, refillHistory: [], discountCardId: "", discountPercent: 0, orderItems: [], status: "active", closedAt: null,
        paymentCash: 0, paymentCard: 0, paymentTerminal: 0, paymentComp: 0, closedWithoutPayment: false, receiptPrinted: false,
        fiscalReceiptPrinted: false, tipsCash: 0, tipsCard: 0, refunded: false, refundedAt: null,
      });
      if (table) tx.update(tableRef, { activeSessionIds: [...active, sessionRef.id], status: "occupied" });
      else tx.set(tableRef, { name: "С собой и доставка", x: 0, y: 0, seats: 0, maxOpenSessions: 200, activeSessionIds: [sessionRef.id], status: "occupied" });
      tx.set(tf.collection("guestOrders").doc(), {
        sessionId: sessionRef.id, tableId: TAKEAWAY_TABLE, tableName: `${label} · №${orderNo}`, clientUid: "", guestName: "",
        items: sellItems, comment: note || name, targetPosition: "", orderType: "takeaway", status: "new", createdAt: nowTs, source,
      });
      tx.set(extRef, { sessionId: sessionRef.id, source, extId: ext, createdAt: nowTs });
    });
    await settingsRef(tid).set({ [kind]: { lastOrderAt: nowTs } }, { merge: true }).catch(() => {});
    const fresh = await extRef.get();
    return { orderId: fresh.data().sessionId, orderNo, total: ourTotal, skipped: lost };
  }

  async function sessionOf(tid, orderId) {
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(String(orderId || ""))) return null;
    const s = await tenant(tid).collection("sessions").doc(orderId).get();
    return s.exists && ["yandex_eda", "kuper"].includes(s.data().source) ? s : null;
  }

  const signal = (v, s, comment) => tenant(v.tid).collection("waiterCalls").add({
    tableId: TAKEAWAY_TABLE, tableName: s.data().tableName || "", sessionId: s.id, clientUid: "", guestName: "", type: "order",
    comment: scrubText(comment).slice(0, 400), status: "new", createdAt: Timestamp.fromMillis(now()),
  });

  /**
   * Отмена агрегатором. Ещё не подтвердили на кассе — заказ уходит целиком:
   * заявка снимается, чек закрывается без продажи. Уже готовят — чек остаётся
   * открытым: кассир решает, закрыть его оплатой (агрегатор возместит) или
   * убрать. Закрытый чек не трогаем: деньги проведены, возврат — на кассе.
   */
  async function cancel(v, s, by, reason) {
    const tf = tenant(v.tid);
    const tableRef = tf.collection("tables").doc(TAKEAWAY_TABLE);
    const orders = await tf.collection("guestOrders").where("sessionId", "==", s.id).get();
    const said = scrubText(String(reason || "")).replace(/\s+/g, " ").trim().slice(0, 200);
    let what = "";
    await db().runTransaction(async (tx) => {
      what = "";
      const d = (await tx.get(s.ref)).data();
      if (!d || d.deliveryStatus === "cancelled" || d.aggregatorCancelledAt) return;
      const table = (await tx.get(tableRef)).data();
      const nowTs = Timestamp.fromMillis(now());
      const patch = { aggregatorCancelledAt: nowTs, cancelReason: said };
      if (d.status !== "active") what = "чек уже закрыт, оформите возврат";
      else {
        const fresh = !list(d.orderItems).length;
        Object.assign(patch, { deliveryStatus: "cancelled", deliveryStatusAt: nowTs, deliveryOpen: false, cancelledBy: by, cancelledAt: nowTs });
        if (fresh) {
          Object.assign(patch, { status: "cancelled", closedAt: nowTs });
          if (table) {
            const ids = list(table.activeSessionIds).map(String).filter((id) => id !== s.id);
            tx.update(tableRef, { activeSessionIds: ids, status: ids.length ? "occupied" : "free" });
          }
        }
        what = fresh ? "не готовьте его" : "остановите кухню. Чек открыт: уберите его или закройте, если агрегатор заплатит";
        for (const o of orders.docs) {
          if (o.data().status === "new") tx.update(o.ref, { status: "rejected", rejectReason: "Отменил агрегатор", handledAt: nowTs, handledBy: NAMES[d.source] });
        }
      }
      tx.update(s.ref, patch);
    });
    if (what) await signal(v, s, `${didBy(s.data().source, "отменил")} заказ №${s.data().orderNo || ""}${said ? `: ${said.slice(0, 120)}` : ""} — ${what}`);
  }

  /** Агрегатор изменил состав: чек сами не трогаем (блюда уже могут готовить) —
   *  кассир видит новый состав и правит. */
  async function changed(v, s, items) {
    const { menuMap } = await menuOf(v.tid);
    const lost = [];
    const lines = linesOf(items, menuMap, lost);
    const text = [...lines.map((l) => `${(menuMap[l.menuItemId] || {}).name || l.name || "позиция"} ×${l.qty}${l.mods.length ? ` (${l.mods.join(", ")})` : ""}`), ...lost].join("; ");
    const mark = crypto.createHash("sha1").update(text).digest("hex").slice(0, 16);
    if (!text || s.data().aggregatorItems === mark) return; // то же самое ещё раз
    if (["cancelled", "done"].includes(s.data().deliveryStatus)) return; // заказа уже нет в работе
    await s.ref.update({ aggregatorItems: mark });
    await signal(v, s, `${didBy(s.data().source, "изменил")} заказ №${s.data().orderNo || ""}. Теперь: ${text}. Сверьте с чеком`);
  }

  // ------------------------------------------------ Яндекс Еда

  /** Когда меню менялось: дата прежняя — Яндекс не загружает его заново. */
  async function menuChangedAt(v, menu) {
    const hash = crypto.createHash("sha1").update(JSON.stringify(menu)).digest("hex");
    if (v.c.menuHash === hash && v.c.menuAt) return v.c.menuAt;
    const at = new Date(now()).toISOString();
    await settingsRef(v.tid).set({ yandex: { menuHash: hash, menuAt: at } }, { merge: true }).catch(() => {});
    return at;
  }

  /** Код курьера (его называют при выдаче), приборы, кто везёт — кассиру в заказ. */
  function yandexHints(body) {
    const di = body.deliveryInfo || {};
    const code = String(di.pickupCode || "").replace(/[^\p{L}\d -]/gu, "").trim().slice(0, 20);
    const persons = Math.floor(Number(body.persons));
    return [
      body.discriminator === "marketplace" ? "⚠️ Везёт само заведение: адрес и телефон гостя — в приложении Яндекс Еды" : "",
      body.discriminator === "pickup" ? "Гость заберёт сам" : "",
      code ? `Код курьера: ${code}` : "",
      persons > 0 && persons <= 100 ? `Приборов: ${persons}` : "",
    ].filter(Boolean);
  }

  async function yandex(req, res, key, rest) {
    const json = (code, body, type = "application/json") => {
      res.writeHead(code, { "Content-Type": `${type}; charset=utf-8`, "Cache-Control": "no-store" });
      res.end(JSON.stringify(body));
    };
    const done = () => { res.writeHead(204, { "Cache-Control": "no-store" }); res.end(); };
    const v = await venueByKey("yandex", key);
    if (!v) return json(404, [{ code: 404, description: "integration not found" }]);
    if (rest === "security/oauth/token" && req.method === "POST") {
      const raw = await readBody(req, 16384);
      const p = /^\s*\{/.test(raw) ? (() => { try { return JSON.parse(raw); } catch (_) { return {}; } })() : Object.fromEntries(new URLSearchParams(raw));
      if (String(p.client_id || "") !== key || !safeEq(sha(p.client_secret || ""), v.c.secretHash || "")) return json(401, [{ code: 401, description: "invalid client" }]);
      const token = randomKey(40);
      tokens.set(token, { tid: v.tid, key, exp: now() + TOKEN_TTL * 1000 });
      if (tokens.size > 5000) for (const [t, x] of tokens) if (x.exp < now()) tokens.delete(t);
      return json(200, { access_token: token, token_type: "Bearer", expires_in: TOKEN_TTL });
    }
    const auth = String(req.headers.authorization || "").replace(/^Bearer\s+/i, "").trim();
    const tok = tokens.get(auth);
    if (!tok || tok.key !== key || tok.exp < now()) return json(401, { reason: "Access token has been expired. You should request a new one" });
    const parts = rest.split("/").filter(Boolean);
    if (parts[0] === "restaurants" && parts[1] === "availability" && req.method === "GET") {
      const venue = (await tenant(v.tid).collection("meta").doc("venueProfile").get()).data() || {};
      return json(200, { places: [{ id: key, enabled: venue.deliveryEnabled === true }] });
    }
    if (parts[0] === "restaurants" && req.method === "GET") {
      const venue = (await tenant(v.tid).collection("meta").doc("venueProfile").get()).data() || {};
      return json(200, { places: [{ id: key, title: String(v.t.name || "Заведение"), address: String(venue.address || "").slice(0, 300) }] });
    }
    if (parts[0] === "menu" && parts[2] === "composition" && req.method === "GET") {
      const { categories, sellable, vat } = await menuOf(v.tid);
      const menu = yandexComposition(categories, sellable, { pct: cleanPct(v.c.markupPct), vat });
      return json(200, { ...menu, lastChange: await menuChangedAt(v, menu) }, "application/vnd.eats.menu.composition.v2+json");
    }
    if (parts[0] === "menu" && parts[2] === "promos" && req.method === "GET") return json(200, { promoItems: [] });
    if (parts[0] === "menu" && parts[2] === "availability" && req.method === "GET") {
      // Вне часов подачи («Завтраки» вечером) — как в стоп-листе. Уже принятый
      // агрегатором и оплаченный заказ из-за часов не отклоняем.
      const { sellable, catMap } = await menuOf(v.tid);
      const local = localNow(new Date(now()), v.t.timezone);
      return json(200, { items: sellable.filter((m) => m.available === false || !servedAt(serveOf(m.categoryId, catMap), local)).map((m) => ({ itemId: m.id, stock: 0 })), modifiers: [] }, "application/vnd.eats.menu.availability.v2+json");
    }
    if (parts[0] === "order" && parts.length === 1 && req.method === "POST") {
      const body = parse(await readBody(req, 262144));
      const pay = body.paymentInfo || {};
      const di = body.deliveryInfo || {};
      try {
        const r = await createOrder(v, "yandex_eda", {
          extId: body.eatsId || body.orderId || body.id, items: body.items, comment: body.comment,
          total: pay.itemsCost ?? pay.total, pickupAt: Date.parse(di.courierArrivementDate || di.clientArrivementDate || di.deliveryDate || "") || null,
          hints: yandexHints(body), extra: { aggregatorKind: ["yandex", "marketplace", "pickup"].includes(body.discriminator) ? body.discriminator : "yandex" },
        });
        return json(200, { result: "OK", orderId: r.orderId });
      } catch (e) {
        return json(e.status || 500, [{ code: e.status || 500, description: e.status ? e.message : "internal error" }]);
      }
    }
    if (parts[0] === "order" && parts[1]) {
      const s = await sessionOf(v.tid, parts[1]);
      if (!s) return json(404, [{ code: 404, description: "order not found" }]);
      const d = s.data();
      if (parts[2] === "status" && req.method === "GET") {
        // Везёт само заведение или забирает гость — «выдан» у Яндекса это «доставлен».
        const st = d.deliveryStatus === "done" && ["marketplace", "pickup"].includes(d.aggregatorKind) ? "DELIVERED" : YANDEX_STATUS[d.deliveryStatus] || "NEW";
        return json(200, { status: st, comment: d.deliveryStatus === "cancelled" ? String(d.cancelReason || "") : "",
          updatedAt: new Date(d.deliveryStatusAt && d.deliveryStatusAt.toMillis ? d.deliveryStatusAt.toMillis() : now()).toISOString() });
      }
      // Яндекс сам сообщает: отменён, забрал курьер, доставлен.
      if (parts[2] === "status" && req.method === "PUT") {
        const body = parse(await readBody(req, 65536));
        if (body.status === "CANCELLED") {
          const paid = list(body.attributes).includes("paid") ? "Яндекс Еда обещает оплатить заказ" : "";
          await cancel(v, s, "yandex", [body.comment, paid].filter(Boolean).join(". "));
        }
        return done();
      }
      if (parts[2] === "courier" && ["PUT", "POST"].includes(req.method)) return done(); // где курьер, касса не показывает
      if (!parts[2] && req.method === "GET") {
        const at = d.pickupAt && d.pickupAt.toMillis ? new Date(d.pickupAt.toMillis()).toISOString() : new Date(now()).toISOString();
        return json(200, { discriminator: d.aggregatorKind || "yandex", platform: "YE", eatsId: d.aggregatorOrderId, restaurantId: key, comment: d.deliveryComment || "",
          items: list(d.pricedLines).map((i) => ({ id: i.id, name: i.name, quantity: i.qty, price: i.price, modifications: [], promos: [] })), promos: [],
          paymentInfo: { itemsCost: Number(d.appTotal) || 0, paymentType: "CARD" }, deliveryInfo: { courierArrivementDate: at },
          status: YANDEX_STATUS[d.deliveryStatus] || "NEW" }, "application/vnd.eats.order.v2+json");
      }
      if (!parts[2] && req.method === "DELETE") {
        const body = parse(await readBody(req, 65536));
        await cancel(v, s, "yandex", body.comment || body.reason || "");
        return json(200, { result: "OK" });
      }
      if (!parts[2] && req.method === "PUT") {
        const body = parse(await readBody(req, 262144));
        if (Array.isArray(body.items)) await changed(v, s, body.items);
        return json(200, { result: "OK" });
      }
    }
    return json(404, [{ code: 404, description: "not found" }]);
  }

  // ------------------------------------------------ Купер

  async function kuper(req, res, key, rest) {
    const json = (code, body) => { res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }); res.end(JSON.stringify(body)); };
    const v = await venueByKey("kuper", key);
    if (!v) return json(404, { error: "not found" });
    // Купер присылает постоянный токен заголовком client-token или паролем Basic.
    const given = String(req.headers["client-token"] || req.headers.authorization || req.headers["x-api-key"] || "").trim();
    const auth = /^Basic\s/i.test(given) ? Buffer.from(given.replace(/^Basic\s+/i, ""), "base64").toString("utf8").replace(/^[^:]*:/, "") : given.replace(/^Bearer\s+/i, "").trim();
    if (!auth || !safeEq(sha(auth), v.c.secretHash || "")) return json(401, { error: "unauthorized" });
    const parts = rest.split("/").filter(Boolean);
    if (req.method === "GET" && parts[0] === "menu") {
      const { categories, sellable, vat } = await menuOf(v.tid);
      return json(200, yandexComposition(categories, sellable, { pct: cleanPct(v.c.markupPct), vat }));
    }
    if (req.method === "GET" && parts[0] === "orders" && parts[1]) {
      const ext = await db().collection("tenants").doc(v.tid).collection("aggregatorOrders")
        .doc(`kuper_${crypto.createHash("sha1").update(parts[1]).digest("hex").slice(0, 24)}`).get();
      const s = ext.exists ? await sessionOf(v.tid, ext.data().sessionId) : null;
      if (!s) return json(404, { error: "order not found" });
      return json(200, { id: parts[1], status: s.data().deliveryStatus || "new" });
    }
    if (req.method === "POST") {
      const b = parse(await readBody(req, 262144));
      // Событие бывает и строкой, и объектом { type, payload }.
      const ev = b.event && typeof b.event === "object" ? b.event : {};
      const o = [ev.payload, ev.order, b.order, b.data, b.payload].find((x) => x && typeof x === "object") || b;
      const event = String(ev.type || ev.name || (typeof b.event === "string" ? b.event : "") || b.event_type || b.type || o.status || "").toLowerCase();
      const ext = o.id ?? o.order_id ?? o.orderId ?? o.number ?? o.uuid;
      if (/cancel/.test(event)) {
        const extRef = await db().collection("tenants").doc(v.tid).collection("aggregatorOrders")
          .doc(`kuper_${crypto.createHash("sha1").update(String(ext || "")).digest("hex").slice(0, 24)}`).get();
        const s = extRef.exists ? await sessionOf(v.tid, extRef.data().sessionId) : null;
        if (s) await cancel(v, s, "kuper", o.cancel_reason || o.reason || "");
        return json(200, { ok: true });
      }
      const items = o.items || o.products || o.positions;
      const known = await db().collection("tenants").doc(v.tid).collection("aggregatorOrders")
        .doc(`kuper_${crypto.createHash("sha1").update(String(ext || "")).digest("hex").slice(0, 24)}`).get();
      if (known.exists) {
        // Тот же заказ ещё раз: сменился состав — скажем кассиру.
        const s = await sessionOf(v.tid, known.data().sessionId);
        if (s && /chang|updat|edit|replac/.test(event) && Array.isArray(items)) await changed(v, s, items);
        return json(200, { ok: true, orderId: known.data().sessionId, number: s ? s.data().orderNo : 0 });
      }
      // Уведомление о ходе чужого для кассы заказа — не новый заказ.
      if (/deliver|complet|finish|ship|return|courier|status/.test(event) && !/creat|new/.test(event)) return json(200, { ok: true });
      try {
        const r = await createOrder(v, "kuper", {
          extId: ext, items, comment: o.comment || o.customer_comment || "",
          total: o.total && typeof o.total === "object" ? o.total.totalPrice ?? o.total.total_price ?? o.total.total ?? 0 : o.total ?? o.total_price ?? o.totalPrice ?? o.items_total ?? 0,
        });
        return json(200, { ok: true, orderId: r.orderId, number: r.orderNo });
      } catch (e) {
        return json(e.status || 500, { error: e.status ? e.message : "internal error" });
      }
    }
    return json(404, { error: "not found" });
  }

  /** /agg/<yandex|kuper>/<ключ>/… */
  async function serve(req, res, sub) {
    const [kind, key, ...rest] = String(sub || "").split("/");
    if (kind === "yandex") return yandex(req, res, key || "", rest.join("/"));
    if (kind === "kuper") return kuper(req, res, key || "", rest.join("/"));
    res.writeHead(404, { "Content-Type": "application/json; charset=utf-8" });
    return res.end('{"error":"not found"}');
  }

  return { handleLink, serve, createOrder, _tokens: tokens };
}

module.exports = { createAggregators, yandexComposition, linesOf, priceOrder, marked, YANDEX_STATUS };
