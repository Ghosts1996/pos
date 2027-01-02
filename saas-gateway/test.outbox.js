"use strict";
// Порядок и однократность событий наружу (outbox.js, webhooks.js): тысячи
// случайных потоков — продажа, правка, возврат — с обрывами, потерянными
// ответами, отказами, остановками и падениями сервера. Сверяем приёмник:
// порядок верный, дублей нет, устаревшее не перезаписало свежее, ничего не пропало.
// STREAMS=100000 SEED=7 node test.outbox.js — дольше и на других случаях.
const assert = require("assert/strict");
const http = require("http");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createOutbox, verdictOf } = require("./outbox");
const { createWebhooks } = require("./webhooks");

const STREAMS = Number(process.env.STREAMS) || 10000;
const SEED = Number(process.env.SEED) || 1;
function random(seed) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32; }; }
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
const tick = () => new Promise((r) => setImmediate(r));
const quiet = { error() {} };

/** Приёмник: помнит номера принятых событий (повтор — не второй раз) и последнее состояние каждого чека. */
function receiver() {
  const seen = new Set();
  const last = new Map(); // чек → { seq, id, step }
  const log = [];
  return {
    log, last,
    take(to, e) {
      const k = `${to}|${e.data.id}`;
      const was = last.get(k);
      if (seen.has(`${to}|${e.id}`)) { assert.equal(was.id, e.id, "повтор пришёл после более свежего события"); return; }
      seen.add(`${to}|${e.id}`);
      if (was) {
        assert.ok(e.seq > was.seq, `${k}: устаревшее (${e.type}) после свежего (${was.type})`);
        assert.equal(e.data.step, was.step + 1, `${k}: пропущен шаг ${was.step + 1}`);
      } else assert.equal(e.data.step, 0, `${k}: первым пришёл шаг ${e.data.step}`);
      last.set(k, { seq: e.seq, id: e.id, type: e.type, step: e.data.step });
      log.push(k);
    },
  };
}

async function streams() {
  const rnd = random(SEED);
  const pickOf = (a) => a[Math.floor(rnd() * a.length)];
  const store = createLocalDb({ admin });
  const rc = receiver();
  const TO = ["a", "b", "c", "d"];
  const busy = new Map();
  const stat = { sent: 0, lostAck: 0, down: 0, reject: 0, kill: 0, stop: 0 };
  let calm = false;
  let gen = 0;
  const make = () => {
    const mine = ++gen;
    return createOutbox({ db: () => store, admin, name: "q", retryMs: [1, 2, 4], downMaxMs: 4, log: quiet, send: async ({ to, event }) => {
      if (mine !== gen) return "down"; // процесс «убит» — больше ничего не отправляет
      busy.set(to, (busy.get(to) || 0) + 1);
      try {
        assert.equal(busy.get(to), 1, "одному получателю — по одному");
        const x = calm ? 1 : rnd();
        if (x < 0.03) await wait(1); else if (x < 0.2) await tick();
        stat.sent++;
        if (x < 0.01) { stat.reject++; return verdictOf(422); }
        if (x < 0.04) { stat.down++; return verdictOf(503); }
        rc.take(to, event);
        if (x < 0.07) { stat.lostAck++; return verdictOf(0); } // принял, а ответ потерялся
        return "ok";
      } finally { busy.set(to, busy.get(to) - 1); }
    } });
  };
  let box = make();
  await box.start();
  // У каждого чека: продажа → правки → возврат. Разные чеки вперемешку.
  const open = [];
  let made = 0;
  let pushed = 0;
  const TYPES = ["order.closed", "order.updated", "order.updated", "order.refunded"];
  while (made < STREAMS || open.length) {
    for (let i = 0; i < 40 && (made < STREAMS || open.length); i++) {
      if (made < STREAMS && (open.length < 60 || rnd() < 0.5)) open.push({ id: `s${made++}`, to: pickOf(TO), step: 0, n: 1 + Math.floor(rnd() * 4) });
      const j = Math.floor(rnd() * open.length);
      const s = open[j];
      box.push(s.to, "t1", { id: `evt_${s.id}_${s.step}`, type: TYPES[s.step], createdAt: new Date().toISOString(), data: { id: s.id, step: s.step } });
      pushed++;
      if (++s.step >= s.n) open.splice(j, 1);
    }
    for (let i = 0; i < 2000 && TO.some((t) => box.waiting(t) > 60); i++) await (i < 50 ? tick() : wait(1)); // касса не быстрее приёмника
    const x = rnd();
    if (x < 0.02) { // обновление сервера
      stat.stop++; box.stop(); gen++; await wait(2); busy.clear(); box = make(); box.start();
    } else if (x < 0.04) { // сервер упал: остановиться не успел
      stat.kill++; gen++; await wait(2); busy.clear(); box = make(); box.start();
    }
  }
  calm = true;
  const end = Date.now() + 60000;
  while (Date.now() < end && (await store.collection("q").get()).size) { for (const t of TO) box.resume(t); await wait(20); }
  assert.equal((await store.collection("q").get()).size, 0, "очередь пуста");
  assert.equal(rc.log.length, pushed, "каждое событие — ровно один раз");
  box.stop();
  console.log(`outbox: ${STREAMS} потоков, ${pushed} событий, отправок ${stat.sent}: обрывов ${stat.down}, потерянных ответов ${stat.lostAck}, отказов ${stat.reject}, остановок ${stat.stop}, падений ${stat.kill} — порядок верный, дублей и потерь нет`);
}

/** Отказ одному событию держит только его чек; выключенный получатель ничего не теряет; удалённый — очередь стирается. */
async function rules() {
  const store = createLocalDb({ admin });
  const got = [];
  let answer = () => "ok";
  const box = createOutbox({ db: () => store, admin, name: "q", retryMs: [30, 30], log: quiet, send: async ({ event }) => { got.push(event.id); return answer(event); } });
  const ev = (id, order) => ({ id, type: "x", data: { id: order } });
  answer = (e) => (e.id === "bad" ? "reject" : "ok");
  box.push("a", "t", ev("bad", "1")); box.push("a", "t", ev("next", "1")); box.push("a", "t", ev("other", "2"));
  await wait(20);
  assert.deepEqual(got, ["bad", "other"], "другой чек не ждёт, продолжение этого — ждёт");
  await wait(120);
  assert.deepEqual(got, ["bad", "other", "bad", "bad", "next"], "после всех повторов — снимаем и идём дальше");
  got.length = 0;
  answer = () => "hold";
  box.push("a", "t", ev("h1", "1")); box.push("a", "t", ev("h2", "1"));
  await wait(60);
  assert.deepEqual([got, box.waiting("a")], [["h1"], 2]);
  answer = () => "ok";
  box.resume("a");
  await wait(20);
  assert.deepEqual([got, box.waiting("a")], [["h1", "h1", "h2"], 0]);
  answer = () => "drop";
  box.push("a", "t", ev("d1", "1")); box.push("a", "t", ev("d2", "2"));
  await wait(20);
  assert.equal((await store.collection("q").get()).size, 0);
  assert.deepEqual([200, 204, 400, 422, 409, 401, 404, 429, 500, 0].map(verdictOf), ["ok", "ok", "reject", "reject", "reject", "down", "down", "down", "down", "down"]);
  box.stop();
}

/** Весь путь: касса пишет чеки (в том числе закрытые без связи), сервер падает и обновляется — приёмнику всё по разу и по порядку. */
async function venue() {
  const rnd = random(SEED + 1);
  const store = createLocalDb({ admin });
  const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  const got = new Map(); // чек → [типы по порядку]
  const ids = new Map();
  let calm = false;
  const srv = http.createServer((req, res) => {
    let b = "";
    req.on("data", (c) => (b += c));
    req.on("end", () => {
      const e = JSON.parse(b);
      const x = calm ? 1 : rnd();
      if (x < 0.05) { res.statusCode = 503; return res.end(); }
      if (!ids.has(e.id)) { ids.set(e.id, e); got.set(e.data.id, [...(got.get(e.data.id) || []), e.type]); }
      if (x < 0.1) return req.socket.destroy(); // принял, но ответить не успел
      return res.end("ok");
    });
  });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const deps = {
    db: () => store, admin, secretKey: () => "k", encrypt: (k, v) => v, decrypt: (k, v) => v, allowHttp: true, allowPrivate: true, retryMs: [5, 10],
    verifyAuth: async () => ({ uid: "u" }), parseJsonBody: async (r) => r.body, sendJson: () => {}, HttpError: Error, requireTenantRole: async () => {},
  };
  await store.collection("webhooks").doc("h1").set({ tenantId: "v", url: `http://127.0.0.1:${srv.address().port}/`, events: ["order.closed", "order.refunded", "shift.closed"], secretEnc: "s", active: true });
  let hooks = createWebhooks(deps);
  await hooks.startFromNow("v");
  hooks.start();
  await wait(30);
  const ses = store.collection("tenants").doc("v").collection("sessions");
  const want = new Map();
  let downs = 0;
  for (let i = 0; i < 400; i++) {
    const id = `c${i}`;
    const ago = rnd() < 0.3 ? rnd() * 10 * 86400e3 : rnd() * 60e3; // треть чеков закрыта без связи, до десяти дней назад
    const closed = { status: "closed", closedAt: T(Date.now() - ago), orderItems: [], paymentCash: i };
    const refunded = { refunded: true, refundedAt: T(Date.now() - ago * rnd()) };
    const x = rnd();
    want.set(id, x < 0.7 ? ["order.closed"] : ["order.closed", "order.refunded"]);
    const away = rnd() < 0.04; // сервер в эту секунду перезапускается
    // Чек уже в базе, а слежение о нём ещё не узнало — и тут остановка (медленный сервер).
    if (away) { downs++; for (const t = Date.now(); Date.now() < t + 3;); if (rnd() < 0.5) hooks.stop(); else for (const u of [...hooks._watchers.values()].flat()) u(); await wait(2); }
    if (x < 0.7) await ses.doc(id).set(closed);
    else if (x < 0.85) await ses.doc(id).set({ ...closed, ...refunded }); // и продажа, и возврат — без связи
    else { await ses.doc(id).set(closed); if (!away) await wait(rnd() * 4); await ses.doc(id).update(refunded); }
    if (rnd() < 0.2) await ses.doc(id).update({ fiscalReceiptPrinted: true });
    if (away) { if (hooks._watchers.size) hooks.stop = () => {}; hooks = createWebhooks(deps); hooks.start();
      if (rnd() < 0.3) { await wait(rnd() * 2); hooks.stop(); hooks = createWebhooks(deps); hooks.start(); } // и сразу ещё раз: первая выдача не успела прийти
      await wait(5); }
  }
  calm = true;
  const end = Date.now() + 40000;
  while (Date.now() < end && (await store.collection("webhookQueue").get()).size) await wait(50);
  await wait(200);
  for (const [id, types] of want) assert.deepEqual(got.get(id), types, `${id}: ${JSON.stringify(got.get(id))}`);
  for (const e of ids.values()) if (e.type === "order.closed") assert.equal(e.createdAt, e.data.closedAt, "время события — когда закрыли чек, а не когда пришёл");
  assert.equal(ids.size, [...want.values()].flat().length, "лишних событий нет");
  hooks.stop();
  srv.close();
  console.log(`вебхуки: 400 чеков, ${ids.size} событий, перезапусков ${downs} — каждое один раз и по порядку`);
}

(async () => { await rules(); await streams(); await venue(); process.exit(0); })().catch((e) => { console.error(e); process.exit(1); });
