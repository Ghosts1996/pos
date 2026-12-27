"use strict";
/**
 * Предохранитель: сервер сам не закроет и не сотрёт много заведений разом.
 *
 *  clock — верно ли время на сервере. Часы виртуальной машины могут прыгнуть
 *    вперёд — тогда «закончились» бы все подписки сразу, а за ними и сроки
 *    хранения данных. Время сверяем с ответами чужих серверов (заголовок
 *    Date); между сверками — по счётчику процессора, его прыжок не трогает.
 *  hold — закрывается или стирается подозрительно много: ничего не делаем двое
 *    суток и зовём администраторов. Правда так и надо — пройдёт само после них.
 */
const MIN = 60000;
const HOUR = 60 * MIN;
const DRIFT_MS = 10 * MIN;
const HOLD_MS = 48 * HOUR;
const HOSTS = ["https://ya.ru/", "https://mail.ru/", "https://auth.robokassa.ru/"];

function createMassGuard({
  db, admin, alarm = () => {}, fetchImpl = fetch, now = () => Date.now(),
  tick = () => Number(process.hrtime.bigint() / 1000000n), hosts = HOSTS, log = console,
}) {
  let good = null; // { wall, mono } — последняя удачная сверка
  let asked = 0;
  let told = 0;
  const ref = () => db().collection("platformStatus").doc("massGuard");

  /** Насколько спешат часы, мс; null — спросить не у кого. */
  async function drift() {
    const seen = (await Promise.all(hosts.map(async (h) => {
      try {
        const t0 = now();
        const r = await fetchImpl(h, { method: "HEAD", redirect: "manual", signal: AbortSignal.timeout(8000) });
        const at = Date.parse(r.headers.get("date") || "");
        return Number.isFinite(at) ? (t0 + now()) / 2 - at : null;
      } catch (_) { return null; }
    }))).filter((x) => x !== null).sort((a, b) => a - b);
    // Один сервер может и сам ошибаться: верим, когда согласны двое.
    for (let i = 1; i < seen.length; i++) if (seen[i] - seen[i - 1] < MIN) return (seen[i] + seen[i - 1]) / 2;
    return null;
  }

  /** "ok" | "bad" | "unknown". */
  async function clock() {
    if (good) {
      const same = Math.abs((now() - good.wall) - (tick() - good.mono)) < DRIFT_MS;
      if (same && tick() - good.mono < 6 * HOUR) return "ok";
      if (!same) good = null;
    }
    if (tick() - asked < 5 * MIN && asked) return "unknown";
    const d = await drift();
    if (d === null) { asked = tick(); return "unknown"; }
    if (Math.abs(d) < DRIFT_MS) { good = { wall: now(), mono: tick() }; asked = 0; return "ok"; }
    log.error(`mass-guard: часы сервера ${d > 0 ? "спешат" : "отстают"} на ${Math.round(Math.abs(d) / MIN)} мин`);
    if (!told || tick() - told > 6 * HOUR) {
      told = tick();
      alarm(`🕰 <b>На сервере неверное время</b>\nЧасы ${d > 0 ? "спешат" : "отстают"} на ${Math.round(Math.abs(d) / MIN)} мин. Пока это так, сервер не закрывает заведения и не удаляет данные. Исправить: на сервере <code>timedatectl set-ntp true</code>.`);
    }
    return "bad";
  }

  /**
   * Не слишком ли много разом. kind — "close" | "purge", n — сколько собираемся,
   * total — из скольких. true — подождать. Ждём с первого раза, как стало много.
   */
  async function hold(kind, n, total) {
    const d = (await ref().get()).data() || {};
    const since = Number(d[kind] || 0);
    if (n <= 3 || n <= total * 0.3) {
      if (since) await ref().set({ [kind]: 0 }, { merge: true });
      return false;
    }
    // Отметка «из будущего» — часы уже поправили: отсчёт сначала.
    if (since && since <= now()) return now() - since < HOLD_MS;
    await ref().set({ [kind]: now(), [`${kind}At`]: admin.firestore.Timestamp.fromMillis(now()) }, { merge: true });
    alarm(kind === "close"
      ? `🚨 <b>Подписка закончилась сразу у многих: ${n} из ${total}</b>\nЭто похоже на сбой, поэтому никого не закрываем двое суток. Проверьте Панель → «Заведения». Если всё верно, делать ничего не нужно.`
      : `🚨 <b>Сразу у многих вышел срок хранения данных: ${n} из ${total}</b>\nЭто похоже на сбой, поэтому двое суток ничего не удаляем. Проверьте Панель → «Заведения». Если всё верно, делать ничего не нужно.`);
    return true;
  }

  return { clock, hold, drift };
}

module.exports = { createMassGuard, HOLD_MS, DRIFT_MS };
