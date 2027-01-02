"use strict";
// Как один и тот же вопрос пишут и наговаривают разные люди: опечатки, лишние
// слова, другой порядок, без знаков, капсом, не на той раскладке.
// Большая проверка: N=100000 PART=1/4 node tools/support-train/variants.js
const path = require("path");

const root = path.join(__dirname, "..", "..");
const START = ["", "", "", "здравствуйте ", "Здравствуйте! Подскажите пожалуйста, ", "добрый день, ", "подскажите ", "ребят, ", "слушайте ", "а ", "вопрос: ", "извините, ", "не могу найти, ", "так вот ", "ну короче ", "у нас в кафе ", "скажите, ", "помогите, "];
const END = ["", "", "", "", "?", "??", " пожалуйста", " спасибо", " срочно", " подскажите", " а то не пойму", " заранее спасибо", ".", "...", " 🙏"];
const LIKE = [["заведение", "кафе"], ["заведение", "ресторан"], ["сотрудник", "работник"], ["посмотреть", "глянуть"], ["как сделать", "как мне сделать"], ["удалить", "убрать"], ["добавить", "внести"], ["изменить", "поменять"], ["включить", "подключить"], ["планшет", "планшетник"], ["гость", "посетитель"], ["телефон", "смартфон"], ["нельзя", "не получается"], ["работает", "пашет"], ["позиция", "блюдо"]];
const RU = "йцукенгшщзхъфывапролджэячсмитьбю", EN = "qwertyuiop[]asdfghjkl;'zxcvbnm,.";

/** Повторяемые «случайные» числа: один и тот же набор при одном SEED. */
function random(seed) {
  let x = (seed | 0) || 1;
  return () => { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; return (x >>> 0) / 4294967296; };
}

function typo(w, rnd) {
  if (w.length < 5) return w;
  const j = 1 + Math.floor(rnd() * (w.length - 2));
  const k = rnd();
  if (k < 0.3) return w.slice(0, j) + w.slice(j + 1);
  if (k < 0.6) return w.slice(0, j) + w[j + 1] + w[j] + w.slice(j + 2);
  if (k < 0.8) return w.slice(0, j) + w[j] + w.slice(j);
  return w.slice(0, j) + "аоеиунтсрвл"[Math.floor(rnd() * 11)] + w.slice(j + 1);
}

function variant(q, rnd) {
  const pick = (a) => a[Math.floor(rnd() * a.length)];
  let s = String(q).trim();
  if (rnd() < 0.35) { const [a, b] = pick(LIKE); s = s.replace(new RegExp(`(?<![а-яё])${a}(?![а-яё])`, "i"), b); }
  let w = s.split(/\s+/);
  if (w.length > 3 && rnd() < 0.15) { const i = 1 + Math.floor(rnd() * (w.length - 1)); w = [...w.slice(i), ...w.slice(0, i)]; }
  if (w.length > 3 && rnd() < 0.2) w = w.filter((x, i) => i === 0 || x.length > 3 || /^(не|qr|чз|1с)$/i.test(x));
  const bad = rnd() < 0.5 ? 0 : rnd() < 0.75 ? 1 : 2;
  for (let i = 0; i < bad; i++) { const j = Math.floor(rnd() * w.length); w[j] = typo(w[j], rnd); }
  s = w.join(" ");
  const k = rnd();
  if (k < 0.02) return [...s.toLowerCase()].map((c) => (RU.includes(c) ? EN[RU.indexOf(c)] : c)).join("");
  if (k < 0.06) s = s.toUpperCase();
  else if (k < 0.5) s = s.toLowerCase().replace(/[?!.,«»"]/g, "");
  return (pick(START) + s + pick(END)).trim();
}

/** Все известные формулировки: [[id ответа, вопрос], …]. */
function known() {
  const { builtinTemplates, phrases } = require(path.join(root, "support-knowledge"));
  const more = phrases();
  return builtinTemplates().flatMap((t) => [...t.q, ...(more[t.id] || [])].map((q) => [t.id, q]));
}

/** Прогон: сколько вариантов отвечено верно, сколько ушло на выбор, сколько мимо. */
async function run({ n, seed = 1, sense = null, index }) {
  const K = require(path.join(root, "support-knowledge"));
  const rnd = random(seed * 7919 + 13);
  const all = known();
  const r = { n, right: 0, ask: 0, near: 0, lost: 0, wrong: 0, samples: [] };
  for (let i = 0; i < n; i++) {
    const [id, q] = all[Math.floor(rnd() * all.length)];
    const text = variant(q, rnd);
    const f = await K.find(text, index, { sense });
    const same = (t) => K.key(t.id) === id || K.sameTopic(t.id, id);
    if (f.top && same(f.top)) r.right++;
    else if (f.top) { r.wrong++; if (r.samples.length < 400) r.samples.push([text, id, K.key(f.top.id)]); }
    else if (f.list.some((x) => same(x.t))) { r.ask++; if (f.list.slice(0, 5).some((x) => same(x.t))) r.near++; } else r.lost++;
  }
  return r;
}

module.exports = { variant, known, run, random };

if (require.main === module) {
  const n = Number(process.env.N) || 1000;
  const [k, of] = (process.env.PART || "1/1").split("/").map(Number);
  const S = require(path.join(root, "support-sense"));
  const K = require(path.join(root, "support-knowledge"));
  const m = S.load(process.env.MODEL || path.join(root, "support-sense.bin"));
  const sb = require(path.join(root, "support-bot"));
  const items = [...K.builtinTemplates().map((t) => ({ ...t, id: `b_${t.id}`, source: "builtin", status: "active" }))];
  run({ n: Math.ceil(n / of), seed: (Number(process.env.SEED) || 1) * 100 + k, sense: { ask: async (q) => S.classify(q, m) }, index: K.buildKnowledge([...items, ...(sb.guideForTest ? sb.guideForTest() : [])]) })
    .then((r) => console.log(JSON.stringify(r)));
}
