"use strict";
/**
 * Долги поставщикам (касса → «Расчёты с поставщиками», receipts_journal.dart):
 * что не оплачено и до какого числа. Для платёжного календаря («Прибыль и
 * деньги») и напоминания владельцу в бот: накануне срока, в сам день и когда
 * срок прошёл. В сообщении только сумма и число накладных, без поставщиков:
 * ИП — это фамилия человека, а мессенджер иностранный.
 */
const { localDay } = require("./staff-schedule");

const HOURS = [10, 11, 12]; // сервер мог перезапускаться ровно в десять
const DAY = 86400e3;
const YMD = /^\d{4}-\d{2}-\d{2}$/;
const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };
const r2 = (v) => Math.round(v * 100) / 100;
const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : v instanceof Date ? v.getTime() : num(v));
const toPU = (q, u) => (u === "g" || u === "ml" ? q / 1000 : q);

/** Сумма строки прихода: из накладной, пока её подтверждают количество и цена (ReceiptDoc.sumOf). */
function lineSum(m) {
  const q = toPU(num(m.delta), m.unit), total = num(m.lineTotal), own = q * num(m.unitCost);
  return total > 0 && Math.abs(total - own) <= Math.abs(q) * 0.005 + 0.011 ? r2(total) : r2(own + 1e-9);
}

/** Неоплаченные накладные: [{id, supplier, debt, payUntil}]. rows — [{id, …данные}]. */
function openDebts(rows) {
  const by = new Map();
  for (const m of rows) {
    if (m.type !== "receipt" && m.type !== "oldDebt") continue;
    const id = m.invoiceKey ? `${m.invoiceKey}@${ms(m.createdAt)}` : m.id;
    if (!by.has(id)) by.set(id, { id, supplier: String(m.supplier || ""), sum: 0, paid: 0, payUntil: "" });
    const d = by.get(id);
    if (m.cancelled !== true) d.sum += lineSum(m);
    for (const p of Array.isArray(m.pays) ? m.pays : []) if (p) d.paid += num(p.amount);
    if (YMD.test(String(m.payUntil || ""))) d.payUntil = String(m.payUntil);
  }
  return [...by.values()].map((d) => ({ id: d.id, supplier: d.supplier, debt: r2(d.sum - d.paid), payUntil: d.payUntil })).filter((d) => d.debt > 0);
}

const addDays = (ymd, n) => new Date(Date.parse(`${ymd}T00:00:00Z`) + n * DAY).toISOString().slice(0, 10);

/** Ближайшие оплаты для календаря: просроченное — сегодняшним числом. */
function calendarOf(debts, today, days = 30) {
  const to = addDays(today, days);
  return debts.filter((d) => d.payUntil && d.payUntil <= to).map((d) => ({
    on: d.payUntil < today ? today : d.payUntil, title: `Поставщик ${d.supplier || "не указан"}${d.payUntil < today ? " (срок прошёл)" : ""}`,
    category: "Закупки", amount: d.debt,
  }));
}

/** О чём напомнить сегодня. told — {«этап:накладная»: день}. */
function reminder(debts, today, told = {}) {
  const tomorrow = addDays(today, 1);
  const stage = (d) => (!d.payUntil ? "" : d.payUntil < today ? "late" : d.payUntil === today ? "today" : d.payUntil === tomorrow ? "soon" : "");
  const fresh = debts.map((d) => ({ ...d, stage: stage(d), key: `${stage(d)}:${d.id}:${d.payUntil}` })).filter((d) => d.stage && !told[d.key]);
  const lines = [["late", "🔴 Срок прошёл"], ["today", "🟡 Заплатить сегодня"], ["soon", "Заплатить завтра"]].map(([s, t]) => {
    const list = fresh.filter((d) => d.stage === s);
    return list.length ? `${t}: ${new Intl.NumberFormat("ru-RU", { maximumFractionDigits: 2 }).format(r2(list.reduce((a, d) => a + d.debt, 0)))} ₽, накладных: ${list.length}` : "";
  }).filter(Boolean);
  return { lines, keys: fresh.map((d) => d.key) };
}

function createSupplierDebts({ db, ownerAlert }) {
  const tenant = (tid) => db().collection("tenants").doc(tid);

  async function debts(tid) {
    const [moves, ops] = await Promise.all(["inventoryMovements", "supplierOps"].map((c) => tenant(tid).collection(c).where("creditOpen", "==", true).get()));
    return openDebts([...moves.docs, ...ops.docs].map((d) => ({ ...(d.data() || {}), id: d.id })));
  }

  async function checkTenant(tid, t, now = Date.now()) {
    const { day, offset } = localDay(now, t.timezone || "Europe/Moscow");
    if (!HOURS.includes(new Date(now + offset).getUTCHours())) return false;
    const list = (await debts(tid)).filter((d) => d.payUntil);
    if (!list.length) return false;
    const ref = db().collection("supplierDebtState").doc(tid);
    const told = ((await ref.get()).data() || {}).told || {};
    const { lines, keys } = reminder(list, day, told);
    if (!lines.length) return false;
    // Закрытые накладные из памяти уходят, чтобы она не росла.
    const alive = new Set(list.map((d) => `${d.id}:${d.payUntil}`));
    const keep = Object.fromEntries(Object.entries(told).filter(([k]) => alive.has(k.slice(k.indexOf(":") + 1))));
    for (const k of keys) keep[k] = day;
    await ref.set({ told: keep });
    await ownerAlert(tid, `📦 ${t.name || "Заведение"}: расчёты с поставщиками.\n${lines.join("\n")}\nКому и сколько: касса, «Склад» → «Ещё» → «Расчёты с поставщиками».`);
    return true;
  }

  async function runAll(now = Date.now()) {
    const snap = await db().collection("tenants").where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const d of snap.docs) {
      const t = d.data() || {};
      if (t.demo === true || t.isDemo === true) continue;
      try {
        if (await checkTenant(d.id, t, now)) n++;
      } catch (e) {
        console.error(`supplier-debts ${d.id}:`, e.message || e);
      }
    }
    return n;
  }

  return { debts, checkTenant, runAll };
}

module.exports = { createSupplierDebts, openDebts, calendarOf, reminder, lineSum };
