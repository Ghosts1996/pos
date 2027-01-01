"use strict";
// Сторож сборок (build-watch.js): подставной GitHub. Потерянный отчёт, машина
// без связи, упавшая проверка, отмена, более новая сборка, GitHub молчит.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createBuildWatch, buildSince } = require("./build-watch");
const T = (x) => admin.firestore.Timestamp.fromMillis(x);
const MIN = 60000;

let failed = 0;
const test = async (name, fn) => { try { await fn(); console.log(`  ok   ${name}`); } catch (e) { failed += 1; console.error(`  FAIL ${name}\n${e.stack}`); } };

/** Стенд: runs — запуски GitHub, files — что доехало до сервера. */
function stand() {
  const db = createLocalDb({ admin });
  const s = { t: Date.parse("2026-12-27T01:00:00Z"), runs: {}, files: new Set(), calls: [], finished: [], down: false, db };
  const github = async (method, p) => {
    s.calls.push(`${method} ${p}`);
    if (s.down) return { status: 502, json: null };
    let m = /^\/actions\/runs\/(\d+)(\/jobs|\/rerun-failed-jobs)?/.exec(p);
    if (m) {
      const run = s.runs[m[1]];
      if (!run) return { status: 404, json: null };
      if (m[2] === "/jobs") return { status: 200, json: { jobs: run.jobs } };
      if (m[2]) { run.reruns = (run.reruns || 0) + 1; run.status = "in_progress"; return { status: 201, json: {} }; }
      return { status: 200, json: { id: Number(m[1]), run_number: run.n, status: run.status, conclusion: run.conclusion, html_url: `https://github.com/x/actions/runs/${m[1]}` } };
    }
    m = /\/runs\?/.exec(p);
    return m ? { status: 200, json: { workflow_runs: Object.entries(s.runs).map(([id, r]) => ({ id: Number(id), created_at: new Date(r.at).toISOString() })) } } : { status: 404 };
  };
  s.watch = createBuildWatch({
    db: () => db, admin, github, workflow: "w.yml", now: () => s.t, log: { log() {}, error(x) { throw new Error(x); } },
    finish: async (doc, x) => { s.finished.push({ id: doc.id, ...x }); await doc.ref.update({ status: x.status, errorMessage: x.errorMessage || null }); },
    fileReady: async (job, id) => s.files.has(id),
  });
  s.job = (id, x) => db.collection("buildJobs").doc(id).set({ tenantId: "A", type: "pos", platform: "android", status: "queued", createdAt: T(s.t), rolloutSha: "sha", ...x });
  s.get = async (id) => (await db.collection("buildJobs").doc(id).get()).data();
  s.run = (id, x) => { s.runs[id] = { at: s.t + 1500, n: 7, status: "completed", conclusion: "failure", jobs: [], ...x }; };
  return s;
}
const leg = (name, conclusion, step) => ({ name, conclusion, steps: [{ name: "Checkout", conclusion: "success" }, ...(step ? [{ name: step, conclusion: "failure" }] : [])] });
const NET = "Deploy APK to own server (pii.zalpos.ru)";

(async () => {
  await test("машина без связи: ни файла, ни отчёта — повтор только упавшего, до трёх раз", async () => {
    const s = stand();
    await s.job("g1", { type: "guest" }); // номера запуска нет — как у висящей сборки с прошлого выпуска
    s.run(11, { jobs: [leg("Касса (Android)", "success"), leg("Приложение гостя (Android)", "failure", NET)] });
    s.run(10, { at: s.t - 20 * MIN });
    assert.deepEqual(await s.watch.tick(), {}, "первые минуты GitHub не спрашиваем");
    for (let i = 1; i <= 3; i++) {
      s.t += 10 * MIN;
      s.runs[11].status = "completed";
      assert.deepEqual(await s.watch.tick(), { retried: 1 });
      const j = await s.get("g1");
      assert.ok(j.status === "queued" && j.attempts === i && j.runId === 11 && buildSince(j) === s.t, JSON.stringify(j));
      s.t += 5 * MIN;
      assert.deepEqual(await s.watch.tick(), { alive: 1 }, "повтор идёт — не трогаем");
    }
    s.t += 10 * MIN; s.runs[11].status = "completed";
    assert.deepEqual(await s.watch.tick(), { failed: 1 });
    assert.equal(s.runs[11].reruns, 3);
    assert.match(s.finished[0].errorMessage, /Deploy APK.*повторов: 3/);
  });

  await test("машина оставила файл на GitHub — ждём, пока сервер заберёт; не забрал — неудача", async () => {
    const s = stand();
    await s.job("h1", { platform: "windows", runId: 12 });
    s.run(12, { conclusion: "success", jobs: [{ ...leg("Касса (Windows)", "success"), completed_at: new Date(s.t + 8 * MIN).toISOString() }] });
    s.t += 10 * MIN;
    assert.deepEqual(await s.watch.tick(), { waiting: 1 });
    s.t += 40 * MIN;
    assert.deepEqual(await s.watch.tick(), { failed: 1 });
    await s.job("h2", { platform: "windows", runId: 12 });
    s.files.add("h2"); s.t += 5 * MIN;
    assert.deepEqual(await s.watch.tick(), { accepted: 1 });
  });
  await test("повтор удался — сборка принята", async () => {
    const s = stand();
    await s.job("g1", { type: "guest", runId: 11 });
    s.run(11, { jobs: [leg("Приложение гостя (Android)", "failure", NET)] });
    s.t += 10 * MIN; await s.watch.tick();
    Object.assign(s.runs[11], { status: "completed", conclusion: "success", jobs: [leg("Приложение гостя (Android)", "success")] });
    s.files.add("g1"); s.t += 10 * MIN;
    assert.deepEqual(await s.watch.tick(), { accepted: 1 });
    assert.ok(s.finished[0].status === "success" && s.finished[0].buildNumber === 7);
  });

  await test("собралась и доехала, пропал только отчёт — принимаем и Windows", async () => {
    const s = stand();
    await s.job("w1", { platform: "windows", runId: 11 });
    s.run(11, { conclusion: "success", n: 1056, jobs: [leg("Касса (Windows)", "success")] });
    s.files.add("w1"); s.t += 6 * MIN;
    assert.deepEqual(await s.watch.tick(), { accepted: 1 });
    assert.deepEqual([s.finished[0].buildNumber, s.finished[0].downloadPath], [1056, "tenant-builds/A/w1.apk"]);
  });

  await test("упала проверка кода — один повтор, дальше стоп: битую версию не раскатываем", async () => {
    const s = stand();
    await s.job("w1", { platform: "windows", runId: 11 });
    s.run(11, { jobs: [leg("Касса (Windows)", "failure", "Unit tests")] });
    s.t += 6 * MIN; assert.deepEqual(await s.watch.tick(), { retried: 1 });
    s.t += 6 * MIN; s.runs[11].status = "completed"; assert.deepEqual(await s.watch.tick(), { failed: 1 });
  });

  await test("две упавшие части одного запуска — один повтор на обе", async () => {
    const s = stand();
    await s.job("p", { runId: 11 }); await s.job("w", { platform: "windows", runId: 11 });
    s.run(11, { jobs: [leg("Касса (Android)", "failure", NET), leg("Касса (Windows)", "failure", NET)] });
    s.t += 6 * MIN; assert.deepEqual(await s.watch.tick(), { retried: 2 });
    assert.equal(s.runs[11].reruns, 1);
  });

  await test("отменили в GitHub — не повторяем; есть новее — старая уходит и свежую не портит", async () => {
    const s = stand();
    await s.job("c", { runId: 11 });
    s.run(11, { conclusion: "cancelled", jobs: [leg("Касса (Android)", "cancelled")] });
    s.t += 6 * MIN; assert.deepEqual(await s.watch.tick(), { failed: 1 });
    await s.job("old", { runId: 12 }); s.run(12, { jobs: [leg("Касса (Android)", "failure", NET)] });
    s.t += MIN; await s.job("new", { status: "success" });
    s.t += 6 * MIN; assert.deepEqual(await s.watch.tick(), { replaced: 1 });
    const j = await s.get("old");
    assert.ok(j.status === "failed" && j.rolloutSha === null && !s.runs[12].reruns);
    assert.equal(s.finished.length, 1, "заведению «упала» не ставим");
  });

  await test("GitHub не отвечает — ничего не трогаем; ответил — продолжаем", async () => {
    const s = stand();
    await s.job("p", { runId: 11 }); s.run(11, { jobs: [leg("Касса (Android)", "failure", NET)] });
    s.t += 6 * MIN; s.down = true; assert.deepEqual(await s.watch.tick(), {});
    assert.equal((await s.get("p")).status, "queued");
    s.down = false; assert.deepEqual(await s.watch.tick(), { retried: 1 });
  });

  await test("чужой запуск не берём: у каждого заведения свой", async () => {
    const s = stand();
    await s.job("a", {}); s.run(11, { jobs: [leg("Касса (Android)", "failure", NET)] });
    s.t += 3000; await s.job("b", { tenantId: "B" }); s.run(12, { jobs: [leg("Касса (Android)", "failure", NET)] });
    s.t += 6 * MIN; await s.watch.tick();
    assert.deepEqual([(await s.get("a")).runId, (await s.get("b")).runId], [11, 12]);
  });

  await test("отчёт «упала» — сборка остаётся в очереди до повтора, без номера запуска — сразу упала", async () => {
    const s = stand();
    await s.job("p", {});
    const doc = await s.db.collection("buildJobs").doc("p").get();
    assert.equal(await s.watch.keepForRetry(doc, { errorMessage: "x", runUrl: "https://github.com/a/b/actions/runs/77" }), true);
    assert.equal((await s.get("p")).runId, 77);
    await s.job("q", {});
    assert.equal(await s.watch.keepForRetry(await s.db.collection("buildJobs").doc("q").get(), { errorMessage: "x" }), false);
    await s.job("z", { attempts: 3, runId: 5 });
    assert.equal(await s.watch.keepForRetry(await s.db.collection("buildJobs").doc("z").get(), {}), false, "повторы кончились");
  });

  await test("GitHub не достучался с новой версией — сервер узнаёт сам; свежее и известное не трогает", async () => {
    let t = Date.parse("2026-12-27T02:30:00Z"), runs = [], commits = [];
    const w = createBuildWatch({ db: () => null, admin, now: () => t, github: async (m, p) => (p.includes("/commits?") ? { status: 200, json: commits } : { status: 200, json: { workflow_runs: runs } }) });
    const prev = { sha: "old", at: Date.parse("2026-12-27T01:54:00Z") };
    const run = (x) => ({ head_sha: "new", status: "completed", conclusion: "failure", created_at: "2026-12-27T02:15:55Z", event: "push", head_commit: { message: "Правка" }, ...x });
    const ask = () => w.missedRelease(prev, "r.yml");
    runs = [run()];
    assert.deepEqual(await ask(), { sha: "new", urgent: false });
    commits = [{ sha: "new", commit: { message: "Правка", committer: { date: "2026-12-27T02:15:00Z" } } }, { sha: "mid", commit: { message: "Камеры [rollout now]", committer: { date: "2026-12-27T02:14:00Z" } } },
      { sha: "old", commit: { message: "x", committer: { date: "2026-12-27T01:50:00Z" } } }, { sha: "older", commit: { message: "[rollout now]", committer: { date: "2026-12-27T01:40:00Z" } } }];
    assert.deepEqual(await ask(), { sha: "new", urgent: true }, "срочный коммит был в той же отправке");
    commits.splice(1, 1);
    assert.equal((await ask()).urgent, false, "срочность прошлых версий не считается");
    for (const x of [{ head_sha: "old" }, { created_at: "2026-12-27T01:00:00Z" }, { conclusion: "skipped" }, { conclusion: "cancelled" }]) {
      runs = [run(x)];
      assert.equal(await ask(), null, JSON.stringify(x));
    }
    // Не достучался, но завершился без крестика; срочная раскатка той же версии.
    runs = [run({ conclusion: "success" })];
    assert.deepEqual(await ask(), { sha: "new", urgent: false });
    runs = [run({ head_sha: "old", event: "workflow_dispatch", conclusion: "success" })];
    assert.deepEqual(await ask(), { sha: "old", urgent: true });
    runs = [run({ status: "in_progress", conclusion: null })];
    t = Date.parse("2026-12-27T02:18:00Z");
    assert.equal(await ask(), null, "ещё пробует");
    t = Date.parse("2026-12-27T02:23:00Z");
    assert.equal((await ask()).sha, "new");
  });

  console.log(failed ? `\nсборки: упало ${failed}` : "\nсборки: сторож — ок");
  process.exit(failed ? 1 : 0);
})();
