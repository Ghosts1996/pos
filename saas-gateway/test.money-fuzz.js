"use strict";
// Деньги до копейки на случайных чеках: сервер (guest-pay), кабинет
// (console.js), выгрузка бухгалтеру, веб-версия гостя и касса
// (test/money_fuzz_test.dart) считают одни и те же чеки и получают одни и те
// же суммы. Чеки не лежат файлом: обе стороны строят их одним генератором из
// одного числа (seed), а сверяются контрольные суммы по тысячам чеков
// (test-fixtures/money-fuzz.json). MONEY_FUZZ=100000 — большой прогон,
// MONEY_FUZZ_WRITE=1 — переписать контрольные суммы.
const fs = require("fs");
const path = require("path");
const assert = require("assert/strict");
const { sessionBill } = require("./guest-pay");

const ROOT = path.join(__dirname, "..");
const read = (p) => fs.readFileSync(path.join(ROOT, p), "utf8");
const FIXTURE = path.join(__dirname, "test-fixtures", "money-fuzz.json");

// Генератор одинаков в Dart: x = x * 48271 mod (2^31 − 1) — точно в double.
function rng(seed) { let x = seed; return (n) => { x = (x * 48271) % 2147483647; return x % n; }; }
const NAMES = ["Латте", "Стейк Рибай", "Кальян «Дарк»", "Том Ям", "Чай", "Сигара", "Пицца", "Лимонад"];
const SPECIAL = ["zalpos_service", "zalpos_delivery", "zalpos_table_deposit"];
const DISCOUNTS = [0, 0, 0, 5, 7.5, 10, 12.35, 15, 20, 33.33, 50, 100, 150];
function check(r) {
  const lines = [];
  const count = 1 + r(9);
  for (let k = 0; k < count; k++) {
    const kind = r(10);
    let price, qty = 1 + r(6), id = `m${k}`, name = NAMES[r(NAMES.length)], noPromo = r(12) === 0;
    if (kind < 4) price = (1 + r(300)) * 10;
    else if (kind < 7) price = r(500000) / 100;
    else if (kind === 7) price = ((1 + r(5000)) * (1 + r(3000))) / 1000; // цена за кг × граммы — длинный хвост
    else if (kind === 8) { price = r(200000) / 100; qty = 1; id = SPECIAL[r(3)]; name = "Услуга"; }
    else { price = (1 + r(99)) + 0.99; qty = 1 + r(40); }
    lines.push({ menuItemId: id, name, price, qty, noPromo });
  }
  return { orderItems: lines, discountPercent: DISCOUNTS[r(DISCOUNTS.length)], exclude: r(4) !== 0 };
}

async function main() {
  const consoleBill = new Function(`${/const BILL_TOBACCO_RE = [^\n]+\nfunction sessionBill\([\s\S]*?\n}\n/.exec(read("saas/console/console.js"))[0]}; return sessionBill;`)();
  const app = read("saas/guest-web/app/app.js");
  const part = (re) => { const m = re.exec(app); assert.ok(m, `в app.js есть ${re}`); return m[0]; };
  const guest = new Function(`${part(/const TOBACCO_RE = [^\n]+\n/)}${part(/const lineSum = [\s\S]*?const promoLine = [\s\S]*?;\n/)}${part(/function sessionBill\(s\) \{[\s\S]*?\n}\n/)}
    return (s, ex) => { NO_PROMO_18 = ex; return sessionBill(s); };`)();
  const acc = await import(require("url").pathToFileURL(path.join(ROOT, "saas/console/accounting-export.js")).href);
  const total = Number(process.env.MONEY_FUZZ || 0);
  const saved = fs.existsSync(FIXTURE) ? JSON.parse(fs.readFileSync(FIXTURE, "utf8")) : { seed: 20261225, blocks: [] };
  const blocks = total ? Math.ceil(total / 1000) : Math.max(20, 0);
  const r = rng(saved.seed);
  const sums = [];
  const bad = [];
  for (let b = 0; b < blocks; b++) {
    let h = 0;
    for (let i = 0; i < 1000; i++) {
      const s = check(r);
      const v = [sessionBill(s, s.exclude), consoleBill(s, s.exclude), acc.checkTotal(s, s.exclude), guest(s, s.exclude)];
      if (v.some((x) => x !== v[0]) || !(v[0] >= 0) || Math.round(v[0] * 100) / 100 !== v[0]) bad.push({ n: b * 1000 + i, v, s });
      h = (h * 31 + Math.round(v[0] * 100)) % 2147483647;
    }
    sums.push(h);
  }
  assert.equal(bad.length, 0, `расхождений ${bad.length}: ${JSON.stringify(bad.slice(0, 2))}`);
  if (process.env.MONEY_FUZZ_WRITE) fs.writeFileSync(FIXTURE, `${JSON.stringify({ seed: saved.seed, blocks: sums })}\n`);
  else assert.deepEqual(sums.slice(0, saved.blocks.length), saved.blocks.slice(0, sums.length), "контрольные суммы те же, что у кассы");
  console.log(`money-fuzz: ${blocks * 1000} случайных чеков — сервер, кабинет, выгрузка и веб-версия гостя совпали до копейки`);
}
main().catch((e) => { console.error(e); process.exit(1); });
