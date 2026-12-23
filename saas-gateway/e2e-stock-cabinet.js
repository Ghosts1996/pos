"use strict";
/**
 * Проверка склада кабинета в браузере (Playwright): остатки, карточка
 * продукта (приход, списание, остаток, цена, история, отмена), новый продукт,
 * пересчёт. Модуль stock-manager.js и стили — настоящие, окна вопросов — из
 * console.js, ответы — настоящий stock.js на своей базе (local-db).
 * Не входит в npm test (нужен браузер):
 *   NODE_PATH=<firebase-admin>:<playwright> node e2e-stock-cabinet.js [--shots папка]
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

async function main() {
  const db = createLocalDb({ admin });
  const stock = createStock({
    db: () => db, admin, HttpError, verifyAuth: async () => ({ uid: "owner" }), parseJsonBody: (req) => Promise.resolve(req.body || {}),
    sendJson: (res, status, body) => { res.status = status; res.body = body; }, requireTenantRole: async () => {},
  });
  const T = db.collection("tenants").doc("S1");
  const I = T.collection("inventoryItems");
  const M = T.collection("inventoryMovements");
  const ago = (min) => admin.firestore.Timestamp.fromMillis(Date.now() - min * 60000);
  const seed = {
    milk: { name: "Молоко 3,2 %", unit: "l", quantity: 12.4, costPrice: 80, minQuantity: 5, category: "Молочка" },
    beans: { name: "Зерно кофе «Бразилия Сантос» средней обжарки", unit: "kg", quantity: 1.25, costPrice: 1500, minQuantity: 2, category: "Кофе" },
    potato: { name: "Картофель", unit: "kg", quantity: 38, costPrice: 0, category: "Овощи" },
    lemon: { name: "Лимон", unit: "kg", quantity: -0.4, costPrice: 190, category: "Овощи" },
    evil: { name: "<img src=x onerror=window.hacked=1>", unit: "pcs", quantity: 3, costPrice: 10, category: "<b>x</b>" },
    sauce: { name: "Соус терияки", unit: "l", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 1, recipe: [{ inventoryItemId: "milk", weight: 500, weightUnit: "ml" }] },
    old: { name: "Старый сироп", unit: "l", quantity: 0, costPrice: 100, active: false },
  };
  for (const [id, d] of Object.entries(seed)) await I.doc(id).set(d);
  for (let i = 0; i < 45; i++) await I.doc(`x${i}`).set({ name: `Продукт ${String(i).padStart(2, "0")}`, unit: "pcs", quantity: i, costPrice: 25, category: "Прочее" });
  await T.collection("menuItems").doc("cap").set({ name: "Капучино", price: 250, available: true, components: [{ inventoryItemId: "milk", weight: 150, weightUnit: "ml" }, { inventoryItemId: "beans", weight: 18, weightUnit: "g" }] });
  await M.doc("r1").set({ itemId: "milk", itemName: "Молоко", unit: "l", type: "receipt", delta: 10, resultingQty: 13, unitCost: 80, prevCost: 75, supplier: "Молочный двор", reason: "Накладная № 15", createdAt: ago(600), expiresAt: "2027-01-05" });
  for (let i = 0; i < 60; i++) await M.doc(`s${i}`).set({ itemId: "milk", unit: "l", type: "writeoff", delta: -0.15, resultingQty: 12.4, reason: "Продажа: Стол 4", createdAt: ago(i + 1) });

  const consoleJs = fs.readFileSync(path.join(web, "console.js"), "utf8");
  const pick = (a, b) => { const i = consoleJs.indexOf(a); const j = consoleJs.indexOf(b, i); assert.ok(i > 0 && j > i, a); return consoleJs.slice(i, j); };
  const pageJs = `import { createStockManager } from '/stock-manager.js';
const $ = (id) => document.getElementById(id);
function esc(s) { return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }
window.toasts = [];
${pick("function uiDialog({", "/** Повторный ввод пароля")}
${pick("function renderKeepingInputs(root, html) {", "\n}\n")}
}
let items = [];
const root = $('f-stk-box');
const canEdit = new URLSearchParams(location.search).get('ro') !== '1';
const draw = () => { renderKeepingInputs(root, mgr.html(items, { canEdit })); mgr.bind(root); };
const pull = async () => { items = await (await fetch('/items')).json(); draw(); };
const mgr = createStockManager({
  esc, confirm: uiConfirm, toast: (m) => window.toasts.push(m), storeKey: 'cnt', redraw: draw, onStock: pull,
  call: async (body) => {
    const r = await fetch('/gw/stock', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ tenantId: 'S1', ...body }) });
    const j = await r.json();
    if (!r.ok) throw new Error(j.error);
    return j;
  },
});
window.mgr = mgr; window.pull = pull;
pull();`;
  const css = fs.readFileSync(path.join(web, "console.css"), "utf8");
  const page0 = `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><style>${css}</style></head>
<body><div class="dash"><main style="padding:16px;max-width:980px;margin:0 auto"><h2>Склад</h2><div id="f-stk-box"></div></main></div><script type="module" src="/page.js"></script></body></html>`;
  const srv = http.createServer(async (req, res) => {
    const url = req.url.split("?")[0];
    const send = (code, type, body) => { res.writeHead(code, { "Content-Type": type }); res.end(body); };
    if (url === "/") return send(200, "text/html; charset=utf-8", page0);
    if (url === "/page.js") return send(200, "text/javascript; charset=utf-8", pageJs);
    if (url === "/stock-manager.js") return send(200, "text/javascript; charset=utf-8", fs.readFileSync(path.join(web, "stock-manager.js")));
    if (url === "/items") return send(200, "application/json", JSON.stringify((await I.get()).docs.map((d) => ({ id: d.id, ...d.data() }))));
    if (url === "/gw/stock") {
      let raw = "";
      for await (const c of req) raw += c;
      const r = {};
      try { await stock.handle({ body: JSON.parse(raw) }, r); return send(r.status, "application/json", JSON.stringify(r.body)); } catch (e) { return send(e.status || 500, "application/json", JSON.stringify({ error: e.message })); }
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
    page.on("pageerror", (e) => errors.push(String(e)));
    page.on("console", (m) => { if (m.type() === "error" && !/404/.test(m.text())) errors.push(m.text()); });
    await page.goto(base + (ro ? "?ro=1" : ""));
    if (dark) await page.evaluate(() => { document.documentElement.dataset.theme = "dark"; });
    await page.waitForSelector(".stk-row[data-open]");
    return page;
  };
  const shot = async (page, name) => { if (shotsDir) { await page.waitForTimeout(220); await page.screenshot({ path: path.join(shotsDir, `${name}.png`) }); } };
  const noSide = async (page, what) => {
    const over = await page.evaluate(() => {
      const w = document.documentElement.clientWidth;
      const s = document.querySelector(".stk-sheet");
      return [document.documentElement.scrollWidth - w, s ? s.scrollWidth - s.clientWidth : 0];
    });
    assert.ok(over[0] <= 0 && over[1] <= 0, `${what}: прокрутка вбок ${over}`);
  };
  const item = async (id) => (await I.doc(id).get()).data();
  const lastToast = (page) => page.evaluate(() => window.toasts[window.toasts.length - 1] || "");
  const row = (page, name) => page.locator(".stk-row[data-open]", { hasText: name }).first();
  const act = (page, k) => page.click(`.stk-acts [data-act="${k}"]`);
  const save = async (page) => { await page.click(".stk-ok"); await page.waitForSelector(".stk-form", { state: "hidden" }); };
  const shut = async (page) => { await page.click(".stk-x"); await page.waitForSelector(".stk-overlay", { state: "detached" }); };

  try {
    // ---- компьютер: список, фильтры, поиск
    let page = await open(1280, 900);
    assert.match(await page.textContent(".stk-head"), /51 продукт на /);
    assert.equal(await page.locator(".stk-row[data-open]").count(), 40, "сначала 40 строк");
    await shot(page, "1280-list");
    await page.click("#stk-more");
    assert.equal(await page.locator(".stk-row[data-open]").count(), 51);
    await page.click('.stk-chips [data-view="low"]');
    assert.deepEqual(await page.locator(".stk-row[data-open] .stk-name b").allTextContents(), ["Зерно кофе «Бразилия Сантос» средней обжарки"]);
    await page.click('.stk-chips [data-view="noprice"]');
    assert.deepEqual(await page.locator(".stk-row[data-open] .stk-name b").allTextContents(), ["Картофель"], "заготовка по рецепту — не «без цены»");
    await page.click('.stk-chips [data-view="all"]');
    await page.fill("#stk-q", "молоч");
    assert.equal(await page.locator(".stk-row[data-open]").count(), 1, "поиск по категории");
    assert.equal(await page.evaluate(() => document.activeElement.id), "stk-q", "поле поиска не теряет фокус");
    assert.equal(await page.evaluate(() => window.hacked), undefined, "название — текст, а не код");
    await noSide(page, "список 1280");

    // ---- карточка: история без продаж, где используется
    await row(page, "Молоко").click();
    await page.waitForSelector(".stk-hist");
    assert.equal(await page.locator(".stk-move").count(), 1, "продажи скрыты, приход виден");
    assert.match(await page.textContent(".stk-uses"), /Капучино/);
    assert.match(await page.textContent(".stk-move"), /80 ₽\/л · Молочный двор · Накладная № 15 · годен до 05\.01\.2027/);
    await shot(page, "1280-card");
    await page.click('[data-tab="all"]');
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 40);
    await page.click(".stk-older");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 61);
    assert.equal(await page.locator(".stk-older").count(), 0, "дальше ничего нет");
    await page.click('[data-tab="main"]');

    // ---- приход: подсказка средней цены, сумма за всё
    await act(page, "receipt");
    await page.fill('[name="qty"]', "7,6");
    await page.fill('[name="price"]', "100");
    assert.match(await page.textContent(".stk-prev"), /Станет 20 л, цена закупки 87,6 ₽\/л — средняя/);
    await page.selectOption('[name="per"]', "all");
    await page.fill('[name="price"]', "760");
    assert.match(await page.textContent(".stk-prev"), /87,6 ₽\/л/);
    await page.fill('[name="supplier"]', "Ферма");
    await shot(page, "1280-receipt");
    await save(page);
    assert.equal((await item("milk")).quantity, 20);
    assert.equal((await item("milk")).costPrice, 87.6);
    assert.equal(await lastToast(page), "Приход проведён");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 2);

    // ---- пустая форма и буквы — понятная ошибка, ничего не записано
    await act(page, "receipt");
    await page.click(".stk-ok");
    assert.match(await page.textContent(".stk-form .zd-error"), /количество/i);
    await page.fill('[name="qty"]', "два");
    await page.click(".stk-ok");
    assert.match(await page.textContent(".stk-form .zd-error"), /количество/i);
    // Закрыть с начатой формой — вопрос.
    await page.keyboard.press("Escape");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    assert.ok(await page.locator(".stk-sheet").isVisible(), "карточка осталась");
    await page.click(".stk-no");

    // ---- списание в минус — с вопросом; стоп-лист
    await act(page, "writeoff");
    await page.fill('[name="qty"]', "25");
    await page.click('[data-reason="Порча / истёк срок"]');
    assert.match(await page.textContent(".stk-prev"), /Останется −5 л/);
    await page.click(".stk-ok");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-ok");
    await page.waitForSelector(".stk-form", { state: "hidden" });
    assert.equal((await item("milk")).quantity, -5);
    assert.match(await lastToast(page), /Списано\. В стоп-листе: Капучино/);
    // ---- отмена списания: остаток и блюдо возвращаются
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 3);
    await page.locator(".stk-move").first().locator("[data-cancel]").click();
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await shot(page, "1280-cancel");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-ok");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move.cancelled").length === 1);
    assert.equal((await item("milk")).quantity, 20);
    assert.match(await lastToast(page), /Отменено\. Снова в продаже: Капучино/);

    // ---- цена: исправить и в приходе
    await act(page, "price");
    await page.waitForSelector('[name="fix"]');
    await page.fill('[name="price"]', "90,5");
    await page.check('[name="fix"]');
    await shot(page, "1280-price");
    await save(page);
    assert.equal((await item("milk")).costPrice, 90.5);
    const lots = (await M.where("itemId", "==", "milk").get()).docs.map((d) => d.data()).filter((m) => m.type === "receipt");
    assert.deepEqual(lots.map((m) => m.unitCost).sort(), [80, 90.5], "исправлен только последний приход");
    // ---- исправить старый приход
    await page.locator(".stk-move", { hasText: "Накладная № 15" }).locator("[data-fix]").click();
    assert.equal(await page.isChecked('[name="setPrice"]'), false, "старый приход — текущую цену не трогаем");
    await page.fill('[name="price"]', "85");
    await save(page);
    assert.equal((await M.doc("r1").get()).data().unitCost, 85);
    assert.equal((await item("milk")).costPrice, 90.5);
    // ---- остаток
    await act(page, "count");
    assert.equal(await page.inputValue('[name="qty"]'), "20");
    await page.fill('[name="qty"]', "18,5");
    assert.match(await page.textContent(".stk-prev"), /Недостача 1,5 л на 135,75 ₽/);
    await save(page);
    assert.equal((await item("milk")).quantity, 18.5);
    // ---- карточка: единица и порог
    await page.click('[data-do="edit"]');
    await page.selectOption('[name="unit"]', "ml");
    assert.equal(await page.inputValue('[name="minQuantity"]'), "5000", "порог пересчитан");
    await page.fill('[name="note"]', "полка 2");
    await save(page);
    assert.deepEqual([(await item("milk")).unit, (await item("milk")).quantity, (await item("milk")).minQuantity], ["ml", 18500, 5000]);
    // ---- удалить нельзя — предложит выключить
    await page.click('[data-do="remove"]');
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    assert.match(await page.textContent(".zd-overlay:not(.stk-overlay)"), /Капучино/);
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    await shut(page);

    // ---- цена прямо из списка
    await page.fill("#stk-q", "карт");
    await row(page, "Картофель").locator("[data-price]").click();
    await page.fill('[name="price"]', "45");
    await page.keyboard.press("Enter");
    await page.waitForSelector(".stk-form", { state: "hidden" });
    assert.equal((await item("potato")).costPrice, 45);
    await shut(page);
    assert.match(await row(page, "Картофель").textContent(), /45 ₽\/кг/);

    // ---- новый продукт, предупреждение о двойнике
    await page.fill("#stk-q", "");
    await page.click("#stk-new");
    await page.fill('[name="name"]', "картофель");
    await page.fill('[name="qty"]', "5");
    await page.click(".stk-ok");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    await page.fill('[name="name"]', "Базилик");
    await page.selectOption('[name="unit"]', "g");
    await page.fill('[name="qty"]', "300");
    await page.fill('[name="costPrice"]', "1 200");
    await shot(page, "1280-new");
    await page.click(".stk-ok");
    await page.waitForSelector(".stk-overlay", { state: "detached" });
    const bas = (await I.where("name", "==", "Базилик").get()).docs[0].data();
    assert.deepEqual([bas.unit, bas.quantity, bas.costPrice], ["g", 300, 1200]);
    await page.context().close();

    // ---- телефон: список, карточка, пересчёт с перезагрузкой страницы
    page = await open(375, 740);
    await noSide(page, "список 375");
    await shot(page, "375-list");
    await row(page, "Зерно").click();
    await page.waitForSelector(".stk-foot");
    await noSide(page, "карточка 375");
    await shot(page, "375-card");
    for (const k of ["receipt", "writeoff", "count", "price"]) { await act(page, k); await noSide(page, `форма ${k} 375`); await shot(page, `375-${k}`); }
    const small = await page.evaluate(() => [...document.querySelectorAll(".stk-sheet button, .stk-row button")].filter((b) => b.offsetParent && b.getBoundingClientRect().height < 32).map((b) => b.className || b.textContent));
    assert.deepEqual(small, [], "кнопки не мельче 32 px");
    await shut(page);
    await page.click("#stk-count");
    await page.fill("#stk-c-potato", "36,5");
    await page.fill("#stk-c-beans", "1,25");
    await page.fill("#stk-c-lemon", "abc");
    assert.match(await page.textContent('[data-diff="potato"]'), /−1,5 кг−67,5 ₽/);
    assert.match(await page.textContent('[data-diff="beans"]'), /сходится/);
    assert.match(await page.textContent(".stk-bar"), /Посчитано 2 из 52/);
    await noSide(page, "пересчёт 375");
    await shot(page, "375-recount");
    // Пока считали, касса продала 1 кг; страницу перезагрузили — цифры на месте.
    await I.doc("potato").update({ quantity: 37 });
    await page.reload();
    await page.waitForSelector("#stk-c-resume");
    await page.click("#stk-c-resume");
    assert.equal(await page.inputValue("#stk-c-potato"), "36,5");
    await page.click("#stk-c-go");
    await page.waitForSelector(".zd-overlay");
    await page.click(".zd-ok");
    await page.waitForFunction(() => window.toasts.length > 0);
    assert.equal((await item("potato")).quantity, 35.5, "36,5 насчитали − 1 продали");
    assert.equal((await item("lemon")).quantity, -0.4, "непонятное не проводим");
    assert.equal(await page.locator("#stk-c-resume").count(), 0, "черновик стёрт");
    await page.context().close();

    // ---- управляющий: только смотрит; тёмная тема; планшет
    page = await open(768, 1024, { dark: true, ro: true });
    assert.equal(await page.locator("#stk-new, #stk-count, [data-price]").count(), 0);
    await noSide(page, "список 768");
    await shot(page, "768-dark-list");
    await row(page, "Молоко").click();
    await page.waitForSelector(".stk-hist");
    assert.equal(await page.locator(".stk-acts button, [data-fix], [data-cancel], .stk-foot").count(), 0);
    await shot(page, "768-dark-card");
    await page.context().close();
    assert.deepEqual(errors, [], "ошибок в браузере нет");
    console.log("e2e-stock-cabinet: ок");
  } finally {
    await browser.close();
    srv.close();
  }
}
main().then(() => process.exit(0)).catch((e) => { console.error(e); process.exit(1); });
