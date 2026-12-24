"use strict";
/**
 * Проверка карточек «Налоги и календарь» и «Банковская выписка» в браузере
 * (Playwright): код из console.js и стили кабинета, ответы — настоящие модули
 * шлюза (taxes.js, bank.js, finance.js) на своей базе (local-db).
 * Не входит в npm test (нужен браузер):
 *   NODE_PATH=<firebase-admin>:<playwright> node e2e-taxes-cabinet.js [--shots папка]
 */
const http = require("http");
const fs = require("fs");
const path = require("path");
const assert = require("assert/strict");
const { chromium } = require("playwright");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const F = require("./finance");
const T = require("./taxes");
const B = require("./bank");

const shotsDir = (() => { const i = process.argv.indexOf("--shots"); return i > 0 ? process.argv[i + 1] : ""; })();
const shot = async (page, name) => { if (shotsDir) await page.screenshot({ path: path.join(shotsDir, `${name}.png`), fullPage: true }); };

async function main() {
  const db = createLocalDb({ admin });
  const common = {
    db: () => db, admin, HttpError,
    verifyAuth: async () => ({ uid: "owner" }), parseJsonBody: (req) => Promise.resolve(req.body || {}),
    sendJson: (res, status, body) => { res.status = status; res.body = body; },
    requireTenantRole: async () => {},
  };
  const finance = F.createFinance(common);
  const taxes = T.createTaxes({ ...common, finance });
  const bank = B.createBank({ ...common, onChange: (tid) => taxes.invalidate(tid) });
  const handlers = { taxes: taxes.handle, bankStatement: bank.handle };
  const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  const now = new Date();
  const ym = `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, "0")}`;
  await db.doc("tenants/P1").set({ name: "Лето", status: "active", timezone: "Europe/Moscow" });
  await db.doc("tenants/P1/employees/e1").set({ name: "Анна", active: true });
  await db.doc("tenants/P1/employees/e2").set({ name: "Борис <b>", active: true });
  for (let d = 1; d <= 5; d++) {
    await db.doc(`tenants/P1/sessions/s${d}`).set({ status: "closed", closedAt: ts(Date.UTC(now.getFullYear(), now.getMonth(), d, 9)), orderItems: [{ name: "Ужин", price: 50000, qty: 1 }], paymentCard: 50000 });
  }
  const ACC = "40702810900000012345";
  const statement = ["1CClientBankExchange", "Кодировка=Windows", `РасчСчет=${ACC}`,
    "СекцияДокумент=Платежное поручение", "Номер=7", `Дата=02.${ym.slice(5)}.${ym.slice(0, 4)}`, "Сумма=60000.00", `ПлательщикСчет=${ACC}`, `ДатаСписано=02.${ym.slice(5)}.${ym.slice(0, 4)}`,
    "Получатель1=ООО Аренда", "ПолучательИНН=7701234567", "ПолучательСчет=40702810000000000001", "НазначениеПлатежа=Оплата аренды помещения", "КонецДокумента",
    "СекцияДокумент=Платежное поручение", "Номер=8", `Дата=03.${ym.slice(5)}.${ym.slice(0, 4)}`, "Сумма=12000.00", "ПлательщикСчет=40702810000000000009", `ПолучательСчет=${ACC}`, `ДатаПоступило=03.${ym.slice(5)}.${ym.slice(0, 4)}`,
    "Плательщик1=ООО Гости", "ПлательщикИНН=7709999999", "НазначениеПлатежа=Оплата банкета по счету 12", "КонецДокумента", "КонецФайла"].join("\r\n");
  const bankFile = path.join(require("os").tmpdir(), `zal-bank-${process.pid}.txt`);
  // Банки отдают выписку в windows-1251 — проверяем и это: кодируем вручную.
  const cp1251 = (str) => Buffer.from([...str].map((ch) => { const c = ch.charCodeAt(0); if (c < 128) return c; if (c >= 0x410 && c <= 0x44f) return c - 0x350; if (c === 0x401) return 0xa8; if (c === 0x451) return 0xb8; if (c === 0x2116) return 0xb9; return 63; }));
  fs.writeFileSync(bankFile, cp1251(statement));

  const consoleJs = fs.readFileSync(path.join(__dirname, "..", "saas", "console", "console.js"), "utf8");
  const pick = (a, b) => { const i = consoleJs.indexOf(a); const j = consoleJs.indexOf(b, i); assert.ok(i > 0 && j > i, a); return consoleJs.slice(i, j); };
  const section = pick("// ---------- «Налоги и календарь»", "function financeBoxHtml(tenantId) {");
  const helpers = pick("function accMonthOptions() {", "/** Начало месяца") + pick("function finMonthNow() {", "\n}\n") + "\n}\n";
  const css = fs.readFileSync(path.join(__dirname, "..", "saas", "console", "console.css"), "utf8");
  const page0 = `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<style>${css}</style></head><body><div class="dash"><main id="body" style="padding:16px;max-width:980px;margin:0 auto"></main></div>
<script type="module">
import { buildXlsx } from '/accounting-export.js';
window.buildXlsx = buildXlsx;
</script>
<script src="/page.js"></script></body></html>`;

  const pageJs = `${pick("const rubExact = ", "\nfunction planTagline")}
const $ = (id) => document.getElementById(id);
function esc(s) { return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }
window.toasts = [];
function toast(m) { window.toasts.push(m); }
const uiConfirm = async () => true;
function buildXlsx(s) { return window.buildXlsx(s); }
async function callSaasGateway(path, data) {
  const r = await fetch('/gw/' + path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(data || {}) });
  const j = await r.json();
  if (!r.ok) throw new Error(j.error || 'ошибка');
  return { data: j };
}
` + helpers + "\n" + section + `\nconst tenantId = 'P1';
const emps = [{ id: 'e1', name: 'Анна', active: true }, { id: 'e2', name: 'Борис <b>', active: true }];
const draw = () => { $('body').innerHTML = '<div id="f-tax-box">' + taxBoxHtml(tenantId, emps, (e) => e.name) + '</div><div id="f-bank-box">' + bankBoxHtml(tenantId) + '</div>'; bindTaxBox(tenantId, draw); bindBankBox(tenantId, draw); };
window.addEventListener('load', draw);
`;
  const server = http.createServer((req, res) => {
    if (req.method === "POST" && req.url.startsWith("/gw/")) {
      let b = "";
      req.on("data", (c) => { b += c; });
      req.on("end", async () => {
        const out = {};
        try {
          await handlers[req.url.slice(4)]({ body: JSON.parse(b || "{}") }, out);
          res.writeHead(out.status || 200, { "Content-Type": "application/json" });
          res.end(JSON.stringify(out.body));
        } catch (e) {
          res.writeHead(e.status || 500, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ error: e.message }));
        }
      });
      return;
    }
    if (req.url === "/page.js") {
      res.writeHead(200, { "Content-Type": "text/javascript; charset=utf-8" });
      return res.end(pageJs);
    }
    if (req.url === "/accounting-export.js") {
      res.writeHead(200, { "Content-Type": "text/javascript" });
      return res.end(fs.readFileSync(path.join(__dirname, "..", "saas", "console", "accounting-export.js")));
    }
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    res.end(page0);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${server.address().port}/`;
  const browser = await chromium.launch();
  const errors = [];
  try {
    for (const vp of [{ width: 375, height: 800 }, { width: 768, height: 900 }, { width: 1440, height: 900 }]) {
      const ctx = await browser.newContext({ viewport: vp, acceptDownloads: true });
      const page = await ctx.newPage();
      page.on("pageerror", (e) => errors.push(`${vp.width}: ${e.message}`));
      page.on("console", (m) => { if (m.type() === "error") errors.push(`${vp.width}: ${m.text()}`); });
      await page.goto(url);
      await page.waitForSelector(vp.width === 375 ? "#f-tax-regime" : "#f-tax-papers", { timeout: 60000 }).catch(async (e) => { throw new Error(`карточка не открылась: ${errors.join("; ")} | ${(await page.innerText("body")).slice(0, 300)}`); });
      if (vp.width === 375) {
        // Первый раз: выбрать систему, оклады, сохранить.
        await page.selectOption("#f-tax-regime", "usn6");
        assert.equal(await page.inputValue("#f-tax-rate"), "6", "ставка подставилась");
        await page.click(".tax-psn summary");
        await page.fill('.tax-sal[data-emp="e1"]', "50000");
        await page.click("#f-tax-save");
        await page.waitForSelector("#f-tax-papers", { timeout: 60000 });
        assert.ok(!(await page.content()).includes("<b>Борис"), "имя экранировано");
        // Выписка: загрузка файла windows-1251.
        await page.setInputFiles("#f-bank-file", bankFile);
        await page.waitForFunction(() => !document.querySelector(".bank-card [aria-busy]") && /Загружено|ошибка|Не |не /.test(document.querySelector(".bank-card").innerText), null, { timeout: 30000 }).catch(() => {});
        const bankText = await page.innerText(".bank-card");
        assert.match(bankText, /Загружено операций: 2/, bankText.slice(-500) + "\nERR:" + errors.join(";"));
        const cats = await page.$$eval(".bank-cat", (els) => els.map((e) => e.value));
        assert.deepEqual(cats.sort(), ["b2b_in", "rent"], "виды операций определились");
        await page.selectOption(".bank-cat >> nth=0", { index: 0 });
        // Бумаги за год — скачивается Excel.
        const [dl] = await Promise.all([page.waitForEvent("download", { timeout: 60000 }), page.click("#f-tax-papers")]);
        const xlsx = fs.readFileSync(await dl.path());
        assert.equal(xlsx.subarray(0, 2).toString(), "PK", "Excel скачан");
        for (const name of ["КУДиР — раздел I", "Декларация УСН — строки", "Зарплата — 6-НДФЛ и РСВ"]) assert.ok(xlsx.includes(Buffer.from(name)), `лист «${name}»`);
      } else {
        await page.waitForSelector("#f-tax-papers", { timeout: 60000 });
      }
      const sw = await page.evaluate(() => document.documentElement.scrollWidth);
      assert.ok(sw <= vp.width + 1, `${vp.width}: прокрутка вбок (${sw})`);
      await shot(page, `taxes-${vp.width}`);
      await ctx.close();
    }
    const rep = await taxes.report("P1", now.getFullYear());
    assert.ok(rep.events.some((e) => /НДФЛ и страховые взносы/.test(e.title)), "сроки зарплаты в календаре");
    assert.ok(rep.months.some((m) => m.bank), "выписка учтена в налоге");
    assert.deepEqual(errors, [], errors.join("\n"));
    console.log("e2e-taxes-cabinet: ok — налоги, оклады, выписка (windows-1251), бумаги за год; 375/768/1440 без прокрутки вбок и ошибок");
  } finally {
    await browser.close();
    server.close();
    fs.rmSync(bankFile, { force: true });
  }
}
main().catch((e) => { console.error(e); process.exit(1); });
