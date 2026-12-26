"use strict";
// Меню по фото или PDF БЕЗ ИИ («Перенос данных» кабинета): текст со снимка
// (ocr.js) или текстовый слой PDF → позиции {category, name, price, weight,
// description} — тот же вид, что у ответа ИИ (menuAiRows в server.js), дальше
// обычный предпросмотр переноса, где владелец правит.
//
// Как устроено меню на бумаге: заголовок раздела (без цены, часто заглавными),
// строка позиции «Название ……… 350 ₽» (выход «300 г», «0,5 л», «150/30»
// внутри строки), строка-описание под ней. Цена на отдельной строке после
// названия — тоже бывает (две колонки, перенос).

const ocr = require("./ocr");
const { fixLine } = ocr;

const PRICE_RE = /(?:^|\s)(\d{1,3}(?:[  ]\d{3})+|\d{1,6})(?:[.,](\d{1,2}))?\s*(?:₽|р\.?|руб\.?|rub\.?|p\.?|-)?\s*$/i;
const WEIGHT_RE = /(\d+(?:[.,]\d+)?(?:\s*\/\s*\d+(?:[.,]\d+)?)*)\s*(кг|гр|г|мл|л|шт|см)\.?(?=$|[\s,;)])/i;
const CLEAN_RE = /[|_\[\]{}«»"„“”]+/g;
const LEADER_RE = /\s*[.…·•‥-]{2,}\s*/g;

const clean = (s) => String(s || "").replace(CLEAN_RE, " ").replace(LEADER_RE, " ").replace(/\s+/g, " ").trim();
const letters = (s) => (String(s).match(/[а-яёa-z]/gi) || []).length;
const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);

/** Строка → {name, price, weight} | {price} (одна цена) | null. */
function splitLine(line) {
  const s = fixLine(clean(line));
  if (!s) return null;
  const m = PRICE_RE.exec(s);
  if (!m) return null;
  const price = Number(m[1].replace(/[  ]/g, "") + (m[2] ? `.${m[2]}` : ""));
  if (!(price >= 10) || price > 200000) return null;
  let rest = s.slice(0, m.index).trim();
  // Выход прямо перед ценой «… 300 г 450» или внутри названия.
  let weight = "";
  const w = WEIGHT_RE.exec(rest);
  if (w) {
    weight = `${w[1].replace(/\s+/g, "")} ${w[2].toLowerCase().replace(/^гр$/, "г")}`;
    rest = (rest.slice(0, w.index) + " " + rest.slice(w.index + w[0].length)).replace(/\s+/g, " ").trim();
  }
  // «Омлет 250/30 450» — выход без единицы.
  const pair = !weight && /\s(\d{2,4}(?:\/\d{1,4})+)$/.exec(rest);
  if (pair) { weight = `${pair[1]} г`; rest = rest.slice(0, pair.index); }
  rest = rest.replace(/[\s.,:;/\-—–]+$/g, "").replace(/^[\s.,:;/\-—–•*]+/, "").trim();
  if (!rest) return { price, weight };
  if (letters(rest) < 2) return null;
  return { name: rest.slice(0, 120), price, weight };
}

/** Заголовок раздела: без цифр-цен, коротко, заглавными или с большой буквы и без точки. */
function isCategory(line) {
  const s = clean(line);
  if (!s || s.length > 40 || /\d{2,}/.test(s) || letters(s) < 3) return false;
  if (/[,;]/.test(s)) return false;
  const words = s.split(" ");
  if (words.length > 5) return false;
  const upper = s === s.toUpperCase() && /[А-ЯЁA-Z]/.test(s);
  return upper || (/^[А-ЯЁA-Z]/.test(s) && !/[.!?]$/.test(s) && words.length <= 3);
}

/** Текст меню → позиции (вид ответа ИИ). */
function menuFromText(text) {
  const lines = String(text || "").replace(/\r/g, "").split("\n").map((l) => l.trim()).filter((l) => l && l.length <= 1000);
  const items = [];
  let category = "";
  let pendingName = ""; // название, чья цена — на следующей строке
  let last = null;
  for (const raw of lines) {
    const part = splitLine(raw);
    if (part && part.name) {
      // Строка без цены перед позицией — заголовок раздела («Салаты»).
      if (pendingName && isCategory(pendingName)) category = cap(pendingName);
      last = { category: category || "Меню", name: cap(part.name), price: part.price, weight: part.weight, description: "" };
      items.push(last);
      pendingName = "";
      continue;
    }
    if (part && !part.name && pendingName) {
      last = { category: category || "Меню", name: cap(pendingName), price: part.price, weight: part.weight, description: "" };
      items.push(last);
      pendingName = "";
      continue;
    }
    const s = clean(raw);
    if (letters(s) < 3) continue;
    if (isCategory(s)) {
      if (s === s.toUpperCase()) { category = cap(s.toLowerCase()); pendingName = ""; last = null; continue; }
      // С большой буквы: раздел или название, чья цена — строкой ниже.
      if (pendingName && isCategory(pendingName)) category = cap(pendingName);
      pendingName = s;
      last = null;
      continue;
    }
    // Описание (состав) под позицией: со строчной буквы или через запятую.
    if (last && !last.description && (/^[а-яёa-z]/.test(s) || /,/.test(s))) {
      last.description = s.slice(0, 260);
      continue;
    }
    if (pendingName && isCategory(pendingName)) category = cap(pendingName);
    pendingName = s.length <= 60 ? s : "";
  }
  return items;
}

/** Снимок → позиции: лучший вариант подготовки, null — распознавания нет. */
async function readPage(page) {
  const texts = await ocr.readTexts(Buffer.from(String(page.data || ""), "base64"), { preps: ["raw", "t60", "soft"] });
  if (!texts) return null;
  let best = [];
  for (const t of texts) {
    const items = menuFromText(t.text);
    if (items.length > best.length) best = items;
  }
  return best;
}

module.exports = { menuFromText, splitLine, isCategory, readPage };
