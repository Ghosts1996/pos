"use strict";
// Секрет заведения для хеша PIN (pin-pepper.js): кому выдаётся, очистка
// старых хешей, совпадение расчёта с кассой (Dart) и кабинетом (WebCrypto).
const assert = require("assert/strict");
const crypto = require("crypto");
const { createPinPepper, pinHash2 } = require("./pin-pepper");
const { fakeDb, admin, HttpError } = require("./test-helpers");

let n = 0;
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

function make() {
  const { db, store } = fakeDb();
  let uid = "";
  const pp = createPinPepper({
    db: () => db, admin, HttpError,
    verifyAuth: async () => ({ uid }),
    parseJsonBody: async (req) => req.body,
    sendJson: (res, status, body) => { res.status = status; res.body = body; },
  });
  const call = async (who, tenantId = "t1") => {
    uid = who;
    const res = {};
    try { await pp.handle({ headers: {}, body: { tenantId } }, res); } catch (e) { return { status: e.status, error: e.message }; }
    return res;
  };
  const now = Date.now();
  const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  store.set("tenantMembers/t1_owner", { role: "owner", status: "active" });
  store.set("tenantMembers/t1_manager", { role: "manager", status: "active" });
  store.set("tenantMembers/t1_kassa1", { role: "employee", status: "active" });
  store.set("tenantMembers/t1_kassa2", { role: "employee", status: "active" });
  store.set("tenantMembers/t1_waiter", { role: "employee", status: "active" });
  store.set("tenantMembers/t1_gone", { role: "employee", status: "active" });
  store.set("tenants/t1/devices/kassa1", { status: "active", createdAt: ts(now) });
  store.set("tenants/t1/devices/kassa2", { status: "active", createdAt: ts(now) });
  store.set("tenants/t1/devices/gone", { status: "disabled", createdAt: ts(now) });
  store.set("tenants/t1/devices/old", { status: "active", createdAt: ts(now - 90 * 86400000), lastSeenAt: ts(now - 60 * 86400000) });
  return { call, store };
}

test("секрет — владельцу и кассам заведения; управляющему, официанту, отключённой кассе и чужим — нет", async () => {
  const { call } = make();
  const a = await call("owner");
  assert.equal(a.status, 200);
  assert.ok(/^[0-9a-f]{64}$/.test(a.body.pepper));
  const k = await call("kassa1");
  assert.equal(k.body.pepper, a.body.pepper, "секрет один на заведение и не меняется");
  for (const who of ["manager", "waiter", "gone", "stranger"]) {
    assert.equal((await call(who)).status, 403, who);
  }
  assert.equal((await call("owner", "t2")).status, 403, "чужое заведение");
  assert.equal((await call("owner", "../x")).status, 400);
});

test("старые хеши убираются, только когда все живые кассы получили секрет", async () => {
  const { call, store } = make();
  store.set("tenants/t1/employees/e1", { pinHash: "v1-a", pinHash2: "v2-a" });
  store.set("tenants/t1/employees/e2", { pinHash: "v1-b" });
  let r = await call("kassa1");
  assert.equal(r.body.v1Off, false);
  assert.equal(store.get("tenants/t1/employees/e1").pinHash, "v1-a", "kassa2 ещё старой версии — старый хеш нужен");
  assert.ok(store.get("tenants/t1/devices/kassa1").pinV2At, "касса отмечена");
  r = await call("kassa2");
  assert.equal(store.get("tenants/t1/employees/e1").pinHash, undefined, "у e1 есть новый хеш — старый убран");
  assert.equal(store.get("tenants/t1/employees/e2").pinHash, "v1-b", "e2 ещё не входил — старый хеш остаётся");
  assert.equal(r.body.v1Off, false, "пока есть сотрудники только со старым хешем — v1 пишется");
  store.set("tenants/t1/employees/e2", { pinHash: "v1-b", pinHash2: "v2-b" });
  r = await call("kassa1");
  assert.equal(r.body.v1Off, true);
  assert.equal(store.get("tenants/t1/employees/e2").pinHash, undefined);
});

test("новое заведение без касс: кабинет пишет и старый хеш (иначе касса без ключа не пустит)", async () => {
  const { call, store } = make();
  for (const k of ["kassa1", "kassa2", "gone", "old"]) store.delete(`tenants/t1/devices/${k}`);
  let r = await call("owner");
  assert.equal(r.body.v1Off, false, "касс ещё нет — v1 не выключаем");
  // Раньше уже выключили (прежняя версия) — новая касса без ключа включает v1 обратно.
  store.set("pinPeppers/t1", { ...store.get("pinPeppers/t1"), v1Off: true });
  store.set("tenants/t1/devices/kassa1", { status: "active", createdAt: admin.firestore.Timestamp.fromMillis(Date.now()) });
  r = await call("owner");
  assert.equal(r.body.v1Off, false);
  assert.equal(store.get("pinPeppers/t1").v1Off, false);
});

test("владелец сети получает секрет точки сети", async () => {
  const { call, store } = make();
  store.set("tenants/t1", { chainId: "c1" });
  store.set("chainMembers/c1_chainowner", { role: "owner", status: "active" });
  store.set("chainMembers/c1_chainwaiter", { role: "employee", status: "active" });
  assert.equal((await call("chainowner")).status, 200);
  assert.equal((await call("chainwaiter")).status, 403);
});

test("расчёт pinHash2 совпадает с кассой и кабинетом", () => {
  // Тот же образец проверяет test/pin_hash_test.dart (PinHash.hashSync2).
  const h = pinHash2("1234", "tenantA", "ab".repeat(32));
  assert.equal(h, crypto.pbkdf2Sync("1234", `zalpos-pin2:tenantA:${"ab".repeat(32)}`, 20000, 32, "sha256").toString("hex"));
  console.log(`  образец: ${h}`);
});

(async () => {
  for (const [name, fn] of tests) {
    try { await fn(); n++; } catch (e) { console.error(`FAIL ${name}`, e); }
  }
  console.log(`pin-pepper: ${n} из ${tests.length} проверок`);
  process.exit(n === tests.length ? 0 : 1);
})();
