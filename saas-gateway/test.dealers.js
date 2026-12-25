"use strict";
// Дилеры (dealers.js): заведения дилера, реквизиты, счёт → баланс, продление
// со скидкой, гонки списаний, возврат при сбое, автопродление, документы,
// права (чужое заведение, не дилер, не супер-админ).

const assert = require("assert");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createDealers, wholesale, cleanLegal, innOk } = require("./dealers");
const { createPartners } = require("./partners");
const { HttpError } = require("./test-helpers");

let passed = 0;
let failed = 0;
const tests = [];
const test = (name, fn) => tests.push([name, fn]);
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const DAY = 864e5;

function harness() {
  const store = createLocalDb({ admin });
  let clock = Date.UTC(2026, 11, 11, 12);
  const applied = [];
  const notes = [];
  let failApply = false;
  const sent = {};
  const deps = {
    store: () => store, db: () => store, admin,
    verifyAuth: async (req) => ({ uid: req.uid, email: req.email || "" }),
    parseJsonBody: async (req) => req.body || {},
    sendJson: (res, code, obj) => { sent.code = code; sent.body = obj; },
    HttpError,
    requireSuperAdmin: async (d) => { if (!d || d.uid !== "sa") throw new HttpError(403, "только супер-админ"); },
    // Розничная цена: «Бизнес» 2790 ₽/мес, «Сеть» 3490 + 1790 за точку.
    quoteSubscription: async ({ isChain, planId, billingPeriod }) => {
      const base = { biz: 2790, chain: 3490 }[planId];
      if (!base) throw new HttpError(404, "Тариф не найден");
      const k = { monthly: 1, semiannual: 5.4, yearly: 9.6 }[billingPeriod];
      const points = isChain ? 3 : 1;
      return { price: Math.round((base + (isChain ? 1790 * (points - 1) : 0)) * k), plan: { name: planId === "biz" ? "Бизнес" : "Сеть" }, locationCount: points };
    },
    applyPayment: async (args) => {
      if (failApply) throw new Error("база недоступна");
      if (applied.some((a) => a.eventId === args.eventId)) return;
      applied.push(args);
      const id = args.chainId || args.tenantId;
      const cur = (await store.collection("subscriptions").doc(id).get()).data() || {};
      const from = Math.max(clock, cur.currentPeriodEnd ? cur.currentPeriodEnd.toMillis() : 0);
      await store.collection("subscriptions").doc(id).set({ status: "active", planId: args.planId, billingPeriod: args.billingPeriod, currentPeriodEnd: T(from + 30 * DAY) }, { merge: true });
    },
    notify: async (id, html) => { notes.push({ id, html }); },
    notifyAdmins: () => {},
    platformLegal: async () => ({ fullName: "Бикоев Константин Николаевич", inn: "151211052290", ogrnip: "326150000028364", taxRegime: "npd", bankName: "Банк", bik: "044525974", bankAccount: "40802810000000000001", corrAccount: "30101810145250000974" }),
    now: () => clock,
  };
  const dealers = createDealers(deps);
  const call = async (fn, req) => { sent.code = 200; sent.body = null; await fn(req, {}); return sent.body; };
  return {
    store, dealers, deps, applied, notes, sent, call,
    tick: (ms) => { clock += ms; }, now: () => clock, setFail: (v) => { failApply = v; },
    dealer: (body) => call(dealers.handle, { uid: "u_dealer", body }),
    adminCall: (body) => call(dealers.handleAdmin, { uid: "sa", body }),
  };
}

async function setup(h, { discountPct = 30 } = {}) {
  await h.store.collection("partners").doc("D1").set({ uid: "u_dealer", email: "d@d.ru", name: "Дилер", code: "DEAL1", kind: "dealer", discountPct, status: "active", percent: 0, dealerLegal: legal });
  await h.store.collection("partners").doc("M1").set({ uid: "u_manager", email: "m@m.ru", name: "Менеджер", code: "MAN1", status: "active", percent: 20 });
  await h.store.collection("partnerClients").doc("owner1").set({ partnerId: "D1", ownerUid: "owner1" });
  await h.store.collection("partnerClients").doc("owner2").set({ partnerId: "M1", ownerUid: "owner2" });
  await h.store.collection("tenants").doc("t1").set({ name: "Кафе Лето", ownerUserId: "owner1", status: "active" });
  await h.store.collection("tenants").doc("t2").set({ name: "Чужое", ownerUserId: "owner2", status: "active" });
  await h.store.collection("subscriptions").doc("t1").set({ status: "trial", planId: "biz", trialEndsAt: T(h.now() + 10 * DAY) });
}

const legal = { type: "ooo", name: "ООО «Ромашка»", inn: "7707083893", ogrn: "1027700132195", kpp: "773601001", signer: "генерального директора Иванова Ивана Ивановича", address: "Москва", account: "40702810000000000001", bank: "Банк", bik: "044525225", corrAccount: "30101810400000000225", email: "docs@romashka.ru" };

test("оптовая цена и проверка ИНН", () => {
  assert.strictEqual(wholesale(2790, 30), 1953);
  assert.strictEqual(wholesale(1000, 100), 300, "скидка не больше 70 %");
  assert.strictEqual(wholesale(1000, -5), 1000);
  assert.ok(innOk("7707083893") && innOk("500100732259"));
  assert.ok(!innOk("7707083894") && !innOk("123"));
  assert.throws(() => cleanLegal({ ...legal, inn: "7707083894" }), /контрольные/);
  assert.throws(() => cleanLegal({ ...legal, type: "ip" }), /12 цифр/);
  assert.strictEqual(cleanLegal({ ...legal, evil: "x" }).evil, undefined, "лишние поля не сохраняются");
});

test("новое заведение клиента дилера получает dealerId; клиент менеджера и точка сети — нет", async () => {
  const h = harness();
  await setup(h);
  assert.ok(await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" }));
  const t1 = (await h.store.collection("tenants").doc("t1").get()).data();
  assert.strictEqual(t1.dealerId, "D1");
  assert.strictEqual(await h.dealers.markVenue({ ownerUid: "owner2", tenantId: "t2" }), null);
  await h.store.collection("tenants").doc("p1").set({ name: "Точка", ownerUserId: "owner1", chainId: "c1", status: "active" });
  assert.strictEqual(await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "p1" }), null, "точку оплачивает сеть");
});

test("путь дилера: условия → реквизиты → счёт → «оплата пришла» → продление со скидкой", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" }), /условия/);
  await h.store.collection("partners").doc("D1").set({ dealerLegal: null }, { merge: true });
  await assert.rejects(h.dealer({ action: "acceptTerms", accept: true }), /реквизиты/);
  await h.dealer({ action: "legal", legal });
  await h.dealer({ action: "acceptTerms", accept: true });
  await assert.rejects(h.dealer({ action: "topup", amount: 500 }), /от 1/);
  await assert.rejects(h.dealer({ action: "topup", amount: NaN }), /от 1/);
  const inv = await h.dealer({ action: "topup", amount: 5000 });
  assert.match(inv.number, /^Д-0001$/);
  // Пока деньги не пришли — баланса нет.
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" }), /Не хватает/);
  await assert.rejects(h.call(h.dealers.handleAdmin, { uid: "u_dealer", body: { action: "invoicePaid", invoiceId: inv.id } }), /супер-админ/);
  const paid = await h.adminCall({ action: "invoicePaid", invoiceId: inv.id });
  assert.strictEqual(paid.balance, 5000);
  const again = await h.adminCall({ action: "invoicePaid", invoiceId: inv.id });
  assert.ok(again.already, "повторная отметка не зачисляет второй раз");
  const q = await h.dealer({ action: "quote", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" });
  assert.deepStrictEqual([q.retail, q.price, q.discountPct], [2790, 1953, 30]);
  const r = await h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" });
  assert.strictEqual(r.balance, 3047);
  assert.strictEqual(h.applied.length, 1);
  assert.strictEqual(h.applied[0].amount, 1953);
  assert.strictEqual(h.applied[0].provider, "dealer");
  assert.strictEqual(h.applied[0].extra.robokassaParentInvId, null, "прежнее автосписание картой выключается");
  const dash = await h.dealer({ action: "dashboard" });
  assert.strictEqual(dash.dealer.balance, 3047);
  assert.strictEqual(dash.targets[0].status, "active");
  assert.deepStrictEqual(dash.ops.map((o) => o.type).sort(), ["charge", "topup"]);
  assert.strictEqual(dash.summary.spentMonth, 1953);
});

test("без реквизитов платформы счёт не выставляется (а не пустой бланк)", async () => {
  const h = harness();
  await setup(h);
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealer({ action: "legal", legal });
  const bare = createDealers({ ...h.deps, platformLegal: async () => ({ fullName: "Бикоев К. Н." }) });
  await assert.rejects(h.call(bare.handle, { uid: "u_dealer", body: { action: "topup", amount: 5000 } }), /реквизиты/);
  const inv = (await h.store.collection("dealerInvoices").get()).size;
  assert.strictEqual(inv, 0, "счёт не создан");
});

test("чужое заведение не продлить, не дилер не входит, лишние действия — 400", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t2", planId: "biz", billingPeriod: "monthly" }), /не числится/);
  await assert.rejects(h.dealer({ action: "quote", kind: "tenant", id: "../x", planId: "biz", billingPeriod: "monthly" }), /Не указано/);
  await assert.rejects(h.dealer({ action: "quote", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "weekly" }), /Период/);
  await assert.rejects(h.call(h.dealers.handle, { uid: "u_manager", body: { action: "dashboard" } }), /не подключены как дилер/);
  await assert.rejects(h.dealer({ action: "dropDatabase" }), /Неизвестное/);
});

test("гонка: 5 продлений разом при балансе на 2 — проходят ровно 2, баланс не уходит в минус", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.adminCall({ action: "adjust", id: "D1", amount: 4000, note: "тест" });
  const all = await Promise.allSettled(Array.from({ length: 5 }, () => h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" })));
  assert.strictEqual(all.filter((x) => x.status === "fulfilled").length, 2);
  const p = (await h.store.collection("partners").doc("D1").get()).data();
  assert.strictEqual(p.dealerBalance, 94);
  assert.strictEqual(h.applied.length, 2);
});

test("ответ не дошёл, «Продлить» нажали ещё раз в том же окне — деньги сняты один раз", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.adminCall({ action: "adjust", id: "D1", amount: 30000, note: "тест" });
  const renew = (opId, billingPeriod = "monthly") => h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod, opId });
  const same = [...await Promise.all([renew("window001"), renew("window001")]), await renew("window001")];
  assert.strictEqual(new Set(same.map((r) => r.opId)).size, 1);
  assert.strictEqual(h.applied.length, 1);
  await renew("window001", "semiannual");
  await renew("window002");
  assert.strictEqual(h.applied.length, 3, "другой период и новое окно — отдельные продления");
});

test("сбой продления — деньги возвращаются на баланс", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.adminCall({ action: "adjust", id: "D1", amount: 3000, note: "тест" });
  h.setFail(true);
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" }), /вернулись на баланс/);
  const p = (await h.store.collection("partners").doc("D1").get()).data();
  assert.strictEqual(p.dealerBalance, 3000);
  const dash = await h.dealer({ action: "dashboard" });
  assert.ok(dash.ops.some((o) => o.type === "refund"));
  await assert.rejects(h.adminCall({ action: "adjust", id: "D1", amount: -5000, note: "списание" }), /Не хватает/);
  await assert.rejects(h.adminCall({ action: "adjust", id: "D1", amount: 100, note: "" }), /за что/);
});

test("автопродление за 2 дня до конца — один раз; не хватает баланса — сигнал дилеру", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.store.collection("subscriptions").doc("t1").set({ status: "active", planId: "biz", billingPeriod: "monthly", currentPeriodEnd: T(h.now() + 5 * DAY) });
  await h.dealer({ action: "autoRenew", kind: "tenant", id: "t1", on: true, planId: "biz", billingPeriod: "monthly" });
  await h.dealers.runDaily();
  assert.strictEqual(h.applied.length, 0, "за 5 дней до конца ещё рано");
  assert.ok(h.notes.some((n) => /заканчивается/.test(n.html)), "напоминание за 7 дней");
  h.tick(3.5 * DAY);
  await h.dealers.runDaily();
  assert.strictEqual(h.applied.length, 0);
  assert.ok(h.notes.some((n) => /Автопродление не прошло/.test(n.html)), "без баланса — сигнал");
  await h.adminCall({ action: "adjust", id: "D1", amount: 2000, note: "пополнение" });
  h.tick(DAY);
  await h.dealers.runDaily();
  assert.strictEqual(h.applied.length, 1);
  await h.dealers.runDaily();
  assert.strictEqual(h.applied.length, 1, "второй проход не продлевает ещё раз");
});

test("документы: договор, счёт и акт — файлы Word; панель: отвязать заведение", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealer({ action: "legal", legal });
  const inv = await h.dealer({ action: "topup", amount: 3000 });
  await h.adminCall({ action: "invoicePaid", invoiceId: inv.id });
  await h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" });
  const files = [];
  for (const body of [{ doc: "contract" }, { doc: "invoice", id: inv.id }, { doc: "act", month: "2026-12" }]) {
    let got = null;
    await h.dealers.handleDoc({ uid: "u_dealer", body }, { writeHead: () => {}, end: (b) => { got = b; } });
    assert.ok(got && got.slice(0, 2).toString() === "PK", `${body.doc}: docx`);
    files.push(got);
  }
  await assert.rejects(h.dealers.handleDoc({ uid: "u_dealer", body: { doc: "act", month: "2026-13" } }, {}), /Месяц/);
  await h.adminCall({ action: "detach", kind: "tenant", targetId: "t1" });
  const t1 = (await h.store.collection("tenants").doc("t1").get()).data();
  assert.strictEqual(t1.dealerId, undefined);
  const dash = await h.dealer({ action: "dashboard" });
  assert.strictEqual(dash.targets.length, 0);
});

test("панель: скидку дилера задаёт супер-админ (0–70 %), самозанятый дилером быть не может", async () => {
  const store = createLocalDb({ admin });
  const sent = {};
  const partners = createPartners({
    db: () => store, store: () => store, admin, verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body,
    sendJson: (res, code, body) => { sent.code = code; sent.body = body; }, HttpError,
    requireSuperAdmin: async (d) => { if (d.uid !== "sa") throw new HttpError(403, "нет"); }, mailer: () => null,
    secretKey: () => Buffer.alloc(32), encrypt: () => "", decrypt: () => "", auth: () => ({ getUserByEmail: async () => { throw Object.assign(new Error("x"), { code: "auth/user-not-found" }); } }),
  });
  const save = (body, uid = "sa") => partners.handleAdminSave({ uid, body }, {});
  await assert.rejects(save({ email: "a@a.ru", name: "Д", percent: 0, months: 0, taxStatus: "npd", kind: "dealer", discountPct: 30 }), /самозанят/);
  await assert.rejects(save({ email: "a@a.ru", name: "Д", percent: 0, months: 0, taxStatus: "ip", kind: "dealer", discountPct: 90 }), /70/);
  await assert.rejects(save({ email: "a@a.ru", name: "Д", percent: 0, months: 0, taxStatus: "ip", kind: "dealer", discountPct: 25 }, "u1"), /нет/);
  await store.collection("partners").doc("P1").set({ email: "a@a.ru", name: "Д", kind: "dealer", discountPct: 25, status: "active", code: "DEAL1", percent: 0 });
  await assert.rejects(save({ id: "P1", name: "Д", percent: 0, months: 0, taxStatus: "npd", kind: "dealer", discountPct: 30 }), /самозанят/);
  const all = (await store.collection("partners").get()).docs.map((d) => ({ id: d.id, ...d.data() }));
  assert.strictEqual(all.length, 1, "дилер создан");
  {
    assert.strictEqual(all[0].discountPct, 25);
    await save({ id: all[0].id, name: "Д", percent: 0, months: 0, taxStatus: "ip", kind: "dealer", discountPct: 40 });
    assert.strictEqual((await store.collection("partners").doc(all[0].id).get()).data().discountPct, 40, "скидку можно поменять");
  }
});

test("бухгалтерия: реестр поступлений за год, сальдо дилеров, акт сверки", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealer({ action: "legal", legal });
  const inv = await h.dealer({ action: "topup", amount: 10000 });
  await h.adminCall({ action: "invoicePaid", invoiceId: inv.id });
  await h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" });
  const b = await h.adminCall({ action: "books", year: 2026 });
  assert.strictEqual(b.received, 10000, "доход = поступившие деньги");
  assert.strictEqual(b.charged, 1953, "продления — зачёт аванса");
  assert.strictEqual(b.advanceLeft, 8047);
  assert.strictEqual(b.noReceipt, 1, "чек «Мой налог» ещё не прикреплён");
  assert.strictEqual(b.months[11].received, 10000);
  assert.strictEqual(b.npdLimit, 2400000);
  assert.strictEqual(b.dealers[0].closing, 8047);
  await assert.rejects(h.call(h.dealers.handleAdmin, { uid: "u_dealer", body: { action: "books", year: 2026 } }), /супер-админ/);
  let csv = null;
  await h.dealers.handleAdminDoc({ uid: "sa", body: { doc: "books", year: 2026 } }, { writeHead: () => {}, end: (x) => { csv = x.toString("utf8"); } });
  assert.match(csv, /Д-0001/);
  assert.match(csv, /7707083893/);
  assert.match(csv, /НЕТ ЧЕКА/);
  let doc = null;
  await h.dealers.handleDoc({ uid: "u_dealer", body: { doc: "reconcile", from: "2026-12-01", to: "2026-12-31" } }, { writeHead: () => {}, end: (x) => { doc = x; } });
  assert.ok(doc && doc.slice(0, 2).toString() === "PK");
  const { reconcileBlocks } = require("./dealer-contract");
  const txt = JSON.stringify(reconcileBlocks({ dealer: { dealerLegal: legal }, from: 0, to: 1, opening: 500, rows: [{ at: 1, amount: 1000, text: "a" }, { at: 1, amount: -300, text: "b" }] }));
  assert.match(txt, /1\s200,00/, "сальдо на конец = 500 + 1000 − 300");
  await assert.rejects(h.dealers.handleDoc({ uid: "u_dealer", body: { doc: "reconcile", from: "2026-12-31", to: "2026-12-01" } }, {}), /период/i);
});

test("возврат остатка: заявление снимает сумму с баланса, «Перевёл» / «Отклонить» / «Отозвать», бухгалтерия и сверка", async () => {
  const h = harness();
  await setup(h);
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealer({ action: "legal", legal });
  const inv = await h.dealer({ action: "topup", amount: 10000 });
  await h.adminCall({ action: "invoicePaid", invoiceId: inv.id });
  await assert.rejects(h.dealer({ action: "refundRequest", amount: 20000 }), /больше вернуть нельзя/);
  await assert.rejects(h.dealer({ action: "refundRequest", amount: -5 }), /нечего/);
  const r1 = await h.dealer({ action: "refundRequest", amount: 4000 });
  assert.strictEqual(r1.balance, 6000, "сумма сразу снята с баланса");
  await assert.rejects(h.dealer({ action: "refundRequest", amount: 100 }), /уже подано/);
  const list = await h.adminCall({ action: "list" });
  assert.strictEqual(list.refunds.length, 1);
  assert.strictEqual(list.refunds[0].payTo.account, legal.account, "в панели — счёт дилера для перевода");
  assert.match(list.refunds[0].purpose, /Возврат неиспользованного аванса/);
  await h.dealer({ action: "refundCancel", id: r1.id });
  assert.strictEqual((await h.store.collection("partners").doc("D1").get()).data().dealerBalance, 10000, "отозвал — деньги на балансе");
  const r2 = await h.dealer({ action: "refundRequest" });
  assert.strictEqual(r2.balance, 0, "без суммы — весь остаток");
  await assert.rejects(h.adminCall({ action: "refundReject", id: r2.id, note: "" }), /причину/);
  await h.adminCall({ action: "refundPaid", id: r2.id });
  await assert.rejects(h.adminCall({ action: "refundPaid", id: r2.id }), /уже обработано/);
  await assert.rejects(h.call(h.dealers.handleAdmin, { uid: "u_dealer", body: { action: "refundPaid", id: r2.id } }), /супер-админ/);
  const b = await h.adminCall({ action: "books", year: 2026 });
  assert.strictEqual(b.returned, 10000);
  assert.strictEqual(b.income, 0, "доход за вычетом возврата");
  assert.strictEqual(b.advanceLeft, 0);
  const dash = await h.dealer({ action: "dashboard" });
  assert.ok(dash.refunds.some((x) => x.id === r2.id && x.status === "paid"));
  // Другой дилер не отзовёт чужое заявление.
  await h.store.collection("partners").doc("D2").set({ uid: "u_d2", kind: "dealer", status: "active", dealerBalance: 0, dealerTermsAcceptedAt: admin.firestore.Timestamp.fromMillis(h.now()) });
  await assert.rejects(h.call(h.dealers.handle, { uid: "u_d2", body: { action: "refundCancel", id: r2.id } }), /не найдено/);
});

test("без реквизитов договор не принять, прежняя редакция — подтвердить новую, дата договора первая", async () => {
  const h = harness();
  await setup(h);
  const ref = h.store.collection("partners").doc("D1");
  await ref.set({ dealerLegal: null }, { merge: true });
  await assert.rejects(h.dealer({ action: "acceptTerms", accept: true }), /реквизиты: ФИО предпринимателя, ИНН, ОГРНИП, адрес/);
  await h.dealer({ action: "legal", legal: { ...legal, account: "", kpp: "" } });
  await assert.rejects(h.dealer({ action: "acceptTerms", accept: true }), /реквизиты: КПП, расчётный счёт/);
  assert.deepStrictEqual((await h.dealer({ action: "dashboard" })).dealer.legalGaps, ["КПП", "расчётный счёт"]);
  assert.ok(!(await ref.get()).data().dealerTermsAcceptedAt);
  // Дилер, принявший первую редакцию, работает дальше, но видит просьбу подтвердить новую.
  await h.dealer({ action: "legal", legal });
  const first = T(h.now() - 14 * DAY);
  await ref.set({ dealerTermsAcceptedAt: first, dealerTermsEdition: "Редакция № 1 от 11 декабря 2026 г." }, { merge: true });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.termsOutdated, true);
  await h.dealer({ action: "acceptTerms", accept: true });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.termsOutdated, false);
  const d = (await ref.get()).data();
  assert.strictEqual(d.dealerContractAt.toMillis(), first.toMillis());
  const { contractBlocks } = require("./dealer-contract");
  const blocks = contractBlocks({ dealer: { ...d, dealerTermsAcceptedAtMs: d.dealerTermsAcceptedAt.toMillis(), dealerContractAtMs: first.toMillis() }, number: "ДЛ-1" });
  assert.strictEqual(blocks[1].split[0], "Заключён в электронной форме");
  assert.match(blocks[1].split[1], new RegExp(new Date(first.toMillis()).toLocaleDateString("ru-RU", { timeZone: "Europe/Moscow" }).replace(/\./g, "\\.")));
  assert.match(blocks[0].h, /№ ДЛ-1 \nо предоставлении/, "между номером и «о» — пробел: иначе при копировании слипается");
  assert.match(JSON.stringify(blocks), /Редакция № 2/);
});

test("договор заключается в кабинете: принятие условий сохраняет дату, IP и почту, договор их печатает", async () => {
  const h = harness();
  await setup(h);
  await h.call(h.dealers.handle, { uid: "u_dealer", email: "d@d.ru", headers: { "x-real-ip": "203.0.113.7", "user-agent": "Test" }, body: { action: "acceptTerms", accept: true } });
  const d = (await h.store.collection("partners").doc("D1").get()).data();
  assert.strictEqual(d.dealerTermsIp, "203.0.113.7");
  assert.strictEqual(d.dealerTermsEmail, "d@d.ru");
  const { contractBlocks } = require("./dealer-contract");
  const txt = JSON.stringify(contractBlocks({ dealer: { ...d, dealerTermsAcceptedAtMs: d.dealerTermsAcceptedAt.toMillis() }, number: "ДЛ-1" }));
  assert.match(txt, /Акцептован в Кабинете дилера/);
  assert.match(txt, /203\.0\.113\.7/);
  assert.match(txt, /простой электронной подписью/);
  assert.match(txt, /не требует составления на бумаге/);
});

test("инструкция дилера — только дилерам", async () => {
  const h = harness();
  await setup(h);
  const g = await h.dealer({ action: "guide" });
  assert.ok(g.guide.length >= 4 && g.guide.every((sec) => sec.items.every((it) => it.title && it.steps.length)));
  await assert.rejects(h.call(h.dealers.handle, { uid: "u_manager", body: { action: "guide" } }), /не подключены как дилер/);
  await assert.rejects(h.call(h.dealers.handle, { uid: "owner1", body: { action: "guide" } }), /не подключены как дилер/);
  const guideJs = require("fs").readFileSync(require("path").join(__dirname, "..", "saas", "console", "guide.js"), "utf8");
  assert.ok(!/дилер/i.test(guideJs), "в общей инструкции (сайт) про дилеров нет");
});

test("контакты дилера для клиентов: только указанные дилером, видны в заведении, убираются", async () => {
  const h = harness();
  await setup(h);
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  assert.strictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerContact, null, "по умолчанию ничего не показываем");
  await assert.rejects(h.dealer({ action: "clientContacts", phone: "123" }), /10–15 цифр/);
  await assert.rejects(h.dealer({ action: "clientContacts", email: "не почта" }), /почту/);
  await h.dealer({ action: "clientContacts", phone: "+7 900 123-45-67", email: "Sales@Kassa.ru" });
  assert.deepStrictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerContact, { phone: "+7 900 123-45-67", email: "sales@kassa.ru" });
  await h.store.collection("tenants").doc("t3").set({ name: "Новое", ownerUserId: "owner1", status: "active" });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t3" });
  assert.strictEqual((await h.store.collection("tenants").doc("t3").get()).data().dealerContact.email, "sales@kassa.ru", "новое заведение получает контакты");
  await h.dealer({ action: "clientContacts", phone: "", email: "" });
  assert.strictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerContact, null, "убрал — не показываем");
  assert.strictEqual((await h.store.collection("tenants").doc("t2").get()).data().dealerContact, undefined, "чужому заведению — ничего");
});

test("клиент платит сам: дилеру 30 % с первой оплаты и 20 % с продлений, без повторов, выплата в панели", async () => {
  const h = harness();
  await setup(h);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "direct", firstPct: 30, renewPct: 20 }, { merge: true });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  const t1 = (await h.store.collection("tenants").doc("t1").get()).data();
  assert.strictEqual(t1.dealerId, "D1");
  assert.strictEqual(t1.dealerDirect, true, "у клиента — обычная оплата");
  const a = await h.dealers.onDirectPayment({ invId: 101, kind: "tenant", id: "t1", amount: 2790 });
  assert.deepStrictEqual([a.pct, a.commission, a.first], [30, 837, true]);
  assert.strictEqual(await h.dealers.onDirectPayment({ invId: 101, kind: "tenant", id: "t1", amount: 2790 }), null, "повтор уведомления банка не задваивает");
  const b = await h.dealers.onDirectPayment({ invId: 102, kind: "tenant", id: "t1", amount: 2790 });
  assert.deepStrictEqual([b.pct, b.commission, b.first], [20, 558, false]);
  assert.strictEqual(await h.dealers.onDirectPayment({ invId: 103, kind: "tenant", id: "t1", amount: 2790, test: true }), null, "тестовая оплата — без начисления");
  assert.strictEqual(await h.dealers.onDirectPayment({ invId: 104, kind: "tenant", id: "t2", amount: 2790 }), null, "чужое заведение — нет");
  const dash = await h.dealer({ action: "dashboard" });
  assert.strictEqual(dash.dealer.mode, "direct");
  assert.strictEqual(dash.commissions.accrued, 1395);
  const list = await h.adminCall({ action: "list" });
  assert.strictEqual(list.dealers.find((x) => x.id === "D1").earned, 1395);
  await h.adminCall({ action: "commissionsPaid", id: "D1" });
  const after = await h.dealer({ action: "dashboard" });
  assert.deepStrictEqual([after.commissions.accrued, after.commissions.paid], [0, 1395]);
  // Вернули режим «баланс» — заведения снова платит дилер.
  await h.dealers.syncMode("D1", "balance");
  assert.strictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerDirect, false);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "balance" }, { merge: true });
  assert.strictEqual(await h.dealers.onDirectPayment({ invId: 105, kind: "tenant", id: "t1", amount: 2790 }), null, "режим «баланс» — процента нет");
});

test("одновременно: две оплаты клиентов, «Перевёл» и «Отозвать», повтор пополнения", async () => {
  const h = harness();
  await setup(h);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "direct", dealerTermsAcceptedAt: T(h.now()), dealerBalance: 5000, dealerLegal: { inn: "7707083893", account: "40702810000000000001" } }, { merge: true });
  await h.store.collection("tenants").doc("t9").set({ name: "Второе", dealerId: "D1", dealerDirect: true });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await Promise.all([
    h.dealers.onDirectPayment({ invId: 301, kind: "tenant", id: "t1", amount: 1000 }),
    h.dealers.onDirectPayment({ invId: 302, kind: "tenant", id: "t9", amount: 1000 }),
  ]);
  const d1 = async () => (await h.store.collection("partners").doc("D1").get()).data();
  const paid = (await h.store.collection("dealerCommissions").get()).docs.reduce((n, x) => n + x.data().commission, 0);
  assert.ok(paid > 0);
  assert.strictEqual((await d1()).dealerEarned, paid, "к выплате — оба начисления");
  await assert.rejects(h.adminCall({ action: "commissionsPaid", id: "D1", sum: paid / 2 }), /доплатите разницу/);
  assert.strictEqual((await h.dealer({ action: "dashboard" })).commissions.accrued, paid, "непереведённое осталось к выплате");
  assert.strictEqual((await h.adminCall({ action: "commissionsPaid", id: "D1", sum: paid })).paid, paid);
  const { id } = await h.dealer({ action: "refundRequest", amount: 2000 });
  assert.strictEqual((await d1()).dealerBalance, 3000);
  const r = await Promise.allSettled([h.adminCall({ action: "refundPaid", id }), h.dealer({ action: "refundCancel", id })]);
  assert.strictEqual(r.filter((x) => x.status === "fulfilled").length, 1, "закрыли один раз");
  const st = (await h.store.collection("dealerRefunds").doc(id).get()).data().status;
  assert.strictEqual((await d1()).dealerBalance, st === "paid" ? 3000 : 5000, st);
});

test("сотрудник дилера: свой процент с первой оплаты и с продлений (и при оплате клиентом напрямую)", async () => {
  const h = harness();
  await setup(h);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "direct", dealerTermsAcceptedAt: T(h.now()) }, { merge: true });
  const add = await h.dealer({ action: "staffAdd", name: "Анна", percent: 10, renewPercent: 5 });
  assert.ok(add.id, JSON.stringify(h.sent));
  await h.store.collection("tenants").doc("t1").set({ dealerStaffId: add.id }, { merge: true });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealers.onDirectPayment({ invId: 201, kind: "tenant", id: "t1", amount: 2790 });
  await h.dealers.onDirectPayment({ invId: 202, kind: "tenant", id: "t1", amount: 2790 });
  const month = new Date(h.now() + 3 * 3600e3).toISOString().slice(0, 7);
  const rep = await h.dealer({ action: "staffReport", month });
  const anna = rep.rows.find((r) => r.id === add.id);
  assert.strictEqual(anna.earn, 418.5, "10 % с первой (279) + 5 % с продления (139,5)");
  assert.deepStrictEqual(anna.items.map((i) => [i.first, i.pct]), [[true, 10], [false, 5]]);
  await h.dealer({ action: "staffUpdate", id: add.id, renewPercent: 7 });
  const st = (await h.dealer({ action: "dashboard" })).staff.find((x) => x.id === add.id);
  assert.deepStrictEqual([st.percent, st.renewPercent], [10, 7]);
});

test("дилеру не начисляется процент менеджера с оплат его клиентов", async () => {
  const store = createLocalDb({ admin });
  await store.collection("partners").doc("D1").set({ uid: "u_dealer", kind: "dealer", status: "active", percent: 20, months: 0 });
  await store.collection("partnerClients").doc("owner1").set({ partnerId: "D1", ownerUid: "owner1", attachedAt: T(Date.now()) });
  const partners = createPartners({
    db: () => store, store: () => store, admin, verifyAuth: async () => ({}), parseJsonBody: async () => ({}), sendJson: () => {},
    HttpError, requireSuperAdmin: async () => {}, mailer: () => null, secretKey: () => Buffer.alloc(32), encrypt: () => "", decrypt: () => "",
    auth: () => ({}),
  });
  const r = await partners.onPayment({ invId: "1", ownerUid: "owner1", amount: 2790, fee: 0, test: false, purpose: "subscription" });
  assert.strictEqual(r, null);
});

(async () => {
  for (const [name, fn] of tests) {
    try {
      await fn();
      passed++;
    } catch (e) {
      failed++;
      console.error(`✗ ${name}\n  ${e && e.stack ? e.stack.split("\n").slice(0, 9).join("\n  ") : e}`);
    }
  }
  console.log(`dealers: ${passed} прошло, ${failed} упало`);
  process.exit(failed ? 1 : 0);
})();
