"use strict";
// Примеры для обучения поиска ответа:
//   node tools/support-train/data.js куда.json [файлы живых вопросов через запятую]
const fs = require("fs");
const path = require("path");

const root = path.join(__dirname, "..", "..");
const { INTENTS } = require(path.join(root, "support-intents"));
const { builtinTemplates, phrases } = require(path.join(root, "support-knowledge"));

let seed = 7;
const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
const pick = (a) => a[Math.floor(rnd() * a.length)];
const START = ["", "", "", "", "как ", "где ", "подскажите ", "здравствуйте, ", "можно ли ", "не могу понять как ", "хочу ", "нам надо ", "а ", "у нас ", "что делать если ", "не получается ", "ребят "];
const lines = (f) => fs.readFileSync(path.join(root, "test-fixtures", f), "utf8").split("\n").filter((l) => l && l[0] !== "#");

const out = [];
const add = (id, text, times = 1) => { for (let i = 0; i < times; i++) out.push([id, text]); };
const said = phrases();
for (const t of builtinTemplates()) {
  for (const q of t.q) add(t.id, q);
  for (const q of said[t.id] || []) add(t.id, q, 4);
  for (const r of (INTENTS[t.id] || "").split(";")) {
    const g = r.trim().split(/\s+/).filter((x) => x && x[0] !== "!").map((x) => x.split("|"));
    for (let i = 0; g.length && i < 6; i++) {
      const w = g.map((a) => pick(a).replace(/_/g, " "));
      if (rnd() < 0.4) w.reverse();
      add(t.id, pick(START) + w.join(" "));
    }
  }
  // Сам ответ тоже говорит, о чём он.
  const body = String(t.a).replace(/[*[\]]/g, "").split(/\n|(?<=[.!?])\s/).map((x) => x.replace(/^[-\d. ]+/, "").trim());
  for (const x of body.filter((s) => s.length > 25 && s.length < 160 && !s.includes("{{")).slice(0, 5)) add(t.id, x);
}
for (const f of (process.argv[3] || "").split(",").filter(Boolean)) {
  for (const l of lines(f)) {
    const [ids, q] = l.split("|");
    add(ids.split(",")[0], q, 3);
  }
}
// Вопросы, просмотренные вручную (их же проверяет test.support.js).
const ids = new Set(builtinTemplates().map((t) => t.id));
for (const [q, id] of Object.entries(require(path.join(root, "test-fixtures", "support-questions.json")))) if (ids.has(id)) add(id, q, 2);
// Посторонние вопросы и жалобы — «ни один ответ не подходит».
for (const q of lines("support-other.txt")) add("_other", q, 6);
fs.writeFileSync(process.argv[2], JSON.stringify(out));
console.log(`примеров ${out.length}, ответов ${new Set(out.map((x) => x[0])).size}`);
