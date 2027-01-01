"use strict";
/**
 * Приход по накладной из ЭДО в браузере: настоящий кабинет (console.js) и
 * настоящий server.js. Файл УПД с кодами «Честного знака» → товар узнан по
 * коду, бутылки стали литрами, коды запомнены, второй раз — предупреждение.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-upd-cabinet.js [--shots папка]
 */
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const assert = require("assert/strict");
const { chromium } = require("playwright");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "e2e-upd-"));
const PORT = 8181;
const WEB = PORT + 1;
const PII = PORT + 2;
const EDO = PORT + 3;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"),
  SUPPORT_DB_FILE: path.join(dir, "support-db.json"), BACKUP_DIR: path.join(dir, "backups"), REJECTED_DIR: path.join(dir, "rejected"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "brand"), DATA_AUTO_MIGRATE: "0",
  EDO_KONTUR_ID_URL: `http://127.0.0.1:${EDO}`, EDO_DIADOC_URL: `http://127.0.0.1:${EDO}`, GITHUB_PAT: "", ZAL_OCR: "0", PII_GATEWAY_URL: `http://127.0.0.1:${PII}/`, TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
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

// Контур: вход по токену обновления и ящик Диадока с одной накладной.
const edoAuth = [];
http.createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", () => {
    const f = new URLSearchParams(raw);
    const ok = (code, body) => { res.writeHead(code, { "Content-Type": "application/json" }); res.end(JSON.stringify(body)); };
    if (req.url === "/connect/token") return f.get("refresh_token") === "верный" ? ok(200, { access_token: "A1", refresh_token: "новый", expires_in: 86400 }) : ok(400, { error: "invalid_grant" });
    edoAuth.push(req.headers.authorization);
    if (req.url.startsWith("/GetMyOrganizations")) return ok(200, { Organizations: [{ FullName: "ООО «Ключ»", Boxes: [{ BoxIdGuid: "box" }] }] });
    return ok(200, { Documents: [{ MessageId: "m", EntityId: "e", TypeNamedId: "UniversalTransferDocument", DocumentNumber: "ЭД-7", DocumentDate: "20.12.2026" }] });
  });
}).listen(EDO, "127.0.0.1");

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


const KIZ = (gtin, serial) => `01${gtin}21${serial}`;
const UPD = `<?xml version="1.0" encoding="utf-8"?>
<Файл ИдФайл="ON_NSCHFDOPPR_1" ВерсФорм="5.01"><Документ КНД="1115131" Функция="СЧФДОП">
<СвСчФакт НомерСчФ="77" ДатаСчФ="24.12.2026"><СвПрод><ИдСв><СвЮЛУч НаимОрг="ООО Поставка" ИННЮЛ="7701234567"/></ИдСв></СвПрод></СвСчФакт>
<ТаблСчФакт>
<СведТов НомСтр="1" НаимТов="Напиток безалкогольный газ. жб 0,33" ОКЕИ_Тов="796" НаимЕдИзм="шт" КолТов="24" ЦенаТов="50" СтТовБезНДС="1200" НалСт="22%" СтТовУчНал="1464"><ДопСведТов><НомСредИдентТов><КИЗ>${KIZ("04607001234562", "aa1")}</КИЗ><КИЗ>${KIZ("04607001234562", "aa2")}</КИЗ></НомСредИдентТов></ДопСведТов></СведТов>
<СведТов НомСтр="2" НаимТов="Виски односолодовый 0,7 л" ОКЕИ_Тов="796" НаимЕдИзм="шт" КолТов="6" ЦенаТов="2100" СтТовБезНДС="12600" НалСт="без НДС" СтТовУчНал="12600"><ДопСведТов КодТов="5011555222330"/></СведТов>
<СведТов НомСтр="3" НаимТов="Орешки солёные 50 г" ОКЕИ_Тов="796" НаимЕдИзм="шт" КолТов="10" ЦенаТов="40" СтТовБезНДС="400" НалСт="без НДС" СтТовУчНал="400"><ИнфПолФХЖ2 Идентиф="ШтрихКод" Значен="4607001234579"/></СведТов>
</ТаблСчФакт></Документ></Файл>`;

(async () => {
  const o = await venue("UpdA", "Бар");
  const inv = (id) => ref(`tenants/UpdA/inventoryItems/${id}`);
  await inv("cola").set({ name: "Кола 0,33", unit: "pcs", quantity: 6, costPrice: 60, active: true, gtin: "4607001234562" });
  await inv("whisky").set({ name: "Виски односолодовый", unit: "l", quantity: 1, costPrice: 3000, active: true });
  const browser = await chromium.launch();
  const errs = [];
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, bypassCSP: true });
  const p = await ctx.newPage();
  p.setDefaultTimeout(12000);
  p.on("pageerror", (e) => errs.push(String(e).slice(0, 300)));
  p.on("console", (m) => { if (m.type() === "error" && !/Failed to load resource/.test(m.text())) errs.push(m.text().slice(0, 300)); });
  await p.addInitScript((u) => { try { localStorage.setItem(`zalpos-tour:${u}`, "1"); sessionStorage.setItem("zalpos-tab", "stock"); } catch (_) { /* нет памяти */ } }, o.uid);
  await p.goto(`http://127.0.0.1:${WEB}/#/login`);
  await p.fill("#f-email", o.email);
  await p.fill("#f-pass", PASS);
  await p.click("#f-submit");
  await p.waitForSelector("#f-upd-file", { state: "attached" });
  // Диадок по ключу интеграции: форма, отказ Контура словами, подключение.
  await p.check("input[name=f-edo-way][value=key]");
  await p.waitForSelector("#f-edo-refresh");
  assert.equal(await p.$("#f-edo-key"), null, "ключ API нужен только для входа по паролю");
  const fill = async (token) => { await p.fill("#f-edo-login", "client"); await p.fill("#f-edo-pass", "секрет"); await p.fill("#f-edo-refresh", token); await p.click("#f-edo-save"); };
  await fill("старый");
  await p.waitForFunction(() => /выпустите новый токен/.test(document.querySelector(".edo-box").innerText));
  for (const width of [375, 1280]) {
    await p.setViewportSize({ width, height: 900 });
    assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1), `форма ЭДО не шире экрана ${width}`);
    if (shots) { await p.locator(".edo-box").scrollIntoViewIfNeeded(); await p.locator(".edo-box").screenshot({ path: path.join(shots, `edo-${width}.png`) }); }
  }
  if (await p.$("#f-edo-edit")) await p.click("#f-edo-edit");
  await p.waitForSelector("#f-edo-refresh");
  await fill("верный");
  await p.waitForSelector("#f-edo-load");
  await p.click("#f-edo-load");
  await p.waitForFunction(() => /ЭД-7/.test(document.querySelector(".edo-box").innerText));
  assert.ok(edoAuth.length && edoAuth.every((a) => a === "Bearer A1"));

  const load = async () => {
    await p.setInputFiles("#f-upd-file", { name: "upd.xml", mimeType: "text/xml", buffer: Buffer.from(UPD) });
    await p.waitForSelector("#f-upd-post");
  };
  await load();
  const picked = await p.$$eval(".f-upd-choice", (l) => l.map((x) => x.value));
  assert.deepEqual(picked, ["cola", "whisky", "new"], "кола — по коду (название другое), виски — не двойник в штуках");
  const text = (await p.innerText("body")).replace(/\u00a0/g, " ");
  assert.match(text, /\+24 шт → станет 30 · узнали по коду/);
  assert.match(text, /\+4,2 л → станет 5,2/);
  if (shots) await p.locator("#f-upd-post").scrollIntoViewIfNeeded().then(() => p.screenshot({ path: path.join(shots, "upd.png") }));
  await p.click("#f-upd-post");
  await p.waitForSelector("#f-upd-again");

  const cola = (await inv("cola").get()).data();
  assert.deepEqual([cola.quantity, cola.costPrice], [30, 60.8], "средняя: (6 × 60 + 24 × 61) / 30");
  const whisky = (await inv("whisky").get()).data();
  assert.deepEqual([whisky.quantity, whisky.costPrice, whisky.gtin, whisky.codes], [5.2, 3000, "05011555222330", ["05011555222330"]]);
  const nuts = (await rows("tenants/UpdA/inventoryItems")).find((x) => /Орешки/.test(x.name));
  assert.deepEqual([nuts.unit, nuts.quantity, nuts.costPrice, nuts.codes], ["pcs", 10, 40, ["04607001234579"]]);
  const moves = await rows("tenants/UpdA/inventoryMovements");
  assert.deepEqual(moves.map((m) => [m.itemName, m.delta, m.unitCost]).sort(), [["Виски односолодовый", 4.2, 3000], ["Кола 0,33", 24, 61], ["Орешки солёные 50 г", 10, 40]].sort());

  // та же накладная ещё раз — предупреждение, без согласия ничего не меняется
  await p.click("#f-upd-again");
  await load();
  assert.match(await p.innerText("body"), /уже проведена раньше/);
  await p.click("#f-upd-post");
  await p.waitForSelector(".zd-overlay");
  await p.click(".zd-overlay .zd-cancel");
  assert.equal((await inv("cola").get()).data().quantity, 30);

  // Накладная по фото — «долгим ответом»: номер задания сразу, результат потом;
  // один опрос теряется по дороге — кабинет спрашивает снова.
  if (require("child_process").spawnSync("which", ["tesseract"]).status === 0) {
    process.env.ZAL_OCR = "1";
    const asks = [];
    await p.route("**/invoiceImportAi", async (route) => {
      const b = JSON.parse(route.request().postData() || "{}");
      asks.push(b.bgResult ? "result" : b.bg ? "start" : "plain");
      if (asks.filter((x) => x === "result").length === 1 && b.bgResult) return route.abort();
      return route.continue();
    });
    await p.reload();
    await p.waitForSelector("#f-upd-photo", { state: "attached" });
    await p.setInputFiles("#f-upd-photo", path.join(__dirname, "test-fixtures", "ocr", "invoice.jpg"));
    await p.waitForSelector("#f-upd-post", { timeout: 60000 });
    assert.equal(asks[0], "start");
    assert.ok(asks.filter((x) => x === "result").length >= 2 && !asks.includes("plain"), asks.join(","));
    assert.ok((await p.$$(".f-upd-choice")).length >= 2, "строки накладной на экране");
    if (shots) await p.screenshot({ path: path.join(shots, "photo.png") });
  }
  assert.deepEqual(errs, []);
  await browser.close();
  say("e2e-upd-cabinet: ок");
  process.exit(0);
})().catch((e) => { say(String((e && e.stack) || e).slice(0, 2500)); say(serverLog.slice(-6).join("\n")); process.exit(1); });
