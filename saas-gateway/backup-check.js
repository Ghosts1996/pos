"use strict";
/**
 * Открывается ли снимок базы и не пустой ли он: node backup-check.js <файл> [<сколько было>]
 * Печатает «<документов> <заведений>». Код 1 — база битая или пустая, 2 — документов
 * стало вдвое меньше, чем в прошлой копии (стёрли лишнее?).
 */
const { DatabaseSync } = require("node:sqlite");

function check(file, before = 0) {
  const db = new DatabaseSync(file, { readOnly: true });
  try {
    const bad = db.prepare("PRAGMA quick_check").all().map((r) => Object.values(r)[0]).filter((x) => x !== "ok");
    if (bad.length) return { code: 1, text: `база повреждена: ${String(bad[0]).slice(0, 120)}` };
    const docs = Number(db.prepare("SELECT count(*) n FROM docs").get().n);
    const venues = Number(db.prepare("SELECT count(*) n FROM docs WHERE path LIKE 'tenants/%' AND path NOT LIKE 'tenants/%/%'").get().n);
    if (!docs || !venues) return { code: 1, text: "в копии нет ни одного заведения" };
    if (before > 1000 && docs < before / 2) return { code: 2, text: `документов ${docs}, в прошлой копии было ${before}`, docs };
    return { code: 0, text: `${docs} ${venues}`, docs };
  } finally { db.close(); }
}
module.exports = { check };

if (require.main === module) {
  let r;
  try { r = check(process.argv[2], Number(process.argv[3]) || 0); } catch (e) { r = { code: 1, text: `база не открывается: ${String(e.message || e).slice(0, 120)}` }; }
  console.log(r.text);
  process.exit(r.code);
}
