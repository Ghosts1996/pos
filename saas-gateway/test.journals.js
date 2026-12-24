"use strict";
// Напоминание о журналах смены (journals.js): только тем, кто их ведёт, раз в день, без имён.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createJournals, missing } = require("./journals");

(async () => {
  assert.deepEqual(missing({ day: {}, setup: null, onShift: ["a", "b"] }), ["осмотр сотрудников (2)", "температура (2)"]);
  assert.deepEqual(missing({ day: { health: { a: { ok: false } }, temps: { c: { t: 0 } } }, setup: { units: [{ id: "c" }, { id: "f", kind: "fryer" }] }, onShift: ["a"] }), []);

  const db = createLocalDb({ admin });
  const now = Date.UTC(2026, 11, 24, 12, 5); // 15:05 в Москве
  const T = db.collection("tenants").doc("j1");
  await T.set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  await T.collection("shifts").doc("s").set({ status: "open" });
  await T.collection("staffShifts").doc("x").set({ status: "open", employeeId: "e1", employeeName: "Анна" });
  const sent = [];
  const j = createJournals({ db: () => db, ownerAlert: async (tid, text) => { sent.push(text); } });
  assert.equal(await j.runAll(now), 0, "журналы не ведут — молчим");
  await T.collection("journalDays").doc("2026-12-23").set({ day: "2026-12-23", health: {} });
  assert.equal(await j.runAll(now - 3 * 3600e3), 0, "в полдень рано");
  assert.equal(await j.runAll(now), 1);
  assert.match(sent[0], /^📋 Кафе: в журналах за сегодня не отмечено — осмотр сотрудников \(1\), температура \(2\)/);
  assert.ok(!sent[0].includes("Анна"), "имён в мессенджер не шлём");
  assert.equal(await j.runAll(now + 60e3), 0, "второй раз за день не пишем");
  const next = now + 86400e3;
  await T.collection("journalDays").doc("2026-12-25").set({ day: "2026-12-25", health: { e1: { ok: true } }, temps: { cold1: { t: 4 }, cold2: { t: -19 } } });
  assert.equal(await j.runAll(next), 0, "всё отмечено");
  await T.collection("journalDays").doc("2026-12-25").set({ day: "2026-12-25" });
  await T.collection("meta").doc("venueProfile").set({ journalsEnabled: false });
  assert.equal(await j.runAll(next), 0, "выключили — молчим");
  await T.collection("meta").doc("venueProfile").set({});
  await T.collection("shifts").doc("s").set({ status: "closed" });
  assert.equal(await j.runAll(next), 0, "выходной — молчим");
  console.log("journals: ok");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
