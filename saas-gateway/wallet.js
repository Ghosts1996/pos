"use strict";
/**
 * Депозиты и долги гостей (касса SaaS, lib/services/wallet_service.dart):
 * сводка для кабинета («Гости» → «Депозиты и долги») и напоминание
 * владельцу в бот о старых долгах. Только цифры: имена и телефоны гостей —
 * персональные данные, в мессенджер (за рубежом) и в сводку не уходят;
 * кто именно должен — на кассе: Админ → «Депозиты и долги».
 *
 * Данные: профили гостей clients/{uid} (у точки сети — chains/{сеть}/clients)
 * с полями depositBalance, debtBalance, debtSince; настройки —
 * tenants/{t}/settings/wallet (debtsOn, remindDays…).
 */

const DAY = 86400e3;

const r2 = (v) => Math.round((Number(v) || 0) * 100) / 100;
const msOf = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : v instanceof Date ? v.getTime() : Number(v) || 0);

/** Сводка по профилям гостей. Чистая функция. */
function summarize(clients, { remindDays = 14, now = Date.now() } = {}) {
  const out = {
    debt: { total: 0, count: 0, overdue: 0, overdueSum: 0, oldestDays: 0 },
    deposit: { total: 0, count: 0 },
  };
  for (const c of clients) {
    const debt = r2(c.debtBalance);
    const dep = r2(c.depositBalance);
    if (debt > 0.004) {
      out.debt.total += debt;
      out.debt.count++;
      const since = msOf(c.debtSince);
      const days = since ? Math.floor((now - since) / DAY) : 0;
      if (days > out.debt.oldestDays) out.debt.oldestDays = days;
      if (remindDays > 0 && since && days >= remindDays) {
        out.debt.overdue++;
        out.debt.overdueSum += debt;
      }
    }
    if (dep > 0.004) {
      out.deposit.total += dep;
      out.deposit.count++;
    }
  }
  out.debt.total = r2(out.debt.total);
  out.debt.overdueSum = r2(out.debt.overdueSum);
  out.deposit.total = r2(out.deposit.total);
  return out;
}

/** «3 гостя» */
function guestsWord(n) {
  const m10 = n % 10, m100 = n % 100;
  if (m10 === 1 && m100 !== 11) return "гость";
  if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return "гостя";
  return "гостей";
}

const rub = (v) => `${Math.round(Number(v) || 0).toLocaleString("ru-RU").replace(/ /g, " ")} ₽`;

function reminderText(name, s, remindDays) {
  const n = s.debt.overdue;
  return `💳 ${name || "Заведение"}: ${n} ${guestsWord(n)} ${n === 1 ? "должен" : "должны"} ${rub(s.debt.overdueSum)} дольше ${remindDays} дн. ` +
    "Кто именно — касса → Админ → «Депозиты и долги».";
}

function localHour(now, tz) {
  try {
    return +new Intl.DateTimeFormat("en-GB", { timeZone: tz, hour: "2-digit", hourCycle: "h23" }).format(new Date(now));
  } catch (_) {
    return new Date(now).getUTCHours() + 3;
  }
}

function localDay(now, tz) {
  try {
    return new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(new Date(now));
  } catch (_) {
    return new Date(now).toISOString().slice(0, 10);
  }
}

function createWallet({ db, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, telegram }) {
  const tenants = () => db().collection("tenants");

  async function rootOf(tid) {
    const t = (await tenants().doc(tid).get()).data() || {};
    const chainId = String(t.chainId || "");
    // Функция, а не ссылка: каждый запрос — с чистыми условиями.
    const clients = () => (chainId ? db().collection("chains").doc(chainId).collection("clients") : tenants().doc(tid).collection("clients"));
    return { t, chainId, clients };
  }

  async function settingsOf(tid) {
    const s = (await tenants().doc(tid).collection("settings").doc("wallet").get()).data() || {};
    const rd = Number(s.remindDays);
    return {
      depositsOn: s.depositsOn === true,
      tableDepositOn: s.tableDepositOn === true,
      tableDepositBurn: s.tableDepositBurn === true,
      debtsOn: s.debtsOn === true,
      debtLimit: Number(s.debtLimit) > 0 ? r2(s.debtLimit) : 5000,
      debtShowGuest: s.debtShowGuest !== false,
      debtRepayOnPay: s.debtRepayOnPay !== false,
      remindDays: Number.isFinite(rd) ? Math.max(0, Math.min(365, Math.round(rd))) : 14,
    };
  }

  async function loadClients(clients) {
    const [debt, dep] = await Promise.all([
      clients().where("debtBalance", ">", 0).get(),
      clients().where("depositBalance", ">", 0).get(),
    ]);
    const map = new Map();
    for (const d of [...debt.docs, ...dep.docs]) map.set(d.id, d.data() || {});
    return [...map.values()];
  }

  async function summary(tid, now = Date.now()) {
    const { clients } = await rootOf(tid);
    const settings = await settingsOf(tid);
    const s = summarize(await loadClients(clients), { remindDays: settings.remindDays, now });
    return { settings, ...s };
  }

  /** POST /guestWallet {tenantId} — сводка для кабинета. */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = String(body.tenantId || "");
    if (!tid) throw new HttpError(400, "Нет заведения");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager"]);
    sendJson(res, 200, { ok: true, ...(await summary(tid)) });
  }

  /** Раз в день, после 12:00 по поясу заведения: долги старше N дней — владельцу в бот. */
  async function checkTenant(tid, t, now = Date.now()) {
    const settings = await settingsOf(tid);
    if (!settings.debtsOn || settings.remindDays <= 0) return 0;
    const tz = t.timezone || "Europe/Moscow";
    if (localHour(now, tz) < 12) return 0;
    const day = localDay(now, tz);
    const { chainId, clients } = await rootOf(tid);
    // У сети гости общие: напоминаем один раз на сеть.
    const stateRef = db().collection("walletState").doc(chainId ? `c_${chainId}` : `t_${tid}`);
    const state = (await stateRef.get()).data() || {};
    if (state.lastAlertDay === day) return 0;
    const debtors = (await clients().where("debtBalance", ">", 0).get()).docs.map((d) => d.data() || {});
    const s = summarize(debtors, { remindDays: settings.remindDays, now });
    await stateRef.set({ lastAlertDay: day, lastCheckAt: new Date(now) }, { merge: true });
    if (!s.debt.overdue) return 0;
    await telegram.ownerAlert(tid, reminderText(t.name, s, settings.remindDays));
    return 1;
  }

  async function runAll(now = Date.now()) {
    const snap = await tenants().where("status", "in", ["active", "trial"]).get();
    let n = 0;
    for (const d of snap.docs) {
      const t = d.data() || {};
      if (t.demo === true || t.isDemo === true) continue;
      try {
        n += await checkTenant(d.id, t, now);
      } catch (e) {
        console.error(`wallet ${d.id}:`, e.message || e);
      }
    }
    return n;
  }

  return { handle, summary, checkTenant, runAll };
}

module.exports = { createWallet, summarize, reminderText, guestsWord };
