"use strict";
/**
 * Сколько может писать и спрашивать тот, кто не работает в заведении: гость
 * (вход без пароля получает любой) или запрос совсем без входа. Правила базы
 * решают, ЧТО ему можно, здесь — СКОЛЬКО: вся база в памяти сервера, и без
 * потолка один телефон засыпал бы её записями, занял все столы бронями или
 * держал процессор запросами.
 *
 * Кассы и персонал по отдельности не ограничены — только заведение целиком
 * по объёму (venueWrite): демо и пробный период открывает любой.
 *
 * Пороги — с большим запасом для настоящего гостя, зала с одним адресом на
 * всех (Wi-Fi) и заведения, которое переносит данные из прежней программы.
 */

const MIN = 60 * 1000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;

const LIMITS = {
  docBytes: 32 * 1024, // одна запись
  grownBytes: 64 * 1024, // документ вместе с тем, что в нём уже было
  user: { writes: [300, HOUR], bytes: [1024 * 1024, HOUR] },
  address: { writes: [12000, HOUR], bytes: [12 * 1048576, HOUR], dayBytes: [48 * 1048576, DAY] },
  // Новые документы: на человека и на адрес.
  create: {
    clients: { user: [[6, HOUR]], address: [[600, HOUR], [3000, DAY]] },
    reservations: { user: [[6, HOUR], [12, DAY]], address: [[60, HOUR], [200, DAY]] },
    waitlist: { user: [[4, HOUR], [8, DAY]], address: [[60, HOUR]] },
    reviews: { user: [[5, HOUR], [10, DAY]], address: [[120, HOUR]] },
    tips: { user: [[15, HOUR]], address: [[400, HOUR]] },
    waiterCalls: { user: [[60, HOUR]], address: [[1500, HOUR]] },
    guestOrders: { user: [[60, HOUR]], address: [[1500, HOUR]] },
    giftCardClaims: { user: [[10, HOUR]], address: [[200, HOUR]] },
  },
  // Процессор на запросы и подписки, мс в минуту.
  cpu: { nobody: 5000, guest: 5000, address: 25000 },
  sessions: { nobody: 0, guest: 20 }, // 0 — считаются по адресу (щит)
  subs: { nobody: 40, guest: 150 },
  // Заведение или сеть целиком: байты за час и за сутки.
  venue: {
    demo: [[15 * 1048576, HOUR], [40 * 1048576, DAY]],
    trial: [[80 * 1048576, HOUR], [240 * 1048576, DAY]],
    active: [[300 * 1048576, HOUR], [1024 * 1048576, DAY]],
  },
};

const COL_RE = /^(?:tenants|chains)\/[^/]+\/([^/]+)\/[^/]+$/;

function createUsageLimits({ limits = LIMITS, now = () => Date.now(), onHit = () => {}, onVenueOver = () => {} } = {}) {
  const L = limits;
  const used = new Map(); // ключ → { n, reset }

  /** Прибавить n к счётчику; true — предел превышен. */
  function over(key, [max, windowMs], n = 1) {
    const t = now();
    let b = used.get(key);
    if (!b || b.reset <= t) { b = { n: 0, reset: t + windowMs }; used.set(key, b); }
    b.n += n;
    return b.n > max;
  }
  const spent = (key) => {
    const b = used.get(key);
    return b && b.reset > now() ? b.n : 0;
  };

  const tooMany = (what) => {
    onHit(what);
    return { status: 429, code: "resource-exhausted", error: "Слишком много действий подряд — подождите немного и повторите" };
  };

  /**
   * Можно ли ещё писать: null — да, иначе ответ. address — ключ адреса
   * ("" — свой, внутренний: не считаем), isNew(path) — документа ещё нет.
   */
  function write(uid, address, writes, isNew = () => true) {
    if (!uid || !Array.isArray(writes)) return null;
    let bytes = 0;
    const created = new Map();
    for (const w of writes) {
      const size = w && w.data ? JSON.stringify(w.data).length : 0;
      if (size > L.docBytes) return { status: 400, code: "invalid-argument", error: "Слишком длинный текст — сократите комментарий" };
      bytes += size;
      const m = COL_RE.exec(String((w && w.path) || ""));
      if (m && L.create[m[1]] && w.op !== "delete" && isNew(String(w.path))) created.set(m[1], (created.get(m[1]) || 0) + 1);
    }
    let bad = over(`uw|${uid}`, L.user.writes, writes.length);
    bad = over(`ub|${uid}`, L.user.bytes, bytes) || bad;
    if (address) {
      bad = over(`aw|${address}`, L.address.writes, writes.length) || bad;
      bad = over(`ab|${address}`, L.address.bytes, bytes) || bad;
      bad = over(`ad|${address}`, L.address.dayBytes, bytes) || bad;
    }
    if (bad) return tooMany("записи");
    for (const [col, n] of created) {
      const c = L.create[col];
      c.user.forEach((r, i) => { bad = over(`c${i}|${col}|u|${uid}`, r, n) || bad; });
      if (address) c.address.forEach((r, i) => { bad = over(`c${i}|${col}|a|${address}`, r, n) || bad; });
    }
    return bad ? tooMany(created.keys().next().value) : null;
  }

  /**
   * Записи персонала: place — «tenants/<id>» или «chains/<id>», kind — demo,
   * trial или active. Ответ — «временно недоступно»: касса держит записи у
   * себя и отправит позже, ничего не теряется; платформе — сигнал.
   */
  function venueWrite(place, kind, bytes) {
    const rules = L.venue[kind] || L.venue.active;
    let bad = false;
    rules.forEach((r, i) => { bad = over(`v${i}|${place}`, r, bytes) || bad; });
    if (!bad) return null;
    onHit("заведение");
    onVenueOver(place, kind);
    return { status: 503, code: "unavailable", error: "Слишком много данных за короткое время — касса отправит их позже, ничего не потеряно" };
  }

  /** Сколько процессора занял запрос (мс). */
  function cost(uid, address, ms) {
    if (!(ms > 0)) return;
    if (uid) over(`cu|${uid}`, [0, MIN], ms);
    else if (address) over(`cn|${address}`, [0, MIN], ms);
    if (address) over(`ca|${address}`, [0, MIN], ms);
  }

  /** Запросы этого человека или адреса уже заняли больше отведённого. */
  function costly(uid, address) {
    const bad = (uid ? spent(`cu|${uid}`) > L.cpu.guest : !!address && spent(`cn|${address}`) > L.cpu.nobody)
      || (!!address && spent(`ca|${address}`) > L.cpu.address);
    if (bad) onHit("процессор");
    return bad;
  }

  const maxSessions = (uid) => (uid ? L.sessions.guest : L.sessions.nobody);
  const maxSubs = (uid) => (uid ? L.subs.guest : L.subs.nobody);

  function sweep() {
    const t = now();
    for (const [k, b] of used) if (b.reset <= t) used.delete(k);
  }
  const timer = setInterval(sweep, 5 * MIN);
  if (timer.unref) timer.unref();

  return { write, venueWrite, cost, costly, maxSessions, maxSubs, sweep, size: () => used.size, stop: () => clearInterval(timer), limits: L };
}

module.exports = { createUsageLimits, LIMITS };
