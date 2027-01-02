"use strict";
/**
 * «Перенос данных» в браузере: настоящий кабинет (console.js) и настоящий
 * server.js на временных базах. Скачали всё из одного заведения → загрузили в
 * другое → меню, склад, техкарты, карты и столы совпали; картинка и PDF схемы.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-export-cabinet.js [--shots папка]
 */
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const assert = require("assert/strict");
const { chromium } = require("playwright");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "e2e-export-"));
const PORT = 8171;
const WEB = PORT + 1;
const PII = PORT + 2;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  SUPPORT_DB_FILE: path.join(dir, "support-db.json"), BACKUP_DIR: path.join(dir, "backups"), REJECTED_DIR: path.join(dir, "rejected"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "brand"), DATA_AUTO_MIGRATE: "0",
  GITHUB_PAT: "", ZAL_OCR: "0", PII_GATEWAY_URL: `http://127.0.0.1:${PII}/`, TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
});
const say = console.log.bind(console);
const serverLog = [];
for (const k of ["log", "warn", "error"]) console[k] = (...a) => serverLog.push(a.map(String).join(" ").slice(0, 400));
const shots = (() => { const i = process.argv.indexOf("--shots"); return i > 0 ? process.argv[i + 1] : ""; })();
if (shots) fs.mkdirSync(shots, { recursive: true });

// Справочник ПДн — заглушка: помнит имена сотрудников, которые ей записали.
const names = new Map();
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", () => {
    let b = {};
    try { b = JSON.parse(raw || "{}"); } catch (_) { /* пусто */ }
    if (b.kind === "pii_put") for (const x of b.items || []) names.set(`${b.tenantId}/${x.k}/${x.id}`, x.fields);
    const items = {};
    if (b.kind === "pii_get") for (const id of b.ids || []) { const f = names.get(`${b.tenantId}/${b.k}/${id}`); if (f) items[id] = f; }
    res.writeHead(200, { "Content-Type": "application/json", "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "*" });
    res.end(JSON.stringify({ ok: true, items, results: [], guests: [] }));
  });
}).listen(PII, "127.0.0.1");

const server = require("./server.js");
const store = server.localDataStore();
const admin = require("firebase-admin");
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const ref = (p) => store.doc(p);
const rows = async (p) => (await store.collection(p).get()).docs.map((d) => ({ id: d.id, ...d.data() }));

const web = path.join(__dirname, "..", "saas", "console");
const TYPES = { ".js": "text/javascript", ".css": "text/css", ".html": "text/html; charset=utf-8", ".svg": "image/svg+xml", ".json": "application/json", ".woff2": "font/woff2" };
http.createServer((req, res) => {
  const p = decodeURIComponent(req.url.split("?")[0]);
  const f = path.join(web, p === "/" ? "index.html" : p);
  if (!f.startsWith(web) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.statusCode = 404; return res.end(); }
  let b = fs.readFileSync(f);
  if (p === "/console.js") b = Buffer.from(String(b).replace("'https://pii.zalpos.ru/saas'", `'http://127.0.0.1:${PORT}'`).replace("'https://pii.zalpos.ru/'", `'http://127.0.0.1:${PII}/'`));
  res.setHeader("Content-Type", TYPES[path.extname(f)] || "application/octet-stream");
  return res.end(b);
}).listen(WEB, "127.0.0.1");

const PASS = crypto.randomBytes(9).toString("hex");
async function venue(id, name) {
  const email = `${id.toLowerCase()}@test.ru`;
  const u = await server.ownAuth().adminAuth().createUser({ email, password: PASS, emailVerified: true });
  await ref(`tenants/${id}`).set({ name, slug: id.toLowerCase(), status: "active", ownerUserId: u.uid, planId: "pro", timezone: "Europe/Moscow" });
  await ref(`tenantMembers/${id}_${u.uid}`).set({ tenantId: id, userId: u.uid, role: "owner", status: "active", email });
  await ref(`subscriptions/${id}`).set({ tenantId: id, status: "active", planId: "pro", currentPeriodEnd: T(Date.now() + 30 * 86400e3) });
  return { id, email, uid: u.uid };
}

async function seed(id) {
  const put = async (col, list) => { for (const { id: k, ...d } of list) await ref(`tenants/${id}/${col}/${k}`).set(d); };
  await put("menuCategories", [
    { id: "c1", name: "Напитки", order: 1, kind: "bar", imageUrl: "" }, { id: "c2", name: "Кофе", order: 2, kind: "bar", parentId: "c1", imageUrl: "" }, { id: "c3", name: "Кухня", order: 3, kind: "kitchen", imageUrl: "" }]);
  await put("inventoryItems", [
    { id: "i1", name: "Молоко", unit: "l", quantity: 12.4, costPrice: 95, minQuantity: 4, category: "Бар", active: true },
    { id: "i2", name: "Говядина", unit: "kg", quantity: 6.5, costPrice: 780, minQuantity: 2, category: "Мясо", active: true, gtin: "4600000000017" },
    { id: "i3", name: "Бульон", unit: "l", quantity: 8, costPrice: 60, active: true, recipe: [{ inventoryItemId: "i2", weight: 2, weightUnit: "kg" }], recipeOutput: 10 }]);
  await put("menuItems", [
    { id: "m1", categoryId: "c2", name: "Капучино", price: 250, weight: 300, weightUnit: "ml", available: true, vat: "vat22", fiscalSubject: "commodity", description: "Двойной эспрессо",
      components: [{ inventoryItemId: "i1", weight: 180, weightUnit: "ml" }], recipePortions: 1,
      modifierGroups: [{ name: "Молоко", min: 0, max: 1, options: [{ name: "двойное", price: 40, inventoryItemId: "i1", weight: 100, weightUnit: "ml" }] }] },
    { id: "m2", categoryId: "c3", name: "Гуляш", price: 590.5, weight: 320, weightUnit: "g", available: false, deliveryPrice: 640, fiscalSubject: "commodity",
      components: [{ inventoryItemId: "i2", weight: 180, weightUnit: "g", lossPercent: 10 }, { inventoryItemId: "i3", weight: 100, weightUnit: "ml" }], recipePortions: 1 }]);
  await put("discountCards", [{ id: "d1", cardNumber: "1001", discountPercent: 10, active: true }]);
  await put("employees", [{ id: "e1", role: "employee", position: "cook", name: "Ирина" }, { id: "e2", role: "admin", position: "universal", name: "Олег" }]);
  names.set(`${id}/staff/e1`, { name: "Ирина" });
  names.set(`${id}/staff/e2`, { name: "Олег" });
  await put("tables", [
    { id: "t1", name: "Стол 1", x: 0.1, y: 0.1, seats: 4, shape: "circle", rotation: 0, zone: "Основной зал", status: "occupied", activeSessionIds: ["s1"], maxOpenSessions: 3 },
    { id: "t2", name: "Кабинка", x: 0.6, y: 0.2, seats: 8, shape: "long", rotation: 1, zone: "Основной зал", status: "free", hourlyPrice: 500 },
    { id: "t3", name: "Терраса 1", x: 0.2, y: 0.3, seats: 2, shape: "rect", zone: "Терраса", status: "free" },
    { id: "takeaway", name: "С собой", x: 0, y: 0, zone: "" }]);
  await put("hallWalls", [{ id: "w1", zone: "Основной зал", points: [0, 0, 1000, 0, 1000, 640, 0, 640], closed: true }]);
  await put("hallLabels", [{ id: "l1", zone: "Основной зал", text: "Вход", x: 500, y: 660 }]);
  await put("meta", [{ id: "venueProfile", hallFloor: "pattern" }]);
}

/** Ответ ЕГАИС, как его записывает касса: 24 партии, справки по первой. */
async function seedEgais(id) {
  const code = (n) => `03000000000000000${10 + n}`;
  const rest = (n, qty, more) => ({ qty, ...more, product: { alcCode: code(n), fullName: n === 1 ? "Джин Северный сухой лондонский особый" : `Вино <i>красное</i> № ${n}`, capacity: "0.7000", unitType: "Packed", alcVolume: "40.000", productVCode: "229", producer: { ShortName: "ООО «Завод»" } } });
  const put = (k, d) => ref(`tenants/${id}/egaisStock/${k}`).set(d);
  await put("wh", { at: Date.now(), parts: 1, rows: Array.from({ length: 24 }, (_, i) => rest(i + 1, i + 2, { f1: `FA-00000004712${i}`, f2: `FB-00000009983${i}` })) });
  await put("shop", { at: Date.now(), parts: 1, rows: [rest(1, 3)] });
  await put("forms", { "FA-000000047120": { "Производитель или импортёр": "ООО «Завод»", "Дата розлива": "05.10.2026" }, "FB-000000099830": { "Поставщик": "ООО «Опт»", "Получили": "20" } });
  const mark = (n) => `187101${String(n).padStart(8, "0")}${"0".repeat(7)}${"A".repeat(129)}`;
  for (let i = 1; i <= 12; i++) {
    await ref(`tenants/${id}/egaisBottles/b${i}`).set({ amc: mark(i), alcCode: code(1), name: "Джин", f2RegId: "FB-000000099830", regId: "TTN1", waybillNo: "385", ...(i === 1 ? { status: "writtenOff", writtenOffAt: Date.now(), proved: true } : {}) });
  }
  await ref(`tenants/${id}/settings/egaisActs`).set({ acts: { TTN1: { kind: "accepted", shopAt: T(Date.now()) } } });
  await ref(`tenants/${id}/inventoryItems/gin`).set({ name: "Джин", unit: "pcs", quantity: 2, costPrice: 900, active: true, codes: [code(1)] });
}

/** Содержимое заведения без номеров документов — по названиям. */
async function read(t) {
  const [cats, menu, stock, cards, tables, walls, labels, staff] = await Promise.all(
    ["menuCategories", "menuItems", "inventoryItems", "discountCards", "tables", "hallWalls", "hallLabels", "employees"].map((c) => rows(`tenants/${t}/${c}`)));
  const inv = (id) => (stock.find((x) => x.id === id) || {}).name;
  const top = (c) => (cats.find((x) => x.id === c.parentId) || {}).name;
  const cat = (id) => { const c = cats.find((x) => x.id === id); return c && c.parentId ? `${top(c)}/${c.name}` : c && c.name; };
  const comps = (l) => (l || []).map((x) => [inv(x.inventoryItemId), x.weight, x.weightUnit, x.lossPercent || 0]);
  const byName = (x, y) => x.name.localeCompare(y.name, "ru");
  const mods = (l) => (l || []).map((g) => [g.name, g.min, g.max, g.options.map((o) => [o.name, o.price, inv(o.inventoryItemId), o.weight, o.weightUnit])]);
  return {
    cats: cats.map((c) => [cat(c.id), c.kind]).sort(),
    menu: menu.map((m) => ({
      name: m.name, cat: cat(m.categoryId), price: m.price, weight: m.weight, unit: m.weightUnit, sale: m.available, delivery: m.deliveryPrice || 0,
      vat: m.vat || "", text: m.description || "", recipe: comps(m.components), portions: m.recipePortions, mods: mods(m.modifierGroups),
    })).sort(byName),
    stock: stock.map((i) => ({
      name: i.name, unit: i.unit, q: i.quantity, cost: i.costPrice, min: i.minQuantity || 0, cat: i.category || "", gtin: i.gtin || "", recipe: comps(i.recipe), out: i.recipeOutput || 0,
    })).sort(byName),
    cards: cards.map((c) => [c.cardNumber, c.discountPercent, c.active]),
    tables: tables.filter((x) => x.id !== "takeaway").map((x) => [x.name, x.zone, x.x, x.y, x.seats, x.shape, x.rotation || 0, x.maxOpenSessions || 2, x.hourlyPrice || 0]).sort(),
    hall: [walls.map((w) => [w.zone, w.points, w.closed]), labels.map((l) => [l.zone, l.text, l.x, l.y])],
    staff: staff.map((e) => [e.role, e.position]).sort(),
  };
}

(async () => {
  const a = await venue("ExpA", "Кафе «У моря»");
  const b = await venue("ExpB", "Новое кафе");
  await seed("ExpA");
  // Без UTF-8 в окружении Chromium вместо русского имени файла пишет «download».
  const browser = await chromium.launch({ env: { ...process.env, LANG: "C.UTF-8", LC_ALL: "C.UTF-8" } });
  const errs = [];
  const login = async (o, w, h) => {
    const ctx = await browser.newContext({ viewport: { width: w, height: h }, bypassCSP: true, hasTouch: w < 700, acceptDownloads: true });
    const p = await ctx.newPage();
    p.setDefaultTimeout(12000);
    p.on("pageerror", (e) => errs.push(`${o.id} ${String(e).slice(0, 300)}`));
    p.on("console", (m) => { if (m.type() === "error" && !/Failed to load resource/.test(m.text())) errs.push(`${o.id} ${m.text().slice(0, 300)}`); });
    await p.addInitScript((u) => {
      try { localStorage.setItem(`zalpos-tour:${u}`, "1"); sessionStorage.setItem("zalpos-tab", "import"); } catch (_) { /* нет памяти */ }
    }, o.uid);
    await p.goto(`http://127.0.0.1:${WEB}/#/login`);
    await p.fill("#f-email", o.email);
    await p.fill("#f-pass", PASS);
    await p.click("#f-submit");
    await p.waitForSelector(".f-imp-tab");
    return [ctx, p];
  };
  const shot = async (p, name) => { if (shots) { await p.waitForTimeout(250); await p.screenshot({ path: path.join(shots, `${name}.png`), fullPage: true }); } };
  const noSide = async (p, what) => assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= document.documentElement.clientWidth), `${what}: прокрутка вбок`);
  const download = async (p, sel, name) => {
    const [d] = await Promise.all([p.waitForEvent("download"), p.click(sel)]);
    const f = path.join(dir, name);
    await d.saveAs(f);
    return { file: f, name: d.suggestedFilename(), bytes: fs.readFileSync(f) };
  };

  // Скачали: всё, что есть, с количеством; таблица, картинка и PDF.
  let [ctx, p] = await login(a, 1440, 900);
  await p.click('.f-imp-tab[data-tab="out"]');
  await p.waitForSelector("#f-exp-go");
  const counts = await p.$$eval(".exp-row", (l) => l.map((x) => `${x.querySelector("b").textContent} ${x.querySelector(".exp-n").textContent}`));
  assert.deepEqual(counts, ["Меню 2", "Склад 3", "Техкарты 3", "Сотрудники 2", "Скидочные карты 1", "Схема зала 3"]);
  // Пол — какой выбрали в редакторе зала на кассе.
  const tile = await p.getAttribute(".hall-plan pattern image", "href");
  assert.equal(tile, "/hall/pattern-light.webp");
  assert.equal(await p.evaluate(async (u) => { const i = new Image(); i.src = u; await i.decode(); return i.naturalWidth; }, tile), 1536);
  await shot(p, "1440-скачать");
  const xlsx = await download(p, "#f-exp-go", "all.xlsx");
  assert.match(xlsx.name, /^ZalPOS Кафе «У моря» \d{4}-\d\d-\d\d\.xlsx$/);
  const png = await download(p, "#f-exp-png", "hall.png");
  assert.equal(png.bytes.subarray(1, 4).toString(), "PNG");
  const pdf = await download(p, "#f-exp-pdf", "hall.pdf");
  assert.equal(pdf.bytes.subarray(0, 5).toString(), "%PDF-");
  assert.equal((pdf.bytes.toString("latin1").match(/\/Type\s*\/Page\b/g) || []).length, 2, "страница на каждую зону");
  if (shots) for (const [f, n] of [[png.file, "схема.png"], [pdf.file, "схема.pdf"], [xlsx.file, "выгрузка.xlsx"]]) fs.copyFileSync(f, path.join(shots, n));
  // Остатков ЕГАИС ещё не было — в «Складе» подсказка, как их получить.
  await p.locator('.exp-links a[data-tab="stock"]', { hasText: "ЕГАИС" }).click();
  await p.waitForSelector(".eg-card .muted");
  assert.match(await p.textContent(".eg-card"), /после первого запроса/);
  assert.equal(await p.locator("#f-eg-xlsx").count(), 0);
  await ctx.close();

  // Остатки ЕГАИС: справки на виду, сверка, поиск, Excel; телефон и компьютер.
  const g = await venue("ExpG", "Бар «Маяк»");
  await seedEgais("ExpG");
  for (const [w, h] of [[375, 780], [1440, 900]]) {
    [ctx, p] = await login(g, w, h);
    await p.click('.f-imp-tab[data-tab="out"]');
    await p.locator('.exp-links a[data-tab="stock"]', { hasText: "ЕГАИС" }).click();
    await p.waitForSelector(".eg-lot");
    await p.click('[data-stk-go="f-eg-sec"]');
    await p.waitForFunction(() => Math.abs(document.querySelector("#f-eg-sec").getBoundingClientRect().top) < 200);
    assert.equal(await p.locator(".eg-lot").count(), 20);
    await p.click("#f-eg-more");
    assert.equal(await p.locator(".eg-lot").count(), 24);
    assert.match(await p.textContent(".eg-lot >> nth=-1"), /А: FA-\d+.*Б: FB-\d+/);
    assert.equal(await p.locator(".eg-card i").count(), 0, "чужой текст — не разметка");
    const gin = p.locator(".eg-lot", { hasText: "Джин Северный" });
    await gin.locator("summary").click();
    await gin.getByText("05.10.2026").waitFor();
    await gin.getByText("ООО «Опт»").waitFor();
    // Марки — серия, номер и где бутылка; длинный список по кнопке.
    await gin.getByText("Марки бутылок: 12").waitFor();
    assert.equal(await gin.locator(".eg-marks li").count(), 10);
    assert.match(await gin.locator(".eg-marks li").first().textContent(), /Серия\s101,\s№\s00000002\s*в\sторговом\sзале/);
    await gin.getByText("Показать все").click();
    assert.match(await gin.locator(".eg-marks li").last().textContent(), /№\s00000001\s*вскрыта/);
    await shot(p, `${w}-егаис-справки`);
    await noSide(p, `егаис ${w}`);
    await p.fill("#f-eg-q", "FB-000000099835");
    await p.waitForFunction(() => document.querySelectorAll(".eg-lot").length === 1);
    assert.equal(await p.evaluate(() => document.activeElement.id), "f-eg-q", "курсор остаётся в поиске");
    await p.fill("#f-eg-q", "");
    await p.click('.f-eg-tab[data-id="match"]');
    await p.fill("#f-eg-q", "джин"); // название товара ищется и в сверке
    await p.getByText("в кассе 2", { exact: true }).waitFor();
    await shot(p, `${w}-егаис-сверка`);
    const eg = await download(p, "#f-eg-xlsx", `egais${w}.xlsx`);
    assert.match(eg.name, /^ZalPOS Бар «Маяк» — остатки ЕГАИС \d{4}-\d\d-\d\d\.xlsx$/);
    if (shots) fs.copyFileSync(eg.file, path.join(shots, "егаис.xlsx"));
    await ctx.close();
  }

  // Загрузили в новое заведение: всё сразу, схема — своим блоком.
  [ctx, p] = await login(b, 375, 780);
  await shot(p, "375-загрузить");
  await noSide(p, "загрузить 375");
  await p.setInputFiles("#f-imp-file", xlsx.file);
  await p.waitForSelector("#f-imp-bulk");
  assert.equal(await p.locator("#f-hall-add").count(), 1, "схема зала из файла — тут же");
  await p.click("#f-imp-bulk");
  await p.waitForSelector("#f-imp-bulk-run");
  await shot(p, "375-предпросмотр");
  const ids = await p.$$eval(".f-imp-consent", (l) => l.map((x) => x.dataset.id));
  for (const id of ids) await p.locator(`.f-imp-consent[data-id="${id}"]`).check();
  await p.click("#f-imp-bulk-run");
  await p.waitForSelector("#f-imp-copy-bulk-pins", { timeout: 30000 });
  assert.doesNotMatch(await p.textContent("body"), /не перенесено/);
  await shot(p, "375-готово");
  await p.click("#f-hall-add");
  await p.getByText("Готово: столов — 3").waitFor();
  await noSide(p, "готово 375");
  await p.click("#f-imp-next");
  await p.click('.f-imp-tab[data-tab="out"]');
  await p.waitForSelector("#f-exp-go");
  await shot(p, "375-скачать");
  await noSide(p, "скачать 375");
  await ctx.close();
  await browser.close();

  const [was, now] = await Promise.all([read("ExpA"), read("ExpB")]);
  for (const k of Object.keys(was)) assert.deepEqual(now[k], was[k], k);
  assert.ok((await rows("tenants/ExpB/tables")).every((t) => t.id === "takeaway" || (t.status === "free" && !t.activeSessionIds.length)), "открытые чеки за столами не переезжают");
  assert.deepEqual((await rows("tenants/ExpB/employees")).map((e) => (names.get(`ExpB/staff/${e.id}`) || {}).name).sort(), ["Ирина", "Олег"], "имена — в справочник");
  assert.deepEqual(errs, []);
  say("e2e-export-cabinet: ок");
  process.exit(0);
})().catch((e) => { say(String((e && e.stack) || e).slice(0, 2500)); say(serverLog.slice(-6).join("\n")); process.exit(1); });
