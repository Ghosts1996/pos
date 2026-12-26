"use strict";
/**
 * Снимок от пользователя — до того, как его откроет распознаватель. Файл в
 * сотни килобайт может описывать картинку в сотни мегапикселей: распаковка
 * съела бы всю память сервера. А программа подготовки снимков узнаёт формат по
 * содержимому — поэтому принимаем только настоящие JPEG, PNG и WebP.
 */
const MAX_PIXELS = 24e6; // с запасом: касса и кабинет присылают до 4 Мп, телефон снимает 12

/** JPEG, PNG, WebP → {type, width, height}; не они — width 0. */
function imageSize(buf) {
  const none = { width: 0, height: 0 };
  if (!Buffer.isBuffer(buf) || buf.length < 30) return none;
  if (buf.readUInt32BE(0) === 0x89504e47) return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
  if (buf.toString("latin1", 0, 4) === "RIFF" && buf.toString("latin1", 8, 12) === "WEBP") {
    const kind = buf.toString("latin1", 12, 16);
    if (kind === "VP8X") return { width: buf.readUIntLE(24, 3) + 1, height: buf.readUIntLE(27, 3) + 1 };
    if (kind === "VP8 ") return { width: buf.readUInt16LE(26) & 0x3fff, height: buf.readUInt16LE(28) & 0x3fff };
    if (kind === "VP8L") { const b = buf.readUInt32LE(21); return { width: (b & 0x3fff) + 1, height: ((b >>> 14) & 0x3fff) + 1 }; }
    return none;
  }
  if (buf[0] === 0xff && buf[1] === 0xd8) {
    let i = 2;
    while (i + 9 < buf.length) {
      if (buf[i] !== 0xff) { i++; continue; }
      const m = buf[i + 1];
      const len = buf.readUInt16BE(i + 2);
      if ((m >= 0xc0 && m <= 0xc3) || (m >= 0xc5 && m <= 0xc7) || (m >= 0xc9 && m <= 0xcb) || (m >= 0xcd && m <= 0xcf)) {
        return { width: buf.readUInt16BE(i + 7), height: buf.readUInt16BE(i + 5) };
      }
      i += 2 + len;
    }
  }
  return none;
}

const typeOf = (buf) => (buf[0] === 0x89 ? "png" : buf[0] === 0xff ? "jpg" : "webp");

/** Можно ли открывать: {type, width, height} или null. */
function safeImage(buf) {
  const { width, height } = imageSize(buf);
  return width > 0 && height > 0 && width * height <= MAX_PIXELS ? { type: typeOf(buf), width, height } : null;
}

module.exports = { imageSize, safeImage, MAX_PIXELS };
