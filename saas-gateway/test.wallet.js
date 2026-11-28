"use strict";
// Депозиты и долги гостей: сводка для кабинета (только цифры) и одно
// напоминание владельцу в день о долгах старше N дней — без имён гостей.
const assert = require("assert/strict");
const { summarize, createWallet, reminderText } = require("./wallet");
const { fakeDb } = require("./test-helpers");

const DAY = 86400e3;
// 28.11.2026 13:00 по Москве.
const now = Date.UTC(2026, 10, 28, 10, 0);

const s = summarize([
  { debtBalance: 1500, debtSince: new Date(now - 20 * DAY) },
  { debtBalance: 700.5, debtSince: new Date(now - 3 * DAY), depositBalance: 2000 },
  { depositBalance: 5000 },
  { debtBalance: 0, depositBalance: 0 },
], { remindDays: 14, now });
assert.deepEqual(s.debt, { total: 2200.5, count: 2, overdue: 1, overdueSum: 1500, oldestDays: 20 });
assert.deepEqual(s.deposit, { total: 7000, count: 2 });
assert.equal(summarize([{ debtBalance: 100, debtSince: new Date(now - 99 * DAY) }], { remindDays: 0, now }).debt.overdue, 0,
  "0 — не напоминать");
const text = reminderText("Колибри", s, 14);
assert.match(text, /Колибри: 1 гость должен 1 500 ₽ дольше 14 дн/);
assert.doesNotMatch(text, /\+7|79\d{9}/, "в мессенджер — без телефонов");

(async () => {
  const { db, store } = fakeDb();
  const sent = [];
  store.set("tenants/t1", { status: "active", name: "Колибри", timezone: "Europe/Moscow" });
  store.set("tenants/t1/settings/wallet", { debtsOn: true, remindDays: 14 });
  store.set("tenants/t1/clients/g1", { name: "Иван", phone: "79001112233", debtBalance: 1500, debtSince: new Date(now - 20 * DAY) });
  store.set("tenants/t1/clients/g2", { depositBalance: 3000 });
  // Сеть: гости общие — напоминание одно на сеть, а не на каждую точку.
  store.set("tenants/p1", { status: "active", name: "Сеть · 1", chainId: "c1", timezone: "Europe/Moscow" });
  store.set("tenants/p2", { status: "active", name: "Сеть · 2", chainId: "c1", timezone: "Europe/Moscow" });
  store.set("tenants/p1/settings/wallet", { debtsOn: true, remindDays: 7 });
  store.set("tenants/p2/settings/wallet", { debtsOn: true, remindDays: 7 });
  store.set("chains/c1/clients/x", { debtBalance: 900, debtSince: new Date(now - 10 * DAY) });
  // Долги выключены — молчим.
  store.set("tenants/t2", { status: "active", name: "Без долгов" });
  store.set("tenants/t2/clients/g", { debtBalance: 100, debtSince: new Date(now - 99 * DAY) });
  // Демо — молчим.
  store.set("tenants/demo", { status: "active", demo: true });
  store.set("tenants/demo/settings/wallet", { debtsOn: true });
  const w = createWallet({ db: () => db, telegram: { ownerAlert: async (tid, t) => sent.push([tid, t]) } });

  assert.equal(await w.runAll(Date.UTC(2026, 10, 28, 5, 0)), 0, "утром (8:00) — рано");
  assert.equal(await w.runAll(now), 2);
  assert.deepEqual(sent.map((x) => x[0]).sort(), ["p1", "t1"]);
  assert.ok(sent.every(([, t]) => !/Иван|79001112233/.test(t)), "без имён и телефонов");
  assert.equal(await w.runAll(now + 3600e3), 0, "раз в день");

  const sum = await w.summary("t1", now);
  assert.equal(sum.debt.total, 1500);
  assert.equal(sum.deposit.total, 3000);
  assert.equal(sum.settings.debtsOn, true);
  assert.equal(sum.settings.debtLimit, 5000);
  const chain = await w.summary("p2", now);
  assert.equal(chain.debt.total, 900, "у точки сети — гости сети");
  console.log("wallet: ok");
})().catch((e) => { console.error("FAIL", e); process.exit(1); });
