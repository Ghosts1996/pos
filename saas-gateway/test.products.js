"use strict";
// Подсказка товара по коду (products.js): сеть, общие названия, открытая база,
// ничего лишнего о других заведениях, права.
const assert = require("assert/strict");
const fs = require("fs"), os = require("os"), path = require("path"), zlib = require("zlib");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const { createProducts, checkDigitOk, keyOf, categoryOf } = require("./products");

const ean = (d) => d + [..."0123456789"].find((c) => checkDigitOk(d + c));
const COLA = ean("460700912345"), JUICE = ean("460711122233"), BASE = ean("460722233344"), OWN = "2000123";
const store = createLocalDb({ admin });
const T = (t) => store.collection("tenants").doc(t);
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "goods-"));
const baseFile = path.join(dir, "b.tsv.gz");
fs.writeFileSync(baseFile, zlib.gzipSync(`${BASE}\tСок томатный «Сад» 1 л\tНапитки`));
const roles = { a: "employee", x: "guest" };
let clock = 1e12;
const api = createProducts({
  db: () => store, HttpError, baseFile, now: () => clock,
  verifyAuth: async (r) => ({ uid: r.uid }), parseJsonBody: async (r) => r.body, sendJson: (res, code, j) => { res.code = code; res.body = j; },
  requireTenantRole: async (tid, uid, list) => { if (!list.includes(roles[uid])) throw new HttpError(403, "нет прав"); },
  scrubText: (s) => s.replace(/\+7\d+/g, "…"),
});
const ask = async (tenantId, codes, uid = "a") => { const res = {}; await api.handle({ uid, body: { tenantId, codes } }, res); return res.body.items; };
const put = (t, id, d) => T(t).collection("inventoryItems").doc(id).set({ unit: "pcs", quantity: 7, costPrice: 55, ...d });

(async () => {
  for (const [id, d] of [["me", { chainId: "c" }], ["me2", { chainId: "c" }], ["v1", {}], ["v2", {}], ["v3", {}], ["demo", { demo: true }], ["gone", { status: "deleted" }]]) await T(id).set(d);
  const k = keyOf(COLA), j = keyOf(JUICE);
  assert.equal(k.length, 14);

  // Открытая база и короб с тем же товаром.
  const b = await ask("v1", [BASE, "ерунда", ""]);
  assert.deepEqual(b[keyOf(BASE)], { name: "Сок томатный «Сад» 1 л", category: "Напитки", unit: "pcs", from: "base" });
  assert.equal(Object.keys(b).length, 1);
  const box = keyOf(ean("1" + keyOf(BASE).slice(1, 13)));
  assert.equal((await ask("v1", [box]))[box].box, true);

  // Название одного чужого заведения (или демо, удалённого) не показываем…
  await put("v1", "i", { name: "Кола у Иваныча", codes: [k] });
  await put("demo", "i", { name: "Кола у Иваныча", codes: [k] });
  await put("gone", "i", { name: "Кола у Иваныча", codes: [k] });
  clock += 7 * 3600e3;
  assert.deepEqual(await ask("v3", [COLA]), {});
  // …а когда двое независимо назвали одинаково — можно, без цен и остатков.
  await put("v2", "i", { name: "кола у иваныча", gtin: COLA, category: "Напитки" });
  clock += 7 * 3600e3;
  const c = (await ask("v3", [COLA]))[k];
  assert.equal(c.name.toLowerCase(), "кола у иваныча");
  assert.deepEqual(Object.keys(c).sort(), ["category", "from", "name", "unit"]);
  // Две точки одной сети — это одно заведение, а не двое.
  await put("me", "z", { name: "Сок свой", codes: [j] });
  await put("me2", "z", { name: "Сок свой", codes: [j], codeQty: { [j]: 1.5 }, unit: "l" });
  clock += 7 * 3600e3;
  assert.deepEqual(await ask("v3", [JUICE]), {});
  // Своей сети — и единица, и сколько в упаковке.
  assert.deepEqual((await ask("me", [JUICE]))[j], { name: "Сок свой", category: "", unit: "l", pack: 1.5, from: "chain" });
  // Внутренние коды весов у каждого свои.
  await put("v1", "w", { name: "Сыр", codes: [OWN] });
  await put("v2", "w", { name: "Сыр", codes: [OWN] });
  clock += 7 * 3600e3;
  assert.deepEqual(await ask("v3", [OWN]), {});

  await assert.rejects(() => ask("v3", [COLA], "x"), /нет прав/);
  await assert.rejects(() => ask("../v3", [COLA]), /заведение/);
  assert.deepEqual(await ask("v3", "не массив"), {});
  assert.equal(categoryOf("Пиво светлое 0,5"), "Пиво");
  assert.equal(categoryOf("Масло сливочное"), "Молочное");
  // Файл базы в поставке читается.
  const real = "\n" + zlib.gunzipSync(fs.readFileSync(path.join(__dirname, "goods-base.tsv.gz"))).toString("utf8");
  assert.ok(real.split("\n").length > 10000);
  console.log("products: ok");
})().catch((e) => { console.error(e); process.exit(1); });
