"use strict";
// Счёт по QR с предчека (bill-pay.js) и возврат онлайн-оплаты с кассы
// (guest-pay.js): части счёта с разных телефонов, чаевые, гонки, чужие ключи,
// возврат у каждого банка, обрыв связи. Банк подставной и помнит платежи.
const assert = require("node:assert/strict");
const gp = require("./guest-pay");
const { createBillPay } = require("./bill-pay");
const { fakeDb, admin, HttpError } = require("./test-helpers");

const A = "a".repeat(20), B = "b".repeat(20), C = "c".repeat(20);
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

/** Банк: сбер (RBS) | tinkoff | raiffeisen. state: id → new|paid|refunded; down — не отвечает. */
function stand(provider = "sber", { demo = false } = {}) {
  const { db, store } = fakeDb();
  const bank = { state: new Map(), sums: new Map(), refunds: [], down: false, refuse: "", n: 0, dropReply: false };
  const json = (o, status = 200) => ({ status, text: JSON.stringify(o) });
  const http = async (url, opts = {}) => {
    if (bank.down) throw new Error("connect ECONNREFUSED");
    const u = new URL(url), name = u.pathname.split("/").pop();
    const refund = (id, sum) => {
      if (bank.refuse) return false;
      const unit = provider === "raiffeisen" ? 1 : 100, back = bank.refunds.filter((r) => r[0] === id).reduce((a, r) => a + r[1], 0) + sum;
      if (bank.sums.has(id) && back > bank.sums.get(id)) { bank.over = true; return false; }
      bank.refunds.push([id, sum]);
      bank.left = (bank.sums.get(id) || back) - back;
      bank.state.set(id, bank.left / unit > 0.004 ? "part" : "refunded");
      if (bank.dropReply) { bank.dropReply = false; throw new Error("timeout"); }
      return true;
    };
    if (provider === "sber") {
      const q = new URLSearchParams(opts.body);
      if (name === "register.do") {
        const id = `o${++bank.n}`;
        bank.state.set(id, "new"); bank.sums.set(id, Number(q.get("amount")));
        bank.back = q.get("returnUrl");
        return json({ orderId: id, formUrl: `https://pay.example/${id}` });
      }
      const id = q.get("orderId"), st = bank.state.get(id);
      if (name === "getOrderStatusExtended.do") return st ? json({ orderStatus: { new: 0, paid: 2, part: 2, refunded: 4, gone: 6 }[st], errorCode: "0",
        paymentAmountInfo: { refundedAmount: bank.refunds.filter((r) => r[0] === id).reduce((a, r) => a + r[1], 0) } }) : json({ errorCode: "6" });
      if (name === "decline.do") { if (st === "new") bank.state.set(id, "gone"); return json({ errorCode: "0" }); }
      if (name === "refund.do") return refund(id, Number(q.get("amount"))) ? json({ errorCode: "0" }) : json({ errorCode: "7", errorMessage: bank.refuse });
    }
    if (provider === "tinkoff") {
      const b = JSON.parse(opts.body), id = String(b.PaymentId || "");
      if (name === "Init") { const n = String(900 + ++bank.n); bank.state.set(n, "new"); bank.sums.set(n, b.Amount); return json({ Success: true, PaymentId: n }); }
      if (name === "GetQr") return json({ Success: true, Data: `https://qr.nspk.ru/${id}` });
      const st = bank.state.get(id);
      if (name === "GetState") return json({ Success: true, Status: { new: "NEW", paid: "CONFIRMED", part: "PARTIAL_REFUNDED", refunded: "ASYNC_REFUNDING", gone: "CANCELED" }[st] });
      if (name === "Cancel") {
        if (st !== "paid" && st !== "part") { bank.state.set(id, "gone"); return json({ Success: true, Status: "CANCELED" }); }
        return refund(id, b.Amount || bank.sums.get(id)) ? json({ Success: true, Status: bank.left ? "PARTIAL_REFUNDED" : "REFUNDED", NewAmount: bank.left }) : json({ Success: false, Message: bank.refuse });
      }
    }
    if (provider === "raiffeisen") {
      if (/qr\/register$/.test(u.pathname)) { const b = JSON.parse(opts.body), id = `AD${++bank.n}`; bank.state.set(id, "new"); bank.sums.set(id, b.amount); bank.order = { ...bank.order, [b.order]: id }; return json({ code: "SUCCESS", qrId: id, payload: `https://qr.nspk.ru/${id}` }); }
      if (/payment-info$/.test(u.pathname)) return json({ paymentStatus: bank.state.get(u.pathname.split("/").at(-2)) === "paid" ? "SUCCESS" : "NO_INFO" });
      if (/sbp\/v1\/refund$/.test(u.pathname)) {
        assert.equal(opts.headers.Authorization, "Bearer pw", "возврат подписан ключом");
        const b = JSON.parse(opts.body);
        bank.asked = b;
        return refund(bank.order[b.order], b.amount) ? json({ code: "SUCCESS", refundStatus: "IN_PROGRESS" }) : json({ code: "ERROR", message: bank.refuse });
      }
      if (/sbp\/v1\/refund\//.test(u.pathname)) return bank.asked && u.pathname.endsWith(bank.asked.refundId) && bank.refunds.length && !bank.refuse ? json({ code: "SUCCESS", refundStatus: "COMPLETED" }) : json({ code: "ERROR.REFUND_NOT_FOUND" }, 404);
      return json({});
    }
    return json({});
  };
  const deps = {
    db: () => db, admin, HttpError, verifyAuth: async (req) => ({ uid: req.uid || "kassa1" }),
    parseJsonBody: async (req) => req.body || {}, readBody: async (req) => req.raw || "",
    sendJson: (res, status, body) => { res.status = status; res.body = body; },
    requireTenantRole: async (t, uid) => { if (uid === "stranger") throw new HttpError(403, "нет доступа"); },
  };
  const pay = gp.createGuestPay({ ...deps, publicUrl: "https://x/saas", httpImpl: http });
  const page = createBillPay({ ...deps, guestPay: pay, venueName: async () => "Кафе", publicUrl: "https://x/saas" });
  const creds = { onlinePayProvider: provider, onlinePayLogin: "shop", onlinePayPassword: "pw" };
  store.set("tenants/t1", { status: "active", ...(demo ? { demo: true } : {}) });
  store.set("tenants/t1/settings/integrations", { ...creds, onlinePayVerified: gp.credsPrint(gp.onlinePaySettings(creds)) });
  store.set("tenants/t1/meta/venueProfile", { guestSbpPay: true, sellerName: "ООО «Лето»", sellerInn: "7707083893", sellerOgrn: "1027700132195", sellerAddress: "Москва, ул. Летняя, 1" });
  store.set("tenants/t1/sessions/s1", { status: "active", tableName: "Стол 4", employeeId: "e1", orderItems: [
    { menuItemId: "m1", name: "Паста", price: 700, qty: 1 }, { menuItemId: "m2", name: "Чай", price: 150, qty: 2 }] });
  const link = async (uid) => { const res = {}; await page.handleLink({ uid, body: { tenantId: "t1", sessionId: "s1" } }, res); return res.body; };
  const ask = async (key, sub, who, body) => {
    const res = {};
    await page.serve({ method: body ? "POST" : "GET", headers: { "x-bill-key": key, "x-bill-who": who }, body: body && { ...body, who } }, res, sub);
    return res.body;
  };
  const refund = async (action = "refund", uid) => { const res = {}; await pay.handleRefund({ uid, body: { tenantId: "t1", sessionId: "s1", action } }, res); return res.body.payments; };
  const calls = () => [...store].filter(([k]) => k.startsWith("tenants/t1/waiterCalls/")).map(([, v]) => v.comment);
  const ses = () => store.get("tenants/t1/sessions/s1");
  return { store, bank, pay, page, link, ask, refund, calls, ses };
}
const keyOf = (l) => l.url.split("#")[1];

test("QR один на счёт; трое платят по частям, с чаевыми — ни рублём больше", async () => {
  const x = stand();
  x.store.set("tenants/t1/meta/tipsTeam", { members: { e1: { position: "Официант", since: admin.firestore.Timestamp.now() } } });
  const l = await x.link();
  assert.equal(l.ready, true);
  assert.equal(l.due, 1000);
  assert.equal((await x.link()).url, l.url, "второй предчек — тот же QR");
  const k = keyOf(l);
  let d = await x.ask(k, "data", A);
  assert.deepEqual([d.venue, d.table, d.bill, d.left, d.lines.length, d.seller.inn], ["Кафе", "Стол 4", 1000, 1000, 2, "7707083893"]);
  assert.ok(!JSON.stringify(d).includes("e1"), "сотрудников на странице нет");

  const a = await x.ask(k, "start", A, { amount: 400, tip: 50 });
  assert.equal(a.amount, 450);
  assert.equal(x.bank.sums.get("o1"), 45000);
  assert.equal(x.bank.back, `https://x/saas/pay/#${k}`, "из банка — обратно на счёт");
  // Пока A платит, B видит только остаток.
  d = await x.ask(k, "data", B);
  assert.deepEqual([d.left, d.held, d.mine], [600, 400, undefined]);
  const b = await x.ask(k, "start", B, { amount: 5000 });
  assert.equal(b.amount, 600, "больше остатка не берём");
  await assert.rejects(x.ask(k, "start", C, { amount: 10 }), (e) => e.status === 409 && /с другого телефона/.test(e.message));
  // Чужой платёж не узнать и не отменить.
  await assert.rejects(x.ask(k, "status", C, { paymentId: a.paymentId }), (e) => e.status === 404);
  await assert.rejects(x.ask(k, "cancel", C, { paymentId: a.paymentId }), (e) => e.status === 404);

  x.bank.state.set("o1", "paid");
  assert.equal((await x.ask(k, "status", A, { paymentId: a.paymentId })).status, "paid");
  await x.ask(k, "status", A, { paymentId: a.paymentId });
  assert.equal(x.ses().guestPaidTotal, 450, "повтор не задваивает");
  const tip = x.store.get(`tenants/t1/tips/pay_${a.paymentId}`);
  assert.deepEqual([tip.amount, tip.target, tip.employeeId, tip.status], [50, "employee", "e1", "pending"]);
  assert.match(x.calls()[0], /часть счёта.*450 ₽, из них чаевые 50 ₽\. Осталось 600 ₽/);
  x.bank.state.set("o2", "paid");
  await x.ask(k, "status", B, { paymentId: b.paymentId });
  assert.match(x.calls()[1], /оплачен полностью.*600 ₽ — можно закрывать/);
  d = await x.ask(k, "data", C);
  assert.deepEqual([d.due, d.paid], [0, 1050]);
  await assert.rejects(x.ask(k, "start", C, { amount: 100 }), /уже оплачен/);
});

test("дозаказ после предчека виден сразу; передумал — сумма свободна; скидка и обслуживание", async () => {
  const x = stand();
  const k = keyOf(await x.link());
  const s = x.ses();
  x.store.set("tenants/t1/sessions/s1", { ...s, discountPercent: 10, orderItems: [...s.orderItems, { menuItemId: "zalpos_service", name: "Обслуживание 10 %", price: 90, qty: 1 }] });
  let d = await x.ask(k, "data", A);
  assert.equal(d.bill, 990);
  assert.deepEqual(d.lines.map((l) => l.pay), [630, 270, 90]);
  assert.equal(d.lines[2].common, true, "обслуживание — на всех, не отдельной строкой выбора");
  const a = await x.ask(k, "start", A, { amount: 989.5 });
  assert.equal(a.amount, 990, "хвост меньше рубля не оставляем");
  assert.equal((await x.ask(k, "data", A)).mine.amount, 990);
  assert.equal((await x.ask(k, "cancel", A, { paymentId: a.paymentId })).status, "failed");
  assert.equal(x.bank.state.get("o1"), "gone", "ссылка погашена в банке");
  assert.equal((await x.ask(k, "data", B)).left, 990);
  // Успел заплатить, пока жал «Отменить».
  const again = await x.ask(k, "start", A, { amount: 300 });
  x.bank.state.set("o2", "paid");
  assert.equal((await x.ask(k, "cancel", A, { paymentId: again.paymentId })).status, "paid");
  assert.equal(x.ses().guestPaidTotal, 300);
  // Приложение гостя при этом берёт только остаток.
  x.store.set("tenants/t1/sessionClaims/s1", { uid: "guest" });
  await x.ask(k, "start", B, { amount: 200 });
  const res = {};
  await x.pay.handleStart({ uid: "guest", body: { tenantId: "t1", sessionId: "s1" } }, res);
  assert.equal(res.body.amount, 490);
});

test("кривые суммы, чужие ключи, закрытый счёт, чужой сотрудник, нет банка", async () => {
  const x = stand();
  await assert.rejects(x.link("stranger"), (e) => e.status === 403);
  const k = keyOf(await x.link());
  for (const amount of [0, -5, NaN, "abc", null, Infinity, 0.5]) await assert.rejects(x.ask(k, "start", A, { amount }), (e) => e.status === 400, String(amount));
  for (const tip of [-1, 5000, Infinity]) await assert.rejects(x.ask(k, "start", A, { amount: 100, tip }), (e) => e.status === 400, String(tip));
  await assert.rejects(x.ask(k, "data", "x"), (e) => e.status === 400);
  for (const bad of ["", "../x", "A".repeat(24)]) await assert.rejects(x.ask(bad, "data", A), (e) => e.status === 404);
  // Вкладка со старым счётом опрашивает сервер: банить за это Wi-Fi заведения нельзя.
  assert.ok(!/authFailed\(/.test(require("fs").readFileSync(require.resolve("./bill-pay"), "utf8")));
  x.store.set("tenants/t1/sessions/s1", { ...x.ses(), status: "closed" });
  assert.deepEqual(await x.ask(k, "data", A), { venue: "Кафе", open: false }, "закрытый счёт ничего не показывает");
  await assert.rejects(x.ask(k, "start", A, { amount: 100 }), /уже закрыт/);
  assert.equal((await x.link()).ready, false);
  const y = stand();
  y.store.set("tenants/t1/meta/venueProfile", {});
  assert.equal((await y.link()).ready, false, "без банка QR не печатаем");
  const z = stand("sber", { demo: true });
  const r = await z.ask(keyOf(await z.link()), "start", A, { amount: 500 });
  assert.equal(r.status, "paid");
  assert.equal(z.bank.n, 0, "в демо банк не трогаем");
});

test("двое нажали разом на весь счёт — платит один", async () => {
  const x = stand();
  const k = keyOf(await x.link());
  const r = await Promise.allSettled([A, B, C].map((w) => x.ask(k, "start", w, { amount: 1000 })));
  assert.deepEqual(r.map((v) => v.status).sort(), ["fulfilled", "rejected", "rejected"]);
});

for (const [provider, done] of [["sber", "done"], ["tinkoff", "progress"], ["raiffeisen", "done"]]) {
  test(`возврат с кассы: ${provider} — один раз, целиком, только по возвращённому чеку`, async () => {
    const x = stand(provider);
    const k = keyOf(await x.link());
    const a = await x.ask(k, "start", A, { amount: 1000, tip: 50 });
    const tip = () => x.store.get(`tenants/t1/tips/pay_${a.paymentId}`).status;
    const id = [...x.bank.state.keys()][0];
    x.bank.state.set(id, "paid");
    await x.ask(k, "status", A, { paymentId: a.paymentId });
    x.store.set("tenants/t1/sessions/s1", { ...x.ses(), status: "closed" });
    await assert.rejects(x.refund("refund", "stranger"), (e) => e.status === 403);
    await assert.rejects(x.refund(), (e) => e.status === 409 && /Сначала оформите/.test(e.message));
    assert.deepEqual(await x.refund("info"), [{ paymentId: a.paymentId, amount: 1050, auto: true, status: "paid" }]);
    x.store.set("tenants/t1/sessions/s1", { ...x.ses(), refunded: true });
    // Банк отказал: деньги не ушли, причина видна, можно ещё раз.
    x.bank.refuse = "Недостаточно средств";
    let [r] = await x.refund();
    assert.equal(r.status, "failed");
    assert.match(r.message, /Недостаточно средств/);
    assert.equal(tip(), "pending", "деньги не ушли — чаевые на месте");
    x.bank.refuse = "";
    const both = await Promise.all([x.refund(), x.refund()]);
    assert.ok(both.flat().every((p) => ["done", "progress"].includes(p.status)), JSON.stringify(both));
    assert.equal(x.bank.refunds.length, 1, "деньги вернулись один раз");
    assert.equal(Number(x.bank.refunds[0][1]), provider === "raiffeisen" ? 1050 : 105000);
    [r] = await x.refund();
    assert.equal(r.status, done);
    assert.equal(tip(), "cancelled", "чаевые вернулись гостю — официанту не положены");
    assert.equal([...x.store].filter(([key, v]) => key.includes("/auditLog/") && v.action === "online_refund").length, 1, "одна запись в журнале");
    // Опоздавшее уведомление банка не превращает возврат обратно в оплату.
    await x.pay.markPaid("t1", a.paymentId);
    assert.equal(x.ses().guestPaidTotal, 1050);
  });
}

for (const provider of ["sber", "tinkoff", "raiffeisen"]) {
  test(`вернули отдельные блюда: ${provider} — банк возвращает только их, по разу; остаток — с чеком`, async () => {
    const x = stand(provider);
    const a = await x.ask(keyOf(await x.link()), "start", A, { amount: 1000, tip: 50 });
    const id = [...x.bank.state.keys()][0];
    const k = provider === "raiffeisen" ? 1 : 100;
    x.bank.state.set(id, "paid");
    await x.pay.billPayStatus("t1", "s1", { paymentId: a.paymentId, who: `bill_${A}` });
    const back = async (sessionId, action = "refund") => { const res = {}; await x.pay.handleRefund({ body: { tenantId: "t1", sessionId, action } }, res); return res.body.payments; };
    const dishes = (n, sum, more = {}) => x.store.set(`tenants/t1/sessions/${n}`, { status: "closed", refunded: true, refundOf: "s1", guestPaidTotal: sum, paymentTerminal: sum, tableName: "Стол 4", ...more });
    x.store.set("tenants/t1/sessions/s1", { ...x.ses(), status: "closed", guestPaidTotal: 850 });
    dishes("b1", 150, { refunded: false });
    await assert.rejects(back("b1"), (e) => e.status === 409);
    dishes("b1", 150);
    // Отказ банка — видно почему, повтор проходит, деньги один раз.
    x.bank.refuse = "Недостаточно средств";
    assert.equal((await back("b1"))[0].status, "failed");
    x.bank.refuse = "";
    const two = (await Promise.all([back("b1"), back("b1")])).flat();
    assert.ok(two.every((p) => p.status === "done" && p.amount === 150), JSON.stringify(two));
    assert.deepEqual(x.bank.refunds, [[id, 150 * k]]);
    assert.equal((await back("b1", "info"))[0].status, "done");
    // Второй возврат блюд — ещё один, а чаевые (50 ₽) в блюда не уходят.
    dishes("b2", 200);
    assert.equal((await back("b2"))[0].status, "done");
    dishes("b3", 5000);
    assert.equal((await back("b3"))[0].amount, 650, "больше, чем заплатили за блюда, не вернуть");
    assert.equal(x.store.get(`tenants/t1/tips/pay_${a.paymentId}`).status, "pending");
    // Потом вернули весь остаток чека: банк отдаёт только то, что осталось.
    x.store.set("tenants/t1/sessions/s1", { ...x.ses(), refunded: true });
    const [rest] = await x.refund();
    assert.equal(rest.amount, 50);
    assert.ok(["done", "progress"].includes(rest.status));
    await x.refund();
    assert.deepEqual(x.bank.refunds.map((r) => r[1] / k), [150, 200, 650, 50]);
    assert.ok(!x.bank.over, "просили больше, чем осталось");
  });
}

test("вернули блюда, а ответ банка потерялся: второй раз деньги не уходят; не ясно — говорим об этом", async () => {
  for (const provider of ["sber", "tinkoff"]) {
    const x = stand(provider);
    const a = await x.ask(keyOf(await x.link()), "start", A, { amount: 1000 });
    const id = [...x.bank.state.keys()][0];
    x.bank.state.set(id, "paid");
    await x.pay.billPayStatus("t1", "s1", { paymentId: a.paymentId, who: `bill_${A}` });
    const back = async (sessionId) => { const res = {}; await x.pay.handleRefund({ body: { tenantId: "t1", sessionId, action: "refund" } }, res); return res.body.payments[0]; };
    for (const [n, sum] of [["b1", 100], ["b2", 200]]) x.store.set(`tenants/t1/sessions/${n}`, { status: "closed", refunded: true, refundOf: "s1", guestPaidTotal: sum });
    x.bank.down = true;
    assert.equal((await back("b1")).status, "unsure");
    x.bank.down = false;
    assert.equal((await back("b1")).status, "failed", "банк ответил: возврата не было");
    x.bank.dropReply = true;
    assert.equal((await back("b1")).status, "done", "ответ потерялся, но банк показывает возврат");
    // Вторая часть: Т-Банк не говорит, какая из частей прошла, — не повторяем.
    x.bank.dropReply = true;
    assert.equal((await back("b2")).status, provider === "sber" ? "done" : "unsure");
    await back("b2");
    assert.equal(x.bank.refunds.length, 2, provider);
  }
});

test("возврат: ответ банка потерялся — второй раз не возвращаем; банк лежит — честно «не знаем»", async () => {
  const x = stand();
  const a = await x.ask(keyOf(await x.link()), "start", A, { amount: 1000 });
  x.bank.state.set("o1", "paid");
  await x.pay.billPayStatus("t1", "s1", { paymentId: a.paymentId, who: `bill_${A}` });
  x.store.set("tenants/t1/sessions/s1", { ...x.ses(), status: "cancelled" });
  x.bank.down = true;
  assert.equal((await x.refund())[0].status, "unsure");
  x.bank.down = false;
  assert.equal((await x.refund())[0].status, "failed", "банк ответил, что возврата не было");
  x.bank.dropReply = true;
  assert.equal((await x.refund())[0].status, "done", "ответ потерялся, но статус говорит, что вернули");
  assert.equal(x.bank.refunds.length, 1);
});

test("возврат QR с экрана кассы — по номеру счёта; Робокасса и смена банка — вручную", async () => {
  const x = stand();
  const res = {};
  await x.pay.handleKassaStart({ body: { tenantId: "t1", amount: 300, sessionId: "s1" } }, res);
  x.bank.state.set("o1", "paid");
  await x.pay.handleKassaStatus({ body: { tenantId: "t1", paymentId: res.body.paymentId } }, {});
  x.store.set("tenants/t1/sessions/s1", { ...x.ses(), refunded: true });
  x.store.set("tenants/t1/guestPayments/rk", { sessionId: "s1", amount: 50, provider: "robokassa", status: "paid", providerId: "1" });
  x.store.set("tenants/t1/guestPayments/old", { sessionId: "s1", amount: 60, provider: "alfa", status: "paid", providerId: "2" });
  const r = Object.fromEntries((await x.refund()).map((p) => [p.amount, p.status]));
  assert.deepEqual(r, { 50: "manual", 60: "manual", 300: "done" });
  assert.deepEqual(x.bank.refunds, [["o1", 30000]]);
});

if (require.main !== module) module.exports = { stand };
else (async () => {
  let failed = 0;
  for (const [name, fn] of tests) {
    try { await fn(); console.log(`  ✓ ${name}`); } catch (e) { failed += 1; console.error(`  ✗ ${name}\n${e.stack}`); }
  }
  console.log(`bill-pay: ${tests.length - failed} из ${tests.length}`);
  process.exit(failed ? 1 : 0);
})();
