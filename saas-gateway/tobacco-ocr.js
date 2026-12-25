"use strict";
// Полка табака по фото БЕЗ ИИ («Табак и миксы» на кассе): надписи на банках
// читает ocr.js, а что это за банка — решаем по справочнику (tobacco-db.js,
// tobacco-cans.json): марка по надписи (с опечатками распознавания —
// «SLACK BURN» → Black Burn), известные вкусы марки по названию, «с ароматом
// «Лимон»» → вкус. Ответ — тот же вид, что у ИИ (itemsFromAi), дальше касса
// показывает «Найдено банок» с правкой.

const ocr = require("./ocr");
const tobaccoDb = require("./tobacco-db");
const { isWarning } = require("./tobacco-warning");

const norm = (s) => String(s || "").toLowerCase().replace(/ё/g, "е").replace(/[^a-zа-я0-9]+/g, " ").trim();
const key = (s) => norm(s).replace(/ /g, "");

/** Расстояние правки (до max; дальше — max + 1). */
function dist(a, b, max = 2) {
  if (Math.abs(a.length - b.length) > max) return max + 1;
  let prev = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    const cur = [i];
    let rowMin = i;
    for (let j = 1; j <= b.length; j++) {
      cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
      rowMin = Math.min(rowMin, cur[j]);
    }
    if (rowMin > max) return max + 1;
    prev = cur;
  }
  return prev[b.length];
}

/** Слово или пара слов текста похожи на написание (опечаток — по длине). */
function found(textKeys, spelled) {
  const k = key(spelled);
  if (k.length < 3) return false;
  const allowed = k.length >= 8 ? 2 : k.length >= 5 ? 1 : 0;
  for (const t of textKeys) {
    if (t === k) return true;
    if (allowed && dist(t, k, allowed) <= allowed) return true;
  }
  return false;
}

/** Склейки соседних слов строки: «black burn» → blackburn, «black», «burn». */
function textKeys(lines) {
  const out = new Set();
  for (const l of lines) {
    const w = norm(l).split(" ").filter(Boolean);
    for (let i = 0; i < w.length; i++) {
      let acc = "";
      for (let j = i; j < Math.min(w.length, i + 4); j++) {
        acc += w[j];
        out.add(acc);
      }
    }
  }
  return [...out];
}

function allBrands() {
  const map = new Map();
  for (const b of tobaccoDb.BRANDS) map.set(b.name, [b.name, ...b.aka]);
  for (const b of tobaccoDb.brands()) {
    const cur = map.get(b.name) || [b.name];
    map.set(b.name, [...new Set([...cur, ...(b.aka || [])])]);
  }
  return map;
}

const NOISE = /(табак|кальян|аромат|tobacco|hookah|shisha|курени|минздрав|предупрежд|содерж|никотин|масса|нетто|изготов|произвед|годен|россия|russia|^[^а-яёa-z]*гр?[^а-яёa-z]*$|\d{3,})/i;
const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);

/** Тексты со снимков → банки (вид ответа ИИ, без look). */
function cansFromText(texts) {
  const lines = texts.flatMap((t) => String(t || "").split("\n")).map((l) => l.replace(/\s+/g, " ").trim()).filter(Boolean);
  const keys = textKeys(lines);
  const brands = [];
  for (const [name, spellings] of allBrands()) {
    // Короткие («ds», «наш», «вто») — только точным словом, иначе ложные находки.
    if (spellings.some((s) => (key(s).length >= 5 ? found(keys, s) : keys.includes(key(s)) && key(s).length >= 3 && norm(lines.join(" ")).split(" ").includes(norm(s))))) brands.push(name);
  }
  // «Burn» внутри «Black Burn» — не вторая марка.
  for (let i = brands.length - 1; i >= 0; i--) {
    if (brands.some((b, j) => j !== i && key(b).length > key(brands[i]).length && key(b).includes(key(brands[i])))) brands.splice(i, 1);
  }
  const cans = tobaccoDb.cans();
  const items = [];
  const known = new Map(); // банка → вкус из справочника
  const seen = new Set();
  const add = (brand, name, flavors) => {
    const k = `${brand}|${key(name)}`;
    if (!name || seen.has(k) || isWarning(name)) return;
    seen.add(k);
    items.push({ brand, name, flavors, strength: "" });
  };
  // Известные банки: сначала у найденных марок, потом у всех (марка — по банке).
  const order = [...brands, ...Object.keys(cans).filter((b) => !brands.includes(b))];
  for (const brand of order) {
    for (const c of cans[brand] || []) {
      const hit = c.names.find((n) => key(n).length >= 5 && found(keys, n));
      if (!hit) continue;
      // Банка чужой марки без её надписи — только если название длинное и редкое.
      // Марка на снимке прочитана — чужую по названию не приписываем.
      if (!brands.includes(brand) && (brands.length || key(hit).length < 8 || tobaccoDb.plainName(hit))) continue;
      add(brand, c.names[0], []);
      const it = items[items.length - 1];
      if (it && it.name === c.names[0]) known.set(it, c.words || []);
    }
  }
  // «с ароматом «Лимон»» / «аромат апельсинового драже».
  const aromas = [];
  for (const l of lines) {
    const m = /аромат\S*\s*[«"“„]?\s*([^»"”\n]{2,40})/i.exec(l);
    if (m) {
      const a = m[1].replace(/[«»"“”„.,;:!]+/g, " ").replace(/\s+/g, " ").trim().toLowerCase();
      if (a.length >= 3 && !isWarning(a) && !aromas.includes(a)) aromas.push(a);
    }
  }
  const brand = brands.length === 1 ? brands[0] : "";
  if (!items.length) {
    // Название банки — заметная строка без марки и служебных слов («Супер кислый»).
    const brandKeys = [...allBrands().get(brand) || []].map(key);
    const titles = lines.filter((l) => {
      const n = norm(l);
      if (!n || n.length < 3 || n.length > 32 || NOISE.test(l) || isWarning(l)) return false;
      if (brandKeys.some((b) => b && key(l).includes(b))) return false;
      if (brands.some((b) => found(textKeys([l]), b))) return false;
      return (n.match(/[a-zа-я]/g) || []).length >= 3;
    });
    // Одна и та же строка в нескольких вариантах снимка — надёжнее; русская —
    // раньше латинской «каши» («GE Cynep kucnbii»).
    const freq = new Map();
    for (const t of titles) freq.set(norm(t), (freq.get(norm(t)) || 0) + 1);
    const uniq = [...new Map(titles.map((t) => [norm(t), t])).values()];
    uniq.sort((x, y) => (/[а-яё]/i.test(y) - /[а-яё]/i.test(x)) || (freq.get(norm(y)) - freq.get(norm(x))));
    titles.length = 0;
    titles.push(...uniq.filter((t) => !aromas.includes(norm(t))));
    if (aromas.length) {
      aromas.forEach((a, i) => add(brand, cap(titles[i] || a), [a]));
    } else if (titles.length && brand) {
      add(brand, cap(titles[0]), []);
    }
  } else if (aromas.length && items.length === 1 && !items[0].flavors.length) {
    items[0].flavors = aromas.slice(0, 3);
  }
  for (const [it, words] of known) if (!it.flavors.length) it.flavors = words.slice(0, 6);
  return { items, brands };
}

/** Снимки [{data}] → банки; null — распознавания на сервере нет. */
async function readPages(pages) {
  const texts = [];
  for (const p of pages) {
    const res = await ocr.readTexts(Buffer.from(String(p.data || ""), "base64"), { preps: ["raw", "edge", "latn", "soft"], psm: 11 });
    if (!res) return null;
    texts.push(...res.map((r) => r.text));
  }
  return cansFromText(texts).items;
}

module.exports = { cansFromText, readPages, dist };
