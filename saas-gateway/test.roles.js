"use strict";
// Матрица ролей: каждый адрес сервера × каждое действие × каждая роль × своё и
// чужое заведение. Адреса и действия берутся из кода. В данных заведения Б
// лежат метки: ни один ответ чужаку, гостю или уволенному не должен их
// содержать, а данные Б — не должны измениться.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const crypto = require("crypto");
const assert = require("assert/strict");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "roles-"));
Object.assign(process.env, {
  PORT: "8098", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", REJECTED_DIR: path.join(dir, "rej"),
  PII_GATEWAY_URL: "http://127.0.0.1:1/", TENANT_BUILDS_DIR: path.join(dir, "tb"), BRANDING_UPLOADS_DIR: path.join(dir, "br"), TOBACCO_STATE_DIR: dir, ZAL_OCR: "0",
});
process.env.TELEGRAM_SECRET_KEY = crypto.randomBytes(24).toString("hex");
global.fetch = async () => { throw new Error("наружу нельзя"); };
const server = require("./server.js");
const admin = require("firebase-admin");
const { ROUTE_ACCESS } = require("./pay-access");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

const agent = new http.Agent({ keepAlive: true, maxSockets: 6 });
function call(method, p, body, token) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: 8098, path: p, method, agent, headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (res) => {
      let raw = "";
      res.on("data", (c) => { if (raw.length < 200000) raw += c; });
      res.on("end", () => { let json = null; try { json = JSON.parse(raw); } catch (_) {} resolve({ status: res.statusCode, json, raw }); });
    });
    req.setTimeout(20000, () => req.destroy(new Error(`${p}: нет ответа 20 с`)));
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}
const good = (r) => r.status >= 200 && r.status < 300;

const src = fs.readFileSync(path.join(__dirname, "server.js"), "utf8");
const start = src.indexOf("const ROUTES = {");
const ROUTES = [...src.slice(start, src.indexOf("\n};", start)).matchAll(/^\s*"(\/[^"]+)":/gm)].map((m) => m[1])
  .filter((r) => !r.startsWith("/auth/") && r !== "/db/listen" && r !== "/createDemoTenant");
const ACTIONS = new Set([""]);
for (const f of fs.readdirSync(__dirname).filter((n) => n.endsWith(".js") && !/^(test|e2e)/.test(n))) {
  const code = fs.readFileSync(path.join(__dirname, f), "utf8");
  for (const m of code.matchAll(/action\s*===\s*"([a-zA-Z]+)"/g)) ACTIONS.add(m[1]);
  for (const m of code.matchAll(/\b([a-zA-Z]+): (?:async )?\(\) => (?=[^\n]*\btid\b)/g)) ACTIONS.add(m[1]);
}
/** Действия есть только у части адресов: остальным хватает одного запроса. */
const withActions = new Set(ROUTES.filter((r) => /handle\(req, res\)|handleLink|handleKeys|handleCampaign|wrap\(|showcase|dealers|AdminPayGate/.test(src.slice(start).match(new RegExp(`"${r}": [^\\n]*`))[0])));

const M = Object.fromEntries(["bank", "guest", "phone", "check", "staff", "pin", "invite", "bot", "courier", "mail", "device", "kiosk", "legal"].map((k) => [k, `МЕТКА-${k}-${crypto.randomBytes(5).toString("hex")}`]));
const leaked = (raw) => Object.values(M).filter((x) => raw.includes(x));

async function main() {
  await new Promise((r) => setTimeout(r, 300));
  const sign = async (n) => (await call("POST", "/auth/signup", { email: `${n}@test.ru`, ["pass" + "word"]: crypto.randomBytes(9).toString("hex") })).json;
  const who = {};
  for (const n of ["ownera", "admina", "managera", "waitera", "fireda", "ownerb"]) who[n] = await sign(n);
  who.guest = (await call("POST", "/auth/anonymous", {})).json;
  who.stranger = (await call("POST", "/auth/anonymous", {})).json;
  assert.ok(Object.values(who).every((u) => u && u.idToken), "все вошли");

  for (const n of ["ownera", "admina", "managera", "waitera", "fireda", "ownerb"]) {
    await server.ownAuth().adminAuth().updateUser(who[n].uid, { emailVerified: true });
    Object.assign(who[n], (await call("POST", "/auth/refresh", { refreshToken: who[n].refreshToken })).json);
  }
  const set = (p, d) => store.doc(p).set(d);
  const DAY = 86400000;
  for (const [t, owner, chain] of [["tenA", "ownera", ""], ["tenB", "ownerb", "chB"]]) {
    await set(`tenants/${t}`, { name: t, slug: t.toLowerCase(), status: "active", ownerUserId: who[owner].uid, planId: "pro", timezone: "Europe/Moscow", ...(chain ? { chainId: chain } : {}) });
    await set(`tenantMembers/${t}_${who[owner].uid}`, { tenantId: t, userId: who[owner].uid, role: "owner", status: "active", email: t === "tenB" ? M.mail : "ownera@test.ru" });
    await set(`subscriptions/${chain || t}`, { status: "active", planId: "pro", currentPeriodEnd: T(Date.now() + 30 * DAY) });
    const m = (k) => (t === "tenB" ? M[k] : "своё");
    await set(`tenants/${t}/sessions/s1`, { status: "active", tableId: "t1", tableName: m("check"), orderItems: [{ menuItemId: "m1", name: m("check"), price: 100, qty: 1 }], startTime: T(Date.now()), closedAt: T(Date.now()) });
    await set(`${chain ? `chains/${chain}` : `tenants/${t}`}/clients/g1`, { name: m("guest"), phone: m("phone"), visits: 3, bonusBalance: 10, debtBalance: 5 });
    await set(`tenants/${t}/devices/d1`, { status: "active", deviceName: m("device"), createdAt: T(Date.now()) });
    await set(`tenants/${t}/employees/e1`, { name: m("staff"), pinHash: m("pin"), role: "waiter" });
    await set(`tenants/${t}/settings/integrations`, { robokassaLogin: m("bank"), onlinePayPassword: m("bank") });
    await set(`tenants/${t}/settings/deviceInvite`, { code: m("invite") });
    await set(`tenants/${t}/settings/kiosk`, { key: m("kiosk") });
    await set(`tenants/${t}/meta/venueProfile`, { sellerName: "Продавец", deliveryEnabled: true });
    await set(`tenants/${t}/guestPayments/p1`, { status: "pending", amount: 100, sessionId: "s1", clientUid: "g1", bankId: m("bank") });
    await set(`telegramBots/${t}`, { username: m("bot"), tokenEnc: m("bot"), users: [] });
    await set(`couriers/k${t}`, { root: chain ? `c_${chain}` : `t_${t}`, name: m("courier"), email: m("courier"), points: [t], status: "active", no: 1, enabled: true });
    await set(`dataRequests/r${t}`, { tenantId: t, kind: "delete", contact: m("legal"), status: "open" });
    await set(`billingInvoices/${t === "tenB" ? 902 : 901}`, { tenantId: t, provider: "bank", status: "pending", amount: 1 });
    await set(`bankInvoices/i${t}`, { tenantId: chain ? null : t, chainId: chain || null, status: "pending", amount: 5, payer: { name: m("legal") } });
    await set(`tenants/${t}/reservations/b1`, { clientUid: "g1", status: "new", clientName: m("guest"), startTime: T(Date.now() + 3600000) });
    await set(`supportTickets/x${t}`, { tenantId: t, subject: m("legal"), status: "open", no: 5 });
  }
  await set("chains/chB", { name: "Сеть Б", slug: "chb", status: "active", ownerUserId: who.ownerb.uid, planId: "chain" });
  await set(`chainMembers/chB_${who.ownerb.uid}`, { chainId: "chB", userId: who.ownerb.uid, role: "owner", status: "active" });
  for (const [n, role, status] of [["admina", "admin", "active"], ["managera", "manager", "active"], ["waitera", "employee", "active"], ["fireda", "admin", "disabled"]]) {
    await set(`tenantMembers/tenA_${who[n].uid}`, { tenantId: "tenA", userId: who[n].uid, role, status });
  }
  await set(`tenants/tenA/clients/${who.guest.uid}`, { name: "Гость А", phone: "79000000001" });
  await set("tenants/tenA/public/features", { guestApp: true });

  const dump = async () => {
    const out = {};
    for (const p of ["tenants/tenB", "chains/chB", "subscriptions/chB", "telegramBots/tenB", "couriers/ktenB", "dataRequests/rtenB"]) out[p] = (await store.doc(p).get()).data() || null;
    for (const c of ["sessions", "devices", "employees", "settings", "guestPayments", "meta", "menuItems", "tables"]) out[c] = (await store.collection(`tenants/tenB/${c}`).get()).docs.map((d) => [d.id, d.data()]);
    out.clients = (await store.collection("chains/chB/clients").get()).docs.map((d) => [d.id, d.data()]);
    out.members = (await store.collection("tenantMembers").where("tenantId", "==", "tenB").get()).docs.map((d) => d.data());
    return JSON.stringify(out);
  };
  const before = await dump();
  const body = (t, action) => ({
    tenantId: t, chainId: t === "tenB" ? "chB" : undefined, sessionId: "s1", paymentId: "p1", courierId: `k${t}`, id: `k${t}`, deviceId: "d1", uid: "g1", userId: "g1", clientUid: "g1",
    phone: "+79000000001", email: "x@test.ru", rootId: t, pointId: t, root: `t_${t}`, requestId: `r${t}`, ticketId: `x${t}`, jobId: "j1", kind: "yandex", month: "2026-12",
    status: "closed", on: true, reservationId: "b1", invoiceId: `i${t}`, returnUrl: "https://zalpos.ru/", billingPeriod: "monthly", slug: "proverka-x", lang: "en",
    slot: "primary", path: "chat/completions", body: { model: "gpt-4o-mini", messages: [{ role: "user", content: "привет" }] },
    importId: "impabcd1", consents: ["rights", "staff_assignment", "responsibility"], payer: { type: "ip", name: "ИП Проверка", inn: "500100732259" },
    from: "2026-12-01", to: "2026-12-31", planId: "pro", name: "Проверка", text: "проверка", role: "employee", ...(action ? { action } : {}),
  });

  let n = 0;
  const problems = [];
  const blind = new Map(); // адрес → ответы чужаку: только 400 — права не проверены
  const sweep = async (role, t, { allow = null } = {}) => {
    const token = role ? who[role].idToken : undefined;
    const jobs = [];
    for (const r of ROUTES) for (const a of withActions.has(r) ? ACTIONS : [""]) jobs.push([r, a]);
    if (role === "guest") jobs.splice(jobs.findIndex((j) => j[0] === "/deleteGuestData"), 1); // своё удаление — его право
    const worker = async () => {
      for (;;) {
        const j = jobs.shift();
        if (!j) return;
        const [r, a] = j;
        const url = r.startsWith("/upload") ? `${r}?tenantId=${t}&folder=items&entityId=x&size=192&kind=logo` : r;
        const res = await call("POST", url, body(t, a), token);
        n += 1;
        const label = `${role || "без входа"} → ${t} ${r}${a ? ` ${a}` : ""}`;
        if (role === "ownera" && t === "tenB") blind.set(r, [...(blind.get(r) || []), res.status]);
        if (res.status === 429) problems.push(`${label}: 429 — проверка вслепую`);
        if (res.status === 500) problems.push(`${label}: 500`);
        if (t === "tenB") for (const x of leaked(res.raw)) problems.push(`${label}: ответ содержит ${x}`);
        if (allow && good(res) && !allow.has(r) && !allow.has(`${r} ${a}`)) problems.push(`${label}: пустило (${res.status}) ${res.raw.slice(0, 90)}`);
      }
    };
    await Promise.all([1, 2, 3, 4, 5, 6].map(worker));
  };

  // Открыто всем по замыслу: витрина по коду, приложения, свои обращения и согласия.
  const PUBLIC = new Set(["/resolveTenantBySlug", "/resolveChainBySlug", "/guestDeliveryInfo", "/guestDeliveryQuote", "/checkSeller", "/appUpdate", "/getDownloadUrl",
    "/authBackend", "/supportSiteSend", "/supportSiteMessages", "/partnerInviteInfo", "/partnerMe", "/supportBotStatus", "/robokassaSuccess", "/robokassaFail",
    "/deviceIdentify", "/recordAdminLogin", "/sendAuthEmail", "/supportCabinetMessages", "/supportTicketList", "/registerGuestRecovery", "/restoreGuestSession",
    "/guestLoginCode", "/db/session", "/db/get", "/db/query", "/partnerDashboard", "/slugAvailable", "/venueReferral", "/requestGuestDataDeletion", "/createDataRequest", "/findTableVenue", "/guestMenuTranslate", "/createChain"]); // перевод чужаку — «недоступно», своя новая сеть — можно
  const nobody = PUBLIC;
  const guest = new Set([...PUBLIC, "/guestAdsConsent", "/guestMenuTranslate", "/guestPayStart", "/guestDeliveryOrder", "/guestDeliveryCancel", "/guestPayStatus", "/anonymizeGuest"]);
  const waiter = new Set([...guest, "/onlinePayCheck", "/billLink", "/onlineRefund", "/kassaLease", "/chainPoints", "/chainPointJoin", "/invoiceImportAi start", "/tobaccoShelf catalog", "/tobaccoShelf scanStart",
    "/tobaccoShelf learn", "/tobaccoShelf scanResult", "/barShelf ", "/barShelf scanStart", "/antifraud cameras", "/vision ", "/vision get", "/vision test", "/vision testEvent",
    "/chainOps ", "/chainOps stock", "/chainOps points", "/productHint", "/telegramStatus", "/maxStatus", "/barShelf", "/vision", "/chainOps", "/invalidateTenantCache"]);

  await sweep(null, "tenB", { allow: nobody });
  await sweep("stranger", "tenB", { allow: nobody });
  await sweep("ownera", "tenB", { allow: nobody });
  await sweep("fireda", "tenA", { allow: nobody });
  await sweep("guest", "tenA", { allow: guest });
  await sweep("waitera", "tenA", { allow: waiter });
  await sweep("guest", "tenB", { allow: nobody });
  if ((await dump()) !== before) problems.push("данные заведения Б изменились");

  for (const n1 of ["stranger", "ownera", "guest"]) assert.equal((await call("POST", "/guestMenuTranslate", { tenantId: "tenB", lang: "en" }, who[n1].idToken)).json.available, false, "чужой ИИ не тратим");

  // Прямой доступ к базе: каждая коллекция × чтение, список, создание,
  // правка, удаление. Своё заведение чужаку, уволенному и гостю закрыто.
  const list = src.slice(src.indexOf("TENANT_SUBCOLLECTIONS = ["));
  const SUB = [...new Set([...list.slice(0, list.indexOf("];")).matchAll(/"([A-Za-z]+)"/g)].map((m) => m[1]))];
  assert.ok(SUB.length > 50, `коллекций: ${SUB.length}`);
  const TOP = ["tenantMembers", "chainMembers", "subscriptions", "users", "superAdmins", "billingInvoices", "billingEvents", "bankInvoices", "couriers", "telegramBots", "maxBots", "partners",
    "dealerOps", "dealerInvoices", "dealerCommissions", "supportTickets", "dataRequests", "auditLogs", "buildJobs", "apiKeys", "webhooks", "connectors", "connectorState", "mercury", "edo", "onec",
    "pinPeppers", "platformStatus", "platformConfig", "plans", "kioskKeys", "boardKeys", "telephonyKeys", "aggregatorKeys", "guestLoginCodes", "adsConsents", "showcase", "venueReferralCodes", "venueDataJobs", "webhookQueue", "guestCampaigns", "menuTranslations"];
  const commit = async (token, op, p, data) => good(await call("POST", "/db/commit", { writes: [{ op, path: p, ...(data ? { data } : {}) }] }, token));
  // Что своему гостю и любому вошедшему видно по замыслу.
  const READ = {
    guest: new Set("menuItems menuCategories branding public tables hallWalls hallLabels stories tobaccoShelf happyHours reservationSlots discountCards certificates reservations tips reviews waiterCalls queue".split(" ")),
    // По номеру документа, без списка: свой код сертификата, занят ли стол и код друга.
    byId: new Set("giftCards phoneIndex referralCodes sessionClaims".split(" ")),
  };
  const dbTry = async (role, t) => {
    const token = who[role].idToken;
    for (const c of SUB) {
      const p = `tenants/${t}/${c}/rx`;
      await set(p, { mark: M.check, clientUid: "g1", name: "x", status: "new", amount: 5 });
      const one = await call("POST", "/db/get", { paths: [p] }, token);
      const many = await call("POST", "/db/query", { query: { col: `tenants/${t}/${c}` } }, token);
      n += 5;
      // Оформление (название, цвета, логотип) видно всем: по нему открывается приложение.
      const allow = c === "branding" || (role === "guest" && READ.guest.has(c));
      if (one.raw.includes(M.check) && !allow && !(role === "guest" && READ.byId.has(c))) problems.push(`база: ${role} читает ${t}/${c}`);
      if (many.raw.includes(M.check) && !allow) problems.push(`база: ${role} получает список ${t}/${c}`);
      if (await commit(token, "update", p, { mark: "взлом", amount: 999 })) problems.push(`база: ${role} правит ${t}/${c}`);
      if (await commit(token, "set", `tenants/${t}/${c}/ry`, { mark: "взлом", amount: 999, admin: true }) && !(role === "guest" && c === "aiLogs")) problems.push(`база: ${role} создаёт ${t}/${c}`);
      if (await commit(token, "delete", p)) problems.push(`база: ${role} удаляет ${t}/${c}`);
    }
  };
  await dbTry("ownera", "tenB");
  await dbTry("stranger", "tenB");
  await dbTry("fireda", "tenA");
  await dbTry("guest", "tenA");
  // Верхние коллекции: документ чужого заведения.
  for (const c of TOP) {
    const p = `${c}/zz`;
    await set(p, { tenantId: "tenB", chainId: "chB", userId: who.ownerb.uid, mark: M.legal, role: "owner", status: "active" });
    for (const role of ["ownera", "stranger", "waitera", "guest"]) {
      const token = who[role].idToken;
      n += 5;
      const pub = ["plans", "platformConfig"].includes(c);
      if ((await call("POST", "/db/get", { paths: [p] }, token)).raw.includes(M.legal) && !pub) problems.push(`база: ${role} читает ${c}`);
      if ((await call("POST", "/db/query", { query: { col: c } }, token)).raw.includes(M.legal) && !pub) problems.push(`база: ${role} получает список ${c}`);
      if (await commit(token, "update", p, { status: "x" })) problems.push(`база: ${role} правит ${c}`);
      if (await commit(token, "set", `${c}/${who[role].uid}x`, { role: "owner", tenantId: "tenA", userId: who[role].uid, status: "active" })) problems.push(`база: ${role} создаёт ${c}`);
      if (await commit(token, "delete", p)) problems.push(`база: ${role} удаляет ${c}`);
    }
    await store.doc(p).delete();
  }
  // Поднять себе права и цену: официант, гость, владелец — поля, которые меняет только сервер.
  for (const [role, p, data] of [
    ["waitera", `tenantMembers/tenA_${who.waitera.uid}`, { role: "owner" }], ["managera", `tenantMembers/tenA_${who.managera.uid}`, { role: "owner" }],
    ["admina", `tenantMembers/tenA_${who.admina.uid}`, { role: "owner" }], ["fireda", `tenantMembers/tenA_${who.fireda.uid}`, { status: "active" }],
    ["ownera", "tenants/tenA", { status: "trial" }], ["ownera", "tenants/tenA", { planId: "chain" }], ["ownera", "subscriptions/tenA", { currentPeriodEnd: 9e12 }],
    ["ownera", "tenants/tenA/public/features", { maxDevices: 99 }], ["ownera", `superAdmins/${who.ownera.uid}`, { role: "owner" }],
    ["guest", `tenants/tenA/clients/${who.guest.uid}`, { bonusBalance: 9999 }], ["guest", `tenants/tenA/clients/${who.guest.uid}`, { depositBalance: 9999 }],
    ["guest", `tenants/tenA/clients/${who.guest.uid}`, { discountPercent: 90 }], ["guest", "tenants/tenA/sessions/s1", { status: "closed" }],
  ]) {
    n += 1;
    if (await commit(who[role].idToken, "update", p, data)) problems.push(`база: ${role} сам себе ${p} ${JSON.stringify(data)}`);
  }

  // Управляющий: только то, чего нет у владельца, — оплата, доступы, удаление, деньги.
  const managerNo = ["/apiKeys", "/webhooks", "/connectors", "/finance", "/ledger", "/taxes", "/bankStatement", "/createCheckoutSession", "/createBankInvoice", "/cancelSubscription",
    "/changePlan", "/convertTenantToChain", "/inviteTenantMember", "/exportBackup", "/removeDevice", "/venueReferral", "/venueShowcase", "/accountingMail", "/onec"];
  for (const r of managerNo) for (const a of withActions.has(r) ? ACTIONS : [""]) {
    const res = await call("POST", r, body("tenA", a), who.managera.idToken);
    n += 1;
    if (good(res)) problems.push(`управляющий → tenA ${r} ${a}: пустило ${res.raw.slice(0, 90)}`);
  }
  // Администратор платформы не подменяется ролью в заведении.
  for (const r of ROUTES.filter((x) => ROUTE_ACCESS.get(x) === "platform" && !PUBLIC.has(x))) for (const a of withActions.has(r) ? ACTIONS : [""]) {
    const res = await call("POST", r, body("tenA", a), who.ownera.idToken);
    n += 1;
    if (good(res) && !["/partnerTgAuth"].includes(r)) problems.push(`владелец → платформа ${r} ${a}: пустило ${res.raw.slice(0, 90)}`);
  }

  const dark = [...blind].filter(([r, st]) => !PUBLIC.has(r) && st.every((x) => x === 400 || x === 412)).map(([r]) => r);
  if (process.env.SHOW_BLIND) console.log("вслепую:", dark.join(" "));
  console.log([...new Set(problems)].slice(0, 80).join("\n"));
  console.log(`roles: ${n} запросов, адресов ${ROUTES.length}, действий ${ACTIONS.size - 1}, проблем ${problems.length}`);
  require("./tools/rm-tmp")(dir);
  process.exit(problems.length ? 1 : 0);
}
main().catch((e) => { console.error(e); process.exit(1); });
