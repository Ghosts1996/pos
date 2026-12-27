"use strict";
// Бонусы гостя по расписанию (guest-bonuses.js): подарок и поздравление ко дню
// рождения, срок подарка, сгорание всех бонусов с предупреждением за неделю.

const assert = require("assert");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createGuestBonuses, daysOf, ruleOf } = require("./guest-bonuses");

const { Timestamp } = admin.firestore;
const DAY = 86400000;
const NOON = Date.UTC(2026, 10, 10, 11); // 10.11.2026, 14:00 по Москве
const ts = (ms) => Timestamp.fromMillis(ms);

async function stand({ loyalty = {}, at = NOON, tenants } = {}) {
  const store = createLocalDb({ admin });
  let t = at, paid = true;
  for (const [id, d] of Object.entries(tenants || { t1: { name: "Кафе", timezone: "Europe/Moscow" } })) {
    const { loyalty: own, ...rest } = d;
    await store.doc(`tenants/${id}`).set({ status: "active", ...rest });
    await store.doc(`tenants/${id}/settings/loyalty`).set(own || loyalty);
  }
  const mod = createGuestBonuses({ db: () => store, admin, now: () => t, isOperational: async () => paid, log: { log() {}, error(e) { throw new Error(e); } } });
  const g = (uid, root = "tenants/t1") => store.doc(`${root}/clients/${uid}`);
  return {
    store, mod, g,
    go: (ms) => { t = ms; }, pay: (v) => { paid = v; },
    get: async (uid, root) => (await g(uid, root).get()).data(),
    ops: async (uid, root = "tenants/t1") => (await store.collection(`${root}/bonusOperations`).where("clientUid", "==", uid).get()).docs.map((d) => d.data()),
    op: (d, root = "tenants/t1") => store.collection(`${root}/bonusOperations`).add(d),
  };
}

const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test("подарок: выключен — никому; включён — за три дня, раз в год, только бывавшим", async () => {
  const s = await stand();
  await s.g("a").set({ visits: 2, bonusBalance: 10, birthdayDay: 13, birthdayMonth: 11 });
  await s.g("new").set({ visits: 0, birthdayDay: 13, birthdayMonth: 11 });
  await s.g("far").set({ visits: 5, birthdayDay: 14, birthdayMonth: 11 });
  assert.equal(await s.mod.runBirthdays(), 0);
  await s.store.doc("tenants/t1/settings/loyalty").set({ birthdayBonus: 300, birthdayDays: 14 });
  assert.equal(await s.mod.runBirthdays(), 1);
  assert.equal(await s.mod.runBirthdays(), 0, "второй раз — нет");
  const a = await s.get("a");
  assert.equal(a.bonusBalance, 310);
  assert.equal(a.promo.id, "birthday-gift-2026");
  assert.equal(a.promo.title, "С наступающим днём рождения!");
  assert.match(a.promo.text, /Подарок действует до 24\.11\.2026\.$/);
  assert.equal(a.promo.bonus, 300);
  assert.deepEqual((await s.ops("a")).map((o) => [o.reason, o.amount]), [["birthday", 300]]);
  assert.ok(!(await s.get("new")).promo && !(await s.get("far")).promo);
  assert.equal((await s.store.collection("tenants/t1/staffNotes").get()).size, 1);
  // В сам день — поздравление без второго подарка, один раз.
  s.go(NOON + 3 * DAY);
  assert.equal(await s.mod.runBirthdays(), 1, "«дальний» гость теперь в трёх днях");
  assert.equal((await s.get("a")).promo.title, "С днём рождения!");
  assert.equal((await s.get("a")).bonusBalance, 310);
  await s.g("a").update({ promo: null });
  await s.mod.runBirthdays();
  assert.equal((await s.get("a")).promo, null);
});

test("подарок: ночью и у неоплаченного заведения — нет; Новый год — не дважды; 29 февраля", async () => {
  const s = await stand({ loyalty: { birthdayBonus: 100 }, at: Date.UTC(2026, 11, 30, 2) });
  await s.g("ny").set({ visits: 1, bonusBalance: 0, birthdayDay: 1, birthdayMonth: 1 });
  assert.equal(await s.mod.runBirthdays(), 0, "05:00 по Москве");
  s.go(Date.UTC(2026, 11, 30, 11)); s.pay(false);
  assert.equal(await s.mod.runBirthdays(), 0);
  s.pay(true);
  assert.equal(await s.mod.runBirthdays(), 1);
  s.go(Date.UTC(2027, 0, 1, 11));
  assert.equal(await s.mod.runBirthdays(), 0);
  assert.equal((await s.get("ny")).bonusBalance, 100);
  assert.ok(!(await s.get("ny")).birthdayGift, "без срока — отметки нет");
  s.go(Date.UTC(2027, 11, 30, 11));
  assert.equal(await s.mod.runBirthdays(), 1, "через год — снова");
  await s.g("leap").set({ visits: 1, birthdayDay: 29, birthdayMonth: 2 });
  s.go(Date.UTC(2027, 1, 26, 11));
  assert.equal(await s.mod.runBirthdays(), 1);
});

test("срок подарка: сгорает только непотраченное", async () => {
  const s = await stand({ loyalty: { birthdayBonus: 300, birthdayDays: 14 } });
  for (const u of ["keep", "part", "spent"]) await s.g(u).set({ visits: 1, bonusBalance: 200, birthdayDay: 12, birthdayMonth: 11 });
  assert.equal(await s.mod.runBirthdays(), 3);
  await s.op({ clientUid: "part", type: "redeem", amount: 150, createdAt: ts(NOON + DAY) });
  await s.op({ clientUid: "part", type: "redeem_cancelled", amount: 50, createdAt: ts(NOON + DAY) });
  await s.op({ clientUid: "part", type: "redeem", amount: 90, createdAt: ts(NOON - DAY) }); // до подарка
  await s.g("part").update({ bonusBalance: 400 });
  await s.op({ clientUid: "spent", type: "redeem", amount: 480, createdAt: ts(NOON + DAY) });
  await s.g("spent").update({ bonusBalance: 20 });
  s.go(NOON + 13 * DAY);
  assert.equal(await s.mod.runExpiry(), 0);
  s.go(NOON + 14 * DAY + 1);
  await s.g("keep").update({ activeSessionId: "s1" });
  assert.equal(await s.mod.runExpiry(), 1);
  assert.equal((await s.get("keep")).bonusBalance, 500, "гость за столом — не сейчас");
  await s.g("keep").update({ activeSessionId: "" });
  assert.equal(await s.mod.runExpiry(), 1);
  assert.equal(await s.mod.runExpiry(), 0);
  assert.deepEqual([(await s.get("keep")).bonusBalance, (await s.get("part")).bonusBalance, (await s.get("spent")).bonusBalance], [200, 200, 20]);
  assert.deepEqual((await s.ops("part")).filter((o) => o.reason === "expired").map((o) => o.amount), [200]);
});

test("гость пришёл в ту же минуту, когда сгорали бонусы, — не сгорят", async () => {
  const s = await stand({ loyalty: { bonusDays: 30, bonusDaysAt: ts(NOON - 90 * DAY) } });
  await s.g("back").set({ bonusBalance: 300, lastVisitAt: ts(NOON - 80 * DAY), bonusBurnAt: ts(NOON - 1) });
  const run = s.store.runTransaction.bind(s.store);
  s.store.runTransaction = async (fn) => { s.store.runTransaction = run; await s.g("back").update({ lastVisitAt: ts(NOON) }); return run(fn); };
  assert.equal(await s.mod.runExpiry(), 0);
  assert.equal((await s.get("back")).bonusBalance, 300);
});

test("все бонусы: не сгорают без настройки, со дня включения, с предупреждением за неделю", async () => {
  const s = await stand();
  await s.g("old").set({ bonusBalance: 700, lastVisitAt: ts(NOON - 400 * DAY) });
  await s.g("came").set({ bonusBalance: 50, lastVisitAt: ts(NOON - 400 * DAY) });
  await s.g("given").set({ bonusBalance: 80, lastVisitAt: ts(NOON - 400 * DAY) });
  assert.equal(await s.mod.runExpiry(), 0);
  await s.store.doc("tenants/t1/settings/loyalty").set({ bonusDays: 30, bonusDaysAt: ts(NOON) });
  assert.equal(await s.mod.runExpiry(), 0);
  assert.ok(!(await s.get("old")).bonusBurnAt, "срок идёт со дня включения");
  s.go(NOON + 24 * DAY);
  await s.op({ clientUid: "given", type: "accrual", amount: 80, reason: "manual", createdAt: ts(NOON + 20 * DAY) });
  await s.mod.runExpiry();
  assert.equal((await s.get("old")).bonusBurnAt.toMillis(), NOON + 31 * DAY, "не раньше чем через неделю после предупреждения");
  assert.ok(!(await s.get("given")).bonusBurnAt, "новые бонусы продлили срок");
  await s.g("came").update({ lastVisitAt: ts(NOON + 26 * DAY) });
  s.go(NOON + 30 * DAY + 1);
  assert.equal(await s.mod.runExpiry(), 0);
  assert.ok(!(await s.get("came")).bonusBurnAt, "пришёл — предупреждение снято");
  s.go(NOON + 31 * DAY + 1);
  assert.equal(await s.mod.runExpiry(), 1);
  const old = await s.get("old");
  assert.deepEqual([old.bonusBalance, old.bonusBurnAt], [0, undefined]);
  assert.equal((await s.ops("old"))[0].reason, "expired");
  assert.deepEqual([(await s.get("came")).bonusBalance, (await s.get("given")).bonusBalance], [50, 80]);
});

test("срок отключили — предупреждение снимается, бонусы на месте; не оплачено — не трогаем", async () => {
  const s = await stand({ loyalty: { bonusDays: 30, bonusDaysAt: ts(NOON - 40 * DAY) } });
  await s.g("a").set({ bonusBalance: 5, lastVisitAt: ts(NOON - 60 * DAY) });
  await s.mod.runExpiry();
  assert.ok((await s.get("a")).bonusBurnAt);
  s.go(NOON + 8 * DAY); s.pay(false);
  assert.equal(await s.mod.runExpiry(), 0);
  s.pay(true);
  await s.store.doc("tenants/t1/settings/loyalty").set({ bonusDays: 0, bonusDaysAt: ts(NOON) });
  assert.equal(await s.mod.runExpiry(), 0);
  assert.deepEqual([(await s.get("a")).bonusBalance, (await s.get("a")).bonusBurnAt], [5, undefined]);
});

test("сеть: гости общие, правило — самое мягкое; странные настройки не сжигают", async () => {
  const s = await stand({ tenants: {
    p1: { chainId: "c1", timezone: "Europe/Moscow", loyalty: { bonusDays: 30, bonusDaysAt: ts(NOON - 50 * DAY), birthdayBonus: 100 } },
    p2: { chainId: "c1", timezone: "Europe/Moscow", loyalty: { bonusDays: 90, bonusDaysAt: ts(NOON - 50 * DAY), birthdayBonus: 200 } },
    dead: { status: "deleted", loyalty: { birthdayBonus: 9000 } },
  } });
  await s.g("a", "chains/c1").set({ visits: 1, bonusBalance: 5, lastVisitAt: ts(NOON - 49 * DAY), birthdayDay: 10, birthdayMonth: 11 });
  await s.mod.runExpiry();
  assert.ok(!(await s.get("a", "chains/c1")).bonusBurnAt);
  assert.equal(await s.mod.runBirthdays(), 1);
  const a = await s.get("a", "chains/c1");
  assert.deepEqual([a.bonusBalance, a.promo.title], [205, "С днём рождения!"]);
  for (const v of [null, "x", -5, 3, NaN, 99999]) assert.equal(daysOf(v), 0);
  assert.deepEqual(ruleOf([{ bonusDays: 30 }]), { days: 0, since: 0 }, "без даты включения не сжигаем");
});

(async () => {
  let failed = 0;
  for (const [name, fn] of tests) {
    try { await fn(); } catch (e) { failed += 1; console.error(`✗ ${name}\n  ${e.stack || e}`); }
  }
  console.log(`guest-bonuses: ${tests.length - failed} из ${tests.length}`);
  process.exit(failed ? 1 : 0);
})();
