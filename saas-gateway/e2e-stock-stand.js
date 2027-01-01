"use strict";
/**
 * Общий стенд для проверок склада кабинета в браузере (e2e-stock-cabinet.js,
 * e2e-recipes-cabinet.js): страница с настоящими stock-manager.js,
 * recipe-manager.js и стилями, окна вопросов — из console.js, ответы —
 * настоящий stock.js на своей базе (local-db).
 */
const http = require("http");
const fs = require("fs");
const path = require("path");
const assert = require("assert/strict");
const { chromium } = require("playwright");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createStock } = require("./stock");

const shotsDir = (() => { const i = process.argv.indexOf("--shots"); return i > 0 ? process.argv[i + 1] : ""; })();
const web = path.join(__dirname, "..", "saas", "console");
const MODULES = ["upd-import.js", "barcode-photo.js", "stock-manager.js", "recipe-manager.js", "recipe-math.js", "stock-ui.js", "receipts-journal.js", "journals.js"];

async function startStand(seed) {
  const db = createLocalDb({ admin });
  const stock = createStock({
    db: () => db, admin, HttpError, verifyAuth: async () => ({ uid: "owner" }), parseJsonBody: (req) => Promise.resolve(req.body || {}),
    sendJson: (res, status, body) => { res.status = status; res.body = body; }, requireTenantRole: async () => {},
  });
  const T = db.collection("tenants").doc("S1");
  const I = T.collection("inventoryItems");
  await seed({ T, I, M: T.collection("inventoryMovements"), ago: (min) => admin.firestore.Timestamp.fromMillis(Date.now() - min * 60000) });

  const consoleJs = fs.readFileSync(path.join(web, "console.js"), "utf8");
  const pick = (a, b) => { const i = consoleJs.indexOf(a); const j = consoleJs.indexOf(b, i); assert.ok(i > 0 && j > i, a); return consoleJs.slice(i, j); };
  const pageJs = `import { createStockManager } from '/stock-manager.js';
import { createRecipeManager } from '/recipe-manager.js';
import { createReceiptsJournal } from '/receipts-journal.js';
const $ = (id) => document.getElementById(id);
function esc(s) { return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }
window.toasts = [];
${pick("function uiDialog({", "/** Повторный ввод пароля")}
${pick("function renderKeepingInputs(root, html) {", "\n}\n")}
}
let items = [];
const box = $('f-stk-box');
const canEdit = new URLSearchParams(location.search).get('ro') !== '1';
const draw = () => {
  renderKeepingInputs(box, '<div id="stk">' + mgr.html(items, { canEdit }) + '</div><div id="rcp">' + rec.html(items, { canEdit }) + '</div><div id="rcj">' + log.html() + '</div>');
  mgr.bind($('stk'));
  rec.bind($('rcp'));
  log.bind($('rcj'));
};
const pull = async () => { items = await (await fetch('/items')).json(); draw(); };
const shared = {
  esc, confirm: uiConfirm, toast: (m) => window.toasts.push(m), redraw: draw,
  call: async (body) => {
    const r = await fetch('/gw/stock', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ tenantId: 'S1', ...body }) });
    const j = await r.json();
    if (!r.ok) { const e = new Error(j.error); e.status = r.status; throw e; }
    return j;
  },
};
const mgr = createStockManager({ ...shared, storeKey: 'cnt', hint: async (code) => (code === '4607001234562' ? { name: 'Сок яблочный 1 л', category: 'Напитки', unit: 'pcs' } : null), onStock: pull, openDish: (id) => rec.openDish(id), openRecipe: (id) => rec.openPrepared(id) });
const rec = createRecipeManager({ ...shared, onSaved: pull, openItem: (id, form) => mgr.open(id, form), threshold: () => 35 });
const log = createReceiptsJournal({ ...shared, onStock: pull, who: (d) => d.who, canEdit: () => canEdit, unitOf: (id) => (items.find((x) => x.id === id) || {}).unit, items: () => items });
window.log = log; window.mgr = mgr; window.rec = rec; window.pull = pull;
pull();`;
  const css = fs.readFileSync(path.join(web, "console.css"), "utf8");
  const page0 = `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><style>${css}</style></head>
<body><div class="dash"><main style="padding:16px;max-width:980px;margin:0 auto"><h2>Склад</h2><div id="f-stk-box"></div></main></div><script type="module" src="/page.js"></script></body></html>`;
  const srv = http.createServer(async (req, res) => {
    const url = req.url.split("?")[0];
    const send = (code, type, body) => { res.writeHead(code, { "Content-Type": type }); res.end(body); };
    const js = "text/javascript; charset=utf-8";
    if (url === "/") return send(200, "text/html; charset=utf-8", page0);
    if (url === "/page.js") return send(200, js, pageJs);
    if (MODULES.includes(url.slice(1))) return send(200, js, fs.readFileSync(path.join(web, url.slice(1))));
    if (url === "/items") return send(200, "application/json", JSON.stringify((await I.get()).docs.map((d) => ({ id: d.id, ...d.data() }))));
    if (url === "/gw/stock") {
      let raw = "";
      for await (const c of req) raw += c;
      const r = {};
      try { await stock.handle({ body: JSON.parse(raw) }, r); return send(r.status, "application/json", JSON.stringify(r.body)); } catch (e) { return send(e.status || 500, "application/json", JSON.stringify({ error: e.status ? e.message : String(e.stack) })); }
    }
    return send(404, "text/plain", "");
  });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${srv.address().port}/`;
  const browser = await chromium.launch();
  const errors = [];
  const open = async (w, h, { dark = false, ro = false } = {}) => {
    const ctx = await browser.newContext({ viewport: { width: w, height: h }, colorScheme: dark ? "dark" : "light", hasTouch: w < 700 });
    const page = await ctx.newPage();
    page.setDefaultTimeout(8000);
    page.on("pageerror", (e) => errors.push(String(e)));
    page.on("console", (m) => { if (m.type() === "error" && !/404|409|400/.test(m.text())) errors.push(m.text()); });
    await page.goto(base + (ro ? "?ro=1" : ""));
    if (dark) await page.evaluate(() => { document.documentElement.dataset.theme = "dark"; });
    await page.waitForSelector(".stk-row[data-open]");
    return page;
  };
  const shot = async (page, name) => { if (shotsDir) { await page.waitForTimeout(220); await page.screenshot({ path: path.join(shotsDir, `${name}.png`) }); } };
  const noSide = async (page, what) => {
    const over = await page.evaluate(() => {
      const w = document.documentElement.clientWidth;
      return [document.documentElement.scrollWidth - w, ...[...document.querySelectorAll(".stk-sheet")].map((s) => s.scrollWidth - s.clientWidth)];
    });
    assert.ok(over.every((x) => x <= 0), `${what}: прокрутка вбок ${over}`);
  };
  const lastToast = (page) => page.evaluate(() => window.toasts[window.toasts.length - 1] || "");
  const answer = async (page, yes) => {
    const q = ".zd-overlay:not(.stk-overlay):not(.closing)";
    await page.waitForSelector(q);
    const text = await page.textContent(q);
    await page.click(`${q} ${yes ? ".zd-ok" : ".zd-cancel"}`);
    await page.waitForFunction(() => !document.querySelector(".zd-overlay:not(.stk-overlay)"));
    return text;
  };
  const stop = async () => { await browser.close(); srv.close(); };
  return { T, I, open, shot, noSide, lastToast, answer, errors, stop };
}

module.exports = { startStand };
