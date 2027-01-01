// Шифрует файл для нашего сервера: артефакты открытого репозитория видят все.
//   node handoff.js "<куда>" файл результат   (ключ — HANDOFF_KEY)
// Формат: "ZHO1", длина заголовка (4 байта), заголовок JSON, iv (12), шифр, метка (16).
// Открывает saas-gateway/pull-github.js; чужой или подменённый файл не пройдёт.
"use strict";
const crypto = require("crypto");
const fs = require("fs");
const { pipeline } = require("stream/promises");

async function seal(target, from, to, secret) {
  if (!secret) throw new Error("нет секрета BUILD_CALLBACK_SECRET — файл не зашифровать");
  const head = Buffer.from(JSON.stringify({ target, size: fs.statSync(from).size }));
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv("aes-256-gcm", crypto.createHash("sha256").update(`zalpos-handoff|${secret}`).digest(), iv);
  c.setAAD(head);
  const len = Buffer.alloc(4);
  len.writeUInt32BE(head.length);
  fs.writeFileSync(to, Buffer.concat([Buffer.from("ZHO1"), len, head, iv]));
  await pipeline(fs.createReadStream(from), c, fs.createWriteStream(to, { flags: "a" }));
  fs.appendFileSync(to, c.getAuthTag());
}

module.exports = { seal };
if (require.main === module) {
  const [target, from, to] = process.argv.slice(2);
  seal(target, from, to, process.env.HANDOFF_KEY).catch((e) => { console.log(`::error::${e.message}`); process.exit(1); });
}
