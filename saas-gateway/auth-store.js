"use strict";
/**
 * Хранилище входов людей (own-auth.js): SQLite рядом с прежним auth-db.json.
 *
 * Раньше при каждом входе и продлении переписывался весь файл: при 20 тысячах
 * гостей это 10 МБ и пауза всего сервера на десятую долю секунды — чем больше
 * гостей, тем чаще и дольше. Теперь пишется только изменённое и сразу.
 *
 * auth-db.json остаётся копией в прежнем виде — для резервных копий и для
 * возврата на прежнюю версию сервера: обновляется раз в 10 минут, если что-то
 * поменялось, и при остановке. Файл поменяли не мы (поработала прежняя версия,
 * восстановили из копии) — берём данные из него, прежний SQLite — в сторону.
 */
const fs = require("fs");
const path = require("path");

const STAMP = "_authFile/json";

function createAuthStore({ admin, file, everyMs = 10 * 60 * 1000, log = (t) => console.log(t) }) {
  const { createDataStore } = require("./data-server");
  const sqlite = `${file.replace(/\.json$/i, "")}.sqlite`;
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });

  const statOf = () => {
    try { const s = fs.statSync(file); return { mtimeMs: Math.round(s.mtimeMs), size: s.size }; } catch (_) { return null; }
  };
  const open = () => createDataStore({ admin, file: sqlite });

  let store = open();
  const known = store.raw(STAMP);
  const now = statOf();
  if (now && (!known || known.mtimeMs !== now.mtimeMs || known.size !== now.size)) {
    let docs = null;
    try { docs = JSON.parse(fs.readFileSync(file, "utf8")).docs || null; } catch (e) { log(`own-auth: ${path.basename(file)} не прочитан (${e.message || e})`); }
    if (docs) {
      if (known) {
        // Прежняя база не нужна, но и не стирается: лежит рядом до следующего раза.
        store.close();
        for (const s of ["", "-wal", "-shm"]) { try { fs.renameSync(sqlite + s, `${sqlite}.old${s}`); } catch (_) { /* нет такого файла */ } }
        store = open();
      }
      let n = 0;
      for (const [p, d] of Object.entries(docs)) { store.write(p, store.unwire(d), {}); n++; }
      store.write(STAMP, now, {});
      store.flushSync();
      log(`own-auth: входы взяты из ${path.basename(file)}: ${n}`);
    } else if (!known && !store.count()) {
      throw new Error(`${file} повреждён, а другой копии входов нет — восстановите файл из резервной копии`);
    }
  }

  const inner = store.flushSync;
  let saved = statOf() ? store.changes() : -1; // какое состояние лежит в копии

  /** Копия в auth-db.json (прежний вид). */
  function exportJson() {
    inner();
    if (store.changes() === saved) return false;
    store.exportTo(file, (p) => p !== STAMP);
    store.write(STAMP, statOf(), {});
    saved = store.changes();
    inner();
    return true;
  }

  // Долгая копия (входов стало много) — реже: не больше 0,05 % времени.
  let at = 0;
  let took = 0;
  const timer = setInterval(() => {
    if (Date.now() - at < took * 2000) return;
    const t0 = performance.now();
    try { if (exportJson()) { at = Date.now(); took = performance.now() - t0; } } catch (e) { console.error(`own-auth: копия ${path.basename(file)}: ${e.message || e}`); }
  }, everyMs);
  if (timer.unref) timer.unref();

  store.exportJson = exportJson;
  store.stop = () => clearInterval(timer);
  return store;
}

module.exports = { createAuthStore };
