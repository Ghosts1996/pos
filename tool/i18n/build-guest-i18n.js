#!/usr/bin/env node
// Словари перевода приложения гостя (веб-версия и Android) из одного источника:
// tool/i18n/guest-strings.json — строки интерфейса на русском и переводы.
// «{}» — подставляемая часть (число, имя, сумма). Пишет
//   saas/guest-web/app/i18n/<язык>.json  и  assets/i18n/<язык>.json.
// Запуск: node tool/i18n/build-guest-i18n.js   (--check — только сверить).
'use strict';
const fs = require('fs');
const path = require('path');

const ROOT = path.join(__dirname, '..', '..');
const SRC = path.join(__dirname, 'guest-strings.json');
const OUT = [path.join(ROOT, 'saas/guest-web/app/i18n'), path.join(ROOT, 'assets/i18n')];

function build() {
  const { langs, rows } = JSON.parse(fs.readFileSync(SRC, 'utf8'));
  const holes = (s) => (s.match(/\{\d?\}/g) || []).length;
  const files = {};
  langs.slice(1).forEach((lang, li) => {
    const map = {};
    for (const r of rows) {
      const ru = String(r[0]).replace(/\s+/g, ' ').trim();
      const tr = String(r[li + 1] || '').trim();
      if (!ru || !tr || tr === ru) continue;
      if (holes(ru) !== holes(tr)) throw new Error(`${lang}: разное число «{}» — ${ru}`);
      // Номера подстановок — с нуля: «{2} left until “{1}”» → «{1} … {0}».
      const nums = (tr.match(/\{(\d)\}/g) || []).map((x) => Number(x[1]));
      const fixed = nums.length && !nums.includes(0) ? tr.replace(/\{(\d)\}/g, (_, n) => `{${Number(n) - 1}}`) : tr;
      if (nums.length && nums.length !== holes(tr)) throw new Error(`${lang}: смешаны {} и {N} — ${ru}`);
      map[ru] = fixed;
    }
    files[`${lang}.json`] = JSON.stringify({ lang, v: 1, map }) + '\n';
  });
  return files;
}

const files = build();
const check = process.argv.includes('--check');
let stale = [];
for (const dir of OUT) {
  if (!check) fs.mkdirSync(dir, { recursive: true });
  for (const [name, body] of Object.entries(files)) {
    const p = path.join(dir, name);
    if (check) { if (!fs.existsSync(p) || fs.readFileSync(p, 'utf8') !== body) stale.push(path.relative(ROOT, p)); }
    else fs.writeFileSync(p, body);
  }
}
if (check && stale.length) { console.error('Словари устарели, запустите node tool/i18n/build-guest-i18n.js:\n  ' + stale.join('\n  ')); process.exit(1); }
console.log(check ? 'i18n: словари свежие' : `i18n: записано ${Object.keys(files).length} языков × ${OUT.length}`);
module.exports = { build };
