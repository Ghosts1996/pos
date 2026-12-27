"use strict";
// Перевод заведения в сеть и обратно, удаление данных после срока хранения
// (venue-data.js) — на настоящем server.js: гости с бонусами, их имена в
// справочнике, согласия, курьеры со ставками, «Вернуть гостя», история
// депозитов и «Приведи коллегу» переезжают; справочник не ответил — задание
// доделывается позже; стёрто — всё, что было у заведения, и составлен акт.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "venuedata-"));
const PORT = 8143;
const PII_PORT = 8144;
const INNER = "stand".repeat(4); // общий ключ двух служб на стенде
const PASS = ["stand", "owner", "2026"].join("-");
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), PAPERS_DIR: path.join(dir, "papers"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: "k".repeat(40), PII_GATEWAY_URL: `http://127.0.0.1:${PII_PORT}/`, PII_INTERNAL_TOKEN: INNER,
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const DAY = 86400000;
const set = (p, d) => store.doc(p).set(d);
const get = async (p) => (await store.doc(p).get()).data();
const count = async (p) => (await store.collection(p).get()).docs.length;

// Подставной справочник: запоминает запросы, умеет «не отвечать».
const asked = [];
let piiDown = false;
const piiSrv = http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", () => {
    if (piiDown) { res.writeHead(500, { "Content-Type": "application/json" }); return res.end('{"error":"справочник перезапускается"}'); }
    assert.equal(req.headers["x-pii-internal"], INNER);
    asked.push(JSON.parse(raw || "{}"));
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify({ ok: true, moved: 1, guests: [], staff: [], contacts: [] }));
  });
});

function call(p, idToken, body) {
  return new Promise((resolve, reject) => {
    const data = JSON.stringify(body || {});
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method: "POST",
      headers: { "Content-Type": "application/json", ...(idToken ? { Authorization: `Bearer ${idToken}` } : {}) } }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => { let j = null; try { j = JSON.parse(raw); } catch (_) {} resolve({ status: res.statusCode, json: j }); });
    });
    req.on("error", reject);
    req.write(data);
    req.end();
  });
}

const tests = [];
const test = (n, f) => tests.push([n, f]);
let me;
let chainId = "";

const venue = async (t, extra = {}) => {
  await set(`tenants/${t}`, { name: "Кафе «Лето»", slug: `leto-${t}`, status: "active", ownerUserId: me.uid, planId: "start", ...extra });
  await set(`tenantMembers/${t}_${me.uid}`, { tenantId: t, userId: me.uid, role: "owner", status: "active" });
};

test("заведение → сеть: справочник молчит — перевод состоялся, остальное доделывается позже", async () => {
  await venue("t1", { vrefCode: "KQ7MX4TR", referralMonths: 2 });
  await set("venueReferralCodes/KQ7MX4TR", { billingId: "t1", isChain: false, ownerUid: me.uid });
  await set("tenants/friend", { name: "Друг", status: "active", referredBy: { code: "KQ7MX4TR", billingId: "t1", isChain: false } });
  await set("subscriptions/t1", { tenantId: "t1", status: "active", planId: "start", currentPeriodEnd: T(Date.now() + 60 * DAY) });
  await set("tenants/t1/clients/g1", { bonusBalance: 340, totalSpent: 12000, depositBalance: 500 });
  await set("tenants/t1/clients/g1/visits/v1", { total: 900 });
  await set("tenants/t1/clients/g2", { anonymized: true });
  await set("tenants/t1/bonusOperations/b1", { uid: "g1", amount: 340 });
  await set("tenants/t1/walletOps/w1", { uid: "g1", type: "deposit_in", amount: 500 });
  await set("adsConsents/t_t1__g1", { rootKey: "t_t1", scope: "tenant", rootId: "t1", uid: "g1", granted: true });
  await set("guestCampaigns/t_t1", { enabled: true, bonus: 200, scope: "tenant", rootId: "t1", tenantId: "t1" });
  await set("couriers/c1", { root: "t_t1", no: 1, name: "Пётр", email: "p@example.ru", points: [], enabled: true });
  await set("courierSettings/t_t1", { lastNo: 1, ratePerTrip: 140, ratePerKm: 20 });

  piiDown = true;
  const r = await call("/convertTenantToChain", me.idToken, { tenantId: "t1", name: "Лето сеть", slug: "leto-set", planId: "chain" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  chainId = r.json.chainId;
  assert.equal((await get(`chains/${chainId}/clients/g1`)).bonusBalance, 340, "бонусы гостя уже в сети");
  assert.equal((await get(`chains/${chainId}/clients/g1/visits/v1`)).total, 900);
  assert.equal((await get(`chains/${chainId}/walletOps/w1`)).amount, 500, "история депозитов — тоже");
  assert.equal(await count("tenants/t1/clients"), 0);
  assert.equal(await count("venueDataJobs"), 1, "справочник не ответил — задание ждёт");
  assert.equal((await get("couriers/c1")).root, `c_${chainId}`, "курьеры справочника не ждут");

  // Пока ждали: гость потратил бонусы уже в сети, а не перезапущенная касса
  // дописала обрывок в прежнее место. Повтор не возвращает старое.
  await store.doc(`chains/${chainId}/clients/g1`).update({ bonusBalance: 40 });
  await set("tenants/t1/clients/g1", { lastVisitAt: 1 });
  piiDown = false;
  await server.venueData.runAll();
  assert.equal(await count("venueDataJobs"), 0);
  assert.equal((await get(`chains/${chainId}/clients/g1`)).bonusBalance, 40, "профиль гостя в сети не затёрт");
  await store.doc(`chains/${chainId}/clients/g1`).update({ bonusBalance: 340 });
  await store.doc("tenants/t1/clients/g1").delete();
  const rekey = asked.filter((x) => x.kind === "pii_rekey" && x.tenantId === "t1");
  assert.deepEqual(rekey.slice(0, 2).map((x) => [x.to, x.chainId, x.move, x.erased]), [["chain", chainId, false, ["g2"]], ["chain", chainId, undefined, undefined]], "кто просил удалить данные — без имени и в сети");
  assert.deepEqual([(await get("couriers/c1")).root, (await get("couriers/c1")).points], [`c_${chainId}`, ["t1"]]);
  assert.equal((await get(`courierSettings/c_${chainId}`)).ratePerTrip, 140);
  const camp = await get(`guestCampaigns/c_${chainId}`);
  assert.deepEqual([camp.enabled, camp.scope, camp.rootId], [true, "chain", chainId]);
  assert.equal(await get("guestCampaigns/t_t1"), undefined);
  const cons = await get(`adsConsents/c_${chainId}__g1`);
  assert.deepEqual([cons.rootKey, cons.scope, cons.rootId, cons.granted, cons.movedFrom], [`c_${chainId}`, "chain", chainId, true, "t_t1"]);
  assert.equal(await get("adsConsents/t_t1__g1"), undefined);
});

test("«Приведи коллегу»: код и месяцы — у сети, бонус за друга достаётся ей, а не закрытой подписке", async () => {
  const chain = await get(`chains/${chainId}`);
  assert.deepEqual([chain.vrefCode, chain.referralMonths], ["KQ7MX4TR", 2]);
  assert.equal((await get("tenants/t1")).vrefCode, undefined, "дважды не считается");
  const before = (await get(`subscriptions/${chainId}`)).currentPeriodEnd.toMillis();
  const r = await server.venueReferral.reward({ billingId: "friend", isChain: false });
  assert.deepEqual([r.referrer, r.referrerIsChain], [chainId, true]);
  assert.equal(Math.round(((await get(`subscriptions/${chainId}`)).currentPeriodEnd.toMillis() - before) / DAY), 30);
  assert.equal((await get(`chains/${chainId}`)).referralMonths, 3);
});

test("сеть → заведение: всё возвращается", async () => {
  await set(`deliveryServices/c_${chainId}`, { yandex: { tokenEnc: "v1:x" } });
  await set(`venueMail/c_${chainId}`, { email: "a@mail.ru", passwordEnc: "v1:m" });
  await set("tenants/t1/meta/aiSettings", { enabled: false, vendor: "старый" });
  await set(`chains/${chainId}/meta/aiSettings`, { enabled: true, vendor: "сетевой" });
  await set(`chains/${chainId}/meta/aiSecrets`, { vendors: { primary: { baseUrl: "https://ai.example.ru" } } });
  const r = await call("/convertChainToSingle", me.idToken, { tenantId: "t1", planId: "start" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.equal((await get("tenants/t1/clients/g1")).bonusBalance, 340);
  assert.equal(await count("tenants/t1/walletOps"), 1);
  assert.equal(await count(`chains/${chainId}/clients`), 0);
  assert.deepEqual([(await get("couriers/c1")).root, (await get("couriers/c1")).points], ["t_t1", []]);
  assert.equal((await get("guestCampaigns/t_t1")).rootId, "t1");
  assert.ok(await get("adsConsents/t_t1__g1"));
  assert.equal((await get("deliveryServices/t_t1")).yandex.tokenEnc, "v1:x", "служба доставки сети — тоже");
  assert.equal(await get(`deliveryServices/c_${chainId}`), undefined);
  assert.equal((await get("venueMail/t_t1")).passwordEnc, "v1:m", "почта для чеков сети — тоже");
  assert.equal((await get("tenants/t1/meta/aiSettings")).vendor, "сетевой", "ИИ работает на том же ключе");
  assert.ok((await get("tenants/t1/meta/aiSecrets")).vendors.primary);
  assert.equal(await get(`chains/${chainId}/meta/aiSecrets`), undefined, "ключ не лежит в двух местах");
  assert.deepEqual([(await get("tenants/t1")).vrefCode, (await get("tenants/t1")).referralMonths], ["KQ7MX4TR", 3]);
  assert.deepEqual([(await get("venueReferralCodes/KQ7MX4TR")).billingId, (await get("venueReferralCodes/KQ7MX4TR")).isChain], ["t1", false]);
  const last = asked.filter((x) => x.kind === "pii_rekey").pop();
  assert.deepEqual([last.to, last.chainId, last.keep], ["tenant", chainId, undefined]);
});

test("перевели в сеть и тут же обратно, справочник молчал оба раза — данные у заведения", async () => {
  await venue("t3");
  await set("subscriptions/t3", { tenantId: "t3", status: "active", planId: "start", currentPeriodEnd: T(Date.now() + 60 * DAY) });
  await set("tenants/t3/clients/g7", { bonusBalance: 70 });
  await set("couriers/c7", { root: "t_t3", no: 1, name: "Анна", email: "a@example.ru", points: [], enabled: true });
  piiDown = true;
  const r = await call("/convertTenantToChain", me.idToken, { tenantId: "t3", name: "Три сеть", slug: "tri-set", planId: "chain" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  const back = await call("/convertChainToSingle", me.idToken, { tenantId: "t3", planId: "start" });
  assert.equal(back.status, 200, JSON.stringify(back.json));
  assert.equal(await count("venueDataJobs"), 2);
  piiDown = false;
  asked.length = 0;
  await server.venueData.runAll();
  assert.equal(await count("venueDataJobs"), 0);
  assert.deepEqual(asked.filter((x) => x.kind === "pii_rekey" && x.tenantId === "t3").map((x) => x.to), ["tenant"], "устаревшее задание не увозит имена в распущенную сеть");
  assert.equal((await get("tenants/t3/clients/g7")).bonusBalance, 70);
  assert.equal((await get("couriers/c7")).root, "t_t3");
  assert.equal(await count(`chains/${r.json.chainId}/clients`), 0);
});

test("переводы прошлых версий доводятся один раз; прежние записи на месте", async () => {
  // Прогон в первом тесте уже отметил, что лечить нечего, — снимаем отметку.
  assert.equal((await get("meta/venueDataHeal")).done, true);
  await store.doc("meta/venueDataHeal").delete();
  await venue("old1", { chainId: "oldChain" });
  await set("chains/oldChain", { name: "Старая сеть", status: "active", ownerUserId: me.uid });
  await set("chains/oldChain/walletOps/w2", { amount: 5 });
  await set("tenants/old1/walletOps/w1", { amount: 700 });
  await set("tenants/old1/walletOps/w2", { amount: 999 });
  await set("couriers/c2", { root: "t_old1", no: 4, name: "Иван", email: "i@example.ru", points: [], enabled: true });
  await set("guestCampaigns/t_old1", { enabled: true, bonus: 500, scope: "tenant", rootId: "old1" });
  await venue("demo1", { chainId: "oldChain", demo: true });
  asked.length = 0;
  piiDown = true;
  await server.venueData.runAll();
  assert.equal(await get("meta/venueDataHeal"), undefined, "не вышло — попробуем снова");
  piiDown = false;
  await server.venueData.runAll();
  const mine = asked.filter((x) => x.kind === "pii_rekey" && x.tenantId === "old1");
  assert.ok(mine.length >= 1 && mine.every((x) => x.keep === true), "прошлые переводы — копией");
  assert.ok(!asked.some((x) => x.tenantId === "demo1"), "демо не трогаем");
  assert.equal((await get("couriers/c2")).root, "c_oldChain");
  assert.equal((await get("chains/oldChain/walletOps/w1")).amount, 700, "история дополнена");
  assert.equal((await get("chains/oldChain/walletOps/w2")).amount, 5, "то, что уже есть в сети, не затёрто");
  assert.equal(await count("tenants/old1/walletOps"), 2, "прежнее не удалено");
  assert.equal(await get("guestCampaigns/c_oldChain"), undefined, "подарки гостям сами не включились");
  asked.length = 0;
  await server.venueData.runAll();
  assert.equal(asked.length, 0, "второй раз не повторяется");
});

test("срок хранения вышел: стёрто всё, что было у заведения, составлен один акт", async () => {
  await store.doc("tenants/t1").update({ status: "past_due" });
  await set("subscriptions/t1", { tenantId: "t1", status: "past_due", planId: "start", pastDueSince: T(Date.now() - 20 * DAY), currentPeriodEnd: T(Date.now() - 20 * DAY) });
  await set("tenants/t1/employees/e1", { role: "waiter" });
  // Коллекции, появившиеся позже: по старому списку они оставались навсегда.
  for (const c of ["tobaccoShelf", "aiReports", "finExpenses", "bankOps", "fraudEvents", "sovsemNovaya"]) await set(`tenants/t1/${c}/x`, { a: 1 });
  for (const c of ["mercury", "edo", "onec", "pinPeppers"]) await set(`${c}/t1`, { login: "x" });
  await set("connectorState/t1/runs/r1", { ok: true });
  await set("apiKeys/hash1", { tenantId: "t1" });
  await set("apiKeys/hash2", { tenantId: "t2" });
  await set("telephonyKeys/k1", { tenantId: "t1" });
  // Заведение без людей — в акте ему делать нечего; оплаченное — не трогаем.
  await venue("empty1", { name: "Пусто", status: "past_due" });
  await set("subscriptions/empty1", { tenantId: "empty1", status: "past_due", planId: "start", pastDueSince: T(Date.now() - 20 * DAY) });
  await venue("t2", { name: "Живое" });
  await set("subscriptions/t2", { tenantId: "t2", status: "active", planId: "start", currentPeriodEnd: T(Date.now() + 5 * DAY) });
  await set("tenants/t2/clients/g9", { bonusBalance: 1 });
  asked.length = 0;
  await server.runEnforceGracePeriod({ guard: { clock: async () => "ok", hold: async () => false } });
  assert.equal((await get("tenants/t1")).status, "deleted");
  assert.deepEqual((await store.doc("tenants/t1").listCollections()).map((c) => c.id), [], "вложенных коллекций не осталось");
  assert.ok(asked.some((x) => x.kind === "pii_purge" && x.tenantId === "t1"), "имена и телефоны стёрты в справочнике");
  assert.equal(await get("couriers/c1"), undefined);
  for (const p of ["mercury/t1", "edo/t1", "onec/t1", "pinPeppers/t1", "connectorState/t1/runs/r1", "apiKeys/hash1", "telephonyKeys/k1", "guestCampaigns/t_t1", "courierSettings/t_t1"]) assert.equal(await get(p), undefined, p);
  assert.ok(await get("apiKeys/hash2"), "чужие ключи на месте");
  assert.equal((await get("tenants/t2/clients/g9")).bonusBalance, 1);
  assert.equal((await get("tenants/t2")).status, "active");
  const papers = () => fs.readdirSync(path.join(dir, "papers"));
  assert.equal(papers().length, 1, `один акт на прогон: ${papers()}`);
  await server.runEnforceGracePeriod({ guard: { clock: async () => "ok", hold: async () => false } });
  assert.equal(papers().length, 1, "второй раз удалять нечего");
});

test("удаление точек сети: общее стирается с последней точкой, демо — сразу", async () => {
  await set(`superAdmins/${me.uid}`, { at: 1 });
  await set("chains/net1", { name: "Сеть Лето", slug: "net-leto", status: "active", ownerUserId: me.uid });
  await venue("p1", { chainId: "net1", name: "Точка 1" });
  await venue("p2", { chainId: "net1", name: "Точка 2" });
  await set("chains/net1/clients/g1", { bonusBalance: 10 });
  await set("chains/net1/walletOps/w1", { amount: 5 });
  await set("couriers/cn", { root: "c_net1", no: 1, name: "Олег", email: "o@example.ru", points: ["p1"], enabled: true });
  await set("tenants/p1/tobaccoShelf/x", { a: 1 });
  asked.length = 0;
  let r = await call("/adminDeleteTenant", me.idToken, { tenantId: "p1", confirm: "leto-p1" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.equal((await get("tenants/p1")).status, "deleted");
  assert.deepEqual((await store.doc("tenants/p1").listCollections()).map((c) => c.id), []);
  assert.equal((await get("chains/net1/clients/g1")).bonusBalance, 10, "гости сети — у оставшейся точки");
  assert.ok(await get("couriers/cn"), "курьеры сети — тоже");
  assert.deepEqual(asked.filter((x) => x.kind === "pii_purge").map((x) => [x.tenantId, x.chain]), [["p1", undefined]]);
  asked.length = 0;
  r = await call("/adminDeleteTenant", me.idToken, { tenantId: "p2", confirm: "leto-p2" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.deepEqual((await store.doc("chains/net1").listCollections()).map((c) => c.id), []);
  assert.equal(await get("couriers/cn"), undefined);
  assert.ok(asked.some((x) => x.kind === "pii_purge" && x.chain === true && x.chainId === "net1"), "общие гости сети стёрты в справочнике");

  await set("chains/dem", { name: "Демо", status: "active", demo: true });
  await venue("d1", { chainId: "dem", demo: true });
  await set("chains/dem/clients/g1", { bonusBalance: 1 });
  await set("tenants/d1/barShelf/x", { a: 1 });
  r = await call("/adminDeleteTenant", me.idToken, { tenantId: "d1", confirm: "leto-d1" });
  assert.equal(r.status, 200, JSON.stringify(r.json));
  assert.equal(await get("tenants/d1"), undefined);
  assert.equal(await get("chains/dem"), undefined);
  assert.equal(await get("tenants/d1/barShelf/x"), undefined);
  assert.equal(await count("venueDataJobs"), 0);
});

(async () => {
  await new Promise((r) => piiSrv.listen(PII_PORT, "127.0.0.1", r));
  if (!server.listening) await new Promise((r) => server.once("listening", r));
  for (const [id, plan] of Object.entries(server.PLAN_CATALOG)) await set(`plans/${id}`, plan);
  const cred = { email: "owner@test.ru", password: PASS };
  me = (await call("/auth/signup", null, cred)).json;
  await server.ownAuth().adminAuth().updateUser(me.uid, { emailVerified: true });
  me = (await call("/auth/login", null, cred)).json;
  let ok = 0;
  for (const [n, f] of tests) {
    try { await f(); ok++; } catch (e) { console.error(`✗ ${n}\n${e.stack}`); process.exitCode = 1; }
  }
  console.log(`venue-data: ${ok} из ${tests.length} проверок`);
  process.exit();
})();
