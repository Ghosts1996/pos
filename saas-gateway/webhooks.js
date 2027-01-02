"use strict";
// Вебхуки заведения: события ZalPOS уходят POST-запросом на адрес владельца —
// его CRM, сайт, 1С или сервис-связку (Albato, n8n, ApiX-Drive и т. п.).
//
// Владелец в кабинете (Настройки → «Вебхуки») добавляет адрес и выбирает
// события; секрет подписи показывается один раз. Сервер сам следит за
// данными точки и отправляет события по одному и по порядку, при сбое
// повторяет (1 мин, 5 мин, 30 мин, дальше раз в час). 20 неудачных отправок
// подряд — вебхук выключается, владельцу сигнал в бот заведения; недошедшее
// ждёт в очереди и уйдёт, когда его включат.
//
// Как и в открытом API, персональных данных гостей и сотрудников в событиях
// нет: ни имён, ни телефонов, ни адресов доставки, ни комментариев.
//
// Подпись: X-ZalPOS-Signature: t=<unix>,v1=<hex HMAC-SHA256(секрет, "<t>.<тело>")>.
// Адрес — только внешний (https; внутренние сети, localhost и адреса самого
// сервера запрещены, проверка — при каждой отправке, соединение — на
// проверенный IP).

const crypto = require("crypto");
const { privateIp, resolvePublic, safeRequest } = require("./net-guard");
const { createOutbox, verdictOf } = require("./outbox");
const { checkOut, shiftOut } = require("./open-api");
const { reviewOut } = require("./reviews");

const MAX_HOOKS = 5;
const RECENT = 20;
const MAX_FAILS = 20;
const TIMEOUT_MS = 10000;
const RETRY_MS = [60e3, 5 * 60e3, 30 * 60e3, 2 * 3600e3, 6 * 3600e3];
// Касса работает без связи до 14 дней — столько ждём и её чеки.
const LOOKBACK_MS = 15 * 86400e3;
// После перезапуска или включения вебхука снова — не больше полутора суток
// назад: старше приёмник заберёт запросом к открытому API.
const CATCH_UP_MS = 36 * 3600e3;
const CLOCK_SKEW_MS = 10 * 60e3;
const KEEP_SENT = 600;
const WARN_FAILS = 5; // столько неудач подряд (полтора-два часа) — владельцу первое сообщение
const SECRET_RE = /^whsec_[A-Za-z0-9]{32}$/;
const ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";

const EVENTS = {
  "order.closed": "Чек закрыт (оплата)",
  "order.refunded": "Возврат по чеку",
  "shift.closed": "Смена кассы закрыта (Z-отчёт)",
  "reservation.created": "Новая бронь",
  "reservation.updated": "Бронь изменилась (подтверждена, гости пришли, отмена)",
  "delivery.status": "Статус доставки",
  "stoplist.changed": "Стоп-лист: блюдо снято или вернулось",
  "stock.low": "Склад: остаток ниже минимума",
  "review.created": "Отзыв гостя (оценка и текст, без имени)",
};

const round2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const round3 = (n) => Math.round((Number(n) || 0) * 1000) / 1000;
const toMs = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : v instanceof Date ? v.getTime() : 0);
const iso = (v) => { const ms = toMs(v); return ms ? new Date(ms).toISOString() : null; };

function randomToken(n) {
  const limit = 256 - (256 % ALPHABET.length);
  let out = "";
  while (out.length < n) {
    for (const b of crypto.randomBytes(n * 2)) if (b < limit && out.length < n) out += ALPHABET[b % ALPHABET.length];
  }
  return out;
}

/** Номер события из того, о чём оно: после сбоя сервер соберёт тот же номер, и получатель не примет событие дважды. */
function stableId(...parts) {
  const h = crypto.createHash("sha512").update(parts.join("|")).digest();
  return `evt_${[...h.subarray(0, 24)].map((b) => ALPHABET[b % ALPHABET.length]).join("")}`;
}

/** Подпись тела: t=<unix>,v1=<hex>. Получатель сверяет и отбрасывает старые (повтор). */
function sign(secret, body, t = Math.floor(Date.now() / 1000)) {
  const v1 = crypto.createHmac("sha256", secret).update(`${t}.${body}`).digest("hex");
  return `t=${t},v1=${v1}`;
}

/** Адрес вебхука: https, без логина в адресе, не длиннее 500. → URL или ошибка-строка. */
function checkUrl(raw, { allowHttp = false } = {}) {
  let u;
  try { u = new URL(String(raw || "").trim()); } catch (_) { return "Адрес не похож на ссылку — начните с https://"; }
  if (String(raw).length > 500) return "Слишком длинный адрес";
  if (u.protocol !== "https:" && !(allowHttp && u.protocol === "http:")) return "Нужен адрес с https:// — так данные идут зашифрованными";
  if (u.username || u.password) return "Логин и пароль в адресе не поддерживаются — используйте секрет подписи";
  if (!u.hostname || /^(localhost|.*\.local|.*\.internal|.*\.localhost)$/i.test(u.hostname)) return "Нужен внешний адрес, а не внутренний";
  return u;
}

/** Один POST: ответ нужен только кодом. Не вышло — { status: 0, error }. */
async function post(url, body, headers, { allowPrivate = false, timeoutMs = TIMEOUT_MS } = {}) {
  const started = Date.now();
  try {
    const r = await safeRequest(url, {
      method: "POST", body, allowPrivate, timeoutMs, maxBody: 65536, cut: true,
      headers: { "Content-Type": "application/json; charset=utf-8", "User-Agent": "ZalPOS-Webhooks/1", ...headers },
    });
    return { status: r.status, ms: r.ms };
  } catch (e) {
    return { status: 0, error: e.message || String(e), ms: Date.now() - started };
  }
}

// ---------------------------------------------------------------- события без ПДн

function reservationOut(id, d) {
  return {
    id, status: d.status || null, startAt: iso(d.startTime), durationMinutes: Number(d.durationMinutes) || null,
    guests: Number(d.guestsCount) || null, tableId: d.tableId || null, table: d.tableName ? String(d.tableName) : null,
    source: d.source ? String(d.source) : null, guestConfirmed: d.guestConfirmed === true, createdAt: iso(d.createdAt),
  };
}

function deliveryOut(id, d) {
  const items = Array.isArray(d.orderItems) ? d.orderItems : [];
  return {
    id, status: d.deliveryStatus || null, courierStage: d.courierStage || null, courierNo: Number(d.courierNo) || null,
    total: round2(items.reduce((s, i) => s + (Number(i.price) || 0) * (Number(i.qty) || 0), 0)),
    paidOnline: d.paidOnline === true || d.guestPayStatus === "paid", createdAt: iso(d.startTime),
    source: d.channel ? `app:${d.channel}` : d.source || "pos",
  };
}

const stockOut = (id, d) => ({ id, name: String(d.name || ""), unit: d.unit || null, quantity: round3(d.quantity), minQuantity: round3(d.minQuantity) });
const lowStock = (d) => d.active !== false && Number(d.minQuantity) > 0 && Number(d.quantity) < Number(d.minQuantity);

// ---------------------------------------------------------------- модуль

function createWebhooks(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, secretKey, encrypt, decrypt,
    writeAuditLog = async () => {}, ownerAlert = async () => false, now = () => Date.now(),
    allowHttp = process.env.WEBHOOKS_ALLOW_HTTP === "1", allowPrivate = process.env.WEBHOOKS_ALLOW_PRIVATE === "1",
    retryMs = process.env.WEBHOOKS_RETRY_MS ? process.env.WEBHOOKS_RETRY_MS.split(",").map(Number) : RETRY_MS,
    timeoutMs = TIMEOUT_MS,
    // Коннекторы (connectors.js): получают те же события и просят следить за своими точками.
    onEvent = null, extraTenants = () => [],
  } = deps;
  const Timestamp = admin.firestore.Timestamp;
  const col = () => db().collection("webhooks");
  const stateCol = () => db().collection("webhookState");

  const hooks = new Map(); // id → doc
  const watchers = new Map(); // tenantId → [unsub]
  const outbox = createOutbox({ db, admin, name: "webhookQueue", retryMs, now, send: async ({ to, event, attempt }) => {
    if (!hooks.has(to)) return "drop";
    const r = await deliver({ id: to }, event, attempt);
    return r ? verdictOf(r.status) : "hold";
  } });

  const hooksOf = (tid) => [...hooks.values()].filter((h) => h.tenantId === tid && h.active !== false);

  /** Одна отправка. → запись для журнала или null: вебхук удалён, выключен. */
  async function deliver(hook, event, attempt = 0) {
    const cur = hooks.get(hook.id);
    if (!cur || cur.active === false) return null;
    let secret;
    try { secret = decrypt(secretKey(), cur.secretEnc); } catch (_) { return null; }
    const body = JSON.stringify(event);
    const r = await post(cur.url, body, {
      "X-ZalPOS-Event": event.type, "X-ZalPOS-Delivery": event.id, "X-ZalPOS-Signature": sign(secret, body),
    }, { allowPrivate, timeoutMs }).catch((e) => ({ status: 0, error: e.message || String(e), ms: 0 }));
    const ok = r.status >= 200 && r.status < 300;
    const rec = { at: now(), event: event.type, id: event.id, status: r.status || 0, ms: r.ms || 0, attempt: attempt + 1,
      ...(r.error ? { error: String(r.error).slice(0, 160) } : {}) };
    const fails = ok ? 0 : (Number(cur.fails) || 0) + 1;
    const recent = [rec, ...(cur.recent || [])].slice(0, RECENT);
    const patch = { recent, fails, lastAt: Timestamp.fromMillis(rec.at), lastStatus: rec.status };
    const host = new URL(cur.url).hostname;
    if (!ok && fails >= MAX_FAILS) {
      patch.active = false;
      patch.disabledReason = `${MAX_FAILS} неудачных отправок подряд`;
      patch.disabledAt = Timestamp.fromMillis(now());
    }
    Object.assign(cur, patch);
    await col().doc(hook.id).set(patch, { merge: true }).catch(() => {});
    if (patch.active === false) {
      await ownerAlert(cur.tenantId, `⚠️ Вебхук ${host} выключен: ${MAX_FAILS} неудачных отправок подряд (последний ответ: ${rec.status || rec.error || "нет связи"}). Проверьте адрес и включите его снова в Кабинет · «Настройки» → «Вебхуки»: недошедшие события отправим.`).catch(() => {});
      return null;
    }
    if (fails === WARN_FAILS) ownerAlert(cur.tenantId, `⚠️ Вебхук ${host} не принимает события (ответ: ${rec.status || rec.error || "нет связи"}). Ничего не потеряно: ждут в очереди и уйдут, когда адрес ответит.`).catch(() => {});
    return rec;
  }

  /** Событие — всем подписанным. saved — когда оно у всех в очереди (в базе), done — после первой попытки. */
  function queueEvent(tid, type, data, at, id) {
    const list = hooksOf(tid).filter((h) => (h.events || []).includes(type));
    const event = { id: id || `evt_${randomToken(20)}`, type, createdAt: new Date(at).toISOString(), venueId: tid, data };
    let also = null;
    if (typeof onEvent === "function") {
      try { also = onEvent(tid, event); } catch (e) { console.error("webhooks onEvent:", e.message || e); }
    }
    const sent = list.map((h) => outbox.push(h.id, tid, event));
    return { count: list.length, saved: Promise.all([...sent.map((p) => p.saved), also && also.saved]), done: Promise.all(sent) };
  }
  async function emit(tid, type, data, at = now()) {
    const q = queueEvent(tid, type, data, at);
    await q.done;
    return q.count;
  }

  // ---- слежение за данными точки (только у точек с вебхуками)

  async function cursorOf(tid) {
    const d = (await stateCol().doc(tid).get().catch(() => null))?.data?.() || {};
    const orders = Number(d.orders) || now();
    return { orders, refunds: Number(d.refunds) || orders, shifts: Number(d.shifts) || now(), wall: Number(d.wall) || now(), sent: Array.isArray(d.sent) ? d.sent.map(String) : null };
  }
  const saveCursor = (tid, patch) => stateCol().doc(tid).set(patch, { merge: true }).catch(() => {});
  /** Первый получатель событий точки: что было до него, не шлём. */
  const startFromNow = async (tid) => { if (!watchers.has(tid)) await saveCursor(tid, { orders: now(), refunds: now(), shifts: now(), wall: now() }); };

  async function watchTenant(tid) {
    if (watchers.has(tid)) return;
    const unsubs = [];
    unsubs.wait = 1; // сколько выдач ещё не пришло: до них не знаем, что случилось без нас
    watchers.set(tid, unsubs);
    const t = db().collection("tenants").doc(tid);
    const cur = await cursorOf(tid);
    const since = Timestamp.fromMillis(now() - LOOKBACK_MS);
    const onErr = (what) => (e) => console.error(`webhooks ${what} (${tid}):`, e.message || e);

    // Что отправлено последним: ключ → состояние. После перезапуска по нему видно,
    // что уже ушло, а что случилось, пока сервер обновлялся.
    const sent = new Map();
    for (const x of cur.sent || []) { const i = x.indexOf("="); if (i < 0) sent.set(x, ""); else sent.set(x.slice(0, i), x.slice(i + 1)); }
    const wall0 = cur.wall; // изменения новее этого времени сервер ещё не видел
    const arrivedAt = (doc) => toMs(doc.updateTime);
    const near = cur.sent ? CLOCK_SKEW_MS : 0; // номеров ещё нет — только курсор
    /** list: [{ type, data, at, key, state, arrived, cursor }] — в очередь, и только потом двигаем курсор. */
    const send = (list) => {
      if (!list.length) return;
      const patch = {};
      const saved = list.map((x) => {
        sent.delete(x.key);
        sent.set(x.key, x.state || "");
        cur.wall = Math.max(cur.wall, x.arrived || 0);
        if (x.cursor) patch[x.cursor] = cur[x.cursor] = Math.max(cur[x.cursor], Math.min(x.at, now()));
        return queueEvent(tid, x.type, x.data, x.at, stableId(tid, x.type, x.key, x.state || "", x.state ? x.arrived : "")).saved;
      });
      for (const k of sent.keys()) { if (sent.size <= KEEP_SENT) break; sent.delete(k); }
      Object.assign(patch, { ...(unsubs.wait ? {} : { wall: cur.wall }), sent: [...sent].map(([k, v]) => (v ? `${k}=${v}` : k)) });
      Promise.all(saved).then(() => saveCursor(tid, patch));
    };

    // Чеки и смены: закрыт / возврат, каждый — один раз. Время события ставит
    // касса по своим часам: чек без связи приходит позже своего времени, часы
    // второй кассы могут отставать или спешить. Поэтому после запуска уходит
    // всё закрытое, чего ещё не видели. При самом запуске — то, что новее
    // курсора (рядом с ним, часы врут на минуты, сверяемся по номерам), и то,
    // что пришло на сервер, пока он обновлялся, — каким бы давним ни был чек.
    const watchDone = (type, name, timeField, cursor, view, fits) => {
      const seen = new Set();
      const w = { primed: false };
      unsubs.wait++;
      /** Документ → событие, если о нём ещё не сообщали. */
      w.take = (doc) => {
        const d = doc.data() || {};
        if (seen.has(doc.id) || !fits(d)) return null;
        seen.add(doc.id);
        const at = toMs(d[timeField]);
        const key = `${type}:${doc.id}`;
        const arrived = arrivedAt(doc);
        if (!w.primed) {
          const fresh = at > cur[cursor] - near || arrived >= wall0;
          if (sent.has(key) || !fresh || Math.max(at, arrived) <= now() - CATCH_UP_MS || at > now() + 3600e3) return null;
        }
        return { type, data: view(doc.id, d), at, key, arrived, cursor };
      };
      unsubs.push(t.collection(name).where(timeField, ">=", since).onSnapshot((snap) => {
        const list = [];
        for (const ch of snap.docChanges()) {
          if (ch.type === "removed") continue;
          // Возврат чека, о закрытии которого ещё не сообщали (касса была без связи): сначала продажа.
          const before = w.first && w.first.primed && toMs((ch.doc.data() || {}).closedAt) >= toMs(since) ? w.first.take(ch.doc) : null;
          const ev = w.take(ch.doc);
          if (before) list.push(before);
          if (ev) list.push(ev);
        }
        list.sort((a, b) => a.at - b.at);
        if (!w.primed) unsubs.wait--;
        w.primed = true;
        send(list);
      }, onErr(name)));
      return w;
    };
    const closed = watchDone("order.closed", "sessions", "closedAt", "orders", checkOut, (d) => d.training !== true && d.status !== "cancelled" && !d.refundOf);
    const refunded = watchDone("order.refunded", "sessions", "refundedAt", "refunds", checkOut, (d) => d.training !== true && d.refunded === true);
    refunded.first = closed;
    watchDone("shift.closed", "shifts", "closedAt", "shifts", shiftOut, (d) => d.status === "closed");

    // Остальное — изменения после подключения. Первый снимок запоминаем; что
    // поменялось, пока сервер обновлялся, отправляем (known — что ушло последним).
    const watchChanges = (what, query, stateOf, make) => {
      let primed = false;
      unsubs.wait++;
      const last = new Map();
      unsubs.push(query.onSnapshot((snap) => {
        const list = [];
        for (const ch of snap.docChanges()) {
          if (ch.type === "removed") { last.delete(ch.doc.id); continue; }
          const d = ch.doc.data() || {};
          const state = stateOf(d);
          const key = `${what}:${ch.doc.id}`;
          const arrived = arrivedAt(ch.doc);
          const was = primed ? last.get(ch.doc.id) : sent.get(key);
          last.set(ch.doc.id, state);
          if (was === state || (!primed && arrived < wall0)) continue;
          const created = primed ? was === undefined : toMs(d.createdAt) > wall0;
          const ev = make(ch.doc.id, d, { was, created, boot: !primed });
          if (ev) list.push({ ...ev, at: now(), key, state, arrived });
        }
        if (!primed) unsubs.wait--;
        primed = true;
        send(list);
      }, onErr(what)));
    };
    watchChanges("reservation", t.collection("reservations").where("startTime", ">=", Timestamp.fromMillis(now() - 12 * 3600e3)),
      (d) => `${d.status}|${toMs(d.startTime)}|${d.guestsCount}|${d.tableId}`,
      (id, d, { created }) => ({ type: created ? "reservation.created" : "reservation.updated", data: reservationOut(id, d) }));
    watchChanges("delivery", t.collection("sessions").where("orderType", "==", "delivery"),
      (d) => `${d.deliveryStatus}|${d.courierStage || ""}`,
      (id, d, { was }) => (was !== undefined || d.deliveryStatus ? { type: "delivery.status", data: deliveryOut(id, d) } : null));
    watchChanges("stop", t.collection("menuItems"), (d) => String(d.available !== false),
      (id, d, { was, boot }) => (was !== undefined || (boot && d.available === false)
        ? { type: "stoplist.changed", data: { id, name: String(d.name || ""), available: d.available !== false } } : null));
    watchChanges("stock", t.collection("inventoryItems"), (d) => String(lowStock(d)),
      (id, d, { was, boot }) => (lowStock(d) && (was !== undefined || boot) ? { type: "stock.low", data: stockOut(id, d) } : null));
    // Отзывы: только новые (после подключения), без имени гостя, текст без телефонов.
    const reviewsFrom = Math.max(wall0, now() - CATCH_UP_MS);
    unsubs.push(t.collection("reviews").where("createdAt", ">=", Timestamp.fromMillis(Math.min(reviewsFrom, now()))).onSnapshot(async (snap) => {
      for (const ch of snap.docChanges()) {
        const key = `review:${ch.doc.id}`;
        if (ch.type !== "added" || sent.has(key)) continue;
        sent.set(key, "");
        const r = ch.doc.data() || {};
        const ses = r.sessionId ? await t.collection("sessions").doc(String(r.sessionId)).get().catch(() => null) : null;
        send([{ type: "review.created", data: reviewOut(ch.doc.id, r, ses && ses.exists ? ses.data() : null), at: now(), key, arrived: arrivedAt(ch.doc) }]);
      }
    }, onErr("reviews")));
    unsubs.wait--;
  }

  function unwatchTenant(tid) {
    for (const u of watchers.get(tid) || []) { try { u(); } catch (_) {} }
    watchers.delete(tid);
  }

  function syncWatchers() {
    const need = new Set([...hooks.values()].filter((h) => h.active !== false).map((h) => h.tenantId));
    for (const tid of extraTenants() || []) need.add(tid);
    for (const tid of need) watchTenant(tid).catch((e) => console.error(`webhooks watch ${tid}:`, e.message || e));
    for (const tid of [...watchers.keys()]) if (!need.has(tid)) unwatchTenant(tid);
  }

  let unsubHooks = null;
  let queued = false; // повторы — когда уже известны сами вебхуки
  function start() {
    queued = false;
    unsubHooks = col().onSnapshot((snap) => {
      for (const ch of snap.docChanges()) {
        if (ch.type === "removed") hooks.delete(ch.doc.id);
        else hooks.set(ch.doc.id, { ...(hooks.get(ch.doc.id) || {}), ...ch.doc.data(), id: ch.doc.id });
      }
      syncWatchers();
      if (!queued) { queued = true; outbox.start().catch((e) => console.error("webhooks queue:", e.message || e)); }
    }, (e) => console.error("webhooks:", e.message || e));
  }
  function stop() {
    // Записанное в эту самую миллисекунду слежение ещё не видело — без этого чек терялся.
    const store = db();
    if (typeof store.notifyNow === "function") store.notifyNow();
    if (unsubHooks) unsubHooks();
    // Всё до этой секунды уже в очереди: после запуска отправим только то, что придёт
    // позже. Не успели узнать, что случилось до запуска, — отметку не трогаем.
    for (const [tid, w] of [...watchers]) { unwatchTenant(tid); if (!w.wait) saveCursor(tid, { wall: now() }); }
    outbox.stop();
  }

  // ---- кабинет: Настройки → «Вебхуки» (только владелец)

  const hookOut = (id, d) => ({
    id, url: d.url, events: d.events || [], active: d.active !== false, preview: d.preview || "",
    createdAt: iso(d.createdAt), lastAt: iso(d.lastAt), lastStatus: d.lastStatus ?? null, fails: Number(d.fails) || 0,
    disabledReason: d.active === false ? d.disabledReason || null : null, waiting: outbox.waiting(id),
    recent: (d.recent || []).slice(0, 10).map((r) => ({ ...r, at: new Date(r.at).toISOString() })),
  });

  async function own(tenantId, hookId) {
    const snap = await col().doc(String(hookId || "")).get();
    if (!snap.exists || snap.data().tenantId !== tenantId) throw new HttpError(404, "Вебхук не найден");
    return snap;
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tenantId = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tenantId, decoded.uid, ["owner"]);
    const action = String(body.action || "list");
    const list = async () => (await col().where("tenantId", "==", tenantId).get()).docs
      .map((d) => hookOut(d.id, d.data())).sort((a, b) => String(a.createdAt).localeCompare(String(b.createdAt)));

    if (action === "list") return sendJson(res, 200, { hooks: await list(), events: EVENTS, max: MAX_HOOKS });

    if (action === "create") {
      const u = checkUrl(body.url, { allowHttp });
      if (typeof u === "string") throw new HttpError(400, u);
      const events = [...new Set((Array.isArray(body.events) ? body.events : []).map(String))].filter((e) => EVENTS[e]);
      if (!events.length) throw new HttpError(400, "Отметьте хотя бы одно событие");
      const existing = await list();
      if (existing.length >= MAX_HOOKS) throw new HttpError(409, `Не больше ${MAX_HOOKS} вебхуков — удалите ненужный`);
      if (existing.some((h) => h.url === u.toString())) throw new HttpError(409, "Такой адрес уже добавлен");
      try { await resolvePublic(u.hostname, { allowPrivate }); } catch (e) { throw new HttpError(400, `Адрес не подходит: ${e.message}`); }
      const secret = `whsec_${randomToken(32)}`;
      const ref = col().doc();
      await startFromNow(tenantId);
      await ref.set({
        tenantId, url: u.toString(), events, secretEnc: encrypt(secretKey(), secret), preview: `${secret.slice(0, 10)}…`,
        active: true, fails: 0, recent: [], createdAt: Timestamp.fromMillis(now()), createdBy: decoded.uid,
      });
      await writeAuditLog({ tenantId, actorId: decoded.uid, action: "webhookCreated", metadata: { hookId: ref.id, host: u.hostname, events } }).catch(() => {});
      return sendJson(res, 200, { id: ref.id, secret, hooks: await list() });
    }

    const snap = await own(tenantId, body.hookId);
    if (action === "delete") {
      await snap.ref.delete();
      hooks.delete(snap.id);
      syncWatchers();
      await writeAuditLog({ tenantId, actorId: decoded.uid, action: "webhookDeleted", metadata: { hookId: snap.id } }).catch(() => {});
      return sendJson(res, 200, { ok: true, hooks: await list() });
    }
    if (action === "update") {
      const patch = {};
      if (typeof body.active === "boolean") Object.assign(patch, { active: body.active, ...(body.active ? { fails: 0, disabledReason: null } : {}) });
      if (Array.isArray(body.events)) {
        const events = [...new Set(body.events.map(String))].filter((e) => EVENTS[e]);
        if (!events.length) throw new HttpError(400, "Отметьте хотя бы одно событие");
        patch.events = events;
      }
      await snap.ref.set(patch, { merge: true });
      hooks.set(snap.id, { ...(hooks.get(snap.id) || snap.data()), ...patch, id: snap.id });
      syncWatchers();
      if (patch.active) outbox.resume(snap.id);
      return sendJson(res, 200, { ok: true, hooks: await list() });
    }
    if (action === "test") {
      hooks.set(snap.id, { ...snap.data(), ...(hooks.get(snap.id) || {}), id: snap.id, active: true });
      const rec = await deliver({ id: snap.id }, {
        id: `evt_${randomToken(20)}`, type: "ping", createdAt: new Date(now()).toISOString(), venueId: tenantId,
        data: { message: "Проверка вебхука ZalPOS" },
      });
      if (snap.data().active === false) hooks.set(snap.id, { ...hooks.get(snap.id), active: false });
      return sendJson(res, 200, { result: rec || null, hooks: await list() });
    }
    throw new HttpError(400, "Неизвестное действие");
  }

  return { handle, start, stop, emit, deliver, syncWatchers, startFromNow, EVENTS, _hooks: hooks, _watchers: watchers };
}

module.exports = { createWebhooks, stableId, sign, checkUrl, privateIp, resolvePublic, post, reservationOut, deliveryOut, randomToken, EVENTS, SECRET_RE, MAX_HOOKS };
