"use strict";
/**
 * «Яндекс Еда и Купер» в кабинете и переходы из статей на главную. Не входит в npm test:
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-aggregators-cabinet.js [--shots папка]
 */
const assert = require("assert/strict");
const path = require("path");
const { chromium } = require("playwright");
const st = require("./e2e-cabinet-stand");
const side = (p) => p.evaluate(() => document.documentElement.scrollWidth - innerWidth);

async function cabinet() {
  const who = await st.venue("aggr", "Пицца");
  await st.ref("tenants/aggr/meta/venueProfile").set({ deliveryEnabled: true });
  for (const [w, h] of [[1280, 900], [375, 780]]) {
    const page = await st.open(who, { width: w, height: h, tab: "settings" });
    await page.waitForSelector("#f-agg-box .agg-item");
    const create = page.locator('.f-agg[data-kind="yandex"][data-action="create"]');
    if (await create.count()) await create.click();
    await page.waitForSelector("#f-agg-pct-yandex");
    await page.fill("#f-agg-pct-yandex", w > 700 ? "15" : "12.5");
    await page.click('.f-agg-pct[data-kind="yandex"]');
    await page.waitForFunction((v) => document.getElementById("f-agg-pct-yandex")?.value === v && !document.querySelector(".f-agg-pct").disabled, w > 700 ? "15" : "12.5");
    assert.ok(await side(page) <= 0, `прокрутка вбок на ${w}`);
    if (st.shots) await page.locator("#f-agg-box").screenshot({ path: path.join(st.shots, `agg_${w}.png`) });
  }
  assert.equal((await st.ref("tenants/aggr/settings/aggregatorLinks").get()).data().yandex.markupPct, 12.5);
}

async function landing() {
  const b = await chromium.launch();
  try {
    await Promise.all([["calc", "landing-calc"], ["demo", "landing-showcase"], ["plans", "landing-pricing"]].map(async ([to, id]) => {
      const page = await (await b.newContext({ viewport: { width: 390, height: 844 }, bypassCSP: true })).newPage();
      await page.goto(`http://127.0.0.1:${st.WEB}/?to=${to}`);
      await page.waitForSelector(`#${id}`);
      await page.waitForTimeout(3500);
      const top = await page.evaluate((x) => document.getElementById(x).getBoundingClientRect().top, id);
      assert.ok(Math.abs(top) < 160, `?to=${to}: блок в ${Math.round(top)} px от верха экрана`);
      assert.ok(!page.url().includes("to="), page.url());
      if (to === "plans" && st.shots) await page.screenshot({ path: path.join(st.shots, "land_plans.png") });
      if (to === "plans") assert.match(await page.innerText(".landing-footer"), /zalpos@mail\.ru[\s\S]*Контакты\sи\sдокументы/);
    }));
  } finally { await b.close(); }
}

Promise.all([cabinet(), landing()]).then(async () => {
  assert.deepEqual(st.errors, []);
  await st.close();
  st.say("e2e-aggregators-cabinet: ок");
  process.exit(0);
}, (e) => { st.say(e.stack || e, st.errors, st.serverLog.slice(-5)); process.exit(1); });
