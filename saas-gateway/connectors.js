"use strict";
// Коннекторы (Кабинет · «Настройки» → «Коннекторы»): универсальный обмен с
// внешними системами — отели (PMS), СКУД, бюджетирование, бухгалтерия, CRM,
// платформы интеграций Albato / ApiX-Drive (через них — сотни сервисов).
//
// Отправка: события кассы (те же, что у вебхуков: чек закрыт, возврат, смена,
// бронь, отзыв, склад…) + итоги дня (finance.daily) и месяца по счетам
// (ledger.month). Тело — событие ZalPOS как есть или по шаблону владельца
// ({{data.paid}} и т. п.), авторизация — Bearer, свой заголовок, Basic или
// только подпись X-ZalPOS-Signature (HMAC-SHA256). Только внешние адреса
// (checkUrl + resolvePublic — защита от SSRF), повторы, выключение после 20
// неудач подряд с сигналом владельцу. Порядок и «один раз» — outbox.js.
// Чеки, закрытые без связи, приходят позже: итоги того дня и месяца
// отправляются заново с пометкой corrected — получатель заменяет прежние.
//
// Приём: POST (для СКУД — и GET) на /api/v1/connect/<ключ>:
//   skud    — проход по карте: код → сотрудник (сопоставление в кабинете),
//             хранится отпечаток кода и 4 последних знака, без фото и биометрии;
//   pms     — заезд/выезд номера (без имён гостей отеля); GET …/charges?room=
//             — начисления ресторана на номер (чеки стола «Номер 214»);
//   expense — расход (аренда, услуги) → «Прибыль и деньги»;
//   entry   — бухгалтерская проводка → «Бухгалтерия» (без повторов по id).
// Авторизация приёма: Authorization: Bearer <секрет> или подпись
// X-ZalPOS-Signature; у СКУД по желанию — секретный адрес без заголовков
// (дешёвые контроллеры умеют только «вызов URL»).
//
// Данные: connectors/{id}, connectorState/{точка}, tenants/{t}/accessEvents,
// tenants/{t}/pmsRooms — всё закрыто правилами, пишет только сервер.

const crypto = require("crypto");
const { CATALOG, CATEGORIES, presetOf } = require("./connectors-catalog");
const { createOutbox, verdictOf } = require("./outbox");

const MAX_PER_TENANT = 10;
const MAX_FAILS = 20;
const WARN_FAILS = 5; // столько неудач подряд — владельцу первое сообщение
const LATE_MS = 3600e3; // чек пришёл позже своего времени: касса была без связи
const RECENT = 15;
const RETRY_MS = [60e3, 5 * 60e3, 30 * 60e3];
const EXTRA_EVENTS = {
  "finance.daily": "Итоги дня: выручка, чеки, оплаты (для бюджетирования)",
  "ledger.month": "Итоги месяца по счетам: ОСВ, прибыли и убытки, баланс",
};
const KINDS = ["skud", "pms", "expense", "entry"];
const KIND_NAMES = { skud: "проходы СКУД", pms: "номера отеля", expense: "расходы", entry: "проводки" };
const ROOM_RE = /(?:номер|комната|room|№)\s*([0-9A-Za-zА-Яа-яЁё-]{1,10})/i;

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const sha = (s) => crypto.createHash("sha256").update(String(s)).digest("hex");
const toMs = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : 0);
const iso = (v) => { const ms = toMs(v); return ms ? new Date(ms).toISOString() : null; };

function roomOf(table) {
  const m = ROOM_RE.exec(String(table || ""));
  return m ? m[1].toUpperCase() : null;
}

// ---------------------------------------------------------------- шаблоны тела

const PATH_RE = /^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z0-9_]+){0,6}$/;
function pick(obj, path) {
  let cur = obj;
  for (const k of path.split(".")) {
    if (cur === null || cur === undefined || typeof cur !== "object" || !Object.prototype.hasOwnProperty.call(cur, k)) return null;
    cur = cur[k];
  }
  return cur === undefined ? null : cur;
}

/**
 * Шаблон — JSON с метками {{путь}}: вне кавычек метка заменяется значением
 * (число, строка в кавычках, объект), внутри строки — текстом. Результат —
 * строго JSON, иначе ошибка.
 */
function renderTemplate(tpl, ctx) {
  let out = "";
  let inStr = false;
  let esc = false;
  for (let i = 0; i < tpl.length; i++) {
    const ch = tpl[i];
    if (ch === "{" && tpl[i + 1] === "{") {
      const end = tpl.indexOf("}}", i + 2);
      if (end > 0) {
        const path = tpl.slice(i + 2, end).trim();
        if (!PATH_RE.test(path)) throw new Error(`Непонятная метка {{${path}}}`);
        const v = pick(ctx, path);
        if (inStr) out += JSON.stringify(v === null ? "" : typeof v === "object" ? JSON.stringify(v) : String(v)).slice(1, -1);
        else out += JSON.stringify(v);
        i = end + 1;
        continue;
      }
    }
    out += ch;
    if (inStr) {
      if (esc) esc = false;
      else if (ch === "\\") esc = true;
      else if (ch === "\"") inStr = false;
    } else if (ch === "\"") inStr = true;
  }
  JSON.parse(out); // бросит, если шаблон испорчен
  return out;
}

const SAMPLE_EVENT = {
  id: "evt_sample", type: "order.closed", createdAt: "2026-12-05T18:00:00.000Z", venueId: "t1", venue: "Кафе",
  data: { id: "s1", closedAt: "2026-12-05T18:00:00.000Z", table: "Номер 214", room: "214", subtotal: 1500, paid: 1500, discountPercent: 0,
    payments: { cash: 0, card: 1500 }, items: [{ name: "Капучино", qty: 1, price: 300, total: 300 }] },
};

// ---------------------------------------------------------------- приём: разбор

function parseSkud(j, now) {
  const code = String(j.code ?? j.card ?? j.cardNumber ?? j.key ?? j.uid ?? j.employeeCode ?? j.personId ?? "").trim();
  if (!code || code.length > 64) return null;
  const raw = String(j.direction ?? j.dir ?? j.event ?? j.type ?? "").toLowerCase();
  const dir = /^(in|entry|enter|вход|приход|1)$/.test(raw) ? "in" : /^(out|exit|leave|выход|уход|0|2)$/.test(raw) ? "out" : "pass";
  let at = now;
  const t = j.at ?? j.time ?? j.timestamp ?? j.date;
  if (typeof t === "number" && t > 1e9) at = t < 1e12 ? t * 1000 : t;
  else if (typeof t === "string" && !Number.isNaN(Date.parse(t))) at = Date.parse(t);
  if (Math.abs(at - now) > 3 * 86400e3) at = now; // часы контроллера сбиты — берём время приёма
  const door = String(j.door ?? j.point ?? j.reader ?? "").replace(/[<>]/g, "").slice(0, 40);
  // Повтор того же прохода узнаём по номеру события или времени с контроллера (просто id — часто номер двери).
  const ref = String(j.eventId ?? (t === undefined || t === null || t === "" ? "" : `${j.id ?? ""}|${t}`)).slice(0, 80);
  return { code, dir, at, door, ref };
}

function parsePms(j) {
  const room = String(j.room ?? j.roomNumber ?? j.number ?? "").replace(/[^0-9A-Za-zА-Яа-яЁё-]/g, "").slice(0, 10).toUpperCase();
  if (!room) return null;
  const ev = String(j.event ?? j.type ?? j.status ?? "").toLowerCase();
  const occupied = /^(checkin|check_in|arrival|заезд|in|occupied|занят)$/.test(ev) ? true
    : /^(checkout|check_out|departure|выезд|out|free|свободен)$/.test(ev) ? false : null;
  if (occupied === null) return null;
  const date = (v) => (typeof v === "string" && /^\d{4}-\d{2}-\d{2}/.test(v) ? v.slice(0, 10) : "");
  const t = j.at ?? j.time ?? j.timestamp ?? j.updatedAt;
  const at = typeof t === "number" && t > 1e9 ? (t < 1e12 ? t * 1000 : t) : typeof t === "string" ? Date.parse(t) || 0 : 0;
  return { room, occupied, checkout: date(j.checkout ?? j.departure ?? j.to), ...(at ? { at } : {}), ...(j.eventId ? { ref: String(j.eventId).slice(0, 80) } : {}) };
}

// ---------------------------------------------------------------- сервер

function createConnectors(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, readBody, sendJson, HttpError, requireTenantRole,
    encrypt, decrypt, ownerAlert = async () => false, writeAuditLog = async () => {},
    webhooks, ledger = null, financeLib = require("./finance"), now = () => Date.now(),
    publicBase = process.env.PUBLIC_GATEWAY_URL || "https://pii.zalpos.ru/saas",
    allowHttp = process.env.CONNECTORS_ALLOW_HTTP === "1", allowPrivate = process.env.CONNECTORS_ALLOW_PRIVATE === "1",
    retryMs = process.env.CONNECTORS_RETRY_MS ? process.env.CONNECTORS_RETRY_MS.split(",").map(Number) : RETRY_MS,
    timeoutMs = 10000, dailySummary = null,
  } = deps;
  const { checkUrl, post, sign, randomToken, stableId, EVENTS } = require("./webhooks");
  const { verifySignature } = require("./vision");
  const Timestamp = admin.firestore.Timestamp;
  const col = () => db().collection("connectors");
  const stateCol = () => db().collection("connectorState");
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const ALL_EVENTS = { ...EVENTS, ...EXTRA_EVENTS };

  const conns = new Map(); // id → doc
  const byKey = new Map(); // sha256(ключ) → id
  const hits = new Map();
  const runtime = new Map(); // id → {fails, recent}
  const outbox = createOutbox({ db, admin, name: "connectorQueue", retryMs, now, send: async ({ to, event, attempt }) => {
    const c = conns.get(to);
    if (!c || c.deleted) return "drop";
    const r = await deliver({ id: to }, event, attempt);
    return r ? verdictOf(r.status) : "hold";
  } });

  const active = (c) => c && c.active !== false && !c.deleted;
  const ofTenant = (tid) => [...conns.values()].filter((c) => c.tenantId === tid && active(c));
  const sending = (c) => c.mode === "out" || c.mode === "both";

  function extraTenants() {
    return [...new Set([...conns.values()].filter((c) => active(c) && sending(c) && (c.events || []).some((e) => ALL_EVENTS[e])).map((c) => c.tenantId))];
  }

  function enrich(event) {
    if ((event.type === "order.closed" || event.type === "order.refunded") && event.data) {
      const room = roomOf(event.data.table);
      if (room) return { ...event, data: { ...event.data, room } };
    }
    return event;
  }

  function authHeaders(c) {
    const h = {};
    let cred = "";
    if (c.credEnc) { try { cred = decrypt(c.credEnc); } catch (_) { cred = ""; } }
    if (cred && c.auth === "bearer") h.Authorization = `Bearer ${cred}`;
    if (cred && c.auth === "header") h[c.header || "X-Api-Key"] = cred;
    if (cred && c.auth === "basic") h.Authorization = `Basic ${Buffer.from(cred, "utf8").toString("base64")}`;
    return h;
  }

  /** Одна отправка. → запись для журнала или null: коннектор удалён, выключен. */
  async function deliver(c0, event, attempt = 0) {
    const c = conns.get(c0.id);
    if (!active(c) || !c.url) return null;
    let body;
    try { body = c.template ? renderTemplate(c.template, event) : JSON.stringify(event); } catch (e) { body = JSON.stringify(event); }
    let signKey = "";
    try { signKey = c.signEnc ? decrypt(c.signEnc) : ""; } catch (_) { signKey = ""; }
    const headers = { ...authHeaders(c), "X-ZalPOS-Event": event.type, "X-ZalPOS-Delivery": event.id };
    if (signKey) headers["X-ZalPOS-Signature"] = sign(signKey, body);
    const r = await post(c.url, body, headers, { allowPrivate, timeoutMs }).catch((e) => ({ status: 0, error: e.message || String(e) }));
    const ok = r.status >= 200 && r.status < 300;
    const rec = { at: now(), event: event.type, status: r.status || 0, attempt: attempt + 1, ...(r.error ? { error: String(r.error).slice(0, 160) } : {}) };
    // Счётчики — в памяти отдельно: снимок базы может прийти позже и вернуть старое число.
    const st = runtime.get(c.id) || { fails: Number(c.fails) || 0, recent: c.recent || [] };
    const fails = ok ? 0 : st.fails + 1;
    const patch = { recent: [rec, ...st.recent].slice(0, RECENT), fails, lastAt: Timestamp.fromMillis(rec.at), lastStatus: rec.status };
    runtime.set(c.id, { fails, recent: patch.recent });
    if (!ok && fails >= MAX_FAILS) {
      patch.active = false;
      patch.disabledReason = `${MAX_FAILS} неудачных отправок подряд`;
    }
    Object.assign(c, patch);
    await col().doc(c.id).set(patch, { merge: true }).catch(() => {});
    let host = "";
    try { host = new URL(c.url).hostname; } catch (_) {}
    if (fails === WARN_FAILS) ownerAlert(c.tenantId, `⚠️ Коннектор «${c.name}» (${host}) не принимает события (ответ: ${rec.status || rec.error || "нет связи"}). Ничего не потеряно: ждут в очереди и уйдут, когда система ответит.`).catch(() => {});
    if (patch.active === false) {
      await ownerAlert(c.tenantId, `⚠️ Коннектор «${c.name}» (${host}) выключен: ${MAX_FAILS} неудачных отправок подряд. Проверьте адрес и ключ в Кабинет · «Настройки» → «Коннекторы» и включите снова: недошедшие события отправим.`).catch(() => {});
      return null;
    }
    return rec;
  }

  const wants = (tid, type) => ofTenant(tid).filter((c) => sending(c) && (c.events || []).includes(type));

  /** Событие от вебхуков (общий поток событий точки) → { count, saved: когда всё в очереди }. */
  function queue(tid, event) {
    const ev = enrich(event);
    const saved = wants(tid, event.type).map((c) => outbox.push(c.id, tid, ev).saved);
    const at = Date.parse(event.createdAt);
    const count = saved.length;
    if (event.type === "order.closed" && now() - at > LATE_MS && (wants(tid, "finance.daily").length || wants(tid, "ledger.month").length)) {
      saved.push(stateCol().doc(tid).set({ late: admin.firestore.FieldValue.arrayUnion(Math.floor(at / 3600e3)) }, { merge: true }));
    }
    return { count, saved: Promise.all(saved) };
  }
  const onEvent = (tid, event) => queue(tid, event).count;

  async function emitOwn(tid, type, data, id) {
    const event = { id: id || `evt_${randomToken(20)}`, type, createdAt: new Date(now()).toISOString(), venueId: tid, data };
    const list = wants(tid, type);
    await Promise.all(list.map((c) => outbox.push(c.id, tid, event)));
    return list.length;
  }

  // ---- итоги дня и месяца (раз в час проверяем, не пора ли)

  function localParts(tz, ms) {
    const p = Object.fromEntries(new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23" })
      .formatToParts(new Date(ms)).map((x) => [x.type, x.value]));
    return { ymd: `${p.year}-${p.month}-${p.day}`, hour: Number(p.hour), day: Number(p.day), ym: `${p.year}-${p.month}` };
  }

  async function tickTenant(tid) {
    const list = ofTenant(tid).filter(sending);
    const wantDaily = list.some((c) => (c.events || []).includes("finance.daily"));
    const wantMonth = list.some((c) => (c.events || []).includes("ledger.month"));
    if (!wantDaily && !wantMonth) return;
    const g = await tenant(tid).collection("settings").doc("general").get().catch(() => null);
    let tz = String((g && g.exists && g.data().timezone) || "Europe/Moscow");
    try { new Intl.DateTimeFormat("ru", { timeZone: tz }); } catch (_) { tz = "Europe/Moscow"; }
    const nowP = localParts(tz, now());
    if (nowP.hour < 7) return;
    const st = (await stateCol().doc(tid).get().catch(() => null))?.data?.() || {};
    const yesterday = localParts(tz, now() - 86400e3).ymd;
    const late = Array.isArray(st.late) ? st.late : [];
    const lateDays = new Set(late.map((h) => localParts(tz, h * 3600e3).ymd));
    let done = true; // все поздние чеки учтены
    const daily = async (ymd, again) => {
      const data = await dailySummary(tid, ymd, tz).catch((e) => ({ error: e.message || String(e) }));
      if (data.error) { if (again) done = false; return false; }
      const body = { date: ymd, ...data, ...(again ? { corrected: true } : {}) };
      await emitOwn(tid, "finance.daily", body, stableId(tid, "finance.daily", JSON.stringify(body)));
      return true;
    };
    if (wantDaily && dailySummary) {
      // Сервер или почасовая проверка пропустили день — досылаем, но не дальше недели.
      const days = [];
      for (let i = 7; i >= 1; i--) { const d = localParts(tz, now() - i * 86400e3).ymd; if (st.daily ? d > st.daily : d === yesterday) days.push(d); }
      for (const d of days) {
        if (!(await daily(d, false))) break;
        await stateCol().doc(tid).set({ daily: d }, { merge: true });
      }
      if (st.daily) for (const d of [...lateDays].sort()) if (d <= st.daily) await daily(d, true);
    }
    const [y, m] = nowP.ym.split("-").map(Number);
    const prev = new Date(Date.UTC(y, m - 2, 1));
    const prevYm = `${prev.getUTCFullYear()}-${String(prev.getUTCMonth() + 1).padStart(2, "0")}`;
    const monthAgain = st.month === prevYm && [...lateDays].some((d) => d.slice(0, 7) === prevYm);
    if (wantMonth && ledger && nowP.day >= 3 && (st.month !== prevYm || monthAgain)) {
      if (monthAgain && ledger.invalidate) ledger.invalidate(tid);
      const rep = await ledger.report(tid, prevYm, prevYm).catch((e) => ({ error: e.message || String(e) }));
      if (rep.error) done = false;
      else {
        const body = {
          month: prevYm, pnl: rep.pnl, balance: rep.balance, cashflow: rep.cashflow,
          trial: rep.trial.rows.map((r) => ({ acc: r.acc, name: r.name, openD: r.openD, openC: r.openC, turnD: r.turnD, turnC: r.turnC, closeD: r.closeD, closeC: r.closeC })),
          ...(monthAgain ? { corrected: true } : {}),
        };
        await emitOwn(tid, "ledger.month", body, stableId(tid, "ledger.month", JSON.stringify(body)));
        await stateCol().doc(tid).set({ month: prevYm }, { merge: true });
      }
    }
    if (late.length && done) await stateCol().doc(tid).set({ late: admin.firestore.FieldValue.arrayRemove(...late) }, { merge: true });
  }

  // Проходы СКУД хранятся 180 дней (политика ПД, раздел 7) — старые удаляем раз в сутки.
  const ACCESS_KEEP_MS = 180 * 86400e3;
  const cleaned = new Map(); // tid → день уборки
  async function cleanupAccess(tid) {
    const day = Math.floor(now() / 86400e3);
    if (cleaned.get(tid) === day) return 0;
    cleaned.set(tid, day);
    const snap = await tenant(tid).collection("accessEvents").where("at", "<", Timestamp.fromMillis(now() - ACCESS_KEEP_MS)).get();
    let n = 0;
    for (let i = 0; i < snap.docs.length; i += 400) {
      const batch = db().batch();
      for (const d of snap.docs.slice(i, i + 400)) { batch.delete(d.ref); n++; }
      await batch.commit();
    }
    return n;
  }

  async function tick() {
    const all = [...conns.values()];
    for (const tid of new Set(all.filter(active).map((c) => c.tenantId))) {
      await tickTenant(tid).catch((e) => console.error(`connectors tick ${tid}:`, e.message || e));
    }
    // Уборка — у всех точек, где когда-либо был СКУД (и у выключенных/удалённых коннекторов).
    for (const tid of new Set(all.filter((c) => (c.accepts || []).includes("skud")).map((c) => c.tenantId))) {
      await cleanupAccess(tid).catch((e) => console.error(`connectors cleanup ${tid}:`, e.message || e));
    }
  }

  // ---- загрузка

  let unsub = null;
  let queued = false; // повторы — когда уже известны сами коннекторы
  function start() {
    queued = false;
    unsub = col().onSnapshot((snap) => {
      for (const ch of snap.docChanges()) {
        const old = conns.get(ch.doc.id);
        if (old && old.inKeyHash) byKey.delete(old.inKeyHash);
        if (ch.type === "removed") { conns.delete(ch.doc.id); continue; }
        const d = { ...(old || {}), ...ch.doc.data(), id: ch.doc.id };
        conns.set(ch.doc.id, d);
        // Включили снова или поправили адрес и ключ — очередь уходит сразу.
        if (old && active(d) && (!active(old) || old.url !== d.url || old.credEnc !== d.credEnc)) outbox.resume(ch.doc.id);
        if (d.inKeyHash && !d.deleted) byKey.set(d.inKeyHash, ch.doc.id);
      }
      if (webhooks && webhooks.syncWatchers) webhooks.syncWatchers();
      if (!queued) { queued = true; outbox.start().catch((e) => console.error("connectors queue:", e.message || e)); }
    }, (e) => console.error("connectors:", e.message || e));
  }
  function stop() {
    if (unsub) unsub();
    outbox.stop();
  }

  // ---- приём данных

  function limited(id) {
    const minute = Math.floor(now() / 60000);
    const h = hits.get(id);
    const n = h && h.minute === minute ? h.count + 1 : 1;
    hits.set(id, { minute, count: n });
    if (hits.size > 5000) hits.clear();
    return n > 120;
  }

  async function handleInbound(req, res, rest) {
    const [key, sub = ""] = String(rest || "").split("/");
    if (!/^[A-Za-z0-9]{32}$/.test(key || "")) return sendJson(res, 404, { error: "адрес не найден" });
    const id = byKey.get(sha(key));
    const c = id ? conns.get(id) : null;
    if (!active(c) || !(c.mode === "in" || c.mode === "both")) return sendJson(res, 404, { error: "адрес не найден" });
    if (limited(c.id)) return sendJson(res, 429, { error: "Не больше 120 запросов в минуту" });
    const u = new URL(req.url || "/", "http://x");
    let raw = "";
    if (req.method === "POST") {
      const type = String(req.headers["content-type"] || "").toLowerCase();
      if (!/^application\/json/.test(type)) return sendJson(res, 415, { error: "Принимаем только JSON" });
      try { raw = await readBody(req, 65536); } catch (_) { return sendJson(res, 413, { error: "Тело больше 64 КБ" }); }
    }
    // Авторизация: секретный адрес (только СКУД, если включено) / Bearer / подпись.
    let secret = "";
    try { secret = c.inSecretEnc ? decrypt(c.inSecretEnc) : ""; } catch (_) { secret = ""; }
    const bearer = /^Bearer\s+(.+)$/i.exec(String(req.headers.authorization || ""));
    const eq = (a, b) => { const x = Buffer.from(String(a)); const y = Buffer.from(String(b)); return x.length === y.length && crypto.timingSafeEqual(x, y); };
    let authed = false;
    if (secret && bearer && eq(bearer[1].trim(), secret)) authed = true;
    else if (secret && req.method === "POST" && (req.headers["x-zalpos-signature"] || req.headers["x-signature"])) {
      authed = !verifySignature(secret, raw, req.headers, now());
    } else if (c.keyOnly === true && (c.accepts || []).every((k) => k === "skud")) authed = true;
    if (!authed) return sendJson(res, 401, { error: "Нужен секрет: Authorization: Bearer <секрет> или подпись X-ZalPOS-Signature" });
    if (deps.isOperational && !(await deps.isOperational(c.tenantId))) return sendJson(res, 402, { error: "Подписка заведения не оплачена" });

    if (req.method === "GET" && sub === "charges") return pmsCharges(c, u, res);
    let j;
    if (req.method === "GET") j = Object.fromEntries(u.searchParams.entries());
    else {
      try { j = JSON.parse(raw); } catch (_) { return sendJson(res, 400, { error: "Тело — не JSON" }); }
    }
    if (!j || typeof j !== "object" || Array.isArray(j)) return sendJson(res, 400, { error: "Ожидаем объект JSON" });
    const accepts = c.accepts || [];
    const kind = j.type && accepts.includes(String(j.type)) ? String(j.type) : accepts.length === 1 ? accepts[0] : String(j.type || "");
    if (j.type === "ping" || j.ping === true) return sendJson(res, 200, { ok: true, pong: true });
    if (!accepts.includes(kind)) return sendJson(res, 400, { error: `Этот коннектор принимает: ${accepts.map((k) => `${k} (${KIND_NAMES[k]})`).join(", ") || "ничего"}. Укажите поле type.` });
    await col().doc(c.id).set({ lastInboundAt: Timestamp.fromMillis(now()), lastInboundType: kind }, { merge: true }).catch(() => {});
    if (kind === "skud") return inSkud(c, j, res);
    if (kind === "pms") return inPms(c, j, res);
    if (kind === "expense") return inExpense(c, j, res);
    return inEntry(c, j, res);
  }

  // Контроллер без часов и номеров повторяет «вызов URL», если не дождался ответа:
  // та же карта в ту же дверь и в ту же сторону за 10 секунд — один проход.
  const PASS_TWIN_MS = 10e3;
  const passes = new Map();
  function passTime(key) {
    const at = passes.get(key);
    if (at && now() - at < PASS_TWIN_MS) return at;
    if (passes.size > 5000) passes.clear();
    passes.set(key, now());
    return now();
  }

  async function inSkud(c, j, res) {
    const p = parseSkud(j, now());
    if (!p) return sendJson(res, 400, { error: "Нужен код карты: code (или card, key, uid)" });
    const codeHash = sha(`${c.tenantId}|${p.code}`).slice(0, 24);
    const employeeId = (c.mapping || {})[codeHash] || null;
    const who = `${c.id}|${codeHash}|${p.dir}`;
    const moment = p.ref || passTime(`${who}|${p.door}`);
    const id = crypto.createHash("sha1").update(`${who}|${moment}`).digest("hex").slice(0, 24);
    const ref = tenant(c.tenantId).collection("accessEvents").doc(id);
    // Повтор не сдвигает время прохода и не отвязывает сотрудника.
    const created = await db().runTransaction(async (tx) => {
      if ((await tx.get(ref)).exists) return false;
      tx.set(ref, { at: Timestamp.fromMillis(p.ref ? p.at : moment), dir: p.dir, codeHash, codeTail: p.code.slice(-4), employeeId, door: p.door, connectorId: c.id });
      return true;
    });
    return sendJson(res, 200, { ok: true, id, known: !!employeeId, created });
  }

  async function inPms(c, j, res) {
    const p = parsePms(j);
    if (!p) return sendJson(res, 400, { error: "Нужно: room (номер) и event: checkin или checkout" });
    const ref = tenant(c.tenantId).collection("pmsRooms").doc(p.room.replace(/[^0-9A-Za-zА-Яа-яЁё-]/g, "_"));
    // Запоздалый повтор «заезда» после «выезда» номер снова не займёт.
    const fresh = await db().runTransaction(async (tx) => {
      const s = (await tx.get(ref)).data() || {};
      const refs = Array.isArray(s.refs) ? s.refs : [];
      if ((p.ref && refs.includes(p.ref)) || (p.at && toMs(s.eventAt) > p.at)) return false;
      tx.set(ref, {
        room: p.room, occupied: p.occupied, checkout: p.checkout, updatedAt: Timestamp.fromMillis(now()), connectorId: c.id,
        ...(p.at ? { eventAt: Timestamp.fromMillis(p.at) } : {}), ...(p.ref ? { refs: [...refs, p.ref].slice(-20) } : {}),
      }, { merge: true });
      return true;
    });
    return sendJson(res, 200, { ok: true, room: p.room, occupied: p.occupied, ...(fresh ? {} : { ignored: true }) });
  }

  async function pmsCharges(c, u, res) {
    if (!(c.accepts || []).includes("pms")) return sendJson(res, 404, { error: "адрес не найден" });
    const room = String(u.searchParams.get("room") || "").replace(/[^0-9A-Za-zА-Яа-яЁё-]/g, "").slice(0, 10).toUpperCase();
    if (!room) return sendJson(res, 400, { error: "Укажите ?room=номер" });
    const day = (s, def) => (/^\d{4}-\d{2}-\d{2}$/.test(String(s || "")) ? Date.parse(`${s}T00:00:00Z`) : def);
    const from = day(u.searchParams.get("from"), now() - 2 * 86400e3);
    const to = day(u.searchParams.get("to"), now()) + 86400e3;
    if (!(to > from) || to - from > 32 * 86400e3) return sendJson(res, 400, { error: "Период — до 31 дня" });
    const { checkOut } = require("./open-api");
    const snap = await tenant(c.tenantId).collection("sessions").where("closedAt", ">=", Timestamp.fromMillis(from)).get();
    const list = snap.docs.map((d) => ({ id: d.id, d: d.data() || {} }))
      .filter(({ d }) => d.status === "closed" && d.training !== true && toMs(d.closedAt) < to && roomOf(d.tableName) === room)
      .slice(0, 200).map(({ id, d }) => ({ ...checkOut(id, d), room }));
    return sendJson(res, 200, { ok: true, room, charges: list, total: r2(list.reduce((s, x) => s + num(x.paid), 0)) });
  }

  async function inExpense(c, j, res) {
    const extId = String(j.id ?? j.externalId ?? "").slice(0, 80);
    if (!extId) return sendJson(res, 400, { error: "Нужен id расхода во внешней системе (повтор не задвоит)" });
    let e;
    try { e = financeLib.cleanExpense({ ...j, monthly: false }); } catch (err) { return sendJson(res, 400, { error: err.message }); }
    const id = `x_${crypto.createHash("sha1").update(`${c.id}|${extId}`).digest("hex").slice(0, 24)}`;
    const ref = tenant(c.tenantId).collection("finExpenses").doc(id);
    const created = await db().runTransaction(async (tx) => {
      const s = await tx.get(ref);
      if (s.exists) return false;
      tx.set(ref, { ...e, extId, connectorId: c.id, createdAt: Timestamp.fromMillis(now()), by: `connector:${c.id}` });
      return true;
    });
    return sendJson(res, created ? 201 : 200, { ok: true, id, created });
  }

  async function inEntry(c, j, res) {
    if (!ledger) return sendJson(res, 404, { error: "Бухгалтерия недоступна" });
    const extId = String(j.id ?? j.externalId ?? "").slice(0, 80);
    if (!extId) return sendJson(res, 400, { error: "Нужен id проводки во внешней системе (повтор не задвоит)" });
    try {
      const r = await ledger.addExternal(c.tenantId, j, { connectorId: c.id, extId });
      return sendJson(res, r.created ? 201 : 200, { ok: true, ...r });
    } catch (e) {
      return sendJson(res, e.status || 400, { error: e.message || String(e) });
    }
  }

  // ---- кабинет

  const out = (c) => ({
    id: c.id, preset: c.preset, name: c.name, mode: c.mode, url: c.url || "", auth: c.auth, header: c.header || "",
    credential: c.credMask || "", events: c.events || [], accepts: c.accepts || [], template: c.template || "",
    keyOnly: c.keyOnly === true, active: active(c), disabledReason: c.active === false ? c.disabledReason || null : null,
    waiting: outbox.waiting(c.id),
    inbound: c.inKeyMask ? `${publicBase}/api/v1/connect/${c.inKeyMask}` : "",
    lastAt: iso(c.lastAt), lastStatus: c.lastStatus ?? null, fails: Number(c.fails) || 0, lastInboundAt: iso(c.lastInboundAt),
    recent: (c.recent || []).slice(0, 10).map((r) => ({ ...r, at: new Date(r.at).toISOString() })),
    mapped: Object.keys(c.mapping || {}).length,
  });

  function cleanConfig(b, preset, cur = {}) {
    const p = {};
    const mode = preset ? preset.mode : cur.mode;
    if (b.name !== undefined || !cur.name) p.name = String(b.name || (preset && preset.name) || "Коннектор").replace(/[<>]/g, "").trim().slice(0, 60);
    if (mode === "out" || mode === "both") {
      if (b.url !== undefined) {
        if (!b.url && mode === "both") p.url = "";
        else {
          const u = checkUrl(b.url, { allowHttp });
          if (typeof u === "string") throw new HttpError(400, u);
          p.url = u.toString();
        }
      }
      if (b.events !== undefined) {
        const ev = [...new Set((Array.isArray(b.events) ? b.events : []).map(String))].filter((e) => ALL_EVENTS[e]);
        p.events = ev;
      }
      if (b.auth !== undefined) p.auth = ["bearer", "header", "basic", "none", "sign"].includes(b.auth) ? b.auth : "sign";
      if (b.header !== undefined) {
        const h = String(b.header || "").trim();
        if (h && !/^[A-Za-z][A-Za-z0-9-]{1,40}$/.test(h)) throw new HttpError(400, "Имя заголовка — латиница, цифры и дефис");
        if (/^(host|content-length|content-type|connection|transfer-encoding)$/i.test(h)) throw new HttpError(400, "Этот заголовок задать нельзя");
        p.header = h;
      }
      if (b.credential !== undefined && b.credential !== null && String(b.credential) !== "") {
        const s = String(b.credential).trim();
        if (s.length > 500 || /[\r\n]/.test(s)) throw new HttpError(400, "Ключ слишком длинный или с переносами строк");
        p.credEnc = encrypt(s);
        p.credMask = `****${s.slice(-4)}`;
      }
      if (b.template !== undefined) {
        const t = String(b.template || "").trim();
        if (t) {
          if (t.length > 8000) throw new HttpError(400, "Шаблон больше 8 КБ");
          try { renderTemplate(t, SAMPLE_EVENT); } catch (e) { throw new HttpError(400, `Шаблон: ${e.message}`); }
        }
        p.template = t;
      }
    }
    if (mode === "in" || mode === "both") {
      if (b.accepts !== undefined) p.accepts = [...new Set((Array.isArray(b.accepts) ? b.accepts : []).map(String))].filter((k) => KINDS.includes(k));
      if (b.keyOnly !== undefined) p.keyOnly = b.keyOnly === true;
    }
    return p;
  }

  async function own(tid, id) {
    const snap = await col().doc(String(id || "")).get();
    if (!snap.exists || snap.data().tenantId !== tid || snap.data().deleted) throw new HttpError(404, "Коннектор не найден");
    return { id: snap.id, ...snap.data() };
  }

  function newInbound() {
    const key = randomToken(32);
    const secret = `csec_${randomToken(32)}`;
    return { key, secret, patch: { inKeyHash: sha(key), inKeyMask: `${key.slice(0, 6)}…`, inSecretEnc: encrypt(secret) } };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    const action = String(body.action || "list");
    const list = async () => (await col().where("tenantId", "==", tid).get()).docs
      .map((d) => ({ id: d.id, ...d.data() })).filter((c) => !c.deleted).map(out)
      .sort((a, b) => a.name.localeCompare(b.name, "ru"));

    if (action === "catalog") return sendJson(res, 200, { catalog: CATALOG, categories: CATEGORIES, events: ALL_EVENTS, kinds: KIND_NAMES, max: MAX_PER_TENANT });
    if (action === "list") return sendJson(res, 200, { connectors: await list(), max: MAX_PER_TENANT });
    if (action === "create") {
      const preset = presetOf(body.preset);
      if (!preset) throw new HttpError(400, "Выберите систему из каталога");
      const n = (await list()).length;
      if (n >= MAX_PER_TENANT) throw new HttpError(400, `Не больше ${MAX_PER_TENANT} коннекторов на заведение`);
      if (preset.mode === "api") throw new HttpError(400, "Эта система сама читает открытый API: создайте ключ в «Настройки» → «Открытый API»");
      const cfg = cleanConfig({ events: preset.events, accepts: preset.accepts, auth: preset.auth, keyOnly: preset.cat === "skud", ...(body.config || {}) }, preset);
      if (preset.mode === "out" && !cfg.url) throw new HttpError(400, "Укажите адрес, куда отправлять (https://…)");
      const doc = { tenantId: tid, preset: preset.id, mode: preset.mode, active: true, createdAt: Timestamp.fromMillis(now()), by: decoded.uid, auth: preset.auth, ...cfg };
      const signKey = `whsec_${randomToken(32)}`;
      doc.signEnc = encrypt(signKey);
      let inbound = null;
      if (preset.mode === "in" || preset.mode === "both") {
        const ni = newInbound();
        Object.assign(doc, ni.patch);
        inbound = { url: `${publicBase}/api/v1/connect/${ni.key}`, secret: ni.secret };
      }
      if (webhooks && webhooks.startFromNow && doc.events && doc.events.length) await webhooks.startFromNow(tid);
      const ref = await col().add(doc);
      await writeAuditLog({ tenantId: tid, actorId: decoded.uid, action: "connectorCreated", metadata: { connectorId: ref.id, preset: preset.id } }).catch(() => {});
      return sendJson(res, 200, { ok: true, id: ref.id, inbound, signingSecret: (preset.mode === "out" || preset.mode === "both") ? signKey : null, connectors: await list() });
    }
    const c = await own(tid, body.id);
    if (action === "update") {
      const patch = cleanConfig(body.config || {}, null, c);
      if (body.active !== undefined) { patch.active = body.active === true; if (patch.active) { patch.fails = 0; patch.disabledReason = null; runtime.delete(c.id); } }
      await col().doc(c.id).set({ ...patch, updatedAt: Timestamp.fromMillis(now()) }, { merge: true });
      return sendJson(res, 200, { ok: true, connectors: await list() });
    }
    if (action === "rotate") {
      if (!(c.mode === "in" || c.mode === "both")) throw new HttpError(400, "Этот коннектор ничего не принимает");
      const ni = newInbound();
      await col().doc(c.id).set(ni.patch, { merge: true });
      return sendJson(res, 200, { ok: true, inbound: { url: `${publicBase}/api/v1/connect/${ni.key}`, secret: ni.secret }, connectors: await list() });
    }
    if (action === "delete") {
      await col().doc(c.id).set({ deleted: true, active: false, inKeyHash: null, inKeyMask: null, deletedAt: Timestamp.fromMillis(now()) }, { merge: true });
      await writeAuditLog({ tenantId: tid, actorId: decoded.uid, action: "connectorDeleted", metadata: { connectorId: c.id, preset: c.preset } }).catch(() => {});
      return sendJson(res, 200, { ok: true, connectors: await list() });
    }
    if (action === "test") {
      if (!c.url) throw new HttpError(400, "У коннектора нет адреса отправки");
      conns.set(c.id, { ...(conns.get(c.id) || {}), ...c });
      const rec = await deliver(c, { id: `evt_${randomToken(20)}`, type: "ping", createdAt: new Date(now()).toISOString(), venueId: tid, data: { message: "Проверка связи из ZalPOS" } });
      return sendJson(res, 200, { ok: !!rec && rec.status >= 200 && rec.status < 300, result: rec });
    }
    if (action === "access") {
      const since = Timestamp.fromMillis(now() - 14 * 86400e3);
      const snap = await tenant(tid).collection("accessEvents").where("at", ">=", since).get();
      const rows = snap.docs.map((d) => d.data()).filter((e) => e.connectorId === c.id)
        .sort((a, b) => toMs(b.at) - toMs(a.at)).slice(0, 200)
        .map((e) => ({ at: iso(e.at), dir: e.dir, employeeId: e.employeeId || null, codeHash: e.codeHash, codeTail: e.codeTail, door: e.door || "" }));
      const unknown = [...new Map(rows.filter((r) => !r.employeeId).map((r) => [r.codeHash, { codeHash: r.codeHash, codeTail: r.codeTail, last: r.at }])).values()];
      return sendJson(res, 200, { ok: true, events: rows.slice(0, 100), unknown, mapping: c.mapping || {} });
    }
    if (action === "map") {
      const codeHash = String(body.codeHash || "");
      if (!/^[a-f0-9]{24}$/.test(codeHash)) throw new HttpError(400, "Нет такой карты");
      const emp = body.employeeId ? String(body.employeeId) : "";
      if (emp && !/^[A-Za-z0-9_-]{1,64}$/.test(emp)) throw new HttpError(400, "Нет такого сотрудника");
      if (emp && !(await tenant(tid).collection("employees").doc(emp).get()).exists) throw new HttpError(404, "Нет такого сотрудника");
      const mapping = { ...(c.mapping || {}) };
      if (emp) mapping[codeHash] = emp; else delete mapping[codeHash];
      if (Object.keys(mapping).length > 500) throw new HttpError(400, "Слишком много карт");
      // Поле целиком: «merge» дописал бы карты к прежним и не убрал отвязанную.
      await col().doc(c.id).update({ mapping });
      // Проходы этой карты за 30 дней — сразу на сотрудника.
      const snap = await tenant(tid).collection("accessEvents").where("codeHash", "==", codeHash).get();
      const batch = db().batch();
      let k = 0;
      for (const d of snap.docs.slice(0, 450)) { batch.set(d.ref, { employeeId: emp || null }, { merge: true }); k++; }
      if (k) await batch.commit();
      return sendJson(res, 200, { ok: true, updated: k });
    }
    if (action === "rooms") {
      const snap = await tenant(tid).collection("pmsRooms").get();
      return sendJson(res, 200, { ok: true, rooms: snap.docs.map((d) => d.data()).filter((r) => r.connectorId === c.id)
        .map((r) => ({ room: r.room, occupied: r.occupied === true, checkout: r.checkout || "", updatedAt: iso(r.updatedAt) }))
        .sort((a, b) => String(a.room).localeCompare(String(b.room), "ru", { numeric: true })) });
    }
    throw new HttpError(400, "Неизвестное действие");
  }

  return { handle, handleInbound, start, stop, tick, cleanupAccess, onEvent, queue, extraTenants, deliver, emitOwn, _conns: conns };
}

const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };

module.exports = { createConnectors, renderTemplate, parseSkud, parsePms, roomOf, EXTRA_EVENTS, KINDS, SAMPLE_EVENT };
