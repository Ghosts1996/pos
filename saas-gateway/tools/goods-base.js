"use strict";
// База названий товаров по штрихкодам для подсказки «что это за товар»
// (products.js): из открытой выгрузки Open Food Facts (лицензия ODbL).
//
//   curl -L https://static.openfoodfacts.org/data/en.openfoodfacts.org.products.csv.gz \
//     | gunzip | node tools/goods-base.js goods-base.tsv.gz
//
// Берём товары, которые продают в России, со штрихкодом и внятным названием:
// строка «штрихкод (13 цифр) TAB название с брендом и объёмом TAB раздел».
const fs = require("fs");
const zlib = require("zlib");
const readline = require("readline");
const { checkDigitOk, categoryOf } = require("../products");

const clean = (s) => String(s || "").replace(/&quot;/g, '"').replace(/&amp;/g, "&").replace(/[\u0000-\u001f\u200b-\u200f\ufeff]|\p{Extended_Pictographic}/gu, " ").replace(/\s+/g, " ").replace(/^[\s"'«»„“.,;:*_-]+|[\s"'„“.,;:*_-]+$/g, "").trim();
const letters = (s) => (s.match(/[a-zа-яё]/gi) || []).length;
const loose = (s) => s.toLowerCase().replace(/ё/g, "е").replace(/[^a-zа-я0-9]/g, "");
const RUDE = /(хуй|хуе|хуё|пизд|бляд|ебан|ёбан|ебать|залуп|мудак)/i;

/** «0,33l», «330 ml», «33 cl» → «330 мл», «1 л». Набор и пустое — "". */
function sizeOf(q) {
  const m = String(q || "").toLowerCase().replace(/,/g, ".").match(/^\s*(\d+(?:\.\d+)?)\s*(мл|ml|lt|cl|кг|kg|гр|gr|л|l|г|g)(?![а-яёa-z])/);
  if (!m) return "";
  let v = Number(m[1]), u = { ml: "мл", "мл": "мл", l: "л", lt: "л", "л": "л", cl: "cl", g: "г", gr: "г", "г": "г", "гр": "г", kg: "кг", "кг": "кг" }[m[2]];
  if (u === "cl") { v *= 10; u = "мл"; }
  if ((u === "мл" || u === "г") && v >= 1000) { v /= 1000; u = u === "мл" ? "л" : "кг"; }
  if ((u === "л" || u === "кг") && v < 1) { v = Math.round(v * 1000); u = u === "л" ? "мл" : "г"; }
  return v > 0 && v < 100000 ? `${String(Math.round(v * 1000) / 1000).replace(".", ",")} ${u}` : "";
}

function nameOf(d) {
  let name = clean(d.product_name), generic = clean(d.generic_name);
  if (!/[а-яё]/i.test(name) && /[а-яё]/i.test(generic)) name = generic;
  if (letters(name) < 4 || !/[a-zа-яё]{3}/i.test(name) || /https?:|www\./i.test(name) || RUDE.test(name)) return "";
  if (name === name.toUpperCase() && letters(name) > 5) name = name.toLowerCase();
  name = name[0].toUpperCase() + name.slice(1);
  const brand = clean(String(d.brands || "").split(",")[0]);
  if (letters(brand) >= 2 && brand.length <= 24 && !/https?:|www\./i.test(brand) && !loose(name).includes(loose(brand))) name += ` ${brand}`;
  const size = sizeOf(d.quantity);
  if (size && !/\d\s*(мл|л|г|гр|кг|ml|l|g|kg)(?![а-яёa-z])/i.test(name)) name += ` ${size}`;
  return name.length > 90 ? "" : name;
}

async function main(out) {
  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  let head = null;
  const rows = new Map();
  let seen = 0;
  for await (const line of rl) {
    if (!head) { head = Object.fromEntries(line.split("\t").map((h, i) => [h, i])); continue; }
    const c = line.split("\t");
    const d = Object.fromEntries(["code", "product_name", "generic_name", "quantity", "brands", "categories_tags", "countries_tags"].map((k) => [k, (c[head[k]] || "").trim()]));
    seen++;
    const code = d.code.replace(/^0+/, "").padStart(13, "0");
    if (!/^\d{13}$/.test(code) || !checkDigitOk(code) || /^(2|02|00000|97[789])/.test(code)) continue;
    if (!code.startsWith("46") && !/russia/.test(d.countries_tags)) continue;
    const name = nameOf(d);
    if (!name || rows.has(code)) continue;
    rows.set(code, `${code}\t${name}\t${categoryOf(name, d.categories_tags)}`);
  }
  const text = [...rows.keys()].sort().map((k) => rows.get(k)).join("\n");
  fs.writeFileSync(out, zlib.gzipSync(text, { level: 9 }));
  console.log(`прочитано ${seen}, взято ${rows.size}, файл ${Math.round(fs.statSync(out).size / 1024)} КБ`);
}

if (require.main === module) main(process.argv[2] || "goods-base.tsv.gz").catch((e) => { console.error(e); process.exit(1); });
module.exports = { sizeOf, nameOf };
