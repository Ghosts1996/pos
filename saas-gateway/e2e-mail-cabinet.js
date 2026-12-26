"use strict";
/**
 * «Настройки» → «Почта для чеков»: настоящий кабинет и сервер, подставной
 * почтовый сервер на 587. Зарубежная почта и неверный пароль — понятный отказ,
 * подключение, обновление страницы, отключение; телефон без прокрутки вбок.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-mail-cabinet.js [--shots папка]
 */
const assert = require("assert");
const net = require("net");
const path = require("path");
process.env.VENUE_MAIL_ALLOW_PRIVATE = "1";
// Имя подставного сервера: настоящего DNS у стенда нет.
const names = require("dns").promises, lookup = names.lookup;
names.lookup = (h, o) => (h === "smtp.stand.ru" ? Promise.resolve([{ address: "127.0.0.1", family: 4 }]) : lookup(h, o));
const st = require("./e2e-cabinet-stand");

let accept = false, got = 0;
net.createServer((s) => {
  let data = false, buf = "";
  s.on("error", () => {});
  s.write("220 test\r\n");
  s.on("data", (c) => {
    buf += c;
    for (let i; (i = buf.indexOf("\r\n")) >= 0;) {
      const l = buf.slice(0, i); buf = buf.slice(i + 2);
      if (data) { if (l === ".") { data = false; got++; s.write("250 ok\r\n"); } continue; }
      if (/^EHLO/i.test(l)) s.write("250-test\r\n250 AUTH PLAIN\r\n");
      else if (/^AUTH/i.test(l)) s.write(accept ? "235 ok\r\n" : "535 5.7.8 bad password\r\n");
      else if (/^DATA/i.test(l)) { data = true; s.write("354 go\r\n"); }
      else if (/^QUIT/i.test(l)) s.end("221 bye\r\n");
      else s.write("250 ok\r\n");
    }
  });
}).listen(587, "127.0.0.1");

(async () => {
  const v = await st.venue("M1", "Кафе «Лето»");
  for (const width of [1280, 375]) {
    accept = false;
    const p = await st.open(v, { width, height: 860, tab: "settings" });
    const box = p.locator("#f-mail-box");
    const says = (text) => p.locator("#f-vm-err", { hasText: text }).waitFor();
    const shot = (n) => st.shots && box.screenshot({ path: path.join(st.shots, `mail_${n}_${width}.png`) });
    await p.waitForSelector("#f-vm-email");
    assert.ok((await box.innerText()).includes("152-ФЗ"));
    await shot("empty");
    await p.click("#f-vm-save");
    await says("Впишите почту");
    await p.fill("#f-vm-email", "kafe@gmail.com");
    await p.fill("#f-vm-pass", "x1");
    await p.click("#f-vm-save");
    await says("Отметьте");
    await p.check("#f-vm-ok");
    await p.click("#f-vm-save");
    await says("российская почта");
    await shot("foreign");
    await p.fill("#f-vm-email", "chek@kafe.invalid");
    await p.click("#f-vm-save");
    await says("Не узнали");
    assert.ok(await p.evaluate(() => document.getElementById("f-vm-more").open), "выбор службы раскрылся");
    await p.selectOption("#f-vm-prov", "other");
    await p.fill("#f-vm-host", "smtp.stand.ru");
    await p.selectOption("#f-vm-port", "587");
    await p.click("#f-vm-save");
    await says("не приняла пароль");
    assert.equal(await p.inputValue("#f-vm-email"), "chek@kafe.invalid", "после отказа введённое на месте");
    accept = true;
    const was = got;
    await p.click("#f-vm-save");
    await p.waitForSelector("#f-vm-off");
    assert.equal(got, was + 1, "проверочное письмо");
    await shot("on");
    assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `прокрутка вбок на ${width}`);
    await p.reload();
    await p.waitForSelector("#f-vm-off");
    const ready = async () => (await st.ref("tenants/M1/meta/venueProfile").get()).data().receiptMailReady;
    assert.equal(await ready(), true);
    await p.click("#f-vm-off");
    await p.getByRole("button", { name: "Отключить", exact: true }).last().click();
    await p.waitForSelector("#f-vm-email");
    assert.equal(await ready(), false);
  }
  assert.deepStrictEqual(st.errors, []);
  st.say("mail-cabinet: ok");
  await st.close();
  process.exit(0);
})().catch(async (e) => { st.say(e); await st.close(); process.exit(1); });
