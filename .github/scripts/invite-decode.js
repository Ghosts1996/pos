// Код приглашения кассы для сборки (saas-on-demand-build.yml).
//
// Сервер шифрует код секретом BUILD_CALLBACK_SECRET («enc1:…», AES-256-GCM):
// параметры запуска и логи публичного репозитория видят все, а код открыл бы
// любому подключение «своей кассы» к заведению. Здесь код расшифровывается,
// сразу скрывается в логе (::add-mask::) и уходит в шаг сборки через
// GITHUB_OUTPUT. Старый сервер шлёт код как есть — принимаем и его.
"use strict";
const crypto = require("crypto");
const fs = require("fs");

function decodeInvite(value, secret) {
  const v = String(value || "").trim();
  if (!v.startsWith("enc1:")) return v;
  if (!secret) throw new Error("нет секрета BUILD_CALLBACK_SECRET — код приглашения не расшифровать");
  const raw = Buffer.from(v.slice(5), "base64url");
  if (raw.length < 12 + 16 + 4) throw new Error("код приглашения повреждён");
  const key = crypto.createHash("sha256").update(`zalpos-invite|${secret}`).digest();
  const d = crypto.createDecipheriv("aes-256-gcm", key, raw.subarray(0, 12));
  d.setAuthTag(raw.subarray(12, 28));
  return Buffer.concat([d.update(raw.subarray(28)), d.final()]).toString("utf8");
}

module.exports = { decodeInvite };

if (require.main === module) {
  try {
    const code = decodeInvite(process.env.INVITE_IN, process.env.INVITE_KEY);
    if (code && !/^[A-Za-z0-9]{4,32}$/.test(code)) throw new Error("неверный формат кода приглашения");
    if (code) console.log(`::add-mask::${code}`);
    if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `code=${code}\n`);
    console.log(code ? "Код приглашения получен (скрыт в логе)." : "Без кода приглашения.");
  } catch (e) {
    console.log(`::error::${e.message}`);
    process.exit(1);
  }
}
