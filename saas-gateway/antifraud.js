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
// у каждого события — ссылка RTSP на запись с 7 секунд до события и две минуты после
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
      return { kind: "void", label: d.afterPrecheck ? "Отмена позиции после предчека" : "Отмена позиции", weight: (d.approvedBy ? 1 : 2) + (d.afterPrecheck ? 2 : 0), note: [d.item, d.reason].filter(Boolean).join(" · ") };
    case "order_item_removed":
      if (d.draft === true && d.afterPrecheck !== true) return null; // набор до отправки в цех
      return { kind: "removed", label: d.afterPrecheck ? "Удалена позиция после предчека" : "Удалена позиция", weight: d.afterPrecheck ? 3 : 1, note: [d.item, d.qty > 1 ? `×${d.qty}` : ""].filter(Boolean).join(" ") };
    case "discount_applied": {
      const pct = num(d.percent);
      if (pct < cfg.discountPct || d.card) return null;
      return { kind: "discount", label: `Скидка ${pct}% без карты`, weight: pct >= 30 ? 3 : 2, note: "" };
    }
    // Бонусы вручную: щедрость «своим» видна владельцу.
    case "bonus_adjusted":
      return d.add === true ? { kind: "bonus", label: "Бонусы гостю вручную", weight: num(a.amount) >= 1000 ? 3 : 1, note: "" } : null;
    // Чек, который уже отдали гостю до оплаты, вернули: деньги могли взять.
    case "bill_receipt_cancelled":
      return { kind: "refund", label: "Отменён кассовый чек до оплаты", weight: 3, note: "" };
    // Терминал связан с кассой, а карту провели способом без подтверждения.
    case "card_unconfirmed":
      return { kind: "card", label: "Карта мимо связанного терминала", weight: 2, note: "" };
    case "check_reopened":
      return { kind: "reopen", label: "Чек открыт заново", weight: 2, note: String(d.reason || "") };
    case "pin_bruteforce": {
      // Касса (lib/services/pin_guard.dart): 5+ неверных PIN подряд на устройстве.
      const where = { login: "вход в кассу", lock: "разблокировка", admin: "подтверждение администратором", perm: "подтверждение администратором" }[d.where] || "касса";
      return { kind: "pin", label: "Подбор PIN-кода", weight: 3, note: `${num(d.fails)} неверных подряд · ${where}` };
    }
    case "cart_cleared":
      // Касса: набранный заказ очищен без чека (Vision AI: PHANTOM_SALE).
      if (d.receipt === true || num(a.amount) <= 0) return null;
      return { kind: "cleared", label: "Заказ очищен без чека", weight: num(a.amount) > 300 && num(d.openSec) > 15 ? 4 : 2, note: `${num(d.items)} поз.` };
    case "drawer_opened":
      // Ящик открыт не продажей и не возвратом (Vision AI: CASH_DRAWER_OPENED_NO_SALE).
      return ["cash_sale", "refund", "change", "cash_in", "cash_out"].includes(String(d.reason)) ? null
        : { kind: "drawer", label: "Денежный ящик открыт без продажи", weight: 3, note: "" };
    case "timer_changed":
      if (d.reset === true) return { kind: "timer", label: "Таймер стола сброшен", weight: 3, note: "" };
      return num(d.minutes) < 0 ? { kind: "timer", label: "Время стола уменьшено", weight: 2, note: `${d.minutes} мин` } : null;
    default:
      return null;
  }
}

// ---------------------------------------------------------------- камеры
//
// Любая марка: у камеры хранится шаблон ссылки на запись (`pattern`) с
// метками {start:формат} и {end:формат}; его одинаково заполняют сервер
// (кабинет) и касса (lib/utils/camera_links.dart — те же форматы). Для
// популярных регистраторов шаблон собирается сам из адреса и канала
// (CAMERA_VENDORS), для любых других — свой шаблон (rtsp/http/https) из
// инструкции регистратора, а если ссылки на запись у марки нет — «только
// время»: касса и кабинет покажут камеру и точное время, запись ищут в
// программе регистратора. Логин и пароль в адресе не храним.
//
// Форматы времени (местное время заведения): hik 20261204T202900Z,
// dahua 2026_12_04_20_29_00, compact 20261204T202900, iso
// 2026-12-04T20:29:00, unix (секунды UTC), ru 04.12.2026 20:29:00, date
// 2026-12-04, time 20:29:00.

// Семейства — у кого есть ссылка на запись по времени. Марки ниже
// ссылаются на семейство (family) или показывают «только время» с
// подсказкой, где смотреть архив (app). Касса держит тот же список
// (kCameraVendors в lib/utils/camera_links.dart) — менять вместе.
const CAMERA_FAMILIES = {
  hikvision: { port: 554, pattern: "rtsp://{host}/Streaming/tracks/{channel}01?starttime={start:hik}&endtime={end:hik}" },
  dahua: { port: 554, pattern: "rtsp://{host}/cam/playback?channel={channel}&subtype=0&starttime={start:dahua}&endtime={end:dahua}" },
  uniview: { port: 554, pattern: "rtsp://{host}/c{channel}/b{start:unix}/e{end:unix}/replay/" },
  macroscop: { port: 8080, pattern: "http://{host}/mobile?channelid={channel}&mode=archive&starttime={start:ru}&isForward=true" },
};
// [id, подпись, семейство (или timeonly), где смотреть архив]
const CAMERA_BRANDS = [
  ["hikvision", "Hikvision, HiWatch, HiLook, Ezviz (регистратор)", "hikvision"],
  ["dahua", "Dahua, Imou, Amcrest, Lorex, EZ-IP, KBVision (регистратор)", "dahua"],
  ["uniview", "Uniview (UNV) и совместимые", "uniview"],
  ["macroscop", "Macroscop (сервер видеонаблюдения)", "macroscop"],
  ["rvi", "RVi (регистратор на Dahua)", "dahua"],
  ["ltv", "LTV (регистратор на Hikvision)", "hikvision"],
  ["annke", "Annke (регистратор на Hikvision)", "hikvision"],
  ["xiaomi", "Xiaomi, Mi, Yi, Imilab", "timeonly", "приложение Mi Home (Xiaomi Home)"],
  ["aqara", "Aqara", "timeonly", "приложение Aqara Home"],
  ["tapo", "TP-Link Tapo", "timeonly", "приложение Tapo"],
  ["vigi", "TP-Link VIGI", "timeonly", "приложение или регистратор VIGI"],
  ["reolink", "Reolink", "timeonly", "приложение Reolink"],
  ["ezviz-cloud", "Ezviz (облако, без регистратора)", "timeonly", "приложение EZVIZ"],
  ["imou-cloud", "Imou (облако, без регистратора)", "timeonly", "приложение Imou Life"],
  ["xmeye", "XMeye, iCSee, NetSurveillance (Falcon Eye, Satvision и др.)", "timeonly", "приложение XMEye или iCSee"],
  ["polyvision", "Polyvision", "timeonly", "программа регистратора Polyvision"],
  ["optimus", "Optimus", "timeonly", "программа регистратора Optimus"],
  ["novicam", "Novicam", "timeonly", "приложение или регистратор Novicam"],
  ["tantos", "Tantos", "timeonly", "программа регистратора Tantos"],
  ["space", "Space Technology", "timeonly", "программа регистратора"],
  ["beward", "Beward", "timeonly", "программа Beward"],
  ["tiandy", "Tiandy", "timeonly", "приложение или регистратор Tiandy"],
  ["hanwha", "Hanwha Vision (Wisenet, Samsung)", "timeonly", "программа Wisenet"],
  ["axis", "Axis", "timeonly", "программа видеонаблюдения"],
  ["bosch", "Bosch", "timeonly", "программа видеонаблюдения"],
  ["milesight", "Milesight", "timeonly", "регистратор или программа Milesight"],
  ["vivotek", "Vivotek", "timeonly", "программа видеонаблюдения"],
  ["trassir-local", "TRASSIR (свой сервер в заведении)", "timeonly", "клиент TRASSIR"],
  ["devline", "Линия (DevLine)", "timeonly", "программа «Линия»"],
  ["axxon", "Axxon / «Интеллект»", "timeonly", "клиент Axxon"],
  ["domination", "Domination", "timeonly", "клиент Domination"],
  ["rt-cloud", "Облако провайдера (Ростелеком, МТС, Билайн и др.)", "timeonly", "личный кабинет провайдера"],
  ["eufy", "Eufy, Arlo, Ring и другие облачные камеры", "timeonly", "приложение камеры"],
  ["onvif", "Любая камера с ONVIF", "timeonly", "программа регистратора"],
  ["template", "Другая марка — свой шаблон ссылки", "template"],
  ["timeonly", "Любая другая — показывать только время", "timeonly", "программа регистратора или приложение камеры"],
];
const CAMERA_VENDORS = Object.fromEntries(CAMERA_BRANDS.map(([id, label, family, app]) => [id, {
  label, family, ...(app ? { app } : {}),
  port: (CAMERA_FAMILIES[family] || {}).port || 0, pattern: (CAMERA_FAMILIES[family] || {}).pattern || "",
}]));
const FORMATS = ["hik", "dahua", "compact", "iso", "unix", "unixms", "ru", "date", "time"];
// Запись «момента»: с 7 секунд до события (преролл) и две минуты после.
const PREROLL_MS = 7000;
// Сколько секунд до события показывать в записи — выбирает заведение
// (Кабинет → «Команда» → «Антифрод и видеоконтроль»): 7, 10 или 15.
const PREROLLS = [7, 10, 15];
const cleanPreroll = (v) => (PREROLLS.includes(Number(v)) ? Number(v) : PREROLL_MS / 1000);
const AFTER_MS = 120000;

function localParts(t, tz) {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" })
    .formatToParts(new Date(t)).map((x) => [x.type, x.value]));
  return { y: p.year, m: p.month, d: p.day, h: p.hour === "24" ? "00" : p.hour, mi: p.minute, s: p.second };
}

/** Время в формате метки шаблона (местное время заведения). */
function fmtTime(t, fmt, tz) {
  if (fmt === "unix") return String(Math.floor(t / 1000)); // секунды UTC — пояс не нужен
  if (fmt === "unixms") return String(Math.floor(t)); // миллисекунды UTC (облака)
  const x = localParts(t, tz);
  switch (fmt) {
    case "dahua": return `${x.y}_${x.m}_${x.d}_${x.h}_${x.mi}_${x.s}`;
    case "compact": return `${x.y}${x.m}${x.d}T${x.h}${x.mi}${x.s}`;
    case "iso": return `${x.y}-${x.m}-${x.d}T${x.h}:${x.mi}:${x.s}`;
    case "ru": return encodeURIComponent(`${x.d}.${x.m}.${x.y} ${x.h}:${x.mi}:${x.s}`);
    case "date": return `${x.y}-${x.m}-${x.d}`;
    case "time": return `${x.h}:${x.mi}:${x.s}`;
    default: return `${x.y}${x.m}${x.d}T${x.h}${x.mi}${x.s}Z`; // hik
  }
}

/** Заполнить шаблон: запись с 7 секунд до события и две минуты после. */
function fillPattern(pattern, atMs, tz = "Europe/Moscow", prerollSec = PREROLL_MS / 1000) {
  if (!pattern) return "";
  const pre = cleanPreroll(prerollSec) * 1000;
  return pattern.replace(/\{(start|end)(?::([a-z]+))?\}/g, (_, which, fmt) => fmtTime(which === "start" ? atMs - pre : atMs + AFTER_MS, FORMATS.includes(fmt) ? fmt : "compact", tz));
}

const HOST_RE = /^[A-Za-z0-9.-]{1,253}(:\d{1,5})?$/;

/** Шаблон ссылки камеры: из марки, адреса и канала или свой. "" — только время. */
function patternOf(c) {
  const v = CAMERA_VENDORS[c.vendor] || CAMERA_VENDORS.hikvision;
  if (v.family === "timeonly") return "";
  if (v.family === "template") return c.template || "";
  const host = c.host.includes(":") || !v.port ? c.host : `${c.host}:${v.port}`;
  return v.pattern.replace("{host}", host).replace("{channel}", encodeURIComponent(c.channel));
}

function cameraLink(cam, atMs, tz = "Europe/Moscow", prerollSec) {
  const p = cam && (cam.pattern || (cam.provider && cam.provider !== "local" ? "" : patternOf(cam)));
  return fillPattern(String(p || "").replace(/\{camera\}/g, encodeURIComponent(String((cam && cam.cameraId) || ""))), atMs, tz, prerollSec);
}

/** Камеры из кабинета: без логина и пароля, только понятные адреса. */
function cleanCameras(list) {
  if (!Array.isArray(list)) return [];
  const out = [];
  for (const c of list.slice(0, 32)) {
    if (!c || typeof c !== "object") continue;
    const vendor = CAMERA_VENDORS[c.vendor] ? c.vendor : "hikvision";
    const name = String(c.name || "Камера").replace(/[<>"]/g, "").trim().slice(0, 40) || "Камера";
    let host = "";
    let template = "";
    if (vendor === "template") {
      template = String(c.template || "").trim().slice(0, 400);
      if (!/^(rtsp|rtsps|http|https):\/\/[^\s@/]+/i.test(template) || /[\s@<>"']/.test(template)) continue;
      // Метки — только известные; лишние {…} не пропускаем.
      const bad = (template.match(/\{[^}]*\}/g) || []).some((m) => !/^\{(start|end)(:(hik|dahua|compact|iso|unix|unixms|ru|date|time))?\}$/.test(m));
      if (bad) continue;
    } else {
      // У марок «только время» адрес в сети не обязателен (для поиска и
      // подсказки), у остальных без адреса ссылку не собрать.
      const optional = CAMERA_VENDORS[vendor].family === "timeonly";
      const raw = String(c.host || "").trim();
      if (/\s|\.\./.test(raw)) { if (optional) host = ""; else continue; }
      else {
        host = raw.replace(/^[a-z]+:\/\//i, "").replace(/^[^@]*@/, "").replace(/\/.*$/, "");
        if (!HOST_RE.test(host)) { if (optional) host = ""; else continue; }
      }
    }
    const channel = String(c.channel == null ? "1" : c.channel).trim().slice(0, 64);
    if (!/^[A-Za-z0-9{}-]{1,64}$/.test(channel)) continue;
    const cam = { name, vendor, ...(host ? { host } : {}), channel, ...(template ? { template } : {}) };
    cam.pattern = patternOf(cam);
    out.push(cam);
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
  // Камеры — общая база с Vision AI (vision.js): облачные камеры не теряются,
  // сохранение — только с галочкой 152-ФЗ. Без него — прежние локальные камеры.
  const cleanCams = deps.cleanCams || cleanCameras;
  const camerasApi = deps.camerasApi || null;
  const { Timestamp } = admin.firestore;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const cfgRef = (tid) => tenant(tid).collection("antifraudSettings").doc("main");

  async function settingsOf(tid) {
    const d = (await cfgRef(tid).get()).data() || {};
    return {
      alerts: d.alerts !== false,
      discountPct: Math.max(5, Math.min(100, Math.round(num(d.discountPct) || DEFAULTS.discountPct))),
      payoutNoComment: d.payoutNoComment !== false,
      cameras: cleanCams(d.cameras),
      prerollSec: cleanPreroll((d.vision || {}).prerollSec),
      vendors: Object.entries(CAMERA_VENDORS).map(([id, v]) => ({ id, label: v.label, family: v.family, ...(v.app ? { app: v.app } : {}) })),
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
      i.cameras = cfg.cameras.map((c) => ({ name: c.name, url: cameraLink(c, i.at, tz, cfg.prerollSec) }));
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
    const action = String(body.action || "summary");
    // Камеры правят и с кассы (Админ → «Камеры», вход в админку — по PIN
    // администратора): касса — устройство-сотрудник. Только список камер,
    // без сводки по людям; каждое изменение — в журнал действий.
    if ((action === "cameras" || action === "saveCameras") && camerasApi) {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
      return sendJson(res, 200, await camerasApi(tid, req, decoded, action === "saveCameras" ? body : null));
    }
    if (action === "cameras" || action === "saveCameras") {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
      if (action === "saveCameras") {
        if (!Array.isArray(body.cameras)) throw new HttpError(400, "Нет списка камер");
        const cams = cleanCameras(body.cameras);
        if (cams.length < Math.min(body.cameras.length, 32)) {
          throw new HttpError(400, "Камера не сохранена: проверьте адрес (без логина и пароля), канал или шаблон ссылки");
        }
        await cfgRef(tid).set({ cameras: cams }, { merge: true });
        await tenant(tid).collection("meta").doc("cameras").set({ cameras: cams.map((c) => ({ name: c.name, pattern: c.pattern })) }, { merge: true });
        const who = String(body.employeeName || "").replace(/[<>"]/g, "").trim().slice(0, 40) || "Касса";
        await tenant(tid).collection("auditLog").add({
          action: "cameras_changed", employeeName: who, sessionId: "", tableName: "", amount: 0,
          details: { count: cams.length, names: cams.map((c) => c.name).slice(0, 32) }, createdAt: Timestamp.fromMillis(now()),
        });
      }
      const cfg = await settingsOf(tid);
      return sendJson(res, 200, { cameras: cfg.cameras, vendors: cfg.vendors });
    }
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    if (action === "settings") {
      const s = body.settings || {};
      await cfgRef(tid).set({
        alerts: s.alerts !== false,
        discountPct: Math.max(5, Math.min(100, Math.round(num(s.discountPct) || DEFAULTS.discountPct))),
        payoutNoComment: s.payoutNoComment !== false,
      }, { merge: true });
      // Камеры из этой карточки — через общую базу (галочка 152-ФЗ, облака).
      if (Array.isArray(s.cameras)) {
        if (camerasApi) {
          await camerasApi(tid, req, decoded, { ...body, cameras: s.cameras, employeeName: "Кабинет" });
        } else {
          await cfgRef(tid).set({ cameras: cleanCameras(s.cameras) }, { merge: true });
          // Касса (журнал действий) открывает запись сама — ей нужен только шаблон.
          await tenant(tid).collection("meta").doc("cameras").set({
            cameras: cleanCameras(s.cameras).map((c) => ({ name: c.name, pattern: c.pattern })),
          }, { merge: true });
        }
      }
    } else if (action !== "summary") {
      throw new HttpError(400, "Неизвестное действие");
    }
    const days = [1, 7, 30].includes(Number(body.days)) ? Number(body.days) : 7;
    sendJson(res, 200, await report(tid, days));
  }

  return { handle, report, checkTenant, runAll, settingsOf };
}

module.exports = { createAntifraud, analyze, classify, cameraLink, cleanCameras, fillPattern, patternOf, CAMERA_VENDORS, CAMERA_BRANDS, alertText, DEFAULTS, PREROLL_MS, PREROLLS, cleanPreroll, FORMATS };
