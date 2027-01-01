"use strict";
// Страница счёта по QR в браузере: весь путь гостя — открыл, выбрал свою
// часть, ушёл в банк, вернулся, второй гость доплатил. Банк подставной.
// node e2e-bill-pay.js [--shots <папка>]
const http = require("node:http");
const assert = require("node:assert/strict");
const path = require("node:path");
const { chromium } = require("playwright");
const { stand } = require("./test.bill-pay");

const at = process.argv.indexOf("--shots");
const shots = at > 0 ? process.argv[at + 1] : "";

(async () => {
  const x = stand();
  x.store.set("tenants/t1/sessions/s1", { status: "active", tableName: "Стол 4 <b>x</b>", employeeId: "e1", discountPercent: 10, orderItems: [
    { menuItemId: "m1", name: "Паста с белыми грибами и очень длинным названием <img src=x onerror=alert(1)>", price: 790, qty: 1, modifiers: [{ name: "без лука" }] },
    { menuItemId: "m2", name: "Чай облепиховый", price: 350, qty: 2 }, { menuItemId: "m3", name: "Чизкейк", price: 420.5, qty: 1 },
    { menuItemId: "zalpos_service", name: "Обслуживание 10 %", price: 172, qty: 1 }] });
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, "http://x");
    let body = "";
    req.on("data", (d) => { body += d; }).on("end", async () => {
      req.body = body ? JSON.parse(body) : {};
      const send = (st, b) => { res.writeHead(st, { "Content-Type": "application/json" }); res.end(JSON.stringify(b)); };
      const fake = { set status(v) { this.st = v; }, set body(v) { send(this.st, v); }, writeHead: (...a) => res.writeHead(...a), end: (...a) => res.end(...a) };
      try { await x.page.serve(req, fake, url.pathname.replace(/^\/saas\/pay\//, "")); } catch (e) { send(e.status || 500, { error: e.message }); }
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${server.address().port}/saas/pay/`;
  const key = (await x.link()).url.split("#")[1];
  const browser = await chromium.launch();
  const errors = [];
  const guest = async (w, h, scheme = "light") => {
    const ctx = await browser.newContext({ viewport: { width: w, height: h }, colorScheme: scheme, deviceScaleFactor: 2 });
    const p = await ctx.newPage();
    p.on("console", (m) => { if (m.type() === "error") errors.push(m.text()); });
    p.on("pageerror", (e) => errors.push(e.message));
    p.on("dialog", (d) => { errors.push(`окно: ${d.message()}`); d.dismiss(); });
    // «Банк»: страница оплаты возвращает гостя туда, откуда он пришёл.
    await p.route("https://pay.example/**", (r) => r.fulfill({ contentType: "text/html", body: `<a id="paid" href="${base}#${key}">ok</a>` }));
    await p.goto(`${base}#${key}`);
    await p.waitForSelector("h1");
    return p;
  };
  const fits = async (p, name) => {
    const over = await p.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    assert.ok(over < 1, `${name}: прокрутка вбок ${over}`);
    const small = await p.evaluate(() => [...document.querySelectorAll("button,a.pay,input")].filter((e) => e.getBoundingClientRect().height < 44).map((e) => e.textContent));
    assert.deepEqual(small, [], `${name}: мелкие кнопки`);
    if (shots) await p.screenshot({ path: path.join(shots, `bill_${name}.png`), fullPage: true });
  };
  const says = (p, text) => p.getByText(text).first().waitFor({ timeout: 12000 });
  const rub = (t) => Number(t.replace(/[^\d,]/g, "").replace(",", "."));

  const a = await guest(375, 760);
  await fits(a, "all");
  assert.equal(rub(await a.textContent(".row.total .num")), 1891.45);
  assert.match(await a.textContent("#pay"), /Оплатить 1\s891,45/);
  await a.click('[data-mode="even"]');
  await a.click('[data-people="1"]');
  assert.match(await a.textContent(".step b"), /3 гостя/);
  assert.match(await a.textContent("#pay"), /630,49/);
  await a.click('[data-mode="mine"]');
  assert.ok(await a.isDisabled("#pay"));
  await a.click('[data-pick="1"]');
  await a.click('[data-tip="10"]');
  // 700 − 10 % = 630 и доля обслуживания 172 × 630 / 1719,45 = 63,02; чаевые 10 % = 69.
  assert.match(await a.textContent("#pay"), /762,02/);
  await fits(a, "mine");
  const b = await guest(320, 640, "dark");
  await a.click("#pay");
  await a.waitForURL(/pay\.example/);
  assert.equal(x.bank.sums.get("o1"), 76202);
  await says(b, "Сейчас платят с другого телефона");
  assert.match(await b.textContent("#pay"), /1\s198,43/);
  await fits(b, "second_dark");
  // Передумал и вернулся без оплаты — можно продолжить или отменить.
  await a.click("#paid");
  await a.waitForSelector("#go");
  await fits(a, "mine_open");
  x.bank.state.set("o1", "paid");
  await a.waitForSelector(".note", { timeout: 12000 });
  assert.match(await a.textContent(".note"), /Оплата 762,02\s₽ прошла/);
  await fits(a, "thanks");
  await b.click('[data-mode="own"]');
  await b.fill("#custom", "500,50");
  assert.match(await b.textContent("#pay"), /500,5/);
  assert.equal(await b.evaluate(() => document.activeElement.id), "custom", "поле не теряет клавиатуру");
  await b.click('[data-mode="all"]');
  await b.click("#pay");
  await b.waitForURL(/pay\.example/);
  x.bank.state.set("o2", "paid");
  await b.click("#paid");
  await says(b, "Счёт оплачен полностью");
  await fits(b, "full");
  assert.equal(x.ses().guestPaidTotal, 1960.45);
  x.store.set("tenants/t1/sessions/s1", { ...x.ses(), status: "closed" });
  await says(a, "Счёт закрыт");
  await fits(a, "closed");
  const c = await guest(768, 1024);
  await c.goto("about:blank");
  await c.goto(`${base}#${"Z".repeat(24)}`);
  await says(c, "Счёт не открылся");
  await fits(c, "wrong");
  assert.deepEqual(errors.filter((e) => !/404/.test(e)), []);
  await browser.close();
  server.close();
  console.log("e2e-bill-pay: счёт по QR, свои блюда, чаевые, банк, второй гость, закрытие — без ошибок");
})().catch((e) => { console.error(e); process.exit(1); });
