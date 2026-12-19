"use strict";
// ZalPOS Vision AI — событийный видеоконтроль кассы без видео на наших серверах.
//
// Главное правило (152-ФЗ): ZalPOS не принимает, не проксирует, не декодирует
// и не хранит видео, RTSP-потоки, кадры и биометрию. Сервер работает только с
// текстом: событиями кассы (журнал действий tenants/{t}/auditLog), событиями
// умных камер заведения (JSON на /api/v1/vision/inbound/<ключ>) и ссылками на
// архив в облаке/регистраторе заведения. Смотрит запись сам владелец — в своём
// облаке (Ivideon, Trassir) или программе регистратора.
//
// Состав:
//  • FraudScoringEngine — scoreAudit(): строка журнала кассы → событие с
//    кодом, оценкой риска 0–100 и важностью (8 правил, см. CODES);
//    serialVoids() — серия отмен у сотрудника за смену; overstays() — стол
//    сидит после оплаченного времени без нового заказа; drawerMotion() —
//    движение у денежного ящика без наличного чека (±10 с).
//  • Хранилище событий — tenants/{t}/fraudEvents/{ключ}: id = ключ
//    идемпотентности (повтор с кассы после пропажи связи не задваивает),
//    occurred_at_utc — время на кассе в момент нажатия (не время доставки).
//  • VisionDispatchWorker — tick(): pending → Telegram/MAX/почта/облако
//    заведения с повтором 30 с · 2^n (до 1 ч, 8 попыток), без имён в сообщении.
//  • InboundCameraController — handleInbound(): подпись HMAC-SHA256,
//    только JSON ≤16 КБ, никаких файлов и картинок (415).
//  • ProviderDiscoveryService — discover(): список камер по токену Ivideon или
//    по логину сервера TRASSIR (SDK: /login → /channels → /health).
//  • Ссылки «Смотреть момент»: с прероллом −7 секунд, местное время заведения.
//
// Настройки — в общей карточке камер tenants/{t}/antifraudSettings/main (те же,
// что «Камеры» в кассе и в кабинете): cameras[] + vision{}; ключи облаков и
// секрет подписи — только шифром AES-256-GCM (ключ сервера), наружу — маска.
// Коллекции fraudEvents, visionKeys, visionTenants закрыты правилами — пишет и
// читает только сервер.

const crypto = require("crypto");
const http = require("http");
const https = require("https");
const { cleanCameras, fillPattern, CAMERA_VENDORS, cleanPreroll, PREROLLS } = require("./antifraud");
const { resolvePublic, checkUrl, sign, post: postSigned } = require("./webhooks");

const PREROLL_MS = 7000;
// Версия схемы настроек Vision (см. migrate): /health показывает её после переноса.
const VISION_SCHEMA = 1;
const AFTER_MS = 120000;
const DAY = 86400000;
const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const r2 = (x) => Math.round(num(x) * 100) / 100;
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : t instanceof Date ? t.getTime() : num(t));
const clip = (s, n) => String(s == null ? "" : s).replace(/[<>"\u0000-\u001f]/g, " ").replace(/\s+/g, " ").trim().slice(0, n);

/** 8 правил. Оценка и важность — по заданию; пороги — в настройках правил. */
const CODES = {
  PHANTOM_SALE: { score: 95, severity: "CRITICAL", label: "Фантомная продажа: заказ очищен без чека" },
  ITEM_REMOVED_AFTER_PRECHECK: { score: 90, severity: "CRITICAL", label: "Позиция убрана после предчека" },
  UNREGISTERED_DRAWER_MOTION: { score: 90, severity: "CRITICAL", label: "Движение у денежного ящика без наличного чека" },
  CASH_DRAWER_OPENED_NO_SALE: { score: 85, severity: "HIGH", label: "Денежный ящик открыт без продажи" },
  TABLE_TIMER_MANIPULATION: { score: 85, severity: "HIGH", label: "Таймер стола: сброс, уменьшение или пересидка" },
  SERIAL_VOID_CASHIER: { score: 80, severity: "HIGH", label: "Серия отмен у сотрудника за смену" },
  MANUAL_DISCOUNT_ABUSE: { score: 75, severity: "HIGH", label: "Ручная скидка выше порога без карты гостя" },
  RECEIPT_SUBTITLES_STREAM: { score: 0, severity: "INFO", label: "Титры чека для видео" },
};
const SEVERITIES = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "INFO"];
const PROVIDERS = {
  local: "Регистратор в заведении (ссылки RTSP/HTTP по шаблону)",
  ivideon: "Ivideon (облако)",
  trassir_cloud: "TRASSIR (сервер или TRASSIR Cloud)",
  custom_cloud: "Другое облако — ссылки по шаблону",
  webhook_only: "Только события от умных камер (вебхук)",
};
const CLOUD_HOME = { ivideon: "https://my.ivideon.com/", trassir_cloud: "", custom_cloud: "", webhook_only: "", local: "" };

const RULE_DEFAULTS = {
  phantomMinRub: 300, phantomMinSec: 15, discountPct: 15, serialCount: 3, serialPct: 5,
  overstayMin: 15, motionWindowSec: 10, alertMinScore: 75, subtitles: false,
};
function cleanRules(r = {}) {
  const clamp = (v, lo, hi, d) => {
    const n = Number(v);
    return Number.isFinite(n) ? Math.max(lo, Math.min(hi, n)) : d;
  };
  return {
    phantomMinRub: clamp(r.phantomMinRub, 0, 1e6, RULE_DEFAULTS.phantomMinRub),
    phantomMinSec: clamp(r.phantomMinSec, 0, 3600, RULE_DEFAULTS.phantomMinSec),
    discountPct: clamp(r.discountPct, 1, 100, RULE_DEFAULTS.discountPct),
    serialCount: Math.round(clamp(r.serialCount, 1, 100, RULE_DEFAULTS.serialCount)),
    serialPct: clamp(r.serialPct, 0.5, 100, RULE_DEFAULTS.serialPct),
    overstayMin: Math.round(clamp(r.overstayMin, 1, 240, RULE_DEFAULTS.overstayMin)),
    motionWindowSec: Math.round(clamp(r.motionWindowSec, 3, 120, RULE_DEFAULTS.motionWindowSec)),
    alertMinScore: Math.round(clamp(r.alertMinScore, 0, 100, RULE_DEFAULTS.alertMinScore)),
    subtitles: r.subtitles === true,
  };
}
function cleanChannels(c = {}) {
  const email = String(c.email || "").trim().toLowerCase().slice(0, 120);
  return {
    telegram: c.telegram !== false,
    max: c.max !== false,
    email: /^[^\s@<>"]+@[^\s@<>"]+\.[a-zа-я]{2,}$/i.test(email) ? email : "",
    cloud: c.cloud === true,
  };
}

// ---------------------------------------------------------------- движок оценки

/** Время события: на кассе — время нажатия (occurredAt), иначе createdAt. */
function occurredOf(a) {
  return ms(a.occurredAt) || ms(a.createdAt);
}

/**
 * Строка журнала кассы → событие {code, impact, details} или null.
 * Правила 1–5 из задания; 6–8 считаются по группам (serialVoids, drawerMotion,
 * subtitles), потому что смотрят на несколько событий сразу.
 */
function scoreAudit(a, rules = RULE_DEFAULTS) {
  const d = a && a.details && typeof a.details === "object" ? a.details : {};
  const amount = r2(a.amount);
  switch (a && a.action) {
    case "cart_cleared":
      // Заказ набран, держался дольше порога и очищен без чека.
      if (d.receipt === true) return null;
      if (amount > rules.phantomMinRub && num(d.openSec) > rules.phantomMinSec) {
        return { code: "PHANTOM_SALE", impact: amount, details: { items: num(d.items), openSec: Math.round(num(d.openSec)), how: clip(d.how, 40) } };
      }
      return null;
    case "order_item_removed":
    case "order_item_voided":
      if (d.afterPrecheck !== true) return null;
      return { code: "ITEM_REMOVED_AFTER_PRECHECK", impact: amount, details: { item: clip(d.item, 80), qty: num(d.qty) || 1, approved: !!d.approvedBy } };
    case "drawer_opened": {
      const reason = String(d.reason || "");
      if (["cash_sale", "refund", "change", "cash_in", "cash_out"].includes(reason)) return null;
      return { code: "CASH_DRAWER_OPENED_NO_SALE", impact: 0, details: { reason: reason || "manual" } };
    }
    case "timer_changed":
      if (num(d.minutes) < 0 || d.reset === true) {
        return { code: "TABLE_TIMER_MANIPULATION", impact: amount, details: { minutes: num(d.minutes), reset: d.reset === true } };
      }
      return null;
    case "discount_applied": {
      const pct = num(d.percent);
      if (pct > rules.discountPct && !d.card) {
        return { code: "MANUAL_DISCOUNT_ABUSE", impact: amount, details: { percent: pct } };
      }
      return null;
    }
    default:
      return null;
  }
}

/** Отмены и возвраты, по которым считается серия (правило 6). */
const VOID_ACTIONS = new Set(["order_item_voided", "order_item_removed", "refund", "closed_without_payment", "cart_cleared"]);

/**
 * Серия отмен за смену: у сотрудника больше rules.serialCount отмен или их
 * сумма больше rules.serialPct % выручки смены. → [{employee, count, sum, pct}]
 */
function serialVoids(logs, revenue, rules = RULE_DEFAULTS) {
  const by = new Map();
  for (const a of logs) {
    if (!VOID_ACTIONS.has(a.action)) continue;
    const who = String(a.employeeId || a.employeeName || "").slice(0, 80);
    if (!who) continue;
    const p = by.get(who) || { employee: who, count: 0, sum: 0, at: 0 };
    p.count += 1;
    p.sum = r2(p.sum + num(a.amount));
    p.at = Math.max(p.at, occurredOf(a));
    by.set(who, p);
  }
  const out = [];
  for (const p of by.values()) {
    const pct = revenue > 0 ? r2((p.sum / revenue) * 100) : 0;
    // «Серия» — хотя бы две отмены: одна крупная — отдельным правилом (фантом, после предчека).
    if (p.count > rules.serialCount || (p.count >= 2 && revenue > 0 && pct > rules.serialPct)) out.push({ ...p, pct });
  }
  return out;
}

/**
 * Пересидка: открытый чек, оплаченное время (plannedEnd) кончилось больше
 * rules.overstayMin минут назад, а нового заказа после него не было.
 */
function overstays(sessions, now, rules = RULE_DEFAULTS) {
  const out = [];
  for (const s of sessions) {
    if (s.status !== "active" || s.orderType === "delivery" || s.orderType === "takeaway" || s.training === true) continue;
    const end = ms(s.plannedEnd);
    if (!end || now - end <= rules.overstayMin * 60000) continue;
    const items = Array.isArray(s.orderItems) ? s.orderItems : [];
    const newer = items.some((i) => num(i && i.since) > end);
    if (newer) continue;
    out.push({ id: s.id, table: clip(s.tableName, 40), plannedEnd: end, overMin: Math.round((now - end) / 60000) });
  }
  return out;
}

/**
 * Движение у ящика (правило 7): есть ли в окне ±rules.motionWindowSec наличный
 * чек, наличная операция или ящик открыт продажей.
 */
function cashNear(at, { sessions = [], ops = [], logs = [] }, rules = RULE_DEFAULTS) {
  const w = rules.motionWindowSec * 1000;
  const near = (t) => t && Math.abs(t - at) <= w;
  if (sessions.some((s) => s.status === "closed" && num(s.paymentCash) > 0 && near(ms(s.closedAt)))) return true;
  if (ops.some((o) => o.cancelled !== true && near(ms(o.createdAt)))) return true;
  return logs.some((a) => a.action === "drawer_opened" && ["cash_sale", "refund", "change", "cash_in", "cash_out"].includes(String((a.details || {}).reason)) && near(occurredOf(a)));
}

// ---------------------------------------------------------------- «Матрица сговора»

/**
 * ShiftCollusionAnalytics: пары сотрудников, которые работали вместе (личные
 * смены пересекались), и как часто в их общие часы случались инциденты.
 * Норма заведения — инцидентов в час, пока работает хоть кто-то. Пара
 * подозрительна, если её частота ≥ ratio (2,5) × нормы, инцидентов ≥ 3 и
 * вместе отработано ≥ 2 ч. events — [{at}], shifts — [{employee, from, to}].
 */
function collusion(events, shifts, { ratio = 2.5, minIncidents = 3, minHours = 2 } = {}) {
  const sh = shifts.filter((x) => x.employee && x.to > x.from);
  // Часы работы заведения: объединение всех смен.
  const iv = sh.map((x) => [x.from, x.to]).sort((a, b) => a[0] - b[0]);
  let covered = 0;
  let cur = null;
  for (const [a, b] of iv) {
    if (!cur || a > cur[1]) { if (cur) covered += cur[1] - cur[0]; cur = [a, b]; } else cur[1] = Math.max(cur[1], b);
  }
  if (cur) covered += cur[1] - cur[0];
  const onShift = (t) => sh.filter((x) => t >= x.from && t <= x.to);
  const inWork = events.filter((e) => onShift(e.at).length);
  const norm = covered > 0 ? inWork.length / (covered / 3600000) : 0;
  const pairs = new Map();
  const key = (a, b) => (a < b ? `${a}|${b}` : `${b}|${a}`);
  for (let i = 0; i < sh.length; i++) {
    for (let j = i + 1; j < sh.length; j++) {
      const A = sh[i];
      const B = sh[j];
      if (A.employee === B.employee) continue;
      const from = Math.max(A.from, B.from);
      const to = Math.min(A.to, B.to);
      if (to <= from) continue;
      const k = key(A.employee, B.employee);
      const p = pairs.get(k) || { a: A.employee < B.employee ? A.employee : B.employee, b: A.employee < B.employee ? B.employee : A.employee, ms: 0, windows: [] };
      p.ms += to - from;
      p.windows.push([from, to]);
      pairs.set(k, p);
    }
  }
  const out = [];
  for (const p of pairs.values()) {
    const hours = p.ms / 3600000;
    const n = events.filter((e) => p.windows.some(([a, b]) => e.at >= a && e.at <= b)).length;
    const rate = hours > 0 ? n / hours : 0;
    const x = norm > 0 ? rate / norm : 0;
    if (n >= minIncidents && hours >= minHours && x >= ratio) {
      out.push({ a: p.a, b: p.b, incidents: n, hours: Math.round(hours * 10) / 10, rate: Math.round(rate * 100) / 100, norm: Math.round(norm * 100) / 100, ratio: Math.round(x * 10) / 10 });
    }
  }
  return out.sort((a, b) => b.ratio - a.ratio).slice(0, 20);
}

// ---------------------------------------------------------------- ссылки «Смотреть момент»

function localParts(t, tz) {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-CA", { timeZone: tz, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" })
    .formatToParts(new Date(t)).map((x) => [x.type, x.value]));
  return `${p.day}.${p.month}.${p.year} ${p.hour === "24" ? "00" : p.hour}:${p.minute}:${p.second}`;
}

/**
 * Ссылки на запись момента: начало — за 7 секунд до события, конец — через
 * 2 минуты. Местное время заведения (часовой пояс tz). Шаблон камеры может
 * содержать {camera} — номер камеры в облаке.
 */
function deepLinks(cams, atMs, tz = "Europe/Moscow", only = null, prerollSec = PREROLL_MS / 1000) {
  const pre = cleanPreroll(prerollSec);
  const start = atMs - pre * 1000;
  const list = (Array.isArray(cams) ? cams : []).filter((c) => !only || only(c));
  return list.slice(0, 8).map((c) => {
    const pattern = String(c.pattern || "").replace(/\{camera\}/g, encodeURIComponent(String(c.cameraId || "")));
    const url = pattern ? fillPattern(pattern, atMs, tz, pre) : "";
    return {
      camera: c.name, provider: c.provider || "local", url: url || CLOUD_HOME[c.provider || "local"] || "",
      exact: !!url, start_utc: new Date(start).toISOString(), end_utc: new Date(atMs + AFTER_MS).toISOString(),
      local_time: localParts(start, tz), preroll_sec: pre,
    };
  });
}

// ---------------------------------------------------------------- камеры Vision

const LIVE_KINDS = ["rtsp", "mjpeg", "jpeg", "hls", "embed"];
/** Вид живой ссылки: MJPEG/снимок показывает сама касса, HLS/страницу — плеер облака. */
function liveKindOf(url) {
  const u = String(url || "").toLowerCase();
  if (!u) return "";
  if (/^rtsps?:\/\//.test(u)) return "rtsp";
  if (/\.m3u8(\?|$)/.test(u)) return "hls";
  if (/mjpe?g|video\.cgi|faststream|action=stream|\/stream(\?|$)/.test(u)) return "mjpeg";
  if (/\.(jpe?g)(\?|$)|snapshot|picture|image\.cgi|still/.test(u)) return "jpeg";
  return "embed";
}

const PRIVATE_HOST = /^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|localhost$|[a-z0-9-]+\.local$)/i;
/**
 * Логин и пароль из вставленной ссылки (rtsp://почта@mail.ru:пароль@адрес/…)
 * сервер не хранит никогда: отрезаем всё до последней «@» адреса. Пароль
 * остаётся только на кассе (CameraSecrets).
 */
function dropUserInfo(s) {
  const m = /^([a-z][a-z0-9+.-]*:\/\/)(.*)@([^@/?#\s]+)(.*)$/i.exec(s);
  return m ? m[1] + m[3] + m[4] : s;
}

/**
 * Ссылка онлайн-просмотра: https и rtsp/rtsps — любая (rtsp касса играет
 * сама, сервер к камере не ходит); http — только адрес в сети заведения.
 */
function cleanLiveUrl(raw) {
  const s = dropUserInfo(String(raw || "").trim());
  if (!s) return "";
  let u;
  try { u = new URL(s); } catch (_) { return null; }
  if (s.length > 600 || /[\s<>"']/.test(s)) return null;
  if (u.username || u.password) return null;
  if (u.protocol === "https:" || u.protocol === "rtsp:" || u.protocol === "rtsps:") return u.toString();
  if (u.protocol === "http:" && PRIVATE_HOST.test(u.hostname)) return u.toString();
  return null;
}

/**
 * «Адрес снаружи» — смотреть камеру не из Wi-Fi заведения (проброс порта,
 * KeenDNS/DDNS). Только rtsp/rtsps/https, без логина. Видео идёт от роутера
 * заведения прямо на кассу.
 */
function cleanRemoteUrl(raw) {
  const s = dropUserInfo(String(raw || "").trim());
  if (!s) return "";
  let u;
  try { u = new URL(s); } catch (_) { return null; }
  if (s.length > 600 || /[\s<>"']/.test(s) || u.username || u.password) return null;
  return ["rtsp:", "rtsps:", "https:"].includes(u.protocol) ? u.toString() : null;
}

/**
 * Камеры Vision поверх старых (antifraud.cleanCameras): старые записи
 * (Hikvision/Dahua/… по адресу и каналу) остаются как есть и получают
 * provider "local". Новые поля: provider, cameraId, liveUrl, bind.
 */
function cleanVisionCameras(list) {
  if (!Array.isArray(list)) return [];
  const out = [];
  for (const raw of list.slice(0, 32)) {
    if (!raw || typeof raw !== "object") continue;
    const provider = PROVIDERS[raw.provider] ? raw.provider : "local";
    let cam;
    if (provider === "local") {
      cam = cleanCameras([raw])[0];
      if (!cam) continue;
    } else {
      const name = clip(raw.name || "Камера", 40) || "Камера";
      const cameraId = String(raw.cameraId || "").trim().slice(0, 120);
      if (cameraId && !/^[A-Za-z0-9:._-]{1,120}$/.test(cameraId)) continue;
      let pattern = String(raw.template || raw.pattern || "").trim().slice(0, 600);
      if (pattern) {
        if (!/^(https|http|rtsp|rtsps):\/\/[^\s@/]+/i.test(pattern) || /[\s@<>"']/.test(pattern)) continue;
        const bad = (pattern.match(/\{[^}]*\}/g) || []).some((m) => !/^\{(camera|(start|end)(:(hik|dahua|compact|iso|unix|unixms|ru|date|time))?)\}$/.test(m));
        if (bad) continue;
      }
      cam = { name, vendor: "template", channel: "1", ...(pattern ? { template: pattern } : {}), pattern, provider, ...(cameraId ? { cameraId } : {}) };
    }
    cam.provider = provider;
    const live = cleanLiveUrl(raw.liveUrl);
    if (live === null) continue;
    if (live) { cam.liveUrl = live; cam.liveKind = liveKindOf(live); }
    const remote = cleanRemoteUrl(raw.remoteUrl);
    if (remote) cam.remoteUrl = remote;
    const b = raw.bind && typeof raw.bind === "object" ? raw.bind : {};
    if (["pos", "table", "zone"].includes(b.kind)) {
      cam.bind = { kind: b.kind, id: String(b.id || "").replace(/[^A-Za-z0-9_-]/g, "").slice(0, 64), name: clip(b.name, 40) };
    }
    if (["online", "offline", "unknown"].includes(raw.status)) cam.status = raw.status;
    if (raw.zone === "drawer" || raw.zone === "hall" || raw.zone === "bar") cam.zone = raw.zone;
    out.push(cam);
  }
  return out;
}

/** Для кассы (meta/cameras) — без ключей, логинов и адресов облачных API. */
function publicCameras(cams) {
  return cams.map((c) => ({
    name: c.name, pattern: String(c.pattern || "").replace(/\{camera\}/g, encodeURIComponent(String(c.cameraId || ""))),
    provider: c.provider || "local", ...(c.liveUrl ? { liveUrl: c.liveUrl, liveKind: c.liveKind } : {}),
    ...(c.remoteUrl ? { remoteUrl: c.remoteUrl } : {}), ...(c.vendor && c.vendor !== "template" ? { vendor: c.vendor } : {}),
    ...(c.bind ? { bind: c.bind } : {}), ...(c.zone ? { zone: c.zone } : {}),
  }));
}

// ---------------------------------------------------------------- секреты

/** Маска ключа: ****1234 (последние 4 знака), короткий — ****. */
function mask(secret) {
  const s = String(secret || "");
  return s.length >= 8 ? `****${s.slice(-4)}` : s ? "****" : "";
}

/** Подпись входящего события: X-ZalPOS-Signature t=…,v1=HMAC(секрет, "t.тело")
 *  (как наши исходящие вебхуки) или X-Signature: sha256=HMAC(секрет, тело). */
function verifySignature(secret, raw, headers, now = Date.now()) {
  const eq = (a, b) => {
    const x = Buffer.from(String(a || ""), "utf8");
    const y = Buffer.from(String(b || ""), "utf8");
    return x.length === y.length && crypto.timingSafeEqual(x, y);
  };
  const z = String(headers["x-zalpos-signature"] || "");
  if (z) {
    const m = /^t=(\d{9,11}),v1=([a-f0-9]{64})$/i.exec(z.trim());
    if (!m) return "bad-format";
    const t = Number(m[1]);
    if (Math.abs(now / 1000 - t) > 300) return "expired";
    const want = crypto.createHmac("sha256", secret).update(`${t}.${raw}`).digest("hex");
    return eq(want, m[2].toLowerCase()) ? "" : "mismatch";
  }
  const s = String(headers["x-signature"] || headers["x-hub-signature-256"] || "");
  if (s) {
    const hex = s.replace(/^sha256=/i, "").trim().toLowerCase();
    const want = crypto.createHmac("sha256", secret).update(raw).digest("hex");
    return /^[a-f0-9]{64}$/.test(hex) && eq(want, hex) ? "" : "mismatch";
  }
  return "missing";
}

/** Входящее событие камеры → {type, zone, camera, at, id}; лишние поля (кадры, картинки) отбрасываются. */
function parseInbound(j, now = Date.now()) {
  const type = String(j.event || j.type || j.event_type || "").toLowerCase().slice(0, 40);
  const zone = String(j.zone || j.region || j.area || "").toLowerCase().slice(0, 40);
  const camera = clip(j.camera_name || j.camera || j.camera_id || j.channel || "", 80);
  let at = j.occurred_at ?? j.time ?? j.timestamp ?? j.ts;
  if (typeof at === "string" && /^\d+$/.test(at)) at = Number(at);
  let t = typeof at === "number" ? (at > 1e12 ? at : at * 1000) : Date.parse(String(at || ""));
  if (!Number.isFinite(t)) t = now;
  // Время события не из будущего и не старше суток.
  t = Math.min(now + 60000, Math.max(now - DAY, t));
  const id = String(j.id || j.event_id || j.uuid || "").replace(/[^A-Za-z0-9:._-]/g, "").slice(0, 80);
  const isMotion = /motion|движ|intrusion|line|cross|object|person|human|hand/.test(type);
  const isDrawer = /drawer|cash|ящик|касс|till|register/.test(zone) || /drawer|ящик/.test(type);
  return { type, zone, camera, at: t, id, kind: type === "test" || type === "ping" ? "test" : isMotion || isDrawer ? (isDrawer ? "drawer_motion" : "motion") : "other" };
}

// ---------------------------------------------------------------- облака: поиск камер

const TIMEOUT_MS = 15000;
/** GET JSON с проверкой адреса (не во внутреннюю сеть) и таймаутом. */
async function getJson(urlStr, { allowPrivate = false, insecure = false, headers = {} } = {}) {
  const u = new URL(urlStr);
  const addr = await resolvePublic(u.hostname, { allowPrivate });
  const mod = u.protocol === "http:" ? http : https;
  return new Promise((resolve, reject) => {
    const req = mod.request({
      method: "GET", hostname: u.hostname, port: u.port || (u.protocol === "http:" ? 80 : 443), path: `${u.pathname}${u.search}`,
      headers: { Accept: "application/json", "User-Agent": "ZalPOS-Vision/1", ...headers },
      lookup: (_h, _o, cb) => cb(null, addr.address, addr.family),
      timeout: TIMEOUT_MS,
      // У серверов TRASSIR SDK по умолчанию свой (самоподписанный) сертификат.
      ...(insecure ? { rejectUnauthorized: false } : {}),
    }, (res) => {
      const chunks = [];
      let n = 0;
      res.on("data", (c) => { n += c.length; if (n > 2e6) res.destroy(new Error("слишком большой ответ")); else chunks.push(c); });
      res.on("end", () => {
        let json = null;
        try { json = JSON.parse(Buffer.concat(chunks).toString("utf8")); } catch (_) {}
        resolve({ status: res.statusCode, json });
      });
      res.on("error", reject);
    });
    req.on("timeout", () => req.destroy(new Error(`нет ответа за ${TIMEOUT_MS / 1000} с`)));
    req.on("error", reject);
    req.end();
  });
}

/**
 * Ivideon: GET https://openapi-alpha.ivideon.com/cameras?op=FIND&access_token=…
 * Ответ разбираем терпимо: result.items / result / items, поля id, name, online|status.
 */
async function discoverIvideon(token, { base = process.env.VISION_IVIDEON_URL || "https://openapi-alpha.ivideon.com", allowPrivate = false } = {}) {
  const r = await getJson(`${base.replace(/\/+$/, "")}/cameras?op=FIND&access_token=${encodeURIComponent(token)}`, { allowPrivate });
  if (r.status === 401 || r.status === 403) throw Object.assign(new Error("Ivideon не принял токен — проверьте его в личном кабинете Ivideon"), { status: 400 });
  const j = r.json || {};
  if (r.status >= 400 || j.success === false) throw Object.assign(new Error(`Ivideon ответил ошибкой ${r.status}${j.message ? `: ${clip(j.message, 120)}` : ""}`), { status: 502 });
  const items = Array.isArray(j.result && j.result.items) ? j.result.items : Array.isArray(j.result) ? j.result : Array.isArray(j.items) ? j.items : [];
  return items.slice(0, 64).map((c) => ({
    cameraId: String(c.id || c.camera_id || "").slice(0, 120),
    name: clip(c.name || c.title || c.id || "Камера", 40),
    status: c.online === true || c.status === "online" || c.is_online === true ? "online" : c.online === false || c.status === "offline" ? "offline" : "unknown",
  })).filter((c) => /^[A-Za-z0-9:._-]{1,120}$/.test(c.cameraId));
}

/**
 * TRASSIR (официальный SDK веб-сервера): /login?username&password → sid,
 * /channels?sid → channels + remote_channels (guid, name), /health?sid →
 * channels_online/channels_total. У канала отдельного статуса в SDK нет:
 * все на связи — online, иначе — unknown.
 */
async function discoverTrassir({ address, login, password }, { allowPrivate = false, allowHttp = false } = {}) {
  const u = checkUrl(address, { allowHttp });
  if (typeof u === "string") throw Object.assign(new Error(`Адрес сервера TRASSIR: ${u}`), { status: 400 });
  const base = `${u.protocol}//${u.host}`;
  const q = (o) => Object.entries(o).map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join("&");
  const l = await getJson(`${base}/login?${q({ username: login, password })}`, { allowPrivate, insecure: true });
  const sid = l.json && String(l.json.sid || "");
  if (!sid || String(l.json.success) !== "1") throw Object.assign(new Error("TRASSIR не принял логин и пароль (в пользователе нужна галочка «Разрешить вход с мобильных/веб»)"), { status: 400 });
  const ch = await getJson(`${base}/channels?sid=${encodeURIComponent(sid)}`, { allowPrivate, insecure: true });
  const j = ch.json || {};
  const list = [...(Array.isArray(j.channels) ? j.channels : []), ...(Array.isArray(j.remote_channels) ? j.remote_channels : [])];
  let allOnline = false;
  try {
    const h = await getJson(`${base}/health?sid=${encodeURIComponent(sid)}`, { allowPrivate, insecure: true });
    allOnline = h.json && Number(h.json.channels_total) > 0 && Number(h.json.channels_total) === Number(h.json.channels_online);
  } catch (_) {}
  return list.slice(0, 64).map((c) => ({
    cameraId: String(c.guid || "").slice(0, 120), name: clip(c.name || c.guid || "Канал", 40), status: allOnline ? "online" : "unknown",
  })).filter((c) => /^[A-Za-z0-9:._-]{1,120}$/.test(c.cameraId));
}

// ---------------------------------------------------------------- тексты тревог

/**
 * Текст тревоги. links=false — для Telegram (иностранный мессенджер): только
 * обезличенная сводка, без ссылок на архив, названий камер и времени записи.
 * Ссылки «Смотреть момент» — только в MAX, на почту и в кабинет/кассу.
 */
function alertTextOf(ev, { venue = "Заведение", tz = "Europe/Moscow", links = true } = {}) {
  const c = CODES[ev.event_code] || { label: ev.event_code };
  const hm = new Intl.DateTimeFormat("ru-RU", { timeZone: tz, hour: "2-digit", minute: "2-digit", second: "2-digit" }).format(new Date(ev.occurred_at_utc));
  const sev = ev.severity === "CRITICAL" ? "🔴 Критично" : ev.severity === "HIGH" ? "🟠 Важно" : "🟡";
  const lines = [`🎥 ${venue}: ${c.label}`, `${sev} · риск ${ev.risk_score}/100 · ${hm}`];
  const d = ev.details || {};
  if (d.table) lines.push(`Стол: ${d.table}`);
  if (num(ev.financial_impact) > 0) lines.push(`Сумма: ${Math.round(ev.financial_impact).toLocaleString("ru-RU")} ₽`);
  if (d.item) lines.push(`Позиция: ${d.item}`);
  if (d.percent) lines.push(`Скидка: ${d.percent}%`);
  if (d.overMin) lines.push(`Сидят после оплаченного времени: ${d.overMin} мин`);
  if (d.count) lines.push(`Отмен за смену: ${d.count}${d.pct ? ` (${d.pct}% выручки)` : ""}`);
  if (links) {
    const link = (ev.video_deep_links || []).find((l) => l.exact && /^https:/.test(l.url));
    if (link) lines.push(`Смотреть момент (−7 с): ${link.url}`);
    else if ((ev.video_deep_links || []).length) lines.push(`Запись: ${ev.video_deep_links[0].camera}, с ${ev.video_deep_links[0].local_time}`);
    lines.push("Кто и подробности — в кабинете: «Команда» → «Антифрод и видеоконтроль».");
  } else {
    lines.push("Запись и подробности — в кабинете ZalPOS, в MAX и на почте.");
  }
  return lines.join("\n");
}

// ---------------------------------------------------------------- табличка для кассы

/** Табличка «Ведётся видеоконтроль кассовых операций» (SVG, A4 или A5, для печати). */
/**
 * Табличка «Ведётся видеоконтроль» — в стиле ZalPOS: слоновая кость с
 * латунью (theme light, по умолчанию — меньше краски) или графит с золотом
 * (dark). Двойная тонкая рамка, знак камеры в кольце, заголовок антиквой,
 * правовой текст — гротеском. Размер A4 или A5.
 */
function signSvg(size = "a4", theme = "light") {
  const [w, h] = size === "a5" ? [148, 210] : [210, 297];
  const k = w / 210;
  const dark = theme === "dark";
  const c = dark
    ? { bg: "#15120F", frame: "#C9A45C", frame2: "#6E5A33", ink: "#F3EBDD", muted: "#B9AE9C", soft: "#8D8371", gold: "#D8B46A", ring: "#2A241D" }
    : { bg: "#FBF8F1", frame: "#A8813A", frame2: "#D9C6A0", ink: "#1C1916", muted: "#4A433B", soft: "#7A7064", gold: "#9C7631", ring: "#F1E8D6" };
  const serif = "'Cormorant Garamond', Cormorant, Georgia, 'Times New Roman', serif";
  const sans = "Onest, 'Segoe UI', Roboto, Arial, Helvetica, sans-serif";
  const t = (y, txt, fs, o = {}) => `<text x="${w / 2}" y="${(y * k).toFixed(2)}" font-family="${o.serif ? serif : sans}" font-size="${(fs * k).toFixed(2)}" font-weight="${o.weight || 400}"${o.ls ? ` letter-spacing="${(o.ls * k).toFixed(2)}"` : ""} fill="${o.fill || c.ink}" text-anchor="middle">${txt}</text>`;
  const cx = w / 2;
  const ey = 92 * k; // центр знака
  const R = 30 * k;
  const diamond = (y) => `<path d="M${cx} ${(y - 2.2) * k} L${cx + 2.2 * k} ${y * k} L${cx} ${(y + 2.2) * k} L${cx - 2.2 * k} ${y * k} Z" fill="${c.gold}"/>`;
  const rule = (y, half) => `<line x1="${cx - half * k}" y1="${y * k}" x2="${cx - 5 * k}" y2="${y * k}" stroke="${c.frame}" stroke-width="${0.5 * k}"/><line x1="${cx + 5 * k}" y1="${y * k}" x2="${cx + half * k}" y2="${y * k}" stroke="${c.frame}" stroke-width="${0.5 * k}"/>${diamond(y)}`;
  return `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="${w}mm" height="${h}mm" viewBox="0 0 ${w} ${h}">
<rect width="${w}" height="${h}" fill="${c.bg}"/>
<rect x="${9 * k}" y="${9 * k}" width="${w - 18 * k}" height="${h - 18 * k}" rx="${3 * k}" fill="none" stroke="${c.frame}" stroke-width="${1.1 * k}"/>
<rect x="${12.5 * k}" y="${12.5 * k}" width="${w - 25 * k}" height="${h - 25 * k}" rx="${2 * k}" fill="none" stroke="${c.frame2}" stroke-width="${0.45 * k}"/>
${t(40, "ВНИМАНИЕ", 6.2, { weight: 600, ls: 2.6, fill: c.gold })}
<circle cx="${cx}" cy="${ey}" r="${R}" fill="${c.ring}" stroke="${c.frame}" stroke-width="${0.9 * k}"/>
<circle cx="${cx}" cy="${ey}" r="${R - 3.2 * k}" fill="none" stroke="${c.frame2}" stroke-width="${0.4 * k}"/>
<g transform="translate(${cx - 19 * k} ${ey - 13 * k}) scale(${k * 0.56})" fill="none" stroke="${c.ink}" stroke-width="3.4" stroke-linejoin="round" stroke-linecap="round">
<rect x="0" y="10" width="46" height="30" rx="6"/><path d="M46 19 L66 8 L66 42 L46 31 Z"/><circle cx="13" cy="25" r="5" fill="${c.gold}" stroke="none"/>
</g>
${t(150, "Ведётся", 21, { serif: true, weight: 600 })}
${t(170, "видеоконтроль", 21, { serif: true, weight: 600 })}
${rule(181, 30)}
${t(193, "КАССОВЫХ ОПЕРАЦИЙ", 6.4, { weight: 600, ls: 1.6, fill: c.muted })}
${t(216, "Съёмку ведёт заведение в целях безопасности", 6.6, { fill: c.muted })}
${t(225, "и контроля кассовых операций (152-ФЗ).", 6.6, { fill: c.muted })}
${t(234, "Распознавание лиц не используется.", 6.6, { fill: c.muted })}
${t(250, "По вопросам обработки персональных данных —", 5.8, { fill: c.soft })}
${t(258, "к администратору заведения.", 5.8, { fill: c.soft })}
${t(277, "ZalPOS · видео хранит заведение", 5, { ls: 0.6, fill: c.soft })}
</svg>`;
}

function signHtml(theme = "light") {
  const dark = theme === "dark";
  const q = (size) => `sign.svg?size=${size}${dark ? "&amp;theme=dark" : ""}`;
  return `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Табличка «Ведётся видеоконтроль» — ZalPOS</title>
<style>
:root{color-scheme:light dark}
body{margin:0;font-family:Onest,'Segoe UI',Roboto,Arial,sans-serif;background:#EFEAE0;color:#1C1916}
.bar{max-width:860px;margin:0 auto;padding:18px 16px 10px;display:flex;flex-wrap:wrap;gap:10px;align-items:center}
.bar h1{flex-basis:100%;margin:0 0 4px;font:600 26px/1.15 'Cormorant Garamond',Georgia,serif}
.bar a{display:inline-flex;align-items:center;min-height:44px;padding:0 18px;border-radius:999px;background:#1C1916;color:#E9D7A8;text-decoration:none;font-weight:600;font-size:15px}
.bar a.alt{background:transparent;color:#1C1916;border:1px solid #B9A98A}
.bar a.on{box-shadow:0 0 0 2px #A8813A inset}
.bar p{flex-basis:100%;margin:6px 0 0;font-size:14px;line-height:1.45;color:#5C544A}
.sheet{max-width:860px;margin:6px auto 28px;padding:0 16px}.sheet img{display:block;width:100%;height:auto;border-radius:6px;box-shadow:0 18px 40px rgba(28,25,22,.18)}
@media print{body{background:#fff}.bar{display:none}.sheet{padding:0;margin:0;max-width:none}.sheet img{box-shadow:none;border-radius:0}@page{size:A4;margin:0}}
</style></head><body>
<div class="bar"><h1>Табличка «Ведётся видеоконтроль»</h1>
<a class="alt${dark ? "" : " on"}" href="sign">Светлая</a><a class="alt${dark ? " on" : ""}" href="sign?theme=dark">Тёмная</a>
<a href="${q("a4")}" download="tablichka-videokontrol-a4.svg">Скачать A4</a><a href="${q("a5")}" download="tablichka-videokontrol-a5.svg">Скачать A5</a>
<p>PDF: меню браузера → «Печать» → «Сохранить как PDF». Повесьте у кассы и у входа, если камеры снимают зал. Светлая тратит меньше краски, тёмная — для рамки или акриловой подставки.</p></div>
<div class="sheet"><img src="${q("a4")}" alt="Табличка: ведётся видеоконтроль кассовых операций"></div>
</body></html>`;
}

// ---------------------------------------------------------------- сервис

function createVision(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, readBody, sendJson, HttpError, requireTenantRole, clientIp,
    encrypt, decrypt, ownerAlertTelegram = async () => false, ownerAlertMax = async () => false,
    getMailer = () => null, now = () => Date.now(),
    allowPrivate = process.env.VISION_ALLOW_PRIVATE === "1", allowHttp = process.env.WEBHOOKS_ALLOW_HTTP === "1",
    backoffMs = process.env.VISION_BACKOFF_MS ? Number(process.env.VISION_BACKOFF_MS) : 30000,
  } = deps;
  const { Timestamp } = admin.firestore;
  const tenant = (tid) => db().collection("tenants").doc(tid);
  const cfgRef = (tid) => tenant(tid).collection("antifraudSettings").doc("main");
  const events = (tid) => tenant(tid).collection("fraudEvents");
  const keysCol = () => db().collection("visionKeys");
  const tenantsCol = () => db().collection("visionTenants");
  const watchers = new Map();
  const pendingMotion = new Map();
  const inboundHits = new Map();
  const cleaned = new Map(); // tenantId → когда убирали старые события
  let stopped = false;

  async function tzOf(tid) {
    const g = await tenant(tid).collection("settings").doc("general").get().catch(() => null);
    const t = await tenant(tid).get().catch(() => null);
    const tz = String((g && g.exists && g.data().timezone) || (t && t.data() && t.data().timezone) || "Europe/Moscow");
    try { new Intl.DateTimeFormat("ru", { timeZone: tz }); return tz; } catch (_) { return "Europe/Moscow"; }
  }

  async function rawCfg(tid) {
    return (await cfgRef(tid).get()).data() || {};
  }

  /** Настройки для кабинета и кассы: без шифров, ключ — маской. */
  function publicCfg(d) {
    const v = d.vision && typeof d.vision === "object" ? d.vision : {};
    return {
      provider: PROVIDERS[v.provider] ? v.provider : "local",
      providers: Object.entries(PROVIDERS).map(([id, label]) => ({ id, label })),
      enabled: v.enabled === true,
      apiKeyMask: v.apiKeyMask || "", trassirAddress: v.trassirAddress || "", trassirLogin: v.trassirLogin || "",
      inbound: v.inboundToken ? { token: v.inboundToken, secretMask: v.inboundSecretMask || "****" } : null,
      legal: v.legal_accepted_at ? { acceptedAt: ms(v.legal_accepted_at), acceptedIp: v.legal_accepted_ip || "", acceptedUserId: v.legal_accepted_user_id || "" } : null,
      rules: cleanRules(v.rules), channels: cleanChannels(v.channels),
      cameras: cleanVisionCameras(d.cameras), vendors: Object.entries(CAMERA_VENDORS).map(([id, x]) => ({ id, label: x.label, family: x.family, ...(x.app ? { app: x.app } : {}) })),
      lastInboundAt: ms(v.lastInboundAt) || 0,
      prerollSec: cleanPreroll(v.prerollSec), prerolls: PREROLLS,
    };
  }

  /** Галочка 152-ФЗ: без неё камеры не сохраняются. Ставится один раз на заведение,
   *  снова — при снятии. Записываем, кто (uid), когда и с какого адреса. */
  async function acceptLegal(tid, req, decoded, body, d) {
    const v = d.vision || {};
    if (v.legal_accepted_at) return null;
    if (body.legalAccepted !== true) {
      throw new HttpError(412, "Отметьте галочку: «Съёмку ведёт заведение; таблички и уведомления по 152-ФЗ — на нас». Без неё камеры не сохраняются.");
    }
    return {
      legal_accepted_at: Timestamp.fromMillis(now()),
      legal_accepted_ip: String(clientIp(req) || "").slice(0, 64),
      legal_accepted_user_id: decoded.uid,
    };
  }

  async function writeCameras(tid, cams, legal, extra = {}) {
    await cfgRef(tid).set({ cameras: cams, ...(legal || Object.keys(extra).length ? { vision: { ...(legal || {}), ...extra } } : {}) }, { merge: true });
    await tenant(tid).collection("meta").doc("cameras").set({ cameras: publicCameras(cams) }, { merge: true });
  }

  async function registerTenant(tid, on) {
    await tenantsCol().doc(tid).set({ enabled: !!on, updatedAt: Timestamp.fromMillis(now()) }, { merge: true });
    if (on) watchTenant(tid); else unwatchTenant(tid);
  }

  // ------------------------------------------------ события: запись без дублей

  /** Ключ идемпотентности → id документа (то же событие дважды — одна запись). */
  const docIdOf = (key) => `${crypto.createHash("sha1").update(key).digest("hex").slice(0, 24)}`;

  async function recordEvent(tid, ev, { cams, tz, rules } = {}) {
    const c = CODES[ev.code];
    if (!c) return null;
    const ref = events(tid).doc(docIdOf(ev.key));
    const at = ev.at;
    const camList = cams || cleanVisionCameras((await rawCfg(tid)).cameras);
    const zone = tz || await tzOf(tid);
    const r = rules || cleanRules(((await rawCfg(tid)).vision || {}).rules);
    // Камеры события: привязанные к столу/кассе, иначе все.
    const bound = camList.filter((cam) => cam.bind && ((cam.bind.kind === "table" && ev.tableId && cam.bind.id === ev.tableId) || (cam.bind.kind === "pos" && ev.drawer)));
    const links = deepLinks(bound.length ? bound : camList, at, zone, null, ((await rawCfg(tid)).vision || {}).prerollSec);
    const doc = {
      id: ref.id, tenant_id: tid, pos_terminal_id: clip(ev.device, 80), shift_id: clip(ev.shiftId, 80),
      employee_id: clip(ev.employee, 80), receipt_id: clip(ev.receipt, 80), event_code: ev.code,
      risk_score: c.score, severity: c.severity, financial_impact: r2(ev.impact), details: ev.details || {},
      video_deep_links: links, occurred_at_utc: new Date(at).toISOString(), occurredAt: Timestamp.fromMillis(at),
      delivery_status: c.severity === "INFO" ? (r.subtitles ? "pending" : "skipped") : c.score >= r.alertMinScore ? "pending" : "skipped",
      attempts: 0, next_attempt_at: now(), is_reviewed: false, reviewer_comment: "", idempotency_key: ev.key,
      created_at: Timestamp.fromMillis(now()),
    };
    let created = false;
    await db().runTransaction(async (tx) => {
      const cur = await tx.get(ref);
      if (cur.exists) return;
      tx.set(ref, doc);
      created = true;
    });
    return created ? doc : null;
  }

  // ------------------------------------------------ наблюдение за журналом кассы

  async function handleAudit(tid, id, a) {
    const st = await tenantState(tid);
    if (!st) return;
    const s = scoreAudit(a, st.rules);
    if (!s) return;
    const d = a.details && typeof a.details === "object" ? a.details : {};
    await recordEvent(tid, {
      key: `audit:${id}:${s.code}`, code: s.code, at: occurredOf(a), impact: s.impact,
      device: d.deviceId || "", employee: d.employeeId || a.employeeName || "", receipt: a.sessionId || "",
      tableId: d.tableId || "", drawer: s.code === "CASH_DRAWER_OPENED_NO_SALE",
      details: { ...s.details, table: clip(a.tableName, 40), who: clip(a.employeeName, 60) },
    }, st);
  }

  const stateCache = new Map();
  async function tenantState(tid, fresh = false) {
    const hit = stateCache.get(tid);
    if (!fresh && hit && hit.until > now()) return hit.value;
    const d = await rawCfg(tid);
    const v = d.vision || {};
    const value = v.enabled === true ? { rules: cleanRules(v.rules), cams: cleanVisionCameras(d.cameras), tz: await tzOf(tid), channels: cleanChannels(v.channels), v } : null;
    stateCache.set(tid, { value, until: now() + 60000 });
    return value;
  }

  function watchTenant(tid) {
    if (watchers.has(tid) || stopped || typeof tenant(tid).collection("auditLog").where !== "function") return;
    stateCache.delete(tid);
    // Окно 72 ч: запись, пришедшая с кассы после пропажи связи, попадёт сюда
    // со своим настоящим временем; повтор при перезапуске отсеет ключ события.
    const since = Timestamp.fromMillis(now() - 3 * DAY);
    const q = tenant(tid).collection("auditLog").where("createdAt", ">=", since);
    if (typeof q.onSnapshot !== "function") return;
    const unsub = q.onSnapshot((snap) => {
      for (const ch of snap.docChanges()) {
        if (ch.type !== "added") continue;
        handleAudit(tid, ch.doc.id, ch.doc.data() || {}).catch((e) => console.error(`vision ${tid}:`, e.message || e));
      }
    }, (e) => console.error(`vision watch ${tid}:`, e.message || e));
    watchers.set(tid, unsub);
  }
  function unwatchTenant(tid) {
    const u = watchers.get(tid);
    if (u) { try { u(); } catch (_) {} }
    watchers.delete(tid);
    stateCache.delete(tid);
  }

  /** Запуск: следим за точками, где видеоконтроль включён. Журнал читаем заново раз в сутки (окно сдвигается). */
  async function start() {
    const snap = await tenantsCol().where("enabled", "==", true).get();
    for (const d of snap.docs) watchTenant(d.id);
  }
  function restartWatchers() {
    for (const tid of [...watchers.keys()]) { unwatchTenant(tid); watchTenant(tid); }
  }

  // ------------------------------------------------ периодические правила

  /** Серии отмен (по сменам за 3 дня), пересидки (открытые чеки), движение у ящика. */
  async function scanTenant(tid) {
    const st = await tenantState(tid, true);
    if (!st) return 0;
    let n = 0;
    const t = now();
    const since = Timestamp.fromMillis(t - 3 * DAY);
    // 6. Серия отмен: по каждой закрытой смене — отмены в её время.
    const shifts = (await tenant(tid).collection("shifts").where("closedAt", ">=", since).get()).docs;
    if (shifts.length) {
      const logs = (await tenant(tid).collection("auditLog").where("createdAt", ">=", Timestamp.fromMillis(t - 4 * DAY)).get()).docs.map((d) => d.data() || {});
      const sessions = (await tenant(tid).collection("sessions").where("closedAt", ">=", Timestamp.fromMillis(t - 4 * DAY)).get()).docs.map((d) => d.data() || {});
      for (const sh of shifts) {
        const s = sh.data() || {};
        const from = ms(s.openedAt);
        const to = ms(s.closedAt);
        if (!from || !to) continue;
        const inShift = logs.filter((a) => { const x = occurredOf(a); return x >= from && x <= to; });
        const revenue = sessions.filter((x) => x.status === "closed" && !x.refunded && !x.closedWithoutPayment && ms(x.closedAt) >= from && ms(x.closedAt) <= to)
          .reduce((sum, x) => sum + num(x.paymentCash) + num(x.paymentCard) + num(x.paymentTerminal) + num(x.paymentOnline), 0);
        for (const p of serialVoids(inShift, revenue, st.rules)) {
          if (await recordEvent(tid, { key: `serial:${sh.id}:${p.employee}`, code: "SERIAL_VOID_CASHIER", at: p.at || to, impact: p.sum, employee: p.employee, shiftId: sh.id,
            details: { count: p.count, pct: p.pct, who: clip(p.employee, 60) } }, st)) n++;
        }
      }
    }
    // 4б. Пересидка без заказа — только если у заведения есть оплаченное время.
    const dur = (await tenant(tid).collection("settings").doc("sessionDuration").get().catch(() => null));
    const unlimited = !dur || !dur.exists || (dur.data() || {}).unlimited === true;
    if (!unlimited) {
      const open = (await tenant(tid).collection("sessions").where("status", "==", "active").get()).docs.map((d) => ({ id: d.id, ...d.data() }));
      for (const o of overstays(open, t, st.rules)) {
        if (await recordEvent(tid, { key: `overstay:${o.id}:${o.plannedEnd}`, code: "TABLE_TIMER_MANIPULATION", at: o.plannedEnd + st.rules.overstayMin * 60000, impact: 0,
          receipt: o.id, tableId: (open.find((x) => x.id === o.id) || {}).tableId || "", details: { table: o.table, overMin: o.overMin, overstay: true } }, st)) n++;
      }
    }
    n += await settleMotion(tid, st);
    return n;
  }

  /** 7. Движение у ящика: решаем через минуту после события — касса успевает прислать чек. */
  async function settleMotion(tid, st) {
    const list = pendingMotion.get(tid) || [];
    const t = now();
    const ready = list.filter((m) => t - m.received >= 60000 || m.force);
    if (!ready.length) return 0;
    pendingMotion.set(tid, list.filter((m) => !ready.includes(m)));
    let n = 0;
    for (const m of ready) {
      const w = st.rules.motionWindowSec * 1000 + 1000;
      const from = Timestamp.fromMillis(m.at - w);
      const to = Timestamp.fromMillis(m.at + w);
      const [sessions, ops, logs] = await Promise.all([
        tenant(tid).collection("sessions").where("closedAt", ">=", from).where("closedAt", "<=", to).get(),
        tenant(tid).collection("cashOps").where("createdAt", ">=", from).where("createdAt", "<=", to).get(),
        tenant(tid).collection("auditLog").where("createdAt", ">=", Timestamp.fromMillis(m.at - 60000)).where("createdAt", "<=", Timestamp.fromMillis(m.at + 60000)).get(),
      ]);
      const rows = (s) => s.docs.map((d) => d.data() || {});
      if (cashNear(m.at, { sessions: rows(sessions), ops: rows(ops), logs: rows(logs) }, st.rules)) continue;
      if (await recordEvent(tid, { key: `motion:${m.id}`, code: "UNREGISTERED_DRAWER_MOTION", at: m.at, impact: 0, drawer: true,
        details: { camera: m.camera, zone: m.zone, source: "camera" } }, st)) n++;
    }
    return n;
  }

  /** 8. Титры чеков для облака заведения: закрытые чеки → INFO-события, если включено. */
  async function subtitles(tid, st) {
    if (!st.rules.subtitles || !st.channels.cloud) return 0;
    const t = now();
    const snap = await tenant(tid).collection("sessions").where("closedAt", ">=", Timestamp.fromMillis(t - 15 * 60000)).get();
    let n = 0;
    for (const d of snap.docs) {
      const s = d.data() || {};
      if (s.status !== "closed" || s.training === true) continue;
      const items = (Array.isArray(s.orderItems) ? s.orderItems : []).slice(0, 30).map((i) => `${clip(i.name, 40)} ×${num(i.qty)}`);
      const total = r2(num(s.paymentCash) + num(s.paymentCard) + num(s.paymentTerminal) + num(s.paymentOnline));
      if (await recordEvent(tid, { key: `sub:${d.id}`, code: "RECEIPT_SUBTITLES_STREAM", at: ms(s.closedAt), impact: total, receipt: d.id, tableId: s.tableId || "",
        details: { table: clip(s.tableName, 40), lines: items, total, cash: r2(s.paymentCash) } }, st)) n++;
    }
    return n;
  }

  // ------------------------------------------------ доставка тревог (VisionDispatchWorker)

  async function deliverOne(tid, ref, ev, st) {
    const venue = ((await tenant(tid).get().catch(() => null)) || { data: () => ({}) }).data() || {};
    const text = alertTextOf(ev, { venue: venue.name || "Заведение", tz: st.tz });
    // Telegram — иностранный сервис: только сухая сводка без ссылок на видео.
    const plain = alertTextOf(ev, { venue: venue.name || "Заведение", tz: st.tz, links: false });
    const ch = st.channels;
    const results = [];
    if (ev.severity !== "INFO") {
      if (ch.telegram) results.push(await ownerAlertTelegram(tid, plain).catch(() => false));
      if (ch.max) results.push(await ownerAlertMax(tid, text).catch(() => false));
      if (ch.email) {
        const mailer = getMailer();
        if (mailer) results.push(await mailer.send({ to: ch.email, subject: `ZalPOS: ${(CODES[ev.event_code] || {}).label || ev.event_code}`, text }).then(() => true, () => false));
      }
    }
    if (ch.cloud && st.v.pushUrl && st.v.inboundSecretEnc) {
      // Облако/регистратор заведения: событие или титры чека JSON-ом с подписью.
      let secret = "";
      try { secret = decrypt(st.v.inboundSecretEnc); } catch (_) {}
      if (secret) {
        const body = JSON.stringify({
          id: ev.id, event_code: ev.event_code, risk_score: ev.risk_score, severity: ev.severity, occurred_at_utc: ev.occurred_at_utc,
          financial_impact: ev.financial_impact, details: ev.details, idempotency_key: ev.idempotency_key,
        });
        const r = await postSigned(st.v.pushUrl, body, { "X-ZalPOS-Signature": sign(secret, body), "Idempotency-Key": ev.id }, { allowPrivate });
        results.push(r.status >= 200 && r.status < 300);
      }
    }
    if (!results.length) return { status: "skipped" };
    return { status: results.some(Boolean) ? "sent" : "retry" };
  }

  /** Один проход доставки: pending, время повтора наступило. Повтор 30 с · 2^n, до 1 ч, 8 попыток. */
  async function dispatchTenant(tid) {
    const st = await tenantState(tid);
    if (!st) return 0;
    const t = now();
    const snap = await events(tid).where("delivery_status", "==", "pending").get();
    let n = 0;
    for (const d of snap.docs.slice(0, 50)) {
      const ev = d.data() || {};
      if (num(ev.next_attempt_at) > t) continue;
      let res;
      try { res = await deliverOne(tid, d.ref, ev, st); } catch (e) { res = { status: "retry", error: e.message }; }
      const attempts = num(ev.attempts) + 1;
      if (res.status === "retry") {
        const failed = attempts >= 8;
        await d.ref.set({ attempts, delivery_status: failed ? "failed" : "pending", next_attempt_at: t + Math.min(3600000, backoffMs * 2 ** (attempts - 1)), last_error: clip(res.error || "не доставлено", 200) }, { merge: true });
      } else {
        await d.ref.set({ attempts, delivery_status: res.status, delivered_at: Timestamp.fromMillis(t) }, { merge: true });
        if (res.status === "sent") n++;
      }
    }
    return n;
  }

  async function tick() {
    const snap = await tenantsCol().where("enabled", "==", true).get();
    let n = 0;
    for (const d of snap.docs) {
      try {
        watchTenant(d.id);
        const st = await tenantState(d.id, true);
        if (!st) continue;
        await scanTenant(d.id);
        await subtitles(d.id, st);
        n += await dispatchTenant(d.id);
        // Раз в сутки — уборка: титры чеков старше 7 дней, события старше 180.
        if (!cleaned.has(d.id) || now() - cleaned.get(d.id) > DAY) {
          cleaned.set(d.id, now());
          await cleanup(d.id);
        }
      } catch (e) { console.error(`vision tick ${d.id}:`, e.message || e); }
    }
    return n;
  }

  async function cleanup(tid) {
    const t = now();
    const old = await events(tid).where("occurredAt", "<", Timestamp.fromMillis(t - 7 * DAY)).get();
    let n = 0;
    for (const d of old.docs) {
      const e = d.data() || {};
      if (e.severity === "INFO" || ms(e.occurredAt) < t - 180 * DAY) { await d.ref.delete(); n++; }
    }
    return n;
  }

  // ------------------------------------------------ вход событий камер

  async function handleInbound(req, res, token) {
    if (!/^[A-Za-z0-9]{24,48}$/.test(token)) return sendJson(res, 404, { error: "адрес не найден" });
    const type = String(req.headers["content-type"] || "").toLowerCase();
    // Zero-Video Footprint: только JSON. Картинки, видео и файлы не принимаем.
    if (!/^application\/json/.test(type)) return sendJson(res, 415, { error: "Принимаем только JSON-события (без кадров и видео)" });
    const minute = Math.floor(now() / 60000);
    const hit = inboundHits.get(token);
    const cnt = hit && hit.minute === minute ? hit.count + 1 : 1;
    inboundHits.set(token, { minute, count: cnt });
    if (inboundHits.size > 5000) inboundHits.clear();
    if (cnt > 120) return sendJson(res, 429, { error: "Слишком много событий: не больше 120 в минуту" });
    let raw;
    try { raw = await readBody(req, 16384); } catch (e) { return sendJson(res, 413, { error: "Событие больше 16 КБ" }); }
    const key = await keysCol().doc(token).get();
    if (!key.exists) return sendJson(res, 404, { error: "адрес не найден" });
    const tid = String((key.data() || {}).tenantId || "");
    if (deps.isOperational && !(await deps.isOperational(tid))) return sendJson(res, 402, { error: "Подписка заведения не оплачена" });
    const d = await rawCfg(tid);
    const v = d.vision || {};
    if (v.inboundToken !== token || !v.inboundSecretEnc) return sendJson(res, 404, { error: "адрес не найден" });
    let secret = "";
    try { secret = decrypt(v.inboundSecretEnc); } catch (_) {}
    const bad = secret ? verifySignature(secret, raw, req.headers, now()) : "missing";
    if (bad) return sendJson(res, 401, { error: bad === "expired" ? "Подпись устарела (время t больше 5 минут)" : "Неверная подпись (HMAC-SHA256)" });
    let j;
    try { j = JSON.parse(raw); } catch (_) { return sendJson(res, 400, { error: "Тело — не JSON" }); }
    if (!j || typeof j !== "object" || Array.isArray(j)) return sendJson(res, 400, { error: "Ожидаем объект JSON" });
    const ev = parseInbound(j, now());
    await cfgRef(tid).set({ vision: { lastInboundAt: Timestamp.fromMillis(now()), lastInboundType: ev.type || ev.kind } }, { merge: true });
    if (ev.kind === "test") return sendJson(res, 200, { ok: true, test: true });
    if (ev.kind !== "drawer_motion") return sendJson(res, 202, { accepted: false, reason: "Событие записано как проверка связи: для антифрода нужно движение в зоне ящика (zone: drawer)" });
    const id = ev.id || crypto.createHash("sha1").update(raw).digest("hex").slice(0, 20);
    const list = pendingMotion.get(tid) || [];
    if (!list.some((m) => m.id === id)) list.push({ id, at: ev.at, camera: ev.camera, zone: ev.zone, received: now() });
    pendingMotion.set(tid, list.slice(-500));
    return sendJson(res, 202, { accepted: true, id, decideInSec: 60 });
  }

  // ------------------------------------------------ кабинет и касса

  function newToken(n) {
    const A = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
    let out = "";
    for (const b of crypto.randomBytes(n * 2)) if (out.length < n && b < 232) out += A[b % A.length];
    return out.padEnd(n, "x");
  }

  async function listEvents(tid, body) {
    const days = [1, 7, 30, 90].includes(Number(body.days)) ? Number(body.days) : 7;
    const from = Timestamp.fromMillis(now() - days * DAY);
    const snap = await events(tid).where("occurredAt", ">=", from).get();
    let rows = snap.docs.map((d) => d.data() || {}).filter((e) => e.severity !== "INFO");
    const sev = String(body.severity || "");
    if (SEVERITIES.includes(sev)) rows = rows.filter((e) => e.severity === sev);
    const code = String(body.code || "");
    if (CODES[code]) rows = rows.filter((e) => e.event_code === code);
    if (body.unreviewed === true) rows = rows.filter((e) => !e.is_reviewed);
    if (typeof body.receiptId === "string" && body.receiptId) rows = rows.filter((e) => e.receipt_id === body.receiptId);
    rows.sort((a, b) => String(b.occurred_at_utc).localeCompare(String(a.occurred_at_utc)));
    const all = snap.docs.map((d) => d.data() || {}).filter((e) => e.severity !== "INFO");
    const people = new Map();
    for (const e of all) {
      const k = e.employee_id || "—";
      const p = people.get(k) || { who: k, risk: 0, count: 0, impact: 0 };
      p.risk += num(e.risk_score);
      p.count += 1;
      p.impact = r2(p.impact + num(e.financial_impact));
      people.set(k, p);
    }
    const out = (e) => ({
      id: e.id, event_code: e.event_code, label: (CODES[e.event_code] || {}).label || e.event_code, risk_score: e.risk_score, severity: e.severity,
      financial_impact: e.financial_impact, details: e.details || {}, video_deep_links: e.video_deep_links || [], occurred_at_utc: e.occurred_at_utc,
      delivery_status: e.delivery_status, is_reviewed: e.is_reviewed === true, reviewer_comment: e.reviewer_comment || "",
      employee_id: e.employee_id || "", receipt_id: e.receipt_id || "", pos_terminal_id: e.pos_terminal_id || "", shift_id: e.shift_id || "",
    });
    // Матрица сговора: личные смены сотрудников за тот же период.
    const shiftsSnap = await tenant(tid).collection("staffShifts").where("startedAt", ">=", Timestamp.fromMillis(now() - (days + 1) * DAY)).get().catch(() => ({ docs: [] }));
    const shifts = shiftsSnap.docs.map((d) => d.data() || {}).filter((x) => x.cancelled !== true)
      .map((x) => ({ employee: x.employeeId ? `staff:${x.employeeId}` : String(x.employeeName || ""), from: ms(x.startedAt), to: ms(x.endedAt) || Math.min(now(), ms(x.startedAt) + 16 * 3600000) }));
    const pairs = collusion(all.map((e) => ({ at: Date.parse(e.occurred_at_utc) })), shifts);
    return {
      days,
      collusion: pairs,
      kpi: {
        loss: r2(all.reduce((s, e) => s + num(e.financial_impact), 0)),
        critical: all.filter((e) => e.severity === "CRITICAL").length,
        high: all.filter((e) => e.severity === "HIGH").length,
        unreviewed: all.filter((e) => !e.is_reviewed).length,
        total: all.length,
      },
      people: [...people.values()].sort((a, b) => b.risk - a.risk).slice(0, 20),
      events: rows.slice(0, 200).map(out),
      codes: Object.entries(CODES).filter(([, c]) => c.severity !== "INFO").map(([id, c]) => ({ id, label: c.label, score: c.score, severity: c.severity })),
    };
  }

  /**
   * Общая база камер для кабинета, кассы и старого адреса /antifraud
   * (cameras/saveCameras): body = null — прочитать, иначе сохранить список.
   * Сохранение непустого списка — только с галочкой 152-ФЗ (один раз на заведение).
   */
  async function camerasApi(tid, req, decoded, body) {
    const d = await rawCfg(tid);
    if (body) {
      if (!Array.isArray(body.cameras)) throw new HttpError(400, "Нет списка камер");
      const cams = cleanVisionCameras(body.cameras);
      if (cams.length < Math.min(body.cameras.length, 32)) throw new HttpError(400, "Камера не сохранена: проверьте адрес (без логина и пароля), шаблон или ссылку просмотра (https, http — только в сети заведения)");
      const legal = cams.length ? await acceptLegal(tid, req, decoded, body, d) : null;
      await writeCameras(tid, cams, legal);
      stateCache.delete(tid);
      const who = clip(body.employeeName, 40) || "Кабинет";
      await tenant(tid).collection("auditLog").add({
        action: "cameras_changed", employeeName: who, sessionId: "", tableName: "", amount: 0,
        details: { count: cams.length, names: cams.map((c) => c.name).slice(0, 32) }, createdAt: Timestamp.fromMillis(now()),
      });
      return publicCfg(await rawCfg(tid));
    }
    return publicCfg(d);
  }

  /**
   * Перенос старых настроек (версия схемы VISION_SCHEMA): у камер, сохранённых
   * до Vision AI, появляется provider "local", касса получает новый вид
   * meta/cameras. Галочку 152-ФЗ задним числом не ставим — её отметит человек.
   */
  async function migrate() {
    const mark = db().collection("platformStatus").doc("visionSchema");
    const cur = (await mark.get()).data() || {};
    if (num(cur.version) >= VISION_SCHEMA) return { version: num(cur.version), moved: 0 };
    let moved = 0;
    const snap = await db().collection("tenants").get();
    for (const t of snap.docs) {
      const tid = t.id;
      const data = await rawCfg(tid).catch(() => ({}));
      if (!Array.isArray(data.cameras) || !data.cameras.length) continue;
      const cams = cleanVisionCameras(data.cameras);
      await cfgRef(tid).set({ cameras: cams }, { merge: true });
      await tenant(tid).collection("meta").doc("cameras").set({ cameras: publicCameras(cams) }, { merge: true });
      moved++;
    }
    await mark.set({ version: VISION_SCHEMA, at: Timestamp.fromMillis(now()), moved });
    return { version: VISION_SCHEMA, moved };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    const action = String(body.action || "get");
    // Касса (устройство-сотрудник) и управляющий: настройки камер и «Смотреть момент».
    // testEvent — «Проверить связь» на кассе: помеченное тестовое событие проходит весь путь.
    // events (лента нарушений с риском по каждому сотруднику) — только владелец и
    // администратор: касса её не запрашивает, а официант не должен видеть, кого
    // и за что отметил контроль.
    const staffActions = ["get", "saveCameras", "discover", "test", "testEvent"];
    // Касса — «Смотреть момент» у одного чека: события только этого чека,
    // без сводки риска по людям и матрицы сговора.
    const receiptOnly = action === "events" && typeof body.receiptId === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(body.receiptId);
    let narrow = false;
    if (staffActions.includes(action)) {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
    } else if (receiptOnly) {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
      narrow = !(await requireTenantRole(tid, decoded.uid, ["owner", "admin"]).then(() => true, () => false));
    } else {
      await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    }
    const d = await rawCfg(tid);
    const v = d.vision || {};

    if (action === "get") return sendJson(res, 200, publicCfg(d));

    if (action === "saveCameras") return sendJson(res, 200, await camerasApi(tid, req, decoded, body));

    if (action === "settings") {
      const s = body.settings && typeof body.settings === "object" ? body.settings : {};
      const provider = PROVIDERS[s.provider] ? s.provider : (PROVIDERS[v.provider] ? v.provider : "local");
      const patch = { provider, rules: cleanRules(s.rules || v.rules), channels: cleanChannels(s.channels || v.channels) };
      if (s.prerollSec !== undefined) patch.prerollSec = cleanPreroll(s.prerollSec);
      if (typeof s.enabled === "boolean") patch.enabled = s.enabled;
      if (patch.enabled) Object.assign(patch, await acceptLegal(tid, req, decoded, body, d) || {});
      if (typeof s.apiKey === "string" && s.apiKey.trim()) {
        const key = s.apiKey.trim();
        if (key.length > 400 || /\s/.test(key)) throw new HttpError(400, "Ключ облака не похож на токен");
        patch.apiKeyEnc = encrypt(key);
        patch.apiKeyMask = mask(key);
      }
      if (s.apiKey === "") { patch.apiKeyEnc = admin.firestore.FieldValue.delete(); patch.apiKeyMask = ""; }
      if (typeof s.trassirAddress === "string") {
        const a = s.trassirAddress.trim();
        if (a) { const u = checkUrl(a, { allowHttp }); if (typeof u === "string") throw new HttpError(400, `Адрес сервера TRASSIR: ${u}`); patch.trassirAddress = `${u.protocol}//${u.host}`; } else patch.trassirAddress = "";
      }
      if (typeof s.trassirLogin === "string") patch.trassirLogin = clip(s.trassirLogin, 60);
      if (typeof s.pushUrl === "string") {
        const p = s.pushUrl.trim();
        if (p) { const u = checkUrl(p, { allowHttp }); if (typeof u === "string") throw new HttpError(400, `Адрес облака для событий: ${u}`); patch.pushUrl = u.toString(); } else patch.pushUrl = "";
      }
      await cfgRef(tid).set({ vision: patch }, { merge: true });
      // Касса берёт преролл из meta/cameras (окно момента, VLC, Tapo).
      if (patch.prerollSec) await tenant(tid).collection("meta").doc("cameras").set({ prerollSec: patch.prerollSec }, { merge: true });
      await registerTenant(tid, patch.enabled === undefined ? v.enabled === true : patch.enabled);
      stateCache.delete(tid);
      return sendJson(res, 200, publicCfg(await rawCfg(tid)));
    }

    if (action === "inbound") {
      // Новый адрес и секрет подписи для умных камер. Секрет показываем один раз.
      if (v.inboundToken) await keysCol().doc(v.inboundToken).delete().catch(() => {});
      const token = newToken(32);
      const secret = `vsec_${newToken(40)}`;
      await keysCol().doc(token).set({ tenantId: tid, createdAt: Timestamp.fromMillis(now()) });
      await cfgRef(tid).set({ vision: { inboundToken: token, inboundSecretEnc: encrypt(secret), inboundSecretMask: mask(secret) } }, { merge: true });
      return sendJson(res, 200, { token, secret, path: `/api/v1/vision/inbound/${token}` });
    }

    if (action === "discover") {
      const provider = PROVIDERS[body.provider] ? body.provider : v.provider;
      let found;
      try {
        if (provider === "ivideon") {
          const token = typeof body.apiKey === "string" && body.apiKey.trim() ? body.apiKey.trim() : v.apiKeyEnc ? decrypt(v.apiKeyEnc) : "";
          if (!token) throw new HttpError(400, "Впишите токен Ivideon");
          found = await discoverIvideon(token, { allowPrivate });
        } else if (provider === "trassir_cloud") {
          const address = String(body.trassirAddress || v.trassirAddress || "");
          const login = String(body.trassirLogin || v.trassirLogin || "");
          const password = typeof body.apiKey === "string" && body.apiKey ? body.apiKey : v.apiKeyEnc ? decrypt(v.apiKeyEnc) : "";
          if (!address || !login || !password) throw new HttpError(400, "Впишите адрес сервера TRASSIR, логин и пароль");
          found = await discoverTrassir({ address, login, password }, { allowPrivate, allowHttp });
        } else {
          throw new HttpError(400, "Автопоиск есть у Ivideon и TRASSIR. Для регистратора и другого облака камеры добавляются вручную.");
        }
      } catch (e) {
        if (e instanceof HttpError) throw e;
        throw new HttpError(e.status || 502, e.status ? e.message : `Облако не ответило: ${clip(e.message, 120)}`);
      }
      // «Подключение в 2 клика»: новый ключ сработал — сохраняем его (шифром) и облако.
      if (typeof body.apiKey === "string" && body.apiKey.trim()) {
        const key = body.apiKey.trim().slice(0, 400);
        const patch = { provider, apiKeyEnc: encrypt(key), apiKeyMask: mask(key) };
        if (provider === "trassir_cloud") {
          const u = checkUrl(String(body.trassirAddress || ""), { allowHttp });
          if (typeof u !== "string") patch.trassirAddress = `${u.protocol}//${u.host}`;
          patch.trassirLogin = clip(body.trassirLogin, 60);
        }
        await cfgRef(tid).set({ vision: patch }, { merge: true });
        stateCache.delete(tid);
      }
      return sendJson(res, 200, { provider, cameras: found, apiKeyMask: mask(body.apiKey || "") || (v.apiKeyMask || "") });
    }

    if (action === "test") {
      // «Проверить связь»: облако (поиск камер) и вход событий (последнее событие камеры).
      const out = { provider: v.provider || "local", inbound: !!v.inboundToken, lastInboundAt: ms(v.lastInboundAt) || 0, cloud: null, cameras: cleanVisionCameras(d.cameras).length };
      if ((v.provider === "ivideon" || v.provider === "trassir_cloud") && v.apiKeyEnc) {
        try {
          const list = v.provider === "ivideon" ? await discoverIvideon(decrypt(v.apiKeyEnc), { allowPrivate })
            : await discoverTrassir({ address: v.trassirAddress, login: v.trassirLogin, password: decrypt(v.apiKeyEnc) }, { allowPrivate, allowHttp });
          out.cloud = { ok: true, count: list.length, online: list.filter((c) => c.status === "online").length };
        } catch (e) { out.cloud = { ok: false, error: clip(e.message, 160) }; }
      }
      return sendJson(res, 200, out);
    }

    if (action === "preroll") {
      // «Смотреть момент»: запись с 7, 10 или 15 секунд до события.
      const sec = cleanPreroll(body.prerollSec);
      await cfgRef(tid).set({ vision: { prerollSec: sec } }, { merge: true });
      await tenant(tid).collection("meta").doc("cameras").set({ prerollSec: sec }, { merge: true });
      stateCache.delete(tid);
      return sendJson(res, 200, { prerollSec: sec });
    }

    if (action === "events") {
      const list = await listEvents(tid, body);
      if (!narrow) return sendJson(res, 200, { ...list, prerollSec: cleanPreroll(v.prerollSec) });
      return sendJson(res, 200, { days: list.days, events: list.events.filter((e) => e.receipt_id === body.receiptId), codes: list.codes });
    }

    if (action === "review") {
      const id = String(body.eventId || "");
      if (!/^[a-f0-9]{24}$/.test(id)) throw new HttpError(400, "Нет события");
      const ref = events(tid).doc(id);
      if (!(await ref.get()).exists) throw new HttpError(404, "Событие не найдено");
      await ref.set({ is_reviewed: body.reviewed !== false, reviewer_comment: clip(body.comment, 500), reviewed_by: decoded.uid, reviewed_at: Timestamp.fromMillis(now()) }, { merge: true });
      return sendJson(res, 200, { ok: true });
    }

    if (action === "testEvent") {
      // Тестовое событие: проходит весь путь (запись, ссылки −7 с, доставка), помечено «тест».
      const st = await tenantState(tid, true) || { rules: cleanRules(v.rules), cams: cleanVisionCameras(d.cameras), tz: await tzOf(tid), channels: cleanChannels(v.channels), v };
      const at = now() - 5000;
      const ev = await recordEvent(tid, { key: `test:${tid}:${decoded.uid}:${at}`, code: "CASH_DRAWER_OPENED_NO_SALE", at, impact: 0, drawer: true, employee: "Тестовое событие", details: { reason: "test", test: true } }, st);
      return sendJson(res, 200, { ok: true, event: ev && { id: ev.id, occurred_at_utc: ev.occurred_at_utc, video_deep_links: ev.video_deep_links, delivery_status: ev.delivery_status } });
    }

    throw new HttpError(400, "Неизвестное действие");
  }

  /**
   * Данные для «ИИ-разборов» (kind vision): события за период и матрица сговора
   * одной точки, сжато. Сотрудники — номерами («Сотрудник №N»), события —
   * метками [E1]…; касса показывает у метки кнопку «Смотреть момент (−7 с)».
   */
  async function aiContext(tid, days = 7) {
    const data = await listEvents(tid, { days });
    const aliases = {};
    const num = new Map();
    const alias = (who) => {
      if (!who || who === "—") return "неизвестно";
      if (!num.has(who)) { num.set(who, num.size + 1); aliases[`Сотрудник №${num.size}`] = who; }
      return `Сотрудник №${num.get(who)}`;
    };
    const refs = {};
    const lines = data.events.slice(0, 60).map((e, i) => {
      const id = `E${i + 1}`;
      refs[id] = { id: e.id, video_deep_links: e.video_deep_links, occurred_at_utc: e.occurred_at_utc, label: e.label };
      const d = e.details || {};
      return `[${id}] ${e.occurred_at_utc} · ${e.label} · риск ${e.risk_score} (${e.severity}) · ${alias(e.employee_id)}${d.table ? ` · стол ${d.table}` : ""}${e.financial_impact ? ` · ${e.financial_impact} ₽` : ""}${e.is_reviewed ? " · проверено" : ""}`;
    });
    const pairs = data.collusion.map((p) => `${alias(p.a)} + ${alias(p.b)}: ${p.incidents} инцидентов за ${p.hours} ч вместе, в ${p.ratio} раза чаще нормы заведения`);
    const text = [
      `Видеоконтроль и антифрод за ${data.days} дн.: всего ${data.kpi.total}, критичных ${data.kpi.critical}, важных ${data.kpi.high}, не проверено ${data.kpi.unreviewed}, возможные потери ${data.kpi.loss} ₽.`,
      "События (метка в квадратных скобках — ссылка на запись; упоминай метку, например [E2], когда говоришь о событии):",
      ...(lines.length ? lines : ["событий нет"]),
      "Матрица сговора (пары в одной смене, инциденты чаще нормы в 2,5+ раза):",
      ...(pairs.length ? pairs : ["подозрительных пар нет"]),
      "Видео ты не видишь и не описываешь — только эти записи. Не называй людей виновными: говори «проверить запись».",
    ].join("\n");
    return { text, refs, aliases };
  }

  function stop() {
    stopped = true;
    for (const tid of [...watchers.keys()]) unwatchTenant(tid);
  }

  return { handle, camerasApi, migrate, aiContext, listEvents, handleInbound, tick, start, stop, restartWatchers, scanTenant, dispatchTenant, recordEvent, handleAudit, settleMotion, cleanup, publicCfg, pendingMotion };
}

module.exports = {
  createVision, scoreAudit, serialVoids, overstays, cashNear, deepLinks, cleanVisionCameras, publicCameras, cleanLiveUrl, cleanRemoteUrl, liveKindOf,
  verifySignature, parseInbound, collusion, signSvg, signHtml, discoverIvideon, discoverTrassir, mask, cleanRules, cleanChannels, alertTextOf,
  CODES, PROVIDERS, RULE_DEFAULTS, PREROLL_MS, LIVE_KINDS, VISION_SCHEMA,
};
