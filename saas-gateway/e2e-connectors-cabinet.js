"use strict";
/**
 * «Настройки» → «Коннекторы» в настоящем кабинете: найти систему, ошибка без
 * адреса, подключить, секрет показан один раз, «Проверить»; система лежит —
 * видно, сколько событий ждёт; ответила — всё ушло. Компьютер и телефон.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-connectors-cabinet.js [--shots папка]
 */
const assert = require("assert");
const http = require("http");
const path = require("path");
process.env.CONNECTORS_ALLOW_HTTP = "1";
process.env.CONNECTORS_ALLOW_PRIVATE = "1";
process.env.CONNECTORS_RETRY_MS = "300,300,300";
const st = require("./e2e-cabinet-stand");

let code = 200;
const got = [];
const srv = http.createServer((q, r) => {
  let b = "";
  q.on("data", (c) => (b += c));
  q.on("end", () => { got.push(JSON.parse(b)); r.writeHead(code); r.end(); });
});

(async () => {
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  for (const width of [1280, 375]) {
    code = 200;
    const t = `K${width}`;
    const v = await st.venue(t, "Кафе «Лето»");
    const p = await st.open(v, { width, height: 900, tab: "settings" });
    const box = p.locator("#f-conn-box");
    const shot = (n) => (st.shots ? box.screenshot({ path: path.join(st.shots, `conn-${width}-${n}.png`) }) : null);
    await p.locator("#f-conn-q").fill("amo");
    await p.locator(".f-conn-pick", { hasText: "amoCRM" }).click();
    await p.locator("#f-conn-save").click();
    await p.locator("#f-conn-msg", { hasText: "Адрес не похож на ссылку" }).waitFor();
    await p.locator("#f-conn-url").fill(`http://127.0.0.1:${srv.address().port}/amo`);
    await p.locator("#f-conn-cred").fill("TOKEN-5555");
    await shot("form");
    await p.locator("#f-conn-save").click();
    await box.getByText("показываем один раз").waitFor();
    await p.locator("#f-conn-fresh-hide").click();
    await p.locator(".f-conn-test").click();
    await box.getByText("Связь есть").waitFor();
    assert.ok(!(await box.textContent()).includes("TOKEN-5555"), "ключ на экран не возвращается");
    // Система лежит: чеки закрываются, события ждут.
    code = 503;
    for (let i = 0; i < 3; i++) {
      await st.ref(`tenants/${t}/sessions/s${i}`).set({ status: "closed", closedAt: st.T(Date.now()), orderItems: [], paymentCash: 100 });
    }
    await p.waitForTimeout(900);
    await p.reload();
    await box.getByText("не принимает, 3 события ждут").waitFor({ timeout: 20000 });
    await shot("wait");
    assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth + 1), "нет прокрутки вбок");
    code = 200;
    await p.waitForTimeout(900);
    await p.reload();
    await box.getByText("Работает").first().waitFor({ timeout: 20000 });
    const ids = got.filter((e) => e.venueId === t && e.type === "order.closed").map((e) => e.data.id);
    assert.deepEqual([...new Set(ids)], ["s0", "s1", "s2"]);
  }
  assert.deepEqual(st.errors, [], "ошибок в консоли нет");
  st.say("коннекторы в кабинете: всё верно");
  process.exit(0);
})().catch((e) => { st.say(e, st.serverLog.slice(-4)); process.exit(1); });
