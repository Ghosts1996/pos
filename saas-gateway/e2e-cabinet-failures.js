"use strict";
/**
 * Кабинет, когда сервер отвечает отказом: не оплачено (402), нет прав (403),
 * слишком часто (429), сбой (500), вместо ответа — страница хостинга, связи
 * нет. В каждом разделе — ни вечной «Загрузки», ни undefined, ни пустоты:
 * владелец видит причину. NODE_PATH=<где playwright> node e2e-cabinet-failures.js [--shots папка]
 */
process.env.STAND_PORT = process.env.STAND_PORT || "8261";
const path = require("path");
const st = require("./e2e-cabinet-stand");

const MODES = {
  402: { status: 402, body: JSON.stringify({ error: "Подписка не оплачена", code: "SUBSCRIPTION_BLOCKED", gateway: true }) },
  403: { status: 403, body: JSON.stringify({ error: "Недостаточно прав", gateway: true }) },
  429: { status: 429, body: JSON.stringify({ error: "Слишком много запросов — подождите минуту", gateway: true }) },
  500: { status: 500, body: JSON.stringify({ error: "Внутренняя ошибка сервера", gateway: true }) },
  html: { status: 502, contentType: "text/html", body: "<html><body><h1>502 Bad Gateway</h1></body></html>" },
  связь: null,
};

(async () => {
  const errors = [];
  const v = await st.venue("fail", "Кафе «Отказ»");
  await st.ref("tenants/fail/inventoryItems/i1").set({ name: "Мука", unit: "г", quantity: 5200, minQuantity: 1000, costPrice: 64, active: true });
  await st.ref("tenants/fail/employees/e1").set({ name: "Мария", role: "waiter", active: true });

  const sweep = async (mode) => {
    const page = await st.open(v, { width: 1280, height: 900 });
    await page.waitForSelector(".nav-item[data-tab]", { state: "attached" });
    const tabs = await page.evaluate(() => [...document.querySelectorAll(".nav-item[data-tab]")].map((e) => e.dataset.tab));
    // Вход и сама база работают — отказывают адреса сервера.
    await page.route((u) => Number(u.port) === st.PORT && !/^\/(db|auth)\//.test(u.pathname), (r) => {
      if (r.request().method() !== "POST") return r.continue();
      const m = MODES[mode];
      return m ? r.fulfill({ contentType: "application/json", ...m, headers: { "Access-Control-Allow-Origin": "*" } }) : r.abort();
    });
    for (const tab of tabs) {
      await page.evaluate((t) => { document.querySelector(`.nav-item[data-tab="${t}"]`).click(); }, tab);
      await page.waitForTimeout(500);
      // Инструкция — полторы сотни живых сцен: разом их никто не раскрывает.
      if (tab !== "guide") await page.evaluate(() => document.querySelectorAll("#screen details:not([open])").forEach((d) => { d.open = true; }));
      // Ждём, пока всё, что грузится, чем-нибудь закончится.
      const bad = await page.waitForFunction(() => {
        const seen = (e) => e.offsetParent !== null && e.getClientRects().length > 0;
        const wait = [...document.querySelectorAll("#screen *")].filter((e) => !e.children.length && seen(e)
          && /^(Загруз(ка|жаем)|Считаем|Секунду|Проверяем|Подождите)\S*[^.!?]*(…|\.\.\.)$/.test(e.textContent.trim()));
        const spin = [...document.querySelectorAll("#screen .spinner, #screen [aria-busy=true]")].filter(seen);
        return wait.length + spin.length === 0 ? "ok" : null;
      }, null, { timeout: 6000 }).then(() => "", () => page.evaluate(() => [...document.querySelectorAll("#screen *")]
        .filter((e) => !e.children.length && e.offsetParent && /(…|\.\.\.)$/.test(e.textContent.trim()) && /Загруз|Считаем|Секунду|Проверяем|Подождите/.test(e.textContent))
        .map((e) => `${(e.closest("[id]") || {}).id}: ${e.textContent.trim().slice(0, 60)}`).slice(0, 4).join(" | ") || "крутилка"));
      if (bad) errors.push(`${mode} · ${tab}: не закончилось — ${bad}`);
      const text = await page.evaluate(() => document.querySelector("#screen").innerText);
      for (const w of ["undefined", "[object Object]", "NaN", "<html", "Bad Gateway", "Unexpected token", "is not a function", "Cannot read"]) if (text.includes(w)) errors.push(`${mode} · ${tab}: на экране «${w}»`);
      if (text.trim().length < 60) errors.push(`${mode} · ${tab}: пустой экран`);
      if (st.shots && mode === "500") await page.screenshot({ path: path.join(st.shots, `fail-${tab}.png`), fullPage: true });
    }
    await page.context().close();
  };
  const all = Object.keys(MODES);
  await Promise.all([0, 1, 2].map(async (k) => { for (let i = k; i < all.length; i += 3) await sweep(all[i]); }));
  await st.close();
  // Отказы здесь нарочно: браузер пишет о каждом в консоль.
  const real = st.errors.filter((e) => !/Failed to load resource|net::ERR_FAILED|\b(402|403|429|50[02])\b/.test(e));
  const bad = [...errors, ...real];
  st.say(bad.length ? `e2e-cabinet-failures: ПРОВАЛ (${bad.length})\n${bad.join("\n")}` : `e2e-cabinet-failures: ${all.length} видов отказа, все разделы — причина видна`);
  process.exit(bad.length ? 1 : 0);
})().catch((e) => { st.say(e.stack || e, st.serverLog.slice(-5)); process.exit(1); });
