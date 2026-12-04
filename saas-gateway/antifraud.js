"use strict";
// Антифрод (Кабинет · «Команда» → «Подозрительные действия»).
//
// Собирает из журнала кассы (tenants/{t}/auditLog), смен (shifts) и
// наличных (cashOps) то, на чём теряют деньги: отмены позиций, «закрыт без
// оплаты», большие скидки без карты, возвраты, чек открыт заново, правка
// таймера, выплаты из кассы без комментария, недостача при закрытии смены.
// У каждого события — вес; по сотрудникам — сумма весов и число событий,
// повторы одного вида за день у одного человека — отдельный флаг.
//
// Камеры: запись остаётся в заведении (регистратор/камеры в его сети, наружу
// видео не уходит — 152-ФЗ). Владелец вписывает адрес регистратора и канал;
// у каждого события — ссылка RTSP на запись с минуты до события и две после
// (Hikvision, Dahua или свой шаблон), открывается в VLC/программе
// регистратора внутри сети заведения. Пароль камеры не храним.
//
// Новые важные события (вес ≥ 3) — раз в час владельцу в бот, без имён.
// Настройки — tenants/{t}/antifraudSettings/main (закрыто правилами, пишет сервер).

const DAY = 86400000;
const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const r2 = (x) => Math.round(num(x) * 100) / 100;
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : t instanceof Date ? t.getTime() : num(t));
const pad = (n) => String(n).padStart(2, "0");
const DEFAULTS = { alerts: true, discountPct: 15, payoutNoComment: true, cameras: [] };

/** Событие журнала → {kind, label, weight, note}. null — не подозрительно. */
function classify(a, cfg = DEFAULTS) {
  const d = a.details && typeof a.details === "object" ? a.details : {};
  switch (a.action) {
    case "closed_without_payment":
      return { kind: "nopay", label: "Закрыт без оплаты", weight: 4, note: String(d.reason || "") };
    case "refund":
      return { kind: "refund", label: "Возврат чека", weight: 3, note: String(d.reason || "") };
    case "order_item_voided":
      return { kind: "void", label: "Отмена позиции", weight: d.approvedBy ? 1 : 2, note: [d.item, d.reason].filter(Boolean).join(" · ") };
    case "order_item_removed":
      return { kind: "removed", label: "Удалена позиция", weight: 1, note: [d.item, d.qty > 1 ? `×${d.qty}` : ""].filter(Boolean).join(" ") };
    case "discount_applied": {
      const pct = num(d.percent);
      if (pct < cfg.discountPct || d.card) return null;
      return { kind: "discount", label: `Скидка ${pct}% без карты`, weight: pct >= 30 ? 3 : 2, note: "" };
    }
    case "check_reopened":
      return { kind: "reopen", label: "Чек открыт заново", weight: 2, note: String(d.reason || "") };
    case "timer_changed":
      return num(d.minutes) < 0 ? { kind: "timer", label: "Время стола уменьшено", weight: 2, note: `${d.minutes} мин` } : null;
    default:
      return null;
  }
}

/** Ссылка RTSP на запись камеры с (at − 60 с) до (at + 120 с) по времени заведения. */
function cameraLink(cam, atMs, tz = "Europe/Moscow") {
  if (!cam || !cam.host) return "";
  const host = String(cam.host).replace(/^rtsp:\/\//i, "").replace(/[/\s].*$/, "");
  if (!/^[A-Za-z0-9.-]{1,253}(:\d{1,5})?$/.test(host)) return "";
  const ch = Math.max(1, Math.min(64, Math.round(num(cam.channel) || 1)));
  const local = (t) => {
    const p = Object.fromEntries(new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" })
      .formatToParts(new Date(t)).map((x) => [x.type, x.value]));
    return { y: p.year, m: p.month, d: p.day, h: p.hour, mi: p.minute, s: p.second };
  };
  const a = local(atMs - 60000);
  const b = local(atMs + 120000);
  const withPort = host.includes(":") ? host : `${host}:554`;
  if (cam.vendor === "dahua") {
    const f = (x) => `${x.y}_${x.m}_${x.d}_${x.h}_${x.mi}_${x.s}`;
    return `rtsp://${withPort}/cam/playback?channel=${ch}&subtype=0&starttime=${f(a)}&endtime=${f(b)}`;
  }
  if (cam.vendor === "template" && typeof cam.template === "string") {
    const f = (x) => `${x.y}${x.m}${x.d}T${x.h}${x.mi}${x.s}`;
    const t = cam.template.slice(0, 300);
    if (!/^rtsp:\/\//i.test(t) || /@/.test(t)) return "";
    return t.replace(/\{start\}/g, f(a)).replace(/\{end\}/g, f(b)).replace(/\{channel\}/g, String(ch));
  }
  // Hikvision: время регистратора (местное) с буквой Z — так понимают его прошивки.
  const f = (x) => `${x.y}${x.m}${x.d}T${x.h}${x.mi}${x.s}Z`;
  return `rtsp://${withPort}/Streaming/tracks/${ch}01?starttime=${f(a)}&endtime=${f(b)}`;
}

function cleanCameras(list) {
  if (!Array.isArray(list)) return [];
  const out = [];
  for (const c of list.slice(0, 16)) {
    if (!c || typeof c !== "object") continue;
    const raw = String(c.host || "").trim();
    if (/\s|\.\./.test(raw)) continue;
    const host = raw.replace(/^rtsp:\/\//i, "").replace(/^[^@]*@/, "").replace(/\/.*$/, "");
    if (!/^[A-Za-z0-9.-]{1,253}(:\d{1,5})?$/.test(host)) continue;
    const vendor = ["hikvision", "dahua", "template"].includes(c.vendor) ? c.vendor : "hikvision";
    let template = "";
    if (vendor === "template") {
      template = String(c.template || "").trim().slice(0, 300);
      if (!/^rtsp:\/\//i.test(template) || /@/.test(template)) continue;
    }
    out.push({ name: String(c.name || "Камера").replace(/[<>]/g, "").trim().slice(0, 40) || "Камера", host, vendor,
      channel: Math.max(1, Math.min(64, Math.round(num(c.channel) || 1))), ...(template ? { template } : {}) });
  }
  return out;
}

/**
 * Свод за период. logs — строки auditLog, shifts — смены кассы, ops — cashOps.
 * Возвращает { incidents (новые сверху), people [{who, score, count, kinds}], totals }.
 */
function analyze({ logs = [], shifts = [], ops = [], cfg = DEFAULTS, from = 0, to = Infinity, tz = "Europe/Moscow" }) {
  const incidents = [];
  for (const a of logs) {
    const at = ms(a.createdAt);
    if (!(at >= from && at < to)) continue;
    const c = classify(a, cfg);
    if (!c) continue;
    incidents.push({ at, ...c, who: String(a.employeeName || ""), table: String(a.tableName || "").slice(0, 40), amount: r2(a.amount), sessionId: String(a.sessionId || "") });
  }
  for (const sh of shifts) {
    const at = ms(sh.closedAt);
    if (!(at >= from && at < to) || typeof sh.closingExpectedCash !== "number" || typeof sh.closingCountedCash !== "number") continue;
    const diff = r2(sh.closingCountedCash - sh.closingExpectedCash);
    if (diff <= -100) {
      incidents.push({ at, kind: "shortage", label: "Недостача при закрытии смены", weight: diff <= -1000 ? 4 : 3, note: sh.zNumber ? `Z-отчёт №${sh.zNumber}` : "",
        who: String(sh.closedBy || ""), table: "", amount: -diff, sessionId: "" });
    }
  }
  if (cfg.payoutNoComment !== false) {
    for (const o of ops) {
      const at = ms(o.createdAt);
      if (!(at >= from && at < to) || o.cancelled === true || o.type !== "payout" || String(o.comment || "").trim().length >= 3) continue;
      incidents.push({ at, kind: "payout", label: "Выплата из кассы без комментария", weight: 2, note: "",
        who: o.employeeId ? `staff:${o.employeeId}` : String(o.employeeName || ""), table: "", amount: r2(o.amount), sessionId: "" });
    }
  }
  incidents.sort((a, b) => b.at - a.at);
  // Повторы: 3+ события одного вида у одного человека за сутки — ещё +2 к последнему.
  const dayKey = (t) => new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(t));
  const runs = new Map();
  for (const i of incidents) {
    const k = `${i.who}|${i.kind}|${dayKey(i.at)}`;
    runs.set(k, (runs.get(k) || []).concat(i));
  }
  for (const list of runs.values()) {
    if (list.length >= 3 && list[0].who) {
      list[0].repeat = list.length;
      list[0].weight += 2;
    }
  }
  const people = new Map();
  for (const i of incidents) {
    const key = i.who || "—";
    const p = people.get(key) || { who: key, score: 0, count: 0, amount: 0, kinds: {} };
    p.score += i.weight;
    p.count += 1;
    p.amount = r2(p.amount + (i.amount || 0));
    p.kinds[i.kind] = (p.kinds[i.kind] || 0) + 1;
    people.set(key, p);
  }
  const amountOf = (k) => r2(incidents.filter((i) => i.kind === k).reduce((s, i) => s + (i.amount || 0), 0));
  return {
    incidents: incidents.slice(0, 300),
    people: [...people.values()].sort((a, b) => b.score - a.score),
    totals: {
      count: incidents.length, high: incidents.filter((i) => i.weight >= 3).length,
      nopay: amountOf("nopay"), refund: amountOf("refund"), void: amountOf("void"), shortage: amountOf("shortage"), payout: amountOf("payout"),
    },
  };
}

function alertText(list, { venue = "Заведение", tz = "Europe/Moscow" } = {}) {
  if (!list.length) return "";
  const hm = (t) => new Intl.DateTimeFormat("ru-RU", { timeZone: tz, hour: "2-digit", minute: "2-digit" }).format(new Date(t));
  const rub = (v) => `${Math.round(v).toLocaleString("ru-RU")} ₽`;
  const lines = list.slice(0, 8).map((i) => `• ${hm(i.at)} ${i.label}${i.table ? ` · ${i.table}` : ""}${i.amount ? ` · ${rub(i.amount)}` : ""}${i.repeat ? ` · ${i.repeat}-й раз за день` : ""}`);
  if (list.length > 8) lines.push(`…и ещё ${list.length - 8}`);
  return `🕵️ ${venue}: подозрительные действия на кассе\n${lines.join("\n")}\nКто и записи камер — в кабинете: «Команда» → «Подозрительные действия».`;
}

function createAntifraud(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, ownerAlert = async () => false, now = () => Date.now() } = deps;
  const { Timestamp } = admin.firestore;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const cfgRef = (tid) => tenant(tid).collection("antifraudSettings").doc("main");

  async function settingsOf(tid) {
    const d = (await cfgRef(tid).get()).data() || {};
    return {
      alerts: d.alerts !== false,
      discountPct: Math.max(5, Math.min(100, Math.round(num(d.discountPct) || DEFAULTS.discountPct))),
      payoutNoComment: d.payoutNoComment !== false,
      cameras: cleanCameras(d.cameras),
    };
  }

  async function tzOf(tid) {
    const g = await tenant(tid).collection("settings").doc("general").get().catch(() => null);
    const t = await tenant(tid).get();
    const tz = String((g && g.exists && g.data().timezone) || (t.data() || {}).timezone || "Europe/Moscow");
    try { new Intl.DateTimeFormat("ru", { timeZone: tz }); return tz; } catch (_) { return "Europe/Moscow"; }
  }

  async function load(tid, from) {
    const ts = Timestamp.fromMillis(from);
    const [logs, shifts, ops] = await Promise.all([
      tenant(tid).collection("auditLog").where("createdAt", ">=", ts).get(),
      tenant(tid).collection("shifts").where("closedAt", ">=", ts).get(),
      tenant(tid).collection("cashOps").where("createdAt", ">=", ts).get(),
    ]);
    const rows = (s) => s.docs.map((d) => d.data() || {});
    return { logs: rows(logs), shifts: rows(shifts), ops: rows(ops) };
  }

  async function report(tid, days) {
    const t = now();
    const from = t - days * DAY;
    const [cfg, tz, data] = await Promise.all([settingsOf(tid), tzOf(tid), load(tid, from)]);
    const res = analyze({ ...data, cfg, from, to: t + 1, tz });
    for (const i of res.incidents) {
      i.cameras = cfg.cameras.map((c) => ({ name: c.name, url: cameraLink(c, i.at, tz) })).filter((c) => c.url);
    }
    return { days, tz, settings: cfg, ...res };
  }

  /** Раз в час: важные события (вес ≥ 3) за последние 12 ч, о которых ещё не
   *  сообщали, — владельцу в бот. Помним ключи сообщённых: запись, пришедшая
   *  с кассы позже (была без связи), тоже попадёт в сигнал, но один раз. */
  async function checkTenant(tid, { venue } = {}) {
    const cfg = await settingsOf(tid);
    if (!cfg.alerts) return 0;
    const st = (await cfgRef(tid).get()).data() || {};
    const t = now();
    const since = t - 12 * 3600 * 1000;
    const tz = await tzOf(tid);
    const res = analyze({ ...(await load(tid, since - DAY)), cfg, from: since, to: t + 1, tz });
    const keyOf = (i) => `${i.at}|${i.kind}|${i.who}`;
    const seen = new Set(Array.isArray(st.alerted) ? st.alerted : []);
    const fresh = res.incidents.filter((i) => i.weight >= 3 && !seen.has(keyOf(i)));
    if (!fresh.length) return 0;
    const keep = [...fresh.map(keyOf), ...seen].filter((k) => Number(k.split("|")[0]) >= since).slice(0, 500);
    await cfgRef(tid).set({ alerted: keep, lastAlertAt: t }, { merge: true });
    await ownerAlert(tid, alertText(fresh, { venue, tz }));
    return fresh.length;
  }

  async function runAll() {
    const snap = await db().collection("tenants").where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const d of snap.docs) {
      const t = d.data() || {};
      if (t.demo === true || t.isDemo === true) continue;
      try { n += await checkTenant(d.id, { venue: t.name || "Заведение" }); } catch (e) { console.error(`antifraud ${d.id}:`, e.message || e); }
    }
    return n;
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    const action = String(body.action || "summary");
    if (action === "settings") {
      const s = body.settings || {};
      await cfgRef(tid).set({
        alerts: s.alerts !== false,
        discountPct: Math.max(5, Math.min(100, Math.round(num(s.discountPct) || DEFAULTS.discountPct))),
        payoutNoComment: s.payoutNoComment !== false,
        cameras: cleanCameras(s.cameras),
      }, { merge: true });
    } else if (action !== "summary") {
      throw new HttpError(400, "Неизвестное действие");
    }
    const days = [1, 7, 30].includes(Number(body.days)) ? Number(body.days) : 7;
    sendJson(res, 200, await report(tid, days));
  }

  return { handle, report, checkTenant, runAll, settingsOf };
}

module.exports = { createAntifraud, analyze, classify, cameraLink, cleanCameras, alertText, DEFAULTS };
