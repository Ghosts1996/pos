"use strict";
// Сторож платформы: каждую беду устраиваем нарочно и смотрим, что он понял,
// починил и сказал — и что лишний раз промолчал.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createWatchman, createBurst, isNight } = require("./watchman");
const { watchChecks, daysLeft } = require("./watch-checks");
const MIN = 60000, HOUR = 60 * MIN, GB = 1024 ** 3, MB = 1024 ** 2;

let failed = 0;
const test = async (name, fn) => {
  try { await fn(); console.log(`  ok   ${name}`); } catch (e) { failed += 1; console.error(`  FAIL ${name}\n${e.stack}`); }
};
const has = (text, ...parts) => { for (const p of parts) assert.ok(p instanceof RegExp ? p.test(text) : text.includes(p), `нет «${p}» в:\n${text}`); };
const alarms = (list) => list.filter((x) => x.includes("⚠️") || x.includes("🚨"));

/** Здоровый сервер, который можно портить. */
function stand(over = {}) {
  const s = {
    t: Date.parse("2026-12-24T09:30:00Z"), // четверг, 12:30 по Москве
    free: 14 * GB, junk: 0, dbMs: 5, dbFail: "", pages: {}, lag: 5, mem: 700 * MB, mail: "", failed: [], rollout: { state: "done" }, jobs: [],
    backup: null, log: { count: 3, top: "" }, kassas: 9, up: 5 * HOUR, did: [], ai: null, asked: 0, said: [], db: createLocalDb({ admin }),
  };
  const now = () => s.t;
  s.e500 = createBurst(10 * MIN, now);
  s.client = createBurst(20 * MIN, now);
  const d = {
    now, diskFree: () => s.free,
    sweepBuilds: async () => { s.did.push("sweep"); s.free += s.junk; s.junk = 0; },
    dbPulse: async () => { if (s.dbFail) throw new Error(s.dbFail); s.t += s.dbMs; },
    publicUrls: [["сайт", "site"], ["сервер касс", "api"]], piiHealth: "pii",
    httpGet: async (u) => { if (s.pages[u] === "down") throw new Error("ECONNREFUSED"); return { status: s.pages[u] || 200 }; },
    loopLag: () => s.lag, memFree: () => s.mem, memUsed: () => 400 * MB, uptime: () => s.up,
    errors500: s.e500, clientErrors: s.client, kassasOnline: () => s.kassas, mailProblem: async () => s.mail,
    failedBuilds: async () => s.failed, rebuild: async (id) => { s.did.push(`build ${id}`); return true; },
    rollout: async () => s.rollout, reach: async () => s.reach || null, jobs: () => s.jobs,
    pull: async () => s.pull || null,
    lastBackupAt: async () => (s.backup === null ? s.t - HOUR : s.backup),
    makeBackup: async () => { s.did.push("backup"); s.backup = s.t; return true; },
    logErrors: () => s.log,
  };
  s.make = () => createWatchman({
    ref: () => s.db.collection("platformStatus").doc("watchman"), now, timeoutMs: 200,
    checks: over.checks ? over.checks(d) : watchChecks(d),
    log: { log() {}, warn() {}, error() {} },
    alarm: async (h) => { s.said.push(h); },
    context: (since) => (s.fresh && since >= s.fresh ? "Началось через 3 мин после обновления." : ""),
    explain: async (x) => { s.asked += 1; s.seen = x; if (!s.ai) throw new Error("ИИ недоступен"); return s.ai; },
  });
  s.w = s.make();
  /** Прошло n минут, сторож ходит каждую. Вернёт всё, что он сказал за это время. */
  s.pass = async (n) => {
    const from = s.said.length;
    for (let i = 0; i < n; i++) { s.t += MIN; s.up += MIN; await s.w.tick(); }
    return s.said.slice(from);
  };
  return s;
}

async function main() {
  await test("всё в порядке — молчит сутки и дольше, ИИ не тратит", async () => {
    const s = stand();
    assert.deepEqual(await s.pass(26 * 60), []);
    assert.equal(s.asked, 0);
    assert.equal(s.w.status().problems.length, 0);
  });

  await test("одиночный сбой — не беда", async () => {
    const s = stand();
    await s.pass(5);
    s.dbFail = "SQLITE_BUSY"; await s.pass(1); s.dbFail = "";
    s.pages.site = 502; await s.pass(1); s.pages = {};
    assert.deepEqual(await s.pass(60), []);
  });

  await test("кончилось место — одно сообщение с первопричиной, следствия строкой; освободили — «в порядке»", async () => {
    const s = stand();
    await s.pass(12);
    s.free = 0.4 * GB; s.dbMs = 9000; s.lag = 4000; s.backup = s.t - 60 * HOUR;
    for (let i = 0; i < 9; i++) s.e500.add("/db/commit", "");
    const said = await s.pass(90);
    assert.equal(alarms(said).length, 1, said.join("\n---\n"));
    has(said.join("\n"), "Место на диске", /Из-за этого ещё: .*база данных/, "Что сделать: освободите");
    assert.ok(!s.did.includes("backup"), "следствие не чиним, пока жива причина");
    s.free = 9 * GB; s.dbMs = 5; s.lag = 5; s.backup = null;
    const ok = await s.pass(40);
    has(ok.join("\n"), "✅ <b>Место на диске");
    assert.deepEqual(alarms(ok), []);
  });

  await test("место занял мусор — убрал сам и не беспокоил; утром рассказал", async () => {
    const s = stand();
    await s.pass(12);
    s.free = 1 * GB; s.junk = 5 * GB;
    assert.deepEqual(await s.pass(60), []);
    assert.deepEqual(s.did, ["sweep"]);
    has((await s.pass(22 * 60)).join("\n"), "☀️", "за сутки", "Починил сам — 1", "5,0 ГБ");
  });

  await test("место тает — предупреждает заранее, за дни", async () => {
    const day = (i, free) => ({ at: i * 24 * HOUR, free: free * GB });
    assert.equal(daysLeft([day(0, 14), day(1, 14), day(2, 14), day(3, 14)], 1.5 * GB), null);
    assert.ok(Math.abs(daysLeft([day(0, 12), day(1, 10), day(2, 8), day(3, 6)], 1.5 * GB) - 2.25) < 0.01);
    const s = stand();
    for (let i = 0; i < 5 && !s.said.length; i++) { s.free -= 2.4 * GB; await s.pass(24 * 60); }
    has(s.said.join("\n"), "быстро тает", /хватит примерно на \d дн/);
  });

  await test("ночью будит только срочным, остальное — утром", async () => {
    const s = stand();
    s.t = Date.parse("2026-12-24T22:30:00Z"); // 01:30 по Москве
    await s.pass(3);
    assert.ok(isNight(s.t));
    s.jobs = [{ name: "usage", fails: 3, error: "x" }];
    assert.deepEqual(await s.pass(60), []);
    s.pages.site = "down";
    has((await s.pass(12)).join("\n"), "🚨 <b>Сайт");
    s.pages = {};
    has((await s.pass(7 * 60)).join("\n"), "✅ <b>Сайт", "Задачи по расписанию");
  });

  await test("одна беда — одно сообщение, напоминание через 12 часов, перезапуск сервера не сбивает", async () => {
    const s = stand();
    await s.pass(5);
    s.mail = "535 Authentication failed";
    const a = await s.pass(5 * 60);
    assert.equal(a.length, 1);
    has(a[0], "Письма не уходят: 535");
    s.w = s.make();
    assert.deepEqual(await s.pass(3 * 60), []);
    const b = alarms(await s.pass(6 * 60));
    assert.equal(b.length, 1);
    has(b[0], /всё ещё, уже 1[1-4] ч/);
    s.mail = "";
    has((await s.pass(10)).join("\n"), "✅ <b>Почта");
  });

  await test("сборки: пересобирает сам; не вышло — называет заведение и причину", async () => {
    const s = stand();
    await s.pass(12);
    s.failed = [{ tenantId: "A", name: "Берег", why: "шаг «Unit tests»" }];
    assert.deepEqual(await s.pass(30), []);
    assert.deepEqual(s.did, ["build A"]);
    s.failed = [];
    assert.deepEqual(await s.pass(20), [], "собралось — говорить не о чем");
    s.failed = [{ tenantId: "A", name: "Берег", why: "шаг «Unit tests»" }];
    s.rollout = { state: "paused", reason: "Сборка не удалась" };
    has((await s.pass(4 * 60)).join("\n"), "«Берег» (шаг «Unit tests»)", "Пробовал сам: запустил сборку", "Из-за этого ещё: обновление касс остановилось");
    assert.ok(s.did.length <= 4, `не бесконечно: ${s.did}`);
  });

  await test("обновление собрано, а кассы его не ставят: сутки — тишина, потом одно сообщение; обновилась хоть одна — тишина", async () => {
    const s = stand();
    s.reach = { total: 6, updated: 0, doneAt: s.t, behind: [] };
    assert.deepEqual(await s.pass(22 * 60), [], "до суток — рано");
    has((await s.pass(5 * 60)).join("\n"), "Обновление не доходит до касс", "ни одна касса из 6");
    const b = stand();
    b.reach = { total: 6, updated: 1, doneAt: b.t - 3 * 24 * HOUR, behind: [] };
    assert.deepEqual(await b.pass(3 * 60), []);
  });

  await test("считаем только кассы, что были на связи после сборки; Windows и Android — по своим сборкам", async () => {
    const { createUpdateReach, countReach, reachText } = require("./update-reach");
    const at = 1000, dev = (platform, appBuild, seen) => ({ platform, appBuild, seen });
    const r = countReach([
      { id: "a", name: "Берег", builds: { android: { n: 900, at }, windows: { n: 899, at } }, devices: [
        dev("android", 900, 2000), dev("android", 850, 2000), dev("android", undefined, 2000), dev("windows", 899, 2000), dev("android", 850, 500)] },
      { id: "b", name: "Маяк", builds: { android: { n: 901, at } }, devices: [dev("android", 905, 2000), dev("windows", 1, 2000)] },
      { id: "c", name: "Пусто", builds: {}, devices: [dev("android", 1, 2000)] },
    ]);
    assert.deepEqual([r.total, r.updated, r.behind, r.version], [5, 3, [{ id: "a", name: "Берег", left: 2 }], 901]);
    assert.equal(reachText(r), "Обновление дошло до 3 из 5 касс. На прежней версии: «Берег» — 2.");
    assert.equal(reachText({ total: 4, updated: 4, behind: [] }), "Обновление стоит на всех кассах, что были на связи: 4.");
    assert.equal(reachText(null), "");

    const db = createLocalDb({ admin }), T = admin.firestore.Timestamp.fromMillis;
    const put = (p, d) => db.doc(p).set(d);
    await put("tenants/a", { name: "Берег", status: "active", appBuild: { sha: "s1" } });
    await put("tenants/demo", { name: "Демо", demo: true, appBuild: { sha: "s1" } });
    await put("tenants/idle", { name: "Спит", appBuild: { sha: "s1", skipped: "idle" } });
    for (const t of ["demo", "idle"]) await put(`tenants/${t}/devices/x`, { platform: "android", seenAt: T(9e6) });
    await put("buildJobs/1", { tenantId: "a", rolloutSha: "s1", type: "pos", platform: "android", status: "success", buildNumber: 900, completedAt: T(5e6) });
    await put("buildJobs/2", { tenantId: "a", rolloutSha: "s1", type: "guest", platform: "android", status: "success", buildNumber: 990, completedAt: T(5e6) });
    await put("tenants/a/devices/new", { platform: "android", appBuild: 900, seenAt: T(6e6) });
    await put("tenants/a/devices/works", { platform: "android", appBuild: 850, seenAt: T(1e6) });
    await put("tenants/a/devices/gone", { platform: "android", appBuild: 1, seenAt: T(6e6), status: "removed" });
    const u = createUpdateReach({ db: () => db, users: async () => new Map([["works", 7e6]]) });
    assert.equal(await u.reach({ sha: "s1", state: "running" }), null, "ещё собирается");
    const x = await u.reach({ sha: "s1", state: "done" });
    assert.deepEqual([x.total, x.updated, x.behind.length, x.doneAt], [2, 1, 1, 5e6]);
  });

  await test("кассы пропали разом — срочно; закрылись по одной или сервер перезапускался — нет", async () => {
    const s = stand();
    await s.pass(12);
    s.kassas = 1;
    has((await s.pass(6)).join("\n"), "🚨 <b>Кассы разом пропали", "Было 9, осталось 1");
    const b = stand();
    await b.pass(12);
    for (let n = 9; n > 0; n--) { b.kassas = n; await b.pass(12); }
    assert.deepEqual(b.said, [], "вечером заведения закрываются постепенно");
    const c = stand();
    await c.pass(12);
    c.up = 0; c.kassas = 0;
    assert.deepEqual(await c.pass(9), []);
  });

  await test("одинаковая ошибка у многих и ошибки 500 — с адресом; у одного человека — тишина", async () => {
    const s = stand();
    await s.pass(5);
    s.fresh = s.t;
    for (let i = 0; i < 40; i++) s.client.add("/app — x is not a function", "один");
    assert.deepEqual(await s.pass(5), []);
    for (const w of ["a", "b", "c", "d"]) s.client.add("/app — x is not a function", w);
    has((await s.pass(4)).join("\n"), "у 5 человек", "после обновления");
    for (let i = 0; i < 20; i++) s.e500.add("/stock", "");
    has((await s.pass(4)).join("\n"), "чаще всего /stock");
  });

  await test("учится, как обычно бывает: привычный шум не пугает, необычный — да", async () => {
    const s = stand();
    s.log = { count: 20, top: "обычное" };
    await s.pass(4 * 24 * 60);
    assert.deepEqual(alarms(s.said), []);
    s.log = { count: 400, top: "SMTP #" };
    has((await s.pass(150)).join("\n"), "За час 400, обычно в это время около 20");
  });

  await test("ИИ добавляет догадку, но сообщение уходит и без него; не больше шести раз в сутки", async () => {
    const s = stand();
    await s.pass(5);
    s.ai = "Скорее всего, сменился пароль почты. Проверьте *ящик*.";
    s.mail = "535";
    has((await s.pass(150)).join("\n"), "🧠 Предположение ИИ: Скорее всего, сменился пароль почты. Проверьте ящик.");
    const q = stand();
    await q.pass(5);
    q.mail = "535";
    has((await q.pass(150)).join("\n"), "Письма не уходят");
    const many = stand();
    await many.pass(3);
    for (let i = 0; i < 10; i++) { many.pages.site = "down"; await many.pass(15); many.pages = {}; await many.pass(10); }
    assert.ok(many.asked > 0 && many.asked <= 6, String(many.asked));
  });

  await test("ослеп — тоже говорит; сломанная проверка не мешает остальным; чужой текст не ломает разметку", async () => {
    const s = stand({
      checks: (d) => [
        { id: "bad", title: "Сломанная", every: MIN, urgent: true, run: async () => { throw new Error("нет <доступа>"); } },
        { id: "hang", title: "Зависшая", every: MIN, urgent: true, run: () => new Promise(() => {}) },
        ...watchChecks(d),
      ],
    });
    s.pages.pii = 503;
    has((await s.pass(9)).join("\n"), "не могу проверить: нет &lt;доступа&gt;", "не могу проверить: не ответила", "Справочник имён");
  });

  await test("настоящий сервер: все проверки выполняются", async () => {
    const fs = require("fs"), os = require("os"), path = require("path"), crypto = require("crypto");
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "watch-"));
    Object.assign(process.env, {
      PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: `${dir}/d.sqlite`, SUPPORT_DB_FILE: `${dir}/s.json`, AUTH_DB_FILE: `${dir}/a.json`,
      BACKUP_DIR: `${dir}/b`, DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", TENANT_BUILDS_DIR: `${dir}/tb`, PII_GATEWAY_URL: "http://127.0.0.1:1/",
      TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
    });
    fs.mkdirSync(`${dir}/tb`);
    global.fetch = async () => { throw new Error("наружу нельзя"); };
    const server = require("./server.js");
    await new Promise((r) => setTimeout(r, 300));
    const errors = [];
    const was = console.error;
    console.error = (...a) => errors.push(a.join(" "));
    await server.watchman.tick();
    console.error = was;
    assert.deepEqual(errors.filter((x) => x.includes("сторож")), [], "ни одна проверка не падает");
    const saved = (await server.localDataStore().doc("platformStatus/watchman").get()).data();
    assert.ok(Object.keys(saved.checks).length >= 14, JSON.stringify(Object.keys(saved.checks)));
    fs.rmSync(dir, { recursive: true, force: true });
  });

  console.log(failed ? `\nсторож: упало ${failed}` : "\nсторож: ок");
  process.exit(failed ? 1 : 0);
}
main();
