"use strict";
// Распознавание БЕЗ ИИ (заведение не подключало ключ ИИ):
//   • разбор текста накладной, меню, надписей на банках, слов плана зала —
//     всегда (без программы распознавания);
//   • настоящие снимки (test-fixtures/ocr: накладная «с телефона», меню,
//     банка, план зала) — если на машине есть tesseract (на сервере его ставит
//     update-server.sh; запасной движок — tesseract.js);
//   • обработчики: без ИИ — распознавание, ИИ упал — распознавание, текст PDF.
const fs = require("fs");
const os = require("os");
const path = require("path");
const assert = require("assert");
const { PassThrough } = require("stream");

const inv = require("./invoice-ocr");
const menu = require("./menu-ocr");
const tob = require("./tobacco-ocr");
const hall = require("./hall-ocr");
const ocr = require("./ocr");
const { planFromAi } = require("./hall-import");
const { invoiceFromAi } = require("./invoice-ai");

let n = 0;

// ---------- 1. Накладная: текст распознавания → строки
{
  const text = [
    "Поставщик: ООО «Молочный край», ИНН 7701234567, г. Москва",
    "ТОВАРНАЯ НАКЛАДНАЯ № 1245 от 03.12.2026",
    "1 — | Молоко 3,2% 1 n wr 12 81,82 981,82 10% 1 080,00",   // «шт» латиницей, тысячи через пробел
    "2 |Сливки 33% 1 л шт 4 372.73 1 490.91 10% 1 640.00",     // «33%» — часть названия, не НДС
    "3 [Сыр Пармезан [25 [1636.36 4 090.91 4 500.00",           // запятая в «2,5» потерялась
    "4 |Mасло сливочное 82,5% кг 3 818,18 2 454,55 10% 2 700,00", // латинская «M»
    "5 | Каша без чисел шт 2 мусор",
    "Итого 9 018,19 9 920,00",
  ].join("\n");
  const d = inv.invoiceFromText(text);
  assert.strictEqual(d.supplier.inn, "7701234567");
  assert.strictEqual(d.supplier.name, "ООО Молочный край");
  // УПД: в шапке — дата постановления № 1137, а не документа.
  const upd = inv.invoiceFromText("Приложение № 1 к постановлению Правительства от 26.12.2011 № 1137\nУниверсальный передаточный документ № 77 от 03.12.2026\nГрузоотправитель и его адрес: ООО Склад\nПродавец: ООО «Ромашка»");
  assert.deepStrictEqual([upd.supplier.name, upd.number, upd.date], ["ООО Ромашка", "77", "03.12.2026"]);
  assert.strictEqual(d.number, "1245");
  assert.strictEqual(d.date, "03.12.2026");
  assert.strictEqual(d.lines.length, 4, JSON.stringify(d.lines));
  assert.deepStrictEqual(d.lines.map((l) => [l.qty, l.price, l.sum]), [[12, 90, 1080], [4, 410, 1640], [2.5, 1800, 4500], [3, 900, 2700]]);
  assert.strictEqual(d.lines[0].unitLabel, "шт");
  assert.strictEqual(d.lines[0].name, "Молоко 3,2% 1 n");
  assert.strictEqual(d.lines[1].name, "Сливки 33% 1 л", "проценты в названии остаются");
  assert.strictEqual(d.lines[1].vat, "10%");
  assert.strictEqual(d.lines[3].name, "Масло сливочное 82,5%", "латинские двойники → русские буквы");
  // Через invoiceFromAi — тот же вид, что у ИИ (единица в unitLabel).
  const doc = invoiceFromAi(inv.asAiShape(d));
  assert.strictEqual(doc.lines[3].unitLabel, "кг");
  assert.strictEqual(doc.total, 9920);
  // Число, где «кол-во × цена» не сходится с суммой, не берём (лучше вручную, чем неверно).
  assert.strictEqual(inv.parseRow("Сахар кг 5 70 999"), null);
  // Количество не прочиталось или прочиталось мусором — из цены и сумм с НДС.
  assert.deepStrictEqual([inv.parseRow("|1 |Molоко 3.2% 1 л wr [81.82 981.82 1 080.00")].map((r) => [r.qty, r.price]), [[12, 90]]);
  assert.deepStrictEqual([inv.parseRow("Сыр Пармезан «125 ___ [1636.36 4 090.91 4 500.00")].map((r) => [r.qty, r.price]), [[2.5, 1800]]);
  assert.strictEqual(inv.parseRow("Сливки 33% 1 wr 137273 о 19091 = 10 640"), null, "мусор без ставки НДС — не строка");
  // Слово латиницей среди русских: так читаются «л» (n) и «к» (x).
  assert.strictEqual(ocr.fixLine("1 Monoxo 3,2% и Macno сливочное"), "1 Молоко 3,2% и Масло сливочное");
  assert.strictEqual(ocr.fixLine("Сок Coca Cola 0,5 л"), "Сок Coca Cola 0,5 л", "настоящие латинские названия не трогаем");
  n++;
}

// ---------- 2. Меню: разделы, цена в конце, выход, описание, цена строкой ниже
{
  const items = menu.menuFromText([
    "ЗАВТРАКИ",
    "Сырники со сметаной 180 г ........ 390 ₽",
    "творог, сметана, ягоды",
    "Омлет с ветчиной 250/30 450",
    "Салаты",
    "Цезарь с курицей",
    "520",
    "Греческий 240 г — 430 р.",
    "НАПИТКИ",
    "Капучино 0,3 л 240",
    "Лимонад домашний 1 л 1 290",
  ].join("\n"));
  assert.deepStrictEqual(items.map((i) => [i.category, i.name, i.price, i.weight]), [
    ["Завтраки", "Сырники со сметаной", 390, "180 г"],
    ["Завтраки", "Омлет с ветчиной", 450, "250/30 г"],
    ["Салаты", "Цезарь с курицей", 520, ""],
    ["Салаты", "Греческий", 430, "240 г"],
    ["Напитки", "Капучино", 240, "0,3 л"],
    ["Напитки", "Лимонад домашний", 1290, "1 л"],
  ]);
  assert.strictEqual(items[0].description, "творог, сметана, ягоды");
  n++;
}

// ---------- 3. Банки: марка с опечаткой, известный вкус, «с ароматом», предупреждение
{
  let r = tob.cansFromText(["SLACK BURN\nСупер кислый\nтабак для кальяна с ароматом «Лимон»"]);
  assert.deepStrictEqual(r.brands, ["Black Burn"], "Burn внутри Black Burn — не вторая марка");
  assert.deepStrictEqual(r.items, [{ brand: "Black Burn", name: "Супер кислый", flavors: ["лимон"], strength: "" }]);
  r = tob.cansFromText(["DARKSIDE\nSUPERNOVA\nCORE", "MUSTHAVE\nс ароматом «Пинкман»\nСЛЕПОТА"]);
  assert.deepStrictEqual(r.items.map((i) => [i.brand, i.name]), [["Darkside", "Supernova"], ["Musthave", "Pinkman"]]);
  r = tob.cansFromText(["МУЧИТЕЛЬНАЯ СМЕРТЬ\nИМПОТЕНЦИЯ"]);
  assert.strictEqual(r.items.length, 0, "предупреждения о вреде — не банки");
  n++;
}

// ---------- 4. План зала: номера столов и подписи по местам слов
{
  const words = [
    { text: "1", conf: 90, x: 100, y: 100, w: 20, h: 30 },
    { text: "2", conf: 90, x: 400, y: 100, w: 20, h: 30 },
    { text: "Стол", conf: 90, x: 100, y: 400, w: 60, h: 30 },
    { text: "12", conf: 90, x: 170, y: 400, w: 30, h: 30 },
    { text: "3500", conf: 90, x: 600, y: 600, w: 60, h: 30 }, // размер на чертеже
    { text: "Bap", conf: 90, x: 700, y: 100, w: 50, h: 30 },
    { text: "7", conf: 10, x: 800, y: 800, w: 20, h: 30 },   // неуверенно — не стол
  ];
  const raw = hall.planFromWords({ words, width: 1000, height: 1000 });
  assert.deepStrictEqual(raw.zones[0].tables.map((t) => t.name), ["1", "2", "12"]);
  assert.deepStrictEqual(raw.zones[0].labels.map((l) => l.text), ["Бар"]);
  const plan = planFromAi(raw, 1);
  assert.strictEqual(plan.zones[0].name, "Основной зал");
  assert.strictEqual(plan.zones[0].tables.length, 3);
  n++;
}

// ---------- 5. Размер картинки по заголовку (запасной движок)
{
  const png = fs.readFileSync(path.join(__dirname, "test-fixtures/ocr/hall.png"));
  assert.deepStrictEqual(ocr.imageSize(png), { width: 1000, height: 640 });
  const jpg = fs.readFileSync(path.join(__dirname, "test-fixtures/ocr/invoice.jpg"));
  const s = ocr.imageSize(jpg);
  assert.ok(s.width > 500 && s.height > 300, JSON.stringify(s));
  n++;
}

// ---------- 5а. Вредный снимок: маленький файл, огромная картинка; не картинка вовсе
async function badImages() {
  const { safeImage } = require("./image-guard");
  const zlib = require("zlib");
  const png = (w, h) => {
    const chunk = (type, data) => {
      const body = Buffer.concat([Buffer.from(type, "latin1"), data]);
      const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
      const crc = Buffer.alloc(4); crc.writeUInt32BE(zlib.crc32 ? zlib.crc32(body) : 0);
      return Buffer.concat([len, body, crc]);
    };
    const head = Buffer.alloc(13); head.writeUInt32BE(w, 0); head.writeUInt32BE(h, 4); head[8] = 8; head[9] = 0;
    return Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", head), chunk("IDAT", zlib.deflateSync(Buffer.alloc((w + 1) * h))), chunk("IEND", Buffer.alloc(0))]);
  };
  const bomb = png(12000, 12000);
  assert.ok(bomb.length < 400000, "файл маленький");
  assert.strictEqual(safeImage(bomb), null);
  assert.ok(safeImage(png(4000, 3000)), "снимок телефона — можно");
  const webp = Buffer.alloc(40); webp.write("RIFF", 0, "latin1"); webp.write("WEBPVP8X", 8, "latin1"); webp.writeUIntLE(20000 - 1, 24, 3); webp.writeUIntLE(20000 - 1, 27, 3);
  assert.deepStrictEqual(ocr.imageSize(webp), { width: 20000, height: 20000 });
  const strange = ['<svg xmlns="http://www.w3.org/2000/svg"><image href="text:/etc/passwd"/></svg>', "push graphic-context\nimage over 0,0 0,0 '/etc/passwd'\npop graphic-context", "%PDF-1.4 ...............................", "", "GIF89a..........................."];
  for (const b of [bomb, webp, ...strange.map((x) => Buffer.from(x))]) {
    assert.strictEqual(safeImage(b), null);
    const st = await ocr.available();
    if (!st.ok) continue;
    const t = Date.now();
    assert.deepStrictEqual(await ocr.readTexts(b), []);
    assert.deepStrictEqual((await ocr.readWords(b)).words, []);
    assert.strictEqual(await ocr.turnAndCut(b), null);
    assert.strictEqual(await require("./support-ocr").recognize(b), "");
    assert.ok(Date.now() - t < 1000, "вредный снимок даже не открываем");
  }
  n++;
}

// ---------- 6. Настоящие снимки (если есть распознавание)
async function realImages() {
  await badImages();
  const st = await ocr.available();
  if (!st.ok) { console.log("ocr: распознавания на машине нет — снимки пропущены"); return; }
  const b64 = (f) => fs.readFileSync(path.join(__dirname, "test-fixtures/ocr", f)).toString("base64");
  const d = await inv.readPages([{ data: b64("invoice.jpg") }]);
  assert.strictEqual(d.via, "ocr");
  assert.ok(d.lines.length >= 3, `накладная с телефона: ${d.lines.length} строк`);
  assert.ok(d.lines.some((l) => l.qty === 2.5 && l.price === 1800), "Пармезан 2,5 кг × 1800");
  const items = await menu.readPage({ data: b64("menu.png") });
  assert.ok(items.length >= 6, `меню: ${items.length} позиций`);
  assert.ok(items.some((i) => /Цезарь/.test(i.name) && i.price === 520));
  const cans = await tob.readPages([{ data: b64("can.png") }]);
  assert.ok(cans.some((c) => c.brand === "Black Burn"), JSON.stringify(cans));
  const plan = await hall.readPlan({ data: b64("hall.png") });
  assert.ok(plan.zones[0].tables.length >= 6, `зал: ${plan.zones[0].tables.length} столов`);
  n++;
}

// ---------- 7. Обработчики: текст PDF без ИИ, без ИИ — распознавание
async function handlers() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ocr-h-"));
  Object.assign(process.env, {
    PORT: "8098", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_AUTO_MIGRATE: "0",
    DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
    TELEGRAM_SECRET_KEY: "test-secret-key-for-ocr-handlers-0123456789",
  });
  const server = require("./server.js");
  await new Promise((r) => setTimeout(r, 300));
  const post = async (p, body, token) => {
    const r = await fetch(`http://127.0.0.1:8098${p}`, { method: "POST", headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
    return { status: r.status, json: await r.json().catch(() => ({})) };
  };
  const call = (fn, token, body, opts) => new Promise((resolve, reject) => {
    const req = new PassThrough();
    req.headers = { authorization: `Bearer ${token}`, "content-type": "application/json" };
    req.method = "POST";
    const res = { statusCode: 0, headers: {}, writeHead(c, h) { this.statusCode = c; Object.assign(this.headers, h || {}); }, setHeader() {}, end(b) { resolve({ status: this.statusCode, json: JSON.parse(String(b || "{}")) }); } };
    fn(req, res, opts).catch((e) => (e && e.status ? resolve({ status: e.status, json: { error: e.message } }) : reject(e)));
    req.end(JSON.stringify(body));
  });
  const owner = (await post("/auth/signup", { email: "owner-ocr@test.ru", password: "secret123" })).json;
  const stranger = (await post("/auth/signup", { email: "other-ocr@test.ru", password: "secret123" })).json;
  const db = server.localDataStore();
  await db.collection("tenants").doc("ocr1").set({ name: "Кафе", status: "active" });
  await db.collection("tenantMembers").doc(`ocr1_${owner.uid}`).set({ tenantId: "ocr1", userId: owner.uid, role: "owner", status: "active" });

  // Текст PDF накладной — без ИИ (ИИ не подключён).
  const pdfText = "ООО «Поставщик» ИНН 7701234567\nНакладная № 77 от 01.12.2026\n1 Молоко 3,2% шт 12 81,82 981,82 10% 1 080,00";
  let r = await post("/invoiceImportAi", { tenantId: "ocr1", text: pdfText }, owner.idToken);
  assert.strictEqual(r.status, 200, JSON.stringify(r.json));
  assert.strictEqual(r.json.doc.via, "text");
  assert.strictEqual(r.json.doc.lines[0].price, 90);
  r = await post("/invoiceImportAi", { tenantId: "ocr1", text: pdfText }, stranger.idToken);
  assert.strictEqual(r.status, 403, "чужое заведение — нельзя и текстом");
  r = await post("/invoiceImportAi", { tenantId: "ocr1", text: "x".repeat(200001) }, owner.idToken);
  assert.strictEqual(r.status, 413);
  r = await post("/invoiceImportAi", { tenantId: "ocr1", text: "просто письмо без строк" }, owner.idToken);
  assert.strictEqual(r.status, 422);
  // Текст PDF меню.
  r = await post("/menuImportAi", { tenantId: "ocr1", text: "САЛАТЫ\nЦезарь с курицей 240 г 520 ₽\nГреческий 430" }, owner.idToken);
  assert.strictEqual(r.status, 200, JSON.stringify(r.json));
  assert.strictEqual(r.json.via, "text");
  assert.deepStrictEqual(r.json.rows[1], ["Салаты", "Цезарь с курицей", "520", "", "240 г"]);

  const st = await ocr.available();
  const noVendor = { vendorOf: async () => null, complete: async () => { throw new Error("не должен звать ИИ"); } };
  const b64 = (f) => fs.readFileSync(path.join(__dirname, "test-fixtures/ocr", f)).toString("base64");
  if (st.ok) {
    // Без ИИ — снимок читает распознавание.
    r = await call(server.handleInvoiceImportAi, owner.idToken, { tenantId: "ocr1", pages: [{ mediaType: "image/jpeg", data: b64("invoice.jpg") }] }, noVendor);
    assert.strictEqual(r.status, 200, JSON.stringify(r.json));
    assert.strictEqual(r.json.doc.via, "ocr");
    // ИИ подключён, но упал — тоже распознавание.
    const broken = { vendorOf: async () => ({ apiKey: "k" }), complete: async () => { throw new Error("503"); } };
    r = await call(server.handleInvoiceImportAi, owner.idToken, { tenantId: "ocr1", pages: [{ mediaType: "image/jpeg", data: b64("invoice.jpg") }] }, broken);
    assert.strictEqual(r.status, 200, JSON.stringify(r.json));
    assert.strictEqual(r.json.doc.via, "ocr");
    r = await call(server.handleMenuImportAi, owner.idToken, { tenantId: "ocr1", pages: [{ mediaType: "image/png", data: b64("menu.png") }] }, noVendor);
    assert.strictEqual(r.status, 200, JSON.stringify(r.json));
    assert.strictEqual(r.json.via, "ocr");
    assert.ok(r.json.rows.length >= 7);
  }
  // Распознавания нет и ИИ нет — понятный 412 (с подсказкой ввести вручную).
  process.env.ZAL_OCR = "0";
  r = await call(server.handleInvoiceImportAi, owner.idToken, { tenantId: "ocr1", pages: [{ mediaType: "image/jpeg", data: b64("invoice.jpg") }] }, noVendor);
  assert.strictEqual(r.status, 412);
  assert.match(r.json.error, /вручную/);
  delete process.env.ZAL_OCR;
  n++;
  server.close();
}

(async () => {
  await realImages();
  await handlers();
  console.log(`ocr: ${n} групп проверок`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
