"use strict";
/**
 * Очередь отправки событий наружу (вебхуки, коннекторы).
 * - Не больше parallel отправок одному получателю разом: касса вернулась в
 *   сеть с сотней чеков — приёмник не захлебнётся и не попадёт в «20 неудач».
 * - Не доставлено — повтор по расписанию retryMs. Ждущие повтора лежат в базе,
 *   а не в памяти: сервер обновляется часто, и перезапуск раньше их стирал.
 * Повтор приходит с тем же id события — получатель обрабатывает его один раз.
 */

const START_DELAY_MS = 1000;
const START_STEP_MS = 200;

/**
 * name — коллекция очереди; send({ to, tenantId, event, attempt }) →
 * "ok" (доставлено), "retry" (не вышло) или "drop" (получателя больше нет).
 */
function createOutbox({ db, admin, name, send, retryMs, parallel = 4, now = () => Date.now(), log = console }) {
  const timers = new Map(); // ключ → таймер повтора
  const lanes = new Map(); // получатель → { busy: Set, waiting: [] }
  let stopped = false;
  const ref = (key) => db().collection(name).doc(key);
  const keyOf = (rec) => `${rec.to}_${rec.event.id}`.replace(/[^A-Za-z0-9_-]/g, "-").slice(0, 200);

  function arm(key, at) {
    clearTimeout(timers.get(key));
    if (stopped) return; // остановка — запись дождётся следующего запуска
    const t = setTimeout(() => {
      timers.delete(key);
      fire(key).catch((e) => log.error(`${name} ${key}:`, e.message || e));
    }, Math.max(0, Math.min(at - now(), 2 ** 31 - 1)));
    if (t.unref) t.unref();
    timers.set(key, t);
  }

  async function save(rec, delayMs) {
    const key = keyOf(rec);
    const at = now() + delayMs;
    arm(key, at);
    await ref(key).set({
      to: rec.to, tenantId: rec.tenantId, event: JSON.stringify(rec.event), attempt: rec.attempt,
      at: admin.firestore.Timestamp.fromMillis(at),
    });
  }

  async function fire(key) {
    const d = stopped ? null : (await ref(key).get()).data();
    if (!d) return;
    await enqueue({ to: d.to, tenantId: d.tenantId, event: JSON.parse(d.event), attempt: Number(d.attempt) || 0, saved: true });
  }

  function enqueue(rec) {
    let lane = lanes.get(rec.to);
    if (!lane) lanes.set(rec.to, (lane = { busy: new Set(), waiting: [] }));
    return new Promise((resolve) => {
      lane.waiting.push({ rec, resolve });
      pump(rec.to);
    });
  }

  function pump(to) {
    const lane = lanes.get(to);
    if (!lane || stopped) return;
    while (lane.busy.size < parallel && lane.waiting.length) {
      const { rec, resolve } = lane.waiting.shift();
      lane.busy.add(rec);
      attempt(rec).catch((e) => log.error(`${name}:`, e.message || e)).then((r) => {
        lane.busy.delete(rec);
        resolve(r);
        pump(to);
      });
    }
    if (!lane.busy.size && !lane.waiting.length) lanes.delete(to);
  }

  async function attempt(rec) {
    const r = await Promise.resolve(send(rec)).catch((e) => { log.error(`${name} ${rec.to}:`, e.message || e); return "retry"; });
    if (r === "retry" && rec.attempt < retryMs.length) await save({ ...rec, attempt: rec.attempt + 1 }, retryMs[rec.attempt]);
    else if (rec.saved) await ref(keyOf(rec)).delete();
    return r;
  }

  /** После запуска сервера: что не доставлено — по очереди, а не всё разом. */
  async function start() {
    stopped = false;
    const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);
    const list = (await db().collection(name).get()).docs.map((d) => ({ key: d.id, at: ms(d.data().at) })).sort((a, b) => a.at - b.at);
    list.forEach((x, i) => arm(x.key, Math.max(x.at, now() + START_DELAY_MS + i * START_STEP_MS)));
    return list.length;
  }

  /** Остановка: что стоит в очереди и что в пути — в базу, отправим после запуска. */
  function stop() {
    stopped = true;
    for (const t of timers.values()) clearTimeout(t);
    timers.clear();
    for (const lane of lanes.values()) {
      for (const rec of [...lane.busy, ...lane.waiting.map((x) => x.rec)]) {
        save(rec, 0).catch((e) => log.error(`${name}:`, e.message || e));
        rec.saved = true;
      }
      for (const x of lane.waiting) x.resolve("retry");
    }
    lanes.clear();
  }

  /** Новое событие получателю; ответ — после первой попытки. */
  const push = (to, tenantId, event) => enqueue({ to, tenantId, event, attempt: 0 });

  return { push, start, stop };
}

module.exports = { createOutbox };
