"use strict";
/**
 * GitHub не может соединиться с сервером: настоящие deliver.sh, handoff.js,
 * receive-build.sh, auto-deploy.sh и pull-github.js, подставные ssh и GitHub
 * (HTTP), настоящие git-хранилища. Ключи — случайные, свои на каждый запуск.
 */
const assert = require("assert/strict");
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const zlib = require("zlib");
const { spawnSync, spawn } = require("child_process");
const { createPuller, pullProblem } = require("./pull-github");

const ROOT = path.join(__dirname, "..");
const MIN = 60000;
const random = () => crypto.randomBytes(16).toString("hex");
const shared = random(), sshStub = random();
const tests = [];
const test = (name, fn) => tests.push([name, fn]);
const dirs = [];
const tmpDir = () => { const d = fs.mkdtempSync(path.join(os.tmpdir(), "pullgh-")); dirs.push(d); return d; };
const sh = (cmd, args, opt) => spawnSync(cmd, args, { encoding: "utf8", ...opt });

/** deliver.sh с подставным ssh: answers — коды ответов по очереди. */
function deliver(target, file, { answers = [], env = {} } = {}) {
  const d = tmpDir();
  fs.writeFileSync(path.join(d, "answers"), answers.join("\n") + "\n");
  fs.writeFileSync(path.join(d, "out"), "");
  const exe = (n, b) => fs.writeFileSync(path.join(d, n), `#!/bin/bash\n${b}\n`, { mode: 0o755 });
  exe("ssh", `echo "\${@: -1}" >> ${d}/ssh.log; cat >/dev/null; a=$(head -n1 ${d}/answers); sed -i 1d ${d}/answers; exit "$a"`);
  exe("sleep", "true");
  const r = sh("bash", [path.join(ROOT, ".github/scripts/deliver.sh"), target, file], {
    env: { PATH: `${d}:${process.env.PATH}`, HOME: d, RUNNER_TEMP: d, GITHUB_OUTPUT: path.join(d, "out"), GITHUB_RUN_ATTEMPT: "2", SSH_KEY: sshStub, HANDOFF_KEY: shared, ...env },
  });
  const log = path.join(d, "ssh.log");
  return {
    code: r.status, text: r.stdout + r.stderr,
    out: Object.fromEntries(fs.readFileSync(path.join(d, "out"), "utf8").trim().split("\n").filter(Boolean).map((l) => l.split("="))),
    ssh: fs.existsSync(log) ? fs.readFileSync(log, "utf8").trim().split("\n") : [],
  };
}

/** zip с одним файлом — как его отдаёт GitHub (размеры в конце, после данных). */
function zipOf(buf, deflate) {
  const data = deflate ? zlib.deflateRawSync(buf) : buf, name = Buffer.from("handoff.bin");
  const l = Buffer.alloc(30); l.writeUInt32LE(0x04034b50, 0); l.writeUInt16LE(8, 6); l.writeUInt16LE(deflate ? 8 : 0, 8); l.writeUInt16LE(name.length, 26);
  const desc = Buffer.alloc(16); desc.writeUInt32LE(0x08074b50, 0); desc.writeUInt32LE(data.length, 8); desc.writeUInt32LE(buf.length, 12);
  const c = Buffer.alloc(46); c.writeUInt32LE(0x02014b50, 0); c.writeUInt16LE(deflate ? 8 : 0, 10); c.writeUInt32LE(data.length, 20); c.writeUInt32LE(buf.length, 24); c.writeUInt16LE(name.length, 28);
  const e = Buffer.alloc(22); e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(1, 8); e.writeUInt16LE(1, 10); e.writeUInt32LE(46 + name.length, 12); e.writeUInt32LE(30 + name.length + data.length + 16, 16);
  return Buffer.concat([l, name, data, desc, c, name, e]);
}

async function stand() {
  const d = tmpDir();
  const s = { d, t: Date.now(), artifacts: [], zips: {}, runs: [], jobs: {}, deleted: [], log: [], storageAuth: [], down: false };
  const server = http.createServer((req, res) => {
    const u = req.url.replace("/repos/o/r", "");
    const json = (x) => { res.setHeader("content-type", "application/json"); res.end(JSON.stringify(x)); };
    if (s.down) { res.statusCode = 502; return res.end(); }
    let m;
    if ((m = /^\/store\/(\d+)/.exec(u))) {
      s.storageAuth.push(req.headers.authorization || "");
      const z = s.zips[m[1]];
      if (!z) { res.statusCode = 403; return res.end(); }
      return res.end(z);
    }
    if ((m = /^\/actions\/artifacts\/(\d+)\/zip/.exec(u))) { res.statusCode = 302; res.setHeader("location", `http://localhost:${server.address().port}/store/${m[1]}`); return res.end(); }
    if ((m = /^\/actions\/artifacts\/(\d+)$/.exec(u)) && req.method === "DELETE") { s.deleted.push(m[1]); res.statusCode = 204; return res.end(); }
    if (u.startsWith("/actions/artifacts?")) return json({ artifacts: s.artifacts });
    if (u.startsWith("/actions/workflows/server-deploy.yml/runs")) return json({ workflow_runs: s.runs });
    if ((m = /^\/actions\/runs\/(\d+)\/jobs/.exec(u))) return json({ jobs: s.jobs[m[1]] || [] });
    res.statusCode = 404; res.end();
  });
  await new Promise((r) => server.listen(0, r));
  s.close = () => server.close();
  const pub = path.join(d, "deploy-public-apk.sh"), ten = path.join(d, "deploy-tenant-apk.sh");
  for (const f of [pub, ten]) fs.copyFileSync(path.join(__dirname, "receive-build.sh"), f);
  s.builds = path.join(d, "builds"); s.public = path.join(d, "www");
  s.cfg = {
    repo: "o/r", token: random(), secret: shared, stateFile: path.join(d, "state", "pull.json"), tmp: path.join(d, "tmp"), buildsDir: s.builds, publicDir: s.public,
    receiver: ten, publicReceiver: pub, gitDir: d, deployed: path.join(d, "deployed"), lock: path.join(d, "lock"), deploy: path.join(d, "deploy.sh"),
    api: `http://127.0.0.1:${server.address().port}`, now: () => s.t, log: (x) => s.log.push(x), env: { ...process.env, BUILDS_DIR: s.builds, PUBLIC_DIR: s.public },
  };
  fs.writeFileSync(s.cfg.deployed, "a".repeat(40));
  s.tick = async (x) => { const p = createPuller({ ...s.cfg, ...x }); await p.tick(); return p.state(); };
  s.add = (id, name, box, x = {}) => {
    s.artifacts.push({ id, name, expired: false, size_in_bytes: box.length, created_at: new Date(s.t).toISOString(), workflow_run: { id: 1, head_branch: "production", repository_id: 5, head_repository_id: 5 }, ...x });
    s.zips[id] = zipOf(box, id % 2 === 0);
  };
  return s;
}
const sample = (n = 300000) => { const f = path.join(tmpDir(), "app.apk"); fs.writeFileSync(f, crypto.randomBytes(n)); return f; };
const sealed = (target, file) => {
  const r = deliver(target, file, { env: { HANDOFF_ONLY: "true" } });
  assert.equal(r.code, 0, r.text);
  return fs.readFileSync(r.out.file);
};

test("связь есть — файл уходит сразу, с размером; моргнула или оборвалась — повтор", () => {
  const f = sample(1000);
  let r = deliver("T1 J1", f, { answers: [0] });
  assert.deepEqual([r.code, r.ssh, r.out], [0, ["T1 J1 1000"], {}]);
  for (const bad of [255, 124, 75]) {
    r = deliver("T1 J1", f, { answers: [bad, 0] });
    assert.deepEqual([r.code, r.ssh.length, r.out], [0, 2, {}], String(bad));
  }
  r = deliver("T1 J1", f, { answers: [1, 0] });
  assert.deepEqual([r.code, r.ssh], [0, ["T1 J1 1000", "T1 J1"]], "прежний приёмник размера не знает");
  assert.deepEqual(deliver("public kassa", f, { answers: [0] }).ssh, ["1000"]);
  r = deliver("T1 J1", f, { answers: [2] });
  assert.deepEqual([r.code, r.out], [2, {}], "сервер отказал — это ошибка, её не прячем");
  assert.notEqual(deliver("../etc x", f).code, 0);
  assert.notEqual(deliver("T1 J1", f, { env: { SSH_KEY: "" } }).code, 0);
});

test("соединиться нельзя — шаг зелёный, файл зашифрован, ключей в журнале нет", () => {
  const f = path.join(tmpDir(), "x.apk");
  fs.writeFileSync(f, "КОД-ПРИГЛАШЕНИЯ ".repeat(100));
  const r = deliver("T1 J1", f, { answers: [255, 255] });
  assert.deepEqual([r.code, r.out.handoff, r.ssh.length], [0, "handoff-T1-J1-2", 2], r.text);
  assert.ok(!fs.readFileSync(r.out.file).includes("КОД-ПРИГЛАШЕНИЯ"));
  assert.ok(!r.text.includes(shared) && !r.text.includes(sshStub));
  assert.notEqual(deliver("T1 J1", f, { answers: [255, 255], env: { HANDOFF_KEY: "" } }).code, 0, "нечем зашифровать — открытым не оставляем");
});

test("сервер забирает файл сам: байт в байт, один раз, убирает за собой", async () => {
  const s = await stand();
  const a = sample(), b = sample(2e6), c = sample(5000);
  s.add(11, "handoff-T1-J1-1", sealed("T1 J1", a));
  s.add(12, "handoff-publicdemo-kassaweb-1", sealed("publicdemo kassaweb", b));
  s.add(13, "handoff-public-kassa-1", sealed("public kassa", c));
  s.add(14, "zalpos-guest-J9", Buffer.from("обычный артефакт"));
  await s.tick();
  assert.deepEqual(s.log.filter((x) => /попытка/.test(x)), []);
  assert.ok(fs.readFileSync(path.join(s.builds, "T1", "J1.apk")).equals(fs.readFileSync(a)));
  assert.ok(fs.readFileSync(path.join(s.builds, "publicdemo", "kassaweb.apk")).equals(fs.readFileSync(b)));
  assert.ok(fs.readFileSync(path.join(s.public, "hookah-pos-public.apk")).equals(fs.readFileSync(c)));
  assert.deepEqual(s.deleted, ["11", "12", "13"]);
  assert.deepEqual(s.storageAuth, ["", "", ""], "доступ к GitHub в чужое хранилище не уходит");
  assert.ok(!fs.existsSync(s.cfg.tmp), "временных файлов нет");
  await s.tick(); // удалить не дали — второй раз всё равно не берём
  assert.equal(s.storageAuth.length, 3);
  s.close();
});

test("чужое не принимаем: другой репозиторий, ветка, ключ, подмена, обрезанный файл", async () => {
  const s = await stand();
  const box = sealed("T1 J1", sample(4000));
  s.add(21, "handoff-T1-J1-1", box, { workflow_run: { head_branch: "production", repository_id: 5, head_repository_id: 6 } });
  s.add(22, "handoff-T1-J1-1", box, { workflow_run: { head_branch: "evil", repository_id: 5, head_repository_id: 5 } });
  await s.tick();
  assert.equal(s.storageAuth.length, 0);
  const bent = Buffer.from(box); bent[300] ^= 1;
  const moved = Buffer.from(box); moved[moved.indexOf("T1 J1") + 1] = 0x32; // «T2 J1»
  s.add(23, "handoff-a", bent); s.add(24, "handoff-b", moved); s.add(25, "handoff-c", box.subarray(0, 2000)); s.add(26, "handoff-d", Buffer.from("мусор"));
  let st = await s.tick();
  assert.equal(Object.values(st.files).filter((x) => x.error).length, 4);
  s.add(27, "handoff-e", box);
  st = await s.tick({ secret: random() });
  assert.equal(Object.values(st.files).filter((x) => x.done).length, 0);
  assert.ok(!fs.existsSync(s.builds), "ничего не записано");
  s.close();
});

test("пока файл ждал, доставили новее — не затираем; хранилище молчит — пробуем снова и зовём людей", async () => {
  const s = await stand();
  fs.mkdirSync(path.join(s.builds, "publicdemo"), { recursive: true });
  const dest = path.join(s.builds, "publicdemo", "courier.apk");
  fs.writeFileSync(dest, "новее");
  s.add(31, "handoff-x", sealed("publicdemo courier", sample(100)), { created_at: new Date(s.t - 5 * MIN).toISOString() });
  s.add(33, "handoff-y", sealed("T1 J1", sample(100)));
  const kept = s.zips[33];
  delete s.zips[33];
  let st = await s.tick();
  assert.equal(fs.readFileSync(dest, "utf8"), "новее");
  assert.match(st.files[33].error, /403/);
  assert.equal(pullProblem(st, s.t + 5 * MIN), null, "сразу не тревожим");
  assert.match(pullProblem(st, s.t + 25 * MIN), /готовый файл.*403/);
  s.zips[33] = kept;
  st = await s.tick();
  assert.ok(fs.existsSync(path.join(s.builds, "T1", "J1.apk")));
  assert.equal(pullProblem(st, s.t + 60 * MIN), null);
  s.down = true;
  await s.tick(); st = await s.tick();
  assert.equal(pullProblem(st, s.t + 60 * MIN), null);
  assert.match(pullProblem(st, s.t + 130 * MIN), /двух часов/);
  s.down = false;
  assert.equal(pullProblem(await s.tick(), s.t + 130 * MIN), null);
  s.close();
});

test("приёмник: файл, оборванный на середине, не ложится на место готового", () => {
  const d = tmpDir(), rc = path.join(d, "deploy-tenant-apk.sh");
  fs.copyFileSync(path.join(__dirname, "receive-build.sh"), rc);
  const put = (cmd, input) => sh("bash", [rc], { input, env: { ...process.env, BUILDS_DIR: d, SSH_ORIGINAL_COMMAND: cmd } }).status;
  assert.equal(put("T1 J1 5", "01234"), 0);
  assert.equal(put("T1 J1 9", "0123"), 75);
  assert.equal(fs.readFileSync(path.join(d, "T1", "J1.apk"), "utf8"), "01234");
  assert.equal(put("T1 J1", "по-старому"), 0, "без размера — как раньше");
  for (const bad of ["../x J1 1", "T1 ../../x 1", "T1 J1 1;id", "", "T1"]) assert.equal(put(bad, "x"), 2, bad);
  assert.deepEqual(fs.readdirSync(path.join(d, "T1")), ["J1.apk"], "обрывков не остаётся");
});

/** Хранилище «GitHub» и копия на сервере; update-server.sh — подставной. */
function repos(s) {
  const origin = path.join(s.d, "origin"), copy = path.join(s.d, "copy");
  const g = (dir, ...a) => { const r = sh("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", ...a]); assert.equal(r.status, 0, r.stderr); return r.stdout.trim(); };
  fs.mkdirSync(path.join(origin, "saas-gateway"), { recursive: true });
  g(origin, "init", "-q", "-b", "production");
  fs.writeFileSync(path.join(origin, "saas-gateway/update-server.sh"), `cat "$(dirname "$0")/v" >> ${s.d}/updates; exit "$(cat ${s.d}/code 2>/dev/null || echo 0)"\n`);
  fs.writeFileSync(path.join(origin, "saas-gateway/auto-deploy.sh"), fs.readFileSync(path.join(__dirname, "auto-deploy.sh"), "utf8")
    .replace("REPO=/root/pos-deploy", `REPO=${copy}`).replaceAll("/var/lib/zalpos", path.join(s.d, "lib"))
    .replaceAll("/usr/local/bin/zalpos-auto-deploy.sh", s.cfg.deploy).replaceAll("/var/lock/zalpos-auto-deploy.lock", s.cfg.lock));
  const commit = (v) => { fs.writeFileSync(path.join(origin, "saas-gateway/v"), `${v}\n`); g(origin, "add", "-A"); g(origin, "commit", "-qm", v); return g(origin, "rev-parse", "HEAD"); };
  const first = commit("v1");
  assert.equal(sh("git", ["clone", "-q", origin, copy]).status, 0);
  fs.copyFileSync(path.join(copy, "saas-gateway/auto-deploy.sh"), s.cfg.deploy);
  Object.assign(s.cfg, { gitDir: copy, deployed: path.join(s.d, "lib/deployed") });
  return { first, commit, updates: () => { try { return fs.readFileSync(path.join(s.d, "updates"), "utf8").trim().split("\n"); } catch { return []; } } };
}
const run = (s, id, sha, conclusion, ago = 10) => {
  s.runs.unshift({ id, head_sha: sha });
  s.jobs[id] = [{ name: "Автотесты", conclusion, completed_at: new Date(s.t - ago * MIN).toISOString() }];
};

test("новая версия не дошла — ставим сами: только после зелёных тестов и ровно ту, что проверена", async () => {
  const s = await stand(), r = repos(s);
  run(s, 1, r.first, "success");
  await s.tick();
  assert.deepEqual(r.updates(), [], "стоит последняя — делать нечего");
  const v2 = r.commit("v2");
  run(s, 2, v2, "success", 1);
  await s.tick();
  assert.deepEqual(r.updates(), [], "GitHub ещё пробует сам");
  s.t += 5 * MIN;
  run(s, 3, r.commit("v3"), "failure"); // уже в ветке, но тесты красные
  await s.tick();
  assert.deepEqual(r.updates(), ["v2"], s.log.join("\n"));
  assert.equal(fs.readFileSync(s.cfg.deployed, "utf8").trim(), v2);
  await s.tick(); s.t += 60 * MIN; await s.tick();
  assert.deepEqual(r.updates(), ["v2"], "один раз");
  // GitHub дозвонился с опозданием: второй раз то же самое не ставим.
  const late = sh("bash", [s.cfg.deploy], { env: { ...process.env, SSH_ORIGINAL_COMMAND: "production", ZAL_SHA: v2 } });
  assert.equal(late.status, 0, late.stderr); assert.match(late.stdout, /уже стоит/);
  // Обычный путь — конец ветки, как раньше.
  const usual = sh("bash", [s.cfg.deploy], { env: { ...process.env, SSH_ORIGINAL_COMMAND: "production" } });
  assert.equal(usual.status, 0, usual.stderr);
  assert.deepEqual(r.updates(), ["v2", "v3"]);
  await s.tick();
  assert.equal(r.updates().length, 2, "на сервере новее проверенной — назад не откатываем");
  s.close();
});

test("GitHub называет версию: ставим проверенную, а не конец ветки, и назад не возвращаемся", async () => {
  const s = await stand(), r = repos(s);
  const v2 = r.commit("v2"), v3 = r.commit("v3"); // v3 слили, пока шли тесты v2
  const go = (cmd) => sh("bash", [s.cfg.deploy], { env: { ...process.env, SSH_ORIGINAL_COMMAND: cmd } });
  const one = go(`production@${v2}`);
  assert.equal(one.status, 0, one.stderr);
  assert.deepEqual([r.updates(), fs.readFileSync(s.cfg.deployed, "utf8").trim()], [["v2"], v2]);
  assert.equal(go(`production@${v3}`).status, 0);
  const late = go(`production@${v2}`); // задача старой версии опоздала
  assert.equal(late.status, 0, late.stderr);
  assert.match(late.stdout, /более новая версия/);
  assert.deepEqual(r.updates(), ["v2", "v3"]);
  for (const bad of [`production@${v2};id`, `production@${v2.slice(0, 12)}`, "@", `production@${v2}@${v3}`]) assert.equal(go(bad).status, 2, bad);
  assert.equal(go(`production@${"0".repeat(40)}`).status === 0, false, "такой версии нет");
  assert.deepEqual(r.updates(), ["v2", "v3"]);
  s.close();
});

test("обновление падает — три попытки с паузой, потом тревога; идёт другое обновление — ждём", async () => {
  const s = await stand(), r = repos(s);
  run(s, 2, r.commit("v2"), "success");
  const hold = spawn("flock", [s.cfg.lock, "sleep", "30"], { detached: true });
  await new Promise((ok) => setTimeout(ok, 300));
  await s.tick();
  assert.deepEqual(r.updates(), []);
  process.kill(-hold.pid);
  await new Promise((ok) => hold.on("exit", ok));
  fs.writeFileSync(path.join(s.d, "code"), "1");
  let st;
  for (let i = 0; i < 40; i++) { st = await s.tick(); s.t += 2 * MIN; }
  assert.equal(r.updates().length, 3);
  assert.match(pullProblem(st, s.t), /новую версию.*код 1/);
  fs.writeFileSync(path.join(s.d, "code"), "0");
  run(s, 3, r.commit("v3"), "success");
  st = await s.tick();
  assert.deepEqual([r.updates().at(-1), pullProblem(st, s.t)], ["v3", null], "следующая версия ставится");
  s.close();
});

test("в сборках каждый файл уходит через deliver.sh, и рядом есть запасной шаг", () => {
  let n = 0;
  for (const f of ["saas-on-demand-build.yml", "public-apk-release.yml", "courier-apk.yml", "kassa-web.yml"]) {
    const y = fs.readFileSync(path.join(ROOT, ".github/workflows", f), "utf8");
    assert.ok(!/^\s*(if )?ssh /m.test(y), `${f}: прямой ssh`);
    const ids = [...y.matchAll(/id: (deliver\w*)\n/g)].map((m) => m[1]);
    assert.equal(ids.length, (y.match(/deliver\.sh "/g) || []).length, f);
    for (const id of ids) assert.ok(y.includes(`path: \${{ steps.${id}.outputs.file }}`), `${f}: ${id}`);
    n += ids.length;
  }
  assert.equal(n, 7);
});

(async () => {
  let failed = 0;
  for (const [name, fn] of tests) {
    try { await fn(); console.log(`  ✓ ${name}`); } catch (e) { failed += 1; console.error(`  ✗ ${name}\n${e.stack}`); }
  }
  for (const d of dirs) fs.rmSync(d, { recursive: true, force: true });
  console.log(`pull-github: ${tests.length - failed} из ${tests.length}`);
  process.exit(failed ? 1 : 0);
})();
