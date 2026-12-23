"use strict";
/**
 * Файлы, которые присылают люди (логотипы, фото меню, вложения в поддержку):
 * на заведение — не больше отведённого места, и никогда — до последних
 * гигабайт диска. Диск общий с базой: кончится место — кассы не смогут
 * сохранить чеки, поэтому фотографии отказывают первыми.
 */
const fs = require("fs");
const path = require("path");

const MB = 1024 * 1024;
const MIN_FREE = 1536 * MB;
const CACHE_MS = 15 * 60 * 1000;
/** Сколько места под фото у заведения: демо, пробный период, оплачено. */
const VENUE_BYTES = { demo: 30 * MB, trial: 250 * MB, active: 1024 * MB };

const sizes = new Map(); // папка → { at, bytes }

async function dirBytes(dir) {
  let total = 0;
  const walk = async (d, depth) => {
    const list = await fs.promises.readdir(d, { withFileTypes: true }).catch(() => []);
    for (const e of list) {
      const p = path.join(d, e.name);
      if (e.isDirectory() && depth < 6) await walk(p, depth + 1);
      else if (e.isFile()) total += (await fs.promises.stat(p).catch(() => ({ size: 0 }))).size;
    }
  };
  await walk(dir, 0);
  return total;
}

function tooBig(message, status) {
  const e = new Error(message);
  e.status = status;
  return e;
}

/** Свободно на диске, байт (не узнать — считаем, что место есть). */
async function freeBytes(dir) {
  for (let d = dir; ; d = path.dirname(d)) {
    try { const s = await fs.promises.statfs(d); return s.bavail * s.bsize; } catch (_) { /* папки ещё нет — смотрим выше */ }
    if (path.dirname(d) === d) return Number.POSITIVE_INFINITY;
  }
}

/** Можно ли положить в папку ещё add байт. Нельзя — ошибка с понятным текстом. */
async function reserve(dir, add, max, { minFree = MIN_FREE, free = freeBytes, now = Date.now } = {}) {
  if ((await free(dir)) - add < minFree) throw tooBig("На сервере сейчас мало места для файлов — попробуйте позже, мы уже знаем", 507);
  let s = sizes.get(dir);
  if (!s || now() - s.at > CACHE_MS) {
    s = { at: now(), bytes: await dirBytes(dir) };
    if (sizes.size > 5000) sizes.clear();
    sizes.set(dir, s);
  }
  if (s.bytes + add > max) {
    throw tooBig(`Место под файлы закончилось (${Math.round(max / MB)} МБ) — удалите лишние фото или напишите в поддержку`, 413);
  }
  s.bytes += add;
}

module.exports = { reserve, dirBytes, freeBytes, VENUE_BYTES, MIN_FREE, MB };
