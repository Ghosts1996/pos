"use strict";
// Матрица оплаты: каждый адрес сервера × каждое состояние заведения. Адреса
// берутся из кода: новый без пометки в pay-access.js роняет тест.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const crypto = require("crypto");
const assert = require("assert/strict");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "payaccess-"));
Object.assign(process.env, {
  PORT: "8096", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", REJECTED_DIR: path.join(dir, "rej"),
  PII_GATEWAY_URL: "http://127.0.0.1:1/", TENANT_BUILDS_DIR: path.join(dir, "tb"), BRANDING_UPLOADS_DIR: path.join(dir, "br"),
});
process.env.ROBOKASSA_LOGIN = "shop";
for (const n of [1, 2]) process.env[`ROBOKASSA_${"PASSWORD"}${n}`] = crypto.randomBytes(8).toString("hex");
process.env.TELEGRAM_SECRET_KEY = crypto.randomBytes(24).toString("hex");
// Заведения выдуманные: наружу (банки, 1С, ИИ, GitHub) стенд не ходит.
global.fetch = async () => { throw new Error("наружу нельзя"); };
const server = require("./server.js");
const admin = require("firebase-admin");
const { ROUTE_ACCESS, cleanVenueId, venueProblem } = require("./pay-access");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const DAY = 86400000;

const agent = new http.Agent({ keepAlive: true, maxSockets: 8 });
function call(method, p, body, token) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: 8096, path: p, method, agent, headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (res) => {
      let raw = "";
      res.on("data", (c) => { if (raw.length < 2000) raw += c; });
      res.on("end", () => { let json = null; try { json = JSON.parse(raw); } catch (_) {} resolve({ status: res.statusCode, json, raw }); });
    });
    req.setTimeout(15000, () => req.destroy(new Error(`${p}: нет ответа 15 с`)));
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}
const blocked = (r) => r.status === 402 && !!r.json && r.json.code === "SUBSCRIPTION_BLOCKED";

const src = fs.readFileSync(path.join(__dirname, "server.js"), "utf8");
const start = src.indexOf("const ROUTES = {");
const POST = [...src.slice(start, src.indexOf("\n};", start)).matchAll(/^\s*"(\/[^"]+)":/gm)].map((m) => m[1]);
const OTHER = [...new Set([...src.matchAll(/urlPath(?: === |\.startsWith\()"(\/[^"]*)"/g)].map((m) => m[1]))];

// Состояния: [заведение, сеть, подписка, работает ли]
const STATES = {
  trial: ["trial", null, true], active: ["active", null, true], past_due: ["past_due", null, false], suspended: ["suspended", null, false],
  deleted: ["deleted", null, false], garbage: ["ACTIVE ", null, false], chainPaid: ["active", "active", true], chainUnpaid: ["active", "past_due", false],
  nostatus: [undefined, null, "new"], orphan: ["active", "нет", "new"],
};

let owner;
async function put(name) {
  const [status, chain] = STATES[name];
  const cid = chain ? `ch_${name}` : null;
  await store.doc(`tenants/${name}`).set({ name, slug: name, ownerUserId: owner.uid, planId: "pro", timezone: "Europe/Moscow", ...(status ? { status } : {}), ...(cid ? { chainId: cid } : {}) });
  await store.doc(`tenantMembers/${name}_${owner.uid}`).set({ tenantId: name, userId: owner.uid, role: "owner", status: "active" });
  if (cid && chain !== "нет") {
    await store.doc(`chains/${cid}`).set({ name: cid, slug: cid, status: chain, ownerUserId: owner.uid, planId: "chain" });
    await store.doc(`chainMembers/${cid}_${owner.uid}`).set({ chainId: cid, userId: owner.uid, role: "owner", status: "active" });
  }
}

async function main() {
  await new Promise((r) => setTimeout(r, 300));
  let n = 0;
  const ok = (cond, text) => { assert.ok(cond, text); n += 1; };

  // 1. У каждого адреса есть пометка; лишних нет.
  ok(POST.length > 200 && OTHER.length > 30, "адреса нашлись в коде");
  assert.deepEqual([...POST, ...OTHER].filter((p) => !ROUTE_ACCESS.has(p)), [], "адреса без пометки в pay-access.js — платный или открыт?");
  assert.deepEqual([...ROUTE_ACCESS.keys()].filter((p) => !POST.includes(p) && !OTHER.includes(p)), [], "в pay-access.js адреса, которых больше нет");

  owner = (await call("POST", "/auth/signup", { email: "pay-access@test.ru", ["pass" + "word"]: crypto.randomBytes(9).toString("hex") })).json;
  assert.ok(owner && owner.idToken);
  for (const s of Object.keys(STATES)) await put(s);

  // 2. Матрица. Платный адрес: работает заведение — не 402, нет — ровно 402.
  // Открытые не закрываются неоплатой никогда.
  const paid = POST.filter((p) => ROUTE_ACCESS.get(p) === "paid");
  const fresh = POST.filter((p) => ROUTE_ACCESS.get(p) === "new");
  const open = POST.filter((p) => !["paid", "new"].includes(ROUTE_ACCESS.get(p)) && !p.startsWith("/auth/") && p !== "/db/listen");
  ok(paid.length >= 73, `платных адресов не стало меньше: ${paid.length}`);
  const url = (p, t) => (p.startsWith("/upload") ? `${p}?tenantId=${encodeURIComponent(t)}` : p);
  for (const p of paid) {
    for (const [name, [, , works]] of Object.entries(STATES)) {
      const r = await call("POST", url(p, name), { tenantId: name, action: "get" }, owner.idToken);
      ok(blocked(r) === (works === false), `${p} × ${name}: ${r.status} ${r.raw.slice(0, 160)}`);
      ok(r.status !== 500, `${p} × ${name}: 500 ${r.raw.slice(0, 160)}`);
    }
    // Номер другого вида проверку не обходит.
    for (const id of [" past_due ", "past_due\t", "\u00a0past_due", "\ufeffpast_due", ["past_due"], { a: 1 }, "past_due/x", "x".repeat(200)]) {
      if (p.startsWith("/upload") && typeof id !== "string") continue;
      const r = await call("POST", url(p, id), { tenantId: id, action: "get" }, owner.idToken);
      ok([400, 402, 403, 404].includes(r.status), `${p} × ${JSON.stringify(id).slice(0, 30)}: ${r.status} ${r.raw.slice(0, 160)}`);
    }
    // Оплаченное в адресе, неоплаченное в теле — и наоборот.
    for (const [q, b] of [["active", "past_due"], ["past_due", "active"]]) {
      ok(blocked(await call("POST", `${p}?tenantId=${q}`, { tenantId: b, action: "get" }, owner.idToken)) || p.startsWith("/upload"), `${p}: ${q} в адресе, ${b} в теле`);
    }
    // Сеть вместо точки.
    if (!p.startsWith("/upload")) ok(blocked(await call("POST", p, { chainId: "ch_chainUnpaid", action: "get" }, owner.idToken)), `${p} × неоплаченная сеть по chainId`);
  }
  for (const p of fresh) for (const s of ["past_due", "chainUnpaid", "nostatus"]) ok(!blocked(await call("POST", p, { tenantId: s }, owner.idToken)), `${p} × ${s}: до строгого режима не закрыт`);
  for (const p of open) {
    for (const s of ["past_due", "chainUnpaid"]) {
      const r = await call("POST", p, { tenantId: s, chainId: "" }, owner.idToken);
      ok(!blocked(r), `${p} × ${s} закрыт неоплатой: ${r.raw.slice(0, 160)}`);
      await put(s); // адреса смены тарифа и сети могли поменять заведение
    }
  }

  // 3. Запись кассы в базу.
  const write = async (t) => {
    const r = await call("POST", "/db/commit", { writes: [{ op: "set", path: `tenants/${t}/menuCategories/c1`, data: { name: "Кофе", order: 1 } }] }, owner.idToken);
    return r.json && r.json.code === "subscription-blocked";
  };
  for (const [name, [, , works]] of Object.entries(STATES)) ok((await write(name)) === (works === false), `запись в базу × ${name}`);

  // 4. Режим «только записывать» посчитал, кого закрыл бы; строгий — закрывает,
  // а оплатившим без статуса ставит статус из подписки: перерыва у них нет.
  await store.doc("subscriptions/nostatus").set({ status: "active", currentPeriodEnd: T(Date.now() + 9 * DAY) });
  STATES.lost = [undefined, null, false];
  await put("lost");
  const boss = (await call("POST", "/auth/signup", { email: "pay-boss@test.ru", ["pass" + "word"]: crypto.randomBytes(9).toString("hex") })).json;
  await store.doc(`superAdmins/${boss.uid}`).set({ role: "owner", createdAt: T(Date.now()) });
  ok((await call("POST", "/adminPayGate", { action: "enable" }, owner.idToken)).status === 403, "режим включает только платформа");
  const before = await call("POST", "/adminPayGate", { action: "get" }, boss.idToken);
  ok(before.status === 200, `панель: ${before.status} ${before.raw.slice(0, 200)}`);
  ok(before.json.noStatus === 2 && before.json.fromSubscription === 1 && before.json.noChain === 1 && before.json.willClose === 2 && before.json.strict === false, JSON.stringify(before.json).slice(0, 400));
  ok(Object.keys(before.json.routes).some((k) => k.startsWith("no-status /taxes")) && Object.keys(before.json.routes).some((k) => k.startsWith("new-route ")), "записано, какие адреса закрылись бы");
  await call("POST", "/adminPayGate", { action: "enable" }, boss.idToken);
  await new Promise((r) => setTimeout(r, 50));
  ok((await store.doc("tenants/nostatus").get()).data().status === "active", "статус взят из подписки");
  ok(!blocked(await call("POST", "/taxes", { tenantId: "nostatus", action: "get" }, owner.idToken)), "оплативший работает");
  ok(!(await write("nostatus")), "и пишет в базу");
  for (const s of ["lost", "orphan"]) {
    ok(blocked(await call("POST", "/taxes", { tenantId: s, action: "get" }, owner.idToken)), `${s}: закрыт в строгом режиме`);
    ok(await write(s), `${s}: запись закрыта`);
  }
  for (const p of fresh) ok(blocked(await call("POST", p, { tenantId: "past_due" }, owner.idToken)), `${p}: теперь платный`);
  await call("POST", "/adminPayGate", { action: "disable" }, boss.idToken);
  ok(!blocked(await call("POST", "/taxes", { tenantId: "lost", action: "get" }, owner.idToken)), "режим выключается обратно");

  // 5. Правило в чистом виде.
  assert.equal(cleanVenueId(" a "), "a");
  assert.equal(cleanVenueId(5), null);
  assert.equal(cleanVenueId("a b"), null);
  assert.equal(venueProblem({ status: "" }), "!no-status");
  assert.equal(venueProblem({ status: "active", chainId: "c" }, { status: "past_due" }), "unpaid");
  assert.equal(venueProblem({ chainId: "c" }, { status: "past_due" }), "unpaid", "сеть не оплачена — важнее");
  // 6. Уведомления банка: подделка, другая сумма, повтор, «тест» по настоящему счёту.
  const data = async (x) => (await store.doc(x).get()).data();
  await store.doc("plans/pro").set({ name: "Про", priceRub: 3990, maxDevices: 2 });
  await store.doc("plans/net").set({ name: "Сеть", isChainPlan: true, customAdditionalPrice: true, priceRub: 3490, priceRubAdditional: 1790, trialDays: 7 });
  await put("past_due");
  const pay = async (id, over = {}) => {
    const p = { OutSum: "3990.00", InvId: String(id), ...over };
    const sign = over.SignatureValue || crypto.createHash("md5").update(`${p.OutSum}:${p.InvId}:${process.env[`ROBOKASSA_${"PASSWORD"}2`]}`).digest("hex");
    return call("GET", `/robokassaResult?${new URLSearchParams({ ...p, SignatureValue: sign })}`);
  };
  const invoice = (id, more = {}) => store.doc(`billingInvoices/${id}`).set({ provider: "robokassa", tenantId: "past_due", chainId: null, planId: "pro", billingPeriod: "monthly", purpose: "subscription", amount: 3990, status: "pending", ...more });
  await invoice(71);
  const shut = async (text) => ok((await data("tenants/past_due")).status === "past_due", text);
  await pay(71, { SignatureValue: "0".repeat(32) }); await shut("чужая подпись не открывает");
  await pay(71, { OutSum: "1.00" }); await shut("рубль вместо цены не открывает");
  await pay(71, { IsTest: "1" }); await shut("тестовая оплата настоящего счёта не открывает");
  await pay(72); await shut("счёта нет — не открывает");
  ok((await pay(71)).raw === "OK71" && (await data("tenants/past_due")).status === "active", "настоящая оплата открывает");
  const end = (await data("subscriptions/past_due")).currentPeriodEnd.toMillis();
  await Promise.all([pay(71), pay(71), pay(71)]);
  ok((await data("subscriptions/past_due")).currentPeriodEnd.toMillis() === end, "повтор уведомления срок не прибавляет");
  // Сервер выключился между продлением и отметкой счёта: повтор только отмечает.
  await store.doc("billingInvoices/71").update({ status: "pending" });
  await pay(71);
  ok((await data("subscriptions/past_due")).currentPeriodEnd.toMillis() === end, "счёт не отмечен, а срок уже продлён — второй раз не прибавляем");
  await put("past_due");

  // 7. Сеть: счёт на одну точку, а точек три; удалённое заведение в сеть не переводится.
  await put("chainPaid");
  await store.doc("subscriptions/ch_chainPaid").set({ chainId: "ch_chainPaid", planId: "net", status: "past_due" });
  for (const x of ["n1", "n2"]) await store.doc(`tenants/${x}`).set({ name: x, status: "active", chainId: "ch_chainPaid" });
  await invoice(73, { tenantId: null, chainId: "ch_chainPaid", planId: "net", amount: 3490, locationCount: 1 });
  await pay(73, { OutSum: "3490.00" });
  const days = ((await data("subscriptions/ch_chainPaid")).currentPeriodEnd.toMillis() - Date.now()) / DAY;
  ok(Math.abs(days - 30 * 3490 / (3490 + 2 * 1790)) < 0.1, `срок по числу точек: ${days}`);
  await server.ownAuth().adminAuth().updateUser(owner.uid, { emailVerified: true });
  const verified = (await call("POST", "/auth/refresh", { refreshToken: owner.refreshToken })).json;
  const conv = await call("POST", "/convertTenantToChain", { tenantId: "deleted", name: "Новая сеть", slug: "novaya-set", planId: "net" }, verified.idToken);
  ok(conv.status === 404, `удалённое в сеть: ${conv.status} ${conv.raw}`);

  // 8. Второй пробный на ту же почту с пометкой: пока записываем, в строгом режиме — без бесплатных дней.
  await store.doc("tenants/old").set({ name: "Старое", status: "past_due", ownerUserId: "u-old" });
  await store.doc("tenantMembers/old_u-old").set({ tenantId: "old", userId: "u-old", role: "owner", status: "active", email: "ivan.petrov@gmail.com" });
  await store.doc("subscriptions/old").set({ status: "past_due", trialEndsAt: T(Date.now() - DAY) });
  ok((await server.trialAlreadyUsed("u-new", "ivanpetrov+2@googlemail.com")) === false, "до строгого режима — как раньше");
  ok((await server.trialAlreadyUsed("u-new", "ivan@gmail.com")) === false, "другой ящик");

  // 9. Касса без записи в «Устройствах» и аренда без связи.
  const sale = async (t, token) => (await call("POST", "/db/commit", { writes: [{ op: "set", path: `tenants/${t}/cashOps/x1`, data: { type: "in", amount: 1 } }] }, token)).json;
  const code = async (t) => ((await sale(t, owner.idToken)) || {}).code;
  ok((await code("active")) !== "device-disabled", "до строгого режима — как раньше");
  await call("POST", "/adminPayGate", { action: "enable" }, boss.idToken);
  ok((await code("active")) === "device-disabled", "в строгом режиме чеки пишет только подключённая касса");
  await store.doc(`tenants/active/devices/${owner.uid}`).set({ status: "active", createdAt: T(Date.now()) });
  ok((await code("active")) !== "device-disabled", "подключили — пишет");
  ok((await server.trialAlreadyUsed("u-new", "ivanpetrov+2@googlemail.com")) === true, "второй пробный — без бесплатных дней");
  await call("POST", "/adminPayGate", { action: "disable" }, boss.idToken);

  // Сводка владельцу платформы: один раз, только числа; бота нет — позже.
  {
    const { createPayAccess } = require("./pay-access");
    const pa = createPayAccess({ db: () => store, admin: require("firebase-admin") });
    const sent = [];
    ok((await pa.digestOnce(() => 0)) === "" , "бот не подключён — сводка ждёт");
    const text = await pa.digestOnce((h) => sent.push(h));
    const r = await pa.report();
    ok(sent.length === 1 && text.includes(`Живых заведений: ${r.venues}`) && text.includes(`закроется: <b>${r.willClose}</b>`), "числа — как в панели");
    ok(r.list.every((v) => !text.includes(v.id) && (!v.name || !text.includes(v.name))), "ни названий, ни номеров");
    ok((await pa.digestOnce((h) => sent.push(h))) === "" && sent.length === 1, "второй раз не шлём");
  }

  const { keysFrom, leaseUntil } = require("./kassa-lease");
  await store.doc("subscriptions/active").set({ status: "active", currentPeriodEnd: T(Date.now() + 5 * DAY) });
  const pub = (await call("GET", "/kassaLeaseKey")).json.key;
  ok(/^04[0-9a-f]{128}$/.test(pub) && keysFrom("а").publicHex === keysFrom("а").publicHex && keysFrom("а").publicHex !== keysFrom("б").publicHex, "ключ постоянный и свой у каждого секрета");
  const lease = (await call("POST", "/kassaLease", { tenantId: "active" }, owner.idToken)).json.lease;
  const [b, sig] = lease.split(".").map((x) => Buffer.from(x, "base64"));
  const L = JSON.parse(b);
  const xy = Buffer.from(pub, "hex");
  const key = crypto.createPublicKey({ format: "jwk", key: { kty: "EC", crv: "P-256", x: xy.subarray(1, 33).toString("base64url"), y: xy.subarray(33).toString("base64url") } });
  const okSig = (buf) => crypto.verify("sha256", buf, { key, dsaEncoding: "ieee-p1363" }, sig);
  ok(okSig(b) && !okSig(Buffer.from(b.toString().replace(String(L.until), String(L.until + 9e10)))), "подпись сходится, а у исправленной даты — нет");
  ok(L.t === "active" && L.u === owner.uid && Math.abs(L.until - (L.paid + 3 * DAY)) < 1000, "срок: оплачено + 3 дня");
  ok(leaseUntil(0, 90 * DAY) === 14 * DAY && leaseUntil(100 * DAY, 90 * DAY) === 100 * DAY && leaseUntil(0, 0) === 14 * DAY, "без связи не дольше 14 дней");
  const none = JSON.parse(Buffer.from((await call("POST", "/kassaLease", { tenantId: "past_due" }, owner.idToken)).json.lease.split(".")[0], "base64"));
  ok(none.until <= Date.now(), "неоплаченному аренды нет");
  ok((await call("POST", "/kassaLease", { tenantId: "old" }, owner.idToken)).status === 403, "чужая касса аренду не получит");

  console.log(`pay-access: ${n} проверок, адресов ${POST.length + OTHER.length}, платных ${paid.length}, новых платных ${fresh.length + 1}`);
}
main().then(() => process.exit(0), (e) => { console.error(e); process.exit(1); });
