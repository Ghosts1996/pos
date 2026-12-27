"use strict";
// Сервер данных (data-server.js): записи на диске раньше ответа кассе,
// «документа нет» после перезапуска, память удалённых, медленный читатель.
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const admin = require("firebase-admin");
const ds = require("./data-server");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "data-srv-"));
const rulesSource = fs.readFileSync(path.join(__dirname, "..", "saas", "firestore.rules"), "utf8");
const T = "tenants/t1";
const SEED = {
  "tenants/t1": { name: "Кафе", status: "active" },
  "tenantMembers/t1_till": { tenantId: "t1", userId: "till", role: "employee", status: "active" },
  "tenantMembers/t1_boss": { tenantId: "t1", userId: "boss", role: "owner", status: "active" },
  [`${T}/tables/a`]: { name: "Стол А" }, [`${T}/tables/b`]: { name: "Стол Б" },
};

let n = 0;
const ok = (name) => { n++; console.log(`✓ ${name}`); };

function open(file, guard = {}) {
  const store = ds.createDataStore({ admin, file });
  const secure = ds.createSecureDb({ store, rulesSource, admin });
  const api = ds.createDataApi({
    store, secure, guard, HttpError: Error,
    verifyAuth: async (r) => ({ uid: r.uid, exp: Math.floor(Date.now() / 1000) + 3600 }),
    parseJsonBody: async (r) => r.body,
    sendJson: (res, status, obj) => { res.status = status; res.json = obj; },
  });
  const call = async (uid, route, body) => {
    const res = {};
    await api.routes[route]({ uid, headers: { authorization: `Bearer ${uid}` }, body }, res);
    return res;
  };
  return { store, api, call };
}
const saved = (file) => {
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(file);
  const m = new Map(db.prepare("SELECT path, data FROM docs").all().map((r) => [r.path, JSON.parse(r.data)]));
  db.close();
  return m;
};

/** Поддельное соединение потока: что записано и сколько не прочитано. */
function stream(backlog = 0) {
  const s = {
    out: [], ended: false, killed: false, writableLength: backlog, handlers: {},
    writeHead() {}, write(t) { this.out.push(t); return true; }, end() { this.ended = true; }, destroy() { this.killed = true; },
    on(e, f) { this.handlers[e] = f; return this; }, once(e, f) { this.handlers[e] = f; return this; },
  };
  s.events = () => s.out.filter((x) => x.startsWith("data: ")).map((x) => JSON.parse(x.slice(6)));
  return s;
}
const tick = () => new Promise((r) => setTimeout(r, 20));

(async () => {
  const file = path.join(dir, "data.sqlite");
  let s = open(file);
  for (const [p, d] of Object.entries(SEED)) s.store.write(p, d, {});

  // Ответ «принято» — только когда запись на диске: касса убирает чек из очереди.
  let r = await s.call("till", "/db/commit", { key: "batch-key-000001", writes: [{ op: "set", path: `${T}/auditLog/c1`, data: { type: "x", sum: 5 } }] });
  assert.strictEqual(r.status, 200);
  assert.strictEqual(saved(file).get(`${T}/auditLog/c1`).sum, 5);
  // Диск не принял — «позже»; повтор тем же ключом второй раз не применяется.
  const flush = s.store.flushSync;
  s.store.flushSync = () => { throw new Error("database or disk is full"); };
  const err = console.error;
  console.error = (...a) => { if (a[0] instanceof Error) err(...a); };
  const inc = { key: "batch-key-000002", writes: [{ op: "set", merge: true, path: `${T}/auditLog/c2`, data: { type: "x", n: { __op: "increment", value: 1 } } }] };
  r = await s.call("till", "/db/commit", inc);
  assert.deepStrictEqual([r.status, r.json.code], [503, "unavailable"]);
  r = await s.call("till", "/db/commit", inc);
  assert.strictEqual(r.status, 503);
  console.error = err;
  s.store.flushSync = flush;
  r = await s.call("till", "/db/commit", inc);
  assert.strictEqual(r.status, 200);
  assert.strictEqual(saved(file).get(`${T}/auditLog/c2`).n, 1);
  ok("запись на диске раньше ответа; диск полон — касса повторит, второй раз не применится");

  // Два гостя бронируют один стол в одну секунду — стол достаётся одному.
  {
    const at = (h) => ({ __ts: Date.UTC(2027, 0, 5) + h * 3600000 });
    const time = admin.firestore.Timestamp;
    const booking = (uid, table, hour, more = {}) => ({
      clientUid: uid, status: "new", tableId: table, tableName: table, guestName: "", phone: "", guestsCount: 2, durationMinutes: 90,
      startTime: ds.toWire(time.fromMillis(at(hour).__ts)), preOrder: [], sessionId: "", ...more,
    });
    const ask = (uid, id, d, key) => {
      s.store.write(`${T}/contactReceipts/reservation_${id}`, { uid }, {});
      return s.call(uid, "/db/commit", { ...(key ? { key } : {}), writes: [{ op: "set", path: `${T}/reservations/${id}`, data: d }] });
    };
    for (const g of ["g1", "g2", "g3"]) s.store.write(`${T}/clients/${g}`, { visits: 0 }, {});
    const both = await Promise.all([ask("g1", "r1", booking("g1", "a", 15), "booking-key-000001"), ask("g2", "r2", booking("g2", "a", 16))]);
    assert.deepStrictEqual(both.map((x) => x.status), [200, 409], JSON.stringify(both.map((x) => x.json)));
    assert.strictEqual(both[1].json.code, "table-busy");
    assert.strictEqual((await ask("g1", "r1", booking("g1", "a", 15), "booking-key-000001")).status, 200, "ответ потерялся — повтор своей брони не «занят»");
    assert.strictEqual((await ask("g2", "r3", booking("g2", "b", 16))).status, 200, "соседний стол свободен");
    assert.strictEqual((await ask("g3", "r4", booking("g3", "a", 16.5))).status, 200, "встык, минута в минуту за первой бронью — можно");
    assert.strictEqual((await ask("g2", "r5", booking("g2", "", 15))).status, 200, "без стола — подберёт хостес");
    // Персонал решает сам: вторую бронь на тот же стол кассе не запрещаем.
    r = await s.call("till", "/db/commit", { writes: [{ op: "set", path: `${T}/reservations/r6`, data: booking("", "a", 15) }] });
    assert.strictEqual(r.status, 200);
    s.store.write(`${T}/reservations/r1`, { status: "cancelled" }, { merge: true });
    s.store.write(`${T}/reservations/r6`, { status: "cancelled" }, { merge: true });
    assert.strictEqual((await ask("g2", "r7", booking("g2", "a", 15))).status, 200, "отменили — стол снова свободен");
    ok("один стол на одно время: бронь у первого гостя, второму — «только что заняли»");
  }

  // Удалили документ, сервер перезапустили: касса со старой копией узнаёт, что его нет.
  const had = (await s.call("till", "/db/get", { paths: [`${T}/tables/b`] })).json.docs[0];
  assert.ok(had.exists && had.ver > 0);
  await s.call("boss", "/db/commit", { writes: [{ op: "delete", path: `${T}/tables/b` }] });
  s.store.close();
  s = open(file);
  const gone = (await s.call("till", "/db/get", { paths: [`${T}/tables/b`] })).json.docs[0];
  assert.strictEqual(gone.exists, false);
  assert.ok(gone.ver >= had.ver, `«нет» старше документа: ${gone.ver} < ${had.ver}`);
  await s.call("boss", "/db/commit", { writes: [{ op: "set", path: `${T}/tables/b`, data: { name: "Снова Б" } }] });
  const again = (await s.call("till", "/db/get", { paths: [`${T}/tables/b`] })).json.docs[0];
  assert.ok(again.exists && again.ver >= gone.ver, "созданный заново — новее");
  // Сверка транзакции: «не было документа» — версия 0.
  r = await s.call("boss", "/db/commit", { writes: [{ op: "set", ver: 0, path: `${T}/tables/new1`, data: { name: "В" } }] });
  assert.strictEqual(r.status, 200);
  r = await s.call("boss", "/db/commit", { writes: [{ op: "set", ver: 0, path: `${T}/tables/new1`, data: { name: "Г" } }] });
  assert.deepStrictEqual([r.status, r.json.code], [409, "aborted"]);
  ok("удалённый документ не «воскресает» на кассе после перезапуска сервера");

  // Поток: изменения приходят; кто не читает — отключается, память не растёт.
  const sid = (await s.call("till", "/db/session", {})).json.sid;
  await s.call("till", "/db/listen", { sid, add: [{ id: "q", query: { col: `${T}/tables` } }] });
  const live = stream();
  await s.api.handleListen({ url: `/db/listen?sid=${sid}`, headers: {}, on() {} }, live);
  await s.call("boss", "/db/commit", { writes: [{ op: "update", path: `${T}/tables/a`, data: { name: "Стол А1" } }] });
  await tick();
  assert.ok(live.events().some((e) => (e.docs || []).some((d) => d.data.name === "Стол А1")));
  live.writableLength = 32 * 1048576;
  await s.call("boss", "/db/commit", { writes: [{ op: "update", path: `${T}/tables/a`, data: { name: "Стол А2" } }] });
  await tick();
  assert.ok(live.ended && live.killed, "поток, который не читают, закрыт");
  const back = stream();
  await s.api.handleListen({ url: `/db/listen?sid=${sid}`, headers: {}, on() {} }, back);
  assert.ok(back.events().some((e) => (e.docs || []).some((d) => d.data.name === "Стол А2")), "переподключился — получил пропущенное");
  // Сотрудника отключили — его подписка закрывается сразу, чужие не трогаем.
  const bossSid = (await s.call("boss", "/db/session", {})).json.sid;
  await s.call("boss", "/db/listen", { sid: bossSid, add: [{ id: "b", query: { col: `${T}/tables` } }] });
  const bossLive = stream();
  await s.api.handleListen({ url: `/db/listen?sid=${bossSid}`, headers: {}, on() {} }, bossLive);
  const before = bossLive.events().length;
  s.store.write("tenantMembers/t1_till", { status: "disabled" }, { merge: true });
  await tick();
  assert.ok(back.events().some((e) => e.code === "permission-denied"), "отключённый сотрудник больше не видит столы");
  assert.strictEqual(bossLive.events().length, before);
  ok("поток: изменения, медленный читатель, отключённый сотрудник");

  s.store.close();
  require("./tools/rm-tmp")(dir);
  console.log(`data-server: ${n} из ${n} проверок`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
