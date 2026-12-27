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
  ok(!((await store.doc("platformStatus/payGate").get()).data().grace || {}).nostatus, "оплатившему отсрочка не нужна — и напоминаний об оплате ему не будет");
  // Без понятной оплаты: неделю работают, и только потом закрываются.
  const taxes = async (t) => blocked(await call("POST", "/taxes", { tenantId: t, action: "get" }, owner.idToken));
  const gate = () => store.doc("platformStatus/payGate");
  const relook = async () => { for (const a of ["disable", "enable"]) await call("POST", "/adminPayGate", { action: a }, boss.idToken); };
  for (const s of ["lost", "orphan"]) {
    ok(!(await taxes(s)) && !(await write(s)), `${s}: отсрочка — работает`);
    const till = (await gate().get()).data().grace[s];
    ok(Math.abs(till - Date.now() - 7 * DAY) < 60000, `${s}: отсрочка неделя`);
    await gate().set({ grace: { [s]: Date.now() - 1000 } }, { merge: true });
  }
  await relook();
  ok((await gate().get()).data().grace.lost < Date.now(), "выключить и включить снова — отсрочка не продлевается");
  for (const s of ["lost", "orphan"]) {
    ok(await taxes(s), `${s}: отсрочка кончилась — закрыт`);
    ok(await write(s), `${s}: запись закрыта`);
  }
  // Кто платит, не закрывается, что бы ни случилось с отметками.
  const live = (more = {}) => ({ status: "active", currentPeriodEnd: T(Date.now() + 5 * DAY), ...more });
  await store.doc("subscriptions/orphan").set(live());
  await store.doc("subscriptions/lost").set({ status: "trial", trialEndsAt: T(Date.now() + DAY) });
  await relook();
  ok(!(await taxes("orphan")) && !(await write("orphan")), "сеть потеряна, а подписка действует — работает");
  ok(!(await taxes("lost")) && !(await write("lost")), "пробный период идёт — работает");
  await store.doc("tenants/lost").update({ status: require("firebase-admin").firestore.FieldValue.delete() });
  await relook();
  ok((await store.doc("tenants/lost").get()).data().status === "trial", "отметка снова взята из подписки");
  for (const [sub, text] of [[live({ currentPeriodEnd: T(Date.now() - 1000) }), "срок вышел"], [{ status: "past_due" }, "не оплачена"]]) {
    await store.doc("subscriptions/orphan").set(sub);
    await relook();
    ok(await taxes("orphan"), `подписка: ${text} — закрыт`);
  }
  await store.doc("subscriptions/lost").delete();
  await store.doc("tenants/lost").set({ name: "lost" });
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
  const sale = async (t, token) => (await call("POST", "/db/commit", { writes: [{ op: "set", path: `tenants/${t}/cashOps/${crypto.randomBytes(6).toString("hex")}`, data: { type: "deposit", amount: 1, cancelled: false, shiftId: "s" } }] }, token)).json;
  const code = async (t) => ((await sale(t, owner.idToken)) || {}).code;
  ok((await code("active")) !== "device-disabled", "до строгого режима — как раньше");
  await call("POST", "/adminPayGate", { action: "enable" }, boss.idToken);
  // Касса работает, а записи о ней нет: платящего не останавливаем.
  const mine = store.doc(`tenants/active/devices/${owner.uid}`);
  const features = (n) => store.doc("tenants/active/public/features").set({ maxDevices: n });
  await features(2);
  await store.doc("tenants/active/devices/d1").set({ status: "active", createdAt: T(1) });
  ok(!(await code("active")) && (await mine.get()).data().status === "active", "вписана в «Устройства» сама");
  ok(!(await code("active")), "и пишет дальше");
  await mine.delete();
  await features(1);
  ok(!(await code("active")) && !(await mine.get()).exists, "мест по тарифу нет — первую неделю всё равно пишет");
  await gate().set({ strictAt: T(Date.now() - 8 * DAY) }, { merge: true });
  ok((await code("active")) === "device-limit", "потом — обычный лимит тарифа");
  await features(2);
  await store.doc(`tenantMembers/active_${owner.uid}`).update({ status: "disabled" });
  ok(await code("active"), "удалённая касса сама не возвращается");
  ok(!(await mine.get()).exists, "и в «Устройства» не попадает");
  await store.doc(`tenantMembers/active_${owner.uid}`).update({ status: "active" });
  await mine.set({ status: "disabled", createdAt: T(Date.now()) });
  ok((await code("active")) === "device-disabled", "отключённая владельцем — закрыта");
  await mine.set({ status: "active", createdAt: T(Date.now()) });
  ok((await server.trialAlreadyUsed("u-new", "ivanpetrov+2@googlemail.com")) === true, "второй пробный — без бесплатных дней");
  await call("POST", "/adminPayGate", { action: "disable" }, boss.idToken);

  // Оплачено, а отметка «не оплачено» осталась — сервер открывает сам.
  {
    const st = async (x) => (await data(x)).status;
    await store.doc("tenants/r1").set({ name: "r1", status: "past_due" });
    await store.doc("subscriptions/r1").set(live());
    await store.doc("chains/rc").set({ name: "rc", status: "past_due" });
    await store.doc("subscriptions/rc").set(live({ chainId: "rc" }));
    await store.doc("tenants/r2").set({ name: "r2", status: "past_due", chainId: "rc" });
    await store.doc("tenants/r3").set({ name: "r3", status: "suspended" });
    await store.doc("subscriptions/r3").set(live());
    await store.doc("tenants/r4").set({ name: "r4", status: "past_due" });
    await store.doc("subscriptions/r4").set(live({ currentPeriodEnd: T(Date.now() - 1000) }));
    await store.doc("tenants/r5").set({ name: "r5", status: "past_due" });
    await store.doc("subscriptions/r5").set({ status: "active" });
    await server.runExpireSubscriptions();
    ok(await st("tenants/r1") === "active" && await st("chains/rc") === "active" && await st("tenants/r2") === "active", "оплаченные открыты: заведение, сеть, точка");
    ok(await st("tenants/r3") === "suspended", "заблокированное платформой не открываем");
    ok(await st("tenants/r4") === "past_due" && await st("subscriptions/r4") === "past_due" && await st("tenants/r5") === "past_due", "срок вышел или неизвестен — закрыто");
    // Оплата в ту же секунду, что и закрытие: кто бы ни успел, касса у оплатившего работает.
    for (let i = 0; i < 25; i++) {
      await store.doc("tenants/race").set({ name: "race", status: "active" });
      await store.doc("subscriptions/race").set({ status: "active", planId: "pro", currentPeriodEnd: T(Date.now() - 1000) });
      await store.doc(`billingInvoices/${900 + i}`).set({ provider: "robokassa", tenantId: "race", chainId: null, planId: "pro", billingPeriod: "monthly", purpose: "subscription", amount: 3990, status: "pending", createdAt: T(Date.now()) });
      await Promise.all([server.runExpireSubscriptions(), new Promise((r) => setTimeout(r, i % 5)).then(() => pay(900 + i))]);
      if (await st("tenants/race") !== "active" || await st("subscriptions/race") !== "active") ok(false, `гонка ${i}: ${await st("tenants/race")} / ${await st("subscriptions/race")}`);
    }
    for (const x of ["r1", "r2", "r3", "r4", "r5", "race"]) await store.doc(`tenants/${x}`).delete();
    await store.doc("subscriptions/past_due").set({ status: "past_due" });
    for (const s of Object.keys(STATES)) await put(s);
  }

  // Включение само, один раз: никто из работающих не закрылся, итог — в бот.
  {
    const { createPayAccess } = require("./pay-access");
    const admin = require("firebase-admin");
    const sent = [];
    const good = async () => ({ ok: true, checks: [{ level: "ok", title: "а", text: "б" }] });
    const send = (h) => sent.push(h);
    await gate().delete();
    await store.doc("tenants/lost").set({ name: "Потеряшка" });
    const works = async () => { const o = []; for (const t of Object.keys(STATES)) if (!(await taxes(t))) o.push(t); return o.join(); };
    const was = await works();
    const done = await server.startStrictPay({ check: good, send });
    ok(done.on === true && done.bad === 0 && (await gate().get()).data().strict === true, JSON.stringify(done));
    ok((await works()) === was, "кто работал до включения, работает и после");
    ok(sent.length === 1 && sent[0].includes("никто не закрылся") && sent[0].includes("Робокасса отвечает") && !sent[0].includes("Потеряшка"), sent[0]);
    await call("POST", "/adminPayGate", { action: "disable" }, boss.idToken);
    ok((await server.startStrictPay({ check: good, send })) === null && (await gate().get()).data().strict === false && sent.length === 1, "владелец выключил — сам не включится");
    const health = (await call("GET", "/health")).json.schema.pay;
    ok(health.strict === false && health.robokassa === true, JSON.stringify(health));
    ok((await server.startStrictPay({ check: async () => ({ checks: [{ level: "bad", title: "а", text: "б" }] }), send }), (await call("GET", "/health")).json.schema.pay.robokassa) === false, "Робокасса настроена неверно — видно");
    const pays = (level) => async () => ({ checks: [{ level, title: "Пароль <1>", text: "б" }] });
    sent.length = 0;
    ok(await server.watchRobokassa({ check: pays("ok"), send }) && await server.watchRobokassa({ check: pays("warn"), send }) && !sent.length, "принимает или просто не ответила — молчим");
    ok(!(await server.watchRobokassa({ check: pays("bad"), send })) && sent.length === 1 && sent[0].includes("Пароль &lt;1&gt;"), "перестала принимать — тревога");
    // Проверка после включения не прошла — режим выключается обратно.
    let writes = 0;
    const broken = new Proxy(store, { get(o, k) {
      if (k !== "collection") return typeof o[k] === "function" ? o[k].bind(o) : o[k];
      return (c) => { const col = o.collection(c); if (c !== "platformStatus") return col; return { doc: (id) => { const ref = col.doc(id); return { get: () => ref.get(), set: (d, m) => { writes++; if (d.grace) d.grace = {}; return ref.set(d, m); } }; } }; };
    } });
    await gate().delete();
    const bad = await createPayAccess({ db: () => broken, admin }).enableOnce("t");
    ok(writes && bad.on === false && bad.bad > 0 && (await gate().get()).data().strict === false, `откат: ${JSON.stringify(bad)}`);
    // Напоминание — только когда отсрочка скоро кончится.
    const pa = (at) => createPayAccess({ db: () => store, admin, now: () => at });
    await gate().delete();
    await pa(Date.now()).setStrict(true, "t");
    ok((await pa(Date.now()).graceReminder(send)) === "", "рано напоминать");
    const text = await pa(Date.now() + 5 * DAY).graceReminder(send);
    ok(text.includes("без понятной оплаты") && !text.includes("Потеряшка"), text);
    await gate().delete();
    await call("POST", "/adminPayGate", { action: "disable" }, boss.idToken);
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
