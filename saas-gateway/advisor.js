"use strict";
// «Что сделать сегодня» — советы в кабинете (Кабинет · «Обзор») с кнопкой
// «Сделать». Без ИИ и без трат токенов: каждый совет — из цифр заведения,
// которые сервер и так считает для других разделов:
//
//   • фудкост выше порога → «Поднять цену до X ₽» (одним нажатием, с отменой);
//   • продукты заканчиваются → заявка на закупку в бот заведения или копией;
//   • позиции не продаются 30 дней → в стоп-лист (с отменой);
//   • подозрительные действия на кассе, залежавшиеся партии, старые долги
//     гостей, плохие оценки, блюда без себестоимости → кнопка ведёт в раздел.
//
// Что сделано — в advisorState/{точка}.done (кто, когда, что было — чтобы
// вернуть). Скрытый совет не показывается 7 дней. Коллекция advisorState
// закрыта правилами — пишет только сервер. Персональных данных нет.

const { perPortion } = require("./foodcost");
const fifo = require("./stock-fifo");

const DAY = 86400000;
const HIDE_DAYS = 7;
const UNDO_DAYS = 7;
const CACHE_MS = 10 * 60 * 1000;
const MAX_CARDS = 8;
const MAX_PRICE_CARDS = 3;
const MAX_STOP = 20;
const SALES_DAYS = 60;
const QUIET_DAYS = 30;

const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : t instanceof Date ? t.getTime() : num(t));
const rub = (n) => `${Math.round(num(n)).toLocaleString("ru-RU")} ₽`;
const pct = (x) => `${String(Math.round(num(x) * 10) / 10).replace(".", ",")}%`;
const q = (s) => `«${String(s || "").trim().slice(0, 60) || "Без названия"}»`;
function plural(n, one, few, many) {
  const a = Math.abs(n) % 100;
  const b = a % 10;
  if (a > 10 && a < 20) return many;
  if (b > 1 && b < 5) return few;
  if (b === 1) return one;
  return many;
}

/** Новая цена: фудкост станет на 3 п. п. ниже порога, цена — вверх до 10 ₽. */
function suggestPrice(cost, price, threshold) {
  const target = Math.max(10, threshold - 3) / 100;
  const raw = cost / target;
  const step = raw >= 2000 ? 50 : 10;
  const to = Math.ceil(raw / step) * step;
  return to > price ? to : null;
}

/** Когда каждая позиция продавалась последний раз (по закрытым чекам). */
function lastSales(sessions) {
  const last = {};
  let checks = 0;
  let oldest = Infinity;
  for (const s of sessions) {
    if (!s || s.status !== "closed" || s.refunded === true || s.closedWithoutPayment === true || s.training === true) continue;
    const at = ms(s.closedAt);
    if (!at) continue;
    checks++;
    if (at < oldest) oldest = at;
    for (const it of Array.isArray(s.orderItems) ? s.orderItems : []) {
      const id = String((it && it.menuItemId) || "");
      if (!id || !(num(it.qty) > 0)) continue;
      if (!(last[id] >= at)) last[id] = at;
    }
  }
  return { last, checks, oldest: oldest === Infinity ? null : oldest };
}

/**
 * Позиции, которые не продаются QUIET_DAYS дней: перестали продаваться
 * (была продажа раньше) или не продавались ни разу, хотя позиции больше
 * QUIET_DAYS дней (createdAt — время создания документа) и заведение
 * работает (≥ 30 чеков за эти дни). Новые блюда не трогаем.
 */
function quietItems(menu, sales, now) {
  const edge = now - QUIET_DAYS * DAY;
  const recentChecks = sales.recentChecks || 0;
  // Блюдо — вариант в комбо: само по себе в чеке не видно, а продаётся; убрать
  // его в стоп-лист — сломать комбо.
  const inCombo = new Set(Object.values(menu).flatMap((m) => (m && Array.isArray(m.modifierGroups) ? m.modifierGroups : [])
    .flatMap((g) => (g && Array.isArray(g.options) ? g.options : []).map((o) => o && o.menuItemId).filter(Boolean))));
  const out = [];
  for (const [id, m] of Object.entries(menu)) {
    if (!m || inCombo.has(id) || id.startsWith("zalpos_") || m.available === false || m.archived === true || !(num(m.price) > 0)) continue;
    const last = sales.last[id];
    if (last) {
      if (last < edge) out.push({ id, name: String(m.name || ""), lastAt: last });
      continue;
    }
    const born = num(m.createdAt);
    if (born && born < edge && recentChecks >= 30) out.push({ id, name: String(m.name || ""), lastAt: null });
  }
  return out.sort((a, b) => (a.lastAt || 0) - (b.lastAt || 0) || a.name.localeCompare(b.name, "ru"));
}

const KIND_SHORT = {
  nopay: ["закрытие без оплаты", "закрытия без оплаты", "закрытий без оплаты"],
  refund: ["возврат", "возврата", "возвратов"],
  void: ["отмена позиции", "отмены позиций", "отмен позиций"],
  discount: ["скидка вручную", "скидки вручную", "скидок вручную"],
  shortage: ["недостача", "недостачи", "недостач"],
  reopen: ["повторное открытие чека", "повторных открытия чеков", "повторных открытий чеков"],
  timer: ["уменьшение времени", "уменьшения времени", "уменьшений времени"],
  payout: ["выплата без комментария", "выплаты без комментария", "выплат без комментария"],
  pin: ["подбор PIN-кода", "подбора PIN-кода", "подборов PIN-кода"],
};

/**
 * Советы по фактам. facts: { foodcost: {cfg, menu, stock, costs, order},
 * sales: {last, checks, recentChecks}, fifo: {items}, fraud: {incidents},
 * wallet: {settings, debt}, reviews: {week} } — любой может отсутствовать
 * (источник недоступен — его советов просто нет).
 */
function buildCards(facts, { now = Date.now(), hidden = {} } = {}) {
  const cards = [];
  const fc = facts.foodcost;

  // Подозрительные действия — первыми: это деньги, которые уходят сейчас.
  const inc = ((facts.fraud && facts.fraud.incidents) || []).filter((i) => num(i.weight) >= 3);
  if (inc.length) {
    const by = {};
    for (const i of inc) by[i.kind] = (by[i.kind] || 0) + 1;
    const parts = Object.entries(by).sort((a, b) => b[1] - a[1]).slice(0, 3)
      .map(([k, n]) => `${n} ${KIND_SHORT[k] ? plural(n, ...KIND_SHORT[k]) : "события"}`);
    const sum = inc.reduce((s, i) => s + num(i.amount), 0);
    cards.push({
      key: "fraud", tone: "warn",
      title: `Проверьте ${inc.length} ${plural(inc.length, "подозрительное действие", "подозрительных действия", "подозрительных действий")} за неделю`,
      text: `${parts.join(", ")}${sum > 0 ? ` — на ${rub(sum)}` : ""}. Кто и когда — в «Команде», там же запись камер.`,
      action: { type: "nav", tab: "team", anchor: "f-af-box", label: "Открыть" },
    });
  }

  if (fc) {
    const over = fc.costs.filter((d) => d.pct >= fc.cfg.threshold);
    for (const d of over.slice(0, MAX_PRICE_CARDS)) {
      const to = suggestPrice(d.cost, d.price, fc.cfg.threshold);
      if (!to) continue;
      const newPct = Math.round((d.cost / to) * 1000) / 10;
      if (to > d.price * 1.5) {
        cards.push({
          key: `check:${d.id}`, tone: "warn",
          title: `Фудкост ${q(d.name)} ${pct(d.pct)} — проверьте техкарту`,
          text: `Себестоимость порции ${rub(d.cost)} при цене ${rub(d.price)}. Чтобы фудкост был ${pct(newPct)}, цену пришлось бы поднять до ${rub(to)} — скорее всего, в техкарте или в цене закупки ошибка.`,
          action: { type: "nav", tab: "stock", anchor: "f-fc-sec", label: "Открыть фудкост" },
        });
        continue;
      }
      cards.push({
        key: `price:${d.id}:${d.price}`, tone: "money",
        title: `Поднять цену ${q(d.name)} до ${rub(to)}`,
        text: `Фудкост ${pct(d.pct)} — выше вашего порога ${pct(fc.cfg.threshold)}. Себестоимость порции ${rub(d.cost)}, сейчас цена ${rub(d.price)}. С новой ценой фудкост будет ${pct(newPct)}.`,
        action: { type: "price", itemId: d.id, from: d.price, to, label: `Поставить ${rub(to)}` },
      });
    }

    const urgent = fc.order.filter((x) => (x.dishes || []).length || x.why === "ниже минимума" || (x.daysLeft != null && x.daysLeft <= 1));
    if (urgent.length) {
      const names = urgent.slice(0, 4).map((x) => `${x.name} (${x.why})`).join(", ");
      const total = fc.order.reduce((s, x) => s + (x.cost || 0), 0);
      cards.push({
        key: `order:${urgent.map((x) => x.id).sort().join(",")}`.slice(0, 300), tone: "warn",
        title: `Закупить: ${urgent.length} ${plural(urgent.length, "продукт заканчивается", "продукта заканчиваются", "продуктов заканчиваются")}`,
        text: `${names}${urgent.length > 4 ? ` и ещё ${urgent.length - 4}` : ""}. ${fc.order.length === 1 ? "Заявка" : `Заявка на все ${fc.order.length} ${plural(fc.order.length, "позицию", "позиции", "позиций")}`} с запасом на ${fc.cfg.coverDays} дн.${total > 0 ? ` — примерно ${rub(total)}` : ""}.`,
        action: { type: "order", label: "Отправить заявку в бот" },
      });
    }

    const withRecipe = Object.values(fc.menu).filter((m) => m && m.archived !== true && num(m.price) > 0 && perPortion(m, fc.stock).length).length;
    const uncosted = withRecipe - fc.costs.length;
    if (uncosted > 0) {
      cards.push({
        key: `uncosted:${uncosted}`, tone: "info",
        title: `У ${uncosted} ${plural(uncosted, "блюда", "блюд", "блюд")} нет себестоимости`,
        text: "В техкартах есть продукты без цены закупки — фудкост и прибыль по ним не считаются. Проведите приход с ценой или впишите цену в карточке продукта.",
        action: { type: "nav", tab: "stock", anchor: "f-fc-sec", label: "Открыть склад" },
      });
    }
  }

  if (fc && facts.sales) {
    const quiet = quietItems(fc.menu, facts.sales, now);
    if (quiet.length) {
      const ids = quiet.slice(0, MAX_STOP).map((x) => x.id);
      cards.push({
        key: `stop:${ids.slice().sort().join(",")}`.slice(0, 300), tone: "info",
        title: `${quiet.length} ${plural(quiet.length, "позиция не продаётся", "позиции не продаются", "позиций не продаются")} ${QUIET_DAYS} дней`,
        text: quiet.length === 1
          ? "Уберите её в стоп-лист — меню станет короче, гости её не увидят. Вернуть можно на кассе одним нажатием."
          : "Уберите их в стоп-лист — меню станет короче, гости их не увидят. Вернуть можно на кассе одним нажатием.",
        items: quiet.slice(0, MAX_STOP).map((x) => x.name),
        more: Math.max(0, quiet.length - MAX_STOP),
        action: { type: "stop", ids, label: "В стоп-лист" },
      });
    }
  }

  // Срок годности: партии, у которых срок кончается в 48 часов, — первым делом.
  const expiring = fifo.expiringBatches(facts.fifo || { items: [] });
  if (expiring.length) {
    const value = expiring.reduce((s, x) => s + num(x.value), 0);
    const names = [...new Set(expiring.map((x) => x.name))];
    cards.push({
      key: `expiry:${expiring.map((x) => x.moveId).join(",").slice(0, 200)}`, tone: "warn",
      title: `Срок годности кончается: ${names.length} ${plural(names.length, "продукт", "продукта", "продуктов")}${value > 0 ? ` на ${rub(value)}` : ""}`,
      text: `${names.slice(0, 4).join(", ")}${names.length > 4 ? ` и ещё ${names.length - 4}` : ""} — годны не больше 48 часов. Пустите в работу первыми или в блюдо дня; что испортилось — спишите на кассе.`,
      action: { type: "nav", tab: "stock", anchor: "f-fifo-sec", label: "Партии склада" },
    });
  }
  const stale = ((facts.fifo && facts.fifo.items) || []).filter((x) => x.oldestDays != null && x.oldestDays >= 30 && x.qty > 0);
  if (stale.length) {
    const value = stale.reduce((s, x) => s + x.batches.filter((b) => b.days != null && b.days >= 30).reduce((a, b) => a + num(b.value), 0), 0);
    cards.push({
      key: `stale:${stale.length}`, tone: "info",
      title: `Залежалось на складе: ${stale.length} ${plural(stale.length, "позиция", "позиции", "позиций")}${value > 0 ? ` на ${rub(value)}` : ""}`,
      text: `Партии лежат дольше 30 дней: ${stale.slice(0, 4).map((x) => x.name).join(", ")}${stale.length > 4 ? ` и ещё ${stale.length - 4}` : ""}. Пустите в блюдо дня или проверьте срок годности.`,
      action: { type: "nav", tab: "stock", anchor: "f-fifo-sec", label: "Партии склада" },
    });
  }

  const debt = facts.wallet && facts.wallet.debt;
  if (debt && debt.overdue > 0) {
    const days = num(facts.wallet.settings && facts.wallet.settings.remindDays) || 14;
    cards.push({
      key: `debts:${debt.overdue}`, tone: "money",
      title: `Долги гостей дольше ${days} дней: ${rub(debt.overdueSum)}`,
      text: `${debt.overdue} ${plural(debt.overdue, "гость не вернул", "гостя не вернули", "гостей не вернули")} долг. Кто именно — на кассе: Админ → «Депозиты и долги».`,
      action: { type: "nav", tab: "guests", anchor: "f-wallet-h", label: "Открыть" },
    });
  }

  const week = facts.reviews && facts.reviews.week;
  if (week && week.low > 0) {
    cards.push({
      key: `reviews:${week.low}`, tone: "warn",
      title: `Плохие оценки за неделю: ${week.low}`,
      text: `Средняя за неделю ${week.avg == null ? "—" : String(week.avg).replace(".", ",")} из 5. Посмотрите, за каким столом и у какого официанта, — и поговорите с командой.`,
      action: { type: "nav", tab: "guests", anchor: "f-reviews-h", label: "Открыть отзывы" },
    });
  }

  return cards.filter((c) => !(num(hidden[c.key]) > now)).slice(0, MAX_CARDS);
}

function createAdvisor(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole,
    foodcost, antifraud, wallet, reviews, ownerAlert = async () => false, now = () => Date.now(),
  } = deps;
  const Timestamp = admin.firestore.Timestamp;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const stateRef = (tid) => db().collection("advisorState").doc(tid);
  const cache = new Map();

  const safe = async (name, fn) => {
    try {
      return await fn();
    } catch (e) {
      console.error(`advisor ${name}:`, e.message || e);
      return null;
    }
  };

  async function salesOf(tid, t) {
    const snap = await tenant(tid).collection("sessions").where("closedAt", ">=", Timestamp.fromMillis(t - SALES_DAYS * DAY)).get();
    const list = snap.docs.map((d) => d.data() || {});
    const s = lastSales(list);
    s.recentChecks = lastSales(list.filter((x) => ms(x.closedAt) >= t - QUIET_DAYS * DAY)).checks;
    return s;
  }

  async function menuBorn(tid) {
    const snap = await tenant(tid).collection("menuItems").get();
    const out = {};
    for (const d of snap.docs) out[d.id] = ms(d.createTime) || 0;
    return out;
  }

  async function fifoOf(tid, stock, t) {
    const snap = await tenant(tid).collection("inventoryMovements").where("createdAt", ">=", Timestamp.fromMillis(t - 90 * DAY)).get();
    return fifo.fifoReport(stock, snap.docs.map((d) => ({ ...(d.data() || {}), id: d.id })), { now: t, from: t - 30 * DAY, to: t, staleDays: 30 });
  }

  async function facts(tid) {
    const t = now();
    const fc = await safe("foodcost", () => foodcost.snapshot(tid));
    if (fc) {
      const born = (await safe("menu", () => menuBorn(tid))) || {};
      for (const [id, m] of Object.entries(fc.menu)) if (born[id]) m.createdAt = born[id];
    }
    const [sales, fifoRep, fraud, w, rv] = await Promise.all([
      safe("sales", () => salesOf(tid, t)),
      fc ? safe("fifo", () => fifoOf(tid, fc.stock, t)) : null,
      antifraud ? safe("antifraud", () => antifraud.report(tid, 7)) : null,
      wallet ? safe("wallet", () => wallet.summary(tid, t)) : null,
      reviews ? safe("reviews", () => reviews.summary(tid)) : null,
    ]);
    return { foodcost: fc, sales, fifo: fifoRep, fraud, wallet: w, reviews: rv };
  }

  async function stateOf(tid) {
    const st = (await stateRef(tid).get()).data() || {};
    return { hidden: st.hidden && typeof st.hidden === "object" ? st.hidden : {}, done: Array.isArray(st.done) ? st.done : [] };
  }

  async function cardsOf(tid, { fresh = false } = {}) {
    const t = now();
    const c = cache.get(tid);
    let f = c && !fresh && t - c.at < CACHE_MS ? c.facts : null;
    if (!f) {
      f = await facts(tid);
      cache.set(tid, { at: t, facts: f });
      if (cache.size > 500) cache.delete(cache.keys().next().value);
    }
    const st = await stateOf(tid);
    return { cards: buildCards(f, { now: t, hidden: st.hidden }), st, facts: f, at: (cache.get(tid) || {}).at || t };
  }

  const doneOut = (d) => ({
    id: d.id, at: d.at, title: d.title, kind: d.kind,
    canUndo: !d.undone && !!d.undo && now() - num(d.at) < UNDO_DAYS * DAY,
    undone: !!d.undone,
  });

  /** advisorState целиком: скрытые (только непросроченные) и журнал сделанного. */
  async function saveState(tid, st) {
    const t = now();
    const hidden = Object.fromEntries(Object.entries(st.hidden).filter(([, v]) => num(v) > t).sort((a, b) => b[1] - a[1]).slice(0, 200));
    await stateRef(tid).set({ hidden, done: st.done.slice(0, 30), at: t });
  }

  async function remember(tid, st, entry) {
    await saveState(tid, { ...st, done: [entry, ...st.done] });
  }

  async function act(tid, uid, body) {
    const key = String(body.key || "").slice(0, 400);
    const { cards, st, facts: f } = await cardsOf(tid, { fresh: true });
    const card = cards.find((c) => c.key === key);
    if (!card) throw new HttpError(409, "Совет уже неактуален — данные изменились. Обновите список.");
    const t = now();
    const id = `${t.toString(36)}${Math.random().toString(36).slice(2, 6)}`;
    const a = card.action || {};
    if (a.type === "price") {
      const ref = tenant(tid).collection("menuItems").doc(a.itemId);
      const ok = await db().runTransaction(async (tx) => {
        const snap = await tx.get(ref);
        const m = snap.exists ? snap.data() || {} : null;
        if (!m || num(m.price) !== num(a.from)) return false;
        tx.update(ref, { price: a.to });
        return true;
      });
      if (!ok) throw new HttpError(409, "Цену уже изменили на кассе — обновите советы.");
      await remember(tid, st, { id, at: t, by: uid, kind: "price", title: `Цена ${q((f.foodcost.menu[a.itemId] || {}).name)}: ${rub(a.from)} → ${rub(a.to)}`, undo: { itemId: a.itemId, from: a.from, to: a.to } });
    } else if (a.type === "stop") {
      const want = Array.isArray(body.ids) ? body.ids.map(String) : a.ids;
      const ids = a.ids.filter((x) => want.includes(x));
      if (!ids.length) throw new HttpError(400, "Не выбрано ни одной позиции");
      const batch = db().batch();
      for (const x of ids) batch.update(tenant(tid).collection("menuItems").doc(x), { available: false });
      await batch.commit();
      const names = ids.map((x) => String((f.foodcost.menu[x] || {}).name || "")).filter(Boolean);
      await remember(tid, st, { id, at: t, by: uid, kind: "stop", title: `В стоп-лист: ${names.slice(0, 3).join(", ")}${names.length > 3 ? ` и ещё ${names.length - 3}` : ""}`, undo: { ids } });
    } else if (a.type === "order") {
      const { orderText } = require("./foodcost");
      const t2 = (await tenant(tid).get()).data() || {};
      const text = orderText(f.foodcost.order, { venue: t2.name || "Заведение", coverDays: f.foodcost.cfg.coverDays });
      const sent = text ? await ownerAlert(tid, text) : false;
      if (!sent) return { ok: false, copy: text || "", message: "Бот заведения не подключён — скопируйте заявку." };
      await remember(tid, st, { id, at: t, by: uid, kind: "order", title: `Заявка на закупку — в бот (${f.foodcost.order.length} поз.)` });
    } else {
      throw new HttpError(400, "Этот совет выполняется в разделе — откройте его.");
    }
    cache.delete(tid);
    return { ok: true };
  }

  async function undo(tid, uid, body) {
    const st = await stateOf(tid);
    const d = st.done.find((x) => x.id === String(body.id || ""));
    if (!d || !d.undo || d.undone || now() - num(d.at) >= UNDO_DAYS * DAY) throw new HttpError(409, "Это действие уже не отменить");
    if (d.kind === "price") {
      const ref = tenant(tid).collection("menuItems").doc(d.undo.itemId);
      const ok = await db().runTransaction(async (tx) => {
        const snap = await tx.get(ref);
        const m = snap.exists ? snap.data() || {} : null;
        if (!m || num(m.price) !== num(d.undo.to)) return false;
        tx.update(ref, { price: d.undo.from });
        return true;
      });
      if (!ok) throw new HttpError(409, "Цену с тех пор меняли — верните её на кассе вручную.");
    } else if (d.kind === "stop") {
      const refs = d.undo.ids.map((x) => tenant(tid).collection("menuItems").doc(x));
      const snaps = await Promise.all(refs.map((r) => r.get()));
      const batch = db().batch();
      let n = 0;
      snaps.forEach((s, k) => { if (s.exists && (s.data() || {}).available === false) { batch.update(refs[k], { available: true }); n++; } });
      if (n) await batch.commit();
    }
    const done = st.done.map((x) => (x.id === d.id ? { ...x, undone: true, undoneAt: now(), undoneBy: uid } : x));
    await saveState(tid, { ...st, done });
    cache.delete(tid);
    return { ok: true };
  }

  async function hide(tid, body) {
    const key = String(body.key || "").slice(0, 400);
    if (!key) throw new HttpError(400, "Нет совета");
    const st = await stateOf(tid);
    await saveState(tid, { ...st, hidden: { ...st.hidden, [key]: now() + HIDE_DAYS * DAY } });
    return { ok: true };
  }

  /** POST /advisor {tenantId, action: list|do|undo|hide, key?, ids?, id?, fresh?} */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    const action = String(body.action || "list");
    if (action === "list") {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager"]);
      const canAct = await requireTenantRole(tid, decoded.uid, ["owner", "admin"]).then(() => true, () => false);
      const { cards, st, at } = await cardsOf(tid, { fresh: body.fresh === true });
      sendJson(res, 200, { cards, done: st.done.slice(0, 5).map(doneOut), at, canAct });
      return;
    }
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    let out;
    if (action === "do") out = await act(tid, decoded.uid, body);
    else if (action === "undo") out = await undo(tid, decoded.uid, body);
    else if (action === "hide") out = await hide(tid, body);
    else throw new HttpError(400, "Неизвестное действие");
    sendJson(res, 200, out);
  }

  return { handle, cardsOf, facts };
}

module.exports = { createAdvisor, buildCards, suggestPrice, lastSales, quietItems, HIDE_DAYS };
