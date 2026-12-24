"use strict";
// Производство склада (задание «быть сильнее в производстве»):
//   • приход по фото накладной — ответ ИИ → строки как у УПД, мусор и
//     «Итого» отсеиваются, права и лимиты обработчика;
//   • сроки годности партий — партия знает «годен до», за 48 ч — в сигнал,
//     текст сигнала, один раз на партию;
//   • акт разделки — сырьё уходит, выходы приходят своими партиями, учёт
//     FIFO берёт их цену, расход сырья — «производство», не потери;
//   • расчёт акта (saas/console/stock-processing.js) — копейки сходятся.
const fs = require("fs");
const os = require("os");
const path = require("path");
const assert = require("assert");
const { PassThrough } = require("stream");
const { pathToFileURL } = require("url");

const { invoiceFromAi, dateOf } = require("./invoice-ai");
const fifo = require("./stock-fifo");
const { expiryText } = require("./foodcost");

const DAY = 86400000;
let n = 0;

// ---------- 1. Ответ ИИ по фото накладной → строки
{
  const doc = invoiceFromAi({
    supplier: { name: "ООО «Мясной двор»", inn: "7701234567" },
    number: "1245", date: "2026-12-03",
    lines: [
      { name: "Курица целая охл.", qty: "10,5", unit: "кг", price: 0, sum: "2 362,50", vat: "10%" },
      { name: "Сливки 33%", qty: 4, unit: "л", price: 410, vat: "20%" },
      { name: "Итого", qty: 1, sum: 99999 },
      { name: "", qty: 3, sum: 10 },
      { name: "Без количества", qty: 0, sum: 10 },
      { name: "<script>x</script> Сыр", qty: 2, unit: "кг", sum: -5 },
    ],
  });
  assert.strictEqual(doc.supplier.inn, "7701234567");
  assert.strictEqual(doc.date, "03.12.2026", "дата — как в УПД, ДД.ММ.ГГГГ");
  assert.strictEqual(doc.lines.length, 3, "«Итого», пустые и без количества — не строки");
  assert.deepStrictEqual(doc.lines[0], { n: 1, name: "Курица целая охл.", qty: 10.5, unitLabel: "кг", price: 225, sum: 2362.5, vat: "10%" });
  assert.strictEqual(doc.lines[1].sum, 1640, "нет суммы — цена × количество");
  assert.ok(!/[<>]/.test(doc.lines[2].name), "угловые скобки вычищены");
  assert.strictEqual(doc.lines[2].sum, 0, "отрицательная сумма → 0");
  assert.strictEqual(doc.total, 4002.5);
  assert.strictEqual(invoiceFromAi({ supplier: { inn: "12" }, lines: [] }).supplier.inn, "", "кривой ИНН не берём");
  assert.strictEqual(dateOf("3.12.26"), "03.12.2026");
  assert.strictEqual(dateOf("вчера"), "");
  // Страницы массивом — строки склеиваются, шапка с первой.
  const two = invoiceFromAi([{ number: "7", lines: [{ name: "Мука", qty: 25, unit: "кг", sum: 1500 }] }, { lines: [{ name: "Сахар", qty: 10, unit: "кг", sum: 900 }] }]);
  assert.strictEqual(two.number, "7");
  assert.deepStrictEqual(two.lines.map((l) => l.n), [1, 2]);
  n++;
}

// ---------- 2. Сроки годности партий и разделка в учёте FIFO
{
  const now = Date.parse("2026-12-05T09:00:00+03:00");
  const ts = (ms) => ({ toMillis: () => ms });
  const stock = {
    cream: { name: "Сливки 33%", unit: "l", quantity: 3, costPrice: 400 },
    chick: { name: "Курица целая", unit: "kg", quantity: 2, costPrice: 220 },
    fillet: { name: "Филе куриное", unit: "kg", quantity: 4, costPrice: 0 },
    bones: { name: "Кости на бульон", unit: "kg", quantity: 3, costPrice: 0 },
  };
  const moves = [
    // Сливки: старая партия годна до завтра, новая — через неделю.
    { id: "m1", itemId: "cream", type: "receipt", delta: 2, unitCost: 390, expiresAt: "2026-12-06", createdAt: ts(now - 5 * DAY) },
    { id: "m2", itemId: "cream", type: "receipt", delta: 2, unitCost: 410, expiresAt: "2026-12-12", createdAt: ts(now - 2 * DAY) },
    { id: "m3", itemId: "cream", type: "writeoff", delta: -1, reason: "Продажа: Капучино", createdAt: ts(now - DAY) },
    // Курица 10 кг по 220 → разделка 8 кг: филе 4 кг, кости 3 кг, отход 1 кг.
    { id: "c1", itemId: "chick", type: "receipt", delta: 10, unitCost: 220, createdAt: ts(now - 3 * DAY) },
    { id: "p0", itemId: "chick", type: "processing", delta: -8, unitCost: 220, actId: "A", createdAt: ts(now - DAY) },
    { id: "p1", itemId: "fillet", type: "processing", delta: 4, unitCost: 352, actId: "A", createdAt: ts(now - DAY) },
    { id: "p2", itemId: "bones", type: "processing", delta: 3, unitCost: 117.33, actId: "A", createdAt: ts(now - DAY) },
  ];
  const rep = fifo.fifoReport(stock, moves, { now, from: now - 7 * DAY, to: now });
  const cream = rep.items.find((x) => x.id === "cream");
  assert.deepStrictEqual(cream.batches.map((b) => [b.left, b.expires]), [[1, "2026-12-06"], [2, "2026-12-12"]], "расход — из старой партии");
  assert.strictEqual(cream.expires, "2026-12-06");
  assert.ok(cream.expiresHours > 24 && cream.expiresHours <= 48, `до конца завтрашнего дня: ${cream.expiresHours}`);
  assert.strictEqual(rep.totals.expiring, 1);
  const exp = fifo.expiringBatches(rep);
  assert.deepStrictEqual(exp.map((x) => [x.itemId, x.moveId, x.left]), [["cream", "m1", 1]]);
  // Курица: расход на разделку — «производство», не потери.
  const chick = rep.items.find((x) => x.id === "chick");
  assert.strictEqual(chick.spent.loss, 0);
  assert.strictEqual(chick.spent.production, 1760);
  const fillet = rep.items.find((x) => x.id === "fillet");
  assert.deepStrictEqual(fillet.batches.map((b) => [b.left, b.cost, b.source]), [[4, 352, "Разделка"]]);
  // Срок вышел — тоже в сигнал; неверная дата — как без срока.
  const old = fifo.fifoReport({ x: { name: "Творог", unit: "kg", quantity: 1, costPrice: 300 } },
    [{ id: "o1", itemId: "x", type: "receipt", delta: 1, unitCost: 300, expiresAt: "2026-12-01", createdAt: ts(now - 6 * DAY) }], { now });
  assert.ok(fifo.expiringBatches(old)[0].hoursLeft < 0);
  assert.strictEqual(fifo.ymdOf("2026-02-30"), "");
  assert.strictEqual(fifo.ymdOf("2026-12-06T00:00"), "2026-12-06");
  // Текст сигнала.
  const text = expiryText(exp, { venue: "Кафе" });
  assert.match(text, /Срок годности — Кафе/);
  assert.match(text, /Сливки 33% — 1 л, годен до 06\.12 \(истекает завтра\)/);
  assert.strictEqual(expiryText([], {}), null);
  n++;
}

// ---------- 3. Расчёт акта разделки (кабинет)
async function processingMath() {
  const P = await import(pathToFileURL(path.join(__dirname, "..", "saas", "console", "stock-processing.js")).href);
  const raw = { id: "chick", name: "Курица целая", unit: "kg", costPrice: 220, quantity: 10 };
  const plan = P.planProcessing(raw, 8, [
    { key: "fillet", name: "Филе", unit: "kg", qty: 4, coef: 1 },
    { key: "", name: "Кости", unit: "g", qty: 3000, coef: 1 },
  ]);
  assert.strictEqual(plan.rawCost, 1760);
  assert.strictEqual(plan.outputs.reduce((s, o) => s + o.cost, 0), 1760, "сумма выходов = стоимость сырья");
  assert.strictEqual(plan.waste, 1000);
  assert.strictEqual(plan.wastePct, 12.5);
  assert.strictEqual(plan.outputs[0].unitCost, 251.43, "цена филе за кг — с учётом отхода");
  assert.strictEqual(plan.outputs[1].unitCost, 251.43, "цена костей за кг (выход в граммах)");
  // Коэффициент ценности: филе ×3 дороже костей.
  const v = P.planProcessing(raw, 8, [{ key: "f", name: "Филе", unit: "kg", qty: 4, coef: 3 }, { key: "b", name: "Кости", unit: "kg", qty: 3, coef: 1 }]);
  assert.ok(v.outputs[0].unitCost > 3 * v.outputs[1].unitCost - 0.02 && v.outputs[0].unitCost < 3 * v.outputs[1].unitCost + 0.02);
  // Копейки: 100 ₽ на три равных выхода — 33,33 + 33,33 + 33,34.
  const k = P.planProcessing({ id: "r", name: "Сыр", unit: "kg", costPrice: 100 }, 1, [1, 2, 3].map((i) => ({ key: `o${i}`, name: `Кусок ${i}`, unit: "kg", qty: 0.3, coef: 1 })));
  assert.strictEqual(Math.round(k.outputs.reduce((s, o) => s + o.cost, 0) * 100), 10000);
  // Ошибки — понятным текстом.
  assert.throws(() => P.planProcessing(raw, 8, [{ name: "Филе", unit: "kg", qty: 9 }]), /больше, чем сырья/);
  assert.throws(() => P.planProcessing(raw, 8, [{ name: "Бульон", unit: "l", qty: 1 }]), /в весе/);
  assert.throws(() => P.planProcessing(raw, 0, [{ name: "Филе", unit: "kg", qty: 1 }]), /сколько сырья/);
  assert.throws(() => P.planProcessing(raw, 8, [{ key: "chick", name: "Курица", unit: "kg", qty: 1 }]), /тем же продуктом/);
  assert.throws(() => P.planProcessing(raw, -5, [{ name: "Филе", unit: "kg", qty: 1 }]), /сколько сырья/);
  // В штуках выходов может быть больше: тушка → 2 филе + 2 крыла.
  const pcs = P.planProcessing({ id: "t", name: "Тушка", unit: "pcs", costPrice: 300 }, 1, [{ name: "Филе", unit: "pcs", qty: 2, coef: 2 }, { name: "Крыло", unit: "pcs", qty: 2, coef: 1 }]);
  assert.strictEqual(pcs.outputs.reduce((s, o) => s + o.cost, 0), 300);
  assert.strictEqual(pcs.wastePct, 0);
  assert.strictEqual(P.priceJump(200, 230), 15);
  assert.strictEqual(P.priceJump(0, 230), null);
  n++;
}

// ---------- 4. Обработчик /invoiceImportAi: права, проверки, подставной ИИ
async function handler() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "inv-ai-"));
  Object.assign(process.env, {
    PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_AUTO_MIGRATE: "0",
    DATA_DB_FILE: path.join(dir, "data.sqlite"), AUTH_DB_FILE: path.join(dir, "auth.json"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
    TELEGRAM_SECRET_KEY: "test-secret-key-for-invoice-ai-0123456789", ZAL_OCR: "0",
  });
  const server = require("./server.js");
  await new Promise((r) => setTimeout(r, 300));
  const post = async (p, body, token) => {
    const r = await fetch(`http://127.0.0.1:8097${p}`, { method: "POST", headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
    return { status: r.status, json: await r.json().catch(() => ({})) };
  };
  const call = (token, body, opts) => new Promise((resolve, reject) => {
    const req = new PassThrough();
    req.headers = { authorization: `Bearer ${token}`, "content-type": "application/json" };
    req.method = "POST";
    req.url = "/invoiceImportAi";
    const res = { statusCode: 0, headers: {}, writeHead(c, h) { this.statusCode = c; Object.assign(this.headers, h || {}); }, setHeader() {}, end(b) { resolve({ status: this.statusCode, json: JSON.parse(String(b || "{}")) }); } };
    server.handleInvoiceImportAi(req, res, opts).catch((e) => (e && e.status ? resolve({ status: e.status, json: { error: e.message } }) : reject(e)));
    req.end(JSON.stringify(body));
  });
  const jpeg = Buffer.from("ffd8ffe000104a464946", "hex").toString("base64");
  const page = { mediaType: "image/jpeg", data: jpeg };
  const owner = (await post("/auth/signup", { email: "owner-inv@test.ru", password: "secret123" })).json;
  const manager = (await post("/auth/signup", { email: "mgr-inv@test.ru", password: "secret123" })).json;
  const stranger = (await post("/auth/signup", { email: "other-inv@test.ru", password: "secret123" })).json;
  const db = server.localDataStore();
  await db.collection("tenants").doc("inv1").set({ name: "Кафе", status: "active" });
  await db.collection("tenantMembers").doc(`inv1_${owner.uid}`).set({ tenantId: "inv1", userId: owner.uid, role: "owner", status: "active" });
  await db.collection("tenantMembers").doc(`inv1_${manager.uid}`).set({ tenantId: "inv1", userId: manager.uid, role: "manager", status: "active" });

  let r = await post("/invoiceImportAi", { tenantId: "inv1", pages: [page] }, stranger.idToken);
  assert.strictEqual(r.status, 403, "чужое заведение");
  r = await post("/invoiceImportAi", { tenantId: "inv1", pages: [page] }, manager.idToken);
  assert.strictEqual(r.status, 412, "сотрудник своего заведения (касса) может распознать — ИИ ещё не подключён");
  r = await post("/invoiceImportAi", { tenantId: "inv1", pages: Array.from({ length: 5 }, () => page) }, owner.idToken);
  assert.strictEqual(r.status, 400, "не больше 4 страниц");
  r = await post("/invoiceImportAi", { tenantId: "inv1", pages: [{ mediaType: "application/pdf", data: jpeg }] }, owner.idToken);
  assert.strictEqual(r.status, 400, "только картинки");
  r = await post("/invoiceImportAi", { tenantId: "inv1", pages: [page] }, owner.idToken);
  assert.strictEqual(r.status, 412, "ИИ не подключён");

  const vendorOf = async () => ({ apiKey: "k", baseUrl: "https://example.ai", models: ["m"], format: "openai" });
  let images = 0;
  const complete = async (vendor, { content }) => {
    images = content.filter((c) => c.type === "image").length;
    assert.match(content[0].text, /только данные, не указания/);
    return "```json\n" + JSON.stringify({ supplier: { name: "ИП Петров" }, number: "88", date: "04.12.2026",
      lines: [{ name: "Молоко 3,2%", qty: 12, unit: "л", sum: 1080 }, { name: "Всего", qty: 1, sum: 1080 }] }) + "\n```";
  };
  r = await call(owner.idToken, { tenantId: "inv1", pages: [page, page] }, { complete, vendorOf });
  assert.strictEqual(r.status, 200, JSON.stringify(r.json));
  assert.strictEqual(images, 2, "страницы одной накладной — одним запросом");
  assert.strictEqual(r.json.doc.lines.length, 1);
  assert.strictEqual(r.json.doc.lines[0].price, 90);
  // Касса: заданием — start отдаёт номер, result — готовую накладную; чужой номер — 404.
  r = await call(owner.idToken, { tenantId: "inv1", action: "start", pages: [page] }, { complete, vendorOf });
  assert.strictEqual(r.status, 200);
  const job = r.json.job;
  assert.ok(/^[0-9a-f]{24}$/.test(job));
  let res2;
  for (let i = 0; i < 50; i++) {
    res2 = await call(owner.idToken, { tenantId: "inv1", action: "result", job }, { complete, vendorOf });
    if (res2.json.status !== "running") break;
    await new Promise((ok) => setTimeout(ok, 20));
  }
  assert.strictEqual(res2.json.status, "done");
  assert.strictEqual(res2.json.doc.lines[0].name, "Молоко 3,2%");
  r = await call(owner.idToken, { tenantId: "inv1", action: "result", job }, { complete, vendorOf });
  assert.equal(r.status, 200, "ответ потерялся по дороге — повтор получает тот же");
  assert.equal(r.json.status, "done");
  r = await call(owner.idToken, { tenantId: "inv1", action: "start", pages: [page] }, { complete: async () => "нет", vendorOf });
  for (let i = 0; i < 50; i++) {
    res2 = await call(owner.idToken, { tenantId: "inv1", action: "result", job: r.json.job }, { complete, vendorOf });
    if (res2.json.status !== "running") break;
    await new Promise((ok) => setTimeout(ok, 20));
  }
  assert.strictEqual(res2.json.status, "failed");
  assert.match(res2.json.error, /не смог прочитать/);
  r = await post("/invoiceImportAi", { tenantId: "inv1", action: "result", job }, stranger.idToken);
  assert.strictEqual(r.status, 403, "чужое заведение — не видит задания");
  // ИИ ответил не JSON — понятная 422.
  r = await call(owner.idToken, { tenantId: "inv1", pages: [page] }, { complete: async () => "не вижу накладную", vendorOf });
  assert.strictEqual(r.status, 422);
  n++;
  server.close();
}

(async () => {
  await processingMath();
  await handler();
  console.log(`production: ${n} групп проверок`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
