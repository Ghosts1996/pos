"use strict";
// Приход по фото накладной БЕЗ ИИ: заведение не подключило ключ ИИ — снимок
// читает Tesseract на нашем сервере в России (rus+eng), без внешних сервисов
// и без трат. Качество ниже, чем у ИИ, поэтому касса и кабинет просят
// сверить строки; строку, где «количество × цена» не сходится с суммой,
// не берём — её добавят вручную.
//
// Снимок читается в нескольких вариантах подготовки (ocr.js), из них берётся
// тот, где больше строк сошлось, и к нему добираются строки остальных.
// Текст накладной можно прислать и готовым (текстовый слой PDF, вставка).
// Разбор текста — invoiceFromText(): тот же вид, что у ответа ИИ
// (invoice-ai.js invoiceFromAi), дальше общий предпросмотр.

const ocr = require("./ocr");
const { fixLine } = ocr;

const r2 = (x) => Math.round(Number(x) * 100) / 100;
const r3 = (x) => Math.round(Number(x) * 1000) / 1000;

// ---------------------------------------------------------------- разбор текста

const UNIT_RE = /^(шт|штук|кг|г|гр|л|литр|мл|уп|упак|пач|пачк|бут|бан|кор|компл|пар|рул|набор)\.?$/i;
const SKIP_RE = /^(итого|всего|ндс|в\s?т\.?\s?ч|наименование|поставщик|продавец|покупатель|грузо|плательщик|основание|отпуск|принял|сдал|главный|подпись|м\.?п\.?)/i;
// Коды ОКЕИ в колонке «код» ТОРГ-12 — не количество.
const OKEI = new Set(["163", "166", "111", "112", "796", "778", "736", "839", "715", "868", "870", "006"]);
const UNIT_FIX = { wr: "шт", wt: "шт", wm: "шт", "шr": "шт", xr: "кг", kr: "кг", "kг": "кг", "кr": "кг", n: "л", mn: "мл", "mл": "мл" };

const isNum = (t) => /^\d+(?:[.,]\d+)?$/.test(t);
const val = (t) => Number(String(t).replace(",", "."));

/**
 * Хвост строки — сырые числа; часть из них может быть разорвана пробелом
 * («1 636,36»). Перебираем склейки и ищем «кол-во, цена, …, сумма», где
 * кол-во × цена ≈ одна из сумм дальше. → {qty, price, sum, vat} | null
 */
function solveNumbers(tokens) {
  const n = tokens.length;
  if (n < 2) return null;
  const variants = [];
  const walk = (i, acc) => {
    if (variants.length > 64) return;
    if (i >= n) { variants.push(acc); return; }
    walk(i + 1, [...acc, tokens[i]]);
    // «1 636,36», «12 500», «1 080,00»: 1–3 цифры + группа из трёх цифр.
    if (i + 1 < n && /^\d{1,3}$/.test(tokens[i]) && /^\d{3}(?:[.,]\d{1,2})?$/.test(tokens[i + 1])) {
      walk(i + 2, [...acc, tokens[i] + tokens[i + 1]]);
    }
  };
  walk(0, []);
  let best = null;
  for (const v of variants) {
    const nums = v.map(val);
    for (let q = 0; q < Math.min(nums.length - 1, 3); q++) {
      if (q > 1 && !OKEI.has(v[q - 1])) break;
      const price = nums[q + 1];
      if (!(price > 0)) continue;
      const rest = nums.slice(q + 2);
      const sums = rest.filter((x) => x > 0);
      // Запятая в количестве теряется («2,5» → «25»): пробуем /10, /100, /1000.
      const qtys = /^\d+$/.test(v[q]) ? [1, 10, 100, 1000].map((d) => nums[q] / d) : [nums[q]];
      for (const qty of qtys) {
        if (!(qty > 0) || qty > 100000) continue;
        const raw = qty * price;
        const hit = sums.findIndex((x) => Math.abs(x - raw) <= Math.max(0.05, raw * 0.012));
        if (hit < 0) continue;
        // Сумма с НДС — последняя сумма в строке (не меньше найденной, не больше +25 %).
        const last = sums[sums.length - 1];
        const sum = last >= raw * 0.999 && last <= raw * 1.25 ? last : sums[hit];
        const score = 10 + (q === 0 ? 2 : 0) + (qty === nums[q] ? 1 : 0) - v.length * 0.01;
        if (!best || score > best.score) best = { qty: r3(qty), price: r2(sum / qty), sum: r2(sum), score };
      }
    }
  }
  if (best) return best;
  // Количество не прочиталось («|1 |Молоко … [81.82 981.82 1 080.00») или
  // прочиталось мусором («125» вместо «2,5»): цена и сумма без НДС его дают —
  // сумма ÷ цена должна быть «круглой» (целое, половина, четверть, десятые).
  // Только строка вида «цена, сумма без НДС, сумма с НДС» с настоящей ставкой
  // (0, 5, 7, 10, 20, 22 %) — иначе слишком легко принять мусор за строку.
  const VAT = [1, 1.05, 1.07, 1.1, 1.2, 1.22];
  for (const v of variants) {
    const nums = v.map(val);
    const last = nums[nums.length - 1];
    for (let i = 0; i < nums.length - 2; i++) {
      const price = nums[i];
      if (!(price >= 1)) continue;
      for (let j = i + 1; j < nums.length - 1; j++) {
        const q = nums[j] / price;
        if (!(q >= 0.1) || q > 10000) continue;
        // Цена округлена до копеек: «кол-во × цена» расходится с суммой не больше
        // чем на полкопейки на единицу.
        const nice = [1, 2, 4, 10].map((d) => Math.round(q * d) / d).find((x) => x > 0 && Math.abs(x * price - nums[j]) <= 0.006 * x + 0.02);
        if (!nice) continue;
        const raw = nice * price;
        if (!VAT.some((k) => Math.abs(last - raw * k) <= Math.max(0.05, raw * k * 0.003))) continue;
        const score = 5 - i * 0.5 + (Number.isInteger(nice) ? 1 : 0) - v.length * 0.01;
        if (!best || score > best.score) best = { qty: r3(nice), price: r2(last / nice), sum: r2(last), score };
      }
    }
  }
  return best;
}

/** Строка таблицы → {name, qty, unitLabel, price, sum, vat} | null. */
function parseRow(line) {
  let s = String(line || "").replace(/[\[\]|(){}«»"„“”_‘’`~]/g, " ").replace(/\s+/g, " ").trim();
  if (!s || SKIP_RE.test(s.replace(/^\d{1,3}\s+/, ""))) return null;
  const words = fixLine(s).split(" ");
  // Ставка НДС — процент после названия (в числах), в расчёт не идёт;
  // «33%» и «82,5%» внутри названия остаются названием.
  let lastWord = -1;
  words.forEach((w, k) => { if (/[а-яёa-z]{2}/i.test(w) && !/^(ндс|без)$/i.test(w)) lastWord = k; });
  let vat = "";
  const toks = [];
  words.forEach((w, k) => {
    const m = /^(\d{1,2})%$/.exec(w);
    if (m && k > lastWord) { vat = `${m[1]}%`; return; }
    toks.push(w);
  });
  // Хвост из чисел (с конца).
  let i = toks.length;
  while (i > 0 && (isNum(toks[i - 1]) || /^ндс$/i.test(toks[i - 1]) || /^без$/i.test(toks[i - 1]))) i--;
  const tail = toks.slice(i).filter(isNum);
  if (tail.length < 2) return null;
  const solved = solveNumbers(tail);
  if (!solved) return null;
  let head = toks.slice(0, i);
  let unitLabel = "";
  // Единица, прочитанная латиницей: «wr»/«wT» = шт, «xr»/«kr» = кг, «n» = л.
  if (head.length > 1 && UNIT_FIX[head[head.length - 1].toLowerCase()]) head[head.length - 1] = UNIT_FIX[head[head.length - 1].toLowerCase()];
  if (head.length && UNIT_RE.test(head[head.length - 1])) unitLabel = head.pop().replace(/\.$/, "");
  else if (head.length > 1 && /^к$/i.test(head[head.length - 1])) { head.pop(); unitLabel = "кг"; } // «кг» без «г»
  // Номер строки в начале — не часть названия.
  if (head.length > 1 && /^\d{1,3}\.?$/.test(head[0])) head = head.slice(1);
  const name = head.join(" ").replace(/^[\s.,;:\-—–]+|[\s.,;:\-—–]+$/g, "").slice(0, 200);
  if (!/[а-яёa-z]{2}/i.test(name)) return null;
  return { name, qty: solved.qty, unitLabel, price: solved.price, sum: solved.sum, vat };
}

/** Текст распознанной накладной → вид ответа ИИ (invoiceFromAi). */
function invoiceFromText(text) {
  const src = String(text || "").replace(/\r/g, "");
  const lines = src.split("\n").map((l) => l.trim()).filter((l) => l && l.length <= 1000);
  const innM = /ИНН\s*[:№]?\s*(\d{10}|\d{12})\b/i.exec(src);
  let supplier = "";
  // \b не знает русских букв — границу слова пишем сами.
  const label = (w) => new RegExp(`^(?:${w})(?![а-яё])(?:\\s+и\\s+его\\s+адрес)?\\s*[:\\-]?\\s*`, "i");
  const named = (w) => lines.find((l) => label(w).test(l) && /[а-яёa-z]{2}/i.test(l.replace(label(w), "")));
  const supLine = named("поставщик|продавец") || named("грузоотправитель");
  if (supLine) {
    supplier = supLine.replace(label("поставщик|продавец|грузоотправитель"), "").split(/,\s*ИНН|\s+ИНН/i)[0]
      .replace(/[«»"]/g, "").replace(/\s+/g, " ").trim().slice(0, 160);
  }
  const numM = /(?:накладн\S*|упд|сч[её]т-фактур\S*|документ\S*)[^№\n]{0,30}№\s*([0-9A-Za-zА-Яа-я\/-]{1,20})/i.exec(src)
    || /№\s*([0-9A-Za-zА-Яа-я\/-]{1,20})\s+от\s+\d/i.exec(src);
  // Сначала — дата рядом с номером: в шапке УПД есть и дата постановления № 1137.
  const near = numM ? src.slice(numM.index, numM.index + numM[0].length + 40) : "";
  const FROM = /(?:^|[^а-яё])от\s+(\d{1,2}[./]\d{1,2}[./]\d{2,4})/i;
  const own = lines.filter((l) => !/постановлен|правительств|в ред/i.test(l)).join("\n");
  const dateM = FROM.exec(near) || FROM.exec(own) || /\b(\d{1,2}\.\d{1,2}\.\d{4})\b/.exec(own) || /\b(\d{1,2}\.\d{1,2}\.\d{4})\b/.exec(src);
  const rows = [];
  for (const l of lines) {
    const r = parseRow(l);
    if (r) rows.push(r);
    if (rows.length >= 300) break;
  }
  return {
    supplier: { name: supplier, inn: innM ? innM[1] : "" },
    number: numM ? numM[1] : "",
    date: dateM ? dateM[1] : "",
    lines: rows,
  };
}

/**
 * Каждый вариант снимка читает свои строки: к лучшему добавляем сошедшиеся
 * строки других (та же пара «количество — сумма» = та же строка).
 */
function mergeDocs(best, docs) {
  const key = (r) => `${r.qty}|${r.sum}`;
  const have = new Set(best.lines.map(key));
  const nameKey = (n) => String(n).toLowerCase().replace(/ё/g, "е").split(/[^a-zа-я]+/).filter((w) => w.length > 1).slice(0, 2).map((w) => w.slice(0, 5)).join(" ");
  const names = new Set(best.lines.map((r) => nameKey(r.name)));
  const lines = [...best.lines];
  for (const d of docs) {
    if (d === best) continue;
    for (const r of d.lines) {
      // Та же строка, прочитанная хуже («Сливки 33% 1 wr 137273…»), — не вторая строка.
      if (have.has(key(r)) || names.has(nameKey(r.name))) continue;
      names.add(nameKey(r.name));
      have.add(key(r));
      lines.push(r);
    }
  }
  const pick = (f) => f(best) || docs.map(f).find(Boolean) || "";
  return {
    supplier: { name: pick((d) => d.supplier.name), inn: pick((d) => d.supplier.inn) },
    number: pick((d) => d.number),
    date: pick((d) => d.date),
    lines,
  };
}

const scoreOf = (doc) => doc.lines.length * 10 + (doc.number ? 2 : 0) + (doc.date ? 1 : 0) + (doc.supplier.inn ? 2 : 0);

/** Разбор → вид ответа ИИ для invoiceFromAi (единица — поле unit). */
function asAiShape(doc) {
  return { ...doc, lines: (doc.lines || []).map((l) => ({ ...l, unit: l.unitLabel })) };
}

/** Тексты вариантов одного снимка → лучший разбор + строки из остальных. */
function bestOfTexts(texts) {
  const docs = texts.map((t) => invoiceFromText(t.text));
  if (!docs.length) return invoiceFromText("");
  const best = docs.reduce((a, d) => (scoreOf(d) > scoreOf(a) ? d : a));
  return mergeDocs(best, docs);
}

/** Страницы [{data: base64}] → вид ответа ИИ (via: "ocr"); null — распознавания нет. */
async function readPages(pages) {
  if (!(await ocr.available()).ok) return null;
  const docs = [];
  for (const p of pages) {
    const texts = await ocr.readTexts(Buffer.from(String(p.data || ""), "base64"));
    docs.push(bestOfTexts(texts || []));
  }
  const head = docs.find((d) => d.number || d.supplier.inn) || docs[0] || invoiceFromText("");
  return { ...head, lines: docs.flatMap((d) => d.lines), via: "ocr" };
}

module.exports = { asAiShape, invoiceFromText, parseRow, solveNumbers, mergeDocs, bestOfTexts, readPages };
