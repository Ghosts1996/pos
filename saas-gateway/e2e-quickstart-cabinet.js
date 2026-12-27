"use strict";
/**
 * Новое заведение: «Устройства» → «Начать прямо сейчас» — касса с сайта и два
 * кода, без ожидания сборки. Нажали «Скачать» — свои приложения собираются
 * заодно; подключили кассу — карточка уходит.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-quickstart-cabinet.js
 */
const assert = require("assert");
const st = require("./e2e-cabinet-stand");

(async () => {
  const v = await st.venue("Q1", "Кафе «Лето»", { slug: "kafe-leto" });
  await st.ref("tenants/Q1/settings/deviceInvite").set({ code: "ABCD-2345" });
  for (const width of [1280, 375]) {
    const p = await st.open(v, { width, height: 800, tab: "devices" });
    await p.waitForSelector(".quick-start");
    await p.waitForFunction(() => document.querySelector(".quick-start").innerText.includes("ABCD-2345"));
    const text = await p.innerText(".quick-start");
    assert.ok(text.includes("kafe-leto") && text.includes("Добавьте себя"), "коды и шаг про PIN, пока сотрудников нет");
    assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `прокрутка вбок на ${width}`);
    if (width > 700) {
      const build = p.waitForRequest(/createBuildJob/);
      await p.click('[data-kassa="android"]');
      await build;
    }
  }
  const p = await st.open(v, { tab: "devices" });
  await p.waitForSelector(".quick-start");
  await st.ref("tenants/Q1/employees/e1").set({ name: "Я", role: "admin", active: true });
  await p.waitForFunction(() => !document.querySelector(".quick-start").innerText.includes("Добавьте себя"));
  await st.ref("tenants/Q1/devices/d1").set({ status: "active", deviceName: "Планшет", platform: "android", createdAt: st.T(Date.now()) });
  await p.waitForFunction(() => !document.querySelector(".quick-start"));
  // Ссылка на кассу для айфона — своя у каждого заведения.
  for (const width of [1280, 375]) {
    const d = await st.open(v, { width, height: 800, tab: "devices" });
    await d.click("#f-kassa-ios");
    await d.waitForSelector("#kios-qr svg");
    assert.ok((await d.inputValue(".zd-card .af-link input")).endsWith("/kassa/?v=kafe-leto"));
    assert.ok(await d.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `прокрутка вбок на ${width}`);
    if (process.env.SHOTS) await d.screenshot({ path: `${process.env.SHOTS}/kios-${width}.png` });
    await d.click(".zd-ok");
    if (process.env.SHOTS) { await d.locator("#f-kassa-ios").scrollIntoViewIfNeeded(); await d.screenshot({ path: `${process.env.SHOTS}/kios-row-${width}.png` }); }
  }
  assert.deepStrictEqual(st.errors, []);
  st.say("quickstart: ok");
  await st.close();
  process.exit(0);
})().catch(async (e) => { st.say(e); await st.close(); process.exit(1); });
