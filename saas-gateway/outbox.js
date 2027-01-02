"use strict";
/**
 * Очередь отправки событий наружу (вебхуки, коннекторы).
 * - Событие сначала ложится в базу и только потом уходит: сервер можно
 *   перезапустить или выключить в любую секунду — ничего не пропадёт.
 * - Одному получателю — по одному и по порядку: возврат не обгонит продажу,
 *   старый повтор не придёт после свежих данных. У каждого события есть
 *   номер seq — он только растёт, получатель может отбросить устаревшее.
 * - Получатель не отвечает (нет связи, 5xx, неверный ключ) — ждёт вся его
 *   очередь: retryMs, дальше раз в час. Ничего не выбрасываем.
 * - Получатель отказал именно этому событию (400, 422…) — откладываем его и
 *   всё про тот же чек, бронь или блюдо; остальное идёт дальше. Отказ после
 *   всех повторов — событие снимаем.
 * Повтор приходит с тем же id события — получатель обрабатывает его один раз.
 */

const START_DELAY_MS = 1000;
const START_STEP_MS = 200;
const DOWN_MAX_MS = 3600e3;
// Дольше касса без связи не работает — и очередь выключенного получателя не держим.
const KEEP_MS = 15 * 86400e3;
const REJECTED = new Set([400, 406, 409, 413, 415, 422]);

/** Ответ получателя → что делать с событием. */
const verdictOf = (status) => (status >= 200 && status < 300 ? "ok" : REJECTED.has(status) ? "reject" : "down");

/**
 * name — коллекция очереди; send({ to, tenantId, event, attempt }) →
 * "ok" — доставлено; "down" — получатель недоступен; "reject" — отказал этому
 * событию; "hold" — получатель выключен, подождём resume(); "drop" — удалён.
 */
function createOutbox({ db, admin, name, send, retryMs, now = () => Date.now(), log = console, downMaxMs = DOWN_MAX_MS }) {
  const lanes = new Map(); // получатель → { items, busy, held, timer, tries }
  let stopped = false;
  let ready = true; // пока читаем очередь из базы, новое ждёт за старым
  let lastSeq = 0;
  let run = 0;
  const ref = (key) => db().collection(name).doc(key);
  const keyOf = (to, event) => `${to}_${event.id}`.replace(/[^A-Za-z0-9_-]/g, "-").slice(0, 200);
  /** О чём событие: чек и его возврат, бронь и её перенос — одно и то же. */
  const objectOf = (e) => String((e.data && e.data.id) || e.type);
  const nextSeq = () => (lastSeq = Math.max(lastSeq + 1, now() * 1000));
  const oops = (what) => (e) => log.error(`${name} ${what}:`, (e && e.message) || e);

  function laneOf(to) {
    let lane = lanes.get(to);
    if (!lane) lanes.set(to, (lane = { to, items: [], busy: null, held: false, timer: null, tries: 0 }));
    return lane;
  }

  function pause(lane, ms) {
    clearTimeout(lane.timer);
    lane.timer = setTimeout(() => { lane.timer = null; pump(lane); }, Math.max(0, Math.min(ms, 2 ** 31 - 1)));
    if (lane.timer.unref) lane.timer.unref();
    settle(lane);
  }
  /** Кто ждал первой попытки — дальше не ждёт: событие в базе и уйдёт само. */
  const settle = (lane) => { for (const it of lane.items) it.resolve("waiting"); };

  function take(lane, it) {
    const i = lane.items.indexOf(it);
    if (i >= 0) lane.items.splice(i, 1);
    return ref(it.key).delete().catch(oops(it.key));
  }

  function pump(lane) {
    if (stopped || !ready || lane.busy || lane.held || lane.timer) return;
    const wait = new Set(); // отложенные чеки, брони, блюда: их продолжение ждёт
    const it = lane.items.find((x) => {
      if (x.parked || wait.has(x.object)) { wait.add(x.object); return false; }
      return true;
    });
    if (!it) { if (lane.items.length) settle(lane); else lanes.delete(lane.to); return; }
    lane.busy = it;
    attempt(lane, it).catch(oops(lane.to)).then(() => {
      lane.busy = null;
      if (alive(lane)) pump(lane);
    });
  }

  const alive = (lane) => lanes.get(lane.to) === lane;

  async function attempt(lane, it) {
    await it.saved;
    const r = await Promise.resolve(send({ to: lane.to, tenantId: it.tenantId, event: it.event, attempt: it.attempt }))
      .catch((e) => { oops(lane.to)(e); return "down"; });
    if (r === "ok") { lane.tries = 0; await take(lane, it); return it.resolve(r); }
    if (r === "drop") {
      await Promise.all([...lane.items].map((x) => { x.resolve(r); return take(lane, x); }));
      return undefined;
    }
    it.resolve(r);
    if (!alive(lane)) return undefined; // остановили: запись в базе, уйдёт после запуска
    if (r === "hold") { lane.held = true; return settle(lane); }
    it.attempt++;
    if (r !== "reject") {
      pause(lane, Math.min(retryMs[Math.min(lane.tries++, retryMs.length - 1)] ?? downMaxMs, downMaxMs));
      return ref(it.key).update({ attempt: it.attempt }).catch(oops(it.key));
    }
    lane.tries = 0;
    if (it.rejects >= retryMs.length) return take(lane, it);
    it.parked = setTimeout(() => { it.parked = null; pump(lane); }, retryMs[it.rejects++]);
    if (it.parked.unref) it.parked.unref();
    return ref(it.key).update({ attempt: it.attempt, rejects: it.rejects }).catch(oops(it.key));
  }

  /**
   * Новое событие получателю. Ответ — после первой попытки (или сразу, если
   * очередь стоит); поле saved — когда событие уже в базе.
   */
  function push(to, tenantId, event) {
    const lane = laneOf(to);
    const key = keyOf(to, event);
    const twin = lane.items.find((x) => x.key === key);
    if (twin) return twin.done;
    const seq = nextSeq();
    const it = { key, tenantId, event: { ...event, seq }, seq, object: objectOf(event), attempt: 0, rejects: 0, parked: null };
    it.done = new Promise((resolve) => { it.resolve = resolve; });
    it.saved = ref(key).set({
      to, tenantId, event: JSON.stringify(it.event), seq, attempt: 0, rejects: 0, at: admin.firestore.Timestamp.fromMillis(now()),
    }).catch(oops(key));
    it.done.saved = it.saved;
    lane.items.push(it);
    if (lane.held || lane.timer || stopped) it.resolve("waiting");
    pump(lane);
    return it.done;
  }

  /** После запуска сервера: что не доставлено — по порядку, получатели по очереди. */
  async function start() {
    stopped = false;
    ready = false;
    const mine = ++run;
    const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);
    try {
      const old = [];
      for (const doc of (await db().collection(name).get()).docs) {
        const d = doc.data();
        let event = null;
        try { event = JSON.parse(d.event); } catch (_) { /* испорченная запись */ }
        const seq = Number(d.seq) || (Date.parse((event || {}).createdAt) || ms(d.at)) * 1000;
        if (!event || !d.to || seq < (now() - KEEP_MS) * 1000) { await doc.ref.delete(); continue; }
        old.push({ to: String(d.to), key: doc.id, tenantId: d.tenantId, event: event.seq ? event : { ...event, seq }, seq, object: objectOf(event),
          attempt: Number(d.attempt) || 0, rejects: Number(d.rejects) || 0, parked: null, saved: Promise.resolve(), resolve: () => {} });
      }
      if (mine !== run) return 0;
      old.sort((a, b) => a.seq - b.seq);
      const fresh = new Map();
      for (const it of old) {
        const lane = laneOf(it.to);
        if (lane.items.some((x) => x.key === it.key)) continue;
        lane.items.push(it);
        fresh.set(it.to, lane);
      }
      let i = 0;
      for (const lane of fresh.values()) {
        lane.items.sort((a, b) => a.seq - b.seq);
        pause(lane, START_DELAY_MS + i++ * START_STEP_MS);
      }
      lastSeq = Math.max(lastSeq, old.length ? old[old.length - 1].seq : 0);
      return old.length;
    } finally {
      if (mine === run) { ready = true; for (const lane of [...lanes.values()]) pump(lane); }
    }
  }

  /** Остановка: всё недоставленное уже в базе — отправим после запуска. */
  function stop() {
    stopped = true;
    run++;
    for (const lane of lanes.values()) {
      clearTimeout(lane.timer);
      for (const it of lane.items) { clearTimeout(it.parked); it.resolve("waiting"); }
    }
    lanes.clear();
  }

  /** Получателя включили снова или поправили адрес — не ждём, пробуем сразу. */
  function resume(to) {
    const lane = lanes.get(to);
    if (!lane) return;
    lane.held = false;
    lane.tries = 0;
    clearTimeout(lane.timer);
    lane.timer = null;
    pump(lane);
  }

  /** Сколько событий ждёт отправки получателю. */
  const waiting = (to) => (lanes.get(to) ? lanes.get(to).items.length : 0);

  return { push, start, stop, resume, waiting };
}

module.exports = { createOutbox, verdictOf };
