"use strict";
// Схема зала по фото БЕЗ ИИ (кабинет → «Перенос данных» → «Схема зала по
// фото»): на плане ищем номера столов («5», «Стол 12», «VIP 2») и подписи
// мест («Бар», «Вход», «Кухня») — их место на картинке и есть место стола.
// Стены и форму столов без ИИ не угадать: столы встают квадратными на 4
// места, черновик владелец доводит в предпросмотре и в кассе. Ответ — тот же
// вид, что у ИИ (planFromAi в hall-import.js).

const ocr = require("./ocr");

const LABELS = /^(вход|выход|бар|кухня|wc|туалет|гардероб|сцена|касса|веранда|терраса|vip|вип|зал|холл|лаунж|курилка|караоке|танцпол|хостес|ресепшн|склад)$/i;
// Латинские двойники, которые распознавание путает с русскими подписями.
const LABEL_ALIAS = { bap: "бар", "6ap": "бар", kyxha: "кухня", "kyxhя": "кухня", bxod: "вход", "bxoд": "вход" };
const TABLE_WORD = /^(стол|стл|ст\.?|table|t|№)$/i;

/** Слова с местами (ocr.readWords) → вид ответа ИИ для planFromAi. */
function planFromWords({ words, width, height }) {
  if (!width || !height) return { zones: [] };
  const good = (words || []).filter((w) => w.conf >= 35 && w.text);
  const tables = [];
  const labels = [];
  const used = new Set();
  const at = (w, k = 1) => ({ x: Math.round(((w.x + w.w / 2) / width) * 1000), y: Math.round(((w.y + w.h / 2) / height) * 1000), k });
  for (let i = 0; i < good.length; i++) {
    const w = good[i];
    const t = w.text.replace(/[.,:;|«»"()[\]]/g, "");
    // «Стол 5» / «VIP 2» — номер берём вместе с подписью, место — по номеру.
    const next = good[i + 1];
    if ((TABLE_WORD.test(t) || /^(vip|вип)$/i.test(t)) && next && /^\d{1,3}$/.test(next.text) && Math.abs(next.y - w.y) < w.h) {
      const name = TABLE_WORD.test(t) ? next.text : `VIP ${next.text}`;
      if (!used.has(name)) { used.add(name); tables.push({ name, ...at(next) }); }
      i++;
      continue;
    }
    const m = /^(\d{1,3})$/.exec(t);
    if (m) {
      const n = Number(m[1]);
      // Размеры на чертеже (3500, 120) и номера помещений БТИ — не столы.
      if (n < 1 || n > 199 || used.has(String(n))) continue;
      used.add(String(n));
      tables.push({ name: String(n), ...at(w) });
      continue;
    }
    const label = LABEL_ALIAS[t.toLowerCase()] || t;
    if (LABELS.test(label)) labels.push({ text: label[0].toUpperCase() + label.slice(1).toLowerCase(), ...at(w) });
  }
  return {
    zones: [{
      name: "",
      tables: tables.map(({ name, x, y }) => ({ name, seats: 4, shape: "rect", x, y })),
      labels: labels.map(({ text, x, y }) => ({ text, x, y })),
      walls: [],
    }],
  };
}

/** Снимок → вид ответа ИИ; null — распознавания на сервере нет. */
async function readPlan(page) {
  const buf = Buffer.from(String(page.data || ""), "base64");
  let best = null;
  for (const prep of ["nolines", "t60"]) {
    const res = await ocr.readWords(buf, { prep, psm: 11 });
    if (!res) return null;
    const plan = planFromWords(res);
    if (!best || plan.zones[0].tables.length > best.zones[0].tables.length) best = plan;
  }
  return best;
}

module.exports = { planFromWords, readPlan };
