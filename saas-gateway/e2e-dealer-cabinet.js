"use strict";
/**
 * Кабинет дилера от реквизитов до денег: договор, оба способа расчётов, оплата
 * клиента картой и по счёту, «Получить выплату», перевод и акт в панели, возврат
 * клиенту, снижение процента, заведение, которое дилер не продлил.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-dealer-cabinet.js [--shots <папка>]
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");
Object.assign(process.env, { ROBOKASSA_LOGIN: "shop", ROBOKASSA_PASSWORD1: "p1", ROBOKASSA_PASSWORD2: "p2" });
const st = require("./e2e-cabinet-stand");

const legal = {
  "f-dl-name": "Петров Пётр Петрович", "f-dl-inn": "500100732259", "f-dl-ogrn": "304500116000157", "f-dl-address": "г. Казань, ул. Мира, 1",
  "f-dl-account": "40802810100000000001", "f-dl-bank": "Банк", "f-dl-bik": "044525225",
};
const has = (page, text) => page.waitForFunction((t) => document.body.innerText.replace(/\s/g, " ").toLowerCase().includes(t), text.toLowerCase());

(async () => {
  const u = await st.user("dealer@test.ru");
  const ref = st.server.partnersStore().doc("partners/PD1");
  await ref.set({ uid: u.uid, email: u.email, name: "Пётр", code: "PETR1", kind: "dealer", discountPct: 30, percent: 0, status: "active", createdAt: st.T(Date.now()) });
  const shot = async (p, name) => { if (st.shots) await p.screenshot({ path: path.join(st.shots, `${name}.png`), fullPage: true }); };
  const p = await st.open(u, { width: 390, height: 844, hash: "#/partner" });
  await p.waitForSelector("#f-dl-legal-save");
  assert.ok((await p.innerText(".pt-terms")).includes("Ваши реквизиты"));
  assert.strictEqual(await p.$("#f-dl-accept"), null, "до реквизитов договор не принять");
  await shot(p, "1-реквизиты");
  for (const [id, v] of Object.entries(legal)) if (id !== "f-dl-bank") await p.fill(`#${id}`, v);
  await p.click("#f-dl-legal-save");
  await has(p, "Осталось указать: банк");
  await p.fill("#f-dl-bank", legal["f-dl-bank"]);
  await p.click("#f-dl-legal-save");
  await p.waitForSelector("#f-dl-accept");
  assert.match(await p.innerText(".pt-terms"), /ИНН\s500100732259/);
  await shot(p, "2-договор");
  // Вернуться исправить и снова дальше.
  await p.click("#f-dl-legal-edit");
  await p.waitForSelector("#f-dl-legal-save");
  await p.click("#f-dl-legal-save");
  await p.waitForSelector("#f-dl-accept");
  const dl = p.waitForEvent("download");
  await p.click("#f-dl-contract");
  assert.ok(fs.statSync(await (await dl).path()).size > 3000);
  await p.check("#f-dl-terms");
  await p.click("#f-dl-accept");
  await p.waitForFunction(() => !document.getElementById("f-dl-accept"));
  await has(p, "баланс");
  assert.ok((await ref.get()).data().dealerTermsAcceptedAt);
  assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "прокрутка вбок");
  await p.context().close();

  await ref.set({ dealerTermsEdition: "Редакция № 1 от 11 декабря 2026 г." }, { merge: true });
  const q = await st.open(u, { hash: "#/partner" });
  await q.waitForSelector("#f-dl-reaccept");
  await shot(q, "3-новая редакция");
  await q.click("#f-dl-reaccept");
  await q.waitForFunction(() => !document.getElementById("f-dl-reaccept"));
  assert.match((await ref.get()).data().dealerTermsEdition, /№ 3/);
  const fits = async (page, what) => assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `прокрутка вбок: ${what}`);
  const saved = async (page, click) => { const w = page.waitForEvent("download"); await click(); return fs.statSync(await (await w).path()).size; };
  await q.click(".dl-money summary");
  await has(q, "Разница уже у вас");
  await fits(q, "как ходят деньги");
  await q.click('[data-dtab="docs"]');
  assert.ok(await saved(q, () => q.click("#f-dl-client-contract")) > 3000);
  await shot(q, "4-документы");
  await q.click('[data-dtab="guide"]');
  await has(q, "Подключили заведение: чей кабинет и кто платит");
  await q.context().close();

  // Владелец платформы переводит дилера на «клиент платит сам».
  const boss = await st.user("boss@test.ru");
  await st.ref(`superAdmins/${boss.uid}`).set({ role: "owner", createdAt: st.T(Date.now()) });
  let bearer = "";
  const m = await st.open(boss, { width: 390, height: 844, hash: "#/admin" });
  await m.waitForSelector('[data-tab="partners"], [data-sec="partners"]', { state: "attached" });
  await m.evaluate(() => document.querySelector('[data-tab="partners"], [data-sec="partners"]').click());
  await m.waitForSelector(".f-dlr-terms");
  const terms = async (v) => {
    await m.click(".f-dlr-terms");
    await m.selectOption("#f-dt-mode", v.mode);
    await m.fill('.zd-overlay input[data-i="0"]', String(v.first));
    await m.click(".zd-ok");
    await m.waitForSelector(".zd-overlay", { state: "detached" });
  };
  await terms({ mode: "direct", first: 30 });
  await m.waitForFunction(() => /клиент платит ZalPOS сам/.test(document.body.innerText.replace(/\s/g, " ")));
  assert.strictEqual((await ref.get()).data().dealerMode, "direct");

  // Клиент пришёл по ссылке дилера, видит обычную оплату и платит.
  const cafe = await st.venue("cafe1", "Кафе Лето", { dealerId: "PD1", dealerName: "ИП Петров", dealerDirect: true });
  const c = await st.open(cafe, { tab: "billing" });
  await c.waitForFunction(() => /Оплата/.test(document.body.innerText));
  assert.ok(!/Подписку оплачивает дилер/i.test((await c.innerText("body")).replace(/\s/g, " ")));
  await c.context().close();
  for (const id of [701]) {
    const inv = { tenantId: "cafe1", planId: "pro", billingPeriod: "monthly", amount: 3990, status: "pending", purpose: "subscription" };
    await st.ref(`billingInvoices/${id}`).set(inv);
    await st.server.settleRobokassaInvoice(String(id), inv, { PaymentMethod: "BankCard" });
  }
  // Второй раз — по счёту из банка: владелец платформы отмечает поступление.
  m.on("request", (r) => { const h = r.headers().authorization; if (h) bearer = h; });
  await m.reload();
  await m.waitForSelector('[data-tab="partners"], [data-sec="partners"]', { state: "attached" });
  await m.evaluate(() => document.querySelector('[data-tab="partners"], [data-sec="partners"]').click());
  await m.waitForSelector(".f-dlr-terms");
  await st.ref("bankInvoices/702").set({ number: 702, tenantId: "cafe1", planId: "pro", billingPeriod: "monthly", amount: 3990, status: "pending", payer: { name: "ИП Кафе" } });
  const paidUrl = `http://127.0.0.1:${st.PORT}/markBankInvoicePaid`;
  for (let i = 0; i < 2; i++) {
    const r = await fetch(paidUrl, { method: "POST", headers: { "Content-Type": "application/json", Authorization: bearer }, body: JSON.stringify({ id: "702" }) });
    assert.strictEqual(r.status, 200);
  }

  // Дилер: начисления, новая редакция договора под этот способ, запрос выплаты.
  const w = await st.open(u, { width: 390, height: 844, hash: "#/partner" });
  await w.waitForSelector("#f-dl-reaccept");
  await w.click("#f-dl-reaccept");
  await w.waitForFunction(() => !document.getElementById("f-dl-reaccept"));
  assert.match((await w.innerText(".pt-hero-sum")).replace(/\s/g, " "), /^1 995/, "30 % и 20 % с 3 990 ₽");
  await w.click(".dl-money summary");
  await has(w, "Клиент платит ZalPOS");
  assert.strictEqual(await w.$(".dl-renew"), null, "продлевать нечем и незачем");
  await fits(w, "вознаграждение");
  await shot(w, "5-вознаграждение");
  await w.click("#f-dl-payout");
  await w.click(".zd-ok");
  await has(w, "принят — переведём");
  await w.click('[data-dtab="docs"]');
  assert.ok(await saved(w, () => w.click(".dl-com-act")) > 3000);
  await w.context().close();

  // Панель: реквизиты, назначение, акт, «Перевёл».
  await m.reload();
  await m.waitForSelector('[data-tab="partners"], [data-sec="partners"]', { state: "attached" });
  await m.evaluate(() => document.querySelector('[data-tab="partners"], [data-sec="partners"]').click());
  await m.waitForSelector(".f-dlr-compaid");
  const text = (await m.innerText("body")).replace(/\s/g, " ");
  assert.match(text, /просит с \d\d/);
  assert.match(text, /Оплата услуг по договору № ДЛ-PETR1 от \d\d\.\d\d\.\d{4}, акт № ДЛ-PETR1-В1/);
  assert.match(text, /Дилер не указал, платит ли он НДС/);
  assert.ok(await saved(m, () => m.click(".f-dlr-comact")) > 3000);
  await fits(m, "выплаты в панели");
  await shot(m, "6-панель выплата");
  // Одну оплату клиенту вернули.
  // Раскрытый список переживает обновление данных (после скачивания акта панель перечитывается).
  await m.waitForTimeout(600);
  await m.evaluate(() => document.querySelectorAll("details").forEach((x) => { x.open = true; }));
  assert.ok(await saved(m, () => m.click(".f-dlr-comact")) > 3000);
  await m.waitForTimeout(900);
  assert.ok(await m.locator(".f-dlr-comback").last().isVisible(), "список «Из чего сложилось» закрылся сам");
  await m.locator(".f-dlr-comback").last().click();
  await m.click(".zd-ok");
  await m.waitForFunction(() => /перевести 1.197/.test(document.body.innerText.replace(/\s/g, " ")));
  await m.click(".f-dlr-compaid");
  await m.click(".zd-ok");
  await m.waitForFunction(() => !document.querySelector(".f-dlr-compaid"));
  const pay = (await st.server.partnersStore().collection("dealerPayouts").get()).docs.map((x) => x.data());
  assert.deepStrictEqual(pay.map((x) => [x.amount, x.actNumber, x.items.length]), [[1197, "ДЛ-PETR1-В1", 3]]);
  // Снижение процента — через 30 дней, дилер соглашается раньше.
  await terms({ mode: "direct", first: 25 });
  await has(m, "Снижение начнёт действовать");
  const z = await st.open(u, { width: 390, height: 844, hash: "#/partner" });
  await z.waitForSelector("#f-dl-next");
  assert.strictEqual((await ref.get()).data().firstPct, 30);
  await shot(z, "7-новые условия");
  await z.click("#f-dl-next");
  await z.click(".zd-ok");
  await z.waitForFunction(() => !document.getElementById("f-dl-next"));
  assert.strictEqual((await ref.get()).data().firstPct, 25);
  await z.click('[data-dtab="docs"]');
  await has(z, "ДЛ-PETR1-В1");

  // Дилер с балансом не продлил: владелец видит, что случилось, и платит сам.
  const late = await st.venue("late1", "Бар Осень", { dealerId: "PD1", dealerName: "ИП Петров", dealerDirect: false, dealerContact: { phone: "+7 900 123-45-67" } });
  await st.ref("billingEvents/dealer_x1").set({ tenantId: "late1", planId: "pro", amount: 0, provider: "dealer", status: "succeeded", purpose: "subscription", receivedAt: st.T(Date.now() - 30 * 864e5) });
  const o = await st.open(late, { width: 390, height: 844, tab: "billing" });
  await has(o, "Подписку оплачивает дилер");
  await has(o, "оплатил дилер");
  await st.ref("subscriptions/late1").set({ status: "past_due", currentPeriodEnd: st.T(Date.now() - 864e5), pastDueSince: st.T(Date.now() - 864e5) }, { merge: true });
  await has(o, "Дилер не продлил подписку");
  await fits(o, "дилер не продлил");
  await shot(o, "8-дилер не продлил");
  await o.context().close();
  const inv = { tenantId: "late1", planId: "pro", billingPeriod: "monthly", amount: 3990, status: "pending", purpose: "subscription" };
  await st.ref("billingInvoices/703").set(inv);
  await st.server.settleRobokassaInvoice("703", inv, {});
  const after = (await st.ref("tenants/late1").get()).data();
  assert.deepStrictEqual([after.dealerId, after.dealerDirect, (await st.ref("subscriptions/late1").get()).data().status], [undefined, undefined, "active"]);
  assert.deepStrictEqual(st.errors, []);
  st.say("dealer: ok");
  await st.close();
  process.exit(0);
})().catch(async (e) => { st.say(e); await st.close(); process.exit(1); });
