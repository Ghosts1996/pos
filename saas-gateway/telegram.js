"use strict";
/**
 * Telegram-боты заведений. У каждого заведения свой бот (токен владелец
 * вводит в кабинете), свой чат владельца и своя рабочая группа сотрудников.
 *
 * Изоляция заведений:
 *  - Telegram шлёт обновления каждого бота на свой адрес
 *    /tgHook/<tenantId> с секретом этого заведения (заголовок
 *    X-Telegram-Bot-Api-Secret-Token) — чужой секрет не пройдёт;
 *  - отвечаем и пишем только токеном этого заведения и только в чаты,
 *    привязанные к нему одноразовым кодом из кабинета;
 *  - управлять ботом (отчёты, привязка чатов, кнопки заказов) могут только
 *    те, чей Telegram ID владелец вписал в кабинете (allowed): даже в
 *    рабочей группе чужой человек кнопку не нажмёт;
 *  - один бот (botId) — одно заведение: второй раз тот же токен не примем.
 *
 * Токен в базе — только зашифрованным (AES-256-GCM). Ключ живёт на сервере
 * в РФ: TELEGRAM_SECRET_KEY или файл /var/lib/zalpos/telegram.key (0600).
 *
 * 152-ФЗ: в Telegram не уходят имена и телефоны гостей и адреса. Карточка
 * доставки — номер заказа, позиции, сумма, статус. Адрес курьер открывает
 * кнопкой: подписанная ссылка на наш сервер в РФ, действует 12 часов.
 *
 * Что умеет:
 *  - группа сотрудников: карточка каждого заказа с собой/доставки с
 *    кнопками «следующий шаг», «Назначить курьера», «Адрес»; статус
 *    меняется в кассе сразу (Firestore), а нажатие на кассе обновляет
 *    карточку;
 *  - чат владельца: меню отчётов (выручка, средний чек, доли цехов,
 *    посадка, смена, доставка, касса; «Ещё»: вчера, неделя, топ продаж,
 *    склад на исходе, брони, отмены и скидки, отзывы), начало и конец
 *    смен, сигналы об отменах, закрытии без оплаты, возвратах и больших
 *    скидках, итоги смены сразу после Z-отчёта (не закрыли — в 10:00), напоминание о незакрытой смене кассы.
 *
 * Сеть заведений: один бот на всю сеть. Подключают его в любой точке —
 * он видит все точки (tenants.chainId). Владелец кнопкой «📍» выбирает
 * точку или «Все точки» (сводка по сети); сигналы, смены и заказы
 * приходят от всех точек с подписью точки. Рабочая группа — своя у
 * точки (staffChats) или общая — группа точки, где подключён бот.
 *
 * Данные: telegramBots/{tenantId} (настройки; у сети — tenantId точки,
 * где подключён бот, и chainId), …/cards/{sessionId} (карточки
 * доставки), telegramLinks/{code} (коды привязки, 30 минут). Отчёты
 * считаются из копии чеков на сервере (telegram-cache/, KEEP_DAYS суток):
 * каждый чек читается из Firestore один раз, а не при каждом отчёте.
 */
const crypto = require("crypto");
const reviewsLib = require("./reviews");
const fs = require("fs");
const path = require("path");
const { sessionBill } = require("./guest-pay");
const flow = require("./delivery-flow");
const pricing = require("./delivery-pricing");
const { createMaxApi, MaxUnreachable } = require("./max-bot");
const { createBotMemory } = require("./bot-memory");

// Адрес Bot API. С серверов в РФ api.telegram.org бывает недоступен —
// тогда сюда ставится свой ретранслятор (TELEGRAM_API_BASE в
// /etc/saas-gateway.env), например Cloudflare Worker, пересылающий запросы
// на api.telegram.org как есть.
const API_BASE = (process.env.TELEGRAM_API_BASE || "https://api.telegram.org").replace(/\/+$/, "");
// Куда Telegram шлёт нажатия кнопок и сообщения. Если до сервера в РФ
// Telegram не достучится, сюда ставится тот же ретранслятор
// (TELEGRAM_HOOK_BASE=<адрес ретранслятора>/hook) — он перешлёт на /tgHook.
const HOOK_BASE = (process.env.TELEGRAM_HOOK_BASE || "").replace(/\/+$/, "");
const API_TIMEOUT_MS = 20000;
/** Соединение не установилось — запрос до Telegram не дошёл, повтор не задвоит. */

/** Марка камеры → официальное приложение: как kCameraOfficialApps в кассе (сверяет test.telegram.js). */
const CAMERA_APPS = {
  tapo: ["Tapo", "com.tplink.iot"], vigi: ["VIGI", "com.tplink.vigi"], xiaomi: ["Mi Home", "com.xiaomi.smarthome"],
  aqara: ["Aqara Home", "com.lumiunited.aqarahome.play"], reolink: ["Reolink", "com.mcu.reolink"], "ezviz-cloud": ["EZVIZ", "com.ezviz"],
  "imou-cloud": ["Imou Life", "com.mm.android.smartlifeiot"], hikvision: ["Hik-Connect", "com.connect.enduser"],
  ltv: ["Hik-Connect", "com.connect.enduser"], annke: ["Hik-Connect", "com.connect.enduser"], dahua: ["DMSS", "com.mm.android.DMSS"],
  rvi: ["DMSS", "com.mm.android.DMSS"], xmeye: ["XMEye", "com.mobile.myeye"], eufy: ["Eufy Security", "com.oceanwing.battery.cam"],
};

function isConnectFail(e) {
  const c = String((e && e.cause && e.cause.code) || "");
  return /UND_ERR_CONNECT_TIMEOUT|ECONNREFUSED|ENETUNREACH|EHOSTUNREACH|EAI_AGAIN|ENOTFOUND/.test(c);
}

class TelegramUnreachable extends Error {}

const DAY_START_HOUR = 6; // рабочие сутки 06:00–06:00: ночная смена — один день
const SUMMARY_HOUR = 10;
const BIG_DISCOUNT_PERCENT = 20;
const ADDRESS_LINK_TTL_MS = 12 * 3600 * 1000;
// Ссылка курьеру: геолокация с его телефона; живёт весь рабочий день доставки.
const COURIER_LINK_TTL_MS = 10 * 3600 * 1000;
// Позиция старше этого срока на карте не показываем.
const COURIER_FRESH_MS = 10 * 60 * 1000;
// Живая точка в чате: Telegram сам гасит её через 3 часа.
const COURIER_LIVE_PERIOD_S = 3 * 3600;
// Правка живой точки — не чаще раза в 15 с (иначе Telegram режет запросы).
const COURIER_LIVE_EDIT_MS = 15 * 1000;
// «👤 Кто» — имя сотрудника на странице сервера в РФ: в Telegram (серверы за
// рубежом) имён сотрудников и гостей не отправляем.
const WHO_LINK_TTL_MS = 14 * 24 * 3600 * 1000;
const TAKEAWAY_TABLE = "takeaway";
const MAX_ALLOWED = 30;
const POSITIONS = { waiter: "официант", hookah_master: "кальянщик", bartender: "бармен", universal: "универсал" };

// Смена кассы открыта дольше — её, скорее всего, забыли закрыть: продажи
// новых дней копятся в старой смене. Личная смена сотрудника — так же.
const STALE_CASH_SHIFT_MS = 20 * 3600 * 1000;
const STALE_STAFF_SHIFT_MS = 16 * 3600 * 1000;
const DAY_MS = 24 * 3600 * 1000;
// Лимит сообщения Telegram — 4096 символов.
const TEXT_LIMIT = 3900;
// Копия чеков на сервере (см. «копия данных точки»): сколько прошедших
// рабочих суток держать и где. Папка переживает обновления сервера.
const KEEP_DAYS = 15;
const CACHE_DIR = process.env.TELEGRAM_CACHE_DIR || path.join(__dirname, "telegram-cache");
// Поля чека, нужные отчётам. Имён, телефонов и адресов гостей в копии нет.
const SALE_FIELDS = ["status", "tableId", "orderType", "refunded", "refundCashOut", "refundOf", "closedWithoutPayment", "training", "discountPercent",
  "paymentCash", "paymentCard", "paymentTerminal", "terminalBank", "paymentComp", "paymentAggregator", "paymentDeposit", "paymentDebt", "tipsCash"];
const msOf = (v) => { const d = toDate(v); return d ? d.getTime() : 0; };
function saleOf(id, d) {
  const s = { id, closedAt: msOf(d.closedAt), refundedAt: msOf(d.refundedAt) };
  for (const k of SALE_FIELDS) if (d[k] !== undefined && d[k] !== null) s[k] = d[k];
  s.orderItems = (Array.isArray(d.orderItems) ? d.orderItems : [])
    .map((i) => ({ name: i.name, price: i.price, qty: i.qty, kind: i.kind, noPromo: i.noPromo === true,
      ...(i.menuItemId === "zalpos_service" ? { menuItemId: i.menuItemId } : {}), ...(pricing.isFeeLine(i) ? { fee: true } : {}) }));
  return s;
}

// Как часто бот сети перечитывает список точек (новая точка, своя группа).
// Реже — меньше чтений из суточной квоты Firestore; точки добавляют редко.
const POINTS_RESYNC_MS = 30 * 60 * 1000;
const HOOK_CHECK_MS = 15 * 60 * 1000; // проверка вебхука бота заведения

const MENU = {
  revenue: "💰 Выручка сегодня",
  avg: "🧾 Средний чек",
  kinds: "🍽 Кухня · Бар · Кальяны",
  seating: "🪑 Посадка",
  shift: "👥 Текущая смена",
  delivery: "🛵 Доставка",
  cash: "💵 Касса сейчас",
  more: "📊 Ещё отчёты",
};
// «Ещё отчёты» — кнопками под сообщением (callback r:<ключ>).
const MORE = [
  ["yesterday", "📅 Вчера"], ["week", "📆 Неделя"],
  ["top", "🏆 Топ продаж"], ["stock", "📦 Склад на исходе"],
  ["bookings", "📖 Брони сегодня"], ["voids", "⚠️ Отмены и скидки"],
  ["reviews", "⭐ Отзывы"],
];
const POINT_MARK = "📍";

// ---------------------------------------------------------------- оформление

const escHtml = (v) => String(v ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const stripHtml = (v) => String(v || "").replace(/<[^<>]+>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");

/**
 * Текст отчёта или сигнала → HTML Telegram: заголовок (первая строка со
 * значка) — жирным, «Подпись: значение» — подпись жирным, «Раздел:» —
 * жирным, «📍 Точка: …» — точка жирным. Весь текст сначала экранируется,
 * поэтому названия блюд и точек с «<» или «&» ничего не ломают.
 */
function fmtTg(text) {
  let firstDone = false;
  return String(text || "").split("\n").map((raw) => {
    let line = escHtml(raw);
    if (!raw.trim()) return line;
    const isFirst = !firstDone;
    firstDone = true;
    if (isFirst && /^\p{Extended_Pictographic}/u.test(raw)) {
      // Длинный сигнал — жирным только «о чём»: до первой точки.
      const cut = line.indexOf(". ");
      return line.length > 70 && cut > 0 ? `<b>${line.slice(0, cut + 1)}</b>${line.slice(cut + 1)}` : `<b>${line}</b>`;
    }
    if (/^[^•\d].{0,40}:$/.test(raw.trim())) return `<b>${line}</b>`;
    const point = line.match(/^(📍 )([^:]{1,60}):( .*)$/u);
    if (point) return `${point[1]}<b>${point[2]}</b>:${point[3]}`;
    const label = line.match(/^([А-ЯЁA-Z][^:•\n]{1,34}):( .+)$/);
    if (label) return `<b>${label[1]}:</b>${label[2]}`;
    return line;
  }).join("\n");
}

/** Клавиатура отчётов; pointLabel — у сети, кнопка выбора точки сверху. */
function menuKeyboard(pointLabel = "") {
  const keyboard = [];
  if (pointLabel) keyboard.push([{ text: `${POINT_MARK} ${pointLabel}` }]);
  keyboard.push(
    [{ text: MENU.revenue }, { text: MENU.avg }],
    [{ text: MENU.kinds }, { text: MENU.seating }],
    [{ text: MENU.shift }, { text: MENU.delivery }],
    [{ text: MENU.cash }, { text: MENU.more }],
  );
  return { keyboard, resize_keyboard: true, is_persistent: false };
}

/**
 * Главное меню — карточкой с сеткой кнопок под сообщением (как у
 * современных ботов): главное — широкой цветной кнопкой, остальное парами.
 * style — цвет кнопки Telegram (primary — синяя, success — зелёная,
 * danger — красная); старые клиенты его просто не показывают, в MAX —
 * intent. Нажатие — callback m:<отчёт>.
 */
function homeKeyboard(pointLabel = "") {
  const b = (key, text, style) => ({ text, callback_data: `m:${key}`, ...(style ? { style } : {}) });
  const label = (k) => MENU[k] || (MORE.find(([m]) => m === k) || [])[1] || k;
  const rows = [];
  if (pointLabel) rows.push([b("point", `${POINT_MARK} ${pointLabel} · сменить`)]);
  rows.push(
    [b("revenue", label("revenue"), "primary")],
    [b("avg", label("avg")), b("cash", label("cash"))],
    [b("kinds", label("kinds"))],
    [b("seating", label("seating")), b("shift", label("shift"))],
    [b("delivery", label("delivery"), "success")],
    [b("yesterday", label("yesterday")), b("week", label("week"))],
    [b("top", label("top")), b("bookings", label("bookings"))],
    [b("stock", label("stock")), b("voids", label("voids"), "danger")],
    [b("reviews", label("reviews")), b("help", "📘 Помощь")],
  );
  return { inline_keyboard: rows };
}

/** Под отчётом из меню: обновить и вернуться в меню. */
function reportKeyboard(key) {
  return { inline_keyboard: [[{ text: "🔄 Обновить", callback_data: `m:${key}` }, { text: "🏠 Меню", callback_data: "m:home", style: "primary" }]] };
}

function moreKeyboard() {
  const rows = [];
  for (let i = 0; i < MORE.length; i += 2) rows.push(MORE.slice(i, i + 2).map(([k, t]) => ({ text: t, callback_data: `r:${k}` })));
  return { inline_keyboard: rows };
}

const clip = (text) => (text.length > TEXT_LIMIT ? `${text.slice(0, TEXT_LIMIT)}\n…(не поместилось — выберите отдельную точку)` : text);
const UNITS = { g: "г", kg: "кг", ml: "мл", l: "л", pcs: "шт" };
const qtyText = (v, unit) => `${(Number(v) || 0).toLocaleString("ru-RU", { maximumFractionDigits: 2 })} ${UNITS[unit] || unit || ""}`.trim();

/** Копейки — только когда они есть: суммы бота сходятся с Z-отчётом кассы. */
const rub = (v) => {
  const n = Math.round((Number(v) || 0) * 100) / 100 || 0;
  return `${n.toLocaleString("ru-RU", { minimumFractionDigits: Number.isInteger(n) ? 0 : 2, maximumFractionDigits: 2 })} ₽`;
};
/** Средний чек — целыми рублями. */
const rubAvg = (v) => rub(Math.round(Number(v) || 0));
const toDate = (v) => (v && typeof v.toDate === "function" ? v.toDate() : v instanceof Date ? v
  : typeof v === "number" && v > 0 ? new Date(v) : null);

// ---------------------------------------------------------------- доступ

/**
 * Кто управляет ботом: [{ id, name, role }] — Telegram ID, вписанные
 * владельцем в кабинете. role 'owner' — владелец или управляющий: отчёты,
 * уведомления, привязка чатов, кнопки; 'staff' — сотрудник: только кнопки
 * заказов в рабочей группе. До появления списка — владельцы, уже
 * привязавшие личный чат (личный чат в Telegram = ID пользователя).
 */
function allowedList(cfg) {
  if (Array.isArray(cfg && cfg.allowed)) return cfg.allowed;
  return ((cfg && cfg.ownerChats) || []).map((c) => ({ id: c.id, name: c.name || "", role: "owner" }));
}

const roleOf = (cfg, userId) => {
  const a = allowedList(cfg).find((x) => x.id === userId);
  return a ? a.role : null;
};

/** Список из кабинета → проверенный: ID — положительное число до 15 цифр, без повторов. */
function parseAllowed(raw, HttpError, idName = "Telegram ID") {
  if (!Array.isArray(raw)) throw new HttpError(400, "Список доступа не передан");
  if (raw.length > MAX_ALLOWED) throw new HttpError(400, `Не больше ${MAX_ALLOWED} человек`);
  const out = [];
  const seen = new Set();
  for (const a of raw) {
    const idStr = String(a && a.id != null ? a.id : "").trim();
    if (!/^[1-9]\d{0,14}$/.test(idStr)) {
      throw new HttpError(400, `«${idStr.slice(0, 20) || "пусто"}» — не ${idName}. Это число, его пришлёт ваш бот в ответ на /id`);
    }
    const id = Number(idStr);
    if (seen.has(id)) continue;
    seen.add(id);
    const name = String((a && a.name) || "").replace(/[\u0000-\u001f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, 40);
    out.push({ id, name, role: a && a.role === "staff" ? "staff" : "owner" });
  }
  return out;
}

// ---------------------------------------------------------------- шифрование

/** AES-256-GCM: "v1:" + base64(iv | tag | шифротекст). */
function encrypt(key, text) {
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv("aes-256-gcm", key, iv);
  const ct = Buffer.concat([c.update(String(text), "utf8"), c.final()]);
  return `v1:${Buffer.concat([iv, c.getAuthTag(), ct]).toString("base64")}`;
}

function decrypt(key, enc) {
  const raw = Buffer.from(String(enc).replace(/^v1:/, ""), "base64");
  const d = crypto.createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
  d.setAuthTag(raw.subarray(12, 28));
  return Buffer.concat([d.update(raw.subarray(28)), d.final()]).toString("utf8");
}

let cachedKey = null;
/** Ключ шифрования токенов: TELEGRAM_SECRET_KEY в /etc/saas-gateway.env
 *  (создаётся задачей обслуживания сервера) или файл TELEGRAM_KEY_FILE.
 *  Сами ключ не создаём: потерянный ключ — нерасшифруемые токены. */
function secretKey() {
  if (cachedKey) return cachedKey;
  const env = (process.env.TELEGRAM_SECRET_KEY || "").trim();
  if (env) return (cachedKey = crypto.createHash("sha256").update(env).digest());
  const file = process.env.TELEGRAM_KEY_FILE;
  if (file) {
    const k = fs.readFileSync(file);
    if (k.length === 32) return (cachedKey = k);
  }
  throw new Error("TELEGRAM_SECRET_KEY не задан на сервере");
}

/** Подпись ссылки на адрес доставки: заведение, заказ, срок. */
function addressSig(key, tenantId, sessionId, exp) {
  return crypto.createHmac("sha256", key).update(`addr|${tenantId}|${sessionId}|${exp}`).digest("hex").slice(0, 32);
}

/** Подпись ссылки на гостя брони (имя и телефон — страница на сервере в РФ). */
function bookingSig(key, tenantId, resId, exp) {
  return crypto.createHmac("sha256", key).update(`book|${tenantId}|${resId}|${exp}`).digest("hex").slice(0, 32);
}

/** Подпись ссылки курьеру (передача геолокации): заведение, заказ, срок. */
function courierSig(key, tenantId, sessionId, exp) {
  return crypto.createHmac("sha256", key).update(`crr|${tenantId}|${sessionId}|${exp}`).digest("hex").slice(0, 32);
}

function whoSig(key, tenantId, what, id, exp) {
  return crypto.createHmac("sha256", key).update(`who|${tenantId}|${what}|${id}|${exp}`).digest("hex").slice(0, 32);
}

/** Должность словами — вместо имени в сообщениях Telegram. */
function roleLabel(emp) {
  const e = emp || {};
  return POSITIONS[e.position] || (e.role === "admin" ? "администратор" : "сотрудник");
}

function sigOk(given, expected) {
  const a = Buffer.from(String(given || ""));
  const b = Buffer.from(String(expected || ""));
  return a.length === b.length && b.length > 0 && crypto.timingSafeEqual(a, b);
}

// ---------------------------------------------------------------- время

function localParts(date, tz) {
  const f = new Intl.DateTimeFormat("ru-RU", {
    timeZone: tz || "Europe/Moscow", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
  const p = Object.fromEntries(f.formatToParts(date).map((x) => [x.type, x.value]));
  return { y: +p.year, m: +p.month, d: +p.day, h: +p.hour, min: +p.minute };
}

function tzOffsetMin(date, tz) {
  const f = new Intl.DateTimeFormat("en-US", {
    timeZone: tz || "Europe/Moscow", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  });
  const p = Object.fromEntries(f.formatToParts(date).map((x) => [x.type, x.value]));
  return Math.round((Date.UTC(+p.year, +p.month - 1, +p.day, +p.hour, +p.minute, +p.second) - date.getTime()) / 60000);
}

/** Начало текущих рабочих суток (06:00 по местному времени). */
function businessDayStart(now, tz) {
  const lp = localParts(now, tz);
  let start = Date.UTC(lp.y, lp.m - 1, lp.d, DAY_START_HOUR, 0, 0) - tzOffsetMin(now, tz) * 60000;
  if (lp.h < DAY_START_HOUR) start -= 24 * 3600 * 1000;
  return new Date(start);
}

/** Закончившиеся рабочие сутки: ключ (дата начала), интервал, подпись. */
function lastBusinessDay(now, tz) {
  const end = businessDayStart(now, tz);
  const start = new Date(end.getTime() - 24 * 3600 * 1000);
  const sp = localParts(new Date(start.getTime() + 3600000), tz);
  const dd = String(sp.d).padStart(2, "0");
  const mm = String(sp.m).padStart(2, "0");
  return { key: `${sp.y}-${mm}-${dd}`, start, end, label: `${dd}.${mm}` };
}

/** Ключ рабочих суток (дата их начала), в которые попадает момент. */
function businessDayKeyOf(date, tz) {
  return lastBusinessDay(new Date(businessDayStart(date, tz).getTime() + 24 * 3600 * 1000), tz).key;
}

/**
 * Итоги за рабочие сутки key уже отправлены? Ключи — «ГГГГ-ММ-ДД», поэтому
 * сравниваются строкой: отметка более поздних суток (смену закрыли Z-отчётом
 * днём следующих суток) тоже закрывает утренние итоги за прошедшие сутки.
 */
function summaryDone(last, key) {
  return !!last && !!key && String(last) >= String(key);
}

/** Более поздняя из двух отметок итогов (не даём отметке уехать назад). */
function laterDay(a, b) {
  return summaryDone(a, b) ? String(a || "") : String(b || "");
}

/**
 * Подпись итогов закрытой смены кассы: «смены №12 · 20.11, 14:02–02:15».
 * null — смена не закрыта или без времени.
 */
function shiftSummaryLabel(sh, tz) {
  const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : v instanceof Date ? v.getTime() : Number(v) || 0);
  const opened = ms(sh && sh.openedAt);
  const closed = ms(sh && sh.closedAt);
  if (!sh || sh.status !== "closed" || !opened || !closed || closed < opened) return null;
  const op = localParts(new Date(opened), tz);
  const day = `${String(op.d).padStart(2, "0")}.${String(op.m).padStart(2, "0")}`;
  return { opened, closed, label: `смены · ${day}, ${hhmm(new Date(opened), tz)}–${hhmm(new Date(closed), tz)}` };
}

const hhmm = (date, tz) => {
  const p = localParts(date, tz);
  return `${String(p.h).padStart(2, "0")}:${String(p.min).padStart(2, "0")}`;
};

// ---------------------------------------------------------------- тексты (чистые функции)

/** Номер заказа: порядковый (sessions.orderNo), у старых — хвост id. Как orderNumberLabel в кассе. */
const orderNo = (sessionId, no = 0) => (Number(no) > 0 ? String(Math.trunc(no)) : String(sessionId).slice(-4).toUpperCase());

/**
 * Деньги чеков: выручка, чеки, оплаты, доли цехов.
 *
 * С периодом { from, to } (мс) — как Z-отчёт кассы: продажи — чеки, закрытые
 * за период (и те, что вернули позже); возвраты — оформленные за период, за
 * какой бы день ни был чек; выручка = продажи − возвраты. Период берётся и
 * из массива, который вернул closedSince (sessions.period).
 */
function salesStats(sessions, excludeTobacco = true, period = sessions && sessions.period) {
  const inPeriod = (v) => { const ms = msOf(v); return ms >= period.from && ms < period.to; };
  const st = { revenue: 0, gross: 0, checks: 0, cash: 0, card: 0, terminal: 0, comp: 0, aggregator: 0, deposit: 0, debt: 0, unpaid: 0, unpaidSum: 0,
    refunds: 0, refundSum: 0, discount: 0, takeaway: 0, delivery: 0, kinds: { kitchen: 0, bar: 0, hookah: 0, service: 0 }, items: new Map(),
    itemQty: new Map(), terminalBanks: new Map() };
  for (const s of sessions) {
    // Отменённый заказ с собой/доставки тоже получает closedAt, но денег
    // не принёс — как и в кабинете (там только status == "closed").
    // Отменённый и снова открытый чек — не продажа (как в Z-отчёте кассы).
    if (s.status === "cancelled" || s.status === "active") continue;
    // Учебный чек стажёра — не продажа и не возврат (касса его тоже не считает).
    if (s.training === true) continue;
    const bill = sessionBill(s, excludeTobacco);
    if (period) {
      // Старые чеки без даты возврата — возврат в день закрытия, как раньше.
      // Закрытый без оплаты чек в возвраты не идёт — денег по нему не было.
      if (s.refunded && !s.closedWithoutPayment && inPeriod(s.refundedAt || s.closedAt)) { st.refunds++; st.refundSum += bill; }
      if (!inPeriod(s.closedAt)) continue; // в периоде только возврат
    } else if (s.refunded) { st.refunds++; st.refundSum += bill; continue; }
    if (s.closedWithoutPayment) { st.unpaid++; st.unpaidSum += bill; continue; }
    if (!s.refundOf) st.checks++; // возврат отдельных блюд — не ещё одна продажа
    st.revenue += bill;
    st.cash += Number(s.paymentCash) || 0;
    st.card += Number(s.paymentCard) || 0;
    st.terminal += Number(s.paymentTerminal) || 0;
    // Через какой банк прошёл терминал (sessions.terminalBank) — для сверки.
    if ((Number(s.paymentTerminal) || 0) > 0) {
      const bank = String(s.terminalBank || "").trim() || "банк не указан";
      st.terminalBanks.set(bank, (st.terminalBanks.get(bank) || 0) + Number(s.paymentTerminal));
    }
    st.comp += Number(s.paymentComp) || 0;
    // Агрегатор доставки (Яндекс Еда и др.): деньги переведёт он, позже.
    st.aggregator += Number(s.paymentAggregator) || 0;
    // Депозит и долг гостей (касса SaaS) — не живые деньги смены.
    st.deposit += Number(s.paymentDeposit) || 0;
    st.debt += Number(s.paymentDebt) || 0;
    if (s.orderType === "takeaway" && !s.refundOf) st.takeaway++;
    if (s.orderType === "delivery" && !s.refundOf) st.delivery++;
    let full = 0;
    for (const i of s.orderItems || []) {
      const sum = (Number(i.price) || 0) * (Number(i.qty) || 0);
      full += sum;
      // Топ и доли — что действительно продали: возвращённый чек не в них.
      if (s.refunded) continue;
      // Плата за доставку — в выручке, но не блюдо: не в топе и не в долях цехов.
      // И процент за обслуживание — тоже не блюдо.
      if (i.fee || pricing.isFeeLine(i) || i.menuItemId === "zalpos_service") continue;
      const kind = ["hookah", "bar", "service"].includes(i.kind) ? i.kind : "kitchen";
      st.kinds[kind] += sum;
      const name = i.name || "—";
      st.items.set(name, (st.items.get(name) || 0) + sum);
      st.itemQty.set(name, (st.itemQty.get(name) || 0) + (Number(i.qty) || 0));
    }
    st.discount += Math.max(0, full - bill);
  }
  st.gross = st.revenue;
  if (period) st.revenue -= st.refundSum;
  return st;
}

/** Средний чек — по продажам, без вычета возвратов (как в Z-отчёте). */
const avgCheck = (st) => (st.checks ? (st.gross || st.revenue) / st.checks : 0);

/** Что не так за сутки: удалённые позиции, закрытие без оплаты, возвраты. */
function summaryWarnings(st, audit) {
  const voids = (audit || []).filter((a) => a.action === "order_item_voided" || a.action === "order_item_removed");
  const voidSum = voids.reduce((a, x) => a + (Number(x.amount) || 0), 0);
  const warn = [];
  if (voids.length) warn.push(`удалено позиций: ${voids.length} на ${rub(voidSum)}`);
  if (st.unpaid) warn.push(`закрыто без оплаты: ${st.unpaid} на ${rub(st.unpaidSum)}`);
  if (st.refunds) warn.push(`возвратов: ${st.refunds} на ${rub(st.refundSum)}`);
  return warn;
}

function payLines(st) {
  return [
    st.cash ? `наличные ${rub(st.cash)}` : "",
    st.card ? `карта ${rub(st.card)}` : "",
    st.terminal ? `терминал/СБП ${rub(st.terminal)}` : "",
    st.aggregator ? `агрегаторы ${rub(st.aggregator)}` : "",
    st.deposit ? `с депозитов ${rub(st.deposit)}` : "",
    st.debt ? `в долг ${rub(st.debt)}` : "",
    st.comp ? `за счёт заведения ${rub(st.comp)}` : "",
  ].filter(Boolean);
}

/** Топ позиций по выручке: [[название, сумма, штук]]. */
function topItems(stats, n = 5) {
  const sum = new Map();
  const qty = new Map();
  for (const st of stats) {
    for (const [k, v] of st.items) sum.set(k, (sum.get(k) || 0) + v);
    for (const [k, v] of st.itemQty || []) qty.set(k, (qty.get(k) || 0) + v);
  }
  return [...sum.entries()].sort((a, b) => b[1] - a[1]).slice(0, n).map(([k, v]) => [k, v, qty.get(k) || 0]);
}

/**
 * Итоги сети за сутки: сумма по всем точкам и строка на каждую точку.
 * points: [{ name, sessions, audit, excludeTobacco, notes }].
 */
function buildChainSummary({ chainName, label, points }) {
  const per = points.map((p) => ({ ...p, st: salesStats(p.sessions || [], p.excludeTobacco !== false) }));
  const total = per.reduce((a, p) => {
    for (const k of ["revenue", "gross", "checks", "cash", "card", "terminal", "aggregator", "comp", "discount"]) a[k] += p.st[k];
    return a;
  }, { revenue: 0, gross: 0, checks: 0, cash: 0, card: 0, terminal: 0, aggregator: 0, comp: 0, discount: 0 });
  const lines = [
    `📊 Сеть «${chainName || "Сеть"}» — итоги ${label}`,
    "",
    `Выручка: ${rub(total.revenue)}`,
    `Чеков: ${total.checks}${total.checks ? ` · средний чек ${rubAvg(total.gross / total.checks)}` : ""}`,
  ];
  const pays = payLines(total);
  if (pays.length) lines.push(`Оплаты: ${pays.join(", ")}`);
  if (total.discount >= 1) lines.push(`Скидки: ${rub(total.discount)}`);
  lines.push("");
  for (const p of per) {
    lines.push(p.st.checks
      ? `${POINT_MARK} ${p.name}: ${rub(p.st.revenue)} · ${p.st.checks} чек. · средний ${rubAvg(avgCheck(p.st))}`
      : `${POINT_MARK} ${p.name}: продаж не было`);
  }
  const top = topItems(per.map((p) => p.st));
  if (top.length) {
    lines.push("", "Топ продаж сети:");
    top.forEach(([n, v], idx) => lines.push(`${idx + 1}. ${n} — ${rub(v)}`));
  }
  const warn = [];
  for (const p of per) {
    for (const w of [...summaryWarnings(p.st, p.audit), ...(p.notes || [])]) warn.push(`• ${p.name}: ${w}`);
  }
  if (warn.length) lines.push("", "⚠️ Обратите внимание:", ...warn);
  return lines.join("\n");
}

function buildSummary({ venueName, label, sessions, audit, excludeTobacco = true, notes = [] }) {
  const st = salesStats(sessions, excludeTobacco);
  const lines = [
    `📊 ${venueName} — итоги ${label}`,
    "",
    `Выручка: ${rub(st.revenue)}`,
    `Чеков: ${st.checks}${st.checks ? ` · средний чек ${rubAvg(avgCheck(st))}` : ""}`,
  ];
  const pays = payLines(st);
  if (pays.length) lines.push(`Оплаты: ${pays.join(", ")}`);
  const banks = [...st.terminalBanks.entries()];
  if (banks.some(([b]) => b !== "банк не указан")) {
    lines.push(`Терминал по банкам: ${banks.map(([b, v]) => `${b} ${rub(v)}`).join(", ")}`);
  }
  if (st.takeaway || st.delivery) lines.push(`С собой: ${st.takeaway} · доставка: ${st.delivery}`);
  if (st.discount >= 1) lines.push(`Скидки: ${rub(st.discount)}`);
  const top = [...st.items.entries()].sort((a, b) => b[1] - a[1]).slice(0, 5);
  if (top.length) {
    lines.push("", "Топ продаж:");
    top.forEach(([n, v], idx) => lines.push(`${idx + 1}. ${n} — ${rub(v)}`));
  }
  const warn = [...summaryWarnings(st, audit), ...notes];
  if (warn.length) lines.push("", "⚠️ Обратите внимание:", ...warn.map((w) => `• ${w}`));
  if (!st.checks && !warn.length) lines.push("", "Продаж не было.");
  return lines.join("\n");
}

/**
 * Итоги смены сразу после Z-отчёта (владельцу и в тему «Касса и отчёты») —
 * по образцу владельца (22.11.2026): к оплате, оплаты по способам,
 * инкассация и наличные в кассе из закрытия смены, предупреждения.
 */
function buildShiftSummary({ venueName, label, sessions, audit, excludeTobacco = true, shift = {}, notes = [] }) {
  const st = salesStats(sessions, excludeTobacco);
  const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : null);
  const collected = num(shift.closingCollected) ?? 0;
  const left = num(shift.closingLeftCash) ?? num(shift.closingCountedCash) ?? 0;
  const lines = [
    `📊 ${venueName} — итоги ${label}`,
    "",
    `К оплате: ${rub(st.revenue)}`,
    `Оплачено картой: ${rub(st.card)}`,
    `Оплачено наличными: ${rub(st.cash)}`,
    `Оплачено терминалом: ${rub(st.terminal)}`,
  ];
  if (st.aggregator) lines.push(`Через агрегаторы: ${rub(st.aggregator)}`);
  if (st.deposit) lines.push(`С депозитов гостей: ${rub(st.deposit)}`);
  if (st.debt) lines.push(`В долг: ${rub(st.debt)}`);
  lines.push(
    `За счёт заведения: ${rub(st.comp)}`,
    `Инкассация: ${rub(collected)}`,
    `Наличные в кассе: ${rub(left)}`,
  );
  const warn = [...summaryWarnings(st, audit), ...notes];
  if (warn.length) lines.push("", "⚠️ Обратите внимание:", ...warn.map((w) => `• ${w}`));
  return lines.join("\n");
}

/** Сигнал по записи журнала кассы; null — не сигналить. Имён гостей нет. */
/**
 * Сигнал владельцу. Имени сотрудника нет — только должность (whoRole,
 * approvedRole); кто именно — по кнопке «👤 Кто» на сервере в РФ.
 */
function alertText(venueName, a) {
  const who = a.whoRole ? ` — ${a.whoRole}` : "";
  const where = a.tableName ? `${a.tableName}: ` : "";
  const d = a.details || {};
  switch (a.action) {
    case "order_item_voided":
      return `⚠️ ${venueName}. ${where}отменена позиция «${d.item || "?"}»${d.qty ? ` ×${d.qty}` : ""} на ${rub(a.amount)}`
        + `${d.reason ? `. Причина: ${d.reason}` : ""}${a.approvedRole ? `. Подтвердил: ${a.approvedRole}` : ""}${who}`;
    case "order_item_removed":
      return `⚠️ ${venueName}. ${where}удалена позиция «${d.item || "?"}»${d.qty ? ` ×${d.qty}` : ""} на ${rub(a.amount)}${who}`;
    case "closed_without_payment":
      return `⚠️ ${venueName}. ${where}стол закрыт без оплаты на ${rub(a.amount)}${d.reason ? `. Причина: ${d.reason}` : ""}${who}`;
    case "refund":
      return `↩️ ${venueName}. ${where}возврат ${rub(a.amount)}${d.reason ? `. Причина: ${d.reason}` : ""}${who}`;
    case "discount_applied": {
      const pct = Number(d.percent) || 0;
      if (pct < BIG_DISCOUNT_PERCENT) return null;
      return `🏷 ${venueName}. ${where}скидка ${pct}%${a.amount ? ` (${rub(a.amount)})` : ""}${who}`;
    }
    default:
      return null;
  }
}

/** Недостача, при которой сигналим владельцу: копейки округления — не повод. */
const CASH_ALERT_MIN = 1;

/**
 * Сигнал о закрытии смены кассы с расхождением наличных (касса пишет в
 * смену ожидаемую и пересчитанную сумму) — null, если сигналить не о чем:
 * смена не закрыта, закрыта до запуска бота, не пересчитывали, сошлось.
 * Имени кассира нет — кто закрыл, видно в Z-отчёте на кассе.
 */
function cashCloseAlert(sh, { venue, label = "", tz, since = 0 } = {}) {
  if (!sh || sh.status !== "closed") return null;
  const closed = sh.closedAt && typeof sh.closedAt.toMillis === "function" ? sh.closedAt.toMillis() : Number(sh.closedAt) || 0;
  if (!closed || closed <= since) return null;
  if (typeof sh.closingExpectedCash !== "number" || typeof sh.closingCountedCash !== "number") return null;
  const diff = Math.round((sh.closingCountedCash - sh.closingExpectedCash) * 100) / 100;
  if (Math.abs(diff) < CASH_ALERT_MIN) return null;
  const at = hhmm(new Date(closed), tz);
  const where = label ? `${label} · ` : "";
  const z = sh.zNumber ? ` (Z-отчёт №${sh.zNumber})` : "";
  return diff < 0
    ? `🚨 ${venue}. ${where}смена кассы закрыта в ${at} с НЕДОСТАЧЕЙ ${rub(-diff)}${z}: по кассе должно быть ${rub(sh.closingExpectedCash)}, насчитали ${rub(sh.closingCountedCash)}`
    : `⚠️ ${venue}. ${where}смена кассы закрыта в ${at} с излишком ${rub(diff)}${z}: по кассе ${rub(sh.closingExpectedCash)}, насчитали ${rub(sh.closingCountedCash)} — проверьте, все ли продажи пробиты`;
}

/**
 * Сторож 24-часовой смены ККТ (54-ФЗ): фискальная смена длится не больше
 * 24 часов, потом регистратор перестаёт пробивать чеки. За час до срока —
 * предупреждение, после срока — тревога. null — писать нечего.
 */
const SHIFT_WARN_MS = 23 * 3600 * 1000;
const SHIFT_LIMIT_MS = 24 * 3600 * 1000;
function longShiftAlert(sh, { venue, label = "", tz, now = Date.now() } = {}) {
  if (!sh || sh.status !== "open") return null;
  const opened = sh.openedAt && typeof sh.openedAt.toMillis === "function" ? sh.openedAt.toMillis() : Number(sh.openedAt) || 0;
  if (!opened) return null;
  const age = now - opened;
  if (age < SHIFT_WARN_MS) return null;
  const where = label ? `${label} · ` : "";
  const since = hhmm(new Date(opened), tz);
  if (age >= SHIFT_LIMIT_MS) {
    return { level: "expired", text: `🚨 ${venue}. ${where}кассовая смена открыта больше 24 часов (с ${since}): регистратор уже не пробивает чеки. Закройте смену Z-отчётом на кассе и откройте новую.` };
  }
  return { level: "soon", text: `⏰ ${venue}. ${where}кассовая смена открыта ${Math.floor(age / 3600000)} ч (с ${since}). По закону смена ККТ — не больше 24 часов: закройте её Z-отчётом до ${hhmm(new Date(opened + SHIFT_LIMIT_MS), tz)}, иначе касса перестанет пробивать чеки.` };
}

/** Карточка заказа с собой/доставки — без имени, телефона и адреса гостя. */
/**
 * Текст карточки. Ни имени, ни телефона, ни адреса гостя (152-ФЗ) — их
 * видит касса; комментарий гостя тоже не пересылаем: в нём бывают контакты.
 * pendingItems — позиции заказа из приложения, ещё не подтверждённого.
 */
/** Откуда заказ (guest-delivery.js ORDER_CHANNELS). */
const CHANNEL_LABEL = { site: "🌐 с сайта", maps: "🗺 с карт", vk: "💬 из ВКонтакте", tg: "✈️ из мессенджера", qr: "🔳 по QR" };

/** Сообщение о брони для темы «Брони» группы: только дата, время, стол,
 *  число гостей и что случилось. Имени, телефона и комментария гостя нет —
 *  в мессенджер (иностранный сервис) персональные данные не уходят. */
const BOOKING_EVENT = {
  new: "📅 Новая бронь",
  confirmed: "✅ Бронь подтверждена",
  seated: "🪑 Гости пришли",
  cancelled: "❌ Бронь отменена",
  noShow: "🚫 Гости не пришли",
  moved: "✏️ Бронь изменена",
  soon: "⏰ Скоро бронь",
  late: "⌛ Гости опаздывают",
};
function bookingText(r, tz, ev, pointName = "", nowMs = Date.now()) {
  const start = toDate(r && r.startTime);
  const zone = tz || "Europe/Moscow";
  const lines = [`${BOOKING_EVENT[ev] || BOOKING_EVENT.moved}${r && r.kind === "banquet" ? " · 🎉 банкет" : ""}${pointName ? ` · ${pointName}` : ""}`];
  if (start) {
    const p = localParts(start, zone);
    const wd = new Intl.DateTimeFormat("ru-RU", { weekday: "short", timeZone: zone }).format(start);
    const dur = Number(r.durationMinutes) || 0;
    const end = dur > 0 ? `–${hhmm(new Date(start.getTime() + dur * 60000), zone)}` : "";
    lines.push(`${String(p.d).padStart(2, "0")}.${String(p.m).padStart(2, "0")} (${wd}) · ${hhmm(start, zone)}${end}`);
    if (ev === "soon") lines.push(`Через ${Math.max(1, Math.round((start.getTime() - nowMs) / 60000))} мин`);
    if (ev === "late") lines.push(`Опаздывают на ${Math.max(1, Math.round((nowMs - start.getTime()) / 60000))} мин`);
  }
  lines.push(`Стол: ${String((r && r.tableName) || "не выбран").slice(0, 40)}`);
  const guests = Number(r && r.guestsCount) || 0;
  if (guests > 0) lines.push(`Гостей: ${guests}`);
  if (r && Array.isArray(r.preOrder) && r.preOrder.length) lines.push(`Предзаказ: ${r.preOrder.length} поз.`);
  if (r && Number(r.prepaidTotal) > 0) {
    lines.push(`Предоплата: ${rub(Number(r.prepaidTotal))}`);
    if (["cancelled", "noShow"].includes(r.status) && !r.prepayBack) lines.push("Верните её или оставьте: касса → «Брони»");
  }
  if (ev === "new" && (r.status || "new") === "new") lines.push("☎️ Позвоните гостю и подтвердите бронь — имя и телефон по кнопке ниже");
  return lines.join("\n");
}

/** Кнопки под сообщением о брони: «Подтвердить» (пока бронь новая) и страница гостя. */
function bookingKeyboard(r, resId, guestUrl) {
  // Одной строкой, как пара кнопок: «Подтвердить» — зелёная.
  const row = [];
  const st = (r && r.status) || "new";
  if (st === "new") row.push({ text: "✅ Подтвердить", callback_data: `bk:${resId}`.slice(0, 64), style: "success" });
  if (guestUrl && (st === "new" || st === "confirmed")) row.push({ text: "👤 Гость и телефон", url: guestUrl });
  return { inline_keyboard: row.length ? [row] : [] };
}

function deliveryCardText(s, tz, pendingItems = [], pointName = "") {
  const type = s.orderType === "delivery" ? "delivery" : "takeaway";
  // Строка «Доставка» — отдельно от блюд: до подтверждения её в чеке нет,
  // цена — в s.delivery (delivery-pricing.js).
  const inBill = s.orderItems || [];
  const confirmed = inBill.filter((i) => !pricing.isFeeLine(i));
  const items = confirmed.length ? confirmed : pendingItems;
  const qty = items.reduce((a, i) => a + (Number(i.qty) || 0), 0);
  const fee = type === "delivery" && s.delivery && Number(s.delivery.fee) > 0 ? Number(s.delivery.fee) : 0;
  const feeInBill = inBill.some(pricing.isFeeLine);
  const total = confirmed.length
    ? sessionBill(s) + (feeInBill ? 0 : fee)
    : Math.round((items.reduce((a, i) => a + (Number(i.price) || 0) * (Number(i.qty) || 0), 0) + fee) * 100) / 100;
  const app = s.source === "app";
  const lines = [
    ...(pointName ? [`${POINT_MARK} ${pointName}`] : []),
    `${type === "delivery" ? "🛵 ДОСТАВКА" : "🥡 САМОВЫВОЗ"} · №${orderNo(s.id, s.orderNo)}${CHANNEL_LABEL[s.channel] ? ` · ${CHANNEL_LABEL[s.channel]}` : needsConfirm(s) ? ` · ${CONFIRM_SOURCES[s.source]}` : ""}`,
    type === "delivery" ? "Везём гостю по адресу" : "Гость заберёт сам в заведении",
    `Статус: ${flow.label(type, s.deliveryStatus)}`,
    `Позиций: ${qty} · ${rub(total)}`,
  ];
  if (type === "delivery" && s.delivery) {
    const zone = s.delivery.zoneName ? ` · ${s.delivery.zoneName}` : "";
    const eta = Number(s.delivery.etaMin) > 0 ? ` · обещали за ${s.delivery.etaMin} мин` : "";
    lines.push(`🛵 Доставка: ${fee ? rub(fee) : "бесплатно"}${zone}${eta}`);
    if (s.delivery.feeUnseen && flow.normalize(type, s.deliveryStatus) === "new") {
      lines.push("☎️ Гость оформил в старой версии приложения и не видел цену доставки — назовите её при звонке");
    }
  }
  const paid = Number(s.guestPaidTotal) || 0;
  if (paid > 0) lines.push(`💳 Оплачено онлайн: ${rub(paid)}`);
  else if (s.payMethod === "online") lines.push("Оплата: онлайн после подтверждения");
  else if (s.payMethod === "on_receipt") lines.push("Оплата: при получении");
  else if (s.payMethod === "aggregator") lines.push("Оплата: в агрегаторе");
  if (needsConfirm(s) && flow.normalize(type, s.deliveryStatus) === "new") {
    lines.push(app ? "☎️ Позвоните гостю с кассы и подтвердите заказ — телефон там" : "👉 Подтвердите заказ на кассе — он уйдёт на кухню");
  }
  if (items.length) {
    lines.push(items.slice(0, 15).map((i) => `• ${i.name}${i.mods && i.mods.length ? ` (${i.mods.join(", ")})` : ""} ×${i.qty}`).join("\n"));
    if (items.length > 15) lines.push(`…и ещё ${items.length - 15}`);
  }
  // Курьер приложения — номером (имена в Telegram не отправляем).
  const stage = { toVenue: "едет в заведение", onWay: "в пути", arrived: "у двери", failed: "не удалось вручить" }[s.courierStage];
  if (s.courierId && s.courierNo) lines.push(`🛵 Курьер №${s.courierNo}${stage ? ` · ${stage}` : ""}`);
  // Курьер службы доставки (delivery-services.js): без имени курьера — только служба и шаг.
  if (!s.courierId && s.ext && s.ext.provider && s.ext.label) {
    const svc = { yandex: "Яндекс Доставка", dostavista: "Достависта" }[s.ext.provider] || "Служба доставки";
    lines.push(`🚕 ${escHtml(svc)} · ${escHtml(s.ext.label)}${s.ext.price ? ` · ${Math.round(s.ext.price)} ₽` : ""}`);
  }
  else if (s.courierName || s.courierSet) lines.push("🚴 Курьер назначен");
  if (s.courierStage === "returned" && !s.courierId) lines.push("↩️ Заказ вернули в заведение — свободен для курьеров");
  const start = toDate(s.startTime);
  if (start) lines.push(`Принят в ${hhmm(start, tz)}`);
  return lines.join("\n");
}

// Заказ ждёт «Подтвердить» на кассе: до этого позиций в чеке нет, и статус
// из чата оставил бы на кассе пустой чек.
const CONFIRM_SOURCES = { app: "📱 из приложения", kiosk: "🖐 киоск", yandex_eda: "Яндекс Еда", kuper: "Купер" };
const needsConfirm = (s) => Object.prototype.hasOwnProperty.call(CONFIRM_SOURCES, s.source || "");

function deliveryKeyboard(s, addressUrl, courierUrl = null) {
  const type = s.orderType === "delivery" ? "delivery" : "takeaway";
  const rows = [];
  // Заказ из приложения, киоска, агрегатора подтверждают на кассе.
  const awaitingCall = needsConfirm(s) && flow.normalize(type, s.deliveryStatus) === "new";
  const next = awaitingCall ? null : flow.next(type, s.deliveryStatus);
  if (next) rows.push([{ text: `▶️ ${flow.actionLabel(type, s.deliveryStatus)}`, callback_data: `s:${s.id}:${next}`, style: next === "done" ? "success" : "primary" }]);
  if (type === "delivery") {
    const row = [];
    if (next && next !== "done") row.push({ text: "🚴 Назначить курьера", callback_data: `c:${s.id}` });
    if (addressUrl) row.push({ text: "📍 Адрес и карта", url: addressUrl });
    if (row.length) rows.push(row);
    // Ссылка курьеру — когда он назначен и заказ ещё в работе.
    const working = !flow.isFinal(type, s.deliveryStatus);
    // Курьеру без приложения — ссылка для геолокации (у курьера приложения она своя).
    if (courierUrl && working && !s.courierId && (s.courierSet || s.courierName)) rows.push([{ text: "🛵 Ссылка курьеру", url: courierUrl }]);
  }
  return { inline_keyboard: rows };
}


/** Подпись дня недели и даты для отчёта «Неделя». */
const WEEKDAYS = ["вс", "пн", "вт", "ср", "чт", "пт", "сб"];
function dayLabel(start, tz) {
  const p = localParts(new Date(start.getTime() + 3600000), tz);
  const wd = WEEKDAYS[new Date(Date.UTC(p.y, p.m - 1, p.d)).getUTCDay()];
  return `${wd} ${String(p.d).padStart(2, "0")}.${String(p.m).padStart(2, "0")}`;
}

/** «⚠️ Смена кассы открыта с 02.10 12:57…» — забыли закрыть; null — всё в порядке. */
function staleCashText(openedAt, tz, now = new Date()) {
  if (!openedAt || now.getTime() - openedAt.getTime() < STALE_CASH_SHIFT_MS) return null;
  const p = localParts(openedAt, tz);
  const when = `${String(p.d).padStart(2, "0")}.${String(p.m).padStart(2, "0")} ${hhmm(openedAt, tz)}`;
  return `смена кассы не закрыта с ${when} — закройте её на кассе (Z-отчёт), иначе продажи новых дней копятся в старой смене`;
}

// ---------------------------------------------------------------- модуль

// Страницы, которые открываются из бота (адрес, «Кто», курьер), — в стиле
// сайта: бумага, карточка, медь, засечки в заголовках; тёмная тема телефона.
// Шрифты — системные: строгая CSP этих страниц не пускает чужие файлы.
const PAGE_CSS = `
:root{--bg:#F3EEE6;--card:#FFFCF7;--tx:#1D1A16;--mu:#736A5D;--bd:#DFD5C5;--pr:#A4502A;--soft:#F1E1D3;--ok:#3B7454;--dot:rgba(29,26,22,.07)}
@media (prefers-color-scheme:dark){:root{--bg:#0D0C0A;--card:#161412;--tx:#F0E8DC;--mu:#A1978A;--bd:#29251F;--pr:#E0955F;--soft:#2A1F18;--ok:#6DB287;--dot:rgba(242,234,223,.05)}}
*{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{margin:0;min-height:100vh;color:var(--tx);font:17px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,system-ui,sans-serif;-webkit-font-smoothing:antialiased;
background:radial-gradient(70% 40% at 50% 0%,rgba(164,80,42,.10),transparent 70%),radial-gradient(circle at 1px 1px,var(--dot) 1px,transparent 1.2px) 0 0/16px 16px,var(--bg)}
.wrap{max-width:560px;margin:0 auto;padding:max(22px,env(safe-area-inset-top)) 16px 36px}
.brand{font:600 27px/1 Georgia,"Times New Roman",serif;letter-spacing:.01em;margin:6px 4px 18px}
.brand em,h1 em,h2 em{color:var(--pr);font-style:italic}
.card{background:var(--card);border:1px solid var(--bd);border-radius:24px;padding:24px 20px;box-shadow:0 1px 0 rgba(29,26,22,.03),0 22px 44px -30px rgba(40,26,12,.35)}
.card>:first-child{margin-top:0}.card>:last-child{margin-bottom:0}
h1,h2{font:600 31px/1.08 Georgia,"Times New Roman",serif;margin:0 0 14px;letter-spacing:-.005em}
.kicker{font-size:12.5px;font-weight:700;letter-spacing:.16em;text-transform:uppercase;color:var(--pr);margin:0 0 10px}
p{margin:0 0 12px}
a{color:var(--pr);text-underline-offset:3px}
.muted{color:var(--mu)}
.person{display:flex;gap:14px;align-items:center}
.ava{flex:none;width:58px;height:58px;border-radius:50%;background:var(--soft);color:var(--pr);display:flex;align-items:center;justify-content:center;font:600 27px/1 Georgia,serif}
.name{font-size:21px;font-weight:650;line-height:1.2}
.chip{display:inline-block;margin-top:5px;padding:3px 11px;border-radius:999px;background:var(--soft);color:var(--pr);font-size:13.5px;font-weight:650}
.rows{margin:20px 0 0;border-top:1px solid var(--bd)}
.row{display:flex;justify-content:space-between;align-items:baseline;gap:14px;padding:14px 2px;border-bottom:1px solid var(--bd)}
.row span{color:var(--mu)}.row b{font-weight:650;font-variant-numeric:tabular-nums;text-align:right}
.live{display:inline-flex;align-items:center;gap:8px;color:var(--ok);font-weight:650}
.live:before{content:"";width:9px;height:9px;border-radius:50%;background:var(--ok);box-shadow:0 0 0 4px color-mix(in srgb,var(--ok) 20%,transparent)}
.event{padding:14px 16px;border-radius:16px;background:var(--soft);margin:0 0 6px;line-height:1.45}
.team{list-style:none;margin:6px 0 0;padding:0}
.team li{padding:12px 0;border-bottom:1px solid var(--bd)}.team li:last-child{border-bottom:0}
.team .ava{width:46px;height:46px;font-size:21px}.team .name{font-size:18px}
.btn{display:block;text-align:center;padding:14px 16px;border-radius:14px;background:var(--tx);color:var(--card);text-decoration:none;font-weight:650;margin:10px 0 0}
.btn.ghost{background:transparent;color:var(--tx);border:1px solid var(--bd)}
.empty{text-align:center;padding:10px 0}.empty .ava{margin:0 auto 12px}
.foot{text-align:center;color:var(--mu);font-size:12.5px;margin-top:18px}
`;

function createTelegram({ db, admin, verifyAuth, parseJsonBody, readBody, sendJson, HttpError, requireTenantRole, publicUrl, fetchImpl, pii, platform = "telegram", isOperational }) {
  const doFetch = fetchImpl || fetch;
  // platform "max" — тот же бот в мессенджере MAX (см. max-bot.js): свои
  // настройки maxBots/{tenantId}, коды maxLinks, вебхук /maxHook/<tenantId>.
  const MAX = platform === "max";
  const maxApi = MAX ? createMaxApi({ fetchImpl }) : null;
  const NAME = MAX ? "MAX" : "Telegram";
  const IDN = `${NAME} ID`;
  const CABINET = MAX ? "Бот в MAX" : "Telegram-бот";
  const botsCol = () => db().collection(MAX ? "maxBots" : "telegramBots");
  const tenantRef = (t) => db().collection("tenants").doc(t);
  const linkRef = (code) => db().collection(MAX ? "maxLinks" : "telegramLinks").doc(code);
  const cacheRoot = MAX ? `${CACHE_DIR}-max` : CACHE_DIR;
  // О чём боты уже сообщили — переживает перезапуск сервера (bot-memory.js).
  const memories = new Map();
  const memoryOf = (botId, tid) => {
    const k = `${botId}.${tid}`;
    if (!memories.has(k)) memories.set(k, createBotMemory({ file: path.join(cacheRoot, "seen", `${k.replace(/[^A-Za-z0-9_.-]/g, "_")}.json`) }));
    return memories.get(k);
  };

  /** tenantId точки, где подключён бот → { tenantId, token, cfg, points, … } */
  const bots = new Map();

  // Запросы, которые безопасно повторить: второй раз ничего не задвоят.
  // sendMessage не повторяем — первое сообщение могло дойти, а ответ нет.
  const IDEMPOTENT = new Set(["getMe", "setWebhook", "deleteWebhook", "getWebhookInfo", "getChat", "setMyCommands"]);

  async function api(token, method, params = {}) {
    if (MAX) {
      try {
        return await maxApi.call(token, method, params);
      } catch (e) {
        if (e instanceof MaxUnreachable) throw new TelegramUnreachable(e.message);
        throw e;
      }
    }
    let resp;
    const attempts = IDEMPOTENT.has(method) ? 3 : 1;
    for (let attempt = 1; ; attempt++) {
      try {
        resp = await doFetch(`${API_BASE}/bot${token}/${method}`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(params),
          // Недоступный Telegram не должен подвешивать шлюз и очередь сообщений.
          signal: AbortSignal.timeout(API_TIMEOUT_MS),
        });
        break;
      } catch (e) {
        // Причина — в журнал (без токена): «таймаут», «соединение сброшено»,
        // «нет DNS» — по ней видно, где рвётся связь сервера с Telegram.
        const cause = (e && e.cause && (e.cause.code || e.cause.message)) || (e && (e.name || e.message)) || String(e);
        console.error(`telegram ${method}: нет связи (попытка ${attempt}/${attempts}, ${API_BASE === "https://api.telegram.org" ? "напрямую" : "через ретранслятор"}): ${cause}`);
        if (attempt >= Math.max(attempts, isConnectFail(e) ? 3 : 1)) throw new TelegramUnreachable(`Telegram недоступен: ${cause}`);
        await new Promise((r) => setTimeout(r, 1500 * attempt));
      }
    }
    const data = await resp.json().catch(() => ({}));
    if (!data.ok) throw new Error(`Telegram ${method}: ${data.description || resp.status}`);
    return data.result;
  }

  /** Отправка с оформлением; не принял Telegram разметку — тот же текст без неё. */
  async function apiHtml(token, method, params) {
    try {
      return await api(token, method, { ...params, text: fmtTg(params.text), parse_mode: "HTML" });
    } catch (e) {
      if (!/parse|entit|tag/i.test(e.message || "")) throw e;
      return api(token, method, params);
    }
  }
  // Telegram ответил «Unauthorized» — бот удалён или токен отозван в BotFather.
  // Дальше этот токен не используем (не шумим в журнале каждую минуту), в кабинете —
  // «Бот отключён в Telegram — вставьте новый токен»; новый токен снимает отметку.
  function markRevoked(bot) {
    if (!bot || bot.revoked) return;
    bot.revoked = true;
    console.error(`telegram send (${bot.tenantId}): токен бота недействителен (Unauthorized) — сообщения этому боту остановлены до нового токена`);
    botsCol().doc(bot.tenantId).update({ tokenRevokedAt: admin.firestore.Timestamp.now() }).catch(() => {});
  }
  const say = (bot, chatId, text, extra = {}) => (bot && bot.revoked ? Promise.resolve(null)
    : apiHtml(bot.token, "sendMessage", { chat_id: chatId, text: clip(text), disable_web_page_preview: true, ...extra })
      .catch((e) => { if (/Unauthorized/i.test(e.message || "")) markRevoked(bot); else console.error(`telegram send (${bot.tenantId}):`, e.message); }));

  function checkTenantId(tenantId) {
    if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
  }

  // ------------------------------------------------------------ точки сети

  const venueTitle = (venue) => String(venue.name || "").trim().slice(0, 60);

  /** Точки сети без удалённых — по имени. */
  async function chainPoints(chainId) {
    const snap = await db().collection("tenants").where("chainId", "==", chainId).get();
    return snap.docs
      .filter((d) => (d.data() || {}).status !== "deleted")
      .map((d) => ({ id: d.id, name: venueTitle(d.data() || {}) || "Точка" }))
      .sort((a, b) => a.name.localeCompare(b.name, "ru"));
  }

  /**
   * Чей бот у точки сети без своего бота. Раньше у каждой точки сети был
   * свой бот — такие точки остаются за своим ботом, а остальные берёт бот
   * с наименьшим id точки: один, чтобы карточки и сигналы не дублировались.
   */
  async function chainBotHolders(points, skip = "") {
    const out = [];
    for (const id of points.map((p) => p.id).sort()) {
      if (id !== skip && (await botsCol().doc(id).get()).exists) out.push(id);
    }
    return out;
  }

  /** Точки сети и точки со своими ботами; первый из ботов — бот всей сети. */
  async function chainBots(chainId) {
    const points = await chainPoints(chainId);
    return { points, holders: await chainBotHolders(points) };
  }

  /**
   * Точки бота: у сети — её точки (кроме тех, где подключён свой бот), у
   * одиночного заведения — оно само. homeId — где подключён бот.
   */
  async function loadPoints(homeId) {
    const home = (await tenantRef(homeId).get()).data() || {};
    const chainId = String(home.chainId || "");
    const self = { id: homeId, name: venueTitle(home) || "Заведение" };
    if (!chainId) return { chainId: "", chainName: "", points: [self] };
    const all = await chainPoints(chainId);
    const holders = await chainBotHolders(all, homeId);
    const main = !holders.length || homeId < holders[0];
    const points = main ? all.filter((p) => !holders.includes(p.id)) : all.filter((p) => p.id === homeId);
    if (!points.some((p) => p.id === homeId)) points.unshift(self);
    const chain = (await db().collection("chains").doc(chainId).get()).data() || {};
    return { chainId, chainName: String(chain.name || "").trim() || "Сеть", points };
  }

  /** Бот заведения: свой документ или, у точки сети, бот всей сети. → { id, data } */
  async function botDocFor(tenantId) {
    const own = await botsCol().doc(tenantId).get();
    if (own.exists) return { id: tenantId, data: own.data() };
    const t = (await tenantRef(tenantId).get()).data() || {};
    if (t.chainId) {
      const [id] = await chainBotHolders(await chainPoints(String(t.chainId)), tenantId);
      if (id) return { id, data: (await botsCol().doc(id).get()).data() };
    }
    return { id: tenantId, data: null };
  }

  async function guard(req) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    checkTenantId(body.tenantId);
    await requireTenantRole(body.tenantId, decoded.uid, ["owner", "admin"]);
    const found = await botDocFor(body.tenantId);
    // Бот сети подключён в другой точке — управлять им можно с правами и там:
    // администратор одной точки не откроет себе отчёты всей сети.
    if (found.id !== body.tenantId) {
      try {
        await requireTenantRole(found.id, decoded.uid, ["owner", "admin"]);
      } catch (_) {
        throw new HttpError(403, "Бот сети подключён в другой точке — управлять им может владелец или администратор сети");
      }
    }
    return { decoded, body, botId: found.id, cfg: found.data };
  }

  /** Рабочая группа точки: своя, иначе группа точки, где подключён бот. */
  function staffChatOf(cfg, tenantId, homeId) {
    const own = ((cfg && cfg.staffChats) || {})[tenantId];
    if (own && own.id) return { chat: own, shared: false };
    const main = cfg && cfg.staffChat;
    if (main && main.id) return { chat: main, shared: tenantId !== homeId };
    return { chat: null, shared: false };
  }

  // ---- темы рабочей группы: в группе с «Темами» бот сам заводит разделы
  // и раскладывает сообщения по ним — кухня, бар, кальяны, доставки,
  // самовывоз, касса. Группа без тем — всё в общий чат, как раньше.

  const GROUP_TOPICS = [
    ["kitchen", "🍳 Кухня", 0xFFD67E],
    ["bar", "🍸 Бар", 0x6FB9F0],
    ["hookah", "💨 Кальяны", 0xCB86DB],
    ["orders", "🛵 Доставка и самовывоз", 0x8EEE98],
    ["bookings", "📅 Брони", 0xFF93B2],
    ["cash", "💰 Касса и отчёты", 0xFB6F5F],
  ];

  /** Номер темы группы для вида сообщения (0 — общий чат). */
  const threadOf = (staff, key) => Number(staff && staff.topics && staff.topics[key]) || 0;
  const inThread = (staff, key) => (threadOf(staff, key) ? { message_thread_id: threadOf(staff, key) } : {});

  /** Группа с темами — завести недостающие разделы и запомнить их номера.
   *  [field] — поле настроек: staffChat или staffChats.<точка>. */
  async function ensureGroupTopics(bot, staff, field) {
    if (!staff || !staff.id || MAX) return staff; // в группах MAX тем нет
    const have = staff.topics || {};
    if (GROUP_TOPICS.every(([k]) => have[k]) || Date.now() - (staff.topicsCheckedAt || 0) < 6 * 3600 * 1000) return staff;
    const chat = await api(bot.token, "getChat", { chat_id: staff.id }).catch(() => null);
    const topics = { ...have };
    if (chat && chat.is_forum) {
      // Раньше доставка и самовывоз были двумя темами: тема доставок
      // становится общей «Доставка и самовывоз», тема самовывоза закрывается.
      if (!topics.orders && topics.delivery) {
        topics.orders = topics.delivery;
        await api(bot.token, "editForumTopic", { chat_id: staff.id, message_thread_id: topics.delivery, name: "🛵 Доставка и самовывоз" }).catch(() => {});
        if (topics.pickup) await api(bot.token, "closeForumTopic", { chat_id: staff.id, message_thread_id: topics.pickup }).catch(() => {});
      }
      for (const [key, name, color] of GROUP_TOPICS) {
        if (topics[key]) continue;
        const t = await api(bot.token, "createForumTopic", { chat_id: staff.id, name, icon_color: color }).catch((e) => {
          console.error(`telegram topics (${bot.tenantId}):`, e.message);
          return null;
        });
        if (t && t.message_thread_id) topics[key] = t.message_thread_id;
      }
    }
    const next = { ...staff, topics, topicsCheckedAt: Date.now() };
    await botsCol().doc(bot.tenantId).update({ [field]: next }).catch(() => {});
    return next;
  }

  const hookUrl = (tenantId) => (MAX ? `${publicUrl}/maxHook/${tenantId}`
    : HOOK_BASE ? `${HOOK_BASE}/${tenantId}` : `${publicUrl}/tgHook/${tenantId}`);

  // ------------------------------------------------------------ кабинет


  /**
   * Владелец вводит токен своего бота: проверяем, шифруем, ставим webhook.
   * У сети бот один: из любой точки настраивается бот всей сети.
   */
  async function handleSetup(req, res) {
    const { body, botId } = await guard(req);
    const token = String(body.token || "").trim();
    if (MAX ? !/^[A-Za-z0-9_\-.:=+/]{20,400}$/.test(token) : !/^\d{5,15}:[A-Za-z0-9_-]{30,50}$/.test(token)) {
      throw new HttpError(400, MAX
        ? "Это не похоже на токен бота MAX — скопируйте его целиком: MAX для бизнеса → Чат-боты → Интеграция → «Получить токен»"
        : "Это не похоже на токен бота — скопируйте его из @BotFather целиком");
    }
    let me;
    try {
      me = await api(token, "getMe");
    } catch (e) {
      if (e instanceof TelegramUnreachable) {
        throw new HttpError(503, `Сервер сейчас не может достучаться до ${NAME} — попробуйте позже или напишите в поддержку`);
      }
      throw new HttpError(400, `${NAME} не принял токен — проверьте, что скопировали его целиком и бот не удалён`);
    }
    const taken = await botsCol().where("botId", "==", me.id).limit(2).get();
    if (taken.docs.some((d) => d.id !== botId)) {
      throw new HttpError(409, "Этот бот уже подключён к другому заведению — создайте для этого заведения отдельного бота");
    }
    let key;
    try {
      key = secretKey();
    } catch (_) {
      throw new HttpError(503, "Подключение ботов на сервере ещё настраивается — попробуйте через несколько минут");
    }
    const ref = botsCol().doc(botId);
    const prev = (await ref.get()).data() || {};
    const home = (await tenantRef(botId).get()).data() || {};
    const hookSecret = crypto.randomBytes(24).toString("hex");
    await api(token, "setWebhook", {
      url: hookUrl(botId),
      secret_token: hookSecret,
      allowed_updates: ["message", "callback_query"],
      drop_pending_updates: true,
    });
    const sameBot = prev.botId === me.id;
    await ref.set({
      tokenEnc: encrypt(key, token),
      botId: me.id,
      username: me.username || "",
      hookSecret,
      hookUrl: hookUrl(botId),
      chainId: home.chainId ? String(home.chainId) : null,
      ownerChats: sameBot ? prev.ownerChats || [] : [],
      // Список людей — заведения, а не бота: при смене бота не теряется.
      allowed: allowedList(prev),
      staffChat: sameBot ? prev.staffChat || null : null,
      staffChats: sameBot ? prev.staffChats || {} : {},
      views: sameBot ? prev.views || {} : {},
      notify: prev.notify || { delivery: true, shifts: true, alerts: true, summary: true },
      auditCursor: prev.auditCursor || admin.firestore.Timestamp.now(),
      auditCursors: prev.auditCursors || {},
      bookCursors: prev.bookCursors || {},
      lastSummaryDay: prev.lastSummaryDay || "",
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    sendJson(res, 200, { username: me.username || "" });
  }

  /** Подпись чата в кабинете — из «Кто управляет ботом», не из Telegram. */
  const chatLabel = (cfg, c) => (allowedList(cfg).find((a) => a.id === c.id) || {}).name || c.name || "Чат";

  async function handleStatus(req, res) {
    const { body, botId, cfg: d } = await guard(req);
    const info = await loadPoints(botId).catch(() => null);
    const chain = info && info.points.length > 1 ? {
      name: info.chainName,
      points: info.points.map((p) => p.name),
      home: (info.points.find((p) => p.id === botId) || {}).name || "",
    } : null;
    if (!d) return sendJson(res, 200, { configured: false, chain });
    // В сети остались боты отдельных точек: точке — предложить бот сети,
    // боту сети — показать, какие точки пока со своими ботами.
    let chainBot = null;
    if (info && info.chainId) {
      const { points, holders } = await chainBots(info.chainId);
      const nameOf = (id) => (points.find((p) => p.id === id) || {}).name || "Точка";
      if (holders.length > 1 && holders[0] !== botId) {
        const main = (await botsCol().doc(holders[0]).get()).data() || {};
        chainBot = { username: main.username || "", home: nameOf(holders[0]), name: info.chainName };
      } else if (chain) {
        chain.separate = holders.filter((id) => id !== botId).map(nameOf);
      }
    }
    const group = staffChatOf(d, body.tenantId, botId);
    sendJson(res, 200, {
      configured: true,
      revoked: !!d.tokenRevokedAt,
      username: d.username || "",
      owners: (d.ownerChats || []).filter((c) => roleOf(d, c.id) === "owner").map((c) => chatLabel(d, c)),
      allowed: allowedList(d),
      staffChat: group.chat ? group.chat.title || "Группа" : "",
      staffChatShared: group.shared,
      notify: d.notify || {},
      chain,
      chainBot,
    });
  }

  /**
   * Код привязки: kind 'owner' — личный чат, 'staff' — рабочая группа той
   * точки, из кабинета которой его попросили.
   */
  async function handleLinkCode(req, res) {
    const { body, botId, cfg: d } = await guard(req);
    const kind = body.kind === "staff" ? "staff" : "owner";
    if (!d) throw new HttpError(409, "Сначала подключите бота заведения");
    if (!allowedList(d).some((a) => a.role === "owner")) {
      throw new HttpError(409, `Сначала впишите свой ${IDN} в «Кто управляет ботом» — его пришлёт бот в ответ на /id`);
    }
    const code = crypto.randomBytes(9).toString("hex");
    await linkRef(code).set({
      tenantId: body.tenantId, bot: botId, kind,
      expiresAt: admin.firestore.Timestamp.fromMillis(Date.now() + 30 * 60 * 1000),
    });
    if (MAX) {
      // В MAX бота добавляют в группу вручную, а код отправляют в группе
      // сообщением; личный чат подключается и без кода — «Начать» в боте.
      sendJson(res, 200, { link: `https://max.ru/${d.username}${kind === "staff" ? "" : `?start=${code}`}`, command: `/start ${code}` });
      return;
    }
    const link = kind === "staff"
      ? `https://t.me/${d.username}?startgroup=${code}`
      : `https://t.me/${d.username}?start=${code}`;
    sendJson(res, 200, { link });
  }

  /** Кто управляет ботом. Убрали человека — его личный чат больше ничего не получает. */
  async function handleAccess(req, res) {
    const { body, botId, cfg: d } = await guard(req);
    if (!d) throw new HttpError(409, "Сначала подключите бота заведения");
    const allowed = parseAllowed(body.allowed, HttpError, IDN);
    const owners = new Set(allowed.filter((a) => a.role === "owner").map((a) => a.id));
    const chats = (d.ownerChats || []).filter((c) => owners.has(c.id));
    await botsCol().doc(botId).update({ allowed, ownerChats: chats });
    sendJson(res, 200, { allowed, owners: chats.map((c) => chatLabel({ allowed }, c)) });
  }

  async function handleNotify(req, res) {
    const { body, botId, cfg: d } = await guard(req);
    if (!d) throw new HttpError(409, "Сначала подключите бота заведения");
    const n = body.notify || {};
    const notify = {
      delivery: n.delivery !== false, shifts: n.shifts !== false, alerts: n.alerts !== false, summary: n.summary !== false,
      stations: n.stations !== false, groupCash: n.groupCash !== false,
    };
    await botsCol().doc(botId).update({ notify });
    sendJson(res, 200, { notify });
  }

  async function unlinkBot(botId, d) {
    const ref = botsCol().doc(botId);
    try {
      await api(decrypt(secretKey(), d.tokenEnc), "deleteWebhook", { drop_pending_updates: true });
    } catch (_) { /* бот мог быть удалён в BotFather — всё равно отключаем */ }
    const cards = await ref.collection("cards").get();
    for (const c of cards.docs) await c.ref.delete();
    await ref.delete();
    for (const [k, m] of memories) if (k.startsWith(`${botId}.`)) { m.forget(); memories.delete(k); }
  }

  /**
   * Данные заведения стёрты — бот ему больше не нужен: отключаем вебхук,
   * убираем ключ, список людей и карточки. Бот сети, подключённый в
   * удалённой точке, работает для остальных — переезжает к одной из них.
   */
  async function forgetVenue(tenantId, { chainAlive = false } = {}) {
    const d = (await botsCol().doc(tenantId).get()).data();
    if (!d) return "";
    const chainId = chainAlive ? String(d.chainId || ((await tenantRef(tenantId).get()).data() || {}).chainId || "") : "";
    const points = chainId ? (await chainPoints(chainId)).filter((p) => p.id !== tenantId) : [];
    if (points.length && !(await chainBotHolders(points)).length) {
      const heir = points.map((p) => p.id).sort()[0];
      await api(decrypt(secretKey(), d.tokenEnc), "setWebhook", {
        url: hookUrl(heir), secret_token: d.hookSecret, allowed_updates: ["message", "callback_query"],
      });
      const to = botsCol().doc(heir);
      for (const c of (await botsCol().doc(tenantId).collection("cards").get()).docs) await to.collection("cards").doc(c.id).set(c.data());
      await to.set({ ...d, hookUrl: hookUrl(heir) });
      for (const c of (await botsCol().doc(tenantId).collection("cards").get()).docs) await c.ref.delete();
      await botsCol().doc(tenantId).delete();
      return heir;
    }
    await unlinkBot(tenantId, d);
    return "off";
  }

  async function handleUnlink(req, res) {
    const { botId, cfg: d } = await guard(req);
    if (d) await unlinkBot(botId, d);
    sendJson(res, 200, { ok: true });
  }

  /**
   * Один бот на сеть: точка со своим (старым) ботом переходит на бот сети.
   * Список «Кто управляет ботом» объединяется, бот точки отключается, бот
   * сети сразу показывает точку. Рабочую группу точки подключают заново.
   */
  async function handleJoinChain(req, res) {
    const { decoded, body, botId, cfg: d } = await guard(req);
    const t = (await tenantRef(body.tenantId).get()).data() || {};
    if (!d || botId !== body.tenantId || !t.chainId) throw new HttpError(409, "У этой точки нет своего бота — она уже на боте сети");
    const { holders } = await chainBots(String(t.chainId));
    const mainId = holders[0];
    if (!mainId || mainId === botId) throw new HttpError(409, "Этот бот и есть бот сети");
    try {
      await requireTenantRole(mainId, decoded.uid, ["owner", "admin"]);
    } catch (_) {
      throw new HttpError(403, "Перевести точку на бот сети может владелец или администратор сети");
    }
    const mainRef = botsCol().doc(mainId);
    await db().runTransaction(async (tx) => {
      const main = (await tx.get(mainRef)).data();
      if (!main) throw new HttpError(409, "Бот сети не найден — обновите страницу");
      const merged = allowedList(main);
      for (const a of allowedList(d)) if (!merged.some((m) => m.id === a.id)) merged.push(a);
      tx.update(mainRef, { allowed: merged.slice(0, MAX_ALLOWED) });
    });
    await unlinkBot(botId, d);
    // Бот сети подхватывает точку сразу, не дожидаясь пересчёта точек.
    const main = bots.get(mainId);
    if (main) await syncPoints(main).catch((e) => console.error(`telegram points (${mainId}):`, e.message));
    sendJson(res, 200, { ok: true, username: ((await mainRef.get()).data() || {}).username || "" });
  }

  const escHtml = (v) => String(v || "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

  /** Страница на нашем сервере в РФ: адрес доставки, кто из сотрудников. */
  // csp — своя политика страницы (общая на сервере запрещает всё, в т.ч. скрипты и карту).
  function htmlPage(res, code, title, html, csp = null) {
    res.writeHead(code, {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Robots-Tag": "noindex",
      "Referrer-Policy": "no-referrer",
      ...(csp ? { "Content-Security-Policy": csp } : {}),
    });
    res.end(`<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="color-scheme" content="light dark"><meta name="theme-color" content="#F3EEE6"><title>${escHtml(title)}</title>
<style>${PAGE_CSS}</style><body><div class="wrap"><div class="brand">Zal<em>POS</em></div><main class="card">${html}</main>
<div class="foot">Страница на сервере ZalPOS в России</div></div></body></html>`);
  }

  /** Заведение переведено на хранение в РФ: имён и контактов в Firestore нет. */
  const rfMode = async (tenantId) => !!pii && (await pii.mode(tenantId).catch(() => "mirror")) === "rf";

  /** Адрес доставки — страница на нашем сервере в РФ по подписанной ссылке. */
  async function handleAddress(req, res) {
    const u = new URL(req.url, "http://x");
    const t = u.searchParams.get("t") || "";
    const s = u.searchParams.get("s") || "";
    const exp = Number(u.searchParams.get("e")) || 0;
    // Карта курьера — своя (скрипт и тайлы с нашего же адреса), без чужих виджетов.
    const page = (code, html) => htmlPage(res, code, "Адрес доставки", html,
      "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self'; worker-src 'self' blob:; "
      + "img-src 'self' data: blob:; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'");
    const esc = escHtml;
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(t) || !/^[A-Za-z0-9_-]{1,128}$/.test(s) || exp < Date.now()
        || !sigOk(u.searchParams.get("k"), addressSig(secretKey(), t, s, exp))) {
      return page(403, "<p>Ссылка устарела или неверна. Откройте адрес из свежей карточки заказа.</p>");
    }
    const ses = (await tenantRef(t).collection("sessions").doc(s).get()).data();
    if (!ses || ses.orderType !== "delivery") return page(404, "<p>Заказ не найден.</p>");
    let address = String(ses.deliveryAddress || "");
    let phone = String(ses.customerPhone || "");
    let name = String(ses.guestTag || "");
    if (await rfMode(t)) {
      // Контакт гостя — в справочнике в РФ; в документе он может остаться
      // только у старого заказа, ещё не перенесённого (pii-migrate.js).
      const rec = (await pii.lookup(t, [{ k: "delivery", id: s }]).catch(() => new Map())).get(`delivery:${s}`) || {};
      address = String(rec.address || address);
      phone = String(rec.phone || phone);
      name = String(rec.name || name);
    }
    const courierMap = await courierMapHtml(t, ses);
    page(200, `<div class="kicker">Доставка</div><h2>Заказ №${esc(orderNo(s, ses.orderNo))}</h2>
<div class="rows" style="margin-top:6px">
<div class="row" style="display:block"><span>Адрес</span><div style="margin-top:4px;font-weight:600">${esc(address) || "не указан"}</div></div>
${name ? `<div class="row"><span>Гость</span><b>${esc(name)}</b></div>` : ""}
${phone ? `<div class="row"><span>Телефон</span><b><a href="tel:${esc(phone.replace(/[^+\d]/g, ""))}">${esc(phone)}</a></b></div>` : ""}
</div>
${phone ? `<a class="btn" href="tel:${esc(phone.replace(/[^+\d]/g, ""))}">Позвонить гостю</a>` : ""}
${address ? `<a class="btn ghost" href="https://yandex.ru/maps/?text=${encodeURIComponent(address)}">Открыть адрес в Яндекс Картах</a>` : ""}
<div style="margin-top:18px">${courierMap}</div>`);
  }

  /** Гость брони — имя, телефон, «Позвонить» (по подписанной ссылке из сообщения о брони). */
  async function handleBooking(req, res) {
    const u = new URL(req.url, "http://x");
    const t = u.searchParams.get("t") || "";
    const r = u.searchParams.get("r") || "";
    const exp = Number(u.searchParams.get("e")) || 0;
    const esc = escHtml;
    const page = (code, html) => htmlPage(res, code, "Бронь", html);
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(t) || !/^[A-Za-z0-9_-]{1,128}$/.test(r) || exp < Date.now()
        || !sigOk(u.searchParams.get("k"), bookingSig(secretKey(), t, r, exp))) {
      return page(403, "<p>Ссылка устарела или неверна. Откройте её из свежего сообщения о брони.</p>");
    }
    const b = (await tenantRef(t).collection("reservations").doc(r).get()).data();
    if (!b) return page(404, "<p>Бронь не найдена.</p>");
    let name = String(b.guestName || "");
    let phone = String(b.phone || "");
    if (pii && (await rfMode(t) || !phone)) {
      const rec = (await pii.lookup(t, [{ k: "reservation", id: r }]).catch(() => new Map())).get(`reservation:${r}`) || {};
      name = String(rec.name || name);
      phone = String(rec.phone || phone);
    }
    const venue = await venueOf(t).catch(() => ({}));
    const zone = venue.timezone || "Europe/Moscow";
    const start = toDate(b.startTime);
    let when = "";
    if (start) {
      const p = localParts(start, zone);
      const wd = new Intl.DateTimeFormat("ru-RU", { weekday: "short", timeZone: zone }).format(start);
      when = `${String(p.d).padStart(2, "0")}.${String(p.m).padStart(2, "0")} (${wd}) · ${hhmm(start, zone)}`;
    }
    const STATUS = { new: "Новая — ждёт подтверждения", confirmed: "Подтверждена", seated: "Гости пришли", cancelled: "Отменена", noShow: "Гости не пришли" };
    const tel = phone.replace(/[^+\d]/g, "");
    page(200, `<div class="kicker">Бронь</div><h2>${esc(when || "Бронь стола")}</h2>
<div class="rows" style="margin-top:6px">
<div class="row"><span>Статус</span><b>${esc(STATUS[b.status || "new"] || b.status || "")}</b></div>
<div class="row"><span>Стол</span><b>${esc(String(b.tableName || "не выбран").slice(0, 40))}</b></div>
${Number(b.guestsCount) > 0 ? `<div class="row"><span>Гостей</span><b>${Number(b.guestsCount)}</b></div>` : ""}
${name ? `<div class="row"><span>Гость</span><b>${esc(name)}</b></div>` : ""}
${phone ? `<div class="row"><span>Телефон</span><b><a href="tel:${esc(tel)}">${esc(phone)}</a></b></div>` : ""}
${b.comment ? `<div class="row" style="display:block"><span>Пожелание</span><div style="margin-top:4px">${esc(String(b.comment).slice(0, 500))}</div></div>` : ""}
</div>
${phone ? `<a class="btn" href="tel:${esc(tel)}">Позвонить гостю</a>` : `<p class="muted">Телефона в брони нет.</p>`}
<p class="muted" style="margin-top:14px">Подтвердить или изменить бронь — кнопкой в боте или на кассе: «Брони».</p>`);
  }

  function bookingUrl(tenantId, resId) {
    const exp = Date.now() + 7 * 24 * 3600 * 1000;
    const k = bookingSig(secretKey(), tenantId, resId, exp);
    return `${publicUrl}/bookingGuest?t=${encodeURIComponent(tenantId)}&r=${encodeURIComponent(resId)}&e=${exp}&k=${k}`;
  }

  /** Карта с курьером: точка из последней передачи геолокации (не старше 10 минут). */
  async function courierMapHtml(tenantId, ses) {
    const pos = ses.courierPos || {};
    const at = toDate(pos.at);
    const lat = Number(pos.lat);
    const lng = Number(pos.lng);
    const finished = flow.isFinal("delivery", ses.deliveryStatus);
    if (finished || !at || !Number.isFinite(lat) || !Number.isFinite(lng) || Date.now() - at.getTime() > COURIER_FRESH_MS) {
      return `<p style="color:#666">Курьер пока не передаёт геолокацию. Она появится, когда курьер откроет ссылку из карточки.</p>`;
    }
    const venue = await venueOf(tenantId);
    const tz = venue.timezone || "Europe/Moscow";
    // Своя карта ZalPOS (map/zal-embed.js — тот же сервер): курьер и точка гостя.
    const marks = [{ id: "courier", kind: "courier", lat: +lat.toFixed(6), lng: +lng.toFixed(6), label: "Курьер" }];
    const g = ses.deliveryGeo || {};
    if (Number.isFinite(Number(g.lat)) && Number.isFinite(Number(g.lng))) {
      marks.push({ id: "guest", kind: "guest", lat: +Number(g.lat).toFixed(6), lng: +Number(g.lng).toFixed(6), label: "Гость" });
    }
    return `<p><b>Курьер на карте</b> · позиция на ${escHtml(hhmm(at, tz))}</p>
<div data-zalmap="${escHtml(JSON.stringify({ marks, key: "addr" })).replace(/"/g, "&quot;")}" role="img" aria-label="Карта курьера" style="height:300px;border-radius:8px;overflow:hidden;background:#eee"></div>
<script src="map/zal-embed.js"></script>`;
  }

  // ------------------------------------------------------------ геолокация курьера

  /** Разбор подписанной ссылки курьеру; при ошибке — HttpError. */
  async function courierLinkOf(u) {
    const t = u.searchParams.get("t") || "";
    const s = u.searchParams.get("s") || "";
    const exp = Number(u.searchParams.get("e")) || 0;
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(t) || !/^[A-Za-z0-9_-]{1,128}$/.test(s) || exp < Date.now()
        || !sigOk(u.searchParams.get("k"), courierSig(secretKey(), t, s, exp))) {
      throw new HttpError(403, "Ссылка устарела или неверна. Попросите новую в карточке заказа.");
    }
    return { t, s };
  }

  /** Страница курьера: открыта — телефон передаёт геолокацию заказа. */
  async function handleCourierPage(req, res) {
    const u = new URL(req.url, "http://x");
    const page = (code, html, nonce = "") => htmlPage(res, code, "Геолокация курьера", html,
      `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`);
    let link;
    try { link = await courierLinkOf(u); } catch (e) {
      return page(403, `<p>${escHtml(e.message)}</p>`);
    }
    const ses = (await tenantRef(link.t).collection("sessions").doc(link.s).get()).data();
    if (!ses || ses.orderType !== "delivery") return page(404, "<p>Заказ не найден.</p>");
    if (flow.isFinal("delivery", ses.deliveryStatus)) return page(410, "<p>Заказ уже закрыт. Передавать геолокацию больше не нужно.</p>");
    // Адрес сюда не выводим: курьер берёт его по кнопке «Адрес и карта».
    const pingUrl = `${publicUrl}/courierPing${u.search}`;
    const nonce = crypto.randomBytes(16).toString("base64");
    page(200, `<h2 style="margin:0 0 12px">Доставка №${escHtml(orderNo(link.s, ses.orderNo))}</h2>
<p id="st">Определяем вашу геолокацию…</p>
<p style="color:#666;font-size:15px">Держите страницу открытой, пока едете. Геолокацию видят заведение и гость этого заказа, пока заказ в пути; после вручения она стирается.</p>
<p><button id="stop" style="font:inherit;padding:10px 16px">Остановить передачу</button></p>
<script nonce="${nonce}">
(function () {
  var PING = ${JSON.stringify(pingUrl).replace(/</g, "\\u003c")};
  var st = document.getElementById("st");
  var last = 0, watch = null;
  function setText(t) { st.textContent = t; }
  function stop() {
    if (watch !== null) navigator.geolocation.clearWatch(watch);
    watch = null;
    setText("Передача остановлена. Чтобы возобновить, откройте ссылку снова.");
  }
  function send(pos) {
    var now = Date.now();
    if (now - last < 10000) return;
    last = now;
    fetch(PING, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ lat: pos.coords.latitude, lng: pos.coords.longitude, acc: pos.coords.accuracy })
    }).then(function (r) {
      if (r.status === 410) { setText("Заказ закрыт. Спасибо!"); stop(); return; }
      setText(r.ok ? "Передаём геолокацию. Не закрывайте страницу." : "Не получилось передать, пробуем снова…");
    }).catch(function () { setText("Нет связи, пробуем снова…"); });
  }
  function fail(err) {
    setText(err && err.code === 1 ? "Разрешите доступ к геолокации в настройках браузера." : "Не удалось определить положение. Выйдите на открытое место.");
  }
  if (!navigator.geolocation) { setText("Этот браузер не умеет передавать геолокацию."); return; }
  watch = navigator.geolocation.watchPosition(send, fail, { enableHighAccuracy: true, maximumAge: 5000, timeout: 20000 });
  document.getElementById("stop").onclick = stop;
})();
</script>`, nonce);
  }

  /** Приём координат курьера: пишем в заказ и обновляем живую точку в чате. */
  async function handleCourierPing(req, res) {
    const u = new URL(req.url, "http://x");
    const { t, s } = await courierLinkOf(u);
    const body = await parseJsonBody(req).catch(() => ({}));
    const lat = Number(body.lat);
    const lng = Number(body.lng);
    if (!Number.isFinite(lat) || !Number.isFinite(lng) || Math.abs(lat) > 90 || Math.abs(lng) > 180) {
      throw new HttpError(400, "Нет координат");
    }
    const acc = Number(body.acc);
    const ref = tenantRef(t).collection("sessions").doc(s);
    const ses = (await ref.get()).data();
    if (!ses || ses.orderType !== "delivery") throw new HttpError(404, "Заказ не найден");
    if (flow.isFinal("delivery", ses.deliveryStatus)) throw new HttpError(410, "Заказ уже закрыт");
    await ref.update({
      courierPos: {
        lat: Math.round(lat * 1e6) / 1e6,
        lng: Math.round(lng * 1e6) / 1e6,
        acc: Number.isFinite(acc) ? Math.round(acc) : 0,
        at: admin.firestore.Timestamp.now(),
      },
    });
    sendJson(res, 200, { ok: true });
    // Живая точка в чате — отдельно: ошибка Telegram не должна ломать ответ курьеру.
    courierMoved(t, s, lat, lng).catch((e) => console.error(`telegram courier point (${t}): ${e.message}`));
  }

  /** Бот, который ведёт карточки этой точки (у сети — один бот на все точки). */
  const botForPoint = (tid) => [...bots.values()].find((b) => b.tenantId === tid || (b.points || []).some((p) => p.id === tid)) || null;

  /** Живая точка курьера в топике доставок: отправляем, потом двигаем. */
  async function updateLivePoint(tid, sid, lat, lng) {
    const bot = botForPoint(tid);
    if (!bot) return;
    const cardRef = botsCol().doc(bot.tenantId).collection("cards").doc(sid);
    const card = (await cardRef.get()).data();
    if (!card || !card.chatId) return;
    const coords = { latitude: lat, longitude: lng };
    if (card.liveMessageId) {
      if (card.liveAt && Date.now() - card.liveAt < COURIER_LIVE_EDIT_MS) return;
      try {
        await api(bot.token, "editMessageLiveLocation", { chat_id: card.chatId, message_id: card.liveMessageId, ...coords });
        await cardRef.update({ liveAt: Date.now() });
        return;
      } catch (e) {
        // Точку уже погасили или удалили — ниже отправим новую. Иное — в журнал.
        if (!/not found|can't be edited|to edit|not modified/i.test(e.message || "")) throw e;
        if (/not modified/i.test(e.message || "")) return;
      }
    }
    const m = await api(bot.token, "sendLocation", {
      chat_id: card.chatId, ...coords, live_period: COURIER_LIVE_PERIOD_S,
      ...(card.threadId ? { message_thread_id: card.threadId } : {}),
    });
    await cardRef.update({ liveMessageId: m.message_id, liveAt: Date.now() });
  }

  /**
   * Курьер сдвинулся: живая точка в чате — только если заведение включило
   * «Курьер на карте в Telegram» (координаты человека уходят за рубеж).
   */
  async function courierMoved(tid, sid, lat, lng) {
    if (MAX) return; // живая точка курьера — только в Telegram (настройка «Курьер на карте в Telegram»)
    if (!(await deliverySettings(tid)).liveInTelegram) return;
    await updateLivePoint(tid, sid, lat, lng);
  }

  /** Событие доставки — ответом на карточку заказа в топике «Доставки». */
  async function deliveryEvent(tid, sid, text) {
    const bot = botForPoint(tid);
    if (!bot) return;
    const card = (await botsCol().doc(bot.tenantId).collection("cards").doc(sid).get()).data();
    if (!card || !card.chatId) return;
    await api(bot.token, "sendMessage", {
      chat_id: card.chatId, text, reply_to_message_id: card.messageId, disable_notification: !/⚠️|✅/.test(text),
      ...(card.threadId ? { message_thread_id: card.threadId } : {}),
    }).catch((e) => console.error(`telegram delivery event (${tid}): ${e.message}`));
  }

  /** Сигнал владельцам точки в их личные чаты (если бот заведения подключён и сигналы не выключены). */
  async function ownerAlert(tid, text) {
    const bot = botForPoint(tid);
    if (!bot || (bot.cfg.notify && bot.cfg.notify.alerts === false)) return false;
    const chats = ownerChats(bot.cfg);
    for (const c of chats) await say(bot, c.id, text);
    return chats.length > 0;
  }

  const dsetCache = new Map();
  /** Настройки доставки точки (delivery-pricing.js), кэш минута. */
  async function deliverySettings(tid) {
    const hit = dsetCache.get(tid);
    if (hit && hit.until > Date.now()) return hit.value;
    const raw = (await tenantRef(tid).collection("settings").doc("delivery").get().catch(() => null));
    const value = pricing.normalizeSettings(raw && raw.data ? raw.data() : {});
    dsetCache.set(tid, { value, until: Date.now() + 60000 });
    return value;
  }

  let courierApi = null;

  // ------------------------------------------------------------ «кто» без имён в Telegram

  function whoUrl(tenantId, what, id) {
    const exp = Date.now() + WHO_LINK_TTL_MS;
    const k = whoSig(secretKey(), tenantId, what, id, exp);
    return `${publicUrl}/staffWho?t=${encodeURIComponent(tenantId)}&w=${what}&id=${encodeURIComponent(id)}&e=${exp}&k=${k}`;
  }
  const whoButton = (tenantId, what, id) => ({ reply_markup: { inline_keyboard: [[{ text: "👤 Кто", url: whoUrl(tenantId, what, id) }]] } });

  // «🎥 Момент»: страница на сервере в РФ открывает кассу на этом событии
  // (окно камеры). В Telegram уходит только подписанная ссылка с номерами —
  // без имён, видео, ссылок на архив и времени записи.
  function momentUrl(tenantId, auditId) {
    const exp = Date.now() + WHO_LINK_TTL_MS;
    const k = whoSig(secretKey(), tenantId, "m", auditId, exp);
    return `${publicUrl}/staffMoment?t=${encodeURIComponent(tenantId)}&id=${encodeURIComponent(auditId)}&e=${exp}&k=${k}`;
  }
  const camerasCache = new Map();
  /** Есть ли у точки камеры (meta/cameras), кэш минута. */
  async function hasCameras(tid) {
    const hit = camerasCache.get(tid);
    if (hit && hit.until > Date.now()) return hit.value;
    const d = await tenantRef(tid).collection("meta").doc("cameras").get().catch(() => null);
    const list = d && d.exists ? (d.data() || {}).cameras : null;
    const value = Array.isArray(list) && list.length > 0;
    camerasCache.set(tid, { value, until: Date.now() + 60000 });
    return value;
  }
  /** Кнопки под сигналом журнала: «Кто» и «Момент» в одну строку. */
  function auditButtons(tid, auditId, { who, moment }) {
    const row = [];
    if (who) row.push({ text: "👤 Кто", url: whoUrl(tid, "a", auditId) });
    if (moment) row.push({ text: "🎥 Момент", url: momentUrl(tid, auditId) });
    return row.length ? { reply_markup: { inline_keyboard: [row] } } : {};
  }

  /** Страница «Момент»: открыть кассу на событии журнала (окно камеры). */
  /** Официальные приложения камер точки (без повторов) — для страницы момента. */
  async function cameraApps(tid) {
    const cams = ((await tenantRef(tid).collection("meta").doc("cameras").get()).data() || {}).cameras;
    const out = new Map();
    for (const c of Array.isArray(cams) ? cams : []) {
      const v = String((c && c.vendor) || "").toLowerCase(), a = CAMERA_APPS[v];
      if (a && !out.has(a[1])) out.set(a[1], { v, name: a[0], pkg: a[1] });
    }
    return [...out.values()].slice(0, 4);
  }

  async function handleMoment(req, res) {
    const u = new URL(req.url, "http://x");
    const t = u.searchParams.get("t") || "";
    const id = u.searchParams.get("id") || "";
    const exp = Number(u.searchParams.get("e")) || 0;
    const page = (code, html) => htmlPage(res, code, "Момент с камеры", html);
    const esc = escHtml;
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(t) || !/^[A-Za-z0-9_-]{1,128}$/.test(id)
        || exp < Date.now() || !sigOk(u.searchParams.get("k"), whoSig(secretKey(), t, "m", id, exp))) {
      return page(403, `<div class="empty"><div class="ava">!</div><h2>Ссылка устарела</h2>
<p class="muted">Откройте её из свежего сообщения бота.</p></div>`);
    }
    const venue = await venueOf(t).catch(() => ({}));
    const place = venueTitle(venue);
    const a = (await tenantRef(t).collection("auditLog").doc(id).get()).data();
    if (!a) return page(404, `<div class="empty"><h2>Событие не найдено</h2><p class="muted">Возможно, его уже удалили.</p></div>`);
    const text = alertText(venue.name || "Заведение", { ...a, whoRole: "", approvedRole: "" }) || "Событие в кассе";
    const at = toDate(a.occurredAt || a.createdAt || a.at);
    const day = at ? new Intl.DateTimeFormat("ru-RU", { day: "numeric", month: "long", timeZone: venue.timezone || "Europe/Moscow" }).format(at) : "";
    const deep = `zalpos://moment?t=${encodeURIComponent(t)}&a=${encodeURIComponent(id)}`;
    const back = `${publicUrl}/staffMoment?${u.searchParams.toString().replace(/&?nf=1/, "")}&nf=1`;
    const intent = `intent://moment?t=${encodeURIComponent(t)}&a=${encodeURIComponent(id)}#Intent;scheme=zalpos;package=com.hookahpossaas;S.browser_fallback_url=${encodeURIComponent(back)};end`;
    const noApp = u.searchParams.get("nf") === "1";
    // Приложение камеры открывает касса: браузеру Android чужое приложение запускать не даёт.
    const apps = await cameraApps(t).catch(() => []);
    const appLink = (x) => (noApp ? `https://play.google.com/store/apps/details?id=${x.pkg}`
      : intent.replace("#Intent", `&v=${x.v}#Intent`));
    return page(200, `<div class="kicker">Момент в кассе${place ? ` · ${esc(place)}` : ""}</div><h2>Смотреть момент</h2>
<div class="event">${esc(text).replace(/\n/g, "<br>")}</div>
${at ? `<div class="rows" style="border-top:0"><div class="row"><span>Когда</span><b>${esc(day)}, ${esc(hhmm(at, venue.timezone))}</b></div></div>` : ""}
${noApp ? `<p class="muted"><b>Касса не открылась.</b> На этом телефоне нет кассы ZalPOS этого заведения — откройте момент на кассе: Админ → «Журнал действий» → значок камеры у события.</p>` : ""}
<a class="btn" href="${esc(intent)}">Открыть в кассе</a>
${noApp ? "" : `<a class="btn ghost" href="${esc(deep)}">Если касса не открылась — нажмите здесь</a>`}
${apps.map((x) => `<a class="btn ghost" href="${esc(appLink(x))}">Открыть приложение ${esc(x.name)}</a>`).join("\n")}
${apps.length && at ? `<p class="muted" style="margin-top:10px">В приложении выберите камеру, откройте записи и время <b>${esc(day)}, ${esc(hhmm(at, venue.timezone))}</b>.</p>` : ""}
<p class="muted" style="margin-top:14px">Видео идёт с камеры прямо в кассу заведения и не проходит через мессенджер и серверы ZalPOS. Открывается на телефоне или планшете с кассой этого заведения, после входа администратора по PIN.</p>`);
  }

  /** Карточка сотрудника по полю «кто сделал»: ссылка staff:<id> (режим РФ) или имя. */
  async function employeeOf(tenantId, raw, employeeId = "") {
    const v = String(raw || "");
    const id = v.startsWith("staff:") ? v.slice(6) : employeeId;
    const col = tenantRef(tenantId).collection("employees");
    if (id) {
      const d = await col.doc(id).get();
      return d.exists ? { id, ...d.data() } : null;
    }
    if (!v) return null;
    const snap = await col.where("name", "==", v).limit(1).get();
    return snap.docs.length ? { id: snap.docs[0].id, ...snap.docs[0].data() } : null;
  }

  /** Должность — то, что уходит в Telegram вместо имени. */
  async function roleOfWho(tenantId, raw, employeeId = "") {
    if (!raw && !employeeId) return "";
    return roleLabel(await employeeOf(tenantId, raw, employeeId).catch(() => null));
  }

  /** Имя — только для страницы на сервере в РФ. */
  async function nameOfWho(tenantId, raw, employeeId = "") {
    if (pii) {
      const n = await pii.staffName(tenantId, raw, employeeId).catch(() => "");
      if (n) return n;
    }
    const v = String(raw || "");
    if (v && !v.startsWith("staff:")) return v;
    const emp = await employeeOf(tenantId, raw, employeeId).catch(() => null);
    return (emp && emp.name) || "сотрудник";
  }

  /** Кто из сотрудников: событие журнала (a), смена (sh) или вся смена сейчас (team). */
  async function handleWho(req, res) {
    const u = new URL(req.url, "http://x");
    const t = u.searchParams.get("t") || "";
    const what = u.searchParams.get("w") || "";
    const id = u.searchParams.get("id") || "";
    const exp = Number(u.searchParams.get("e")) || 0;
    const page = (code, html) => htmlPage(res, code, "Кто из сотрудников", html);
    const esc = escHtml;
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(t) || !["a", "sh", "team"].includes(what) || !/^[A-Za-z0-9_-]{1,128}$/.test(id)
        || exp < Date.now() || !sigOk(u.searchParams.get("k"), whoSig(secretKey(), t, what, id, exp))) {
      return page(403, `<div class="empty"><div class="ava">!</div><h2>Ссылка устарела</h2>
<p class="muted">Откройте её из свежего сообщения бота.</p></div>`);
    }
    const venue = await venueOf(t).catch(() => ({}));
    const place = venueTitle(venue);
    const kicker = (k) => `<div class="kicker">${esc(k)}${place ? ` · ${esc(place)}` : ""}</div>`;
    // Карточка человека: инициал в кружке, имя и должность плашкой.
    const person = async (raw, employeeId = "", extra = "") => {
      const name = String(await nameOfWho(t, raw, employeeId) || "Сотрудник");
      const role = await roleOfWho(t, raw, employeeId);
      return `<div class="person"><div class="ava">${esc(name.trim().charAt(0).toUpperCase() || "?")}</div><div>
<div class="name">${esc(name)}</div>${role ? `<span class="chip">${esc(role)}</span>` : ""}${extra}</div></div>`;
    };
    const dur = (ms) => {
      const m = Math.max(0, Math.round(ms / 60000));
      return m < 60 ? `${m} мин` : `${Math.floor(m / 60)} ч${m % 60 ? ` ${m % 60} мин` : ""}`;
    };
    const dayLabelOf = (d) => new Intl.DateTimeFormat("ru-RU", { day: "numeric", month: "long", timeZone: venue.timezone || "Europe/Moscow" }).format(d);
    if (what === "a") {
      const a = (await tenantRef(t).collection("auditLog").doc(id).get()).data();
      if (!a) return page(404, `<div class="empty"><h2>Событие не найдено</h2><p class="muted">Возможно, его уже удалили.</p></div>`);
      const d = a.details || {};
      const text = alertText(venue.name || "Заведение", { ...a, whoRole: "", approvedRole: "" }) || "";
      const at = toDate(a.createdAt || a.at);
      return page(200, `${kicker("Событие в кассе")}<h2>Кто это сделал</h2>
<div class="event">${esc(text).replace(/\n/g, "<br>")}</div>
<div class="rows" style="border-top:0">
<div class="row" style="display:block"><span>Сотрудник</span><div style="margin-top:10px">${await person(a.employeeName)}</div></div>
${d.approvedBy ? `<div class="row" style="display:block"><span>Подтвердил</span><div style="margin-top:10px">${await person(d.approvedBy)}</div></div>` : ""}
${at ? `<div class="row"><span>Когда</span><b>${esc(dayLabelOf(at))}, ${esc(hhmm(at, venue.timezone))}</b></div>` : ""}</div>`);
    }
    if (what === "sh") {
      const sh = (await tenantRef(t).collection("staffShifts").doc(id).get()).data();
      if (!sh) return page(404, `<div class="empty"><h2>Смена не найдена</h2><p class="muted">Возможно, её исправили или удалили в кассе.</p></div>`);
      const started = toDate(sh.startedAt);
      const ended = toDate(sh.endedAt);
      const status = ended ? `<div style="margin-top:8px" class="muted">Смена закончена</div>` : `<div style="margin-top:8px"><span class="live">Сейчас на смене</span></div>`;
      return page(200, `${kicker("Смена сотрудника")}
${await person(sh.employeeName, sh.employeeId, status)}
<div class="rows">
${started ? `<div class="row"><span>День</span><b>${esc(dayLabelOf(started))}</b></div>` : ""}
${started ? `<div class="row"><span>Начал смену</span><b>${esc(hhmm(started, venue.timezone))}</b></div>` : ""}
${ended ? `<div class="row"><span>Закончил</span><b>${esc(hhmm(ended, venue.timezone))}</b></div>` : ""}
${started ? `<div class="row"><span>${ended ? "Отработал" : "Уже на смене"}</span><b>${esc(dur((ended || new Date()).getTime() - started.getTime()))}</b></div>` : ""}
</div>`);
    }
    const team = await onShiftStaff(t);
    if (!team.length) {
      return page(200, `${kicker("Смена")}<div class="empty"><h2>На смене никого</h2><p class="muted">Сейчас никто не отметил начало смены в кассе.</p></div>`);
    }
    const rows = [];
    for (const m of team) {
      rows.push(`<li>${await person(m.raw, m.id, m.since ? `<div class="muted" style="margin-top:4px;font-size:15px">${esc(sinceLabel(m.since, venue.timezone))}</div>` : "")}</li>`);
    }
    return page(200, `${kicker("Смена")}<h2>На смене сейчас</h2><p class="muted">${team.length} ${[2, 3, 4].includes(team.length % 10) && ![12, 13, 14].includes(team.length % 100) ? "человека" : "человек"}</p>
<ul class="team">${rows.join("")}</ul>`);
  }

  function addressUrl(tenantId, sessionId) {
    const exp = Date.now() + ADDRESS_LINK_TTL_MS;
    const k = addressSig(secretKey(), tenantId, sessionId, exp);
    return `${publicUrl}/deliveryAddress?t=${encodeURIComponent(tenantId)}&s=${encodeURIComponent(sessionId)}&e=${exp}&k=${k}`;
  }

  function courierUrl(tenantId, sessionId) {
    const exp = Date.now() + COURIER_LINK_TTL_MS;
    const k = courierSig(secretKey(), tenantId, sessionId, exp);
    return `${publicUrl}/courierTrack?t=${encodeURIComponent(tenantId)}&s=${encodeURIComponent(sessionId)}&e=${exp}&k=${k}`;
  }

  // ------------------------------------------------------------ webhook

  async function handleHook(req, res, tenantId) {
    const bot = bots.get(tenantId);
    const given = req.headers[MAX ? "x-max-bot-api-secret" : "x-telegram-bot-api-secret-token"];
    if (!bot || !sigOk(given, bot.cfg.hookSecret)) {
      res.writeHead(403);
      return res.end();
    }
    let update;
    try {
      update = JSON.parse(await readBody(req));
    } catch (_) {
      res.writeHead(200);
      return res.end();
    }
    // Отвечаем сразу: Telegram ждёт ответ и иначе пришлёт повтор.
    res.writeHead(200);
    res.end();
    try {
      await bot.ready;
      if (MAX) {
        update = maxApi.toTgUpdate(update);
        if (!update) return;
        // Название группы — для кабинета, когда группу подключают кодом.
        const m = update.message;
        if (m && m.chat && m.chat.type === "group" && /^\/start\b/.test(m.text || "")) {
          m.chat.title = ((await api(bot.token, "getChat", { chat_id: m.chat.id }).catch(() => null)) || {}).title || "";
        }
      }
      // Подписка заведения (или сети) не оплачена — отчёты и кнопки не работают.
      if (typeof isOperational === "function" && !(await isOperational(tenantId))) {
        const text = "Подписка заведения не оплачена — бот снова заработает после оплаты в кабинете («Оплата»).";
        if (update.callback_query) await api(bot.token, "answerCallbackQuery", { callback_query_id: update.callback_query.id, text, show_alert: true }).catch(() => {});
        else if (update.message && update.message.chat) await say(bot, update.message.chat.id, text);
        return;
      }
      if (update.callback_query) await onCallback(bot, update.callback_query);
      else if (update.message) await onMessage(bot, update.message);
    } catch (e) {
      console.error(`telegram update (${tenantId}):`, e.message || e);
    }
  }

  // Личный чат владельца: привязан и его ID по-прежнему в списке владельцев.
  const ownerChats = (cfg) => (cfg.ownerChats || []).filter((c) => roleOf(cfg, c.id) === "owner");
  const isOwnerChat = (bot, chatId) => ownerChats(bot.cfg).some((c) => c.id === chatId);
  const noAccess = (userId) => `Ваш ${IDN}: ${userId}. Управлять ботом могут только те, кого владелец `
    + `добавил в кабинете ZalPOS → Настройки → ${CABINET} → «Кто управляет ботом». Перешлите ему это число.`;
  const isStaffChat = (bot, chatId) => (!!bot.cfg.staffChat && bot.cfg.staffChat.id === chatId)
    || Object.values(bot.cfg.staffChats || {}).some((c) => c && c.id === chatId);

  // ---- точка, которую смотрит владелец

  const multi = (bot) => (bot.points || []).length > 1;
  const pointName = (bot, tid) => ((bot.points || []).find((p) => p.id === tid) || {}).name || "Точка";
  /** Что показывать в этом чате: точку сети или "all". У одиночного — само заведение. */
  function viewOf(bot, chatId) {
    if (!multi(bot)) return bot.tenantId;
    const v = (bot.cfg.views || {})[String(chatId)] || "all";
    return v === "all" || bot.points.some((p) => p.id === v) ? v : "all";
  }
  const viewLabel = (bot, view) => (view === "all" ? "Все точки" : pointName(bot, view));
  const keyboardFor = (bot, chatId) => menuKeyboard(multi(bot) ? viewLabel(bot, viewOf(bot, chatId)) : "");

  async function setView(bot, chatId, view) {
    bot.cfg.views = { ...(bot.cfg.views || {}), [String(chatId)]: view };
    await botsCol().doc(bot.tenantId).update({ [`views.${chatId}`]: view }).catch(() => {});
  }

  function choosePoint(bot, chatId) {
    if (!multi(bot)) return say(bot, chatId, "У заведения одна точка — отчёты сразу по ней.", { reply_markup: keyboardFor(bot, chatId) });
    const cur = viewOf(bot, chatId);
    const rows = [[{ text: `${cur === "all" ? "✅ " : ""}🏢 Все точки — сводка по сети`, callback_data: "p:all" }]];
    for (const p of bot.points) rows.push([{ text: `${cur === p.id ? "✅ " : ""}${p.name}`.slice(0, 64), callback_data: `p:${p.id}` }]);
    return say(bot, chatId, "Какую точку показывать?", { reply_markup: { inline_keyboard: rows } });
  }

  /** Карточка «Главное меню» с сеткой кнопок. */
  function sendHome(bot, chatId) {
    const where = multi(bot) ? viewLabel(bot, viewOf(bot, chatId)) : "";
    const title = multi(bot) ? `Сеть «${bot.chainName}»` : pointName(bot, bot.tenantId);
    const text = [
      `🏠 ${title || "Заведение"} — главное меню`,
      where ? `${POINT_MARK} Отчёты: ${where}` : "",
      "",
      "Выберите отчёт — кнопки ниже. Итоги смены, отмены, брони и заказы приходят сами.",
    ].filter((l, i) => l || i === 2).join("\n");
    return say(bot, chatId, text, { reply_markup: homeKeyboard(multi(bot) ? where : "") });
  }

  function helpText(bot) {
    const lines = [
      "📘 Как пользоваться ботом",
      "",
      "Отчёты:",
      "• /menu — главное меню кнопками: выручка, касса, цеха, посадка, смена, доставка, вчера, неделя, топ, брони, склад, отмены, отзывы.",
      "• Кнопки внизу экрана — те же отчёты.",
      "• «📊 Ещё отчёты» — вчера, неделя, топ продаж, склад на исходе, брони, отмены и скидки, отзывы.",
    ];
    if (multi(bot)) lines.push(`• Сеть «${bot.chainName}»: кнопка «${POINT_MARK}» сверху — выбрать точку или «Все точки».`);
    lines.push(
      "",
      "Приходит само:",
      `• Итоги прошлой смены — в ${SUMMARY_HOUR}:00.`,
      "• Начало и конец смен сотрудников.",
      `• Отмены позиций, закрытие без оплаты, возвраты, скидки от ${BIG_DISCOUNT_PERCENT}%.`,
      "• Заказы с собой и доставки — в рабочую группу, с кнопками статусов.",
      "",
      `Команды: /menu — отчёты · /id — ваш ${IDN} · /stop — отключить уведомления`,
    );
    return lines.join("\n");
  }

  /** Личный чат владельца или управляющего из списка — получать отчёты и сигналы. */
  async function linkOwnerChat(bot, chat) {
    // Имя из Telegram не храним (Firestore — за рубежом): в кабинете чат
    // виден по подписи из «Кто управляет ботом».
    const name = "";
    await db().runTransaction(async (tx) => {
      const r = botsCol().doc(bot.tenantId);
      const cur = (await tx.get(r)).data() || {};
      // Владельцев и управляющих в списке до 30 — столько же и чатов.
      const owners = (cur.ownerChats || []).filter((c) => c.id !== chat.id).concat([{ id: chat.id, name }]).slice(-MAX_ALLOWED);
      tx.update(r, { ownerChats: owners });
    });
    bot.cfg.ownerChats = (bot.cfg.ownerChats || []).filter((c) => c.id !== chat.id).concat([{ id: chat.id, name }]);
    const n = bot.points.length;
    const word = n % 10 >= 2 && n % 10 <= 4 && !(n % 100 >= 12 && n % 100 <= 14) ? "точки" : n % 10 === 1 && n % 100 !== 11 ? "точка" : "точек";
    const what = multi(bot) ? `сеть «${bot.chainName}» (${n} ${word})` : `«${pointName(bot, bot.tenantId)}»`;
    return say(bot, chat.id, `Готово: ${what} подключено.\n\n${helpText(bot)}`, { reply_markup: keyboardFor(bot, chat.id) });
  }

  async function onMessage(bot, msg) {
    const chat = msg.chat || {};
    const text = String(msg.text || "").trim();
    if (!chat.id || !text) return;
    const group = chat.type === "group" || chat.type === "supergroup";
    const [cmdRaw, arg] = text.split(/\s+/, 2);
    const cmd = cmdRaw.replace(/@\w+$/, "");
    const userId = msg.from && msg.from.id;
    if (!userId) return;
    const role = roleOf(bot.cfg, userId);

    // Свой Telegram ID — любому, чтобы передать его владельцу.
    if (cmd === "/id") {
      return say(bot, chat.id, role
        ? `Ваш ${IDN}: ${userId}. Вы в списке: ${role === "owner" ? "владелец или управляющий" : "сотрудник"}.`
        : `Ваш ${IDN}: ${userId}. Перешлите это число владельцу заведения — он добавит его в кабинете ZalPOS → Настройки → ${CABINET}.`);
    }

    if (cmd === "/start" && arg) {
      const ref = linkRef(arg.replace(/[^a-f0-9]/g, "").slice(0, 32) || "-");
      const link = (await ref.get()).data();
      if (!link || (link.bot || link.tenantId) !== bot.tenantId || link.expiresAt.toMillis() < Date.now()) {
        return say(bot, chat.id, "Ссылка устарела. Нажмите кнопку подключения в кабинете ещё раз.");
      }
      // Группа — той точки, из кабинета которой её подключают.
      const point = bot.points.some((p) => p.id === link.tenantId) ? link.tenantId : bot.tenantId;
      if (link.kind === "staff") {
        if (!group) return say(bot, chat.id, MAX ? "Этот код нужно отправить в рабочей группе сотрудников, куда добавлен бот." : "Эту ссылку нужно открыть, добавляя бота в рабочую группу сотрудников.");
        if (role !== "owner") return say(bot, chat.id, `Подключить группу может только владелец или управляющий из списка. ${noAccess(userId)}`);
        const field = point === bot.tenantId ? "staffChat" : `staffChats.${point}`;
        let staff = { id: chat.id, title: chat.title || "Группа" };
        await botsCol().doc(bot.tenantId).update({ [field]: staff });
        await ref.delete();
        staff = await ensureGroupTopics(bot, staff, field);
        const others = multi(bot) && point === bot.tenantId
          ? "\nСюда же придут заказы точек сети, у которых нет своей группы." : "";
        const topics = MAX ? "" : Object.keys(staff.topics || {}).length
          ? "\n\nРазделы созданы: кухня, бар, кальяны — новые позиции заказов; доставки и самовывоз — карточки с кнопками; касса — итоги дня и важные события."
          : "\n\nСовет: включите в настройках группы «Темы» и подключите группу ещё раз — бот разложит сообщения по разделам: кухня, бар, кальяны, доставки, самовывоз, касса.";
        return say(bot, chat.id, `Группа подключена к «${pointName(bot, point)}». Сюда будут приходить заказы с собой и доставки — с кнопками статусов.${others}${topics}`);
      }
      if (group) return say(bot, chat.id, "Эта ссылка — для личного чата владельца, а не для группы.");
      // Ссылку могли переслать: подключается только ID из списка владельцев.
      if (role !== "owner" || chat.id !== userId) return say(bot, chat.id, noAccess(userId));
      await ref.delete();
      return linkOwnerChat(bot, chat);
    }

    if (cmd === "/stop" && !group && isOwnerChat(bot, chat.id)) {
      await db().runTransaction(async (tx) => {
        const r = botsCol().doc(bot.tenantId);
        const cur = (await tx.get(r)).data() || {};
        tx.update(r, { ownerChats: (cur.ownerChats || []).filter((c) => c.id !== chat.id) });
      });
      return say(bot, chat.id, "Уведомления отключены. Подключить снова можно в кабинете.", { reply_markup: { remove_keyboard: true } });
    }

    if (group) return; // в группе — только кнопки карточек
    if (role === "staff") {
      return say(bot, chat.id, "Вы в списке сотрудников: заказы ведёте кнопками в рабочей группе. Отчёты получает владелец.");
    }
    if (role !== "owner" || chat.id !== userId) return say(bot, chat.id, noAccess(userId));
    // ID в списке владельцев — подключаем личный чат сразу, без ссылки из
    // кабинета: достаточно открыть бота и нажать «Запустить».
    if (!isOwnerChat(bot, chat.id)) return linkOwnerChat(bot, chat);
    if (text.startsWith(POINT_MARK) || cmd === "/point") return choosePoint(bot, chat.id);
    const key = Object.keys(MENU).find((k) => MENU[k] === text);
    if (key === "more") return say(bot, chat.id, "Ещё отчёты:", { reply_markup: moreKeyboard() });
    if (key) return say(bot, chat.id, await report(bot, key, viewOf(bot, chat.id)), { reply_markup: keyboardFor(bot, chat.id) });
    if (cmd === "/help") return say(bot, chat.id, helpText(bot), { reply_markup: keyboardFor(bot, chat.id) });
    return sendHome(bot, chat.id);
  }

  /** Точка, к которой относится заказ из карточки: записана в карточке, иначе ищем. */
  async function tenantOfSession(bot, sessionId) {
    const card = (await botsCol().doc(bot.tenantId).collection("cards").doc(sessionId).get()).data();
    if (card && card.tenantId && bot.points.some((p) => p.id === card.tenantId)) return card.tenantId;
    for (const p of bot.points) {
      if ((await tenantRef(p.id).collection("sessions").doc(sessionId).get()).exists) return p.id;
    }
    return bot.tenantId;
  }

  async function onCallback(bot, q) {
    const chatId = q.message && q.message.chat && q.message.chat.id;
    const answer = (text, alert = false) => api(bot.token, "answerCallbackQuery", { callback_query_id: q.id, text: text || "", show_alert: alert }).catch(() => {});
    const userId = q.from && q.from.id;
    const [kind, sessionId, arg] = String(q.data || "").split(":");

    // Выбор точки и «Ещё отчёты» — только владельцу в его личном чате.
    if (kind === "p" || kind === "r" || kind === "m") {
      if (!chatId || !isOwnerChat(bot, chatId) || roleOf(bot.cfg, userId) !== "owner") return answer("Нет доступа");
      if (kind === "p") {
        const view = sessionId === "all" ? "all" : bot.points.some((p) => p.id === sessionId) ? sessionId : null;
        if (!view || !multi(bot)) return answer();
        await setView(bot, chatId, view);
        await answer(`Точка: ${viewLabel(bot, view)}`);
        await api(bot.token, "editMessageText", { chat_id: chatId, message_id: q.message.message_id, text: `${POINT_MARK} Выбрано: ${viewLabel(bot, view)}` }).catch(() => {});
        return say(bot, chatId, view === "all"
          ? `Отчёты — по всей сети «${bot.chainName}». Выберите отчёт:`
          : `Отчёты — по точке «${pointName(bot, view)}». Выберите отчёт:`, { reply_markup: keyboardFor(bot, chatId) });
      }
      if (kind === "m") {
        await answer();
        if (sessionId === "home") return sendHome(bot, chatId);
        if (sessionId === "point") return choosePoint(bot, chatId);
        if (sessionId === "help") return say(bot, chatId, helpText(bot), { reply_markup: reportKeyboard("help") });
        const mk = MENU[sessionId] && sessionId !== "more" ? sessionId : (MORE.find(([k]) => k === sessionId) || [])[0];
        if (!mk) return;
        return say(bot, chatId, await report(bot, mk, viewOf(bot, chatId)), { reply_markup: reportKeyboard(mk) });
      }
      const key = (MORE.find(([k]) => k === sessionId) || [])[0];
      if (!key) return answer();
      await answer();
      return say(bot, chatId, await report(bot, key, viewOf(bot, chatId)), { reply_markup: keyboardFor(bot, chatId) });
    }

    if (!chatId || (!isStaffChat(bot, chatId) && !isOwnerChat(bot, chatId))) return answer("Нет доступа");
    // Нажимать кнопки могут только люди из списка — даже в рабочей группе.
    if (!userId || !roleOf(bot.cfg, userId)) {
      return answer(`Нет доступа. Ваш ${IDN}: ${userId || "?"} — попросите владельца добавить его в кабинете.`, true);
    }
    if (!/^[A-Za-z0-9_-]{1,128}$/.test(sessionId || "")) return answer();

    // «Подтвердить бронь» — из темы «Брони».
    if (kind === "bk") {
      let tidB = null;
      for (const p of (bot.points && bot.points.length ? bot.points : [{ id: bot.tenantId }])) {
        if ((await tenantRef(p.id).collection("reservations").doc(sessionId).get()).exists) { tidB = p.id; break; }
      }
      if (!tidB) return answer("Бронь не найдена");
      const ref = tenantRef(tidB).collection("reservations").doc(sessionId);
      let result = "";
      await db().runTransaction(async (tx) => {
        const b = (await tx.get(ref)).data();
        if (!b) { result = "Бронь не найдена"; return; }
        const st = b.status || "new";
        if (st !== "new") { result = st === "confirmed" ? "Бронь уже подтверждена" : "Бронь уже не новая"; return; }
        tx.update(ref, { status: "confirmed", confirmedAt: admin.firestore.Timestamp.now(), confirmedVia: "bot" });
        result = "Бронь подтверждена";
      });
      const b = (await ref.get()).data() || {};
      await api(bot.token, "editMessageReplyMarkup", { chat_id: chatId, message_id: q.message.message_id,
        reply_markup: bookingKeyboard(b, sessionId, bookingUrl(tidB, sessionId)) }).catch(() => {});
      return answer(result);
    }

    const tid = await tenantOfSession(bot, sessionId);
    const sesRef = tenantRef(tid).collection("sessions").doc(sessionId);
    const who = [q.from && q.from.first_name, q.from && q.from.last_name].filter(Boolean).join(" ") || "Сотрудник";

    // Режим РФ: имя курьера — в справочник, в чеке только отметка.
    const rf = await rfMode(tid);
    let courierToSave = "";

    if (kind === "s") {
      let result = "";
      await db().runTransaction(async (tx) => {
        const s = (await tx.get(sesRef)).data();
        const inWork = s && (s.status === "active" || s.deliveryOpen === true);
        if (!s || !inWork || s.tableId !== TAKEAWAY_TABLE) { result = "Заказ уже закрыт"; return; }
        const type = s.orderType === "delivery" ? "delivery" : "takeaway";
        if (needsConfirm(s) && flow.normalize(type, s.deliveryStatus) === "new") {
          result = s.source === "app" ? "Подтвердите на кассе после звонка гостю" : "Подтвердите заказ на кассе";
          return;
        }
        if (!flow.canMove(type, s.deliveryStatus, arg)) {
          result = `Статус уже «${flow.label(type, s.deliveryStatus)}»`;
          return;
        }
        const patch = { deliveryStatus: arg, deliveryStatusAt: admin.firestore.Timestamp.now() };
        if (arg === "done") patch.deliveryOpen = false;
        if (arg === "courier" && !(s.courierName || s.courierSet)) {
          patch.courierSet = true;
          if (rf) courierToSave = who;
          else patch.courierName = who;
        }
        tx.update(sesRef, patch);
        result = flow.label(type, arg);
      });
      if (courierToSave) await saveCourier(tid, sessionId, courierToSave);
      // Карточку обновит слушатель чеков — тот же путь, что и для нажатий на кассе.
      return answer(result);
    }

    if (kind === "c") {
      const team = (await onShiftStaff(tid)).filter((m) => m.id);
      const tz = (await venueOf(tid).catch(() => ({}))).timezone;
      // Курьеры приложения на смене — номером; заказ уйдёт им в приложение.
      const apps = courierApi ? await courierApi.onShiftFor(tid).catch(() => []) : [];
      const rows = apps.slice(0, 8).map((c) => [{
        text: `🛵 Курьер №${c.no} · ${c.busy ? `везёт ${c.busy}` : "свободен"}`,
        callback_data: `a:${sessionId}:${c.id}`.slice(0, 64),
      }]);
      // Без имён: должность и время начала смены отличают людей друг от друга.
      rows.push(...team.slice(0, 8).map((m) => [{ text: `${m.role}${m.since ? ` · с ${hhmm(m.since, tz)}` : ""}`, callback_data: `k:${sessionId}:${m.id}`.slice(0, 64) }]));
      rows.push([{ text: "🙋 Я везу", callback_data: `k:${sessionId}:me` }]);
      rows.push([{ text: "← Назад", callback_data: `b:${sessionId}` }]);
      await api(bot.token, "editMessageReplyMarkup", { chat_id: chatId, message_id: q.message.message_id, reply_markup: { inline_keyboard: rows } }).catch(() => {});
      return answer("Кто везёт?");
    }

    if (kind === "a") {
      if (!courierApi || !/^[A-Za-z0-9_-]{1,64}$/.test(arg || "")) return answer();
      let text = "";
      try {
        await courierApi.assignFromBot(tid, sessionId, arg);
      } catch (e) {
        text = e && e.message ? e.message : "Не получилось назначить";
      }
      const s = (await sesRef.get()).data();
      if (s) await refreshCard(bot, tid, { id: sessionId, ...s }, true);
      return answer(text || "Курьер назначен — заказ у него в приложении", !!text);
    }

    if (kind === "k" || kind === "b") {
      if (kind === "k") {
        let name = who;
        if (arg !== "me") {
          const m = (await onShiftStaff(tid)).find((x) => x.id === arg);
          if (m) name = await nameOfWho(tid, m.raw, m.id);
        }
        let assigned = false;
        await db().runTransaction(async (tx) => {
          const s = (await tx.get(sesRef)).data();
          if (!s || !(s.status === "active" || s.deliveryOpen === true)) return;
          const patch = rf ? { courierSet: true } : { courierName: name, courierSet: true };
          assigned = true;
          // Готовый к передаче заказ сразу уходит «у курьера».
          if (s.orderType === "delivery" && flow.canMove("delivery", s.deliveryStatus, "courier") && s.deliveryStatus === "cooking") {
            Object.assign(patch, { deliveryStatus: "courier", deliveryStatusAt: admin.firestore.Timestamp.now() });
          }
          tx.update(sesRef, patch);
        });
        if (rf && assigned) await saveCourier(tid, sessionId, name);
      }
      const s = (await sesRef.get()).data();
      if (s) await refreshCard(bot, tid, { id: sessionId, ...s }, true);
      return answer(kind === "k" ? "Курьер назначен" : "");
    }
    return answer();
  }

  /** Имя курьера — в справочник в РФ (режим rf). */
  async function saveCourier(tenantId, sessionId, name) {
    await pii.put(tenantId, [{ k: "delivery", id: sessionId, fields: { extra: { courierName: name } } }])
      .catch((e) => console.error(`telegram courier (${tenantId}): ${e.message}`));
  }

  // ------------------------------------------------------------ копия данных точки
  //
  // Каждое чтение Firestore — из суточной квоты, а отчёты бота раньше
  // перечитывали все чеки дня (неделя — за 14 дней) при каждом нажатии.
  // Теперь сервер держит копию у себя, и отчёты считаются из неё:
  //  - чеки текущих рабочих суток — живой подпиской: чек читается один раз,
  //    когда его закрыли (и ещё раз — при возврате);
  //  - прошедшие сутки (до KEEP_DAYS) — в файле на сервере: из Firestore их
  //    читаем один раз; вчерашние перечитываем утром ещё раз — на случай
  //    касс, работавших без сети;
  //  - заведение, лояльность, смена кассы — подписками на документы.
  // Возврат и его отмена (refundedAt) обновляют копию. Подписка не
  // поднялась — отчёты читают Firestore напрямую, как раньше.

  /** tenantId → копия точки (пока точку слушает бот). */
  const stores = new Map();

  function watchDoc(st, ref, apply) {
    return new Promise((resolve) => {
      let first = true;
      const done = () => { if (first) { first = false; resolve(); } };
      st.unsubs.push(ref.onSnapshot((snap) => {
        Promise.resolve(apply(snap.exists ? snap.data() || {} : null)).catch(() => {}).then(done);
      }, (e) => {
        // Без настроек точки копия не годится — отчёты читают базу напрямую.
        console.error(`telegram copy (${st.tid}): ${e.message}`);
        st.failed = true;
        done();
      }));
    });
  }

  const cacheFile = (tid) => path.join(cacheRoot, `${tid}.json`);

  function saveSoon(st) {
    if (st.saveTimer || st.closed) return;
    st.saveTimer = setTimeout(() => { st.saveTimer = null; saveStore(st); }, 1000);
    if (st.saveTimer.unref) st.saveTimer.unref();
  }

  /** В файл — только прошедшие полные сутки: сегодняшние чеки придут подпиской. */
  function saveStore(st) {
    if (!st.today) return;
    const sales = [...st.sales.values()].filter((x) => x.closedAt < st.today && st.days.has(dayStartOf(st, x.closedAt)));
    const data = JSON.stringify({ v: 1, tz: st.venue.timezone || "", today: st.today, reconciled: st.reconciled || 0, days: [...st.days], sales });
    try {
      fs.mkdirSync(cacheRoot, { recursive: true, mode: 0o700 });
      const tmp = `${cacheFile(st.tid)}.tmp`;
      fs.writeFileSync(tmp, data, { mode: 0o600 });
      fs.renameSync(tmp, cacheFile(st.tid));
    } catch (e) {
      console.error(`telegram copy (${st.tid}): не записать файл — ${e.message}`);
    }
  }

  function loadStore(st) {
    let f;
    try {
      f = JSON.parse(fs.readFileSync(cacheFile(st.tid), "utf8"));
    } catch (_) {
      return;
    }
    // Сменили часовой пояс — границы суток другие, копия не годится.
    if (!f || f.v !== 1 || (f.tz || "") !== (st.venue.timezone || "")) return;
    const today = businessDayStart(new Date(), st.venue.timezone).getTime();
    const oldest = today - KEEP_DAYS * DAY_MS;
    for (const d of f.days || []) if (d >= oldest && d < today) st.days.add(d);
    for (const x of f.sales || []) if (x && x.id && x.closedAt >= oldest && x.closedAt < today) st.sales.set(x.id, x);
    st.reconciled = f.reconciled || 0;
  }

  /** Начало рабочих суток, в которые закрыт чек (ms). */
  function dayStartOf(st, ms) {
    if (ms >= st.today) return st.today + Math.floor((ms - st.today) / DAY_MS) * DAY_MS;
    return st.today - Math.ceil((st.today - ms) / DAY_MS) * DAY_MS;
  }

  function acquireStore(tid) {
    let st = stores.get(tid);
    if (!st) {
      st = { tid, refs: 0, venue: {}, ex: true, shift: null, sales: new Map(), days: new Set(), loading: new Map(),
        today: 0, reconciled: 0, unsubs: [], liveUnsub: null, liveReady: null, liveFailed: false, closed: false };
      stores.set(tid, st);
      st.ready = openStore(st).catch((e) => {
        console.error(`telegram copy (${tid}): ${e.message}; отчёты читают базу напрямую`);
        st.failed = true;
      }).then(() => { st.isReady = true; });
    }
    st.refs++;
    return () => {
      if (--st.refs > 0) return;
      st.closed = true;
      stores.delete(tid);
      if (st.saveTimer) clearTimeout(st.saveTimer);
      saveStore(st);
      for (const u of [...st.unsubs, st.liveUnsub, st.shiftUnsub]) { try { if (u) u(); } catch (_) { /* уже отписан */ } }
    };
  }

  async function openStore(st) {
    const t = tenantRef(st.tid);
    await watchDoc(st, t, (d) => { st.venue = d || {}; });
    await watchDoc(st, t.collection("settings").doc("loyalty"), (d) => {
      st.ex = d && typeof d.excludeTobaccoFromPromo === "boolean" ? d.excludeTobaccoFromPromo : true;
    });
    // Смена кассы: какая открыта — и сама смена (время открытия, размен).
    await watchDoc(st, t.collection("meta").doc("shiftState"), (d) => {
      const id = d && d.openShiftId ? String(d.openShiftId) : null;
      if (id === st.shiftId) return null;
      if (st.shiftUnsub) { try { st.shiftUnsub(); } catch (_) { /* уже отписан */ } }
      st.shiftId = id;
      st.shiftUnsub = null;
      st.shift = null;
      if (!id) return null;
      return new Promise((resolve) => {
        st.shiftUnsub = t.collection("shifts").doc(id).onSnapshot((snap) => {
          const sh = snap.exists ? snap.data() : null;
          const openedAt = sh && (sh.status || "open") === "open" ? toDate(sh.openedAt) : null;
          if (st.shiftId === id) st.shift = openedAt ? { id, openedAt, data: sh } : null;
          resolve();
        }, (e) => { console.error(`telegram copy (${st.tid}): ${e.message}`); resolve(); });
      });
    });
    loadStore(st);
    await watchToday(st);
    // Возвраты (и их отмена) за срок копии — обновляем сохранённые чеки.
    const cutoff = Date.now() - (KEEP_DAYS + 1) * DAY_MS;
    let first = true;
    st.unsubs.push(t.collection("sessions").where("refundedAt", ">=", new Date(cutoff)).onSnapshot(async (snap) => {
      const stale = [];
      for (const ch of snap.docChanges()) {
        // Вернули отдельные блюда: исходный чек стал меньше, а этот — новый.
        const from = ch.type !== "removed" && String(ch.doc.data().refundOf || "");
        if (from && st.sales.has(from)) { stale.push(from); st.sales.set(ch.doc.id, saleOf(ch.doc.id, ch.doc.data())); continue; }
        if (!st.sales.has(ch.doc.id)) continue;
        if (ch.type === "removed") stale.push(ch.doc.id);
        else st.sales.set(ch.doc.id, saleOf(ch.doc.id, ch.doc.data()));
      }
      if (first) {
        // Возврат отменили, пока сервер не работал.
        first = false;
        const ids = new Set(snap.docs.map((d) => d.id));
        for (const x of st.sales.values()) if (x.refunded && x.refundedAt >= cutoff && !ids.has(x.id)) stale.push(x.id);
      }
      for (const id of stale) {
        const d = await t.collection("sessions").doc(id).get().catch(() => null);
        if (d && d.exists) st.sales.set(id, saleOf(id, d.data()));
        else if (d) st.sales.delete(id);
      }
      saveSoon(st);
    }, (e) => console.error(`telegram copy refunds (${st.tid}): ${e.message}`)));
  }

  /**
   * Подписка на чеки текущих рабочих суток. Сутки сменились — вчерашние
   * становятся полными (в файл), подписка — с новых суток.
   */
  function watchToday(st) {
    const start = businessDayStart(new Date(), st.venue.timezone).getTime();
    if (st.today === start && (st.liveUnsub || st.liveFailed)) return st.liveReady;
    if (st.today && st.today < start) {
      if (st.liveUnsub && !st.liveFailed) for (let d = st.today; d < start; d += DAY_MS) st.days.add(d);
      const oldest = start - KEEP_DAYS * DAY_MS;
      for (const [id, x] of st.sales) if (x.closedAt < oldest && !(x.refundedAt >= oldest)) st.sales.delete(id);
      for (const d of [...st.days]) if (d < oldest) st.days.delete(d);
    }
    if (st.liveUnsub) { try { st.liveUnsub(); } catch (_) { /* уже отписан */ } }
    st.liveUnsub = null;
    if (st.refundUnsub) { try { st.refundUnsub(); } catch (_) { /* уже отписан */ } }
    st.refundUnsub = null;
    st.liveFailed = false;
    st.today = start;
    // Возврат вчерашнего (или более старого) чека — это сегодняшний возврат:
    // подписка на сегодняшние закрытия его не видит.
    st.refundUnsub = tenantRef(st.tid).collection("sessions").where("refundedAt", ">=", new Date(start)).onSnapshot((snap) => {
      for (const ch of snap.docChanges()) st.sales.set(ch.doc.id, saleOf(ch.doc.id, ch.doc.data()));
      if (snap.docChanges().length) saveSoon(st);
    }, (e) => console.error(`telegram copy (${st.tid}): подписка на возвраты — ${e.message}`));
    st.liveReady = new Promise((resolve) => {
      let first = true;
      st.liveUnsub = tenantRef(st.tid).collection("sessions").where("closedAt", ">=", new Date(start)).onSnapshot((snap) => {
        for (const ch of snap.docChanges()) {
          if (ch.type === "removed") st.sales.delete(ch.doc.id);
          else st.sales.set(ch.doc.id, saleOf(ch.doc.id, ch.doc.data()));
        }
        if (first) { first = false; resolve(); }
      }, (e) => {
        console.error(`telegram copy (${st.tid}): подписка на чеки — ${e.message}; отчёты читают базу напрямую`);
        st.liveFailed = true;
        st.liveUnsub = null;
        if (first) { first = false; resolve(); }
      });
    });
    saveSoon(st);
    return st.liveReady;
  }

  /** Прошедшие сутки [from, to) (границы — начала суток) — одним запросом, в копию. */
  async function loadDays(st, from, to, replace = false) {
    const key = `${from}-${to}`;
    if (st.loading.has(key)) return st.loading.get(key);
    const p = (async () => {
      const snap = await tenantRef(st.tid).collection("sessions")
        .where("closedAt", ">=", new Date(from)).where("closedAt", "<", new Date(to)).get();
      if (replace) for (const [id, x] of st.sales) if (x.closedAt >= from && x.closedAt < to) st.sales.delete(id);
      for (const d of snap.docs) st.sales.set(d.id, saleOf(d.id, d.data()));
      for (let d = from; d < to; d += DAY_MS) st.days.add(d);
      saveSoon(st);
    })().finally(() => st.loading.delete(key));
    st.loading.set(key, p);
    return p;
  }

  /**
   * Копия точки, если она есть и исправна. Firestore не отвечает и копия
   * ещё не поднялась — не ждём дольше 15 секунд: читаем базу напрямую.
   */
  async function storeOf(tid) {
    const st = stores.get(tid);
    if (!st) return null;
    if (!st.isReady) {
      let timer;
      await Promise.race([st.ready, new Promise((r) => { timer = setTimeout(r, 15000); })]);
      clearTimeout(timer);
    }
    return st.isReady && !st.failed && !st.closed ? st : null;
  }

  /** Чеки из копии; недостающие прошедшие сутки — один раз из Firestore. */
  async function salesFromStore(st, from, to) {
    await watchToday(st);
    if (st.liveFailed) return null;
    const oldest = st.today - KEEP_DAYS * DAY_MS;
    const first = Math.max(dayStartOf(st, Math.max(from, oldest)), oldest);
    // Недостающие сутки — подряд идущими кусками, по запросу на кусок.
    let gap = null;
    for (let d = first; d < st.today && d < to; d += DAY_MS) {
      if (!st.days.has(d)) { if (gap === null) gap = d; continue; }
      if (gap !== null) { await loadDays(st, gap, d); gap = null; }
    }
    if (gap !== null) await loadDays(st, gap, Math.min(st.today, dayStartOf(st, to - 1) + DAY_MS));
    const out = [];
    for (const x of st.sales.values()) {
      if ((x.closedAt >= from && x.closedAt < to) || (x.refundedAt >= from && x.refundedAt < to)) out.push(x);
    }
    // Старше срока копии (забытая смена кассы) — прямо из базы, без копии.
    if (from < oldest) {
      const snap = await tenantRef(st.tid).collection("sessions")
        .where("closedAt", ">=", new Date(from)).where("closedAt", "<", new Date(Math.min(oldest, to))).get();
      for (const d of snap.docs) out.push(saleOf(d.id, d.data()));
    }
    return out;
  }

  /** Утром — вчерашние сутки ещё раз: касса без сети могла прислать чеки позже. */
  async function reconcileStores() {
    for (const st of stores.values()) {
      try {
        // Копия ещё не поднялась — утренняя сверка подождёт следующего круга.
        if (!st.isReady || st.failed || st.closed) continue;
        await watchToday(st);
        const h = localParts(new Date(), st.venue.timezone).h;
        if (st.liveFailed || st.reconciled === st.today || h < DAY_START_HOUR + 1) continue;
        await loadDays(st, st.today - DAY_MS, st.today, true);
        st.reconciled = st.today;
        saveSoon(st);
      } catch (e) {
        console.error(`telegram copy (${st.tid}): ${e.message}`);
      }
    }
  }

  // ------------------------------------------------------------ данные для отчётов

  async function venueOf(tenantId) {
    const st = await storeOf(tenantId);
    if (st) return st.venue || {};
    return (await tenantRef(tenantId).get()).data() || {};
  }

  async function loyaltyExclude(tenantId) {
    const st = await storeOf(tenantId);
    if (st) return st.ex;
    const l = (await tenantRef(tenantId).collection("settings").doc("loyalty").get()).data() || {};
    return typeof l.excludeTobaccoFromPromo === "boolean" ? l.excludeTobaccoFromPromo : true;
  }

  /**
   * Закрытые чеки с start; end не задан — без верхней границы. Время
   * закрытия ставят часы кассы: если они спешат хоть на минуту, условие
   * «раньше, чем сейчас на сервере» прятало только что пробитый чек.
   * У точек бота — из копии на сервере.
   */
  async function closedSince(tenantId, start, end = null) {
    const period = { from: start.getTime(), to: end ? end.getTime() : Infinity };
    const st = await storeOf(tenantId);
    if (st) {
      const out = await salesFromStore(st, period.from, period.to);
      if (out) return Object.assign(out, { period });
    }
    // И чеки, возвращённые за период, — за какой бы день они ни были.
    const byId = new Map();
    for (const field of ["closedAt", "refundedAt"]) {
      let q = tenantRef(tenantId).collection("sessions").where(field, ">=", start);
      if (end) q = q.where(field, "<", end);
      for (const d of (await q.get()).docs) byId.set(d.id, { id: d.id, ...d.data() });
    }
    return Object.assign([...byId.values()], { period });
  }

  /** Открытая кассовая смена — та же, что «Текущая смена» в X-отчёте. */
  async function openCashShift(tenantId) {
    const store = await storeOf(tenantId);
    if (store) return store.shift;
    const st = (await tenantRef(tenantId).collection("meta").doc("shiftState").get()).data() || {};
    if (!st.openShiftId) return null;
    const sh = (await tenantRef(tenantId).collection("shifts").doc(String(st.openShiftId)).get()).data();
    const openedAt = sh && (sh.status || "open") === "open" ? toDate(sh.openedAt) : null;
    return openedAt ? { id: String(st.openShiftId), openedAt, data: sh } : null;
  }

  /** «с 15:43» или «с 09.10 22:00», если смену открыли в другой день. */
  function sinceLabel(date, tz, now = new Date()) {
    const a = localParts(date, tz);
    const b = localParts(now, tz);
    const day = a.d === b.d && a.m === b.m && a.y === b.y ? "" : `${String(a.d).padStart(2, "0")}.${String(a.m).padStart(2, "0")} `;
    return `с ${day}${hhmm(date, tz)}`;
  }

  async function activeSessions(tenantId) {
    const snap = await tenantRef(tenantId).collection("sessions").where("status", "==", "active").get();
    return snap.docs.map((d) => ({ id: d.id, ...d.data() }));
  }

  async function onShiftStaff(tenantId) {
    const snap = await tenantRef(tenantId).collection("staffShifts").where("status", "==", "open").get();
    const out = [];
    for (const d of snap.docs) {
      const s = d.data();
      const emp = s.employeeId ? (await tenantRef(tenantId).collection("employees").doc(s.employeeId).get()).data() || {} : {};
      // Имени нет: в Telegram — должность и время, имя — на странице в РФ.
      out.push({ id: s.employeeId || "", raw: s.employeeName || "", position: emp.position || "", role: roleLabel(emp), since: toDate(s.startedAt) });
    }
    return out.sort((a, b) => (a.since || 0) - (b.since || 0));
  }

  /** Сегодняшние рабочие сутки точки: заведение, часовой пояс, начало. */
  async function dayOf(tid) {
    const venue = await venueOf(tid);
    const now = new Date();
    return { venue, tz: venue.timezone, now, start: businessDayStart(now, venue.timezone), ex: await loyaltyExclude(tid) };
  }

  /** Деньги точки за сегодня и смену кассы — для «Выручки» и сводки сети. */
  async function moneyOf(tid) {
    const d = await dayOf(tid);
    const st = salesStats(await closedSince(tid, d.start), d.ex);
    const open = await activeSessions(tid);
    const shift = await openCashShift(tid);
    const shiftSt = shift ? salesStats(await closedSince(tid, shift.openedAt), d.ex) : null;
    return { ...d, st, open, openSum: open.reduce((a, s) => a + sessionBill(s), 0), shift, shiftSt, stale: shift ? staleCashText(shift.openedAt, d.tz, d.now) : null };
  }

  async function auditSince(tid, start, end = null) {
    let q = tenantRef(tid).collection("auditLog").where("createdAt", ">=", start);
    if (end) q = q.where("createdAt", "<", end);
    return (await q.get()).docs.map((x) => x.data());
  }

  /** Неделя: 7 рабочих суток по сегодня включительно и прошлые 7 — для сравнения. */
  async function weekOf(tid) {
    const d = await dayOf(tid);
    const from = new Date(d.start.getTime() - 6 * DAY_MS);
    const prevFrom = from.getTime() - 7 * DAY_MS;
    const sessions = await closedSince(tid, new Date(prevFrom));
    // Сутки — как Z-отчёт: продажи по закрытию, возвраты по дню возврата.
    return {
      tz: d.tz,
      days: Array.from({ length: 7 }, (_, i) => {
        const a = from.getTime() + i * DAY_MS;
        return { start: new Date(a), st: salesStats(sessions, d.ex, { from: a, to: i === 6 ? Infinity : a + DAY_MS }) };
      }),
      prev: salesStats(sessions, d.ex, { from: prevFrom, to: from.getTime() }),
    };
  }

  function weekText(days, prevRevenue, tz) {
    const lines = ["📆 Неделя по дням (рабочие сутки с 6:00):"];
    let revenue = 0;
    let gross = 0;
    let checks = 0;
    days.forEach((x, i) => {
      revenue += x.revenue;
      gross += x.gross ?? x.revenue;
      checks += x.checks;
      lines.push(`${dayLabel(x.start, tz)}${i === days.length - 1 ? " (сегодня)" : ""} — ${rub(x.revenue)} · ${x.checks} чек.`);
    });
    lines.push("", `Итого: ${rub(revenue)} · ${checks} чек.${checks ? ` · средний ${rubAvg(gross / checks)}` : ""}`);
    if (prevRevenue > 0) {
      const diff = Math.round(((revenue - prevRevenue) / prevRevenue) * 100);
      lines.push(`К прошлым 7 дням (${rub(prevRevenue)}): ${diff > 0 ? "+" : ""}${diff}%`);
    }
    return lines.join("\n");
  }

  // ------------------------------------------------------------ отчёты по точке

  const ONE = {
    async revenue(bot, tid) {
      const m = await moneyOf(tid);
      const st = m.st;
      // Смена кассы — те же цифры, что «Текущая смена» в X-отчёте: ночная
      // смена, начатая вчера, видна целиком.
      const shiftLine = m.shift
        ? `Смена кассы ${sinceLabel(m.shift.openedAt, m.tz)}: ${rub(m.shiftSt.revenue)} · чеков ${m.shiftSt.checks}`
          + ` (нал. ${rub(m.shiftSt.cash)}, карта ${rub(m.shiftSt.card)}, терминал/СБП ${rub(m.shiftSt.terminal)})`
        : "Касса закрыта — смена не открыта";
      return [
        venueTitle(m.venue) ? `🏠 ${venueTitle(m.venue)}` : "",
        `💰 Выручка сегодня (с ${DAY_START_HOUR}:00)`,
        `✅ Оплачено (закрытые чеки): ${rub(st.revenue)}`,
        `🕒 Ещё не оплачено (открытые): ${rub(m.openSum)} · ${m.open.length} чек.`,
        `📊 Всего с открытыми: ${rub(st.revenue + m.openSum)}`,
        "",
        `Чеков закрыто: ${st.checks}${st.checks ? ` · средний ${rubAvg(avgCheck(st))}` : ""}`,
        st.refunds ? `Возвраты: ${st.refunds} на ${rub(st.refundSum)} (уже вычтены)` : "",
        `Наличные ${rub(st.cash)} · карта ${rub(st.card)} · терминал/СБП ${rub(st.terminal)}`,
        st.aggregator ? `Агрегаторы: ${rub(st.aggregator)} (переведут позже)` : "",
        st.comp ? `За счёт заведения: ${rub(st.comp)}` : "",
        st.takeaway || st.delivery ? `С собой: ${st.takeaway} · доставка: ${st.delivery}` : "",
        "",
        shiftLine,
        m.stale ? `\n⚠️ ${m.stale[0].toUpperCase()}${m.stale.slice(1)}.` : "",
      ].filter(Boolean).join("\n");
    },
    async avg(bot, tid) {
      const d = await dayOf(tid);
      const today = salesStats(await closedSince(tid, d.start), d.ex);
      // Вчера к этому же часу — честное сравнение незаконченного дня.
      const yStart = new Date(d.start.getTime() - DAY_MS);
      const yesterday = salesStats(await closedSince(tid, yStart, new Date(d.now.getTime() - DAY_MS)), d.ex);
      const a = avgCheck(today);
      const b = avgCheck(yesterday);
      const diff = b ? Math.round(((a - b) / b) * 100) : null;
      return `🧾 Средний чек сегодня: ${rubAvg(a)} (${today.checks} чек.)\n`
        + `Вчера к этому часу: ${rubAvg(b)} (${yesterday.checks} чек.)${diff === null ? "" : `\nИзменение: ${diff > 0 ? "+" : ""}${diff}%`}`;
    },
    async kinds(bot, tid) {
      const d = await dayOf(tid);
      const st = salesStats(await closedSince(tid, d.start), d.ex);
      const total = st.kinds.kitchen + st.kinds.bar + st.kinds.hookah + st.kinds.service;
      const pct = (v) => (total ? Math.round((v / total) * 100) : 0);
      return [
        "🍽 Доли выручки сегодня:",
        `Кухня: ${rub(st.kinds.kitchen)} · ${pct(st.kinds.kitchen)}%`,
        `Бар: ${rub(st.kinds.bar)} · ${pct(st.kinds.bar)}%`,
        st.kinds.hookah ? `Кальяны: ${rub(st.kinds.hookah)} · ${pct(st.kinds.hookah)}%` : "",
        st.kinds.service ? `Услуги: ${rub(st.kinds.service)} · ${pct(st.kinds.service)}%` : "",
      ].filter(Boolean).join("\n");
    },
    async seating(bot, tid) {
      const tables = await tenantRef(tid).collection("tables").get();
      const hall = tables.docs.filter((d) => d.id !== TAKEAWAY_TABLE);
      const busy = hall.filter((d) => (d.data().activeSessionIds || []).length > 0).length;
      const open = await activeSessions(tid);
      const take = open.filter((s) => s.tableId === TAKEAWAY_TABLE).length;
      const pct = hall.length ? Math.round((busy / hall.length) * 100) : 0;
      const b = await bookingsOf(tid);
      const next = b.upcoming[0];
      return `🪑 Посадка: занято ${busy} из ${hall.length} столов (${pct}%)\nОткрытых чеков в зале: ${open.length - take}`
        + (take ? `\nС собой и доставка в работе: ${take}` : "")
        + (b.list.length ? `\nБроней сегодня: ${b.list.length}${next ? ` · ближайшая в ${hhmm(next.at, b.tz)}` : ""}` : "");
    },
    async shift(bot, tid) {
      const venue = await venueOf(tid);
      const now = new Date();
      const team = await onShiftStaff(tid);
      const cash = await openCashShift(tid);
      const lines = [cash ? `👥 Касса открыта ${sinceLabel(cash.openedAt, venue.timezone)}` : "👥 Касса закрыта — смена не открыта"];
      const stale = cash ? staleCashText(cash.openedAt, venue.timezone, now) : null;
      if (stale) lines.push(`⚠️ ${stale[0].toUpperCase()}${stale.slice(1)}.`);
      if (!team.length) lines.push("На смене никого не отмечено.");
      for (const m of team) {
        const old = m.since && now.getTime() - m.since.getTime() > STALE_STAFF_SHIFT_MS;
        lines.push(`• ${m.role}${m.since ? `, ${sinceLabel(m.since, venue.timezone, now)}` : ""}${old ? " ⚠️ не закрыта" : ""}`);
      }
      if (team.some((m) => m.since && now.getTime() - m.since.getTime() > STALE_STAFF_SHIFT_MS)) {
        lines.push("⚠️ — личная смена идёт больше 16 часов: похоже, её забыли закрыть на кассе (зарплата посчитается неверно).");
      }
      if (team.length) lines.push("", `Кто именно: ${whoUrl(tid, "team", "now")}`);
      return lines.join("\n");
    },
    async delivery(bot, tid) {
      const open = (await activeSessions(tid)).filter((s) => s.tableId === TAKEAWAY_TABLE);
      if (!open.length) return "🛵 Заказов с собой и доставки в работе нет.";
      open.sort((a, b) => (Number(a.orderNo) || 0) - (Number(b.orderNo) || 0));
      return ["🛵 В работе:"].concat(open.map((s) => {
        const type = s.orderType === "delivery" ? "delivery" : "takeaway";
        const paid = (Number(s.guestPaidTotal) || 0) > 0 ? " · оплачен онлайн" : "";
        const app = s.source === "app" ? " · 📱" : "";
        return `• №${orderNo(s.id, s.orderNo)} ${type === "delivery" ? "доставка" : "с собой"} — ${flow.label(type, s.deliveryStatus)}, ${rub(sessionBill(s))}${paid}${app}`;
      })).join("\n");
    },
    async cash(bot, tid) {
      const venue = await venueOf(tid);
      const shift = await openCashShift(tid);
      if (!shift) return "💵 Касса закрыта — смена не открыта.";
      const all = await closedSince(tid, shift.openedAt);
      const sessions = all.filter((s) => s.status !== "cancelled");
      let sales = 0;
      let tips = 0;
      for (const s of sessions) {
        // Чек прошлой смены, возвращённый в этой, — не продажа этой смены
        // (выданные наличные — в «возвратах наличными» из операций кассы).
        if (msOf(s.closedAt) < shift.openedAt.getTime()) continue;
        if (s.closedWithoutPayment || s.training === true) continue;
        if (s.refunded && !s.refundCashOut) continue;
        sales += Number(s.paymentCash) || 0;
        tips += Number(s.tipsCash) || 0;
      }
      const ops = (await tenantRef(tid).collection("cashOps").where("shiftId", "==", shift.id).get()).docs.map((d) => d.data()).filter((o) => !o.cancelled);
      const sumOf = (type) => ops.filter((o) => o.type === type).reduce((a, o) => a + (Number(o.amount) || 0), 0);
      const opening = Number(shift.data.openingCash) || 0;
      const dep = sumOf("deposit");
      const col = sumOf("collection");
      const pay = sumOf("payout");
      const ref = sumOf("refund");
      const expected = opening + sales + tips + dep - col - pay - ref;
      const st = salesStats(all, await loyaltyExclude(tid));
      const stale = staleCashText(shift.openedAt, venue.timezone);
      return [
        `💵 Касса, смена ${sinceLabel(shift.openedAt, venue.timezone)}`,
        `На начало смены: ${rub(opening)}`,
        `+ наличные продажи: ${rub(sales)}`,
        tips ? `+ чаевые наличными: ${rub(tips)}` : "",
        dep ? `+ внесения: ${rub(dep)}` : "",
        col ? `− инкассация: ${rub(col)}` : "",
        pay ? `− выплаты: ${rub(pay)}` : "",
        ref ? `− возвраты наличными: ${rub(ref)}` : "",
        `= должно быть в кассе: ${rub(expected)}`,
        "",
        `Безнал за смену: карта ${rub(st.card)} · терминал/СБП ${rub(st.terminal)}${st.aggregator ? ` · агрегаторы ${rub(st.aggregator)}` : ""}`,
        stale ? `\n⚠️ ${stale[0].toUpperCase()}${stale.slice(1)}.` : "",
      ].filter((x) => x !== "").join("\n");
    },
    async yesterday(bot, tid) {
      const venue = await venueOf(tid);
      const lb = lastBusinessDay(new Date(), venue.timezone);
      const [sessions, audit] = await Promise.all([closedSince(tid, lb.start, lb.end), auditSince(tid, lb.start, lb.end)]);
      return buildSummary({ venueName: venueTitle(venue) || "Заведение", label: lb.label, sessions, audit, excludeTobacco: await loyaltyExclude(tid) });
    },
    async week(bot, tid) {
      const w = await weekOf(tid);
      return weekText(w.days.map((x) => ({ start: x.start, revenue: x.st.revenue, gross: x.st.gross, checks: x.st.checks })), w.prev.revenue, w.tz);
    },
    async top(bot, tid) {
      const d = await dayOf(tid);
      const top = topItems([salesStats(await closedSince(tid, d.start), d.ex)], 10);
      if (!top.length) return "🏆 Сегодня продаж ещё не было.";
      return ["🏆 Топ продаж сегодня:"].concat(top.map(([n, v, q], i) => `${i + 1}. ${n} — ${q} шт · ${rub(v)}`)).join("\n");
    },
    async stock(bot, tid) {
      const items = (await tenantRef(tid).collection("inventoryItems").get()).docs.map((d) => d.data())
        .filter((x) => x.active !== false && (Number(x.minQuantity) || 0) > 0 && (Number(x.quantity) || 0) <= Number(x.minQuantity));
      if (!items.length) return "📦 Склад: всё в норме, ничего не заканчивается.";
      items.sort((a, b) => (Number(a.quantity) / Number(a.minQuantity)) - (Number(b.quantity) / Number(b.minQuantity)));
      return [`📦 Заканчивается (${items.length}):`].concat(items.slice(0, 25).map((x) =>
        `• ${String(x.name || "—").slice(0, 60)}: ${qtyText(x.quantity, x.unit)} (минимум ${qtyText(x.minQuantity, x.unit)})`)).join("\n");
    },
    async bookings(bot, tid) {
      const b = await bookingsOf(tid);
      if (!b.list.length) return "📖 Броней на сегодня нет.";
      const guests = b.list.reduce((a, r) => a + (Number(r.guestsCount) || 0), 0);
      const waiting = b.list.filter((r) => r.status === "new").length;
      const STATUS = { new: "ждёт подтверждения", confirmed: "подтверждена", seated: "гости пришли" };
      // Без имён и телефонов гостей — время, стол, сколько человек.
      const lines = [`📖 Брони сегодня: ${b.list.length} · гостей ${guests}`];
      if (waiting) lines.push(`⏳ Ждут подтверждения: ${waiting} — подтвердите на кассе`);
      if (b.upcoming.length) {
        lines.push("", "Ближайшие:");
        for (const r of b.upcoming.slice(0, 12)) {
          lines.push(`• ${hhmm(r.at, b.tz)} · ${r.tableName || "стол не выбран"} · ${Number(r.guestsCount) || "?"} гост. · ${STATUS[r.status] || r.status || ""}`);
        }
      }
      return lines.join("\n");
    },
    async voids(bot, tid) {
      const d = await dayOf(tid);
      const audit = await auditSince(tid, d.start);
      const st = salesStats(await closedSince(tid, d.start), d.ex);
      const by = (action) => audit.filter((a) => a.action === action);
      const sum = (list) => list.reduce((a, x) => a + (Number(x.amount) || 0), 0);
      const voided = by("order_item_voided");
      const removed = by("order_item_removed");
      const unpaid = by("closed_without_payment");
      const refunds = by("refund");
      const discounts = by("discount_applied").filter((a) => (Number((a.details || {}).percent) || 0) >= BIG_DISCOUNT_PERCENT);
      const reasons = new Map();
      for (const a of voided) {
        const r = String((a.details || {}).reason || "без причины").slice(0, 40);
        reasons.set(r, (reasons.get(r) || 0) + 1);
      }
      const lines = ["⚠️ Отмены и скидки сегодня:"];
      lines.push(`Отменено позиций, которые уже готовили: ${voided.length}${voided.length ? ` на ${rub(sum(voided))}` : ""}`);
      if (reasons.size) lines.push(`Причины: ${[...reasons.entries()].map(([r, n]) => `${r} ×${n}`).join(", ")}`);
      lines.push(`Удалено до отправки на кухню: ${removed.length}${removed.length ? ` на ${rub(sum(removed))}` : ""}`);
      lines.push(`Закрыто без оплаты: ${unpaid.length}${unpaid.length ? ` на ${rub(sum(unpaid))}` : ""}`);
      lines.push(`Возвратов: ${refunds.length}${refunds.length ? ` на ${rub(sum(refunds))}` : ""}`);
      lines.push(`Скидок от ${BIG_DISCOUNT_PERCENT}%: ${discounts.length}`);
      if (st.discount >= 1) lines.push(`Все скидки в чеках: ${rub(st.discount)}`);
      if (voided.length || unpaid.length || refunds.length) lines.push("", "Кто именно — в кабинете: «Активность и журнал».");
      return lines.join("\n");
    },
    async reviews(bot, tid) {
      const since = new Date(Date.now() - 7 * DAY_MS);
      const list = (await tenantRef(tid).collection("reviews").where("createdAt", ">=", since).get()).docs.map((d) => d.data());
      const rated = list.filter((r) => (Number(r.rating) || 0) > 0);
      if (!rated.length) return "⭐ Отзывов за 7 дней нет.";
      const avg = rated.reduce((a, r) => a + Number(r.rating), 0) / rated.length;
      const count = (n) => rated.filter((r) => Math.round(Number(r.rating)) === n).length;
      const low = rated.filter((r) => Number(r.rating) <= 3).length;
      return [
        `⭐ Отзывы за 7 дней: ${rated.length} · средняя оценка ${avg.toFixed(1).replace(".", ",")}`,
        `5★ ${count(5)} · 4★ ${count(4)} · 3★ ${count(3)} · 2★ ${count(2)} · 1★ ${count(1)}`,
        low ? `Оценок 3 и ниже: ${low} — тексты отзывов в кабинете («Отзывы»).` : "Низких оценок нет 👍",
      ].join("\n");
    },
  };

  /** Брони точки на сегодняшние рабочие сутки, без отменённых. */
  async function bookingsOf(tid) {
    const d = await dayOf(tid);
    const end = new Date(d.start.getTime() + DAY_MS);
    const snap = await tenantRef(tid).collection("reservations").where("startTime", ">=", d.start).where("startTime", "<", end).get();
    const list = snap.docs.map((x) => ({ ...x.data(), at: toDate(x.data().startTime) }))
      .filter((r) => r.at && !["cancelled", "noShow", "no_show"].includes(r.status))
      .sort((a, b) => a.at - b.at);
    const soon = d.now.getTime() - 30 * 60000;
    return { tz: d.tz, list, upcoming: list.filter((r) => r.at.getTime() >= soon && r.status !== "seated") };
  }

  // ------------------------------------------------------------ отчёты по всей сети

  const section = (bot, tid, text) => `${POINT_MARK} ${pointName(bot, tid)}\n${text}`;
  async function perPoint(bot, key) {
    const parts = [];
    for (const p of bot.points) parts.push(section(bot, p.id, await ONE[key](bot, p.id)));
    return `🏢 Сеть «${bot.chainName}» — все точки\n\n${parts.join("\n\n")}`;
  }

  const ALL = {
    async revenue(bot) {
      const per = [];
      for (const p of bot.points) per.push({ p, m: await moneyOf(p.id) });
      const t = per.reduce((a, { m }) => {
        for (const k of ["revenue", "checks", "cash", "card", "terminal", "aggregator", "comp"]) a[k] += m.st[k];
        a.open += m.open.length;
        a.openSum += m.openSum;
        return a;
      }, { revenue: 0, checks: 0, cash: 0, card: 0, terminal: 0, aggregator: 0, comp: 0, open: 0, openSum: 0 });
      const lines = [
        `🏢 Сеть «${bot.chainName}» — все точки`,
        `💰 Выручка сегодня (с ${DAY_START_HOUR}:00)`,
        `✅ Оплачено (закрытые чеки): ${rub(t.revenue)}`,
        `🕒 Ещё не оплачено (открытые): ${rub(t.openSum)} · ${t.open} чек.`,
        `📊 Всего с открытыми: ${rub(t.revenue + t.openSum)}`,
        "",
        `Чеков закрыто: ${t.checks}${t.checks ? ` · средний ${rubAvg(t.revenue / t.checks)}` : ""}`,
        `Наличные ${rub(t.cash)} · карта ${rub(t.card)} · терминал/СБП ${rub(t.terminal)}`,
        t.aggregator ? `Агрегаторы: ${rub(t.aggregator)} (переведут позже)` : "",
        t.comp ? `За счёт заведения: ${rub(t.comp)}` : "",
        "",
      ];
      const warn = [];
      for (const { p, m } of per) {
        const shift = m.shift ? `касса ${sinceLabel(m.shift.openedAt, m.tz)}` : "касса закрыта";
        lines.push(`${POINT_MARK} ${p.name}: ${rub(m.st.revenue)} · ${m.st.checks} чек. · открыто ${m.open.length} · ${shift}`);
        if (m.stale) warn.push(`• ${p.name}: ${m.stale}`);
      }
      if (warn.length) lines.push("", "⚠️ Обратите внимание:", ...warn);
      return lines.filter((x, i) => x !== "" || i > 0).join("\n");
    },
    async avg(bot) {
      let rev = 0;
      let chk = 0;
      const rows = [];
      for (const p of bot.points) {
        const d = await dayOf(p.id);
        const st = salesStats(await closedSince(p.id, d.start), d.ex);
        rev += st.revenue;
        chk += st.checks;
        rows.push(`${POINT_MARK} ${p.name}: ${rubAvg(st.checks ? st.revenue / st.checks : 0)} (${st.checks} чек.)`);
      }
      return [`🏢 Сеть «${bot.chainName}»`, `🧾 Средний чек сегодня: ${rubAvg(chk ? rev / chk : 0)} (${chk} чек.)`, "", ...rows].join("\n");
    },
    async kinds(bot) {
      const total = { kitchen: 0, bar: 0, hookah: 0, service: 0 };
      const rows = [];
      for (const p of bot.points) {
        const d = await dayOf(p.id);
        const st = salesStats(await closedSince(p.id, d.start), d.ex);
        for (const k of Object.keys(total)) total[k] += st.kinds[k];
        rows.push(`${POINT_MARK} ${p.name}: кухня ${rub(st.kinds.kitchen)} · бар ${rub(st.kinds.bar)}${st.kinds.hookah ? ` · кальяны ${rub(st.kinds.hookah)}` : ""}${st.kinds.service ? ` · услуги ${rub(st.kinds.service)}` : ""}`);
      }
      const sum = total.kitchen + total.bar + total.hookah + total.service;
      const pct = (v) => (sum ? Math.round((v / sum) * 100) : 0);
      return [
        `🏢 Сеть «${bot.chainName}» — доли выручки сегодня:`,
        `Кухня: ${rub(total.kitchen)} · ${pct(total.kitchen)}%`,
        `Бар: ${rub(total.bar)} · ${pct(total.bar)}%`,
        total.hookah ? `Кальяны: ${rub(total.hookah)} · ${pct(total.hookah)}%` : "",
        total.service ? `Услуги: ${rub(total.service)} · ${pct(total.service)}%` : "",
        "",
        ...rows,
      ].filter((x, i, a) => x !== "" || (i > 0 && a[i - 1] !== "")).join("\n");
    },
    seating: (bot) => perPoint(bot, "seating"),
    shift: (bot) => perPoint(bot, "shift"),
    delivery: (bot) => perPoint(bot, "delivery"),
    cash: (bot) => perPoint(bot, "cash"),
    async yesterday(bot) {
      const home = await venueOf(bot.tenantId);
      const lb = lastBusinessDay(new Date(), home.timezone);
      return buildChainSummary({ chainName: bot.chainName, label: lb.label, points: await chainDay(bot, lb) });
    },
    async week(bot) {
      const days = Array.from({ length: 7 }, () => ({ start: null, revenue: 0, checks: 0 }));
      let prev = 0;
      let tz;
      const rows = [];
      for (const p of bot.points) {
        const w = await weekOf(p.id);
        tz = tz || w.tz;
        w.days.forEach((x, i) => {
          days[i].start = days[i].start || x.start;
          days[i].revenue += x.st.revenue;
          days[i].gross = (days[i].gross || 0) + x.st.gross;
          days[i].checks += x.st.checks;
        });
        prev += w.prev.revenue;
        const rev = w.days.reduce((a, x) => a + x.st.revenue, 0);
        rows.push(`${POINT_MARK} ${p.name}: ${rub(rev)}`);
      }
      return `🏢 Сеть «${bot.chainName}»\n${weekText(days, prev, tz)}\n\nПо точкам за 7 дней:\n${rows.join("\n")}`;
    },
    async top(bot) {
      const stats = [];
      for (const p of bot.points) {
        const d = await dayOf(p.id);
        stats.push(salesStats(await closedSince(p.id, d.start), d.ex));
      }
      const top = topItems(stats, 10);
      if (!top.length) return `🏢 Сеть «${bot.chainName}»: сегодня продаж ещё не было.`;
      return [`🏢 Сеть «${bot.chainName}» — топ продаж сегодня:`].concat(top.map(([n, v, q], i) => `${i + 1}. ${n} — ${q} шт · ${rub(v)}`)).join("\n");
    },
    stock: (bot) => perPoint(bot, "stock"),
    bookings: (bot) => perPoint(bot, "bookings"),
    voids: (bot) => perPoint(bot, "voids"),
    reviews: (bot) => perPoint(bot, "reviews"),
  };

  /** Данные закончившихся суток по каждой точке — для итогов сети. */
  async function chainDay(bot, lb) {
    const out = [];
    for (const p of bot.points) {
      const venue = await venueOf(p.id);
      if (venue.status === "deleted" || venue.status === "disabled") continue;
      const [sessions, audit, shift] = await Promise.all([closedSince(p.id, lb.start, lb.end), auditSince(p.id, lb.start, lb.end), openCashShift(p.id)]);
      const stale = shift ? staleCashText(shift.openedAt, venue.timezone) : null;
      out.push({ name: p.name, sessions, audit, excludeTobacco: await loyaltyExclude(p.id), notes: stale ? [stale] : [] });
    }
    return out;
  }

  /** Текст отчёта: по точке или по всей сети ("all"). */
  async function report(bot, key, view) {
    if (view === "all" && multi(bot)) return ALL[key](bot);
    const tid = view === "all" ? bot.tenantId : view;
    const text = await ONE[key](bot, tid);
    // У сети подписываем точку (в «Выручке» она уже есть — «🏠 …»).
    return multi(bot) && !text.startsWith("🏠") ? section(bot, tid, text) : text;
  }

  // ------------------------------------------------------------ карточки доставки

  async function refreshCard(bot, tid, s, force = false) {
    const staff = staffChatOf(bot.cfg, tid, bot.tenantId).chat;
    if (!staff || (bot.cfg.notify && bot.cfg.notify.delivery === false)) return;
    const cardRef = botsCol().doc(bot.tenantId).collection("cards").doc(s.id);
    const card = (await cardRef.get()).data();
    const venue = await venueOf(tid);
    let pending = [];
    if (needsConfirm(s) && !(s.orderItems || []).length) {
      const g = await tenantRef(tid).collection("guestOrders").where("sessionId", "==", s.id).get();
      pending = g.docs.map((d) => d.data()).filter((o) => o.status === "new").flatMap((o) => o.items || []);
    }
    const text = deliveryCardText(s, venue.timezone, pending, multi(bot) ? pointName(bot, tid) : "");
    const isDelivery = s.orderType === "delivery";
    const dset = isDelivery ? await deliverySettings(tid) : null;
    const markup = deliveryKeyboard(s, isDelivery ? addressUrl(tid, s.id) : null, isDelivery && dset.courierLink ? courierUrl(tid, s.id) : null);
    const sig = `${s.deliveryStatus || "new"}|${s.courierName || ""}|${s.courierSet ? 1 : 0}|${(s.orderItems || []).length}|${sessionBill(s)}|${pending.length}|${Number(s.guestPaidTotal) || 0}|${s.status}|${s.courierId || ""}|${s.courierStage || ""}|${s.delivery ? s.delivery.fee : ""}`;
    if (!card || card.chatId !== staff.id) {
      const where = inThread(staff, "orders");
      const m = await apiHtml(bot.token, "sendMessage", { chat_id: staff.id, text, reply_markup: markup, ...where }).catch((e) => {
        console.error(`telegram card (${tid}):`, e.message);
        return null;
      });
      if (m) await cardRef.set({ chatId: staff.id, messageId: m.message_id, sig, tenantId: tid, ...(where.message_thread_id ? { threadId: where.message_thread_id } : {}) });
      return;
    }
    if (!force && card.sig === sig) return;
    await apiHtml(bot.token, "editMessageText", { chat_id: card.chatId, message_id: card.messageId, text, reply_markup: markup })
      .catch(() => { /* «message is not modified» и т.п. — не важно */ });
    await cardRef.update({ sig });
  }

  /** Заказ вышел из работы: выдан, доставлен, отменён или закрыт на кассе. */
  async function closeCard(bot, sessionId, s = null) {
    const cardRef = botsCol().doc(bot.tenantId).collection("cards").doc(sessionId);
    const card = (await cardRef.get()).data();
    if (!card) return;
    const type = s && s.orderType === "delivery" ? "delivery" : "takeaway";
    const st = s ? flow.normalize(type, s.deliveryStatus) : "";
    const text = st === "cancelled"
      ? `❌ №${orderNo(sessionId, s && s.orderNo)} отменён${s.cancelReason ? `: ${String(s.cancelReason).slice(0, 120)}` : ""}`
      : st === "done"
        ? `✅ №${orderNo(sessionId, s && s.orderNo)} ${type === "delivery" ? "доставлен" : "выдан"}`
        : `✅ №${orderNo(sessionId, s && s.orderNo)} закрыт на кассе`;
    await api(bot.token, "editMessageReplyMarkup", { chat_id: card.chatId, message_id: card.messageId, reply_markup: { inline_keyboard: [] } }).catch(() => {});
    if (card.liveMessageId) {
      await api(bot.token, "stopMessageLiveLocation", { chat_id: card.chatId, message_id: card.liveMessageId }).catch(() => {});
    }
    await api(bot.token, "sendMessage", { chat_id: card.chatId, text, reply_to_message_id: card.messageId, ...(card.threadId ? { message_thread_id: card.threadId } : {}) }).catch(() => {});
    // Геолокация курьера больше не нужна: убираем её из заказа.
    if (card.tenantId) {
      await tenantRef(card.tenantId).collection("sessions").doc(sessionId).update({ courierPos: null }).catch(() => {});
    }
    await cardRef.delete();
  }

  // ------------------------------------------------------------ слушатели

  /** Слушатели одной точки: заказы с собой и доставки, журнал кассы, смены. */
  function attachPoint(bot, tid) {
    // Копия чеков и настроек точки на сервере — отчёты считаются из неё.
    const unsubs = [acquireStore(tid)];
    const t = tenantRef(tid);
    const mem = memoryOf(bot.tenantId, tid);
    const since = bot.startedAt.toMillis();
    const owners = () => ownerChats(bot.cfg);
    const on = (flag) => !bot.cfg.notify || bot.cfg.notify[flag] !== false;
    const label = () => (multi(bot) ? pointName(bot, tid) : "");

    // Заказы с собой и доставки в работе: открытые чеки и уже оплаченные,
    // но ещё не выданные (deliveryOpen). Новые — карточкой, изменения —
    // правкой, выдан/отменён/закрыт — итогом в ответ на карточку.
    const live = { active: new Map(), open: new Map() };
    const tracked = new Set();
    const reconcile = async (id) => {
      const s = live.active.get(id) || live.open.get(id);
      const type = s && s.orderType === "delivery" ? "delivery" : "takeaway";
      const inWork = !!s && !flow.isFinal(type, s.deliveryStatus) && (s.status === "active" || s.deliveryOpen === true);
      if (inWork) {
        tracked.add(id);
        return refreshCard(bot, tid, s);
      }
      if (!tracked.has(id) && s) return closeCard(bot, id, s);
      if (!tracked.has(id)) return;
      tracked.delete(id);
      const fresh = s || { id, ...((await t.collection("sessions").doc(id).get()).data() || {}) };
      return closeCard(bot, id, fresh);
    };
    const watch = (which, query) => unsubs.push(query.onSnapshot((snap) => {
      snap.docChanges().forEach((ch) => {
        if (ch.type === "removed") live[which].delete(ch.doc.id);
        else live[which].set(ch.doc.id, { id: ch.doc.id, ...ch.doc.data() });
        reconcile(ch.doc.id).catch((e) => console.error(`telegram card (${tid}):`, e.message));
      });
    }, (e) => { console.error(`telegram sessions (${tid}):`, e.message); bot.broken = Date.now(); }));
    const takeaway = t.collection("sessions").where("tableId", "==", TAKEAWAY_TABLE);
    watch("active", takeaway.where("status", "==", "active"));
    watch("open", takeaway.where("deliveryOpen", "==", true));

    // Новые позиции заказов — в темы группы «Кухня», «Бар», «Кальяны» (если
    // в группе есть темы): что добавили, за каким столом, с пожеланием.
    // Первый снимок сверяем с памятью: новое — только то, что добавили, пока
    // сервер перезапускался; памяти нет — просто запоминаем.
    const seenItems = new Map(); // sessionId → Map(строка → штук)
    let primed = false;
    unsubs.push(t.collection("sessions").where("status", "==", "active").onSnapshot((snap) => {
      const staff = staffChatOf(bot.cfg, tid, bot.tenantId).chat;
      const before = primed ? null : mem.items;
      const live = (primed || !!before) && on("stations") && ["kitchen", "bar", "hookah"].some((k) => threadOf(staff, k));
      for (const ch of snap.docChanges()) {
        if (ch.type === "removed") { seenItems.delete(ch.doc.id); mem.setItems(ch.doc.id, null); continue; }
        const s = ch.doc.data() || {};
        const prev = seenItems.get(ch.doc.id) || new Map(Object.entries((before && before[ch.doc.id]) || {}));
        const next = new Map();
        const added = { kitchen: [], bar: [], hookah: [] };
        for (const it of Array.isArray(s.orderItems) ? s.orderItems : []) {
          // Время в тайм-кафе и строка «Доставка» — не блюда для цеха.
          if (!it || !it.menuItemId || it.menuItemId === "timecafe" || pricing.isFeeLine(it)) continue;
          const mods = Array.isArray(it.mods) ? it.mods : [];
          const key = mods.length ? `${it.menuItemId}|${mods.join("|")}` : it.menuItemId;
          // Штуки, которые ждут кнопки «На кухню» (draft), цех ещё не видит.
          const qty = Math.max(0, (Number(it.qty) || 0) - (Number(it.draft) || 0));
          next.set(key, (next.get(key) || 0) + qty);
          const more = (next.get(key) || 0) - (prev.get(key) || 0);
          if (more <= 0 || !live) continue;
          const kind = ["kitchen", "bar", "hookah"].includes(it.kind) ? it.kind : it.noPromo ? "hookah" : "kitchen";
          // Текст простой: say() сам экранирует и делает первую строку жирной
          // (теги здесь пришли бы в чат как «<b>»).
          const name = `${it.name || "Позиция"}${mods.length ? ` (${mods.join(", ")})` : ""}`;
          added[kind].push(`• ${name} ×${more}${it.note ? ` — ${String(it.note).slice(0, 80)}` : ""}`);
        }
        seenItems.set(ch.doc.id, next);
        mem.setItems(ch.doc.id, Object.fromEntries(next));
        if (!live) continue;
        const place = s.tableId === TAKEAWAY_TABLE
          ? `${s.orderType === "delivery" ? "Доставка" : "С собой"} №${orderNo(ch.doc.id, s.orderNo)}`
          : `Стол «${String(s.tableName || "—").slice(0, 30)}»`;
        const head = `${label() ? `${label()} · ` : ""}${place}`;
        for (const [kind, lines] of Object.entries(added)) {
          if (!lines.length || !threadOf(staff, kind)) continue;
          say(bot, staff.id, `🆕 ${head}\n${lines.join("\n")}`, inThread(staff, kind));
        }
      }
      if (!primed) mem.prune("items", new Set(seenItems.keys()));
      primed = true;
    }, (e) => { console.error(`telegram stations (${tid}):`, e.message); bot.broken = Date.now(); }));

    // Брони — в тему «Брони» группы (без имени и телефона гостя): новая,
    // подтверждена, изменена, пришли, отменена; за 30 минут — «скоро бронь»,
    // через 15 минут после начала без посадки — «гости опаздывают».
    // Первый снимок сверяем с памятью: отменили или перенесли, пока сервер
    // перезапускался, — сообщаем; остальное старое не повторяем.
    const books = new Map(); // id → { r, status, start, table, reminded, late }
    let booksPrimed = false;
    const bookingsOn = () => {
      const staff = staffChatOf(bot.cfg, tid, bot.tenantId).chat;
      return staff && threadOf(staff, "bookings") && on("bookings") ? staff : null;
    };
    const sendBooking = async (r, ev, id) => {
      const staff = bookingsOn();
      if (!staff) return;
      const venue = await venueOf(tid).catch(() => ({}));
      let kb = null;
      try { kb = id ? bookingKeyboard(r, id, bookingUrl(tid, id)) : null; } catch (_) { kb = null; }
      const extra = { ...inThread(staff, "bookings"), ...(kb && kb.inline_keyboard.length ? { reply_markup: kb } : {}) };
      await say(bot, staff.id, bookingText(r, venue.timezone, ev, label()), extra).catch(() => {});
    };
    // Курсор новых броней: бронь, пришедшая, пока сервер перезапускался, тоже придёт.
    const msOf = (v) => { const d = toDate(v); return d ? d.getTime() : 0; };
    let bookCursor = Number(((bot.cfg.bookCursors || {})[tid])) || bot.startedAt.toMillis();
    const moveBookCursor = (ms) => {
      if (!(ms > bookCursor)) return;
      bookCursor = ms;
      botsCol().doc(bot.tenantId).update({ [`bookCursors.${tid}`]: ms }).catch(() => {});
    };
    const keepBook = (b) => mem.setBook(b.id, { s: b.status, t: b.start, b: b.table, ...(b.reminded ? { r: 1 } : {}), ...(b.late ? { l: 1 } : {}) });
    unsubs.push(t.collection("reservations").where("startTime", ">=", new Date(Date.now() - 12 * 3600 * 1000)).onSnapshot((snap) => {
      const now = Date.now();
      for (const ch of snap.docChanges()) {
        if (ch.type === "removed") { books.delete(ch.doc.id); mem.setBook(ch.doc.id, null); continue; }
        const r = ch.doc.data() || {};
        const was = booksPrimed ? null : mem.books()[ch.doc.id];
        const prev = books.get(ch.doc.id) || (was ? { status: was.s, start: was.t, table: was.b, reminded: !!was.r, late: !!was.l } : undefined);
        const start = toDate(r.startTime);
        const startMs = start ? start.getTime() : 0;
        const cur = {
          id: ch.doc.id, r, status: r.status || "new", start: startMs, table: r.tableId || "",
          reminded: prev && prev.start === startMs ? prev.reminded : !booksPrimed && startMs - now < 30 * 60000,
          late: prev && prev.start === startMs ? prev.late : !booksPrimed && now - startMs > 15 * 60000,
        };
        books.set(ch.doc.id, cur);
        keepBook(cur);
        const created = msOf(r.createdAt);
        if (!booksPrimed && !prev) {
          // Новая бронь, созданная, пока бот не слушал (перезапуск), — тоже сообщаем.
          if (cur.status === "new" && created > bookCursor && startMs > now) { sendBooking(r, "new", ch.doc.id); moveBookCursor(created); }
          continue;
        }
        let ev = null;
        if (!prev) { ev = "new"; moveBookCursor(created || now); }
        else if (prev.status !== cur.status) ev = cur.status;
        else if (prev.start !== cur.start || prev.table !== cur.table) ev = "moved";
        if (ev && BOOKING_EVENT[ev]) sendBooking(r, ev, ch.doc.id);
      }
      if (!booksPrimed) mem.prune("books", new Set(books.keys()));
      booksPrimed = true;
    }, (e) => { console.error(`telegram bookings (${tid}):`, e.message); }));
    const bookTimer = setInterval(() => {
      mem.touch(); // бот жив: память о блюдах свежая, даже если в зале тихо
      if (!booksPrimed || !bookingsOn()) return;
      const now = Date.now();
      for (const b of books.values()) {
        if (b.status !== "new" && b.status !== "confirmed") continue;
        if (!b.reminded && b.start > now && b.start - now <= 30 * 60000) {
          b.reminded = true;
          keepBook(b);
          sendBooking(b.r, "soon", b.id);
        }
        if (!b.late && now - b.start >= 15 * 60000 && now - b.start < 3 * 3600 * 1000) {
          b.late = true;
          keepBook(b);
          sendBooking(b.r, "late", b.id);
        }
      }
    }, 60 * 1000);
    if (bookTimer.unref) bookTimer.unref();
    unsubs.push(() => clearInterval(bookTimer));

    // Журнал кассы: сигналы владельцу — с курсора, без повторов после рестарта.
    const cursor = (bot.cfg.auditCursors || {})[tid] || (tid === bot.tenantId ? bot.cfg.auditCursor : null) || bot.startedAt;
    unsubs.push(t.collection("auditLog").where("createdAt", ">", cursor).orderBy("createdAt")
      .onSnapshot(async (snap) => {
        const venue = await venueOf(tid).catch(() => ({}));
        let last = null;
        for (const ch of snap.docChanges()) {
          if (ch.type !== "added") continue;
          const a = ch.doc.data();
          last = a.createdAt || last;
          // Сначала — нужен ли сигнал вообще, потом должности (запросы к базе).
          let text = on("alerts") ? alertText(venue.name || "Заведение", { ...a, whoRole: "", approvedRole: "" }) : null;
          if (!text) continue;
          const d = a.details || {};
          text = alertText(venue.name || "Заведение", {
            ...a,
            whoRole: await roleOfWho(tid, a.employeeName),
            approvedRole: d.approvedBy ? await roleOfWho(tid, d.approvedBy) : "",
          });
          const extra = auditButtons(tid, ch.doc.id, { who: !!(a.employeeName || d.approvedBy), moment: await hasCameras(tid) });
          for (const c of owners()) await say(bot, c.id, text, extra);
        }
        if (last) {
          const patch = tid === bot.tenantId ? { auditCursor: last, [`auditCursors.${tid}`]: last } : { [`auditCursors.${tid}`]: last };
          botsCol().doc(bot.tenantId).update(patch).catch(() => {});
        }
      }, (e) => { console.error(`telegram audit (${tid}):`, e.message); bot.broken = Date.now(); }));

    // Низкая оценка гостя (1–3) — владельцу сразу, пока гость, может быть,
    // ещё в зале. Только новые отзывы, по одному разу.
    const reviewMem = mem.stream("reviews", since);
    unsubs.push(t.collection("reviews").where("createdAt", ">=", admin.firestore.Timestamp.fromMillis(since - 24 * 3600 * 1000))
      .onSnapshot(async (snap) => {
        const isLow = (r) => Number(r.rating) >= 1 && Number(r.rating) <= reviewsLib.LOW;
        for (const { doc, key } of reviewMem.take(snap.docChanges(), (d) => (isLow(d.data() || {}) ? [d.id] : []))) {
          if (on("alerts")) {
            const r = doc.data() || {};
            const ses = r.sessionId ? (await t.collection("sessions").doc(String(r.sessionId)).get().catch(() => null)) : null;
            const venue = await venueOf(tid).catch(() => ({}));
            const text = reviewsLib.lowReviewAlert(reviewsLib.reviewOut(doc.id, r, ses && ses.exists ? ses.data() : null),
              { venue: venue.name || "Заведение", label: label() });
            if (text) for (const c of owners()) await say(bot, c.id, text);
          }
          reviewMem.done(key);
        }
      }, (e) => { console.error(`telegram reviews (${tid}):`, e.message); bot.broken = Date.now(); }));

    // Смена кассы закрыта с расхождением наличных — владельцу сразу. Следит
    // сервер, а не касса: изменённый или старый клиент сигнал не «забудет».
    // Смену закрыли без интернета — касса пришлёт её и через несколько дней.
    const shiftsSince = admin.firestore.Timestamp.fromMillis(Date.now() - 15 * 24 * 3600 * 1000);
    const cashMem = mem.stream("cash", since);
    unsubs.push(t.collection("shifts").where("closedAt", ">=", shiftsSince)
      .onSnapshot(async (snap) => {
        for (const { doc, key } of cashMem.take(snap.docChanges(), (d) => (cashCloseAlert(d.data(), { venue: "" }) ? [d.id] : []))) {
          if (on("alerts")) {
            const venue = await venueOf(tid).catch(() => ({}));
            const text = cashCloseAlert(doc.data(), { venue: venue.name || "Заведение", label: label(), tz: venue.timezone });
            for (const c of owners()) await say(bot, c.id, text);
          }
          cashMem.done(key);
        }
      }, (e) => { console.error(`telegram cash close (${tid}):`, e.message); bot.broken = Date.now(); }));

    // Итоги смены — сразу, как только смену кассы закрыли Z-отчётом: выручка,
    // чеки, оплаты, топ и предупреждения именно за эту смену. Утренние итоги
    // за эти рабочие сутки тогда не дублируются (lastSummaryDay); смену
    // забыли закрыть — итоги придут утром, как раньше. Смены, о которых уже
    // сообщили, не повторяем.
    const summaryMem = mem.stream("summary", since);
    unsubs.push(t.collection("shifts").where("closedAt", ">=", shiftsSince)
      .onSnapshot(async (snap) => {
        for (const { doc, key: memKey } of summaryMem.take(snap.docChanges(), (d) => (shiftSummaryLabel(d.data(), "") ? [d.id] : []))) {
          try {
            if (!on("summary")) { summaryMem.done(memKey); continue; }
            const venue = await venueOf(tid).catch(() => ({}));
            const sh = shiftSummaryLabel(doc.data(), venue.timezone);
            const start = new Date(sh.opened);
            const end = new Date(sh.closed + 1000);
            const [sessions, audit] = await Promise.all([closedSince(tid, start, end), auditSince(tid, start, end)]);
            const name = venue.name || "Заведение";
            const text = buildShiftSummary({ venueName: label() && label() !== name ? `${name} · ${label()}` : name, label: sh.label, sessions, audit,
              excludeTobacco: await loyaltyExclude(tid), shift: doc.data() });
            if (!multi(bot)) {
              const key = laterDay(bot.cfg.lastSummaryDay, businessDayKeyOf(new Date(sh.closed), venue.timezone));
              bot.cfg.lastSummaryDay = key;
              await botsCol().doc(bot.tenantId).update({ lastSummaryDay: key }).catch(() => {});
            }
            for (const c of owners()) await say(bot, c.id, text, { reply_markup: keyboardFor(bot, c.id) });
            const staff = staffChatOf(bot.cfg, tid, bot.tenantId).chat;
            if (threadOf(staff, "cash") && on("groupCash")) await say(bot, staff.id, text, inThread(staff, "cash"));
            summaryMem.done(memKey);
          } catch (e) {
            console.error(`telegram shift summary (${tid}):`, e.message || e);
          }
        }
      }, (e) => { console.error(`telegram shift summary (${tid}):`, e.message); bot.broken = Date.now(); }));

    // Сторож 24-часовой смены ККТ: открытая смена кассы — за час до суток
    // предупреждение владельцу, после суток — тревога. По одному разу на смену.
    let openShifts = [];
    const longMem = mem.stream("long", since);
    const checkLong = async () => {
      if (!on("alerts") || !openShifts.length) return;
      const venue = await venueOf(tid).catch(() => ({}));
      for (const sh of openShifts) {
        const a = longShiftAlert(sh, { venue: venue.name || "Заведение", label: label(), tz: venue.timezone });
        if (!a || longMem.has(`${sh.id}:${a.level}`)) continue;
        longMem.done(`${sh.id}:${a.level}`);
        for (const c of owners()) await say(bot, c.id, a.text);
      }
    };
    unsubs.push(t.collection("shifts").where("status", "==", "open")
      .onSnapshot((snap) => {
        openShifts = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
        checkLong().catch(() => {});
      }, (e) => { console.error(`telegram long shift (${tid}):`, e.message); bot.broken = Date.now(); }));
    const longTimer = setInterval(() => { checkLong().catch(() => {}); }, 10 * 60 * 1000);
    if (longTimer.unref) longTimer.unref();
    unsubs.push(() => clearInterval(longTimer));

    // Смены сотрудников: начало и конец — владельцу, с ролью и временем.
    const dayAgo = admin.firestore.Timestamp.fromMillis(Date.now() - 3 * 24 * 3600 * 1000);
    const staffMem = mem.stream("staff", since);
    const staffKeys = (d) => {
      const s = d.data() || {};
      if (s.status === "open") return toDate(s.startedAt) ? [`${d.id}:start`] : [];
      return toDate(s.endedAt) ? [`${d.id}:end`] : [];
    };
    unsubs.push(t.collection("staffShifts").where("startedAt", ">=", dayAgo)
      .onSnapshot(async (snap) => {
        for (const { doc, key } of staffMem.take(snap.docChanges(), staffKeys)) {
          if (!on("shifts")) { staffMem.done(key); continue; }
          const venue = await venueOf(tid).catch(() => ({}));
          const s = doc.data();
          const started = toDate(s.startedAt);
          const ended = toDate(s.endedAt);
          const what = key.endsWith(":start") ? "start" : "end";
          const role = await roleOfWho(tid, s.employeeName, s.employeeId) || "сотрудник";
          const at = hhmm(what === "start" ? started : ended, venue.timezone);
          const icon = what === "start" ? "🟢" : "🔴";
          const verb = what === "start" ? "Начал смену" : "Закончил смену";
          // Имени нет — кто именно, по кнопке на сервере в РФ.
          const text = label() ? `${icon} ${label()} — ${verb.toLowerCase()}: ${role} в ${at}` : `${icon} ${verb}: ${role} в ${at}`;
          for (const c of owners()) await say(bot, c.id, text, whoButton(tid, "sh", doc.id));
          staffMem.done(key);
        }
      }, (e) => { console.error(`telegram shifts (${tid}):`, e.message); bot.broken = Date.now(); }));
    return unsubs;
  }

  /** Подтянуть точки сети и слушать новые; ушедшие — отключить. */
  async function syncPoints(bot) {
    const info = await loadPoints(bot.tenantId);
    if (bots.get(bot.tenantId) !== bot) return; // бота уже переподключили
    bot.chainId = info.chainId;
    bot.chainName = info.chainName;
    bot.points = info.points;
    bot.pointsAt = Date.now();
    const want = new Set(info.points.map((p) => p.id));
    for (const [tid, unsubs] of bot.pointUnsubs) {
      if (want.has(tid)) continue;
      unsubs.forEach((u) => { try { u(); } catch (_) { /* уже отписан */ } });
      bot.pointUnsubs.delete(tid);
    }
    for (const p of info.points) if (!bot.pointUnsubs.has(p.id)) bot.pointUnsubs.set(p.id, attachPoint(bot, p.id));
    // По chainId кабинет любой точки сети находит этого бота.
    if ((bot.cfg.chainId || null) !== (info.chainId || null)) {
      botsCol().doc(bot.tenantId).update({ chainId: info.chainId || null }).catch(() => {});
    }
  }

  function attach(tenantId, cfg) {
    detach(tenantId);
    let token;
    try {
      token = decrypt(secretKey(), cfg.tokenEnc);
    } catch (e) {
      console.error(`telegram: не расшифровать токен ${tenantId} — подключите бота заново`);
      return;
    }
    const bot = {
      tenantId, token, cfg, revoked: !!cfg.tokenRevokedAt, startedAt: admin.firestore.Timestamp.now(),
      chainId: "", chainName: "", points: [{ id: tenantId, name: "Заведение" }], pointsAt: 0, pointUnsubs: new Map(),
    };
    bots.set(tenantId, bot);
    // Адрес вебхука сменился (включили или убрали ретранслятор) — переставляем
    // его у Telegram сами, владельцу подключать бота заново не нужно.
    if (cfg.hookSecret && cfg.hookUrl !== hookUrl(tenantId)) {
      api(token, "setWebhook", { url: hookUrl(tenantId), secret_token: cfg.hookSecret, allowed_updates: ["message", "callback_query"] })
        .then(() => botsCol().doc(tenantId).update({ hookUrl: hookUrl(tenantId) }))
        .catch((e) => console.error(`telegram webhook (${tenantId}):`, e.message));
    }
    bot.ready = syncPoints(bot)
      .catch((e) => console.error(`telegram points (${tenantId}):`, e.message))
      .then(() => {
        const commands = [
          { command: "menu", description: "Главное меню — отчёты кнопками" },
          ...(multi(bot) ? [{ command: "point", description: "Выбрать точку сети" }] : []),
          { command: "id", description: `Мой ${IDN}` },
          { command: "help", description: "Что умеет бот" },
          { command: "stop", description: "Отключить уведомления" },
        ];
        return api(token, "setMyCommands", { commands }).catch(() => {});
      });
  }

  function detach(tenantId) {
    const bot = bots.get(tenantId);
    if (!bot) return;
    for (const unsubs of bot.pointUnsubs.values()) unsubs.forEach((u) => { try { u(); } catch (_) { /* уже отписан */ } });
    bots.delete(tenantId);
  }

  /** Самовосстановление: слежение за базой оборвалось — переподключаем бота;
   *  вебхук у Telegram сбился или пропал — ставим заново (раз в 15 минут). */
  async function heal(bot) {
    if (bot.broken && Date.now() - bot.broken > 60 * 1000) {
      console.log(`telegram (${bot.tenantId}): слежение за базой оборвалось — переподключаю бота`);
      attach(bot.tenantId, bot.cfg);
      return false;
    }
    // Группы, подключённые до тем, получают разделы сами (раз в 6 часов проверка).
    if (bot.cfg.staffChat && bot.cfg.staffChat.id) await ensureGroupTopics(bot, bot.cfg.staffChat, "staffChat").catch(() => {});
    for (const [point, chat] of Object.entries(bot.cfg.staffChats || {})) {
      if (chat && chat.id) await ensureGroupTopics(bot, chat, `staffChats.${point}`).catch(() => {});
    }
    if (!bot.cfg.hookSecret || Date.now() - (bot.hookCheckAt || 0) < HOOK_CHECK_MS) return true;
    bot.hookCheckAt = Date.now();
    const info = await api(bot.token, "getWebhookInfo", MAX ? { want: hookUrl(bot.tenantId) } : {}).catch(() => null);
    if (!info) return true; // Telegram недоступен — проверим в следующий раз
    const want = hookUrl(bot.tenantId);
    const allowed = Array.isArray(info.allowed_updates) ? info.allowed_updates : [];
    if (info.url !== want || !["message", "callback_query"].every((u) => !allowed.length || allowed.includes(u))) {
      console.log(`telegram (${bot.tenantId}): вебхук сбился — ставлю заново`);
      await api(bot.token, "setWebhook", { url: want, secret_token: bot.cfg.hookSecret, allowed_updates: ["message", "callback_query"] })
        .catch((e) => console.error(`telegram webhook (${bot.tenantId}):`, e.message));
    }
    return true;
  }

  /** Утренние итоги — раз в рабочие сутки после SUMMARY_HOUR; заодно — новые точки сети. */
  async function tick() {
    await reconcileStores();
    for (const bot of [...bots.values()]) {
      try {
        await bot.ready;
        if (!(await heal(bot))) continue;
        if (Date.now() - bot.pointsAt > POINTS_RESYNC_MS) await syncPoints(bot);
        if (bot.cfg.notify && bot.cfg.notify.summary === false) continue;
        const owners = ownerChats(bot.cfg);
        if (!owners.length) continue;
        const venue = await venueOf(bot.tenantId);
        if (venue.status === "deleted" || venue.status === "disabled") continue;
        const now = new Date();
        const lb = lastBusinessDay(now, venue.timezone);
        if (localParts(now, venue.timezone).h < SUMMARY_HOUR || summaryDone(bot.cfg.lastSummaryDay, lb.key)) continue;
        let text;
        if (multi(bot)) {
          text = buildChainSummary({ chainName: bot.chainName, label: lb.label, points: await chainDay(bot, lb) });
        } else {
          const [sessions, audit, shift] = await Promise.all([
            closedSince(bot.tenantId, lb.start, lb.end), auditSince(bot.tenantId, lb.start, lb.end), openCashShift(bot.tenantId),
          ]);
          const stale = shift ? staleCashText(shift.openedAt, venue.timezone, now) : null;
          text = buildSummary({ venueName: venue.name || "Заведение", label: lb.label, sessions, audit,
            excludeTobacco: await loyaltyExclude(bot.tenantId), notes: stale ? [stale] : [] });
        }
        await botsCol().doc(bot.tenantId).update({ lastSummaryDay: lb.key });
        bot.cfg.lastSummaryDay = lb.key;
        for (const c of owners) await say(bot, c.id, text, { reply_markup: keyboardFor(bot, c.id) });
        // Группа с темами — итоги и в «Касса и отчёты».
        const staff = staffChatOf(bot.cfg, bot.tenantId, bot.tenantId).chat;
        if (threadOf(staff, "cash") && (!bot.cfg.notify || bot.cfg.notify.groupCash !== false)) await say(bot, staff.id, text, inThread(staff, "cash"));
      } catch (e) {
        console.error(`telegram summary (${bot.tenantId}):`, e.message || e);
      }
    }
  }

  const groupsKey = (cfg) => JSON.stringify([(cfg.staffChat || {}).id || null, Object.entries(cfg.staffChats || {}).map(([k, v]) => [k, (v || {}).id]).sort()]);

  function start() {
    watchBots();
    setInterval(() => tick().catch((e) => console.error("telegram tick:", e.message)), 2 * 60 * 1000);
  }

  /** Сервер останавливается: что увидели — в память, остальное сообщим после запуска. */
  function stop() {
    if (typeof db().notifyNow === "function") db().notifyNow();
    for (const id of [...bots.keys()]) detach(id);
    for (const m of memories.values()) m.close();
  }

  function watchBots() {
    // Настройки всех ботов — живьём: подключили, сменили токен, отключили.
    botsCol().onSnapshot((snap) => {
      snap.docChanges().forEach((ch) => {
        const id = ch.doc.id;
        if (ch.type === "removed") return detach(id);
        const cfg = ch.doc.data();
        const cur = bots.get(id);
        // Тот же бот и те же группы — только обновляем чаты, флаги, курсоры.
        // Новая группа — переподключаемся: заказы в работе придут в неё.
        if (cur && cur.cfg.tokenEnc === cfg.tokenEnc && groupsKey(cur.cfg) === groupsKey(cfg)) cur.cfg = cfg;
        else attach(id, cfg);
      });
    }, (e) => {
      // Слежение оборвалось — через минуту подписываемся снова.
      console.error("telegram bots:", e.message);
      setTimeout(watchBots, 60 * 1000);
    });
  }

  return {
    handleSetup, handleStatus, handleLinkCode, handleAccess, handleNotify, handleUnlink, forgetVenue, handleJoinChain, handleAddress, handleBooking, handleWho, handleMoment, handleHook,
    handleCourierPage, handleCourierPing, start, stop,
    deliveryEvent, ownerAlert, courierMoved, setCourierApi: (api_) => { courierApi = api_; },
    // Кабинет сохранил настройки доставки — бот берёт их сразу, а не через минуту.
    forgetDeliverySettings: (ids) => { for (const id of ids || []) dsetCache.delete(id); },
  };
}

module.exports = { CAMERA_APPS,
  createTelegram, buildSummary, buildShiftSummary, buildChainSummary, alertText, cashCloseAlert, shiftSummaryLabel, businessDayKeyOf, summaryDone, laterDay, longShiftAlert, lastBusinessDay, businessDayStart, localParts, encrypt, decrypt,
  deliveryCardText, bookingText, bookingKeyboard, bookingSig, deliveryKeyboard, salesStats, addressSig, courierSig, whoSig, roleLabel, allowedList, parseAllowed, staleCashText, menuKeyboard, homeKeyboard, reportKeyboard,
  secretKey, fmtTg, stripHtml,
};
