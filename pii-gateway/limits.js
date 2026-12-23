"use strict";
/**
 * Сколько раз в час гость (вход без пароля получает любой) может обратиться к
 * справочнику: без потолка один телефон перебирал бы номера «есть ли такой
 * гость» и засыпал базу записями. Персонал и касса не ограничиваются.
 * Пороги — с запасом для зала, где все сидят с одного адреса (Wi-Fi).
 */
const HOUR = 60 * 60 * 1000;

// операция → [на человека, на адрес] в час
const LIMITS = {
  phone: [30, 600], // «занят ли номер» и сохранение номера в профиле
  write: [60, 3000], // профиль, контакты броней и заказов, согласия
  read: [600, 20000],
};

/** Свой сервер и частные сети не считаем: адрес тогда не говорит, кто это. */
const outside = (ip) => !!ip && !/^(127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|::1$|::ffff:127\.|fe80:|f[cd])/i.test(ip) && ip !== "unknown";

function createLimits({ limits = LIMITS, now = () => Date.now() } = {}) {
  const used = new Map(); // ключ → { n, reset }
  let sweptAt = now();

  function hit(key, max) {
    const t = now();
    let b = used.get(key);
    if (!b || b.reset <= t) { b = { n: 0, reset: t + HOUR }; used.set(key, b); }
    b.n += 1;
    return b.n > max;
  }

  /** true — превышено. */
  function over(op, uid, ip) {
    const [perUser, perIp] = limits[op] || limits.read;
    const t = now();
    if (t - sweptAt > 10 * 60 * 1000) {
      sweptAt = t;
      for (const [k, b] of used) if (b.reset <= t) used.delete(k);
    }
    const a = uid ? hit(`${op}|u|${uid}`, perUser) : false;
    const b = outside(ip) ? hit(`${op}|a|${ip}`, perIp) : false;
    return a || b;
  }

  return { over, size: () => used.size };
}

module.exports = { createLimits, LIMITS, outside };
