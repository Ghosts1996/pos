"use strict";
/**
 * Кабинет и сайт на телефонах, планшетах и компьютерах (iPhone с чёлкой,
 * боком, Android, складной): вбок не вылезает, системные полоски ничего не
 * закрывают. NODE_PATH=<где playwright> node e2e-cabinet-devices.js [--shots папка]
 */
process.env.STAND_PORT = process.env.STAND_PORT || "8211";
const st = require("./e2e-cabinet-stand");
const { checkDevices } = require("./e2e-devices");
const { chromium } = require("playwright");

(async () => {
  const errors = [];
  const v = await st.venue("dev", "Кафе «Веранда» на набережной");
  await st.ref("tenants/dev/inventoryItems/i1").set({ name: "Сыр моцарелла для пиццы, брус 2,5 кг", unit: "г", quantity: 5200, minQuantity: 1000, costPrice: 640, category: "Сыры", active: true });
  await st.ref("tenants/dev/employees/e1").set({ name: "Мария Иванова", role: "waiter", active: true });
  const page = await st.open(v, { width: 390, height: 844 });
  await page.waitForSelector(".nav-drawer, .sidebar, .tabbar");
  const have = await page.evaluate(() => [...document.querySelectorAll(".nav-item[data-tab]")].map((e) => e.dataset.tab));
  const cut = Math.ceil(have.length / 3);
  const go = (p) => (t) => p.evaluate((x) => { document.querySelector(`.nav-item[data-tab="${x}"]`).click(); }, t);
  const part = async (n) => {
    const p = n ? await st.open(v, { width: 390, height: 844 }) : page;
    await p.waitForSelector(".nav-item[data-tab]", { state: "attached" });
    await checkDevices(p, { name: "кабинет", errors, shots: st.shots, hashes: have.slice(n * cut, (n + 1) * cut), go: go(p) });
  };
  const site = async () => {
    const b = await chromium.launch();
    const p = await (await b.newContext({ viewport: { width: 390, height: 844 }, bypassCSP: true })).newPage();
    await p.goto(`http://127.0.0.1:${st.WEB}/`);
    await p.waitForSelector("#landing-calc");
    await checkDevices(p, { name: "сайт", errors, shots: st.shots, hashes: ["#/", "#/login", "#/register", "#/privacy"], wait: 700 });
    await b.close();
  };
  await Promise.all([part(0), part(1), part(2), site()]);
  await st.close();
  const all = [...errors, ...st.errors];
  st.say(all.length ? `e2e-cabinet-devices: ПРОВАЛ (${all.length})\n${all.join("\n")}` : `e2e-cabinet-devices: ${have.length} разделов и сайт — без замечаний`);
  process.exit(all.length ? 1 : 0);
})().catch((e) => { st.say(e.stack || e, st.serverLog.slice(-5)); process.exit(1); });
