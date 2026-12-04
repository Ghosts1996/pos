"use strict";
// Помощники кабинета, объявленные внутри watchDashboardData() (empName, whoName,
// rfMode, staffNames…), не видны функциям на уровне файла. Вызов такого
// помощника из функции снаружи — ReferenceError прямо в отрисовке раздела:
// меню закрывается, а раздел не открывается (видео владельца 04.12.2026,
// «Команда» и «…» вместо имён сотрудников). Синтаксис это не ловит — ловим
// здесь: имя, объявленное только внутри кабинета, не должно встречаться снаружи.
const fs = require("fs");
const path = require("path");
const assert = require("assert");

const src = fs.readFileSync(process.env.CONSOLE_JS || path.join(__dirname, "..", "saas", "console", "console.js"), "utf8");

// Кабинет заведения: данные и отрисовка — внутри watchDashboardData().
const start = src.indexOf("\nfunction watchDashboardData(");
assert.ok(start > 0, "нет function watchDashboardData()");
// Без разбора шаблонов: границу берём по следующей функции верхнего уровня.
const next = src.slice(start + 10).search(/\n(?:async )?function [A-Za-z0-9_$]+\(/);
const end = start + 10 + next;
const inner = src.slice(start, end);
// Снаружи — без комментариев (там пишут «meta/venueProfile (…)» и т. п.).
const outer = (src.slice(0, start) + "\n" + src.slice(end))
  .replace(/\/\*[\s\S]*?\*\//g, (c) => c.replace(/[^\n]/g, " "))
  .replace(/^\s*\/\/.*$/gm, "");

// Имена, объявленные внутри кабинета на первом уровне отступа.
const local = new Set();
for (const m of inner.matchAll(/^ {2}(?:const|let|var|function|async function)\s+([A-Za-z_$][\w$]*)/gm)) local.add(m[1]);
assert.ok(local.has("empName"), "ожидали empName внутри watchDashboardData");

// Снаружи эти имена могут быть объявлены своими (параметр, своя переменная) —
// такие пропускаем: проверяем только «чужие» для внешнего кода имена.
const declaredOutside = (name) => new RegExp(`(?:const|let|var|function)\\s+${name}\\b|[(,]\\s*${name}\\s*[,)=]|\\b${name}\\s*=>|\\{[^}\\n]*\\b${name}\\b[^}\\n]*\\}\\s*=`).test(outer);
const bad = [];
for (const name of local) {
  if (declaredOutside(name)) continue;
  const re = new RegExp(`(^|[^.\\w$'"\`-])${name.replace(/\$/g, "\\$")}\\(`, "g");
  for (const m of outer.matchAll(re)) {
    const ctx = outer.slice(m.index, m.index + 60).trim().replace(/\s+/g, " ");
    bad.push(`${name}() снаружи кабинета: «${ctx}»`);
  }
}
assert.deepStrictEqual(bad, [], `Вызов помощника кабинета вне кабинета (ReferenceError в отрисовке):\n${bad.join("\n")}`);
console.log(`ok: помощники кабинета (${local.size}) не вызываются снаружи`);
