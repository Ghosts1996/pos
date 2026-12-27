"use strict";
/**
 * Предохранитель (mass-guard.js): сбились часы или «закончились» сразу многие —
 * сервер никого не закрывает и ничего не стирает.
 */
const os = require("os"), fs = require("fs"), path = require("path");
const assert = require("assert/strict");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mass-"));
Object.assign(process.env, {
  PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: `${dir}/d.sqlite`, SUPPORT_DB_FILE: `${dir}/s.json`, AUTH_DB_FILE: `${dir}/a.json`,
  BACKUP_DIR: `${dir}/b`, DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", PII_GATEWAY_URL: "http://127.0.0.1:1/", TELEGRAM_SECRET_KEY: "x".repeat(40),
});
const admin = require("firebase-admin");
const server = require("./server");
const { createMassGuard, HOLD_MS } = require("./mass-guard");
const store = server.localDataStore();
const DAY = 86400000, MIN = 60000;
const T = (x) => admin.firestore.Timestamp.fromMillis(x);
let n = 0;
const ok = (x, text) => { n++; assert.ok(x, text); };
const status = async (x) => (await store.doc(x).get()).data()?.status;
const quiet = { error: () => {} };

async function main() {
  // Подставная почта — до первого письма сервера: почтовик он запоминает.
  const mails = [];
  const smtp = require("net").createServer((c) => {
    let data = false, buf = "", body = "";
    c.on("error", () => {});
    c.write("220 test\r\n");
    c.on("data", (d) => {
      buf += d;
      for (let i; (i = buf.indexOf("\r\n")) >= 0;) {
        const l = buf.slice(0, i); buf = buf.slice(i + 2);
        if (data) { if (l === ".") { data = false; mails.push(body); body = ""; c.write("250 ok\r\n"); } else body += `${l}\n`; }
        else if (/^EHLO/i.test(l)) c.write("250-test\r\n250 AUTH PLAIN\r\n");
        else if (/^AUTH/i.test(l)) c.write("235 ok\r\n");
        else if (/^DATA/i.test(l)) { data = true; c.write("354 go\r\n"); }
        else c.write("250 ok\r\n");
      }
    });
  });
  await new Promise((r) => smtp.listen(0, "127.0.0.1", r));
  Object.assign(process.env, { SMTP_HOST: "127.0.0.1", SMTP_PORT: String(smtp.address().port), SMTP_USER: "z@zalpos.ru", ["SMTP_" + "PASS"]: "proba" });

  // 1. Часы: чужие серверы отвечают настоящим временем, наши — ведём сами.
  const real = Date.now();
  let wall = real, mono = 0, calls = 0, offline = false, liar = false;
  const fetchImpl = async (u) => {
    calls++;
    if (offline) throw new Error("нет сети");
    const at = real + mono + (liar && u.includes("ya.ru") ? 40 * DAY : 0);
    return { headers: { get: () => new Date(at).toUTCString() } };
  };
  const said = [];
  const make = () => createMassGuard({ db: () => store, admin, alarm: (h) => said.push(h), fetchImpl, now: () => wall, tick: () => mono, log: quiet });
  const go = (x) => { wall += x; mono += x; };
  let g = make();
  ok(await g.clock() === "ok", "время верное");
  const was = calls;
  go(60 * MIN);
  ok(await g.clock() === "ok" && calls === was, "между сверками чужие серверы не беспокоим");
  go(6 * 60 * MIN);
  ok(await g.clock() === "ok" && calls > was, "через шесть часов сверяем снова");
  wall += 40 * DAY;
  ok(await g.clock() === "bad" && said.length === 1 && said[0].includes("спешат"), "часы прыгнули вперёд — поймали сразу");
  ok(await g.clock() === "bad" && said.length === 1, "и не шлём одно и то же");
  wall -= 40 * DAY;
  ok(await g.clock() === "ok", "часы поправили — работаем");
  wall -= 2 * DAY;
  ok(await g.clock() === "bad", "прыгнули назад");
  wall += 2 * DAY;
  g = make(); offline = true;
  ok(await g.clock() === "unknown", "сети нет — не знаем");
  offline = false; go(6 * MIN); liar = true;
  ok(await g.clock() === "ok", "один чужой сервер врёт — верим двум другим");
  liar = false;

  // 2. Слишком много сразу.
  await store.doc("platformStatus/massGuard").delete();
  said.length = 0;
  ok(!(await g.hold("close", 3, 3)), "трое — обычное дело");
  ok(!(await g.hold("close", 30, 200)), "много, но небольшая доля");
  ok(await g.hold("close", 40, 100) && said.length === 1 && said[0].includes("40 из 100"), "сорок процентов разом — ждём и зовём");
  go(DAY);
  ok(await g.hold("close", 41, 100) && said.length === 1, "сутки спустя ещё ждём, сообщение одно");
  go(HOLD_MS);
  ok(!(await g.hold("close", 41, 100)), "двое суток прошло, никто не вмешался — так и надо");
  ok(!(await g.hold("close", 1, 100)) && await g.hold("close", 50, 100), "следующий сбой — отсчёт заново");

  // 3. На настоящих задачах сервера.
  const seed = async (left) => {
    for (let i = 0; i < 10; i++) {
      await store.doc(`tenants/m${i}`).set({ name: `m${i}`, status: "active" });
      await store.doc(`subscriptions/m${i}`).set({ status: "active", planId: "pro", currentPeriodEnd: T(Date.now() + left(i)) });
    }
    await store.doc("platformStatus/massGuard").delete();
  };
  const alive = async () => { let k = 0; for (let i = 0; i < 10; i++) if (await status(`tenants/m${i}`) === "active") k++; return k; };
  const guard = (clock, hold) => ({ clock: async () => clock, hold: hold || server.massGuard.hold });
  await seed(() => 5 * DAY);
  await server.runExpireSubscriptions(Date.now() + 40 * DAY, { guard: guard("bad") });
  ok(await alive() === 10, "часы врут — никого не закрыли");
  await server.runExpireSubscriptions(Date.now() + 40 * DAY, { guard: guard("unknown") });
  ok(await alive() === 10, "время не сверено, а закончились все — ждём");
  await seed((i) => (i < 2 ? -MIN : 5 * DAY));
  await server.runExpireSubscriptions(Date.now(), { guard: guard("unknown") });
  ok(await alive() === 8, "двое просрочили по-настоящему — закрыты");
  let charged = 0;
  await store.doc("subscriptions/m5").set({ status: "active", planId: "pro", provider: "robokassa", robokassaParentInvId: "1", currentPeriodEnd: T(Date.now() + 1000), renewalReminderAt: T(Date.now() - 2 * DAY) });
  await server.runChargeRecurringSubscriptions(Date.now(), { guard: guard("bad"), charge: async () => { charged++; } });
  ok(charged === 0, "часы врут — карту не трогаем");

  // Удаление данных: только при сверенном времени и не всех разом.
  const old = async (k) => {
    for (let i = 0; i < 10; i++) {
      await store.doc(`tenants/m${i}`).set({ name: `m${i}`, status: i < k ? "past_due" : "active" });
      await store.doc(`tenants/m${i}/menuItems/x`).set({ name: "Кофе" });
      await store.doc(`subscriptions/m${i}`).set(i < k ? { status: "past_due", pastDueSince: T(Date.now() - 20 * DAY) } : { status: "active", currentPeriodEnd: T(Date.now() + 9 * DAY) });
    }
    await store.doc("platformStatus/massGuard").delete();
  };
  const menus = async () => { let k = 0; for (let i = 0; i < 10; i++) if ((await store.doc(`tenants/m${i}/menuItems/x`).get()).exists) k++; return k; };
  await old(2);
  for (const c of ["bad", "unknown"]) await server.runEnforceGracePeriod({ guard: guard(c) });
  ok(await menus() === 10, "время неверное или не сверено — ничего не стёрто");
  await old(8);
  await server.runEnforceGracePeriod({ guard: guard("ok") });
  ok(await menus() === 10, "срок хранения вышел сразу у восьми из десяти — не стираем");
  await old(2);
  await server.runEnforceGracePeriod({ guard: guard("ok") });
  ok(await menus() === 8 && await status("tenants/m0") === "deleted" && await status("tenants/m5") === "active", "двое — как положено, остальные целы");
  // 4. Тревога уходит и на почту: бота могли заблокировать.
  await store.doc("platformConfig/legal").set({ email: "owner@zalpos.ru" });
  for (let i = 0; i < 3; i++) server.platformAlarm("🚨 <b>Оплата подписок не работает</b>\nСумма &lt; 1 ₽");
  for (let i = 0; i < 50 && !mails.some((m) => m.includes("owner@")); i++) await new Promise((r) => setTimeout(r, 100));
  await new Promise((r) => setTimeout(r, 300));
  const mine = mails.filter((m) => m.includes("owner@"));
  const body = Buffer.from((mine[0] || "").split("\n\n").slice(1).join("").replace(/\s/g, ""), "base64").toString();
  ok(mine.length === 1, `письмо одно, владельцу платформы: ${mine.length}`);
  ok(body.includes("Сумма < 1 ₽") && !body.includes("<b>"), `текст без разметки: ${body.slice(0, 200)}`);
  console.log(`mass-guard: ${n} проверок`);
}
main().then(() => process.exit(0), (e) => { console.error(e); process.exit(1); });
