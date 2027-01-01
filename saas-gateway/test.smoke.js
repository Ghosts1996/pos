"use strict";

// Проверка валидации без Firestore и GitHub: плохие запросы должны
// отклоняться до обращения к ним, поэтому тесты идут без секретов.

process.env.PORT = "8099";
// Своя база и свой вход во временной папке (как на боевом сервере, без Firebase).
{
  const os = require("os"), fs = require("fs"), path = require("path");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "smoke-"));
  process.env.DATA_BACKEND = process.env.DATA_BACKEND || "local";
  process.env.DATA_DB_FILE = process.env.DATA_DB_FILE || path.join(dir, "data.sqlite");
  process.env.SUPPORT_DB_FILE = process.env.SUPPORT_DB_FILE || path.join(dir, "support-db.json");
  process.env.AUTH_DB_FILE = process.env.AUTH_DB_FILE || path.join(dir, "auth-db.json");
}
const server = require("./server.js");
const http = require("http");

let passed = 0;
let failed = 0;

function request(method, path, { headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const data = body !== undefined ? JSON.stringify(body) : undefined;
    const req = http.request(
      { hostname: "127.0.0.1", port: 8099, path, method, headers: { "Content-Type": "application/json", ...headers } },
      (res) => {
        let raw = "";
        res.on("data", (c) => (raw += c));
        res.on("end", () => {
          let json = null;
          try {
            json = JSON.parse(raw);
          } catch (_) {}
          resolve({ status: res.statusCode, json, headers: res.headers });
        });
      }
    );
    req.on("error", reject);
    if (data) req.write(data);
    req.end();
  });
}

function check(name, cond) {
  if (cond) {
    passed++;
  } else {
    failed++;
    console.error(`FAIL: ${name}`);
  }
}

async function main() {
  await new Promise((r) => setTimeout(r, 200)); // дать серверу подняться

  for (const path of ["/tenantStaticData?tenantId=t1", "/publicMenu?tenantId=t1"]) {
    const r = await request("GET", path);
    check(`GET ${path} без токена -> 401`, r.status === 401);
  }
  {
    const { guestMenu } = require("./tenant-cache");
    const m = guestMenu({
      menuItems: [{ id: "a", name: "Латте", price: 200, costPrice: 40, components: [{ id: "milk" }], staffBonus: 5, inventoryItemId: "s1" }, { id: "b", name: "Раф", available: false }],
      menuCategories: [{ id: "c2", name: "Чай", order: 2 }, { id: "c1", name: "Кофе", order: 1, secret: 1 }],
    });
    check("меню гостя: только доступные блюда", m.menuItems.length === 1 && m.menuItems[0].name === "Латте");
    check("меню гостя: без себестоимости, рецепта, склада и премий", !["costPrice", "components", "staffBonus", "inventoryItemId"].some((k) => k in m.menuItems[0]));
    check("меню гостя: категории по порядку, без лишних полей", m.menuCategories[0].name === "Кофе" && !("secret" in m.menuCategories[0]));
  }
  {
    const q = server.isQuotaExhausted;
    check("квота Firestore: код 8", q({ code: 8, message: "8 RESOURCE_EXHAUSTED: Quota exceeded." }));
    check("квота Firestore: только текст", q(new Error("Quota exceeded.")));
    check("не квота: другая ошибка", !q(new Error("boom")) && !q({ code: 7 }) && !q(null));
  }

  {
    const r = await request("GET", "/health");
    check("GET /health -> 200 ok:true", r.status === 200 && r.json?.ok === true);
    check("/health про обновление касс: только состояние и процент",
      JSON.stringify(Object.keys(r.json.schema.apps)) === '["state","percent"]');
    check("ответы API: nosniff, no-referrer, только https, без кэша",
      r.headers["x-content-type-options"] === "nosniff" && r.headers["referrer-policy"] === "no-referrer"
      && /max-age=\d+/.test(r.headers["strict-transport-security"] || "") && r.headers["cache-control"] === "no-store");
  }
  {
    // Тарифы для сайта и llms.txt: открыто, без служебных полей.
    const r = await request("GET", "/publicPlans");
    const plans = r.json?.plans;
    check("GET /publicPlans -> 200, список тарифов", r.status === 200 && Array.isArray(plans));
    check("/publicPlans: кэш 5 минут сохраняется", r.headers["cache-control"] === "public, max-age=300");
    check("/publicPlans: только продаваемые и без служебных полей",
      (plans || []).every((p) => Number(p.priceRub) > 0 && p.archived === undefined && p.robokassa === undefined && Object.keys(p).every((k) => !/secret|token|password/i.test(k))));
  }
  {
    const r = await request("GET", "/createTenant");
    check("GET /createTenant -> 405 (не POST)", r.status === 405);
  }
  {
    const r = await request("OPTIONS", "/createTenant");
    check("OPTIONS -> 200 (CORS preflight)", r.status === 200);
  }
  {
    const r = await request("POST", "/unknown-route", { body: {} });
    check("POST /unknown-route -> 404", r.status === 404);
  }
  {
    const r = await request("POST", "/createTenant", { body: { name: "Тест", slug: "test" } });
    check("POST /createTenant без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/createBuildJob", { body: { tenantId: "x" } });
    check("POST /createBuildJob без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/cancelSubscription", { body: { tenantId: "x" } });
    check("POST /cancelSubscription без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/resumeSubscription", { body: { tenantId: "x" } });
    check("POST /resumeSubscription без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/createCheckoutSession", { body: { tenantId: "x", planId: "start" } });
    check("POST /createCheckoutSession без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/uploadBrandingLogo?tenantId=x", { body: {} });
    check("POST /uploadBrandingLogo без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/recalculateUsage", { body: {} });
    check("POST /recalculateUsage без токена -> 401", r.status === 401);
  }
  {
    const r = await request("POST", "/grantBonusPeriod", { body: { tenantId: "x", days: 7 } });
    check("POST /grantBonusPeriod без токена -> 401", r.status === 401);
  }
  {
    // ЮKassa больше не принимается — её адреса уведомлений нет.
    const r = await request("POST", "/billingWebhook", { body: { object: { id: "x" } } });
    check("POST /billingWebhook (ЮKassa убрана) -> 404", r.status === 404);
  }
  {
    // Result URL Робокассы без InvId и подписи — отказ до обращения к базе:
    // и для подписок, и для гостей (Shp_t), с любого из двух адресов.
    let r = await request("GET", "/robokassaResult?OutSum=10");
    check("GET /robokassaResult без InvId -> 400", r.status === 400);
    r = await request("GET", "/guestPayRobokassa?OutSum=10&InvId=1&Shp_t=bad%20id");
    check("GET /guestPayRobokassa с плохим Shp_t -> 400", r.status === 400);
  }
  {
    const r = await request("POST", "/completeBuildJob", {
      headers: { "x-callback-secret": "wrong-secret" },
      body: { jobId: "x", status: "success" },
    });
    check("POST /completeBuildJob с неверным секретом -> 403", r.status === 403);
  }
  {
    // Автообновление: из GitHub — только с общим секретом, из панели —
    // только администратору платформы (без входа — 401).
    const r1 = await request("POST", "/rolloutApps", {
      headers: { "x-callback-secret": "wrong-secret" },
      body: { sha: "abcdef1" },
    });
    check("POST /rolloutApps с неверным секретом -> 403", r1.status === 403);
    const r2 = await request("POST", "/rolloutApps", { body: {} });
    check("POST /rolloutApps без входа -> 401", r2.status === 401);
    // Обычный push во время срочной раскатки не откладывает её на ночь.
    const T = (ms) => ({ toMillis: () => ms });
    const now = Date.UTC(2026, 11, 13, 21, 0);
    const urgent = { state: "waiting", requestedBy: "github-now", startAfter: T(now - 60000) };
    const a = server.rolloutStartAt("github", now, urgent);
    check("срочная раскатка + обычный push -> через 5 минут, не ночью", a.at === now + 5 * 60000 && a.by === "github-now");
    const b = server.rolloutStartAt("github", now, { state: "waiting", requestedBy: "github", startAfter: T(server.nextRolloutNight(now)) });
    check("обычная раскатка остаётся ночной", b.at === server.nextRolloutNight(now) && b.by === "github");
    const c = server.rolloutStartAt("github", now, { state: "done", requestedBy: "github-now", startAfter: T(now - 60000) });
    check("после законченной раскатки обычный push — ночью", c.at === server.nextRolloutNight(now));
    const d = server.rolloutStartAt("github-now", now, null);
    const done = { sha: "v1", state: "done", requestedBy: "github-now" };
    check("счёт обновлённых касс: новая версия ждёт ночи — считаем прежнюю",
      server.doneRollout(done) === done && server.doneRollout(null) === null && server.doneRollout({ sha: "v2", state: "waiting" }) === null
      && JSON.stringify(server.doneRollout({ sha: "v2", state: "waiting", lastDone: { sha: "v1", requestedBy: "github-now" }, reachTold: "v1" }))
        === JSON.stringify({ sha: "v1", requestedBy: "github-now", state: "done", reachTold: "v1" }));
    check("срочная — через 5 минут", d.at === now + 5 * 60000);
    const job = (tenantId, platform) => ({ tenantId, platform });
    const w = server.rolloutFailures([job("a", "windows"), job("b", "windows")]);
    check("упала только касса для Windows у двоих -> Android обновляем дальше", !w.broken && w.noWindows && w.failedTenants.size === 2);
    const x = server.rolloutFailures([job("a", "android"), job("b", "windows")]);
    check("по одной упавшей сборке -> раскатка идёт", !x.broken && !x.noWindows);
    const y = server.rolloutFailures([job("a", "android"), job("a", "android"), job("b", "android")]);
    check("Android упал у двоих -> стоп", !!y.broken && !y.noWindows);
  }
  {
    // Робокасса: Result URL без параметров — 400 до обращения к базе,
    // возврат без номера счёта — в личный кабинет.
    const r1 = await request("POST", "/robokassaResult", { headers: { "Content-Type": "application/x-www-form-urlencoded" } });
    check("POST /robokassaResult без параметров -> 400", r1.status === 400);
    const r2 = await request("GET", "/robokassaSuccess");
    check("GET /robokassaSuccess без счёта -> 302", r2.status === 302);
  }
  {
    // Счета для ИП и организаций: без входа — 401 до обращения к базе.
    for (const path of ["/createBankInvoice", "/markBankInvoicePaid", "/markBankInvoiceReceipt", "/cancelBankInvoice"]) {
      const r = await request("POST", path, { body: { id: "1" } });
      check(`POST ${path} без входа -> 401`, r.status === 401);
    }
    // Контрольные цифры ИНН (10 — организация, 12 — ИП).
    check("ИНН 7707083893 верный", server.innValid("7707083893") === true);
    check("ИНН 7707083894 с ошибкой", server.innValid("7707083894") === false);
    check("ИНН ИП 500100732259 верный", server.innValid("500100732259") === true);
    check("ИНН ИП 500100732258 с ошибкой", server.innValid("500100732258") === false);
    check("ИНН из 11 цифр неверный", server.innValid("77070838931") === false);
    // Чек при расчётах с ИП/организациями — до 9-го числа следующего месяца (по Москве).
    check("срок чека: 29.09 -> 09.10", server.receiptDeadline(Date.UTC(2026, 8, 29, 10)) === "2026-10-09");
    check("срок чека: 30.09 23:00 МСК -> 09.10", server.receiptDeadline(Date.UTC(2026, 8, 30, 20)) === "2026-10-09");
    check("срок чека: 01.10 01:00 МСК -> 09.11", server.receiptDeadline(Date.UTC(2026, 8, 30, 22)) === "2026-11-09");
    check("срок чека: декабрь -> 09.01 следующего года", server.receiptDeadline(Date.UTC(2026, 11, 15)) === "2027-01-09");
  }
  {
    // Восстановление входа гостя: без uid и ключа — 400 до обращения к базе.
    const r = await request("POST", "/restoreGuestSession", { body: "{}", headers: { "Content-Type": "application/json" } });
    check("POST /restoreGuestSession без ключа -> 400", r.status === 400);
  }
  {
    // Проверка обновлений: касса — только участнику заведения, гостю — без
    // входа, но с корректными полями (всё отваливается до Firestore).
    const r = await request("POST", "/appUpdate", { body: { tenantId: "t1", app: "pos", platform: "android", current: 5 } });
    check("POST /appUpdate кассы без токена -> 401", r.status === 401);
  }
  for (const [name, body] of [
    ["без tenantId", { app: "guest", current: 1 }],
    ["с tenantId-путём", { tenantId: "../x", app: "guest", current: 1 }],
    ["с неизвестным app", { tenantId: "t1", app: "admin", current: 1 }],
    ["гостевое под Windows", { tenantId: "t1", app: "guest", platform: "windows", current: 1 }],
    ["с неизвестной платформой", { tenantId: "t1", app: "pos", platform: "ios", current: 1 }],
    ["без номера сборки", { tenantId: "t1", app: "guest" }],
    ["с дробным номером сборки", { tenantId: "t1", app: "guest", current: 1.5 }],
  ]) {
    const r = await request("POST", "/appUpdate", { body });
    check(`POST /appUpdate ${name} -> 400`, r.status === 400);
  }
  {
    const r = await request("POST", "/resolveTenantBySlug", { body: { slug: "Some Bad Slug!" } });
    check("POST /resolveTenantBySlug с недопустимым slug -> 400", r.status === 400);
  }
  {
    const r = await request("POST", "/resolveTenantBySlug", { body: { slug: "admin" } });
    check("POST /resolveTenantBySlug с зарезервированным slug -> 400", r.status === 400);
  }
  {
    // Первые 5 (DEMO_RATE_LIMIT_MAX) запросов падают на попытке достучаться
    // до Firestore без настоящих credentials (500) — это ожидаемо в
    // smoke-тесте; 6-й должен упереться в лимит частоты раньше, чем в
    // Firestore, и вернуть 429.
    let lastStatus = 0;
    for (let i = 0; i < 6; i++) {
      const r = await request("POST", "/createDemoTenant", { body: {} });
      lastStatus = r.status;
    }
    check("POST /createDemoTenant: 6-й подряд запрос -> 429 (rate limit)", lastStatus === 429);
  }
  {
    // Лимит считается по НАСТОЯЩЕМУ IP (X-Real-IP от nginx / хвост
    // X-Forwarded-For), а не по первому элементу X-Forwarded-For, который
    // присылает сам клиент: подмена заголовка лимит не сбрасывает.
    // За nginx заголовок выглядит как «подделка клиента, настоящий IP».
    const r = await request("POST", "/createDemoTenant", { body: {}, headers: { "X-Forwarded-For": "203.0.113.77, 127.0.0.1" } });
    check("POST /createDemoTenant: поддельный X-Forwarded-For не обходит лимит -> 429", r.status === 429);
  }
  for (const path of ["/grantSuperAdmin", "/revokeSuperAdmin", "/revokeAdminSessions", "/recordAdminLogin", "/overrideSubscription", "/savePlan", "/deletePlan", "/securityStatus", "/runCertificateCheck", "/runBackup", "/downloadBackup", "/reprovisionDomain", "/blockEntry", "/unblockEntry", "/securityDevices", "/disableDevice", "/enableDevice", "/removeDevice", "/restoreDevice", "/deviceIdentify", "/purgeDevice", "/aiKeyProbe", "/aiProxy", "/createDataRequest", "/requestGuestDataDeletion", "/resolveDataRequest", "/findGuest", "/anonymizeGuest", "/deleteGuestData", "/registerGuestRecovery", "/uploadMenuImage?tenantId=x&folder=items&entityId=y", "/savePlatformLegal", "/supportUpload?ticketId=x", "/supportSend", "/supportBotPurgeForeign", "/supportCabinetMessages", "/supportTicketList", "/supportTicketMessages", "/supportTicketStatus", "/supportAdminTickets", "/supportAdminSend", "/supportKnowledge", "/partnerMe", "/partnerAcceptTerms", "/partnerInvite", "/partnerDashboard", "/partnerTgLink", "/partnerAdminList", "/partnerAdminPartner", "/partnerAdminSave", "/partnerAdminSettings", "/partnerAdminPayout", "/partnerAdminReverse", "/partnerAdminBot", "/partnerAdminContract", "/invalidateTenantCache", "/recordImportConsent", "/convertChainToSingle", "/apiKeys", "/guestAdsConsent", "/guestSegments", "/guestCampaign"]) {
    const r = await request("POST", path, { body: {} });
    check(`POST ${path} без токена -> 401`, r.status === 401);
  }
  {
    const r = await request("GET", "/supportFile?t=x&f=y");
    check("GET /supportFile без токена -> 401 (вложения поддержки не открыты всем)", r.status === 401);
  }

  {
    // Письма входа: неизвестный тип и кривой адрес отсекаются сразу; без
    // SMTP сервис отвечает 503 — консоль тогда отправляет письмо через Firebase.
    let r = await request("POST", "/sendAuthEmail", { body: { type: "spam", email: "a@b.ru" } });
    check("POST /sendAuthEmail: неизвестный тип -> 400", r.status === 400);
    r = await request("POST", "/sendAuthEmail", { body: { type: "signIn", email: "не почта" } });
    check("POST /sendAuthEmail: кривой адрес -> 400", r.status === 400);
    r = await request("POST", "/sendAuthEmail", { body: { type: "signIn", email: "owner@example.ru" } });
    check("POST /sendAuthEmail: без SMTP -> 503", r.status === 503);
  }

  {
    // Оплата со стола: без входа — 401, уведомление без заведения — 400.
    let r = await request("POST", "/guestPayStart", { body: { tenantId: "t1", sessionId: "s1" } });
    check("POST /guestPayStart: без токена -> 401", r.status === 401);
    r = await request("POST", "/guestPayNotify", { body: {} });
    check("POST /guestPayNotify: без заведения -> 400", r.status === 400);
    const gp = require("./guest-pay.js");
    check("guest-pay: счёт со скидкой без кальяна",
      gp.sessionBill({ orderItems: [{ name: "Чай", price: 300, qty: 2 }, { name: "Кальян", price: 1500, qty: 1 }], discountPercent: 10 }) === 2040);
    check("guest-pay: к оплате = счёт + чаевые − оплачено", gp.amountDue({ bill: 2040, tips: 200, paid: 1000 }) === 1240);
    const n = { TerminalKey: "K", PaymentId: 5, Status: "CONFIRMED", Success: true, Amount: 100, Data: { a: 1 } };
    n.Token = gp.tbankToken(n, "p");
    check("guest-pay: подпись уведомления Т-Банка", gp.tokenValid(n, "p") && !gp.tokenValid(n, "q"));
  }

  {
    let r = await request("POST", "/telegramLinkCode", { body: { tenantId: "t1" } });
    check("POST /telegramLinkCode: без токена -> 401", r.status === 401);
    r = await request("POST", "/telegramAccess", { body: { tenantId: "t1", allowed: [{ id: 123456 }] } });
    check("POST /telegramAccess: без токена -> 401", r.status === 401);
    const tg = require("./telegram.js");
    const day = tg.lastBusinessDay(new Date("2026-10-09T07:30:00Z"), "Europe/Moscow");
    check("telegram: рабочие сутки 06:00–06:00 по местному времени",
      day.key === "2026-10-08" && day.start.toISOString() === "2026-10-08T03:00:00.000Z");
    const text = tg.buildSummary({ venueName: "Тест", label: "08.10", sessions: [
      { orderItems: [{ name: "Чай", price: 300, qty: 2 }], paymentCash: 600 },
      { closedWithoutPayment: true, orderItems: [{ name: "Чай", price: 300, qty: 1 }] },
    ], audit: [] });
    check("telegram: итоги — выручка и закрытые без оплаты", text.includes("Выручка: 600 ₽") && text.includes("закрыто без оплаты: 1"));
    const aggText = tg.buildSummary({ venueName: "Тест", label: "08.10", sessions: [
      { orderItems: [{ name: "Пицца", price: 1000, qty: 1 }], paymentAggregator: 1000, aggregatorName: "Яндекс Еда" },
      { orderItems: [{ name: "Чай", price: 300, qty: 1 }], paymentCard: 300 },
    ], audit: [] });
    check("telegram: оплата через агрегатор — отдельной строкой, не картой",
      aggText.includes("Выручка: 1\u00a0300 ₽") && aggText.includes("агрегаторы 1\u00a0000 ₽") && aggText.includes("карта 300 ₽"));
    const bankText = tg.buildSummary({ venueName: "Тест", label: "08.10", sessions: [
      { orderItems: [{ name: "Чай", price: 500, qty: 1 }], paymentTerminal: 500, terminalBank: "Сбер" },
      { orderItems: [{ name: "Кофе", price: 200, qty: 1 }], paymentTerminal: 200, terminalBank: "Т-Банк" },
    ], audit: [] });
    const plainText = tg.buildSummary({ venueName: "Тест", label: "08.10", sessions: [
      { orderItems: [{ name: "Чай", price: 500, qty: 1 }], paymentTerminal: 500 },
    ], audit: [] });
    check("telegram: терминал по банкам — для сверки; без банка строки нет",
      bankText.includes("Терминал по банкам: Сбер 500 ₽, Т-Банк 200 ₽") && !plainText.includes("Терминал по банкам"));
    {
      const docs = {
        "tenants/t1/clients/u1": { name: "Иван", phone: "79001112233", bonusBalance: 50, birthdayDay: 3, birthdayMonth: 4 },
        "tenants/t1/clients/u1/visits/v1": { total: 900 },
        "tenants/t1/phoneIndex/79001112233": { uid: "u1" },
        "tenants/t1/reservations/r1": { guestName: "Иван", phone: "79001112233", guestsCount: 2 },
        "tenants/t1/sessions/s1": { customerName: "Иван", customerPhone: "7900", deliveryAddress: "Ленина, 1", paymentCash: 900 },
        "tenants/t1/meta/venueProfile": { name: "Лаунж", phone: "74950000000" },
        "chains/c1/clients/u2": { name: "Анна", visits: 3 },
      };
      server.stripGuestPii(docs);
      check("бэкап владельца: без имён, телефонов и адресов гостей, остальное на месте",
        !("name" in docs["tenants/t1/clients/u1"]) && !("phone" in docs["tenants/t1/clients/u1"]) && docs["tenants/t1/clients/u1"].bonusBalance === 50
        && !docs["tenants/t1/phoneIndex/79001112233"] && docs["tenants/t1/clients/u1/visits/v1"].total === 900
        && !("guestName" in docs["tenants/t1/reservations/r1"]) && docs["tenants/t1/reservations/r1"].guestsCount === 2
        && !("deliveryAddress" in docs["tenants/t1/sessions/s1"]) && docs["tenants/t1/sessions/s1"].paymentCash === 900
        && docs["tenants/t1/meta/venueProfile"].phone === "74950000000" && !("name" in docs["chains/c1/clients/u2"]));
    }
    check("журнал в Firestore: от номера гостя — только хвост",
      server.maskPhone("+7 (900) 111-22-33") === "…2233" && server.maskPhone("") === null && server.maskPhone(undefined) === null);
    {
      const settings = {
        vendor: "darkapi", fallbackVendor: "gemini", vendors: { darkapi: { model: "deepseek-v4-pro" } },
        extraKeys: [
          { id: "k1", vendor: "darkapi", model: "deepseek-chat", enabled: true, hasKey: true },
          { id: "k2", vendor: "anthropic", enabled: true, hasKey: true },
          { id: "k3", vendor: "openrouter", enabled: false, hasKey: true },
          { id: "k4", vendor: "nope", enabled: true, hasKey: true },
        ],
      };
      const secrets = {
        vendors: { darkapi: { apiKey: "dk" }, gemini: { apiKey: "gk" } },
        extraKeys: { k1: { apiKey: "dk2", baseUrl: "" }, k2: { apiKey: "ak", baseUrl: "" }, k3: { apiKey: "ok" }, k4: { apiKey: "ck", baseUrl: "https://gw.example/v1/" } },
      };
      const p = server.resolveAiVendor(settings, secrets, "primary");
      const x1 = server.resolveAiVendor(settings, secrets, "extra:k1");
      const x2 = server.resolveAiVendor(settings, secrets, "extra:k2");
      const x4 = server.resolveAiVendor(settings, secrets, "extra:k4");
      check("ИИ: дополнительные ключи — свой ключ и модель у каждого, любой шлюз, выключенный не подставляется",
        p.apiKey === "dk" && p.models[0] === "deepseek-v4-pro"
        && x1.apiKey === "dk2" && x1.baseUrl === "https://darkapi.shop/v1" && x1.models[0] === "deepseek-chat"
        && x2.format === "anthropic" && x2.baseUrl === "https://api.anthropic.com/v1" && x2.apiKey === "ak"
        && server.resolveAiVendor(settings, secrets, "extra:k3") === null
        && server.resolveAiVendor(settings, secrets, "extra:zz") === null
        && x4.vendorId === "custom" && x4.baseUrl === "https://gw.example/v1");
    }
    {
      const at = (ms) => ({ toMillis: () => ms });
      const m = server.deviceMergeUpdate;
      const own = { createdAt: at(5000), deviceName: "", status: "active" };
      const old = { createdAt: at(1000), deviceName: "Касса бара", usage: "Бармен", status: "active" };
      const up = m(own, [old]);
      check("переустановка на том же устройстве: прежнее место в очереди, название и назначение — новой установке",
        up.createdAt === old.createdAt && up.deviceName === "Касса бара" && up.usage === "Бармен" && !("status" in up));
      const day = 864e5;
      check("удалённое устройство стирается через 30 дней, рабочее — никогда",
        server.DEVICE_RESTORE_DAYS === 30
        && server.deviceExpired({ status: "removed", removedAt: at(Date.now() - 31 * day) })
        && !server.deviceExpired({ status: "removed", removedAt: at(Date.now() - 29 * day) })
        && server.deviceExpired({ status: "disabled", updatedAt: at(Date.now() - 40 * day) })
        && !server.deviceExpired({ status: "active", createdAt: at(Date.now() - 400 * day) })
        && !server.deviceExpired({ status: "removed" }));
      check("переустановка: своё название не затирается, удалённое владельцем остаётся удалённым",
        !("deviceName" in m({ ...own, deviceName: "Телефон Ани" }, [old]))
        && m(own, [{ ...old, status: "removed" }]).status === "removed"
        && Object.keys(m(own, [])).length === 0);
    }
    {
      const lines = server.supportPlanLines(Object.values(server.PLAN_CATALOG));
      check("бот поддержки: сетка тарифов по умолчанию — с ценами, устройствами и без лимита сотрудников",
        lines.length === 5 && lines.every((l) => /₽\/мес/.test(l) && l.includes("сотрудников без ограничений"))
        && lines.some((l) => l.startsWith("Сеть (сеть)") && l.includes("на точке до 6"))
        && server.supportPlanLines([{ name: "x", priceRub: 100, archived: true }]).length === 0);
    }
    check("PIN-хэш сервера совпадает с кассой (эталон из test/pin_hash_test.dart)",
      server.pinHashFor("1234", "t1") === require("crypto").pbkdf2Sync("1234", "zalpos-pin:t1", 20000, 32, "sha256").toString("hex"));
    {
      const key = require("crypto").randomBytes(32);
      const enc = tg.encrypt(key, "123456:ABCdef");
      check("telegram: токен шифруется AES-256-GCM и расшифровывается", enc.startsWith("v1:") && !enc.includes("ABCdef") && tg.decrypt(key, enc) === "123456:ABCdef");
      let tampered = false;
      try { tg.decrypt(key, enc.slice(0, -4) + "AAAA"); } catch (_) { tampered = true; }
      check("telegram: подменённый шифротекст не расшифровывается", tampered);
      const card = tg.deliveryCardText({ id: "abcdef123456", orderNo: 17, orderType: "delivery", deliveryStatus: "cooking",
        guestTag: "Иван Петров", customerPhone: "+79001112233", deliveryAddress: "ул. Ленина, 1",
        orderItems: [{ name: "Пицца", price: 500, qty: 2 }] }, "Europe/Moscow");
      const oldCard = tg.deliveryCardText({ id: "abcdef123456", orderType: "takeaway", deliveryStatus: "new", orderItems: [] }, "Europe/Moscow");
      check("telegram: у заказа без порядкового номера — 4 последних знака id", oldCard.includes("№3456"));
      check("telegram: в карточке доставки нет имени, телефона и адреса гостя",
        card.includes("№17") && card.includes("Готовится") && !card.includes("Иван") && !card.includes("+7900") && !card.includes("Ленина"));
      const kb = tg.deliveryKeyboard({ id: "abc", orderType: "delivery", deliveryStatus: "cooking" }, "https://x/a");
      check("telegram: кнопки доставки — следующий шаг, курьер, адрес",
        kb.inline_keyboard[0][0].callback_data === "s:abc:courier" && kb.inline_keyboard[1].some((b) => b.url === "https://x/a"));
    }
    r = await request("POST", "/tgHook/t1", { body: {} });
    check("POST /tgHook: без секрета бота -> 403", r.status === 403);
    r = await request("GET", "/deliveryAddress?t=t1&s=s1&e=1&k=bad");
    check("GET /deliveryAddress: неверная подпись -> 403", r.status === 403);
    check("telegram: мелкая скидка не сигналит", tg.alertText("Тест", { action: "discount_applied", details: { percent: 5 } }) === null);
  }

  {
    // Демо-точка: всё помещается в один пакет записи Firestore (≤ 500),
    // каждая функция видна сразу, имена — в справочник в РФ.
    const { sellerReady } = require("./guest-pay");
    let seq = 0;
    const ref = (path) => ({ id: path.split("/").pop(), path, collection: (n) => ({ doc: (id) => ref(`${path}/${n}/${id || `auto${++seq}`}`) }) });
    const writes = [];
    const vault = [];
    server.seedDemoData(ref("tenants/demo1"), { set: (r, data) => writes.push({ path: r.path, data }) }, Date.UTC(2026, 9, 10, 15), { vault });
    const docs = (c) => writes.filter((w) => w.path.split("/")[2] === c).map((w) => w.data);
    const byPath = (p) => (writes.find((w) => w.path === `tenants/demo1/${p}`) || {}).data;
    check(`демо: записей ${writes.length} — в одном пакете (≤ 500)`, writes.length <= 480);
    const venue = byPath("meta/venueProfile");
    check("демо: доставка, оплата онлайн и продавец — гость может заказать и оплатить", venue.deliveryEnabled === true && venue.guestSbpPay === true && sellerReady(venue));
    check("демо: работает круглосуточно — заказ в любое время", venue.workingHours["1"] === "00:00-24:00");
    const sessions = docs("sessions");
    const takeaway = sessions.filter((x) => x.tableId === "takeaway");
    const statuses = new Set(takeaway.filter((x) => x.status === "active").map((x) => x.deliveryStatus));
    check("демо: заказы с собой и доставка на каждом шаге", ["new", "accepted", "cooking", "courier", "ready"].every((x) => statuses.has(x)));
    check("демо: оплаченный онлайн заказ и заказ агрегатора",
      takeaway.some((x) => x.guestPaidTotal > 0) && takeaway.some((x) => x.paymentAggregator > 0 && x.aggregatorCommission > 0));
    check("демо: служебный стол доставки знает свои заказы",
      byPath("tables/takeaway").activeSessionIds.length === takeaway.filter((x) => x.status === "active").length);
    const nos = takeaway.map((x) => x.orderNo).sort((a, b) => a - b);
    check("демо: номера заказов по порядку, счётчик продолжает", nos.every((n, i) => n === i + 1) && byPath("settings/orderCounter").last === nos.length);
    const items = sessions.filter((x) => x.status === "active").flatMap((x) => x.orderItems);
    check("демо: экран кухни — позиции ждут повара", items.some((i) => i.since && !i.ready && !i.hold));
    check("демо: подача по курсам — второй курс ждёт", items.some((i) => i.hold === true && !i.since));
    const menu = docs("menuItems");
    const capp = menu.find((m) => m.name === "Капучино");
    const oat = items.find((i) => i.name === "Капучино" && (i.mods || []).includes("Овсяное"));
    check("демо: модификаторы в меню и в чеке — с доплатой", capp.modifierGroups.length === 2 && oat && oat.price === 350);
    const lunch = menu.find((m) => m.name === "Бизнес-ланч");
    check("демо: бизнес-ланч — варианты ссылаются на блюда меню",
      lunch.modifierGroups.length === 3 && lunch.modifierGroups.every((g) => g.options.every((o) => /^auto/.test(o.menuItemId))));
    check("демо: себестоимость у склада", docs("inventoryItems").every((x) => x.costPrice > 0));
    check("демо: неделя истории — закрытые смены и личные смены", docs("shifts").filter((x) => x.status === "closed").length === 6 && docs("staffShifts").length >= 18);
    check("демо: касса — внесение, выплата, инкассация", new Set(docs("cashOps").map((x) => x.type)).size === 3);
    check("демо: сертификат DEMO500 и агрегаторы в интеграциях", !!byPath("giftCards/DEMO500") && byPath("settings/integrations").aggregators.yandex_eda.enabled === true);
    const kinds = new Set(vault.map((v) => v.k));
    check("демо: имена и телефоны — в справочник в РФ", ["staff", "guest", "reservation", "waitlist", "delivery"].every((k) => kinds.has(k)));
    check("демо: в доставке Firestore без имён и адресов",
      takeaway.every((x) => !("customerName" in x) && !("customerPhone" in x) && !("deliveryAddress" in x)));
  }

  {
    // Сводка «🛡 Защита» в боте поддержки: щит API и итог server-shield.sh.
    const fs = require("fs");
    const os = require("os");
    const path = require("path");
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-shield-st-"));
    process.env.SHIELD_STATUS_FILE = path.join(dir, "status.json");
    let lines = server.securityDigestLines();
    check("защита: сводка без итога сервера — подсказка", lines[0].includes("Защита") && lines.some((l) => l.includes("ещё не запускалась")));
    fs.writeFileSync(process.env.SHIELD_STATUS_FILE, JSON.stringify({ fail2ban: "active", sshBanned: 3, autoUpdates: "on", sshPassword: "off", closed: ["5432"], exposed: [], rebootRequired: true }));
    lines = server.securityDigestLines().join("\n");
    check("защита: сводка сервера", lines.includes("fail2ban работает, закрыто адресов SSH: 3") && lines.includes("обновления безопасности ставятся сами")
      && lines.includes("вход по паролю SSH выключен") && lines.includes("базы данных наружу закрыты") && lines.includes("перезагрузки"));
    fs.writeFileSync(process.env.SHIELD_STATUS_FILE, JSON.stringify({ fail2ban: "off", autoUpdates: "off", sshPassword: "on", exposed: ["6379"] }));
    lines = server.securityDigestLines().join("\n");
    check("защита: сводка предупреждает", ["fail2ban не работает", "не включены", "SSH включён", "открыты порты баз: 6379"].every((x) => lines.includes(x)));
    require("./tools/rm-tmp")(dir);
  }

  // «Проверить Робокассу»: подставная Робокасса — ответы на подпись.
  {
    const keep = { ...process.env };
    Object.assign(process.env, { ROBOKASSA_LOGIN: "shop1", ROBOKASSA_PASSWORD1: "pass1", ROBOKASSA_PASSWORD2: "pass2", ROBOKASSA_HASH: "md5" });
    const md5 = (s) => require("crypto").createHash("md5").update(s).digest("hex");
    const seen = [];
    const fake = (opts = {}) => async (url) => {
      seen.push(url);
      const u = new URL(url);
      if (/OpStateExt/.test(url)) {
        const inv = u.searchParams.get("InvoiceID");
        const ok = u.searchParams.get("Signature") === md5(`shop1:${inv}:${opts.p2 || "pass2"}`);
        return { status: 200, url, text: async () => `<OperationStateResponse><Result><Code>${ok ? 3 : 1}</Code><Description>${ok ? "Счёт не найден" : "Неверная подпись"}</Description></Result></OperationStateResponse>` };
      }
      const ok = u.searchParams.get("SignatureValue") === md5(`shop1:1.00:0:${opts.p1 || "pass1"}`);
      return ok ? { status: 200, url, text: async () => "<html><form>Оплата 1 ₽</form></html>" }
        : { status: 200, url: "https://auth.robokassa.ru/Merchant/Error?ErrorCode=29", text: async () => "<html>Ошибка</html>" };
    };
    let r = await server.robokassaSelfCheck({ fetchImpl: fake() });
    check("Робокасса: верные пароли — всё зелёное", r.ok && r.checks.filter((c) => c.level === "ok").length >= 3 && /Робокасс/.test(r.payUrl || "") === false && r.payUrl.includes("IsTest") === false);
    check("Робокасса: пароли не уходят наружу", seen.every((u) => !u.includes("pass1") && !u.includes("pass2")));
    r = await server.robokassaSelfCheck({ fetchImpl: fake({ p2: "other" }) });
    check("Робокасса: неверный пароль №2", !r.ok && r.checks.some((c) => c.level === "bad" && /Пароль №2/.test(c.title)));
    r = await server.robokassaSelfCheck({ fetchImpl: fake({ p1: "other" }) });
    check("Робокасса: неверный пароль №1", !r.ok && r.checks.some((c) => c.level === "bad" && /Пароль №1/.test(c.title) && /29/.test(c.text)));
    r = await server.robokassaSelfCheck({ fetchImpl: async () => { throw new Error("ECONNREFUSED"); } });
    check("Робокасса: нет связи — предупреждение, не ошибка", r.ok && r.checks.some((c) => c.level === "warn" && /связи/.test(c.title)));
    delete process.env.ROBOKASSA_PASSWORD2;
    r = await server.robokassaSelfCheck({ fetchImpl: fake() });
    check("Робокасса: не задан пароль — сказано, какой", !r.ok && r.checks[0].text.includes("ROBOKASSA_PASSWORD2"));
    for (const k of ["ROBOKASSA_LOGIN", "ROBOKASSA_PASSWORD1", "ROBOKASSA_PASSWORD2", "ROBOKASSA_HASH"]) { if (k in keep) process.env[k] = keep[k]; else delete process.env[k]; }
  }

  server.close();
  console.log(`\nsaas-gateway: smoke-тесты валидации — ${passed} прошли, ${failed} упали`);
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
