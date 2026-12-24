"use strict";
// Блокировка за неоплату и лимит устройств — на сервере, а не только на
// экране кассы: срок вышел → past_due в течение 10 минут; сервер данных не
// принимает записи неоплаченного заведения и кассы сверх тарифа.
const fs = require("fs");
const os = require("os");
const path = require("path");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "subgate-"));
Object.assign(process.env, {
  PORT: "8099", DATA_BACKEND: "local", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0",
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const { runExpireSubscriptions, dataWriteGate } = server;
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const H = 3600000;
const now = Date.now();
const tests = [];
const test = (n, f) => tests.push([n, f]);
const set = (p, d) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).set(d);
const w = (p) => [{ op: "update", path: p, data: { x: 1 } }];

test("срок вышел — past_due сразу (не через сутки); автопродление ждёт попытки списания", async () => {
  await set("tenants/trialEnded", { status: "trial" });
  await set("subscriptions/trialEnded", { status: "trial", trialEndsAt: T(now - 5 * 60000) });
  await set("tenants/paidEnded", { status: "active" });
  await set("subscriptions/paidEnded", { status: "active", currentPeriodEnd: T(now - 10 * 60000), provider: "robokassa" });
  await set("tenants/autoRenew", { status: "active" });
  await set("subscriptions/autoRenew", { status: "active", currentPeriodEnd: T(now - 10 * 60000), provider: "robokassa", robokassaParentInvId: "1" });
  await set("tenants/stillPaid", { status: "active" });
  await set("subscriptions/stillPaid", { status: "active", currentPeriodEnd: T(now + 48 * H) });
  const n = await runExpireSubscriptions(now);
  assert.equal(n, 2);
  const st = async (id) => (await store.collection("tenants").doc(id).get()).data().status;
  assert.equal(await st("trialEnded"), "past_due");
  assert.equal(await st("paidEnded"), "past_due");
  assert.equal(await st("autoRenew"), "active", "автосписание ещё не пробовали — ждём суточную задачу");
  assert.equal(await st("stillPaid"), "active");
  // Через сутки после конца срока попытки так и не было — тоже past_due.
  assert.equal(await runExpireSubscriptions(now + 25 * H), 1);
  assert.equal(await st("autoRenew"), "past_due");
});

test("автопродление: письмо за 3 дня до списания; без письма карту не трогаем; отключили — ни письма, ни списания", async () => {
  const D = 24 * H;
  const end = now + 3 * D;
  await set("plans/renewPlan", { name: "Бизнес", priceRub: 1990, active: true });
  for (const id of ["rnOk", "rnOff", "rnNoMail"]) {
    await set(`tenants/${id}`, { status: "active", name: `Кафе ${id}`, ownerUserId: `u_${id}` });
    await set(`subscriptions/${id}`, { status: "active", provider: "robokassa", robokassaParentInvId: "77", planId: "renewPlan",
      billingPeriod: "monthly", currentPeriodEnd: T(end), ...(id === "rnOff" ? { cancelAtPeriodEnd: true } : {}) });
  }
  const mails = [];
  const charges = [];
  const deps = {
    ownerEmail: async (_, id) => (id === "rnNoMail" ? null : `${id}@test.ru`),
    send: async (to, letter) => mails.push({ to, letter }),
    charge: async ({ targetId, price }) => { charges.push([targetId, price]); return "inv1"; },
  };
  const { runChargeRecurringSubscriptions } = server;
  // За 3 дня: письмо только тем, у кого автопродление включено и есть почта.
  await runChargeRecurringSubscriptions(now, deps);
  assert.deepEqual(mails.map((m) => m.to), ["rnOk@test.ru"]);
  assert.match(mails[0].letter.subject, /1\s?990 ₽/);
  assert.match(mails[0].letter.html, /#\/billing/);
  assert.match(mails[0].letter.text, /Отключить автопродление/);
  assert.equal(charges.length, 0, "за 3 дня не списываем");
  // Повторный запуск в тот же период — второго письма нет.
  await runChargeRecurringSubscriptions(now + H, deps);
  assert.equal(mails.length, 1);
  // За сутки до конца срока: списание только у того, кого предупредили.
  await runChargeRecurringSubscriptions(end - 12 * H, deps);
  assert.deepEqual(charges, [["rnOk", 1990]]);
  // Письмо ушло меньше суток назад — списывать рано, даже если срок близко.
  await set("subscriptions/rnLate", { status: "active", provider: "robokassa", robokassaParentInvId: "78", planId: "renewPlan",
    billingPeriod: "monthly", currentPeriodEnd: T(now + 10 * H) });
  await set("tenants/rnLate", { status: "active", ownerUserId: "u_late" });
  const late = { ...deps, ownerEmail: async () => "late@test.ru" };
  await runChargeRecurringSubscriptions(now, late);
  assert.ok(mails.some((m) => m.to === "late@test.ru"));
  assert.ok(!charges.some(([id]) => id === "rnLate"), "письмо только что ушло — ждём сутки");
});

test("оплата пришла в ту же секунду, когда закрывали по сроку, — касса остаётся открытой", async () => {
  await set("tenants/raced", { status: "active" });
  await set("subscriptions/raced", { status: "active", currentPeriodEnd: T(now + 30 * 24 * H) }); // уже продлили
  const ref = store.collection("subscriptions").doc("raced");
  assert.equal(await server.markPastDue("raced", ref, false, now), false);
  assert.equal((await ref.get()).data().status, "active");
  assert.equal((await store.collection("tenants").doc("raced").get()).data().status, "active");
});

test("уведомление Робокассы не дошло: спрашиваем сами, срок продлён один раз; чужая сумма — тревога", async () => {
  const { createBillingWatch } = require("./billing-watch");
  Object.assign(process.env, { ROBOKASSA_LOGIN: "shop", ROBOKASSA_PASSWORD1: "p1", ROBOKASSA_PASSWORD2: "p2" });
  await set("plans/lostPlan", { name: "Старт", priceRub: 1790 });
  await set("tenants/lost", { status: "past_due", name: "Кафе" });
  await set("subscriptions/lost", { status: "past_due", planId: "lostPlan", pastDueSince: T(now - H) });
  const inv = (id, ago, more = {}) => set(`billingInvoices/${id}`, { provider: "robokassa", invId: Number(id), tenantId: "lost", chainId: null, planId: "lostPlan",
    billingPeriod: "monthly", purpose: "subscription", amount: 1790, outSum: "1790.00", status: "pending", createdAt: T(now - ago), ...more });
  await inv("501", 10 * 60000);            // оплачен, уведомления не было
  await inv("502", 10 * 60000);            // не оплачен
  await inv("503", 10 * 60000);            // пришло меньше
  await inv("504", 30 * 1000);             // только что открыли страницу оплаты
  await inv("505", 10 * 60000, { test: true });
  const asked = []; const alarms = [];
  const xml = (state, sum) => `<r><Result><Code>0</Code></Result><State><Code>${state}</Code></State><Info><IncSum>${sum}</IncSum></Info></r>`;
  const watch = createBillingWatch({
    db: () => store, admin, quote: server.renewalQuote, settle: server.settleRobokassaInvoice, notifyAdmins: (t) => alarms.push(t),
    config: () => ({ login: "shop", password2: "p2", algo: "md5" }),
    fetchImpl: async (url) => {
      const q = new URL(url).searchParams; const id = q.get("InvoiceID"); asked.push(id);
      assert.equal(q.get("Signature"), require("crypto").createHash("md5").update(`shop:${id}:p2`).digest("hex"));
      return { text: async () => (id === "501" ? xml(100, "1790.00") : id === "503" ? xml(100, "1.00") : xml(5, "0")) };
    },
  });
  assert.equal(await watch.reconcile(now), 1);
  assert.deepEqual(asked.sort(), ["501", "502", "503"], "свежий и тестовый счета не спрашиваем");
  const sub = async () => (await store.collection("subscriptions").doc("lost").get()).data();
  const end = (await sub()).currentPeriodEnd.toMillis();
  assert.equal((await sub()).status, "active");
  assert.ok(end > now + 29 * 24 * H && end < now + 31 * 24 * H);
  assert.equal((await store.collection("tenants").doc("lost").get()).data().status, "active");
  assert.equal((await store.collection("billingInvoices").doc("501").get()).data().status, "paid");
  assert.equal(alarms.length, 2, alarms.join("\n"));
  // Уведомление всё-таки пришло следом, и проверка прошла ещё раз — срок тот же.
  await server.settleRobokassaInvoice("501", (await store.collection("billingInvoices").doc("501").get()).data(), { PaymentMethod: "BankCard" });
  assert.equal(await watch.reconcile(now + 5 * 60000), 0);
  assert.equal((await sub()).currentPeriodEnd.toMillis(), end);
  assert.equal(alarms.length, 2, "об одной и той же сумме — одна тревога");
  // Старые счета спрашиваем не чаще раза в час, через трое суток — не спрашиваем.
  asked.length = 0;
  await watch.reconcile(now + 3 * H); await watch.reconcile(now + 3 * H + 3 * 60000);
  assert.equal(asked.filter((x) => x === "502").length, 1);
  asked.length = 0;
  await watch.reconcile(now + 73 * H);
  assert.deepEqual(asked, []);
});

test("письма о сроке: за три дня и при закрытии, по одному; автопродление, демо, сеть, дилер — нет", async () => {
  const { createBillingWatch } = require("./billing-watch");
  const { subscriptionEndLetter } = require("./auth-email");
  const D = 24 * H;
  const noon = Math.floor(now / D) * D + 40 * D + 9 * H; // 12:00 по Москве, вдали от других проверок
  const v = async (id, tenant, sub) => { await set(`tenants/${id}`, { status: sub.status, name: `Кафе ${id}`, ...tenant }); await set(`subscriptions/${id}`, { planId: "lostPlan", billingPeriod: "monthly", ...sub }); };
  await v("nSoon", {}, { status: "active", currentPeriodEnd: T(noon + 2 * D) });
  await v("nTrial", {}, { status: "trial", trialEndsAt: T(noon + D) });
  await v("nFar", {}, { status: "active", currentPeriodEnd: T(noon + 9 * D) });
  await v("nAuto", {}, { status: "active", currentPeriodEnd: T(noon + 2 * D), provider: "robokassa", robokassaParentInvId: 7 });
  await v("nDemo", { demo: true }, { status: "trial", trialEndsAt: T(noon + D) });
  await v("nPoint", { chainId: "c1" }, { status: "trial", trialEndsAt: T(noon + D) });
  await v("nDealer", { dealerId: "d1" }, { status: "active", currentPeriodEnd: T(noon + D) });
  await v("nEnded", {}, { status: "past_due", currentPeriodEnd: T(noon - H), pastDueSince: T(noon - H), robokassaParentInvId: 7, renewalAttemptedAt: T(noon - D) });
  await v("nLongAgo", {}, { status: "past_due", currentPeriodEnd: T(noon - 9 * D), pastDueSince: T(noon - 9 * D) });
  const mails = []; const bot = [];
  const watch = createBillingWatch({
    db: () => store, admin, config: () => ({}), settle: async () => {}, quote: server.renewalQuote, letter: subscriptionEndLetter,
    ownerEmail: async (_, id) => `${id}@test.ru`, sendMail: async (to, l) => mails.push({ to, l }), ownerAlert: async (id, t) => bot.push([id, t]),
  });
  assert.equal(await watch.notices(noon - 9 * H), 0, "ночью не пишем");
  const mine = () => mails.map((m) => m.to.split("@")[0]).filter((x) => /^n[A-Z]/.test(x)).sort();
  await watch.notices(noon);
  assert.deepEqual(mine(), ["nEnded", "nSoon", "nTrial"]);
  await watch.notices(noon + 10 * 60000);
  assert.equal(mine().length, 3, "второй раз о том же сроке не пишем");
  const of = (id) => mails.find((m) => m.to.startsWith(id)).l;
  assert.match(of("nSoon").subject, /^Подписка ZalPOS до /);
  assert.match(of("nSoon").text, /1.790 ₽ за месяц/);
  assert.match(of("nTrial").text, /[Пп]робный период/);
  assert.match(of("nEnded").text, /списать оплату с карты не получилось/);
  assert.ok(bot.some(([id, t]) => id === "nEnded" && /касса не принимает/.test(t)));
  // Продлил — и через месяц предупреждаем снова.
  await store.collection("subscriptions").doc("nSoon").set({ currentPeriodEnd: T(noon + 32 * D) }, { merge: true });
  await watch.notices(noon + 30 * D);
  assert.equal(mine().filter((x) => x === "nSoon").length, 2);
});

test("неоплаченное заведение и сеть: записи не принимаются; оплаченное, чужие пути, супер-админ — можно", async () => {
  await set("tenants/paid", { status: "active" });
  await set("tenants/unpaid", { status: "past_due" });
  await set("tenants/stopped", { status: "suspended" });
  await set("chains/c1", { status: "past_due" });
  await set("tenants/point", { status: "active", chainId: "c1" });
  await set("superAdmins/boss", { at: 1 });
  const me = { uid: "cashier" };
  assert.equal(await dataWriteGate(store, me, w("tenants/paid/sessions/s1")), null);
  for (const t of ["unpaid", "stopped", "point"]) {
    const deny = await dataWriteGate(store, me, w(`tenants/${t}/sessions/s1`));
    assert.equal(deny && deny.code, "subscription-blocked", t);
    assert.equal(deny.status, 402);
  }
  assert.equal(await dataWriteGate(store, me, w("users/cashier")), null, "вне заведения — правила решают");
  assert.equal(await dataWriteGate(store, { uid: "boss" }, w("tenants/unpaid/sessions/s1")), null);
  assert.equal(await dataWriteGate(store, null, w("tenants/unpaid/sessions/s1")), null, "без входа — правила откажут сами");
});

test("лимит устройств: третья касса при лимите 2 не пишет; удалили старую — пишет (через кэш 30 с)", async () => {
  await set("tenants/lim", { status: "active" });
  await set("tenants/lim/public/features", { maxDevices: 2 });
  await set("tenants/lim/devices/d1", { status: "active", createdAt: T(now - 3 * H) });
  await set("tenants/lim/devices/d2", { status: "active", createdAt: T(now - 2 * H) });
  await set("tenants/lim/devices/d3", { status: "active", createdAt: T(now - H) });
  assert.equal(await dataWriteGate(store, { uid: "d1" }, w("tenants/lim/sessions/s")), null);
  assert.equal(await dataWriteGate(store, { uid: "d2" }, w("tenants/lim/sessions/s")), null);
  const deny = await dataWriteGate(store, { uid: "d3" }, w("tenants/lim/sessions/s"));
  assert.equal(deny && deny.code, "device-limit");
  assert.equal(await dataWriteGate(store, { uid: "owner" }, w("tenants/lim/sessions/s")), null, "кабинет владельца — не устройство");
  await set("tenants/lim/devices/d4", { status: "removed", createdAt: T(now - 4 * H) });
  assert.equal((await dataWriteGate(store, { uid: "d4" }, w("tenants/lim/sessions/s"))).code, "device-disabled");
});

test("смена без интернета: время нажатия принимается до 48 ч, с отметкой доставки; без отметки — нет", async () => {
  const ds = require("./data-server");
  const rulesSource = fs.readFileSync(path.join(__dirname, "..", "saas", "firestore.rules"), "utf8");
  let clock = now;
  const st = ds.createDataStore({ admin, file: path.join(dir, "rules.sqlite"), now: () => clock });
  const secure = ds.createSecureDb({ store: st, rulesSource, admin, now: () => clock });
  const put = (p, d) => st.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).set(d);
  await put("tenants/r1", { status: "active" });
  await put("tenantMembers/r1_kassa", { tenantId: "r1", userId: "kassa", role: "employee", status: "active" });
  const auth = { uid: "kassa", token: { uid: "kassa" } };
  const ts = (ms) => ({ __ts: true, ms });
  const wire = (v) => (v && v.__ts ? { __ts: v.ms } : v);
  const SERVER_TS = { __op: "serverTimestamp" };
  const enc = (o) => Object.fromEntries(Object.entries(o).map(([k, v]) => [k, v === SERVER_TS ? v : wire(v)]));
  const create = (id, data) => secure.commit(auth, [{ op: "set", path: `tenants/r1/staffShifts/${id}`, data: enc(data) }]);
  const update = (id, data) => secure.commit(auth, [{ op: "update", path: `tenants/r1/staffShifts/${id}`, data: enc(data) }]);
  const tapped = clock - 3 * H; // нажали 3 часа назад, связь вернулась только сейчас
  create("s1", { employeeId: "e1", startedAt: ts(tapped), syncedAt: SERVER_TS, endedAt: null, status: "open", manual: false });
  assert.throws(() => create("s2", { employeeId: "e1", startedAt: ts(tapped), endedAt: null, status: "open", manual: false }), /нет прав|denied|Нет доступа/i, "без отметки доставки — нельзя задним числом");
  assert.throws(() => create("s3", { employeeId: "e1", startedAt: ts(clock - 50 * H), syncedAt: SERVER_TS, endedAt: null, status: "open", manual: false }), /нет прав|denied|Нет доступа/i, "старше 48 ч — нельзя");
  clock += 5 * H;
  update("s1", { status: "closed", endedAt: ts(clock - 2 * H), endSyncedAt: SERVER_TS });
  const doc = st.raw("tenants/r1/staffShifts/s1");
  assert.equal(doc.status, "closed");
  assert.equal(doc.endedAt.toMillis(), clock - 2 * H, "уход — время нажатия, а не время связи");
  assert.equal(doc.endSyncedAt.toMillis(), clock);
  st.close();
});

test("колокольчик панели: закрытое обращение не висит, открытое без ответа — видно", async () => {
  const col = server.supportRouter.collection("supportTickets");
  await col.doc("tk13").set({ no: 13, status: "closed", channel: "cabinet", lastAuthorRole: "owner" });
  await col.doc("tk14").set({ no: 14, status: "open", channel: "site", lastAuthorRole: "guest" });
  await col.doc("tk15").set({ no: 15, status: "open", lastAuthorRole: "super_admin" });
  const items = await server.adminInboxItems();
  const sup = items.find((i) => i.kind === "support");
  assert.equal(sup && sup.count, 1);
  assert.ok(sup.hint.includes("№14") && !sup.hint.includes("№13"), sup.hint);
});

(async () => {
  let ok = 0;
  for (const [name, fn] of tests) {
    try { await fn(); ok++; } catch (e) { console.error("FAIL", name, e); process.exitCode = 1; }
  }
  console.log(`subscription-gate: ${ok} из ${tests.length} проверок`);
  process.exit(process.exitCode || 0);
})();
