"use strict";
// «Барная полка»: разбор ответа ИИ, задания scanStart/scanResult, путь без ИИ.
const assert = require("assert");
const { createBar, itemsFromAi, KINDS } = require("./bar");

class HttpError extends Error { constructor(status, message) { super(message); this.status = status; } }
const tests = [];
const test = (name, fn) => tests.push([name, fn]);
const page = { mediaType: "image/jpeg", data: Buffer.from("картинка").toString("base64") };
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

function bar({ vendor = { id: "v" }, answer = "", ocrText = null, fail = false } = {}) {
  return createBar({
    HttpError,
    aiVendor: async () => vendor,
    aiComplete: async () => { if (fail) throw new Error("провайдер занят"); return answer; },
    extractJson: (t) => JSON.parse(t),
    ocr: ocrText === null ? null : { readTexts: async () => [{ text: ocrText }], fixLine: (l) => l },
  });
}

test("ответ ИИ: только известные виды, без мусора и повторов, объём в рамках", () => {
  const items = itemsFromAi({ items: [
    { name: "Beefeater London Dry", brand: "Beefeater", kind: "gin", volumeMl: 700 },
    { name: "Beefeater London Dry", brand: "Beefeater", kind: "gin" },
    { name: "Martini Rosso <script>", kind: "vermouth_sweet", volumeMl: 999999 },
    { name: "Что-то", kind: "плутоний" },
    { name: "x", kind: "gin" },
    null,
  ] });
  assert.strictEqual(items.length, 3);
  assert.deepStrictEqual(items[0], { name: "Beefeater London Dry", brand: "Beefeater", kind: "gin", style: "", volumeMl: 700 });
  assert.ok(!items[1].name.includes("<"), "угловые скобки вырезаны");
  assert.strictEqual(items[1].volumeMl, undefined, "огромный объём не принимаем");
  assert.strictEqual(items[2].kind, "", "неизвестный вид — пусто, касса определит сама");
  assert.ok(KINDS.has("sparkling") && KINDS.has("wine_red_full"));
});

test("задание: scanStart → running → done с бутылками", async () => {
  const b = bar({ answer: JSON.stringify({ items: [{ name: "Aperol", kind: "aperol" }] }) });
  const { job } = b.scanStart("t1", { pages: [page] });
  assert.ok(job);
  await wait(5);
  const r = b.scanResult("t1", { job });
  assert.strictEqual(r.status, "done");
  assert.strictEqual(r.items[0].kind, "aperol");
  assert.deepEqual(b.scanResult("t1", { job }), r, "ответ потерялся по дороге — второй запрос получает тот же");
});

test("чужое заведение не видит задание", async () => {
  const b = bar({ answer: JSON.stringify({ items: [{ name: "Aperol", kind: "aperol" }] }) });
  const { job } = b.scanStart("t1", { pages: [page] });
  await wait(5);
  assert.throws(() => b.scanResult("t2", { job }), /не найден/);
});

test("без ИИ — строки этикеток для кассы; ИИ упал — тоже", async () => {
  const noAi = bar({ vendor: null, ocrText: "BEEFEATER\nLONDON DRY GIN\n40%" });
  const r = await noAi.scan("t1", { pages: [page] });
  assert.strictEqual(r.via, "ocr");
  assert.ok(r.lines.includes("LONDON DRY GIN"));
  const failed = bar({ fail: true, ocrText: "Aperol Aperitivo" });
  const r2 = await failed.scan("t1", { pages: [page] });
  assert.strictEqual(r2.via, "ocr");
  const nothing = bar({ vendor: null });
  await assert.rejects(nothing.scan("t1", { pages: [page] }), /добавьте бутылки вручную/);
});

test("проверки снимка: тип, размер, число, лимит в час", async () => {
  const b = bar({ answer: "{\"items\":[]}" });
  await assert.rejects(b.scan("t1", { pages: [{ mediaType: "text/html", data: "QQ==" }] }), /JPEG/);
  await assert.rejects(b.scan("t1", { pages: [{ mediaType: "image/jpeg", data: "A".repeat(970000) }] }), /0,9 МБ/);
  await assert.rejects(b.scan("t1", { pages: [page, page, page, page, page] }), /4 снимков/);
  const lim = createBar({ HttpError, aiVendor: async () => null, ocr: { readTexts: async () => [{ text: "Gin" }] },
    limiter: new Map([["bar:t9", { count: 60, resetAt: Date.now() + 1000 }]]) });
  await assert.rejects(lim.scan("t9", { pages: [page] }), /60 снимков/);
});

test("не больше трёх заданий заведения разом", () => {
  const b = createBar({ HttpError, aiVendor: () => new Promise(() => {}), ocr: null });
  for (let i = 0; i < 3; i++) b.scanStart("t1", { pages: [page] });
  assert.throws(() => b.scanStart("t1", { pages: [page] }), /три снимка/);
});

(async () => {
  let ok = 0;
  for (const [name, fn] of tests) {
    try { await fn(); ok++; } catch (e) { console.error(`✗ ${name}\n  ${e.stack || e}`); }
  }
  console.log(`bar: ${ok} из ${tests.length} проверок`);
  if (ok !== tests.length) process.exit(1);
  process.exit(0);
})();
