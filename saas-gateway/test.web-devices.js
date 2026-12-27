"use strict";
// Касса на айфоне: место в тарифе, замена телефона, PIN на сервере, один
// вход — один телефон, чего с неё нельзя менять. Сервер настоящий, на
// временной базе.
const assert = require("assert/strict");
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "web-devices-"));
const PORT = 21000 + crypto.randomInt(9000);
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "d.sqlite"), AUTH_DB_FILE: path.join(dir, "a.json"),
  SUPPORT_DB_FILE: path.join(dir, "s.json"), PARTNERS_DB_FILE: path.join(dir, "p.json"), BACKUP_DIR: path.join(dir, "b"), REJECTED_DIR: path.join(dir, "r"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "br"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  PII_GATEWAY_URL: "http://127.0.0.1:9/", TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"), KASSA_WEB_DIR: path.join(dir, "kw"), KASSA_WEB_BUNDLE: path.join(dir, "none.tgz"),
});
const say = console.log.bind(console);
for (const k of ["log", "warn"]) console[k] = () => {};
const srv = require("./server.js");
const { pinHash2 } = require("./pin-pepper");
const { lockFor, pinHash1, createWebDevices } = require("./web-devices");
const store = srv.localDataStore();
const admin = require("firebase-admin");
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

function call(method, p, body, token, headers = {}) {
  return new Promise((done, fail) => {
    const data = body === undefined ? null : JSON.stringify(body);
    const h = { ...(data ? { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(data) } : {}), ...(token ? { Authorization: `Bearer ${token}` } : {}), ...headers };
    const r = http.request({ host: "127.0.0.1", port: PORT, method, path: p, headers: h }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => { let j = raw; try { j = JSON.parse(raw); } catch (_) { /* текст */ } done({ status: res.statusCode, json: j, headers: res.headers }); });
    });
    r.on("error", fail);
    r.end(data || undefined);
  });
}
const post = (p, body, token, h) => call("POST", p, body, token, h);
const commit = (token, writes) => post("/db/commit", { writes, key: crypto.randomUUID() }, token);
const now = { __op: "serverTimestamp" };
const pause = (ms) => new Promise((r) => setTimeout(r, ms));

async function anon() {
  const r = await post("/auth/anonymous", {});
  return { token: r.json.idToken || r.json.token, uid: r.json.uid || r.json.localId };
}
async function join(t, platform, name, code = "CODE2345", extra = {}) {
  const a = await anon();
  const data = { inviteCode: code, deviceName: name, deviceType: "pos", platform, ...(platform === "web" ? { model: "iPhone" } : {}), userId: a.uid, createdAt: now, lastSeenAt: now, status: "active", ...extra };
  const r = await commit(a.token, [{ op: "set", path: `tenants/${t}/devices/${a.uid}`, data }]);
  if (r.status !== 200) return { ...a, status: r.status };
  const m = await commit(a.token, [{ op: "set", path: `tenantMembers/${t}_${a.uid}`, data: { tenantId: t, userId: a.uid, role: "employee", status: "active", createdAt: now } }]);
  assert.equal(m.status, 200, JSON.stringify(m.json));
  return { ...a, status: 200 };
}
const sale = (d, t, id) => commit(d.token, [{ op: "set", path: `tenants/${t}/sessions/${id}`, data: { status: "active", tableId: "t1", orderItems: [] } }]);

const PEPPER = "s".repeat(64);
async function venue(t, { max = 0 } = {}) {
  await store.doc(`tenants/${t}`).set({ name: `Кафе ${t}`, slug: t, status: "active", ownerUserId: `o_${t}`, planId: "start" });
  await store.doc(`subscriptions/${t}`).set({ tenantId: t, status: "active", planId: "start", currentPeriodEnd: T(Date.now() + 30 * 86400e3) });
  await store.doc(`tenants/${t}/settings/deviceInvite`).set({ code: "CODE2345" });
  await store.doc(`tenants/${t}/public/features`).set({ maxDevices: max });
  await store.doc(`pinPeppers/${t}`).set({ pepper: PEPPER, v1Off: false });
  const h = (pin) => pinHash2(pin, t, PEPPER);
  await store.doc(`tenants/${t}/employees/w`).set({ name: "Официант", role: "employee", position: "waiter", pinHash2: h("1111") });
  await store.doc(`tenants/${t}/employees/a`).set({ name: "Админ", role: "admin", position: "admin", pinHash2: h("9753") });
  await store.doc(`tenants/${t}/employees/old`).set({ name: "Старый PIN", role: "employee", position: "waiter", pinHash: pinHash1("4444", t) });
}

/** Поток данных, как его держит касса. */
async function listen(token) {
  const s = await post("/db/session", {}, token);
  const out = { sid: s.json.sid, text: "", ended: false };
  await new Promise((done) => {
    const q = http.request({ host: "127.0.0.1", port: PORT, path: `/db/listen?sid=${out.sid}` }, (res) => {
      res.on("data", (c) => (out.text += c));
      res.on("end", () => { out.ended = true; });
      done();
    });
    q.on("error", () => { out.ended = true; });
    q.end();
  });
  return out;
}

(async () => {
  await pause(300);
  await venue("a", { max: 2 });

  // ---- место в тарифе: один айфон — одно устройство, как у всех
  const till = await join("a", "android", "Касса бар");
  const phone = await join("a", "web", "Айфон Анны");
  assert.equal((await sale(till, "a", "s1")).status, 200);
  assert.equal((await sale(phone, "a", "s2")).status, 200);
  const third = await join("a", "web", "Лишний");
  const over = await sale(third, "a", "s3");
  assert.equal(over.status, 402);
  assert.equal(over.json.code, "device-limit");
  // Дата «из прошлого», чтобы встать раньше оплаченных, не проходит.
  assert.equal((await join("a", "web", "Хитрый", "CODE2345", { createdAt: { __ts: 1000 } })).status, 403);
  // С неверным кодом приглашения — никак.
  assert.equal((await join("a", "web", "Чужой", "WRONG234")).status, 403);
  // Перестать быть «браузером», чтобы получить секрет PIN, нельзя.
  assert.equal((await commit(phone.token, [{ op: "update", path: `tenants/a/devices/${phone.uid}`, data: { platform: "android" } }])).status, 403);

  // ---- секрет PIN: айфону — никогда
  assert.equal((await post("/pinPepper", { tenantId: "a" }, till.token)).status, 200);
  assert.equal((await post("/pinPepper", { tenantId: "a" }, phone.token)).status, 403);
  assert.equal((await post("/pinPepper", { tenantId: "a" }, till.token, { "Sec-Fetch-Mode": "cors" })).status, 403, "страница, назвавшаяся Android-кассой");

  // ---- PIN проверяет сервер
  let r = await post("/pinCheck", { tenantId: "a", pin: "1111" }, phone.token);
  assert.deepEqual([r.status, r.json.ok, r.json.employeeId], [200, true, "w"]);
  r = await post("/pinCheck", { tenantId: "a", pin: "4444" }, phone.token);
  assert.equal(r.json.employeeId, "old");
  assert.ok((await store.doc("tenants/a/employees/old").get()).data().pinHash2, "старый хеш переведён на новый");
  for (const who of [till, await anon()]) assert.equal((await post("/pinCheck", { tenantId: "a", pin: "1111" }, who.token)).status, 403);
  assert.equal((await post("/pinCheck", { tenantId: "a", pin: "1111" })).status, 401);
  for (const pin of ["", "12", "abcd", null, { $ne: 1 }, "123456789"]) assert.equal((await post("/pinCheck", { tenantId: "a", pin }, phone.token)).status, 400);
  // Сто попыток разом: проверятся пять, дальше — блокировка, и верный PIN её не снимает.
  const tries = await Promise.all(Array.from({ length: 100 }, (_, i) => post("/pinCheck", { tenantId: "a", pin: String(5000 + i) }, phone.token)));
  assert.equal(tries.filter((x) => x.json.ok === false).length, 5);
  assert.equal(tries.filter((x) => x.json.locked).length, 95);
  r = await post("/pinCheck", { tenantId: "a", pin: "9753" }, phone.token);
  assert.ok(r.json.locked && r.json.waitMs > 170000 && !r.json.employeeId, "PIN администратора во время блокировки не подтверждается");
  assert.deepEqual([4, 5, 6, 40].map(lockFor), [0, 180000, 360000, 1800000]);

  // ---- PIN, должности, права, ставки и сотрудники с айфона не меняются
  const deny = [
    ["update", "tenants/a/employees/w", { role: "admin" }],
    ["update", "tenants/a/employees/w", { position: "admin" }],
    ["update", "tenants/a/employees/a", { pinHash2: "x" }],
    ["update", "tenants/a/employees/a", { pinHash: "x" }],
    ["update", "tenants/a/employees/a", { pinCode: "0000" }],
    ["update", "tenants/a/employees/w", { perms: {} }],
    ["update", "tenants/a/employees/w", { hourlyRate: 5000, hourlyRateEnabled: true }],
    ["set", "tenants/a/employees/me", { name: "Я", role: "admin", position: "admin" }],
    ["delete", "tenants/a/employees/a"],
    ["set", `tenantMembers/a_${phone.uid}`, { tenantId: "a", userId: phone.uid, role: "owner", status: "active" }],
    ["set", "pinTries/a_x", { fails: 0 }],
    ["delete", `pinTries/a_${phone.uid}`],
    ["update", `tenants/a/devices/${phone.uid}`, { createdAt: { __ts: 5 } }],
    ["update", `tenants/a/devices/${till.uid}`, { status: "removed" }],
    ["delete", `tenants/a/devices/${till.uid}`],
  ];
  for (const [op, p, data] of deny) assert.equal((await commit(phone.token, [{ op, path: p, ...(data ? { data } : {}) }])).status, 403, `${op} ${p} ${JSON.stringify(data)}`);
  // Касса на Android ставит PIN, как и раньше.
  assert.equal((await commit(till.token, [{ op: "update", path: "tenants/a/employees/w", data: { pinHash2: pinHash2("2222", "a", PEPPER) } }])).status, 200);
  for (const p of ["pinPeppers/a", `pinTries/a_${phone.uid}`]) {
    r = await post("/db/get", { paths: [p] }, phone.token);
    assert.ok(!JSON.stringify(r.json).includes(PEPPER) && !JSON.stringify(r.json).includes('"fails"'), `${p}: ${JSON.stringify(r.json)}`);
  }

  // ---- чужое заведение: ни прочитать, ни записать, ни войти, ни подключиться его ссылкой
  await venue("cafe-z", { max: 5 });
  await store.doc("tenants/cafe-z/sessions/zs").set({ status: "active", total: 777, secretMark: "ЧУЖОЕ" });
  await store.doc("tenants/cafe-z/clients/zc").set({ name: "ЧУЖОЕ", bonusBalance: 5 });
  for (const p of ["tenants/cafe-z/sessions/zs", "tenants/cafe-z/clients/zc", "tenants/cafe-z/employees/a", "tenants/cafe-z/settings/deviceInvite", "tenants/cafe-z/menuItems/x"]) {
    r = await post("/db/get", { paths: [p] }, phone.token);
    assert.ok(!/ЧУЖОЕ|777|pinHash|CODE2345/.test(JSON.stringify(r.json)), p);
  }
  for (const col of ["sessions", "clients", "employees", "shifts", "fiscalJobs", "printJobs"]) {
    r = await post("/db/query", { query: { col: `tenants/cafe-z/${col}` } }, phone.token);
    assert.ok(r.status === 403 || !(r.json.docs || []).length, `${col}: ${r.status}`);
    r = await post("/db/query", { query: { col, group: true } }, phone.token);
    assert.ok(!/ЧУЖОЕ|777/.test(JSON.stringify(r.json)), `группа ${col}`);
  }
  assert.equal((await sale(phone, "cafe-z", "hack")).status, 403);
  assert.equal((await post("/pinCheck", { tenantId: "cafe-z", pin: "9753" }, phone.token)).status, 403);
  assert.equal((await post("/webDevices", { tenantId: "cafe-z" }, phone.token)).status, 403);
  // Ссылка заведения: название и адрес — его, больше ничего.
  r = await call("GET", "/kassa/manifest.json?v=cafe-z");
  assert.deepEqual([r.status, r.json.venue, r.json.start_url], [200, "Кафе cafe-z", "./?v=cafe-z"]);
  assert.ok(!/CODE2345|ownerUserId|o_cafe-z/.test(JSON.stringify(r.json)));
  for (const v of ["net-takogo", "..%2f..", "%3Cscript%3E", ""]) {
    r = await call("GET", `/kassa/manifest.json?v=${v}`);
    assert.deepEqual([r.status, r.json.venue, r.json.start_url], [200, "", "./"], v);
  }

  // ---- замена телефона: место переходит, второго не занимает
  await venue("b", { max: 2 });
  await join("b", "windows", "Моноблок");
  const old = await join("b", "web", "Айфон Анны");
  assert.equal((await sale(old, "b", "b1")).status, 200);
  const next = await join("b", "web", "");
  assert.equal((await sale(next, "b", "b2")).status, 402, "пока не заменили — третий, лишний");
  r = await post("/webDevices", { tenantId: "b" }, next.token);
  assert.deepEqual(r.json.devices.map((d) => d.id), [old.uid], "предлагаются только айфоны");
  const mono = (await store.collection("tenants/b/devices").get()).docs.find((d) => d.data().platform === "windows").id;
  assert.equal((await post("/webDeviceReplace", { tenantId: "b", device: mono }, next.token)).status, 404, "моноблок с айфона не отключить");
  assert.equal((await post("/webDeviceReplace", { tenantId: "a", device: phone.uid }, next.token)).status, 403, "чужое заведение");
  assert.equal((await post("/webDeviceReplace", { tenantId: "b", device: old.uid }, next.token)).status, 200);
  const left = (await store.collection("tenants/b/devices").get()).docs.map((d) => d.data());
  assert.equal(left.length, 2);
  assert.equal(left.find((d) => d.platform === "web").deviceName, "Айфон Анны");
  await pause(50);
  assert.notEqual((await sale(old, "b", "b3")).status, 200, "прежний телефон отключён");
  assert.equal((await post("/pinCheck", { tenantId: "b", pin: "1111" }, old.token)).status, 403);
  // Второй раз тем же входом — нельзя; через полчаса после подключения — тоже.
  const other = await join("b", "web", "Ещё");
  assert.equal((await post("/webDeviceReplace", { tenantId: "b", device: other.uid }, next.token)).status, 409);
  await store.doc(`tenants/b/devices/${other.uid}`).update({ createdAt: T(Date.now() - 31 * 60000) });
  assert.equal((await post("/webDeviceReplace", { tenantId: "b", device: next.uid }, other.token)).status, 409);

  // ---- один вход — один телефон
  const one = await listen(next.token);
  const two = await listen(next.token);
  await pause(200);
  assert.ok(one.ended && one.text.includes('"replaced":true'), "первый телефон закрыт и знает почему");
  assert.ok(!two.ended);
  const g1 = await listen(till.token); // Android: окно кассы и её служба
  const g2 = await listen(till.token);
  await pause(200);
  assert.ok(!g1.ended && !g2.ended);

  // ---- предел неверных PIN на всё заведение и сообщения владельцу
  const told = [];
  let clock = 1e12;
  class Err extends Error { constructor(s, m) { super(m); this.status = s; } }
  const wd = createWebDevices({
    db: () => store, admin, HttpError: Err, verifyAuth: async (q) => ({ uid: q.uid }), parseJsonBody: async (q) => q.body,
    sendJson: (res, s, j) => { res.j = j; }, pepperOf: async () => ({ pepper: PEPPER }), pinHash2, absorb: async () => ({}),
    ownerAlert: async (t, x) => told.push(x), now: () => clock,
  });
  await venue("c");
  let checked = 0;
  for (let i = 0; i < 20; i++) {
    const u = `ph${i}`;
    await store.doc(`tenants/c/devices/${u}`).set({ platform: "web", status: "active", createdAt: T(clock) });
    await store.doc(`tenantMembers/c_${u}`).set({ tenantId: "c", userId: u, role: "employee", status: "active" });
    for (let j = 0; j < 5; j++) {
      const res = {};
      await wd.handlePinCheck({ uid: u, body: { tenantId: "c", pin: String(6000 + i * 5 + j) } }, res);
      if (res.j.ok === false) checked++;
    }
  }
  assert.equal(checked, 60, "двадцать телефонов вместе проверяют не больше 60 PIN в час");
  assert.ok(told.some((x) => x.includes("подбирают PIN")));
  clock += 3601 * 1000;
  const res = {};
  await wd.handlePinCheck({ uid: "ph19", body: { tenantId: "c", pin: "1111" } }, res);
  assert.equal(res.j.employeeId, "w", "через час снова можно");
  wd.joined("c", { platform: "web", model: "iPhone", deviceName: "Телефон Анны" });
  assert.ok(told.at(-1).includes("подключён айфон «Телефон Анны»"));
  const n = told.length;
  wd.joined("c", { platform: "android", deviceName: "Касса" });
  assert.equal(told.length, n);

  say("test.web-devices: ok");
  fs.rmSync(dir, { recursive: true, force: true });
  process.exit(0);
})().catch((e) => { process.stderr.write(`${e.stack}\n`); process.exit(1); });
