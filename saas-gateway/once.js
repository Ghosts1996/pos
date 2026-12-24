"use strict";
// Один и тот же запрос дважды: телефон не дождался ответа (метро, слабый
// Wi-Fi зала), человек нажал «Оформить» ещё раз — второй заказ не создаём,
// отвечаем прежним. Помним в памяти процесса: повтор приходит через секунды.

const crypto = require("crypto");

const fingerprint = (...parts) => crypto.createHash("sha256").update(JSON.stringify(parts)).digest("hex");

function createOnce({ ttlMs = 3 * 60 * 1000, max = 5000, now = () => Date.now() } = {}) {
  const seen = new Map(); // ключ → { at, promise }, по порядку добавления

  /**
   * Выполнить fn один раз; повтор с тем же ключом — тот же ответ, и пока
   * первый ещё выполняется — тоже. Не вышло — можно пробовать снова.
   * valid(ответ) — прежний ответ ещё в силе (заказ не отменили).
   */
  return async function once(key, fn, valid = null) {
    const t = now();
    for (const [k, v] of seen) {
      if (t - v.at <= ttlMs && seen.size <= max) break;
      seen.delete(k);
    }
    const hit = seen.get(key);
    if (hit) {
      const r = await hit.promise;
      if (!valid || (await valid(r))) return r;
      seen.delete(key);
    }
    const promise = Promise.resolve().then(fn);
    seen.set(key, { at: t, promise });
    promise.catch(() => { if ((seen.get(key) || {}).promise === promise) seen.delete(key); });
    return promise;
  };
}

module.exports = { createOnce, fingerprint };
