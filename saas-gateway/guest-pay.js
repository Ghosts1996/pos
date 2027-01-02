"use strict";
const { requisitesProblem } = require("./requisites");
/**
 * Онлайн-оплата гостем — счёт за столом и заказ доставки/с собой — через
 * банк заведения:
 *  • Т-Банк — СБП (QR) или страница банка (карта, СБП, T-Pay);
 *  • Сбербанк, Альфа-Банк, ВТБ, МТС Банк — интернет-эквайринг на платёжном
 *    шлюзе RBS (страница банка: карта и СБП, если её включил банк);
 *  • другой банк на шлюзе RBS — по адресу API, который выдал банк;
 *  • Райффайзенбанк — СБП (динамический QR);
 *  • Робокасса — СБП и карты.
 * Тот же банк показывает QR на экране кассы (handleKassa*): гость у стойки
 * платит телефоном, без терминала.
 *
 * Гость нажимает «Оплатить» → шлюз сам считает сумму по счёту (цифре с
 * телефона не доверяем), заводит платёж в банке и отдаёт ссылку → гость
 * платит в своём банке → шлюз узнаёт об оплате (уведомление банка, опрос
 * гостя или фоновая проверка раз в минуту) → отмечает оплату в счёте и
 * зовёт персонал: «Оплачено онлайн». Касса подставляет сумму в оплату и
 * пробивает чек с контактом гостя.
 *
 * Реквизиты банка живут в settings/integrations заведения (читает только
 * персонал) и на телефон гостя не попадают; гостю виден только признак
 * meta/venueProfile.onlinePay — какой банк подключён.
 *
 * Сертификаты API Т-Банка, Сбера и Альфы выпущены Минцифры (Russian
 * Trusted Root CA), которого нет в стандартном наборе Node. Ему доверяем
 * только в запросах к банкам (certs/russian_trusted_root_ca.pem), а не во
 * всём процессе.
 */
const crypto = require("crypto");
const dns = require("dns");
const https = require("https");
const { privateIp } = require("./net-guard");
const { RU_CA } = require("./ru-http");

const TBANK_URL = "https://securepay.tinkoff.ru/v2";
const ROBOKASSA_PAY_URL = "https://auth.robokassa.ru/Merchant/Index.aspx";
const ROBOKASSA_STATE_URL = "https://auth.robokassa.ru/Merchant/WebService/Service.asmx/OpStateExt";
// Второй адрес — новый шлюз того же банка: логин магазина живёт на одном из
// двух, какой достался заведению — узнаём сами (rbs()).
const RBS_ALT = {
  sber: { prod: "https://ecommerce.sberbank.ru/ecomm/gw/partner/api/v1", test: "https://ecomtest.sberbank.ru/ecomm/gw/partner/api/v1" },
  alfa: { prod: "https://pay.alfabank.ru/payment/rest" },
};
const RBS_URLS = {
  sber: { prod: "https://securepayments.sberbank.ru/payment/rest", test: "https://3dsec.sberbank.ru/payment/rest" },
  alfa: { prod: "https://payment.alfabank.ru/payment/rest", test: "https://alfa.rbsuat.com/payment/rest" },
  vtb: { prod: "https://platezh.vtb24.ru/payment/rest", test: "https://vtb.rbsuat.com/payment/rest" },
  mts: { prod: "https://oplata.mtsbank.ru/payment/rest", test: "https://mts.rbsuat.com/payment/rest" },
};
const RAIF_URLS = { prod: "https://pay.raif.ru/api", test: "https://pay-test.raif.ru/api" };
const ROBOKASSA_HASHES = ["md5", "sha1", "sha256", "sha384", "sha512"];

/** Банки, через которые гость платит онлайн. id хранится в настройках. */
const PROVIDERS = {
  tinkoff: "Т-Банк",
  tinkoff_form: "Т-Банк",
  sber: "Сбербанк",
  alfa: "Альфа-Банк",
  vtb: "ВТБ",
  mts: "МТС Банк",
  raiffeisen: "Райффайзенбанк",
  rbs_custom: "Банк",
  robokassa: "Робокасса",
};

/** Банки на платёжном шлюзе RBS: register.do / getOrderStatusExtended.do. */
const RBS = new Set(["sber", "alfa", "vtb", "mts", "rbs_custom"]);
/** Где гость платит именно по СБП (QR / ссылка НСПК), а не на странице банка. */
const SBP_ONLY = new Set(["tinkoff", "raiffeisen"]);
/** У кого есть тестовый контур, включаемый флажком «Тестовый режим». */
const HAS_TEST = new Set(["robokassa", "sber", "alfa", "vtb", "mts", "raiffeisen"]);

const TOBACCO = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар/i;
const LINK_TTL_MS = 15 * 60 * 1000;
/** Оплата части счёта по QR: столько сумма занята за одним телефоном. */
const SHARE_TTL_MS = 10 * 60 * 1000;
// Платёж без ответа банка дольше этого — считаем брошенным.
const PENDING_TTL_MS = 40 * 60 * 1000;

const round2 = (v) => Math.round(v * 100) / 100;

class BankUnreachable extends Error {}

/**
 * Адрес API «другого банка на шлюзе RBS» — его вписывает владелец, поэтому
 * сервер ходит туда только по https, по доменному имени (не IP) и в путь
 * …/payment/rest. Чужие адреса вроде http://localhost:5432 отсекаются здесь,
 * а домен, который указывает во внутреннюю сеть, — при соединении
 * (publicLookup). null — адрес не годится.
 */
function rbsCustomUrl(raw) {
  let u;
  try {
    u = new URL(String(raw || "").trim());
  } catch (_) {
    return null;
  }
  if (u.protocol !== "https:" || u.username || u.password || (u.port && u.port !== "443") || u.search || u.hash) return null;
  const host = u.hostname.toLowerCase();
  if (!/^([a-z0-9-]+\.)+([a-z]{2,}|xn--[a-z0-9-]+)$/.test(host)) return null;
  if (/(^|\.)(localhost|local|internal|intranet|lan|home|corp|localdomain)$/.test(host)) return null;
  const p = u.pathname.replace(/\/+$/, "");
  if (!/^(\/[A-Za-z0-9._~-]+)*\/payment\/rest$/.test(p)) return null;
  return `https://${host}${p}`;
}

/** DNS для адресов, которые вписал владелец: внутренние IP — отказ. */
function publicLookup(hostname, options, cb) {
  dns.lookup(hostname, options, (err, address, family) => {
    if (err) return cb(err);
    const list = Array.isArray(address) ? address : [{ address }];
    if (list.some((a) => privateIp(a.address))) return cb(new Error(`${hostname}: адрес во внутренней сети`));
    cb(null, address, family);
  });
}

const MAX_BANK_REPLY = 1024 * 1024;

/** HTTPS-запрос к банку с корнем Минцифры. → { status, text }. */
function bankHttp(url, { method = "GET", headers = {}, body = null, timeoutMs = 15000, publicOnly = false } = {}) {
  return new Promise((resolve, reject) => {
    const u = new URL(url);
    const payload = body == null ? null : Buffer.from(body, "utf8");
    const req = https.request({
      hostname: u.hostname,
      port: u.port || 443,
      path: u.pathname + u.search,
      method,
      headers: { ...headers, ...(payload ? { "Content-Length": payload.length } : {}) },
      ca: RU_CA,
      timeout: timeoutMs,
      ...(publicOnly ? { lookup: publicLookup } : {}),
    }, (res) => {
      const chunks = [];
      let size = 0;
      res.on("data", (c) => {
        size += c.length;
        if (size > MAX_BANK_REPLY) return req.destroy(new Error("слишком длинный ответ"));
        chunks.push(c);
      });
      res.on("error", (e) => reject(new BankUnreachable(e.message || String(e))));
      res.on("end", () => resolve({ status: res.statusCode || 0, text: Buffer.concat(chunks).toString("utf8") }));
    });
    const late = () => req.destroy(new Error("timeout"));
    const hard = setTimeout(late, timeoutMs + 5000); // «капающий» ответ — не вечно
    req.on("close", () => clearTimeout(hard));
    req.on("timeout", late);
    req.on("error", (e) => reject(new BankUnreachable(e.message || String(e))));
    if (payload) req.write(payload);
    req.end();
  });
}

/** Токен Т-Банка: значения простых полей + Password, по алфавиту ключей, SHA-256. */
function tbankToken(params, password) {
  const all = { ...params, Password: password };
  delete all.Token;
  const keys = Object.keys(all)
    .filter((k) => all[k] !== null && all[k] !== undefined && typeof all[k] !== "object")
    .sort();
  return crypto.createHash("sha256").update(keys.map((k) => String(all[k])).join(""), "utf8").digest("hex");
}

function tokenValid(body, password) {
  const given = String(body.Token || "");
  const expected = tbankToken(body, password);
  return given.length === expected.length && crypto.timingSafeEqual(Buffer.from(given), Buffer.from(expected));
}

/** Подпись Робокассы: выбранный в магазине алгоритм (по умолчанию MD5). */
function robokassaSig(algo, parts) {
  return crypto.createHash(algo).update(parts.join(":"), "utf8").digest("hex");
}

/** Счёт так же, как его считает касса: позиции минус скидка на то, что можно
 *  удешевлять. Строки и скидка — в целых копейках (billAfterDiscount в
 *  lib/utils/parse.dart): одно правило у кассы, кабинета, бота и гостя. */
/** Скидка не действует никогда: обслуживание, доставка, недобор депозита стола (PromoPolicy.never на кассе). */
const NO_PROMO = new Set(["zalpos_service", "zalpos_delivery", "zalpos_table_deposit"]);

function sessionBill(session, excludeTobacco = true) {
  const items = Array.isArray(session.orderItems) ? session.orderItems : [];
  let total = 0;
  let promoBase = 0;
  for (const i of items) {
    const sum = round2((Number(i.price) || 0) * (Number(i.qty) || 0));
    total += sum;
    const restricted = NO_PROMO.has(i.menuItemId) || (excludeTobacco && (i.noPromo === true || TOBACCO.test(String(i.name || ""))));
    if (!restricted) promoBase += sum;
  }
  // Старая карта «150 %» не уводит счёт в минус — рамки как в кассе (clampPercent).
  const discount = Math.min(100, Math.max(0, Number(session.discountPercent) || 0));
  return (Math.round(total * 100) - Math.round((Math.round(promoBase * 100) * discount) / 100)) / 100;
}

/** Сколько гостю платить сейчас: счёт + чаевые «к счёту» − уже оплаченное онлайн. */
function amountDue({ bill, tips, paid }) {
  return Math.max(0, round2(bill + tips - paid));
}

/**
 * Что по счёту уже внесено: онлайн-оплаты и бонусы, которые касса списала в
 * счёт этого чека (bonusHold), — иначе гость заплатил бы за них второй раз.
 */
function alreadyPaid(session) {
  const n = (v) => (Number.isFinite(Number(v)) && Number(v) > 0 ? Number(v) : 0);
  return round2(n(session && session.guestPaidTotal) + n(session && session.bonusHold && session.bonusHold.amount));
}

/**
 * Реквизиты продавца в профиле заведения (meta/venueProfile): без них заказ
 * и оплата из приложения недоступны — гость должен видеть, у кого покупает
 * (ст. 9 и 26.1 закона «О защите прав потребителей»). Как sellerReady в
 * lib/models/venue_models.dart.
 */
function sellerReady(v) {
  v = v || {};
  // Не просто длина: контрольные цифры и тип (организация/ИП) — см. requisites.js.
  return String(v.sellerName || "").trim().length >= 3 &&
    /^(\d{10}|\d{12})$/.test(String(v.sellerInn || "")) &&
    /^(\d{13}|\d{15})$/.test(String(v.sellerOgrn || "")) &&
    requisitesProblem(v.sellerInn, v.sellerOgrn) === null &&
    String(v.sellerAddress || "").trim().length >= 5;
}

/**
 * Отпечаток реквизитов банка: им шлюз помечает реквизиты, которые банк
 * подтвердил при «Сохранить и проверить подключение». Поменяли реквизиты —
 * отпечаток другой, и до новой проверки гость оплатить не сможет.
 */
function credsPrint(c) {
  if (!c) return "";
  const parts = [c.provider, c.login, c.password, c.password2, c.test ? 1 : 0, c.hash];
  // Адрес API — только у «другого банка»: у остальных отпечаток прежний,
  // и уже проверенные подключения не слетают.
  if (c.url) parts.push(c.url);
  return crypto.createHash("sha256").update(parts.join("\u0001")).digest("hex");
}

/**
 * Реквизиты онлайн-оплаты из settings/integrations. Раньше Т-Банк QR СБП
 * выбирался как «терминал» — такие настройки работают и дальше.
 */
function onlinePaySettings(s) {
  s = s || {};
  let provider = String(s.onlinePayProvider || "").trim();
  let login = String(s.onlinePayLogin || "").trim();
  let password = String(s.onlinePayPassword || "").trim();
  if (!provider && s.terminalProvider === "tinkoff_sbp") {
    provider = "tinkoff";
    login = String(s.terminalLogin || "").trim();
    password = String(s.terminalPassword || "").trim();
  }
  if (!Object.prototype.hasOwnProperty.call(PROVIDERS, provider) || !login || !password) return null;
  const password2 = String(s.onlinePayPassword2 || "").trim();
  if (provider === "robokassa" && !password2) return null;
  let url = "";
  if (provider === "rbs_custom") {
    url = rbsCustomUrl(s.onlinePayUrl) || "";
    if (!url) return null;
  }
  const hash = String(s.onlinePayHash || "md5").toLowerCase();
  return {
    provider,
    login,
    password,
    password2,
    // Флажок хранится как есть (он входит в отпечаток проверки); у банков
    // без тестового контура ни на что не влияет.
    test: s.onlinePayTest === true,
    hash: ROBOKASSA_HASHES.includes(hash) ? hash : "md5",
    ...(url ? { url } : {}),
  };
}

function rbsBase(c) {
  if (c.provider === "rbs_custom") return c.url;
  const urls = RBS_URLS[c.provider];
  return c.test ? urls.test : urls.prod;
}

/** Как банк назвать гостю и в ошибках: у «другого банка» — по домену. */
function bankName(c) {
  if (c && c.provider === "rbs_custom" && c.url) return `Банк (${new URL(c.url).hostname})`;
  return PROVIDERS[c && c.provider] || "Банк";
}

/** Время по Москве в виде 2026-10-09T15:04:05+03:00 — так его ждёт Райффайзен. */
function moscowIso(ms) {
  return `${new Date(ms + 3 * 3600 * 1000).toISOString().slice(0, 19)}+03:00`;
}

function form(params) {
  return Object.entries(params)
    .filter(([, v]) => v !== undefined && v !== null && v !== "")
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(String(v))}`)
    .join("&");
}

function parseJson(text) {
  try {
    return JSON.parse(text);
  } catch (_) {
    return {};
  }
}

/** Код из XML Робокассы: <Result><Code>0</Code>…<State><Code>100</Code>. */
function xmlCode(xml, block) {
  const m = new RegExp(`<${block}>\\s*<Code>(\\d+)</Code>`, "i").exec(String(xml || ""));
  return m ? Number(m[1]) : null;
}

/**
 * Оплаченный счёт Робокассы — точно наш? Номер счёта придумывает магазин, и
 * по тому же номеру могли заплатить другую сумму или другому заведению.
 * Сравниваем сумму (с запасом 10 % на комиссию) и метку Shp_t, если Робокасса
 * их вернула. "" — всё сходится.
 */
function robokassaMismatch(xml, expect) {
  if (!expect) return "";
  const text = String(xml || "");
  const sums = ["IncSum", "OutSum"].map((tag) => {
    const m = new RegExp(`<${tag}>\\s*([\\d.,]+)\\s*</${tag}>`, "i").exec(text);
    return m ? Number(m[1].replace(",", ".")) : NaN;
  }).filter((v) => Number.isFinite(v) && v > 0);
  const want = Number(expect.amount);
  if (sums.length && want > 0 && Math.max(...sums) < want * 0.9) return `пришло ${Math.max(...sums)} ₽ вместо ${want} ₽`;
  const shp = /<Name>\s*Shp_t\s*<\/Name>\s*<Value>\s*([^<\s]*)\s*<\/Value>/i.exec(text);
  if (shp && expect.tenantId && shp[1] !== expect.tenantId) return "счёт другого заведения";
  return "";
}

/**
 * Сколько предоплаты нужно за бронь. Банкет — своя сумма (banquetPrepay).
 * Иначе по настройкам заведения: за гостя (perGuest × гостей) или за бронь,
 * если гостей не меньше «от скольких». 0 — предоплата не нужна.
 */
function bookingPrepayDue(v, r) {
  const n = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
  if (r && r.kind === "banquet") return round2(Math.min(Math.max(n(r.banquetPrepay), 0), 5e6));
  if (!v || v.bookingPrepay !== true) return 0;
  const guests = Math.max(1, Math.round(n(r && r.guestsCount) || 1));
  if (guests < Math.max(1, Math.round(n(v.bookingPrepayFrom) || 1))) return 0;
  const sum = n(v.bookingPrepayPerGuest) > 0 ? n(v.bookingPrepayPerGuest) * guests : n(v.bookingPrepayAmount);
  return round2(Math.min(Math.max(sum, 0), 1e6));
}

function createGuestPay({ db, admin, verifyAuth, parseJsonBody, readBody, sendJson, HttpError, requireTenantRole, publicUrl, httpImpl, beforeBill = null, onCredsChanged = null }) {
  const http = httpImpl || bankHttp;
  const tenantRef = (t) => db().collection("tenants").doc(t);
  const pendingCol = () => db().collection("pendingGuestPayments");
  // Есть ли, возможно, ожидающие оплаты — чтобы не опрашивать базу впустую.
  let pendingMaybe = true;
  let pendingCheckedAt = 0;
  const doneUrl = `${publicUrl}/guestPayDone`;

  async function call(url, opts, bankName) {
    try {
      return await http(url, opts);
    } catch (e) {
      if (e instanceof BankUnreachable || /timeout|ECONN|ENOTFOUND|EAI_AGAIN|certificate/i.test(String(e && e.message))) {
        throw Object.assign(new HttpError(502, `${bankName} сейчас не отвечает — попробуйте через минуту`), { down: true });
      }
      throw e;
    }
  }

  // ------------------------------------------------------------ банки

  async function tbank(c, method, params) {
    const body = { TerminalKey: c.login, ...params };
    body.Token = tbankToken(body, c.password);
    const r = await call(`${TBANK_URL}/${method}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }, "Т-Банк");
    const data = parseJson(r.text);
    if (data.Success !== true) throw new HttpError(502, `Т-Банк: ${data.Message || data.Details || "запрос отклонён"}`);
    return data;
  }

  async function rbsAt(base, c, method, params) {
    const r = await call(`${base}/${method}`, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: form({ userName: c.login, password: c.password, ...params }),
      publicOnly: c.provider === "rbs_custom",
    }, bankName(c));
    return parseJson(r.text);
  }

  /**
   * Сбер и Альфа переводят магазины на новый шлюз: команды те же, адрес
   * другой, а на «не своём» логин не подходит (код 5). Отказ во входе ничего
   * не создаёт, поэтому пробуем второй адрес; где пустили — запоминаем.
   */
  const rbsHome = new Map(); // «банк|контур|логин» → адрес, который принял логин
  async function rbs(c, method, params) {
    const first = rbsBase(c);
    const second = (RBS_ALT[c.provider] || {})[c.test ? "test" : "prod"];
    if (!second) return rbsAt(first, c, method, params);
    const key = `${c.provider}|${c.test ? 1 : 0}|${c.login}`;
    const home = rbsHome.get(key) || first;
    const data = await rbsAt(home, c, method, params);
    if (String(data.errorCode) !== "5") return data;
    const other = home === first ? second : first;
    const again = await rbsAt(other, c, method, params).catch(() => null);
    if (!again || String(again.errorCode) === "5" || (again.errorCode === undefined && again.orderId === undefined && again.orderStatus === undefined)) return data;
    if (rbsHome.size > 2000) rbsHome.clear();
    rbsHome.set(key, other);
    return again;
  }

  /** СБП Райффайзенбанка: регистрация QR без ключа, статус и отмена — с секретным ключом. */
  async function raif(c, method, apiPath, body, signed = method !== "POST") {
    const headers = { "Content-Type": "application/json" };
    if (signed) headers.Authorization = `Bearer ${c.password}`;
    const r = await call(`${c.test ? RAIF_URLS.test : RAIF_URLS.prod}${apiPath}`, {
      method,
      headers,
      body: body == null ? null : JSON.stringify(body),
    }, "Райффайзенбанк");
    return { status: r.status, data: parseJson(r.text) };
  }

  async function raifRegister(c, { amount, orderId, description, ttlMs }) {
    const { data } = await raif(c, "POST", "/sbp/v1/qr/register", {
      amount: Number(amount.toFixed(2)),
      currency: "RUB",
      order: orderId,
      paymentDetails: description.slice(0, 140),
      qrType: "QRDynamic",
      qrExpirationDate: moscowIso(Date.now() + ttlMs),
      sbpMerchantId: c.login,
    });
    if (data.code !== "SUCCESS" || !data.qrId || !data.payload) {
      const why = data.code === "ERROR.MERCHANT_NOT_REGISTERED"
        ? `нет партнёра СБП с ID ${c.login}${c.test ? " в тестовом контуре" : ""}`
        : data.message || data.code || "запрос отклонён";
      throw new HttpError(502, `Райффайзенбанк: ${why}`);
    }
    return data;
  }

  /**
   * Номер счёта Робокассы — один ряд на всю платформу: точки сети часто
   * работают с одним магазином Робокассы, и одинаковые номера у двух точек
   * значили бы «чужая оплата закрыла мой счёт». Начинаем с миллиарда — выше
   * прежних номеров (у каждого заведения был свой ряд от 700 000 001) и
   * номеров сайта заведения в том же магазине.
   */
  async function nextRobokassaInvId() {
    const ref = db().collection("meta").doc("guestPayCounter");
    return db().runTransaction(async (tx) => {
      const next = (Number((await tx.get(ref)).data()?.robokassaInvId) || 1000000000) + 1;
      tx.set(ref, { robokassaInvId: next }, { merge: true });
      return next;
    });
  }

  /**
   * Заводит платёж. → { docId, providerId, url } (url — ссылка СБП или
   * страница банка). ttlMs — сколько ссылка живёт: гостю в приложении
   * 15 минут, на экране кассы — 5.
   */
  async function createPayment(c, { tenantId, amount, orderId, description, ttlMs = LINK_TTL_MS, backUrl = doneUrl }) {
    const kopecks = Math.round(amount * 100);
    switch (c.provider) {
      case "tinkoff":
      case "tinkoff_form": {
        const due = new Date(Date.now() + ttlMs);
        const init = await tbank(c, "Init", {
          Amount: kopecks,
          OrderId: orderId,
          Description: description.slice(0, 140),
          NotificationURL: `${publicUrl}/guestPayNotify?t=${encodeURIComponent(tenantId)}`,
          RedirectDueDate: due.toISOString().replace(/\.\d{3}Z$/, "+00:00"),
          ...(c.provider === "tinkoff_form" ? { SuccessURL: backUrl, FailURL: backUrl } : {}),
        });
        const id = String(init.PaymentId);
        if (c.provider === "tinkoff_form") {
          if (!init.PaymentURL) throw new HttpError(502, "Т-Банк не вернул ссылку на оплату");
          return { docId: id, providerId: id, url: String(init.PaymentURL) };
        }
        const qr = await tbank(c, "GetQr", { PaymentId: id, DataType: "PAYLOAD" });
        return { docId: id, providerId: id, url: String(qr.Data || "") };
      }
      case "raiffeisen": {
        const qr = await raifRegister(c, { amount, orderId, description, ttlMs });
        return { docId: null, providerId: String(qr.qrId), url: String(qr.payload) };
      }
      case "robokassa": {
        const invId = await nextRobokassaInvId();
        const outSum = amount.toFixed(2);
        const shp = `Shp_t=${tenantId}`;
        const params = new URLSearchParams({
          MerchantLogin: c.login,
          OutSum: outSum,
          InvId: String(invId),
          Description: description.slice(0, 100),
          SignatureValue: robokassaSig(c.hash, [c.login, outSum, String(invId), c.password, shp]),
          Culture: "ru",
          Encoding: "utf-8",
          Shp_t: tenantId,
        });
        if (c.test) params.set("IsTest", "1");
        return { docId: null, providerId: String(invId), url: `${ROBOKASSA_PAY_URL}?${params.toString()}` };
      }
      case "sber":
      case "alfa":
      case "vtb":
      case "mts":
      case "rbs_custom": {
        const data = await rbs(c, "register.do", {
          orderNumber: orderId,
          amount: kopecks,
          returnUrl: backUrl,
          failUrl: backUrl,
          description: description.slice(0, 99),
          language: "ru",
          sessionTimeoutSecs: Math.round(ttlMs / 1000) + 300,
        });
        if (!data.orderId || !data.formUrl) {
          throw new HttpError(502, `${bankName(c)}: ${data.errorMessage || "запрос отклонён"}`);
        }
        return { docId: null, providerId: String(data.orderId), url: String(data.formUrl) };
      }
    }
    throw new HttpError(409, "Банк для онлайн-оплаты не выбран");
  }

  /** Статус платежа в банке: 'paid' | 'failed' | 'pending'. */
  /**
   * Уведомлению банка одному не верим: пароль подписи могли узнать (сотрудник,
   * украденная касса) и подписать «оплачено» сами. Банк не ответил — false:
   * платёж останется ожидающим, его подхватит фоновая проверка (sweep).
   */
  async function bankSaysPaid(c, providerId, expect) {
    try {
      return (await bankStatus(c, providerId, expect)) === "paid";
    } catch (e) {
      console.warn(`guest-pay: банк не подтвердил статус ${c.provider}: ${e.message}`);
      return false;
    }
  }

  async function bankStatus(c, providerId, expect = null) {
    switch (c.provider) {
      case "tinkoff":
      case "tinkoff_form": {
        const st = await tbank(c, "GetState", { PaymentId: providerId });
        if (st.Status === "CONFIRMED") return "paid";
        if (["REJECTED", "DEADLINE_EXPIRED", "CANCELED", "AUTH_FAIL", "REVERSED", "REFUNDED"].includes(st.Status)) return "failed";
        return "pending";
      }
      case "raiffeisen": {
        const { status, data } = await raif(c, "GET", `/sbp/v1/qr/${encodeURIComponent(providerId)}/payment-info`);
        if (status !== 200) return "pending";
        if (data.paymentStatus === "SUCCESS") return "paid";
        if (data.paymentStatus === "DECLINED") return "failed";
        return "pending";
      }
      case "robokassa": {
        const q = new URLSearchParams({
          MerchantLogin: c.login,
          InvoiceID: providerId,
          Signature: robokassaSig(c.hash, [c.login, providerId, c.password2]),
        });
        const r = await call(`${ROBOKASSA_STATE_URL}?${q.toString()}`, {}, "Робокасса");
        if (xmlCode(r.text, "Result") !== 0) return "pending";
        const state = xmlCode(r.text, "State");
        if (state === 100) {
          const why = robokassaMismatch(r.text, expect);
          if (why) {
            console.warn(`guest-pay: счёт Робокассы ${providerId} оплачен, но не засчитан: ${why}`);
            return "pending";
          }
          return "paid";
        }
        if (state === 10 || state === 60) return "failed";
        return "pending";
      }
      case "sber":
      case "alfa":
      case "vtb":
      case "mts":
      case "rbs_custom": {
        const data = await rbs(c, "getOrderStatusExtended.do", { orderId: providerId });
        const s = Number(data.orderStatus);
        if (s === 2) return "paid";
        if (s === 3 || s === 4 || s === 6) return "failed";
        return "pending";
      }
    }
    return "pending";
  }

  /**
   * Отменяет неоплаченный платёж, чтобы по закрытой ссылке уже нельзя было
   * заплатить мимо чека. Получилось ли — неважно: итог всё равно решает
   * статус в банке, а брошенный платёж досматривает фоновая проверка.
   */
  async function cancelPayment(c, providerId) {
    try {
      if (c.provider === "tinkoff" || c.provider === "tinkoff_form") {
        await tbank(c, "Cancel", { PaymentId: providerId });
      } else if (c.provider === "raiffeisen") {
        await raif(c, "DELETE", `/sbp/v2/qrs/${encodeURIComponent(providerId)}`);
      } else if (RBS.has(c.provider)) {
        await rbs(c, "decline.do", { orderId: providerId });
      }
    } catch (_) { /* уже отменён, истёк или банк не умеет — не страшно */ }
  }

  // ------------------------------------------------------------ заведение

  /**
   * Онлайн-оплата заведения: включена ли владельцем (enabled), реквизиты
   * банка (creds), подтвердил ли их банк (verified) и указан ли продавец.
   * Гость платит, только когда верно всё (ready).
   */
  async function venueSettings(tenantId) {
    const [integ, venue] = await Promise.all([
      tenantRef(tenantId).collection("settings").doc("integrations").get(),
      tenantRef(tenantId).collection("meta").doc("venueProfile").get(),
    ]);
    const v = venue.data() || {};
    const i = integ.data() || {};
    const enabled = v.guestSbpPay === true;
    const c = onlinePaySettings(i);
    const verified = !!c && i.onlinePayVerified === credsPrint(c);
    const seller = sellerReady(v);
    return { enabled, creds: c, verified, seller, ready: enabled && verified && seller };
  }

  function checkTenantId(tenantId) {
    if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
  }

  /** Отмечает платёж оплаченным один раз — по уведомлению банка, опросу гостя или фоновой проверке. */
  async function markPaid(tenantId, paymentId) {
    const t = tenantRef(tenantId);
    const payRef = t.collection("guestPayments").doc(paymentId);
    let notice = null;
    await db().runTransaction(async (tx) => {
      const pay = await tx.get(payRef);
      const p = pay.data();
      // Засчитываем и после «не прошла»/«истекла»: на странице банка гость
      // пробует другую карту или платит по ссылке позже — деньги уже пришли.
      if (!p || ["paid", "refunding", "refunded"].includes(p.status)) return;
      // Предоплата брони (банкета): деньги — в бронь, касса пробьёт чек
      // «аванс» сама (lib/services/booking_fiscal_service.dart), при посадке
      // предоплата переходит в счёт.
      if (p.reservationId) {
        const resRef = t.collection("reservations").doc(p.reservationId);
        const r = (await tx.get(resRef)).data();
        const now = admin.firestore.Timestamp.now();
        tx.update(payRef, { status: "paid", paidAt: now });
        if (r) {
          tx.update(resRef, {
            prepaidTotal: admin.firestore.FieldValue.increment(p.amount),
            prepayPaymentIds: admin.firestore.FieldValue.arrayUnion(paymentId),
            prepaidAt: now,
            fiscalNeed: true,
          });
        }
        const bank = p.provider === "demo" ? "демо, деньги не списаны" : PROVIDERS[p.provider] || "банк";
        notice = {
          tableId: (r && r.tableId) || "",
          tableName: (r && r.tableName) || "",
          sessionId: "",
          clientUid: p.clientUid || "",
          guestName: "",
          type: "paid",
          comment: `Предоплата ${p.banquet ? "банкета" : "брони"} (${bank}): ${p.amount} ₽${r && r.startTime ? ` — бронь ${p.when || ""}` : ""}.${!r || ["cancelled", "noShow", "no_show"].includes(r.status) ? " Бронь уже отменена — верните деньги гостю или свяжитесь с ним." : ""} Чек «аванс» касса пробьёт сама, при посадке предоплата будет в счёте`,
          status: "new",
          createdAt: now,
        };
        return;
      }
      let sesRef = t.collection("sessions").doc(p.sessionId);
      let ses = (await tx.get(sesRef)).data();
      // Пока гость платил, его счёт объединили с другим: деньги — туда, где
      // теперь его позиции, а не в пустой закрытый счёт.
      for (let i = 0; i < 3 && ses && ses.status === "cancelled" && ses.mergedInto; i++) {
        sesRef = t.collection("sessions").doc(String(ses.mergedInto));
        ses = (await tx.get(sesRef)).data();
      }
      const now = admin.firestore.Timestamp.now();
      tx.update(payRef, { status: "paid", paidAt: now, sessionWasOpen: ses?.status === "active" });
      if (ses && p.tip > 0 && p.tipTo) {
        // Чаевые, оплаченные по QR со счёта: касса видит их так же, как
        // чаевые из приложения, и раздаёт при закрытии.
        tx.set(t.collection("tips").doc(`pay_${paymentId}`), {
          ...p.tipTo, amount: p.tip, sessionId: sesRef.id, tableName: ses.tableName || "", clientUid: "", comment: "",
          method: "bill", source: "guest", status: "pending", createdAt: now,
        });
      }
      if (ses) {
        tx.update(sesRef, {
          guestPaidTotal: admin.firestore.FieldValue.increment(p.amount),
          guestPaymentIds: admin.firestore.FieldValue.arrayUnion(paymentId),
          // Заказ с собой/доставка: касса с онлайн-кассой сама пробьёт чек
          // предоплаты (lib/services/delivery_fiscal_service.dart).
          ...(ses.orderType === "delivery" || ses.orderType === "takeaway" ? { fiscalNeed: true } : {}),
        });
      }
      const where = ses?.orderType ? " — заказ оплачен заранее: чек предоплаты касса с онлайн-кассой пробьёт сама, иначе пробейте чек вручную" : "";
      const bank = p.provider === "demo" ? "демо, деньги не списаны" : PROVIDERS[p.provider] || "банк";
      // Оплата по QR у двери (приложение курьера): чек — сейчас, гость его ждёт.
      const byCourier = p.courierNo ? `Оплачено по QR у курьера №${p.courierNo} (${bank}): ${p.amount} ₽ — пробейте чек сейчас, гостю уйдёт электронный чек` : "";
      notice = {
        tableId: (ses && ses.tableId) || p.tableId || "",
        tableName: (ses && ses.tableName) || p.tableName || "",
        sessionId: ses ? sesRef.id : p.sessionId,
        clientUid: p.clientUid || "",
        guestName: "",
        type: "paid",
        comment: byCourier || shareText(ses, p, bank) || `Оплачено онлайн (${bank}): ${p.amount} ₽${ses?.status === "active" ? where : " — счёт уже был закрыт, проверьте"}`,
        status: "new",
        createdAt: now,
      };
    });
    if (notice) await t.collection("waiterCalls").add(notice);
    await pendingCol().doc(`${tenantId}__${paymentId}`).delete().catch(() => {});
  }

  /**
   * Не оплачен: отказ банка, истёк или заменён новой ссылкой. Пока ссылка
   * жива (final — уже нет), фоновая проверка продолжает спрашивать банк:
   * после отказа гость там же пробует другую карту.
   */
  async function markFailed(tenantId, paymentId, reason, { final = false } = {}) {
    const ref = tenantRef(tenantId).collection("guestPayments").doc(paymentId);
    await db().runTransaction(async (tx) => {
      const p = (await tx.get(ref)).data();
      if (p && p.status === "pending") tx.update(ref, { status: reason });
    });
    if (final) await pendingCol().doc(`${tenantId}__${paymentId}`).delete().catch(() => {});
  }

  /** Оплата доли по QR со счёта: сколько внесли и сколько ещё осталось. */
  function shareText(ses, p, bank) {
    if (!p.share || ses?.status !== "active") return "";
    const food = round2(p.amount - (Number(p.tip) || 0));
    // Чаевые гостя в счёт ещё не вошли: остаток — только по еде.
    const left = round2(sessionBill(ses, p.excludeTobacco !== false) + (Number(p.tips) || 0) - alreadyPaid(ses) - food);
    const tip = p.tip > 0 ? `, из них чаевые ${p.tip} ₽` : "";
    return left < 0.01
      ? `Счёт оплачен полностью (${bank}): ${p.amount} ₽${tip} — можно закрывать стол`
      : `Гость оплатил часть счёта (${bank}): ${p.amount} ₽${tip}. Осталось ${left} ₽`;
  }

  /**
   * Сколько сейчас оплачивают с других телефонов: эту сумму второй раз не
   * просим. [shares] — считать только доли по QR (гость в приложении сам
   * гасит QR курьера).
   */
  const heldBy = (list, me, shares = false) => round2(list
    .filter((p) => p.status === "pending" && p.clientUid !== me && (p.share || !shares) && Date.now() - (p.createdAt?.toMillis?.() || 0) < SHARE_TTL_MS)
    .reduce((a, p) => a + (Number(p.amount) || 0) - (Number(p.tip) || 0), 0));

  const expectOf = (tenantId, p) => ({ amount: Number(p && p.amount) || 0, tenantId });

  /**
   * Прежние неоплаченные ссылки того же человека на этот же счёт (сумма
   * изменилась — гость дозаказал): оплаченную засчитываем, остальные гасим в
   * банке, чтобы не заплатить дважды. → true, если что-то засчитали.
   */
  async function closeStale(tenantId, creds, list) {
    const done = await Promise.all(list.slice(0, 5).map(async (p) => {
      if (p.provider !== creds.provider || !p.providerId) return false;
      const st = await bankStatus(creds, p.providerId, expectOf(tenantId, p)).catch(() => "pending");
      if (st === "paid") {
        await markPaid(tenantId, p.id);
        return true;
      }
      await cancelPayment(creds, p.providerId);
      await markFailed(tenantId, p.id, "replaced");
      return false;
    }));
    return done.includes(true);
  }

  /** Проверяет платёж в банке и записывает итог. → 'paid' | 'failed' | 'pending'. */
  async function resolvePayment(tenantId, paymentId, p) {
    const { creds } = await venueSettings(tenantId);
    if (!creds || creds.provider !== (p.provider || "tinkoff")) return "pending";
    const st = await bankStatus(creds, p.providerId || paymentId, expectOf(tenantId, p));
    if (st === "paid") await markPaid(tenantId, paymentId);
    if (st === "failed") await markFailed(tenantId, paymentId, "failed");
    return st;
  }

  // ------------------------------------------------------------ гость

  // Ссылки на один счёт заводим по очереди: два нажатия подряд (или гость и
  // курьер разом) иначе получили бы две ссылки на одну и ту же сумму.
  const turns = new Map();
  function inTurn(key, fn) {
    const run = (turns.get(key) || Promise.resolve()).catch(() => {}).then(fn);
    turns.set(key, run);
    const free = () => { if (turns.get(key) === run) turns.delete(key); };
    run.then(free, free);
    return run;
  }

  async function handleStart(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, sessionId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    if (typeof sessionId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(sessionId)) throw new HttpError(400, "Не указан счёт");
    return inTurn(`${tenantId}/${sessionId}`, () => startBill(res, decoded, tenantId, sessionId));
  }

  async function startBill(res, decoded, tenantId, sessionId) {
    const t = tenantRef(tenantId);
    const claim = (await t.collection("sessionClaims").doc(sessionId).get()).data();
    if (!claim || claim.uid !== decoded.uid) throw new HttpError(403, "Это не ваш счёт");
    let session = (await t.collection("sessions").doc(sessionId).get()).data();
    if (!session || session.status !== "active") throw new HttpError(409, "Счёт уже закрыт");
    // Подтверждённая доставка: строка «Доставка» должна быть в чеке раньше,
    // чем считаем сумму (guest-delivery.js, ensureFee).
    if (session.deliveryFeePending === true && beforeBill) {
      await beforeBill(tenantId, sessionId).catch((e) => console.error(`guest pay fee (${tenantId}): ${e.message}`));
      session = (await t.collection("sessions").doc(sessionId).get()).data() || session;
    }
    if (session.orderType && ["new", "cancelled"].includes(session.deliveryStatus || "new")) {
      throw new HttpError(409, session.deliveryStatus === "cancelled"
        ? "Заказ отменён — оплачивать его не нужно"
        : "Оплатить можно после подтверждения заказа — заведение вам позвонит");
    }
    // Демо-заведение: банка нет — оплата «проходит» сразу и без денег,
    // чтобы в демо было видно весь путь: гость платит, касса видит оплату.
    const demo = (await t.get()).data()?.demo === true;
    const { enabled, creds, verified, seller } = demo ? { enabled: true, creds: { provider: "demo" }, verified: true, seller: true } : await venueSettings(tenantId);
    if (!enabled || !creds) throw new HttpError(409, "Онлайн-оплата в этом заведении не включена");
    if (!verified) throw new HttpError(409, "Заведение ещё не проверило подключение банка — оплатите на месте");
    if (!seller) throw new HttpError(409, "Заведение не указало реквизиты продавца — оплатите на месте");

    const loyalty = (await t.collection("settings").doc("loyalty").get()).data() || {};
    const excludeTobacco = typeof loyalty.excludeTobaccoFromPromo === "boolean" ? loyalty.excludeTobaccoFromPromo : true;
    const tipsSnap = await t.collection("tips").where("sessionId", "==", sessionId).get();
    const tips = tipsSnap.docs
      .map((d) => d.data())
      .filter((x) => x.status === "pending" && x.method !== "link")
      .reduce((a, x) => a + (Number(x.amount) || 0), 0);
    let bill = sessionBill(session, excludeTobacco);
    let due = amountDue({ bill, tips, paid: alreadyPaid(session) });
    if (due < 1) throw new HttpError(409, "По счёту нечего оплачивать");

    // Повторное нажатие — та же ссылка, а не второй платёж на ту же сумму.
    const fresh = Date.now() - 10 * 60 * 1000;
    const all = (await t.collection("guestPayments").where("sessionId", "==", sessionId).get()).docs.map((d) => ({ id: d.id, ...d.data() }));
    const held = heldBy(all, decoded.uid, true);
    if (held > 0) {
      due = round2(due - held);
      if (due < 1) throw new HttpError(409, "Счёт сейчас оплачивают с другого телефона — подождите пару минут");
    }
    const open = all
      // QR курьера на этот же заказ — тоже: гость не должен заплатить и по нему.
      .filter((p) => p.status === "pending" && (p.clientUid === decoded.uid || p.courierId));
    const prev = open.find((p) => !p.courierId && Math.abs((p.amount || 0) - due) < 0.005 &&
      p.provider === creds.provider && p.url && (p.createdAt?.toMillis?.() || 0) > fresh);
    if (prev) return sendJson(res, 200, { paymentId: prev.id, payload: prev.url, url: prev.url, amount: due, provider: creds.provider });
    if (!demo && open.length && await closeStale(tenantId, creds, open)) {
      // Прежняя ссылка оказалась оплачена — остаток считаем заново.
      session = (await t.collection("sessions").doc(sessionId).get()).data() || session;
      bill = sessionBill(session, excludeTobacco);
      due = round2(amountDue({ bill, tips, paid: alreadyPaid(session) }) - held);
      if (due < 1) throw new HttpError(409, "Прошлая оплата прошла — счёт оплачен");
    }

    const orderId = `g${Date.now().toString(36)}${crypto.randomBytes(4).toString("hex")}`;
    if (demo) {
      const paymentId = `p_${orderId}`;
      const url = `${publicUrl}/guestPayDemo?a=${encodeURIComponent(String(due))}`;
      await t.collection("guestPayments").doc(paymentId).set({
        sessionId,
        tableId: session.tableId || "",
        tableName: session.tableName || "",
        orderType: session.orderType || "",
        clientUid: decoded.uid,
        amount: due,
        bill,
        tips: round2(tips),
        orderId,
        provider: "demo",
        providerId: "",
        url,
        test: true,
        status: "pending",
        createdAt: admin.firestore.Timestamp.now(),
      });
      await markPaid(tenantId, paymentId);
      return sendJson(res, 200, { paymentId, payload: url, url, amount: due, provider: "demo" });
    }
    const what = session.orderType === "delivery" ? "Доставка" : session.orderType === "takeaway" ? "Заказ с собой" : "Счёт";
    const description = `${what}${session.tableName && !session.orderType ? `: ${session.tableName}` : ""}`;
    const made = await createPayment(creds, { tenantId, amount: due, orderId, description });
    const paymentId = made.docId || `p_${orderId}`;
    const now = admin.firestore.Timestamp.now();
    await t.collection("guestPayments").doc(paymentId).set({
      sessionId,
      tableId: session.tableId || "",
      tableName: session.tableName || "",
      orderType: session.orderType || "",
      clientUid: decoded.uid,
      amount: due,
      bill,
      tips: round2(tips),
      orderId,
      provider: creds.provider,
      providerId: made.providerId,
      url: made.url,
      test: HAS_TEST.has(creds.provider) && creds.test === true,
      status: "pending",
      createdAt: now,
    });
    await pendingCol().doc(`${tenantId}__${paymentId}`).set({ tenantId, paymentId, createdAt: now });
    pendingMaybe = true;
    sendJson(res, 200, { paymentId, payload: made.url, url: made.url, amount: due, provider: creds.provider });
  }

  // ------------------------------------------------------------ счёт по QR

  /** Позиции, которые не делят по тарелкам: раскладываются на всех. */
  const COMMON = new Set(["zalpos_service", "zalpos_table_deposit"]);

  /** Счёт стола для страницы по QR (bill-pay.js); закрыт или платится иначе — null. */
  async function loadBill(tenantId, sessionId) {
    const t = tenantRef(tenantId);
    const [snap, tenant, loyaltySnap, tipsSnap, paySnap] = await Promise.all([
      t.collection("sessions").doc(sessionId).get(), t.get(), t.collection("settings").doc("loyalty").get(),
      t.collection("tips").where("sessionId", "==", sessionId).get(),
      t.collection("guestPayments").where("sessionId", "==", sessionId).get(),
    ]);
    const session = snap.data();
    if (!session || session.status !== "active" || session.training === true || session.orderType) return null;
    const demo = tenant.data()?.demo === true;
    const v = demo ? { ready: true, creds: { provider: "demo" } } : await venueSettings(tenantId);
    const loyalty = loyaltySnap.data() || {};
    const excludeTobacco = typeof loyalty.excludeTobaccoFromPromo === "boolean" ? loyalty.excludeTobaccoFromPromo : true;
    const tips = tipsSnap.docs.map((d) => d.data()).filter((x) => x.status === "pending" && x.method !== "link")
      .reduce((a, x) => a + (Number(x.amount) || 0), 0);
    const bill = sessionBill(session, excludeTobacco);
    const payments = paySnap.docs.map((d) => ({ id: d.id, ...d.data() }));
    return { t, session, demo, creds: v.creds, ready: v.ready, excludeTobacco, tips, bill, payments, due: amountDue({ bill, tips, paid: alreadyPaid(session) }) };
  }

  async function billInfo(tenantId, sessionId, who) {
    const b = await loadBill(tenantId, sessionId);
    if (!b) return { open: false };
    const discount = Math.min(100, Math.max(0, Number(b.session.discountPercent) || 0));
    const lines = (Array.isArray(b.session.orderItems) ? b.session.orderItems : []).filter((i) => Number(i.qty) > 0).map((i) => {
      const qty = Number(i.qty), price = Number(i.price) || 0;
      const full = NO_PROMO.has(i.menuItemId) || (b.excludeTobacco && (i.noPromo === true || TOBACCO.test(String(i.name || ""))));
      const mods = (Array.isArray(i.modifiers) ? i.modifiers : []).map((m) => String((m && m.name) || (typeof m === "string" ? m : ""))).filter(Boolean);
      return {
        name: String(i.name || "").slice(0, 120), mods: mods.slice(0, 6).map((m) => m.slice(0, 60)), qty, sum: round2(price * qty),
        pay: round2(price * qty * (full ? 1 : 1 - discount / 100)), ...(COMMON.has(i.menuItemId) ? { common: true } : {}),
      };
    });
    const held = heldBy(b.payments, who);
    const mine = b.payments.find((p) => p.share && p.status === "pending" && p.clientUid === who && Date.now() - (p.createdAt?.toMillis?.() || 0) < SHARE_TTL_MS);
    const profile = (await b.t.collection("meta").doc("venueProfile").get()).data() || {};
    return {
      open: true, table: String(b.session.tableName || ""), lines, discount, bill: b.bill, tipsAsked: round2(b.tips), due: b.due,
      paid: round2(Math.max(0, b.bill + b.tips - b.due)), held, left: Math.max(0, round2(b.due - held)), ready: b.ready, demo: b.demo,
      tips: profile.tipsEnabled !== false,
      bank: b.demo ? "" : PROVIDERS[b.creds?.provider] || "", seller: { name: String(profile.sellerName || ""), inn: String(profile.sellerInn || "") },
      ...(mine ? { mine: { paymentId: mine.id, amount: mine.amount, url: mine.url } } : {}),
    };
  }

  /** Кому чаевые: официанту стола, если он на смене, иначе всем, кто на смене. */
  async function tipTarget(t, session) {
    const members = ((await t.collection("meta").doc("tipsTeam").get()).data() || {}).members || {};
    const team = Object.entries(members).filter(([, m]) => m && Date.now() - (m.since?.toMillis?.() || Date.now()) < 18 * 3600e3);
    const own = team.find(([id]) => id === session.employeeId);
    if (own) return { target: "employee", employeeId: own[0], position: String(own[1].position || ""), teamMembers: [] };
    return { target: "team", employeeId: "", position: "", teamMembers: team.slice(0, 40).map(([id]) => ({ id })) };
  }

  /**
   * Оплата счёта или его части по QR. [amount] — сколько гость хочет внести за
   * еду: больше остатка не возьмём, меньше рубля банк не примет. Это не цена:
   * заплатить меньше можно всегда, остаток виден кассе.
   */
  const billPayStart = (tenantId, sessionId, q) => inTurn(`${tenantId}/${sessionId}`, () => startShare(tenantId, sessionId, q));

  async function startShare(tenantId, sessionId, { who, amount, tip, backUrl }) {
    const b = await loadBill(tenantId, sessionId);
    if (!b) throw new HttpError(409, "Счёт уже закрыт");
    if (!b.ready) throw new HttpError(409, "Онлайн-оплата сейчас не работает — оплатите, пожалуйста, на месте");
    const mine = b.payments.filter((p) => p.status === "pending" && p.clientUid === who);
    if (!b.demo && mine.length && await closeStale(tenantId, b.creds, mine)) {
      throw new HttpError(409, "Ваша прошлая оплата прошла — проверьте, сколько осталось");
    }
    const left = round2(b.due - heldBy(b.payments, who));
    if (b.due < 1) throw new HttpError(409, "Счёт уже оплачен");
    if (left < 1) throw new HttpError(409, "Остаток сейчас оплачивают с другого телефона — подождите пару минут");
    let sum = round2(Number(amount));
    if (!Number.isFinite(sum) || sum < 1) throw new HttpError(400, "Укажите сумму от 1 ₽");
    // Хвост меньше рубля оставить нельзя: заплатить его потом банк не даст.
    if (sum > left || left - sum < 1) sum = left;
    const extra = round2(Number(tip) || 0);
    if (!Number.isFinite(extra) || extra < 0 || extra > Math.max(1000, b.bill)) throw new HttpError(400, "Проверьте сумму чаевых");
    const tipTo = extra > 0 ? await tipTarget(b.t, b.session) : null;
    const total = round2(sum + extra);
    const orderId = `q${Date.now().toString(36)}${crypto.randomBytes(4).toString("hex")}`;
    const now = admin.firestore.Timestamp.now();
    const base = {
      sessionId, tableId: b.session.tableId || "", tableName: b.session.tableName || "", orderType: "", clientUid: who, share: true,
      amount: total, tip: extra, ...(tipTo ? { tipTo } : {}), bill: b.bill, tips: round2(b.tips), excludeTobacco: b.excludeTobacco, orderId, status: "pending", createdAt: now,
    };
    if (b.demo) {
      const paymentId = `p_${orderId}`;
      await b.t.collection("guestPayments").doc(paymentId).set({ ...base, provider: "demo", providerId: "", url: "", test: true });
      await markPaid(tenantId, paymentId);
      return { paymentId, url: "", amount: total, status: "paid" };
    }
    const made = await createPayment(b.creds, {
      tenantId, amount: total, orderId, description: `Счёт${b.session.tableName ? `: ${b.session.tableName}` : ""}`, ttlMs: SHARE_TTL_MS, backUrl,
    });
    const paymentId = made.docId || `p_${orderId}`;
    await b.t.collection("guestPayments").doc(paymentId).set({
      ...base, provider: b.creds.provider, providerId: made.providerId, url: made.url, test: HAS_TEST.has(b.creds.provider) && b.creds.test === true,
    });
    await pendingCol().doc(`${tenantId}__${paymentId}`).set({ tenantId, paymentId, createdAt: now });
    pendingMaybe = true;
    return { paymentId, url: made.url, amount: total, status: "pending" };
  }

  async function shareOf(tenantId, sessionId, paymentId, who) {
    checkPaymentId(paymentId);
    const p = (await tenantRef(tenantId).collection("guestPayments").doc(paymentId).get()).data();
    if (!p || !p.share || p.sessionId !== sessionId || p.clientUid !== who) throw new HttpError(404, "Платёж не найден");
    return p;
  }

  async function billPayStatus(tenantId, sessionId, { paymentId, who }) {
    const p = await shareOf(tenantId, sessionId, paymentId, who);
    if (p.status !== "pending") return { status: ["paid", "refunding", "refunded"].includes(p.status) ? "paid" : "failed", amount: p.amount };
    return { status: await resolvePayment(tenantId, paymentId, p).catch(() => "pending"), amount: p.amount };
  }

  /** Гость передумал: освобождаем сумму для остальных — если не успел заплатить. */
  async function billPayCancel(tenantId, sessionId, { paymentId, who }) {
    const p = await shareOf(tenantId, sessionId, paymentId, who);
    if (p.status === "pending") {
      const { creds } = await venueSettings(tenantId);
      if (creds && await closeStale(tenantId, creds, [{ id: paymentId, ...p }])) return { status: "paid", amount: p.amount };
    }
    return billPayStatus(tenantId, sessionId, { paymentId, who });
  }

  // ------------------------------------------------------------ возврат

  const TBANK = (provider) => provider === "tinkoff" || provider === "tinkoff_form";
  const REFUNDABLE = (provider) => ["demo", "raiffeisen", "tinkoff", "tinkoff_form"].includes(provider) || RBS.has(provider);

  /** Вернулись ли деньги, по словам банка: 'done' | 'progress' | 'none'. */
  async function refundState(c, p) {
    if (c.provider === "raiffeisen") {
      const { status, data } = await raif(c, "GET", `/sbp/v1/refund/${encodeURIComponent(p.refundId)}`);
      if (status !== 200) return "none";
      return { COMPLETED: "done", IN_PROGRESS: "progress" }[data.refundStatus] || "none";
    }
    if (RBS.has(c.provider)) {
      const st = Number((await rbs(c, "getOrderStatusExtended.do", { orderId: p.providerId })).orderStatus);
      return st === 4 || st === 3 ? "done" : "none";
    }
    const st = (await tbank(c, "GetState", { PaymentId: p.providerId })).Status;
    return ["REFUNDED", "REVERSED"].includes(st) ? "done" : ["REFUNDING", "ASYNC_REFUNDING", "REVERSING"].includes(st) ? "progress" : "none";
  }

  /** Просит банк вернуть платёж целиком — туда, откуда платили. */
  async function askRefund(c, p) {
    if (c.provider === "raiffeisen") {
      const { data } = await raif(c, "POST", "/sbp/v1/refund", { amount: p.amount, order: p.orderId, refundId: p.refundId }, true);
      if (data.code !== "SUCCESS") throw new HttpError(502, `Райффайзенбанк: ${data.message || data.code || "возврат отклонён"}`);
    } else if (RBS.has(c.provider)) {
      const data = await rbs(c, "refund.do", { orderId: p.providerId, amount: Math.round(p.amount * 100) });
      if (Number(data.errorCode) !== 0) throw new HttpError(502, `${bankName(c)}: ${data.errorMessage || "возврат отклонён"}`);
    } else {
      await tbank(c, "Cancel", { PaymentId: p.providerId });
    }
  }

  /** Сколько по платежу уже вернули частями (и ещё возвращают). */
  const partsSum = (p, but = "") => round2(Object.entries(p.partBack || {})
    .filter(([k, x]) => k !== but && x && ["done", "progress", "asked"].includes(x.status)).reduce((a, [, x]) => a + (Number(x.amount) || 0), 0));

  /**
   * Вернуть часть платежа: блюда из чека. [key] — чек возврата: по нему часть
   * возвращается один раз. Банк не сказал ясно, что вернул, — говорим об этом,
   * а не повторяем: второй запрос мог бы вернуть деньги дважды.
   */
  async function refundPartOne(ref, tenantId, uid, key, amount) {
    const id = ref.id;
    const p = (await ref.get()).data();
    const was = (p.partBack || {})[key];
    const sum = was && ["done", "progress", "asked"].includes(was.status) ? was.amount : round2(Math.min(amount, p.amount - partsSum(p, key)));
    const out = { paymentId: id, amount: sum, bank: p.provider === "demo" ? "демо" : PROVIDERS[p.provider] || "банк" };
    if (was && was.status === "done") return { ...out, status: "done" };
    if (p.status === "refunded" || p.status === "refunding") return { ...out, status: "done" };
    if (!(sum > 0.004)) return null;
    if (!REFUNDABLE(p.provider)) return { ...out, status: "manual", message: "Этот банк возвращает только из своего кабинета" };
    const { creds } = p.provider === "demo" ? { creds: { provider: "demo" } } : await venueSettings(tenantId);
    if (!creds || creds.provider !== p.provider) return { ...out, status: "manual", message: "Банк онлайн-оплаты с тех пор сменили — верните в кабинете прежнего" };
    const first = !was || was.status === "failed";
    const refundId = (was && was.refundId) || `r${Date.now().toString(36)}${crypto.randomBytes(5).toString("hex")}`;
    const write = (status, extra = {}) => ref.update({ partBack: { ...(p.partBack || {}), [key]: { amount: sum, refundId, status, by: uid, at: admin.firestore.Timestamp.now(), ...extra } } });
    if (first) await write("asked");
    const end = async (status) => { await write(status); return { ...out, status, ...(first ? { fresh: true } : {}) }; };
    if (p.provider === "demo") return end("done");
    const full = { ...p, refundId, amount: sum, providerId: p.providerId || id };
    const left = round2(p.amount - partsSum(p, key) - sum); // сколько должно остаться после возврата
    const others = partsSum(p, key) > 0;
    let why = null, said = null;
    if (first) {
      try {
        if (TBANK(creds.provider)) said = await tbank(creds, "Cancel", { PaymentId: full.providerId, Amount: Math.round(sum * 100) });
        else await askRefund(creds, full);
      } catch (e) { why = e; }
    }
    // Банк ответил, сколько осталось, — это и есть подтверждение.
    if (said && Number(said.NewAmount) === Math.round(left * 100)) return end("done");
    const unsure = { ...out, status: "unsure", message: "Банк не подтвердил возврат. Проверьте ещё раз через минуту, а перед повтором — в кабинете банка" };
    let state = "none";
    try {
      if (creds.provider === "raiffeisen") state = await refundState(creds, full);
      else if (RBS.has(creds.provider)) {
        const info = (await rbs(creds, "getOrderStatusExtended.do", { orderId: full.providerId })).paymentAmountInfo || {};
        const back = Number(info.refundedAmount);
        if (!Number.isFinite(back)) { if (!why) return end("progress"); } else if (back >= Math.round((p.amount - left) * 100)) state = "done";
      } else {
        const st = (await tbank(creds, "GetState", { PaymentId: full.providerId })).Status;
        if (["PARTIAL_REFUNDED", "REFUNDED"].includes(st)) { if (others && !said) return unsure; state = "done"; }
        else if (["REFUNDING", "ASYNC_REFUNDING"].includes(st)) state = "progress";
      }
    } catch (_) {
      return unsure;
    }
    if (state !== "none") return end(state);
    if (first && !why) return end("progress");
    if (why && /не отвечает/.test(why.message)) return unsure;
    const message = String((why && why.message) || "Банк возврат не провёл").slice(0, 300);
    await write("failed", { error: message });
    return { ...out, status: "failed", message };
  }

  /** Вернули блюда из чека [from]: столько онлайн-денег, сколько в чеке возврата. */
  async function refundDishes(res, decoded, tenantId, sessionId, session, list, refs, action) {
    const qr = list.some(([id]) => refs.kassa.has(id)) && /QR/.test(String(session.terminalBank || ""));
    let need = round2(Math.max(Number(session.guestPaidTotal) || 0, qr ? Number(session.paymentTerminal) || 0 : 0));
    const mine = ([, p]) => (p.partBack || {})[sessionId];
    if (action !== "refund") {
      return sendJson(res, 200, { payments: list.filter(mine).map((x) => ({ paymentId: x[0], amount: mine(x).amount, auto: REFUNDABLE(x[1].provider), status: mine(x).status === "done" ? "done" : "progress" })) });
    }
    if (session.refunded !== true) throw new HttpError(409, "Сначала оформите возврат");
    const payments = [];
    // Сначала то, что уже просили по этому чеку, потом — остальные платежи.
    for (const [id, p] of [...list].sort((a, b) => (mine(b) ? 1 : 0) - (mine(a) ? 1 : 0))) {
      if (need < 0.01) break;
      // Чаевые в платеже — не за блюда: их часть не возвращаем.
      const room = mine([id, p]) ? mine([id, p]).amount : round2(p.amount - (Number(p.tip) || 0) - partsSum(p, sessionId));
      if (!(room > 0.004)) continue;
      const ref = tenantRef(tenantId).collection(refs.kassa.has(id) ? "kassaPayments" : "guestPayments").doc(id);
      const r = await inTurn(`${tenantId}/refund/${id}`, () => refundPartOne(ref, tenantId, decoded.uid, sessionId, Math.min(need, room)));
      if (!r) continue;
      payments.push(r);
      need = round2(need - r.amount);
    }
    await refundNote(tenantId, sessionId, session, payments);
    sendJson(res, 200, { payments });
  }

  async function refundNote(tenantId, sessionId, session, payments) {
    const sent = payments.filter((p) => p.fresh);
    if (!sent.length) return;
    await tenantRef(tenantId).collection("auditLog").add({
      action: "online_refund", employeeName: "", sessionId, tableName: String(session.tableName || ""),
      amount: round2(sent.reduce((a, p) => a + p.amount, 0)), details: { payments: sent.length, bank: sent[0].bank }, createdAt: admin.firestore.Timestamp.now(),
    }).catch(() => {});
  }

  async function refundOne(ref, tenantId, uid) {
    const id = ref.id;
    const p = (await ref.get()).data();
    // Часть уже вернули за отдельные блюда: возвращаем остаток, а не всё.
    if (p.status !== "refunded" && p.status !== "refunding" && (partsSum(p) > 0 || (p.partBack || {})._rest)) {
      const r = await refundPartOne(ref, tenantId, uid, "_rest", p.amount);
      if (!r) return { paymentId: id, amount: 0, bank: PROVIDERS[p.provider] || "банк", status: "done" };
      if (r.status === "done" && p.tip > 0) await tenantRef(tenantId).collection("tips").doc(`pay_${id}`).update({ status: "cancelled", cancelledAt: admin.firestore.Timestamp.now() }).catch(() => {});
      return r;
    }
    const out = { paymentId: id, amount: p.amount, bank: p.provider === "demo" ? "демо" : PROVIDERS[p.provider] || "банк" };
    if (p.status === "refunded") return { ...out, status: "done" };
    if (!REFUNDABLE(p.provider)) return { ...out, status: "manual", message: "Этот банк возвращает только из своего кабинета" };
    const { creds } = p.provider === "demo" ? { creds: { provider: "demo" } } : await venueSettings(tenantId);
    if (!creds || creds.provider !== p.provider) return { ...out, status: "manual", message: "Банк онлайн-оплаты с тех пор сменили — верните в кабинете прежнего" };
    // Номер возврата записан до обращения в банк: повтор не вернёт деньги дважды.
    const first = p.status === "paid" || p.status === "paid_late";
    const refundId = p.refundId || `r${Date.now().toString(36)}${crypto.randomBytes(5).toString("hex")}`;
    if (first) await ref.update({ status: "refunding", refundId, refundBy: uid, refundAt: admin.firestore.Timestamp.now() });
    const end = async (status) => {
      if (status === "done") await ref.update({ status: "refunded", refundedAt: admin.firestore.Timestamp.now() });
      // Чаевые ушли гостю вместе с платежом — сотруднику они больше не положены.
      if (p.tip > 0) await tenantRef(tenantId).collection("tips").doc(`pay_${id}`).update({ status: "cancelled", cancelledAt: admin.firestore.Timestamp.now() }).catch(() => {});
      return { ...out, status, ...(first ? { fresh: true } : {}) };
    };
    if (p.provider === "demo") return end("done");
    const full = { ...p, refundId, providerId: p.providerId || id };
    let why = null;
    if (first) await askRefund(creds, full).catch((e) => { why = e; });
    let state;
    try {
      state = await refundState(creds, full);
    } catch (_) {
      return { ...out, status: "unsure", message: "Банк не ответил. Проверьте возврат ещё раз через минуту" };
    }
    if (state !== "none") return end(state);
    // Банк принял просьбу, но в статусе её ещё не показал.
    if (first && !why) return end("progress");
    // Просьба могла потеряться по дороге: отказ — только когда банк ответил.
    if (why && /не отвечает/.test(why.message)) return { ...out, status: "unsure", message: "Банк не ответил. Проверьте возврат ещё раз через минуту" };
    const message = String((why && why.message) || "Банк возврат не провёл").slice(0, 300);
    await ref.update({ status: "paid", refundId: admin.firestore.FieldValue.delete(), refundError: message });
    return { ...out, status: "failed", message };
  }

  /**
   * Возврат онлайн-оплаты с кассы. Только по чеку, который уже вернули или
   * отменили: деньги по действующему чеку отсюда не уходят.
   */
  async function handleRefund(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, sessionId, reservationId, action } = await parseJsonBody(req);
    checkTenantId(tenantId);
    if (reservationId !== undefined) return refundBooking(res, decoded, tenantId, reservationId, action);
    if (typeof sessionId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(sessionId)) throw new HttpError(400, "Не указан чек");
    await requireTenantRole(tenantId, decoded.uid, STAFF);
    const t = tenantRef(tenantId);
    const session = (await t.collection("sessions").doc(sessionId).get()).data();
    if (!session) throw new HttpError(404, "Чек не найден");
    // Возврат отдельных блюд: деньги приходили по исходному чеку.
    const from = typeof session.refundOf === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(session.refundOf) ? session.refundOf : "";
    const paidBy = from ? (await t.collection("sessions").doc(from).get()).data() || {} : session;
    const byId = new Map((await t.collection("guestPayments").where("sessionId", "==", from || sessionId).get()).docs.map((d) => [d.id, d.data()]));
    // Счёт объединяли или была предоплата брони: платежи записаны на другой номер.
    for (const id of (Array.isArray(paidBy.guestPaymentIds) ? paidBy.guestPaymentIds : []).slice(0, 50)) {
      if (typeof id !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(id) || byId.has(id)) continue;
      const d = (await t.collection("guestPayments").doc(id).get()).data();
      if (d) byId.set(id, d);
    }
    const kassa = new Map((await t.collection("kassaPayments").where("sessionId", "==", from || sessionId).get()).docs.map((d) => [d.id, d.data()]));
    const list = [...byId, ...kassa].filter(([, p]) => ["paid", "paid_late", "refunding", "refunded"].includes(p.status));
    if (from) return refundDishes(res, decoded, tenantId, sessionId, session, list, { kassa }, action);
    if (action !== "refund") {
      return sendJson(res, 200, {
        payments: list.map(([paymentId, p]) => ({ paymentId, amount: p.amount, auto: REFUNDABLE(p.provider), status: p.status === "refunded" ? "done" : p.status === "refunding" ? "progress" : "paid" })),
      });
    }
    if (session.refunded !== true && session.status !== "cancelled" && session.deliveryStatus !== "cancelled") {
      throw new HttpError(409, "Сначала оформите возврат чека");
    }
    const payments = [];
    for (const [id] of list) {
      const ref = t.collection(kassa.has(id) ? "kassaPayments" : "guestPayments").doc(id);
      payments.push(await inTurn(`${tenantId}/refund/${id}`, () => refundOne(ref, tenantId, decoded.uid)));
    }
    await refundNote(tenantId, sessionId, session, payments);
    sendJson(res, 200, { payments });
  }

  /** Возврат предоплаты брони: бронь отменили или гость не пришёл. */
  async function refundBooking(res, decoded, tenantId, reservationId, action) {
    if (typeof reservationId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(reservationId)) throw new HttpError(400, "Не указана бронь");
    await requireTenantRole(tenantId, decoded.uid, STAFF);
    const t = tenantRef(tenantId);
    const r = (await t.collection("reservations").doc(reservationId).get()).data();
    if (!r) throw new HttpError(404, "Бронь не найдена");
    const list = (await t.collection("guestPayments").where("reservationId", "==", reservationId).get()).docs
      .filter((d) => ["paid", "refunding", "refunded"].includes(d.data().status));
    if (action !== "refund") {
      return sendJson(res, 200, {
        payments: list.map((d) => ({ paymentId: d.id, amount: d.data().amount, auto: REFUNDABLE(d.data().provider), status: d.data().status === "refunded" ? "done" : d.data().status === "refunding" ? "progress" : "paid" })),
      });
    }
    // Гость сел за стол — предоплата уже в его счёте и возвращается с чеком.
    if (!["cancelled", "noShow"].includes(r.status) || r.sessionId) throw new HttpError(409, "Сначала отмените бронь");
    const payments = [];
    for (const d of list) payments.push(await inTurn(`${tenantId}/refund/${d.id}`, () => refundOne(d.ref, tenantId, decoded.uid)));
    sendJson(res, 200, { payments });
  }

  // ------------------------------------------------------------ предоплата брони

  /**
   * Предоплата брони гостем. Сумму считает сервер по настройкам заведения
   * (meta/venueProfile: bookingPrepay, bookingPrepayAmount — за бронь,
   * bookingPrepayPerGuest — за гостя, bookingPrepayFrom — от скольких
   * гостей), у банкета — его сумма предоплаты (banquetPrepay). Платёж —
   * через тот же банк заведения, что и счёт за столом.
   */
  async function handleBookingStart(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, reservationId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    if (typeof reservationId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(reservationId)) throw new HttpError(400, "Не указана бронь");
    return inTurn(`${tenantId}/${reservationId}`, () => startBooking(res, decoded, tenantId, reservationId));
  }

  async function startBooking(res, decoded, tenantId, reservationId) {
    const t = tenantRef(tenantId);
    const r = (await t.collection("reservations").doc(reservationId).get()).data();
    if (!r || r.clientUid !== decoded.uid) throw new HttpError(404, "Бронь не найдена");
    if (!["new", "confirmed"].includes(r.status || "new")) throw new HttpError(409, "Эту бронь уже нельзя оплатить");
    const start = r.startTime && typeof r.startTime.toMillis === "function" ? r.startTime.toMillis() : 0;
    if (start && start < Date.now() - 30 * 60 * 1000) throw new HttpError(409, "Время брони прошло");
    const v = (await t.collection("meta").doc("venueProfile").get()).data() || {};
    const need = bookingPrepayDue(v, r);
    const paid = Number(r.prepaidTotal) || 0;
    const due = round2(need - paid);
    if (due < 1) throw new HttpError(409, need > 0 ? "Предоплата уже внесена" : "Для этой брони предоплата не нужна");
    const demo = (await t.get()).data()?.demo === true;
    const { enabled, creds, verified, seller } = demo ? { enabled: true, creds: { provider: "demo" }, verified: true, seller: true } : await venueSettings(tenantId);
    if (!enabled || !creds) throw new HttpError(409, "Онлайн-оплата в этом заведении не включена");
    if (!verified) throw new HttpError(409, "Заведение ещё не проверило подключение банка");
    if (!seller) throw new HttpError(409, "Заведение не указало реквизиты продавца");
    // Повторное нажатие — та же ссылка.
    const fresh = Date.now() - 10 * 60 * 1000;
    const open = (await t.collection("guestPayments").where("reservationId", "==", reservationId).get()).docs
      .map((d) => ({ id: d.id, ...d.data() })).filter((p) => p.status === "pending" && p.clientUid === decoded.uid);
    const prev = open.find((p) => Math.abs((p.amount || 0) - due) < 0.005 &&
      p.provider === creds.provider && p.url && (p.createdAt?.toMillis?.() || 0) > fresh);
    if (prev) return sendJson(res, 200, { paymentId: prev.id, payload: prev.url, url: prev.url, amount: due, provider: creds.provider });
    if (!demo && open.length && await closeStale(tenantId, creds, open)) {
      throw new HttpError(409, "Прошлая оплата прошла — обновите экран брони");
    }
    const orderId = `b${Date.now().toString(36)}${crypto.randomBytes(4).toString("hex")}`;
    const when = start ? new Date(start + 3 * 3600e3).toISOString().slice(5, 16).replace("T", " ").replace(/^(\d\d)-(\d\d)/, "$2.$1") : "";
    const base = {
      reservationId, sessionId: "", tableId: r.tableId || "", tableName: r.tableName || "", orderType: "",
      clientUid: decoded.uid, amount: due, bill: due, tips: 0, orderId, banquet: r.kind === "banquet", when,
    };
    if (demo) {
      const paymentId = `p_${orderId}`;
      const url = `${publicUrl}/guestPayDemo?a=${encodeURIComponent(String(due))}`;
      await t.collection("guestPayments").doc(paymentId).set({ ...base, provider: "demo", providerId: "", url, test: true, status: "pending", createdAt: admin.firestore.Timestamp.now() });
      await markPaid(tenantId, paymentId);
      return sendJson(res, 200, { paymentId, payload: url, url, amount: due, provider: "demo" });
    }
    const made = await createPayment(creds, { tenantId, amount: due, orderId, description: r.kind === "banquet" ? "Предоплата банкета" : "Предоплата брони" });
    const paymentId = made.docId || `p_${orderId}`;
    const now = admin.firestore.Timestamp.now();
    await t.collection("guestPayments").doc(paymentId).set({
      ...base, provider: creds.provider, providerId: made.providerId, url: made.url,
      test: HAS_TEST.has(creds.provider) && creds.test === true, status: "pending", createdAt: now,
    });
    await pendingCol().doc(`${tenantId}__${paymentId}`).set({ tenantId, paymentId, createdAt: now });
    pendingMaybe = true;
    sendJson(res, 200, { paymentId, payload: made.url, url: made.url, amount: due, provider: creds.provider });
  }

  // ------------------------------------------------------------ курьер у двери

  /**
   * Оплата по QR у двери: курьер показывает QR на своём телефоне, гость
   * платит своим банком. Деньги — в счёт заказа (guestPaidTotal), как
   * онлайн-оплата гостя: касса видит «Оплачено…» и пробивает чек. Права
   * курьера на заказ проверяет courier.js.
   */
  const courierPayStart = (tenantId, sessionId, who) => inTurn(`${tenantId}/${sessionId}`, () => startCourier(tenantId, sessionId, who));

  async function startCourier(tenantId, sessionId, { courierId, courierNo }) {
    const t = tenantRef(tenantId);
    let session = (await t.collection("sessions").doc(sessionId).get()).data();
    if (!session) throw new HttpError(404, "Заказ не найден");
    if (session.deliveryFeePending === true && beforeBill) {
      await beforeBill(tenantId, sessionId).catch(() => {});
      session = (await t.collection("sessions").doc(sessionId).get()).data() || session;
    }
    if (session.status !== "active") throw new HttpError(409, "Чек заказа уже закрыт на кассе — оплачивать не нужно");
    const demo = (await t.get()).data()?.demo === true;
    const { creds, verified, seller } = demo ? { creds: { provider: "demo" }, verified: true, seller: true } : await venueSettings(tenantId);
    if (!creds || !verified) throw new HttpError(409, "Банк заведения не подключён — примите оплату другим способом");
    if (!seller) throw new HttpError(409, "Заведение не указало реквизиты продавца — примите оплату другим способом");
    const loyalty = (await t.collection("settings").doc("loyalty").get()).data() || {};
    const excludeTobacco = typeof loyalty.excludeTobaccoFromPromo === "boolean" ? loyalty.excludeTobaccoFromPromo : true;
    const dueOf = (x) => amountDue({ bill: sessionBill(x, excludeTobacco), tips: 0, paid: alreadyPaid(x) });
    let due = dueOf(session);
    if (due < 1) throw new HttpError(409, "По заказу нечего оплачивать");
    // Повторное нажатие — тот же QR, а не второй платёж.
    const fresh = Date.now() - 10 * 60 * 1000;
    const open = (await t.collection("guestPayments").where("sessionId", "==", sessionId).get()).docs
      .map((d) => ({ id: d.id, ...d.data() })).filter((p) => p.status === "pending");
    const prev = open.find((p) => p.courierId === courierId && Math.abs((p.amount || 0) - due) < 0.005 &&
      p.provider === creds.provider && p.url && (p.createdAt?.toMillis?.() || 0) > fresh);
    if (prev) return { paymentId: prev.id, url: prev.url, amount: due, status: "pending" };
    // Гость мог только что оплатить заказ в приложении — у двери второй раз
    // платить не должен.
    if (!demo && open.length && await closeStale(tenantId, creds, open)) {
      session = (await t.collection("sessions").doc(sessionId).get()).data() || session;
      due = dueOf(session);
      if (due < 1) throw new HttpError(409, "Гость уже оплатил заказ онлайн — денег у двери брать не нужно");
    }
    const orderId = `c${Date.now().toString(36)}${crypto.randomBytes(4).toString("hex")}`;
    const base = {
      sessionId, tableId: session.tableId || "", tableName: session.tableName || "", orderType: session.orderType || "",
      clientUid: session.clientUid || "", amount: due, bill: due, tips: 0, orderId, courierId, courierNo,
    };
    if (demo) {
      const paymentId = `p_${orderId}`;
      const url = `${publicUrl}/guestPayDemo?a=${encodeURIComponent(String(due))}`;
      await t.collection("guestPayments").doc(paymentId).set({ ...base, provider: "demo", providerId: "", url, test: true, status: "pending", createdAt: admin.firestore.Timestamp.now() });
      await markPaid(tenantId, paymentId);
      return { paymentId, url, amount: due, status: "paid" };
    }
    const made = await createPayment(creds, { tenantId, amount: due, orderId, description: "Доставка" });
    const paymentId = made.docId || `p_${orderId}`;
    const now = admin.firestore.Timestamp.now();
    await t.collection("guestPayments").doc(paymentId).set({
      ...base, provider: creds.provider, providerId: made.providerId, url: made.url,
      test: HAS_TEST.has(creds.provider) && creds.test === true, status: "pending", createdAt: now,
    });
    await pendingCol().doc(`${tenantId}__${paymentId}`).set({ tenantId, paymentId, createdAt: now });
    pendingMaybe = true;
    return { paymentId, url: made.url, amount: due, bank: bankName(creds), sbp: SBP_ONLY.has(creds.provider), status: "pending" };
  }

  /** Статус оплаты по QR у двери: 'paid' | 'pending' | 'failed'. */
  async function courierPayStatus(tenantId, paymentId) {
    if (typeof paymentId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(paymentId)) throw new HttpError(400, "Не указан платёж");
    const p = (await tenantRef(tenantId).collection("guestPayments").doc(paymentId).get()).data();
    if (!p || !p.courierId) throw new HttpError(404, "Платёж не найден");
    if (p.status === "paid") return { status: "paid" };
    if (p.status !== "pending") return { status: "failed" };
    const st = await resolvePayment(tenantId, paymentId, p).catch(() => "pending");
    return { status: st };
  }

  async function handleStatus(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, paymentId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    if (typeof paymentId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(paymentId)) throw new HttpError(400, "Не указан платёж");
    const ref = tenantRef(tenantId).collection("guestPayments").doc(paymentId);
    const p = (await ref.get()).data();
    if (!p || p.clientUid !== decoded.uid) throw new HttpError(404, "Платёж не найден");
    if (p.status !== "pending") return sendJson(res, 200, { status: p.status === "paid" ? "paid" : "failed" });
    const st = await resolvePayment(tenantId, paymentId, p).catch(() => "pending");
    sendJson(res, 200, { status: st });
  }

  // ------------------------------------------------------------ банк → шлюз

  /** Уведомление Т-Банка. Ответ «OK» — иначе банк будет повторять. */
  async function handleNotify(req, res) {
    const url = new URL(req.url, "http://x");
    const tenantId = url.searchParams.get("t") || "";
    checkTenantId(tenantId);
    let body;
    try {
      body = JSON.parse(await readBody(req));
    } catch (_) {
      throw new HttpError(400, "bad body");
    }
    const { creds } = await venueSettings(tenantId);
    if (!creds || !["tinkoff", "tinkoff_form"].includes(creds.provider) || !body || !tokenValid(body, creds.password)) {
      throw new HttpError(403, "bad token");
    }
    if (body.Status === "CONFIRMED" && body.Success !== false) {
      const id = String(body.PaymentId);
      // Подпись — только допуск. Пароль терминала знает и касса (старый режим
      // «СБП Т-Банка на кассе»), поэтому «оплачено» берём у самого банка.
      if (await bankSaysPaid(creds, id)) {
        await markPaid(tenantId, id);
        await kassaSettle(tenantId, id, "paid");
      }
    }
    res.writeHead(200, { "Content-Type": "text/plain" });
    res.end("OK");
  }

  /**
   * Result URL Робокассы (задаётся в «Технических настройках» магазина):
   * подпись паролем №2 с Shp_t — номер заведения. Ответ «OK<InvId>».
   */
  async function handleRobokassaResult(req, res) {
    const url = new URL(req.url, "http://x");
    const p = Object.fromEntries(url.searchParams);
    if (req.method === "POST") {
      Object.assign(p, Object.fromEntries(new URLSearchParams(await readBody(req))));
    }
    const tenantId = p.Shp_t || "";
    checkTenantId(tenantId);
    const invId = String(p.InvId || "");
    if (!/^\d{1,12}$/.test(invId)) throw new HttpError(400, "bad InvId");
    const { creds } = await venueSettings(tenantId);
    if (!creds || creds.provider !== "robokassa") throw new HttpError(403, "bad signature");
    const expected = robokassaSig(creds.hash, [String(p.OutSum || ""), invId, creds.password2, `Shp_t=${tenantId}`]);
    const given = String(p.SignatureValue || "").toLowerCase();
    if (given.length !== expected.length || !crypto.timingSafeEqual(Buffer.from(given), Buffer.from(expected))) {
      throw new HttpError(403, "bad signature");
    }
    const snap = await tenantRef(tenantId).collection("guestPayments")
      .where("providerId", "==", invId).limit(5).get();
    const doc = snap.docs.find((d) => d.data().provider === "robokassa");
    const kassa = (await tenantRef(tenantId).collection("kassaPayments")
      .where("providerId", "==", invId).limit(5).get()).docs.find((d) => d.data().provider === "robokassa");
    // Подпись паролем №2 — только допуск: «оплачено» подтверждает сама Робокасса.
    const found = doc || kassa;
    if (found && Number(p.OutSum) < (Number(found.data().amount) || 0) * 0.9) {
      console.warn(`guest-pay: Робокасса, счёт ${invId}: сумма ${p.OutSum} меньше счёта`);
    } else if (found && await bankSaysPaid(creds, invId, expectOf(tenantId, found.data()))) {
      if (doc) await markPaid(tenantId, doc.id);
      if (kassa) await kassaSettle(tenantId, kassa.id, "paid");
    }
    res.writeHead(200, { "Content-Type": "text/plain" });
    res.end(`OK${invId}`);
  }

  /** Куда банк возвращает гостя после оплаты: просто «вернитесь в приложение». */
  async function handleDone(req, res) {
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
    res.end(`<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Оплата</title><style>body{font-family:system-ui,sans-serif;background:#111;color:#eee;display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0;padding:24px;text-align:center}main{max-width:420px}h1{font-size:22px}p{color:#aaa;line-height:1.5}</style></head>
<body><main><h1>Готово</h1><p>Вернитесь в приложение заведения — статус оплаты обновится сам через несколько секунд.</p><p>Если оплата не прошла, там же можно оплатить заново.</p></main></body></html>`);
  }

  /** Страница «оплаты» в демо-заведении: денег нет, платёж уже отмечен. */
  async function handleDemoPage(req, res) {
    const a = Number(new URL(req.url, "http://x").searchParams.get("a")) || 0;
    const sum = a > 0 ? `${a.toLocaleString("ru-RU")} ₽` : "";
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
    res.end(`<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Демо-оплата</title><style>body{font-family:system-ui,sans-serif;background:#111;color:#eee;display:flex;min-height:100vh;align-items:center;justify-content:center;margin:0;padding:24px;text-align:center}main{max-width:420px}h1{font-size:22px}p{color:#aaa;line-height:1.5}b{color:#eee}</style></head>
<body><main><h1>Оплачено ${sum}</h1><p>Это демо-заведение: деньги не списываются, банк не участвует. В настоящем заведении здесь откроется страница его банка — карта, СБП или T-Pay.</p><p><b>Вернитесь в приложение</b> — статус заказа уже «Оплачено», а касса получила уведомление.</p></main></body></html>`);
  }

  /**
   * Проверка реквизитов без денег: запрос статуса несуществующего платежа
   * (банк отвечает «не найден» на верные реквизиты и «доступ запрещён» на
   * неверные). У Т-Банка подпись проверяет только Init — заводим платёж
   * на 1 ₽ и сразу отменяем.
   */
  async function checkCreds(c) {
    const bank = bankName(c);
    const contour = c.test && HAS_TEST.has(c.provider) ? " (тестовый контур)" : "";
    switch (c.provider) {
      case "tinkoff":
      case "tinkoff_form": {
        try {
          const init = await tbank(c, "Init", { Amount: 100, OrderId: `check${Date.now().toString(36)}`, Description: "Проверка подключения" });
          await tbank(c, "Cancel", { PaymentId: String(init.PaymentId) }).catch(() => {});
          return { ok: true, message: `${bank} принял реквизиты` };
        } catch (e) {
          // Банк молчит — это не отказ: кнопку оплаты у гостей не гасим.
          if (e.down) throw e;
          return { ok: false, message: e.message || `${bank} отклонил реквизиты` };
        }
      }
      case "robokassa": {
        const q = new URLSearchParams({ MerchantLogin: c.login, InvoiceID: "1", Signature: robokassaSig(c.hash, [c.login, "1", c.password2]) });
        const r = await call(`${ROBOKASSA_STATE_URL}?${q.toString()}`, {}, bank);
        const code = xmlCode(r.text, "Result");
        if (code === 0 || code === 3) return { ok: true, message: "Робокасса приняла идентификатор и пароль №2. Пароль №1 проверится при первой оплате" };
        if (code === 1) return { ok: false, message: "Робокасса: неверный пароль №2 или алгоритм подписи (по умолчанию MD5)" };
        if (code === 2) return { ok: false, message: "Робокасса: магазин с таким идентификатором не найден или не активирован" };
        return { ok: false, message: `Робокасса ответила кодом ${code ?? "?"}` };
      }
      case "sber":
      case "alfa":
      case "vtb":
      case "mts":
      case "rbs_custom": {
        let data;
        try {
          data = await rbs(c, "getOrderStatusExtended.do", { orderId: "00000000-0000-0000-0000-000000000000" });
        } catch (e) {
          if (c.provider !== "rbs_custom") throw e;
          return { ok: false, message: `${bank} не отвечает по этому адресу — проверьте адрес API у банка` };
        }
        if (String(data.errorCode) === "5") return { ok: false, message: `${bank}: неверный логин или пароль API${contour ? " тестового контура" : ""}` };
        // Чужой сервер ответил не как шлюз RBS — не считаем это подтверждением.
        if (c.provider === "rbs_custom" && data.errorCode === undefined && data.orderStatus === undefined) {
          return { ok: false, message: `${bank}: по этому адресу не платёжный шлюз RBS — уточните адрес API у банка` };
        }
        return { ok: true, message: `${bank} принял логин и пароль${contour}` };
      }
      case "raiffeisen": {
        // Регистрация QR проверяет ID партнёра СБП, статус — секретный ключ.
        let qr;
        try {
          qr = await raifRegister(c, { amount: 1, orderId: `check${Date.now().toString(36)}`, description: "Проверка подключения", ttlMs: 2 * 60 * 1000 });
        } catch (e) {
          if (e.down) throw e;
          return { ok: false, message: e.message || `${bank} отклонил ID партнёра СБП` };
        }
        const { status } = await raif(c, "GET", `/sbp/v1/qr/${encodeURIComponent(qr.qrId)}/payment-info`);
        await raif(c, "DELETE", `/sbp/v2/qrs/${encodeURIComponent(qr.qrId)}`).catch(() => {});
        if (status === 401 || status === 403) return { ok: false, message: `${bank}: неверный секретный ключ${contour ? " тестового контура" : ""}` };
        if (status !== 200) return { ok: false, message: `${bank} ответил кодом ${status} — попробуйте ещё раз через минуту` };
        return { ok: true, message: `${bank} принял ID партнёра СБП и секретный ключ${contour}` };
      }
    }
    return { ok: false, message: "Банк не выбран" };
  }

  /**
   * Статус для строки в «Интеграциях»: спросить банк, ничего не меняя. Т-Банк
   * и Райффайзен проверяют ключ только заведённым платежом — их не трогаем и
   * отвечаем, подтверждал ли банк эти реквизиты раньше.
   */
  async function peekCreds(t, creds) {
    if (!creds) return { ok: false, message: "Реквизиты банка не заполнены" };
    const was = String(((await t.collection("settings").doc("integrations").get()).data() || {}).onlinePayVerified || "");
    const same = was !== "" && was === credsPrint(creds);
    if (["tinkoff", "tinkoff_form", "raiffeisen"].includes(creds.provider)) {
      return same ? { ok: true, message: "Банк подтвердил реквизиты" } : { ok: false, message: "Реквизиты ещё не проверены банком" };
    }
    try {
      const r = await checkCreds(creds);
      return r.ok && !same ? { ok: false, message: "Реквизиты новые: нажмите «Проверить подключение»" } : r;
    } catch (e) {
      return { ok: false, down: true, message: e.message };
    }
  }

  async function handleCheck(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, peek } = await parseJsonBody(req);
    checkTenantId(tenantId);
    await requireTenantRole(tenantId, decoded.uid, ["owner", "admin", "manager", "employee"]);
    const { enabled, creds, seller } = await venueSettings(tenantId);
    const t = tenantRef(tenantId);
    if (peek === true) return sendJson(res, 200, { ...(await peekCreds(t, creds)), enabled, sellerReady: seller });
    const publish = (provider, print) => Promise.all([
      t.collection("settings").doc("integrations").set({ onlinePayVerified: print }, { merge: true }),
      // Гостю — только id банка: по нему приложение показывает кнопку оплаты.
      t.collection("meta").doc("venueProfile").set({ onlinePay: provider }, { merge: true }),
    ]);
    if (!creds) {
      await publish("", "");
      return sendJson(res, 200, { ok: false, enabled, sellerReady: seller, message: "Заполните реквизиты банка и сохраните" });
    }
    const r = await checkCreds(creds);
    // Кнопка оплаты у гостей — только с реквизитами, которые банк подтвердил.
    const before = String(((await t.collection("settings").doc("integrations").get()).data() || {}).onlinePayVerified || "");
    await publish(r.ok ? creds.provider : "", r.ok ? credsPrint(creds) : "");
    // Новые реквизиты подтверждены — владельцу сигнал: подменить счёт заведения
    // на свой (сотрудником или с украденной кассы) молча не получится.
    if (r.ok && before && before !== credsPrint(creds) && typeof onCredsChanged === "function") {
      Promise.resolve(onCredsChanged(tenantId, decoded.uid, creds.provider)).catch(() => {});
    }
    sendJson(res, 200, { ...r, enabled, sellerReady: seller });
  }

  // ------------------------------------------------------------ касса

  /*
   * QR на экране кассы через тот же банк, что и онлайн-оплата гостей:
   * гость у стойки сканирует код телефоном и платит (СБП или страница
   * банка). Касса работает с ним как с терминалом — итог идёт в оплату
   * счёта, поэтому в счёт (guestPaidTotal) платёж не пишется: иначе сумма
   * засчиталась бы дважды. Платежи — в kassaPayments, пишет только шлюз.
   */
  const KASSA_TTL_MS = 5 * 60 * 1000;
  // Пока окно с QR открыто, касса сама спрашивает статус; фоновая
  // проверка берётся за платёж только после этого запаса.
  const KASSA_GRACE_MS = KASSA_TTL_MS + 3 * 60 * 1000;
  const STAFF = ["owner", "admin", "manager", "employee"];
  const kassaRef = (tenantId, id) => tenantRef(tenantId).collection("kassaPayments").doc(id);

  function checkPaymentId(id) {
    if (typeof id !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(id)) throw new HttpError(400, "Не указан платёж");
  }

  /** Подключённый и проверенный банк заведения — для QR на кассе. */
  async function kassaCreds(tenantId) {
    const integ = (await tenantRef(tenantId).collection("settings").doc("integrations").get()).data() || {};
    const c = onlinePaySettings(integ);
    if (!c) throw new HttpError(409, "Банк не подключён: Настройки → Интеграции → «Онлайн-оплата гостей»");
    if (integ.onlinePayVerified !== credsPrint(c)) {
      throw new HttpError(409, "Банк ещё не подтвердил реквизиты: Интеграции → «Сохранить и проверить подключение»");
    }
    return c;
  }

  /** Итог платежа на кассе — один раз; «пришло после закрытия окна» — персоналу. */
  async function kassaSettle(tenantId, id, status) {
    const ref = kassaRef(tenantId, id);
    let late = null;
    await db().runTransaction(async (tx) => {
      const p = (await tx.get(ref)).data();
      if (!p || ["paid", "paid_late", "refunding", "refunded"].includes(p.status)) return;
      const now = admin.firestore.Timestamp.now();
      if (status === "paid" && p.status !== "pending") {
        tx.update(ref, { status: "paid_late", paidAt: now });
        late = { amount: p.amount, provider: p.provider, now };
        return;
      }
      if (status === "paid") tx.update(ref, { status: "paid", paidAt: now });
      else if (p.status === "pending") tx.update(ref, { status });
    });
    if (late) {
      await tenantRef(tenantId).collection("waiterCalls").add({
        tableId: "",
        tableName: "Касса",
        sessionId: "",
        clientUid: "",
        guestName: "",
        type: "paid",
        comment: `Оплата по QR на кассе пришла после закрытия окна: ${late.amount} ₽ (${PROVIDERS[late.provider] || "банк"}) — найдите гостя и пробейте чек или верните деньги в кабинете банка`,
        status: "new",
        createdAt: late.now,
      });
    }
    // После отказа банк ещё спрашиваем (sweepKassa): гость мог заплатить с
    // другой карты на той же странице.
    if (status === "paid") await pendingCol().doc(`${tenantId}__${id}`).delete().catch(() => {});
  }

  async function handleKassaStart(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, amount, sessionId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    await requireTenantRole(tenantId, decoded.uid, STAFF);
    const sum = round2(Number(amount));
    if (!Number.isFinite(sum) || sum < 1 || sum > 1000000) throw new HttpError(400, "Сумма — от 1 до 1 000 000 ₽");
    const c = await kassaCreds(tenantId);
    const orderId = `k${Date.now().toString(36)}${crypto.randomBytes(4).toString("hex")}`;
    const made = await createPayment(c, { tenantId, amount: sum, orderId, description: "Оплата на кассе", ttlMs: KASSA_TTL_MS });
    const paymentId = made.docId || `k_${orderId}`;
    const now = admin.firestore.Timestamp.now();
    await kassaRef(tenantId, paymentId).set({
      // По номеру счёта оплату можно вернуть с кассы (handleRefund).
      ...(typeof sessionId === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(sessionId) ? { sessionId } : {}),
      amount: sum,
      orderId,
      provider: c.provider,
      providerId: made.providerId,
      url: made.url,
      test: HAS_TEST.has(c.provider) && c.test === true,
      status: "pending",
      createdBy: decoded.uid,
      createdAt: now,
    });
    await pendingCol().doc(`${tenantId}__${paymentId}`).set({ tenantId, paymentId, kind: "kassa", createdAt: now });
    pendingMaybe = true;
    sendJson(res, 200, {
      paymentId,
      url: made.url,
      amount: sum,
      provider: c.provider,
      bank: bankName(c),
      sbp: SBP_ONLY.has(c.provider),
      test: HAS_TEST.has(c.provider) && c.test === true,
      ttlSec: KASSA_TTL_MS / 1000,
    });
  }

  /** Статус в банке для платежа на кассе. → 'paid' | 'failed' | 'pending'. */
  async function kassaResolve(tenantId, id, p) {
    const c = onlinePaySettings((await tenantRef(tenantId).collection("settings").doc("integrations").get()).data());
    if (!c || c.provider !== p.provider) return "pending";
    const st = await bankStatus(c, p.providerId, expectOf(tenantId, p));
    if (st !== "pending") await kassaSettle(tenantId, id, st);
    return st;
  }

  async function kassaLoad(req) {
    const decoded = await verifyAuth(req);
    const { tenantId, paymentId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    checkPaymentId(paymentId);
    await requireTenantRole(tenantId, decoded.uid, STAFF);
    const p = (await kassaRef(tenantId, paymentId).get()).data();
    if (!p) throw new HttpError(404, "Платёж не найден");
    return { tenantId, paymentId, p };
  }

  const kassaFinal = (s) => (s === "paid" || s === "paid_late" || s === "refunding" || s === "refunded" ? "paid" : "failed");

  async function handleKassaStatus(req, res) {
    const { tenantId, paymentId, p } = await kassaLoad(req);
    if (p.status !== "pending") return sendJson(res, 200, { status: kassaFinal(p.status) });
    const st = await kassaResolve(tenantId, paymentId, p).catch(() => "pending");
    sendJson(res, 200, { status: st });
  }

  /**
   * Кассир закрыл окно с QR (или оно истекло): сперва — не успел ли гость
   * заплатить; нет — отменяем платёж в банке. Если деньги всё же придут,
   * фоновая проверка позовёт персонал.
   */
  async function handleKassaCancel(req, res) {
    const { tenantId, paymentId, p } = await kassaLoad(req);
    if (p.status !== "pending") return sendJson(res, 200, { status: kassaFinal(p.status) });
    const c = onlinePaySettings((await tenantRef(tenantId).collection("settings").doc("integrations").get()).data());
    if (c && c.provider === p.provider) {
      if (await bankStatus(c, p.providerId, expectOf(tenantId, p)).catch(() => "pending") === "paid") {
        await kassaSettle(tenantId, paymentId, "paid");
        return sendJson(res, 200, { status: "paid" });
      }
      await cancelPayment(c, p.providerId);
      if (await bankStatus(c, p.providerId, expectOf(tenantId, p)).catch(() => "pending") === "paid") {
        await kassaSettle(tenantId, paymentId, "paid");
        return sendJson(res, 200, { status: "paid" });
      }
    }
    await db().runTransaction(async (tx) => {
      const cur = (await tx.get(kassaRef(tenantId, paymentId))).data();
      if (cur && cur.status === "pending") tx.update(kassaRef(tenantId, paymentId), { status: "cancelled", cancelledAt: admin.firestore.Timestamp.now() });
    });
    const now = (await kassaRef(tenantId, paymentId).get()).data();
    sendJson(res, 200, { status: now && now.status === "paid" ? "paid" : "cancelled" });
  }

  /** Фоновая проверка платежа на кассе: брошенное окно, деньги пришли позже. */
  async function sweepKassa(tenantId, paymentId, createdAt) {
    const p = (await kassaRef(tenantId, paymentId).get()).data();
    if (!p || ["paid", "paid_late", "expired", "refunding", "refunded"].includes(p.status)) {
      await pendingCol().doc(`${tenantId}__${paymentId}`).delete().catch(() => {});
      return;
    }
    const age = Date.now() - (createdAt?.toMillis?.() || 0);
    if (p.status === "pending" && age < KASSA_GRACE_MS) return;
    // Окно уже закрыто (или касса пропала) — дальше это «отменённый» платёж.
    if (p.status === "pending") {
      await kassaRef(tenantId, paymentId).update({ status: "cancelled", cancelledAt: admin.firestore.Timestamp.now() });
      p.status = "cancelled";
    }
    const st = await kassaResolve(tenantId, paymentId, p);
    if (st !== "paid" && age > PENDING_TTL_MS) {
      if (p.status !== "failed") await kassaRef(tenantId, paymentId).update({ status: "expired" });
      await pendingCol().doc(`${tenantId}__${paymentId}`).delete().catch(() => {});
    }
  }

  // ------------------------------------------------------------ фон

  /** Раз в минуту — платежи, о которых банк ещё не сообщил (гость мог закрыть приложение). */
  let sweeping = false;
  async function sweep() {
    // Медленный банк растягивает проход дольше минуты — второй не запускаем.
    if (sweeping) return;
    sweeping = true;
    try {
      await sweepOnce();
    } finally {
      sweeping = false;
    }
  }

  async function sweepOnce() {
    // Ожидающих оплат не было и новых не появилось — базу не читаем каждую
    // минуту (лимит Firebase); раз в 10 минут проверяем всё равно.
    if (!pendingMaybe && Date.now() - pendingCheckedAt < 10 * 60 * 1000) return;
    pendingCheckedAt = Date.now();
    const snap = await pendingCol().limit(200).get();
    pendingMaybe = !snap.empty;
    for (const d of snap.docs) {
      const { tenantId, paymentId, createdAt, kind } = d.data();
      const age = Date.now() - (createdAt?.toMillis?.() || 0);
      try {
        if (kind === "kassa") {
          await sweepKassa(tenantId, paymentId, createdAt);
          continue;
        }
        const ref = tenantRef(tenantId).collection("guestPayments").doc(paymentId);
        const p = (await ref.get()).data();
        if (!p || p.status === "paid") {
          await d.ref.delete();
          continue;
        }
        const st = await resolvePayment(tenantId, paymentId, p);
        if (st !== "paid" && age > PENDING_TTL_MS) await markFailed(tenantId, paymentId, "expired", { final: true });
      } catch (e) {
        console.error(`guest-pay sweep (${tenantId}/${paymentId}):`, e.message || e);
        // Заведение удалили или сняли ключи банка — запись падала бы
        // вечно и занимала место в выборке из 200. Сутки пытаемся, потом
        // убираем из очереди (сам платёж остаётся в истории как был).
        if (age > 24 * 3600 * 1000) await d.ref.delete().catch(() => {});
      }
    }
  }

  function startSweeper() {
    setInterval(() => sweep().catch((e) => console.error("guest-pay sweep:", e.message || e)), 60 * 1000);
  }

  return {
    handleStart, handleStatus, handleNotify, handleRobokassaResult, handleDone, handleDemoPage, handleCheck,
    handleKassaStart, handleKassaStatus, handleKassaCancel,
    courierPayStart, courierPayStatus, handleBookingStart,
    billInfo, billPayStart, billPayStatus, billPayCancel, handleRefund,
    markPaid, sweep, startSweeper, createPayment, bankStatus, cancelPayment, checkCreds,
  };
}

module.exports = {
  createGuestPay, robokassaMismatch, tbankToken, tokenValid, sessionBill, amountDue, onlinePaySettings, robokassaSig, xmlCode, bookingPrepayDue,
  sellerReady, credsPrint, rbsCustomUrl, privateIp, moscowIso,
  PROVIDERS, RBS_URLS, RBS_ALT, RAIF_URLS, SBP_ONLY, BankUnreachable,
};
