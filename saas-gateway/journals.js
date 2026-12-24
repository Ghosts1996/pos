"use strict";
/**
 * Журналы смены (касса → «Журналы и чек-листы»): напоминание владельцу в бот,
 * если к 15:00 по поясу заведения не отмечены осмотр сотрудников или
 * температура холодильников. Пишем только тем, кто журналы ведёт (отметки за
 * последние 7 дней) и у кого сегодня открыта смена; раз в день, без имён.
 */
const { localDay } = require("./staff-schedule");

const HOUR = 15;
const DAY = 86400e3;

/** Чего не хватает сегодня. Чистая функция. */
function missing({ day = {}, setup = null, onShift = [] }) {
  const units = (setup && Array.isArray(setup.units) ? setup.units : [{ id: "cold1" }, { id: "cold2" }]).filter((u) => u && u.kind !== "fryer");
  const health = day.health || {};
  const temps = day.temps || {};
  const people = onShift.filter((id) => !health[id]).length;
  const cold = units.filter((u) => !temps[u.id] || typeof temps[u.id].t !== "number").length;
  return [people ? `осмотр сотрудников (${people})` : "", cold ? `температура (${cold})` : ""].filter(Boolean);
}

function createJournals({ db, ownerAlert }) {
  const tenants = () => db().collection("tenants");

  async function checkTenant(tid, t, now = Date.now()) {
    const { day, offset } = localDay(now, t.timezone || "Europe/Moscow");
    if (new Date(now + offset).getUTCHours() !== HOUR) return false;
    const ref = tenants().doc(tid);
    const from = new Date(now + offset - 7 * DAY).toISOString().slice(0, 10);
    const days = await ref.collection("journalDays").where("day", ">=", from).get();
    if (!days.docs.some((d) => d.id < day)) return false; // журналы не ведут — не беспокоим
    const profile = (await ref.collection("meta").doc("venueProfile").get()).data() || {};
    if (profile.journalsEnabled === false) return false;
    const stateRef = db().collection("journalState").doc(tid);
    if (((await stateRef.get()).data() || {}).day === day) return false;
    const [shift, staff, setup] = await Promise.all([
      ref.collection("shifts").where("status", "==", "open").limit(1).get(),
      ref.collection("staffShifts").where("status", "==", "open").get(),
      ref.collection("settings").doc("journals").get(),
    ]);
    if (!shift.docs.length) return false;
    const today = days.docs.find((d) => d.id === day);
    const list = missing({ day: today ? today.data() : {}, setup: setup.data() || null, onShift: [...new Set(staff.docs.map((d) => d.data().employeeId).filter(Boolean))] });
    if (!list.length) return false;
    await stateRef.set({ day });
    await ownerAlert(tid, `📋 ${t.name || "Заведение"}: в журналах за сегодня не отмечено — ${list.join(", ")}. Отметить: касса, меню сотрудника → «Журналы и чек-листы».`);
    return true;
  }

  async function runAll(now = Date.now()) {
    const snap = await tenants().where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const d of snap.docs) {
      const t = d.data() || {};
      if (t.demo === true || t.isDemo === true) continue;
      try {
        if (await checkTenant(d.id, t, now)) n++;
      } catch (e) {
        console.error(`journals ${d.id}:`, e.message || e);
      }
    }
    return n;
  }

  return { runAll, checkTenant };
}

module.exports = { createJournals, missing };
