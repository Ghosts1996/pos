"use strict";
/**
 * «Журналы для проверки» в браузере: вкладки, телефон без прокрутки вбок,
 * печать (PDF — только бланк, без кабинета), Excel. Не входит в npm test:
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-journals-cabinet.js [--shots папка]
 */
const assert = require("assert/strict");
const fs = require("fs");
const http = require("http");
const path = require("path");
const { chromium } = require("playwright");
const web = path.join(__dirname, "..", "saas", "console");
const shots = process.argv.includes("--shots") ? process.argv[process.argv.indexOf("--shots") + 1] : "";

const pageJs = `import { bindJournals } from '/journals.js';
import { buildXlsx } from '/accounting-export.js';
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const names = { a: 'Анна Иванова', b: 'Борис Кузнецов', x: '<img src=x onerror=window.hacked=1>' };
const days = (m) => Object.fromEntries(Array.from({ length: 22 }, (_, i) => {
  const day = m + '-' + String(i + 1).padStart(2, '0'); const at = Date.parse(day + 'T07:10:00Z');
  return [day, { day, health: { a: { ok: true, at, by: 'a' }, b: { ok: i !== 4, at, by: 'a' }, ...(i === 1 ? { x: { ok: true, at, by: 'a' } } : {}) },
    temps: { c1: { t: 4 + (i % 3) / 2, at }, c2: { t: -19, at }, s1: { t: 20, h: 55, at } }, fryer: { f1: { s: i % 5 ? 'ok' : 'changed', at, by: 'b' } },
    open: { o1: { at, by: 'a' } }, dishes: { d: { name: 'Солянка мясная', made: at, at, ok: true, note: 'вкус в норме', by: 'b' } } }];
}));
window.saved = [];
bindJournals(document.getElementById('box'), { esc, buildXlsx, venue: 'Кафе «Тест»', tz: 'Europe/Moscow', nameOf: (id) => names[id] || '', postOf: () => 'Официант',
  saveBlob: async (b, n) => window.saved.push([n, new Uint8Array(await b.arrayBuffer()).length]),
  load: async (m) => ({ days: window.empty ? {} : days(m), setup: { units: [{ id: 'c1', name: 'Холодильник кухни', kind: 'cold' }, { id: 'c2', name: 'Морозильник', kind: 'cold' }, { id: 's1', name: 'Сухой склад', kind: 'store' }, { id: 'f1', name: 'Фритюрница', kind: 'fryer' }], open: [{ id: 'o1', text: 'Проверить сроки' }], close: [] }, receipts: [] }) });`;

(async () => {
  const css = fs.readFileSync(path.join(web, "console.css"), "utf8");
  const srv = http.createServer((q, r) => {
    const u = q.url.split("?")[0];
    const js = (b) => { r.writeHead(200, { "Content-Type": "text/javascript; charset=utf-8" }); r.end(b); };
    if (u === "/") { r.writeHead(200, { "Content-Type": "text/html; charset=utf-8" }); return r.end(`<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><style>${css}</style><body><div id="app"><main style="padding:16px;max-width:1000px;margin:0 auto"><h2>Журналы для проверки</h2><div class="card" id="box"></div></main></div><script type="module" src="/page.js"></script></body></html>`); }
    if (u === "/page.js") return js(pageJs);
    if (/^\/[\w-]+\.js$/.test(u) && fs.existsSync(path.join(web, u))) return js(fs.readFileSync(path.join(web, u)));
    r.writeHead(404); r.end();
  });
  await new Promise((ok) => srv.listen(0, "127.0.0.1", ok));
  const browser = await chromium.launch();
  const errors = [];
  try {
    for (const [w, h, dark] of [[1280, 900, false], [375, 780, true]]) {
      const ctx = await browser.newContext({ viewport: { width: w, height: h }, colorScheme: dark ? "dark" : "light", hasTouch: w < 700 });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(String(e)));
      await page.addInitScript(() => { window.print = () => { window.printed = document.querySelector(".jr-print").innerText; }; });
      await page.goto(`http://127.0.0.1:${srv.address().port}/`);
      if (dark) await page.evaluate(() => { document.documentElement.dataset.theme = "dark"; });
      await page.waitForSelector(".jr-table");
      const side = () => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
      for (const id of ["health", "cold", "store", "fryer", "dishes", "incoming", "checks"]) {
        await page.click(`[data-jr=${id}]`);
        assert.ok(await side() <= 0, `${id}: прокрутка вбок на ${w}`);
        if (shots && ["health", "cold"].includes(id)) await page.screenshot({ path: path.join(shots, `jr_${id}_${w}.png`) });
      }
      await page.click("#f-jr-xlsx");
      await page.waitForFunction(() => window.saved.length === 1);
      assert.ok((await page.evaluate(() => window.saved[0][1])) > 4000);
      await page.click("[data-jr=health]");
      await page.click("#f-jr-print");
      assert.match(await page.evaluate(() => window.printed), /Гигиенический журнал[\s\S]*Кафе «Тест»[\s\S]*Анна Иванова[\s\S]*отстранён/);
      if (w > 700) {
        const pdf = await page.pdf({ preferCSSPageSize: true });
        if (shots) fs.writeFileSync(path.join(shots, "jr_health.pdf"), pdf);
        assert.ok(pdf.length > 5000);
        await page.evaluate(() => window.dispatchEvent(new Event("afterprint")));
        await page.click("[data-jr=cold]");
        await page.click("#f-jr-print");
        if (shots) fs.writeFileSync(path.join(shots, "jr_cold.pdf"), await page.pdf({ preferCSSPageSize: true }));
      }
      await page.evaluate(() => window.dispatchEvent(new Event("afterprint")));
      assert.equal(await page.evaluate(() => document.querySelectorAll(".jr-print").length + (window.hacked ? 1 : 0)), 0, "лист убран, чужой код не выполнился");
      await page.click("#f-jr-prev");
      await page.waitForFunction(() => !document.querySelector("#f-jr-next").disabled);
      await ctx.close();
    }
    assert.deepEqual(errors, []);
    console.log("e2e-journals-cabinet: ok");
  } finally {
    await browser.close();
    srv.close();
  }
})().catch((e) => { console.error(e); process.exit(1); });
