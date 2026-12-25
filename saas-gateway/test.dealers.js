"use strict";
// Дилеры (dealers.js): заведения дилера, реквизиты, счёт → баланс, продление
// со скидкой, гонки списаний, возврат при сбое, автопродление, документы,
// права (чужое заведение, не дилер, не супер-админ).

const assert = require("assert");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createDealers, wholesale, cleanLegal, innOk, DEALER_TERMS_EDITION } = require("./dealers");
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
    sendJson: (res, code, obj) => { sent.code = code; sent.body = obj; res.body = obj; },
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
  const call = async (fn, req) => { sent.code = 200; const res = { body: null }; await fn(req, res); return res.body; };
  return {
    store, dealers, deps, applied, notes, sent, call,
    tick: (ms) => { clock += ms; }, now: () => clock, setFail: (v) => { failApply = v; },
    dealer: (body) => call(dealers.handle, { uid: "u_dealer", body }),
    adminCall: (body) => call(dealers.handleAdmin, { uid: "sa", body }),
    doc: async (body) => { const o = {}; await dealers.handleDoc({ uid: "u_dealer", body }, { writeHead: (c, hd) => { o.headers = hd; }, end: (f) => { o.file = f; } }); return o; },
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

const legal = { type: "ooo", name: "ООО «Ромашка»", inn: "7707083893", ogrn: "1027700132195", kpp: "773601001", signer: "генерального директора Иванова Ивана Ивановича", address: "Москва", account: "40702810200000000001", bank: "Банк", bik: "044525225", corrAccount: "30101810400000000225", email: "docs@romashka.ru" };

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
  assert.ok(JSON.stringify(blocks).includes(DEALER_TERMS_EDITION));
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
  await assert.rejects(h.adminCall({ action: "commissionsPaid", id: "D1" }), /не принял договор/, "без договора платить не за что");
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.adminCall({ action: "commissionsPaid", id: "D1" });
  const after = await h.dealer({ action: "dashboard" });
  assert.deepStrictEqual([after.commissions.accrued, after.commissions.paid], [0, 1395]);
  // Вернули режим «баланс» — заведения снова платит дилер.
  await h.dealers.syncMode("D1", "balance");
  assert.strictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerDirect, false);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "balance" }, { merge: true });
  assert.strictEqual(await h.dealers.onDirectPayment({ invId: 105, kind: "tenant", id: "t1", amount: 2790 }), null, "режим «баланс» — процента нет");
});

const direct = async (h, extra = {}) => {
  await setup(h);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "direct", firstPct: 30, renewPct: 20, ...extra }, { merge: true });
  await h.dealer({ action: "legal", legal: { ...legal, vat: "none" } });
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
};
const xml = (file) => { const zlib = require("zlib"); let out = ""; for (let i = 0; i < file.length - 4; i++) { if (file.readUInt32LE(i) !== 0x04034b50) continue; const m = file.readUInt16LE(i + 8); const n = file.readUInt32LE(i + 18); const st = i + 30 + file.readUInt16LE(i + 26) + file.readUInt16LE(i + 28); const b = file.subarray(st, st + n); out += (m === 8 ? zlib.inflateRawSync(b) : b).toString("utf8"); } return out.replace(/<[^>]+>/g, "").replace(/\u00a0/g, " "); };

test("выплата вознаграждения: запрос дилера, назначение платежа, акт, другой расчёт после возврата клиенту", async () => {
  const h = harness();
  await direct(h);
  await assert.rejects(h.dealer({ action: "payoutRequest" }), /ничего нет/);
  await h.dealers.onDirectPayment({ invId: 501, kind: "tenant", id: "t1", amount: 2790 });
  await h.dealers.onDirectPayment({ invId: 502, kind: "tenant", id: "t1", amount: 2790.55 });
  assert.strictEqual((await h.dealer({ action: "payoutRequest" })).amount, 1395.11);
  await assert.rejects(h.dealer({ action: "payoutRequest" }), /уже отправлен/);
  const p = (await h.adminCall({ action: "list" })).payouts[0];
  assert.deepStrictEqual([p.total, p.stop, p.items.length, !!p.askedAt, p.payTo.account], [1395.11, "", 2, true, legal.account]);
  assert.match(p.purpose, /^Оплата услуг по договору № ДЛ-\S+ от \d\d\.\d\d\.\d{4}, акт № ДЛ-\S+-В1 от \d\d\.\d\d\.\d{4}\. НДС не облагается$/);
  const draft = xml((await h.doc({ doc: "commissionAct" })).file);
  assert.match(draft, /1 395,11 руб\. \(одна тысяча триста девяносто пять руб\. 11 коп\.\), НДС не облагается/);
  await h.adminCall({ action: "commissionsPaid", id: "D1", sum: p.total });
  await assert.rejects(h.adminCall({ action: "commissionsPaid", id: "D1", sum: p.total }), /к выплате нет/, "второе нажатие");
  const c = (await h.dealer({ action: "dashboard" })).commissions;
  assert.deepStrictEqual([c.accrued, c.paid, c.payouts.length, c.payouts[0].amount], [0, 1395.11, 1, 1395.11]);
  // Реквизиты потом поменялись — подписанный акт остаётся с прежними.
  await h.dealer({ action: "legal", legal: { ...legal, name: "ООО «Новое имя»", vat: "22" } });
  const act = xml((await h.doc({ doc: "commissionAct", payoutId: c.payouts[0].id })).file);
  assert.ok(act.includes(legal.name) && !act.includes("Новое имя"));
  assert.match(act, /-В1/);
  // Клиенту вернули первую оплату: следующая выплата меньше, новая «первая» — снова 30 %.
  const first = c.list.find((x) => x.first);
  await h.adminCall({ action: "commissionRefund", commissionId: first.id });
  await assert.rejects(h.adminCall({ action: "commissionRefund", commissionId: first.id }), /уже учтён/);
  await assert.rejects(h.adminCall({ action: "commissionRefund", commissionId: `${first.id}_back` }), /строка возврата/);
  await h.dealers.onDirectPayment({ invId: 503, kind: "tenant", id: "t1", amount: 2790 });
  const q = (await h.adminCall({ action: "list" })).payouts[0];
  assert.strictEqual(q.total, -279, "837 сняли, 558 начислили");
  await assert.rejects(h.adminCall({ action: "commissionsPaid", id: "D1" }), /к выплате нет/);
  await h.dealers.onDirectPayment({ invId: 504, kind: "tenant", id: "t1", amount: 2790 });
  const z = (await h.adminCall({ action: "list" })).payouts[0];
  assert.deepStrictEqual([z.total, z.actNumber.slice(-2)], [279, "В2"]);
  assert.match(z.purpose, /В том числе НДС 22 % — 50,31 руб\.$/);
  const month = new Date(h.now() + 3 * 3600e3).toISOString().slice(0, 7);
  const rep = await h.dealer({ action: "staffReport", month });
  assert.strictEqual(rep.rows.reduce((n, r) => n + r.renewals, 0), 3, "возврат вычитается и в отчёте");
  // Единственную оплату заведения вернули — следующая снова первая.
  await h.store.collection("tenants").doc("t2").set({ dealerId: "D1", dealerDirect: true }, { merge: true });
  await h.dealers.onDirectPayment({ invId: 505, kind: "tenant", id: "t2", amount: 1000 });
  await h.adminCall({ action: "commissionRefund", commissionId: "c_505" });
  assert.strictEqual((await h.dealers.onDirectPayment({ invId: 506, kind: "tenant", id: "t2", amount: 1000 })).pct, 30);
  // Чужая выплата и чужой акт.
  await h.store.collection("partners").doc("D3").set({ uid: "u_d3", kind: "dealer", status: "active" });
  await assert.rejects(h.call(h.dealers.handleDoc, { uid: "u_d3", body: { doc: "commissionAct", payoutId: c.payouts[0].id } }), /не найдена/);
  await assert.rejects(h.call(h.dealers.handleAdmin, { uid: "u_dealer", body: { action: "commissionRefund", commissionId: first.id } }), /супер-админ/);
});

test("условия: снижение — через 30 дней или по согласию дилера, повышение — сразу", async () => {
  const h = harness();
  await direct(h);
  const ref = h.store.collection("partners").doc("D1");
  const save = async (patch) => { const cur = (await ref.get()).data(); const next = h.dealers.planTerms("D1", cur, patch); await ref.set(patch, { merge: true }); return next; };
  assert.ok(await save({ firstPct: 25, renewPct: 22 }));
  let d = (await h.dealer({ action: "dashboard" })).dealer;
  assert.deepStrictEqual([d.firstPct, d.renewPct, d.next.values], [30, 22, { firstPct: 25 }]);
  const from = d.next.from;
  h.tick(5 * DAY);
  await save({ firstPct: 25, renewPct: 22 });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.next.from, from, "повторное сохранение срок не сдвигает");
  assert.strictEqual((await h.dealers.onDirectPayment({ invId: 601, kind: "tenant", id: "t1", amount: 1000 })).pct, 30, "до срока — по-старому");
  h.tick(26 * DAY);
  await h.dealers.runDaily();
  d = (await h.dealer({ action: "dashboard" })).dealer;
  assert.deepStrictEqual([d.firstPct, d.next], [25, null]);
  await save({ discountPct: 20 });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.discountPct, 30);
  await h.dealer({ action: "acceptNext" });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.discountPct, 20);
  await assert.rejects(h.dealer({ action: "acceptNext" }), /нет/);
  await save({ discountPct: 10 });
  await save({ discountPct: 20 });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.next, null, "передумали — объявление снято");
});

test("заведение привязали вручную: способ оплаты нового дилера, чужое автопродление не остаётся", async () => {
  const h = harness();
  await direct(h);
  const t2 = h.store.collection("tenants").doc("t2");
  await h.adminCall({ action: "attach", id: "D1", kind: "tenant", targetId: "t2" });
  assert.strictEqual((await t2.get()).data().dealerDirect, true, "клиент платит сам — кнопка оплаты есть");
  await t2.set({ dealerAutoRenew: { on: true, planId: "biz", billingPeriod: "yearly" }, dealerStaffId: "S1" }, { merge: true });
  await h.store.collection("partners").doc("D2").set({ uid: "u_d2", kind: "dealer", status: "active", dealerBalance: 90000 });
  await h.adminCall({ action: "attach", id: "D2", kind: "tenant", targetId: "t2" });
  const x = (await t2.get()).data();
  assert.deepStrictEqual([x.dealerId, x.dealerDirect, x.dealerAutoRenew, x.dealerStaffId], ["D2", false, undefined, undefined]);
  assert.ok(h.notes.some((n) => n.id === "D1" && /другому дилеру/.test(n.html)));
  await h.adminCall({ action: "detach", kind: "tenant", targetId: "t2" });
  assert.strictEqual((await t2.get()).data().dealerDirect, undefined);
});

test("акцепты не затираются; другой ИНН — новая сторона и новый договор; смена способа расчётов — подтвердить", async () => {
  const h = harness();
  await direct(h);
  await h.dealer({ action: "acceptTerms", accept: true });
  const log = (await h.store.collection("dealerAcceptances").get()).docs.map((d) => d.data());
  assert.strictEqual(log.length, 2);
  assert.ok(log.every((x) => x.sha256 === require("crypto").createHash("sha256").update(x.text).digest("hex") && x.text.includes("4.8.2") && x.edition === DEALER_TERMS_EDITION));
  const ip = { type: "ip", name: "Петров Пётр Петрович", inn: "500100732259", ogrn: "304500116000157", address: "Казань", account: "40802810100000000001", bank: "Банк", bik: "044525225" };
  await h.dealers.move("D1", 100, { type: "topup" });
  await assert.rejects(h.dealer({ action: "legal", legal: ip }), /другая сторона договора/);
  await h.dealers.move("D1", -100, { type: "adjust" });
  await h.dealer({ action: "legal", legal: ip });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.termsAcceptedAt, null);
  await h.dealer({ action: "acceptTerms", accept: true });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.termsOutdated, false);
  await h.store.collection("partners").doc("D1").set({ dealerMode: "balance" }, { merge: true });
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.termsOutdated, true);
});

test("реквизиты: ошибка в цифре счёта или ОГРН и личная карта вместо счёта — не сохранить", () => {
  const { accountOk, ogrnOk } = require("./dealers");
  assert.ok(accountOk("40702810305310000014", "042202894") && !accountOk("40702810105310000014", "042202894"));
  assert.ok(ogrnOk("1027700132195") && ogrnOk("304500116000157") && !ogrnOk("1027700132196") && !ogrnOk("304500116000158"));
  assert.throws(() => cleanLegal({ ...legal, account: "40702810300000000001" }), /не подходят друг к другу/);
  assert.throws(() => cleanLegal({ ...legal, account: "40817810200000000001" }), /личный счёт физлица/);
  assert.throws(() => cleanLegal({ ...legal, ogrn: "1027700132196" }), /контрольная цифра/);
});

test("поступление: сумма и день из выписки, двойное нажатие, отмена вместе с оплатой, доход по месяцу банка", async () => {
  const h = harness();
  await setup(h);
  await h.dealer({ action: "acceptTerms", accept: true });
  const inv = await h.dealer({ action: "topup", amount: 10000 });
  h.tick(22 * DAY); // 2 января: деньги пришли 31 декабря
  await assert.rejects(h.adminCall({ action: "invoicePaid", invoiceId: inv.id, date: "2027-02-01" }), /ещё не наступил/);
  await assert.rejects(h.adminCall({ action: "invoicePaid", invoiceId: inv.id, date: "2026-12-01" }), /раньше счёта/);
  await assert.rejects(h.adminCall({ action: "invoicePaid", invoiceId: inv.id, amount: -5 }), /сумму/);
  const go = () => h.adminCall({ action: "invoicePaid", invoiceId: inv.id, amount: 9500.5, date: "2026-12-31" });
  await Promise.all([go(), go(), h.dealer({ action: "cancelInvoice", id: inv.id }).catch(() => {})]);
  const d = await h.dealer({ action: "dashboard" });
  assert.deepStrictEqual([d.dealer.balance, d.invoices[0].status, d.invoices[0].amount], [9500.5, "paid", 9500.5]);
  // Сервер упал между балансом и отметкой счёта: владелец нажмёт ещё раз — второй раз не зачислим.
  await h.store.collection("dealerInvoices").doc(inv.id).set({ status: "issued" }, { merge: true });
  await go();
  assert.strictEqual((await h.dealer({ action: "dashboard" })).dealer.balance, 9500.5);
  assert.strictEqual((await h.adminCall({ action: "books", year: 2026 })).received, 9500.5);
  assert.strictEqual((await h.adminCall({ action: "books", year: 2027 })).received, 0);
});

test("сервер остановился между списанием и продлением: доводим до конца, деньги не теряются и не двоятся", async () => {
  const h = harness();
  await setup(h);
  await h.dealer({ action: "acceptTerms", accept: true });
  await h.dealers.markVenue({ ownerUid: "owner1", tenantId: "t1" });
  await h.dealers.move("D1", 10000, { type: "topup" });
  const bal = async () => (await h.store.collection("partners").doc("D1").get()).data().dealerBalance;
  const charge = (id) => h.dealers.move("D1", -1953, { id, type: "charge", pending: true, target: { kind: "tenant", id: "t1", name: "Кафе" }, planId: "biz", billingPeriod: "monthly", retail: 2790 });
  await charge("crash1");
  await h.dealers.recoverCharges();
  assert.strictEqual(h.applied.length, 0, "свежее списание не трогаем: продление может ещё идти");
  h.tick(6 * 60 * 1000);
  await h.dealers.recoverCharges();
  await h.dealers.recoverCharges();
  assert.deepStrictEqual([h.applied.length, await bal()], [1, 8047]);
  // Продлить не удаётся — деньги возвращаются ровно один раз.
  await charge("crash2");
  h.tick(6 * 60 * 1000);
  h.setFail(true);
  await h.dealers.recoverCharges();
  await h.dealers.recoverCharges();
  h.setFail(false);
  await h.dealers.recoverCharges();
  assert.deepStrictEqual([h.applied.length, await bal()], [1, 8047]);
  // Срок сдвинулся, а потом сбой: деньги не возвращаем — иначе продление бесплатное.
  await charge("crash3");
  await h.store.collection("billingEvents").doc("dealer_crash3").set({ periodApplied: true, applied: false });
  h.tick(6 * 60 * 1000);
  h.setFail(true);
  await h.dealers.recoverCharges();
  assert.strictEqual(await bal(), 6094);
  // Цена на экране уже не та.
  h.setFail(false);
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly", expect: 1500 }), /Цена изменилась/);
  assert.strictEqual(await bal(), 6094);
  await h.store.collection("tenants").doc("t1").set({ status: "suspended" }, { merge: true });
  await assert.rejects(h.dealer({ action: "renew", kind: "tenant", id: "t1", planId: "biz", billingPeriod: "monthly" }), /заблокировано/);
});

test("удаление дилера: сначала расчёты, потом его заведения платят сами; сбой начисления не теряет оплату", async () => {
  const h = harness();
  await direct(h);
  await h.dealers.move("D1", 500, { type: "topup" });
  await h.dealers.queueDirect({ invId: 801, kind: "tenant", id: "t1", amount: 1000 });
  await h.dealers.runDaily();
  await h.dealers.runDaily();
  assert.deepStrictEqual(await h.dealers.debtsOf("D1"), ["на балансе 500 ₽", "начислено к выплате 300 ₽"]);
  assert.strictEqual((await h.store.collection("dealerPending").get()).size, 0);
  assert.strictEqual(await h.dealers.releaseAll("D1"), 1);
  assert.strictEqual((await h.store.collection("tenants").doc("t1").get()).data().dealerId, undefined);
  await assert.rejects(h.call(h.dealers.handleAdmin, { uid: "u_dealer", body: { action: "amounts" } }), /супер-админ/);
});

test("деньги дилера: случайные операции вперемешку и со сбоями — всё сходится до копейки", async () => {
  let seed = Number(process.env.DEALER_SEED) || 20261225;
  const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return Math.floor(seed / 2147483648 * n); };
  const h = harness();
  await direct(h);
  await h.store.collection("tenants").doc("t2").set({ dealerId: "D1", dealerDirect: false }, { merge: true });
  const cents = (n) => Math.round(n * 100);
  const all = async (c, f = () => true) => (await h.store.collection(c).get()).docs.map((d) => ({ id: d.id, ...d.data() })).filter(f);
  let inv = 1000;
  let transferred = 0; // что владелец «перевёл» дилеру вознаграждением
  const quiet = (p) => p.catch((e) => { if (!e.status || e.status >= 500 && !/не прошло/.test(e.message)) throw e; });
  const steps = [
    async () => { const x = await quiet(h.dealer({ action: "topup", amount: 1000 + rnd(900000) / 100 })); if (x) await quiet(h.adminCall({ action: "invoicePaid", invoiceId: x.id, amount: 1 + rnd(1000000) / 100 })); },
    () => quiet(h.dealer({ action: "renew", kind: "tenant", id: "t2", planId: "biz", billingPeriod: ["monthly", "semiannual"][rnd(2)] })),
    () => quiet(h.dealer({ action: "refundRequest", amount: 1 + rnd(100000) / 100 })),
    async () => { const [r] = await all("dealerRefunds", (x) => x.status === "requested"); if (r) await Promise.all([quiet(h.dealer({ action: "refundCancel", id: r.id })), quiet(h.adminCall({ action: "refundPaid", id: r.id }))]); },
    async () => { const n = inv++; const pay = () => h.dealers.onDirectPayment({ invId: n, kind: "tenant", id: "t1", amount: 1 + rnd(600000) / 100 }); await Promise.all([pay(), pay()]); },
    async () => { const list = await all("dealerCommissions", (x) => !x.reversalOf && !x.refundedAt); if (list.length) await quiet(h.adminCall({ action: "commissionRefund", commissionId: list[rnd(list.length)].id })); },
    async () => { const two = () => h.adminCall({ action: "commissionsPaid", id: "D1" }).then((r) => { transferred = cents(transferred / 100 + r.paid); }).catch((e) => { if (!/к выплате нет/.test(e.message)) throw e; }); await Promise.all([two(), two()]); },
  ];
  for (let round = 0; round < 60; round++) {
    h.setFail(rnd(4) === 0);
    await Promise.all(Array.from({ length: 1 + rnd(4) }, () => steps[rnd(steps.length)]()));
    h.setFail(false);
    h.tick(10 * 60 * 1000);
    if (rnd(5) === 0) await h.dealers.recoverCharges();
    const d = (await h.store.collection("partners").doc("D1").get()).data();
    const ops = await all("dealerOps");
    assert.strictEqual(cents(d.dealerBalance || 0), ops.reduce((n, o) => n + cents(o.amount), 0), `баланс = сумма операций, круг ${round}`);
    assert.ok((d.dealerBalance || 0) >= 0);
    const com = await all("dealerCommissions");
    assert.strictEqual(cents(d.dealerEarned || 0), com.filter((x) => x.status === "accrued").reduce((n, x) => n + cents(x.commission), 0), `к выплате, круг ${round}`);
    assert.strictEqual(transferred, com.filter((x) => x.status === "paid").reduce((n, x) => n + cents(x.commission), 0), `выплачено, круг ${round}`);
    assert.strictEqual(transferred, (await all("dealerPayouts")).reduce((n, x) => n + cents(x.amount), 0));
    const back = new Set(ops.filter((o) => o.type === "refund").map((o) => o.refundOf));
    assert.strictEqual(ops.filter((o) => o.type === "charge" && !back.has(o.id)).length, h.applied.length, `списано ровно за прошедшие продления, круг ${round}`);
  }
  const b = await h.adminCall({ action: "books", year: 2026 });
  assert.strictEqual(cents(b.dealers.find((x) => x.id === "D1").closing), cents((await h.store.collection("partners").doc("D1").get()).data().dealerBalance), "бухгалтерия сходится с балансом");
  assert.ok(h.applied.length > 3 && transferred > 0, "прогон не пустой");
});

test("договор: ZalPOS не уводит клиентов дилера; шаблон дилера с заведением под оба способа", async () => {
  const { contractBlocks, clientContractBlocks, actBlocks } = require("./dealer-contract");
  for (const dealerMode of ["balance", "direct"]) {
    const t = JSON.stringify(contractBlocks({ dealer: { dealerMode, dealerLegal: legal }, number: "ДЛ-1", platform: { taxRegime: "npd" } }));
    assert.match(t, /5\.4\. Пока Договор действует .* сам не обращается к Пользователям Дилера с предложением перейти на прямую оплату/);
    assert.strictEqual(/4\.8\.1/.test(t), dealerMode === "direct");
    const c = JSON.stringify(clientContractBlocks({ dealer: { dealerMode, dealerLegal: { ...legal, vat: "none" } }, contractNumber: "ДЛ-1", contractAt: Date.UTC(2026, 11, 25) }));
    assert.ok(c.includes(legal.name) && c.includes(legal.account) && !/undefined|null|NaN/.test(c));
    assert.strictEqual(/СУБЛИЦЕНЗИОННЫЙ/.test(c), dealerMode === "balance");
    assert.ok(/оферте на сайте/.test(c) === (dealerMode === "direct"));
  }
  const act = (now) => JSON.stringify(actBlocks({ year: 2026, month: 12, rows: [], now }));
  assert.match(act(Date.UTC(2026, 11, 25)), /ЧЕРНОВИК/);
  assert.ok(!/ЧЕРНОВИК/.test(act(Date.UTC(2027, 0, 1))));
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
