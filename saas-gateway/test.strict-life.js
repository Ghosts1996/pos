"use strict";
/**
 * Жизнь подписки в строгом режиме, через настоящие адреса сервера: новое
 * заведение, пробный срок, оплаты за месяц, полгода и год, раннее и позднее
 * продление, просрочка, сеть. Кто заплатил — работает, срок — до дня.
 */
const crypto = require("crypto"), fs = require("fs"), http = require("http"), os = require("os"), path = require("path");
const assert = require("assert/strict");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "strict-"));
const word = "PASS" + "WORD";
Object.assign(process.env, {
  PORT: "8098", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: `${dir}/d.sqlite`, SUPPORT_DB_FILE: `${dir}/s.json`, AUTH_DB_FILE: `${dir}/a.json`,
  BACKUP_DIR: `${dir}/b`, DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", PII_GATEWAY_URL: "http://127.0.0.1:1/", TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
  ROBOKASSA_LOGIN: "shop", [`ROBOKASSA_${word}1`]: crypto.randomBytes(8).toString("hex"), [`ROBOKASSA_${word}2`]: crypto.randomBytes(8).toString("hex"),
});
global.fetch = async () => { throw new Error("наружу нельзя"); };
const server = require("./server.js");
const admin = require("firebase-admin");
const store = server.localDataStore();
const T = (x) => admin.firestore.Timestamp.fromMillis(x);
const DAY = 86400000;
let n = 0;
const ok = (x, t) => { n++; assert.ok(x, t); };
const call = (method, p, body, token) => new Promise((done, fail) => {
  const q = http.request({ hostname: "127.0.0.1", port: 8098, path: p, method, headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (r) => {
    let raw = ""; r.on("data", (c) => (raw += c)); r.on("end", () => { let json = null; try { json = JSON.parse(raw); } catch (_) { /* текст */ } done({ status: r.statusCode, raw, json }); });
  });
  q.on("error", fail); q.end(body ? JSON.stringify(body) : undefined);
});
const get = async (x) => (await store.doc(x).get()).data() || {};

async function person(email) {
  const u = (await call("POST", "/auth/signup", { email, [word.toLowerCase()]: crypto.randomBytes(9).toString("hex") })).json;
  await server.ownAuth().adminAuth().updateUser(u.uid, { emailVerified: true });
  return { uid: u.uid, token: (await call("POST", "/auth/refresh", { refreshToken: u.refreshToken })).json.idToken };
}
async function main() {
  await new Promise((r) => setTimeout(r, 300));
  for (const [id, p] of Object.entries(server.PLAN_CATALOG)) await store.doc(`plans/${id}`).set(p); // настоящая сетка цен
  const plans = (await store.collection("plans").get()).docs.map((d) => ({ ...d.data(), id: d.id })).filter((p) => Number(p.priceRub) > 0)
    .sort((x, y) => x.priceRub - y.priceRub);
  const single = plans.find((p) => !p.isChainPlan), net = plans.find((p) => p.isChainPlan);
  ok(single && net, "тарифы есть");
  const boss = await person("boss@life.ru");
  await store.doc(`superAdmins/${boss.uid}`).set({ role: "owner", createdAt: T(Date.now()) });
  ok((await call("POST", "/adminPayGate", { action: "enable" }, boss.token)).json.strict === true, "строгий режим включён");

  // Касса подключена и пишет чеки — или нет.
  const works = async (tid, who) => {
    const r = await call("POST", "/db/commit", { writes: [{ op: "set", path: `tenants/${tid}/cashOps/${crypto.randomBytes(6).toString("hex")}`, data: { type: "deposit", amount: 1, cancelled: false, shiftId: "s" } }] }, who.token);
    const db = r.status === 200;
    const api = (await call("POST", "/taxes", { tenantId: tid, action: "get" }, who.token)).status !== 402;
    assert.equal(db, api, `${tid}: касса ${r.raw.slice(0, 200)}, а кабинет — наоборот`);
    return db;
  };
  /** Прошло days дней: сдвигаем сроки назад и запускаем задачи сервера. */
  const pass = async (id, days) => {
    const ref = store.doc(`subscriptions/${id}`), s = await get(`subscriptions/${id}`), up = {};
    for (const k of ["trialEndsAt", "currentPeriodEnd", "pastDueSince", "currentPeriodStart", "freeUntil", "startedAt", "extraDayUntil"]) if (s[k] && s[k].toMillis) up[k] = T(s[k].toMillis() - days * DAY);
    await ref.update(up);
    await server.runExpireSubscriptions();
    await new Promise((r) => setTimeout(r, 5));
  };
  const left = async (id) => { const s = await get(`subscriptions/${id}`); return ((s.status === "trial" ? s.trialEndsAt : s.currentPeriodEnd).toMillis() - Date.now()) / DAY; };
  const near = (a, b) => Math.abs(a - b) < 0.02;
  const notify = (id, sum) => {
    const sig = crypto.createHash("md5").update(`${sum}:${id}:${process.env[`ROBOKASSA_${word}2`]}`).digest("hex");
    return call("GET", `/robokassaResult?${new URLSearchParams({ OutSum: sum, InvId: id, SignatureValue: sig })}`);
  };
  /** Кабинет → «Оплатить» → Робокасса → уведомление. Возвращает сумму. */
  const pay = async (who, body) => {
    const c = await call("POST", "/createCheckoutSession", { returnUrl: "https://zalpos.ru/", ...body }, who.token);
    assert.equal(c.status, 200, `счёт: ${c.raw}`);
    const inv = await get(`billingInvoices/${c.json.paymentId}`);
    const sum = Number(inv.amount).toFixed(2);
    ok(new URL(c.json.confirmationUrl).searchParams.get("OutSum") === sum, "в ссылке та же сумма, что в счёте");
    const r = await Promise.all([1, 2, 3].map(() => notify(c.json.paymentId, sum)));
    ok(r.every((x) => x.raw === `OK${c.json.paymentId}`), `уведомление принято: ${r[0].raw}`);
    return Number(inv.amount);
  };

  // 1. Новое заведение: пробный срок, просрочка, оплата.
  const anna = await person("anna@life.ru");
  const made = await call("POST", "/createTenant", { name: "Кафе Анна", slug: "anna-life", planId: single.id }, anna.token);
  ok(made.status === 200, `создано: ${made.raw}`);
  const a = made.json.tenantId;
  const trial = Number(single.trialDays) || 7;
  ok(near(await left(a), trial) && await works(a, anna), `новое: пробных дней ${trial}, работает`);
  await pass(a, trial - 1);
  ok(await works(a, anna), "последний пробный день — работает");
  await pass(a, 1.01);
  ok(!(await works(a, anna)) && (await get(`tenants/${a}`)).status === "past_due", "пробный кончился — просит оплату");
  const more = (tid, who) => call("POST", "/extraDay", { tenantId: tid }, who.token);
  const sinceA = (await get(`subscriptions/${a}`)).pastDueSince.toMillis();
  // «Продлить на 24 часа»: две кассы нажали разом — сутки одни.
  const two = await Promise.all([more(a, anna), more(a, anna)]);
  ok(two.every((r) => r.status === 200 && r.json.until === two[0].json.until), `сутки: ${two.map((r) => r.raw)}`);
  ok(near(await left(a), 1) && await works(a, anna), "сутки идут — касса работает");
  ok((await call("POST", "/changePlan", { tenantId: a, planId: "pro" }, anna.token)).status >= 400, "за бесплатные сутки тариф не поднять");
  const again = await call("POST", "/createTenant", { name: "Кафе Анна ноль", slug: "anna-nol", planId: single.id }, anna.token);
  await server.runExpireSubscriptions();
  ok(again.status === 200 && !(await works(again.json.tenantId, anna)) && (await more(again.json.tenantId, anna)).status === 409, "второго пробного срока за счёт суток нет");
  await pass(a, 0.9);
  ok(await works(a, anna), "к утру — ещё работает");
  await pass(a, 0.2);
  ok(!(await works(a, anna)), "сутки прошли — закрыто");
  const no = await more(a, anna);
  ok(no.status === 409 && /оплатите/i.test(no.json.error) && !(await works(a, anna)), `второй раз до оплаты — нельзя: ${no.raw}`);
  ok(Math.abs((await get(`subscriptions/${a}`)).pastDueSince.toMillis() - (sinceA - 1.1 * DAY)) < 1000, "срок до удаления данных сутки не сдвигают");
  const DAYS = { monthly: 30, semiannual: 182, yearly: 365 };
  const price = await pay(anna, { tenantId: a, planId: single.id, billingPeriod: "monthly" });
  ok(price === Number(single.priceRub) && near(await left(a), 30) && await works(a, anna), `оплатил ${price} ₽ — открылось на 30 дней (три уведомления — один срок): ${await left(a)}`);

  // 2. Продление раньше срока и после просрочки, все периоды.
  await pass(a, 10);
  for (const [period, days] of Object.entries(DAYS)) {
    const was = await left(a);
    await pay(anna, { tenantId: a, planId: single.id, billingPeriod: period });
    ok(near(await left(a), was + days), `${period}: было ${was}, прибавилось ${days}: ${await left(a)}`);
  }
  const all = await left(a);
  await pass(a, all - 0.5);
  ok(await works(a, anna), "за полдня до конца — работает");
  await pass(a, 0.6);
  ok(!(await works(a, anna)), "срок вышел — закрыто");
  await pass(a, 5);
  ok((await more(a, anna)).status === 200 && await works(a, anna) && near(await left(a), 1), "после оплаты сутки снова доступны");
  await pass(a, 0.5);
  await pay(anna, { tenantId: a, planId: single.id, billingPeriod: "monthly" });
  ok(near(await left(a), 30.5) && await works(a, anna), `заплатил утром — 30 дней и остаток суток: ${await left(a)}`);
  ok(!(await get(`subscriptions/${a}`)).extraDayUntil, "после оплаты строки «сутки» нет");
  await pass(a, 0.5);
  ok((await more(a, anna)).status === 409, "оплаченному продлевать нечего");

  // 3. Другой тариф: доплаченное не теряется и не дарится.
  const other = plans.find((p) => !p.isChainPlan && Number(p.priceRub) > Number(single.priceRub));
  if (other) {
    await pay(anna, { tenantId: a, planId: other.id, billingPeriod: "monthly" });
    const want = 30 + 30 * Number(single.priceRub) / Number(other.priceRub);
    ok(near(await left(a), want) && (await get(`subscriptions/${a}`)).planId === other.id, `перешёл на дороже: 30 дней + остаток по новой цене = ${want}: ${await left(a)}`);
  }

  // 4. Второе бесплатное начало тем же человеком — нет; первое у другого — да.
  const second = await call("POST", "/createTenant", { name: "Кафе Анна два", slug: "anna-dva", planId: single.id }, anna.token);
  ok(second.status === 200, second.raw);
  const boris = await person("boris@life.ru");
  const b = (await call("POST", "/createTenant", { name: "Бар Борис", slug: "boris-life", planId: single.id }, boris.token)).json.tenantId;
  ok(await works(b, boris) && near(await left(b), trial), "у нового человека пробный срок полный");
  ok(!(await works(b, anna).catch(() => false)), "чужой в заведение не пишет");
  ok((await more(b, anna)).status === 403, "чужой заведение не продлит");
  await store.doc(`tenants/${b}`).update({ status: "suspended" });
  ok((await more(b, boris)).status === 409, "остановленное платформой само себя не продлит");
  await store.doc(`tenants/${b}`).update({ status: "trial" });

  // 5. Сеть из двух точек.
  const vera = await person("vera@life.ru");
  const chain = await call("POST", "/createChain", { name: "Сеть Вера", slug: "vera-life", planId: net.id }, vera.token);
  ok(chain.status === 200, `сеть: ${chain.raw}`);
  const cid = chain.json.chainId;
  const points = [];
  for (const x of ["odin", "dva"]) {
    const r = await call("POST", "/createTenant", { name: `Точка ${x}`, slug: `vera-${x}`, chainId: cid }, vera.token);
    ok(r.status === 200, `точка: ${r.raw}`);
    points.push(r.json.tenantId);
  }
  const both = async () => (await works(points[0], vera)) && (await works(points[1], vera));
  ok(await both(), "пробная сеть: обе точки работают");
  await pass(cid, 60);
  ok(!(await works(points[0], vera)) && !(await works(points[1], vera)), "сеть не оплачена — закрыты обе");
  ok((await more(points[1], vera)).status === 200 && await both(), "сутки с одной точки — работает вся сеть");
  ok((await call("POST", "/createTenant", { name: "Точка три", slug: "vera-tri", chainId: cid }, vera.token)).status === 402, "новую точку в эти сутки даром не добавить");
  await pass(cid, 1.1);
  ok(!(await both()), "сутки прошли — сеть закрыта");
  const sum = await pay(vera, { chainId: cid, planId: net.id, billingPeriod: "monthly" });
  ok(sum === Number(net.priceRub) + Number(net.priceRubAdditional) && near(await left(cid), 30) && await both(), `сеть: ${sum} ₽ за две точки, 30 дней, работают обе`);

  // 6. Режим с проверкой ещё раз: никого из работающих он не закрыл.
  for (const x of ["disable", "enable"]) await call("POST", "/adminPayGate", { action: x }, boss.token);
  ok(await works(a, anna) && await works(b, boris) && await both(), "выключили и включили снова — все работают");
  const rep = (await call("POST", "/adminPayGate", { action: "get" }, boss.token)).json;
  ok(rep.willClose === 0 && rep.noStatus === 0, `непонятных нет: ${JSON.stringify(rep).slice(0, 300)}`);
  console.log(`strict-life: ${n} проверок`);
}
main().then(() => process.exit(0), (e) => { console.error(e); process.exit(1); });
