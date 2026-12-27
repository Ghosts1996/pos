"use strict";
/**
 * Кабинет: подписка закончилась → «Продлить на 24 часа» → «Требует внимания»,
 * пока сутки идут → сутки вышли, второй раз кнопки нет.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-extra-day-cabinet.js [--shots папка]
 */
const assert = require("assert");
const st = require("./e2e-cabinet-stand");
const shots = process.argv.includes("--shots") ? process.argv[process.argv.indexOf("--shots") + 1] : "";

(async () => {
  const v = await st.venue("X1", "Кафе «Берег»", { slug: "bereg" });
  const H = 3600000, sub = st.ref("subscriptions/X1"), t = st.ref("tenants/X1");
  const close = async (extra = {}) => {
    await sub.set({ tenantId: "X1", planId: "start", status: "past_due", currentPeriodEnd: st.T(Date.now() - H), pastDueSince: st.T(Date.now() - H), startedAt: st.T(Date.now() - 900 * H), ...extra });
    await t.update({ status: "past_due" });
  };
  await close();
  for (const width of [1280, 375]) {
    const p = await st.open(v, { width, height: 860, tab: "overview" });
    await p.waitForSelector(".f-extra-day");
    assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), `прокрутка вбок на ${width}`);
    if (shots) await p.screenshot({ path: `${shots}/cab-${width}-1.png` });
    await p.click(".f-extra-day");
    await p.waitForFunction(() => !document.querySelector(".f-extra-day") && document.body.innerText.replace(/\s/g, " ").includes("Касса продлена на сутки"));
    if (shots) await p.screenshot({ path: `${shots}/cab-${width}-2.png` });
    const s = (await sub.get()).data();
    assert.ok(s.status === "active" && Math.abs(s.extraDayUntil.toMillis() - Date.now() - 24 * H) < 60000);
    await close({ extraDayAt: s.extraDayAt, extraDayUntil: st.T(Date.now() - 1000) });
    await p.waitForFunction(() => document.body.innerText.replace(/\s/g, " ").includes("Подписка не продлена") && !document.body.innerText.replace(/\s/g, " ").includes("Касса продлена"));
    assert.ok(!(await p.$(".f-extra-day")), "второй раз до оплаты кнопки нет");
    await close();
  }
  assert.deepStrictEqual(st.errors, []);
  st.say("extra-day: ok");
  await st.close();
  process.exit(0);
})().catch(async (e) => { st.say(e); await st.close(); process.exit(1); });
