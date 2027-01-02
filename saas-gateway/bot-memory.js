"use strict";
/**
 * Память бота заведения: о чём он уже сообщил и что видел последним.
 *
 * Сервер обновляется по нескольку раз в день, и каждый раз бот несколько
 * секунд не слушает базу. По этой памяти после запуска видно, что случилось
 * без него, — сообщаем один раз, а старое не повторяем. Файл рядом с копией
 * чеков, без имён и телефонов: только номера записей и блюд.
 */
const fs = require("fs");
const path = require("path");

const KEEP_KEYS = 3000;
const SAVE_MS = 1000;
/** Блюда, добавленные раньше, цеху уже не новость. */
const ITEMS_MS = 30 * 60 * 1000;

const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);

function createBotMemory({ file, log = console, now = () => Date.now() }) {
  let data = { v: 1, at: 0, streams: {}, items: {}, books: {} };
  try {
    const f = JSON.parse(fs.readFileSync(file, "utf8"));
    if (f && f.v === 1) data = { ...data, ...f };
  } catch (_) { /* первый запуск */ }
  const streams = new Map();
  let timer = null;
  let gone = false;
  let closing = false;

  function flush() {
    clearTimeout(timer);
    timer = null;
    if (gone) return;
    for (const [name, s] of streams) data.streams[name] = s.save();
    data.at = now();
    try {
      fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
      fs.writeFileSync(`${file}.tmp`, JSON.stringify(data), { mode: 0o600 });
      fs.renameSync(`${file}.tmp`, file);
    } catch (e) { log.error(`память бота: ${e.message}`); }
  }
  function touch() {
    if (closing) { flush(); return; } // сервер вот-вот выключится — секунды ждать нельзя
    if (timer || gone) return;
    timer = setTimeout(flush, SAVE_MS);
    if (timer.unref) timer.unref();
  }

  /**
   * Вид событий (смены, оценки…). since — когда бот начал слушать: нет
   * памяти — всё, что было раньше, считаем старым.
   */
  function stream(name, since) {
    const known = streams.get(name);
    if (known) { known.primed = false; return known; }
    const was = data.streams[name] || {};
    const wall0 = Number(was.wall) || since; // изменения новее этого времени ещё не видели
    const sent = new Set(Array.isArray(was.sent) ? was.sent : []);
    const pending = new Map(); // уходит прямо сейчас: ключ → когда запись пришла
    let wall = wall0;
    const s = {
      primed: false,
      /** Изменения → [{ doc, key }], о которых ещё не сообщали. keysOf(doc) — ключи событий записи. */
      take(changes, keysOf) {
        const boot = !s.primed;
        const from = wall;
        s.primed = true;
        const out = [];
        for (const ch of changes) {
          if (ch.type === "removed") continue;
          const at = ms(ch.doc.updateTime);
          for (const key of keysOf(ch.doc)) {
            if (!key || sent.has(key) || pending.has(key)) continue;
            if (boot && !(at >= from)) { sent.add(key); continue; }
            pending.set(key, at);
            out.push({ doc: ch.doc, key });
          }
          wall = Math.max(wall, at);
        }
        touch();
        return out;
      },
      has: (key) => sent.has(key),
      /** Сообщили (или решили не сообщать) — больше не вернёмся. */
      done(key) { pending.delete(key); sent.delete(key); sent.add(key); touch(); },
      save() {
        for (const k of sent) { if (sent.size <= KEEP_KEYS) break; sent.delete(k); }
        return { wall: Math.min(wall, ...[...pending.values()].map((x) => x || wall)), sent: [...sent] };
      },
    };
    streams.set(name, s);
    return s;
  }

  return {
    stream, touch, flush,
    /** Что цеха уже видели в открытых счетах: счёт → { строка: штук }; null — память устарела. */
    get items() { return now() - data.at < ITEMS_MS ? data.items : null; },
    setItems(id, lines) { if (lines) data.items[id] = lines; else delete data.items[id]; touch(); },
    /** Последнее известное о бронях: бронь → { s: статус, t: начало, b: стол, r: напомнили, l: опоздание }. */
    books: () => data.books,
    /** Первая выдача пришла: закрытое, пока нас не было, из памяти убираем. */
    prune(kind, ids) { for (const id of Object.keys(data[kind])) if (!ids.has(id)) delete data[kind][id]; },
    setBook(id, b) { if (b) data.books[id] = b; else delete data.books[id]; touch(); },
    /** Сервер останавливается. */
    close() { closing = true; flush(); },
    /** Бот отключён — память больше не нужна. */
    forget() { gone = true; clearTimeout(timer); fs.rmSync(file, { force: true }); },
  };
}

module.exports = { createBotMemory };
