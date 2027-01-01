"use strict";
/**
 * Запасной путь между GitHub и сервером. Обычно GitHub сам заходит на сервер:
 * обновляет код, кладёт собранные приложения. Но часть его машин соединиться с
 * сервером не может (сеть по дороге), а сервер до GitHub достаёт всегда —
 * поэтому раз в две минуты (таймер zalpos-pull) сервер смотрит сам:
 *   1) не лежит ли на GitHub файл, который не смогли передать (артефакт
 *      handoff-…, зашифрован, см. .github/scripts/deliver.sh), — забирает;
 *   2) не вышла ли проверенная версия, которую до сервера не донесли, — ставит
 *      (auto-deploy.sh; только после зелёных автотестов).
 *
 * Работает отдельно от шлюза: сломанный выпуск не отрежет путь исправлению.
 * Состояние — /var/lib/zalpos/pull.json (читает сторож, watch-checks.js).
 */
const crypto = require("crypto");
const fs = require("fs");
const path = require("path");
const zlib = require("zlib");
const { spawnSync } = require("child_process");
const { Readable } = require("stream");
const { pipeline } = require("stream/promises");

const MIN = 60000;
const DEPLOY_GRACE_MS = 4 * MIN; // столько даём самому GitHub после тестов
const DEPLOY_TRIES = 3;
const DEPLOY_PAUSE_MS = 15 * MIN;
const FILE_TRIES = 15;
const TARGET = /^(public kassa|[A-Za-z0-9]{1,64} [A-Za-z0-9]{1,64})$/;

/** Единственный файл из zip-архива артефакта. */
async function unzipOne(zip, out) {
  const fd = fs.openSync(zip, "r");
  let at, end, method;
  try {
    const size = fs.fstatSync(fd).size;
    const read = (pos, len) => { const b = Buffer.alloc(len); if (fs.readSync(fd, b, 0, len, pos) !== len) throw new Error("архив обрезан"); return b; };
    const tail = read(Math.max(0, size - 66000), Math.min(size, 66000));
    const e = tail.lastIndexOf(Buffer.from("504b0506", "hex"));
    if (e < 0) throw new Error("архив не дочитан");
    const cd = read(tail.readUInt32LE(e + 16), 46);
    if (cd.readUInt32LE(0) !== 0x02014b50) throw new Error("не архив");
    method = cd.readUInt16LE(10);
    const packed = cd.readUInt32LE(20), local = cd.readUInt32LE(42);
    if (packed === 0xffffffff || ![0, 8].includes(method)) throw new Error("неизвестный вид архива");
    const h = read(local, 30);
    at = local + 30 + h.readUInt16LE(26) + h.readUInt16LE(28);
    end = at + packed - 1;
  } finally { fs.closeSync(fd); }
  await pipeline([fs.createReadStream(zip, { start: at, end }), ...(method === 8 ? [zlib.createInflateRaw()] : []), fs.createWriteStream(out, { mode: 0o600 })]);
}

/** Расшифровать файл из deliver.sh. → куда его положить; подделка — ошибка. */
async function unseal(from, to, secret) {
  const size = fs.statSync(from).size;
  const fd = fs.openSync(from, "r");
  let head, iv, tag, start;
  try {
    const read = (pos, len) => { const b = Buffer.alloc(len); if (pos < 0 || fs.readSync(fd, b, 0, len, pos) !== len) throw new Error("файл обрезан"); return b; };
    const first = read(0, 8);
    const len = first.readUInt32BE(4);
    if (first.toString("latin1", 0, 4) !== "ZHO1" || len > 1000) throw new Error("чужой файл");
    head = read(8, len); iv = read(8 + len, 12); start = 20 + len; tag = read(size - 16, 16);
  } finally { fs.closeSync(fd); }
  const d = crypto.createDecipheriv("aes-256-gcm", crypto.createHash("sha256").update(`zalpos-handoff|${secret}`).digest(), iv);
  d.setAAD(head); d.setAuthTag(tag);
  await pipeline(fs.createReadStream(from, { start, end: size - 17 }), d, fs.createWriteStream(to, { mode: 0o600 }));
  const { target, size: plain } = JSON.parse(head.toString("utf8"));
  if (!TARGET.test(target) || fs.statSync(to).size !== plain) throw new Error("непонятно, что это за файл");
  return target;
}

function createPuller({ repo, token, secret, stateFile, tmp, buildsDir, publicDir, receiver, publicReceiver, gitDir, deployed, lock, deploy,
  fetchFn = fetch, now = () => Date.now(), log = console.log, api = "https://api.github.com", env = process.env }) {
  let state = {};
  try { state = JSON.parse(fs.readFileSync(stateFile, "utf8")); } catch { /* первый раз */ }
  state.files = state.files || {};
  const save = () => {
    fs.mkdirSync(path.dirname(stateFile), { recursive: true });
    fs.writeFileSync(`${stateFile}.new`, JSON.stringify(state), { mode: 0o644 });
    fs.renameSync(`${stateFile}.new`, stateFile);
  };
  const headers = { Accept: "application/vnd.github+json", "User-Agent": "server", ...(token ? { Authorization: `Bearer ${token}` } : {}) };
  async function github(p, method = "GET") {
    const r = await fetchFn(`${api}/repos/${repo}${p}`, { method, headers, signal: AbortSignal.timeout(30000) });
    if (!r.ok) throw new Error(`GitHub ответил ${r.status}`);
    return r.status === 204 ? null : r.json();
  }

  async function takeFile(a) {
    const zip = path.join(tmp, "a.zip"), box = path.join(tmp, "a.box"), file = path.join(tmp, "a.file");
    fs.rmSync(tmp, { recursive: true, force: true });
    fs.mkdirSync(tmp, { recursive: true, mode: 0o700 });
    try {
      const fsInfo = fs.statfsSync(tmp);
      if (fsInfo.bavail * fsInfo.bsize < a.size_in_bytes * 5) throw new Error("мало места на диске");
      // Ссылка ведёт в хранилище: наш токен туда fetch не передаёт.
      const r = await fetchFn(`${api}/repos/${repo}/actions/artifacts/${a.id}/zip`, { headers, signal: AbortSignal.timeout(20 * MIN) });
      if (!r.ok || !r.body) throw new Error(`хранилище GitHub ответило ${r.status}`);
      await pipeline(Readable.fromWeb(r.body), fs.createWriteStream(zip, { mode: 0o600 }));
      await unzipOne(zip, box);
      fs.rmSync(zip);
      const target = await unseal(box, file, secret);
      fs.rmSync(box);
      const [dir, name] = target.split(" ");
      const open = target === "public kassa";
      const dest = open ? path.join(publicDir, "hookah-pos-public.apk") : path.join(buildsDir, dir, `${name}.apk`);
      // Пока файл ждал, обычным путём могли доставить более новый.
      const st = fs.statSync(dest, { throwIfNoEntry: false });
      if (st && st.mtimeMs > Date.parse(a.created_at)) return `${target}: на сервере уже новее`;
      const size = String(fs.statSync(file).size);
      const fd = fs.openSync(file, "r");
      const p = spawnSync("bash", [open ? publicReceiver : receiver], { stdio: [fd, "pipe", "pipe"], encoding: "utf8", env: { ...env, SSH_ORIGINAL_COMMAND: open ? size : `${target} ${size}` } });
      fs.closeSync(fd);
      if (p.status !== 0) throw new Error(`не записан: ${String(p.stderr || p.error || "").trim().slice(0, 200)}`);
      return `${target}: забрали с GitHub, ${Math.round(size / 1e6)} МБ`;
    } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
  }

  async function files() {
    const list = ((await github("/actions/artifacts?per_page=100")).artifacts || [])
      // Запуски из чужих копий репозитория тоже видны в этом списке.
      .filter((a) => /^handoff-/.test(a.name) && !a.expired && a.workflow_run && a.workflow_run.head_branch === "production"
        && a.workflow_run.head_repository_id === a.workflow_run.repository_id)
      .sort((a, b) => Date.parse(a.created_at) - Date.parse(b.created_at));
    const ids = new Set(list.map((a) => String(a.id)));
    for (const id of Object.keys(state.files)) if (!ids.has(id)) delete state.files[id];
    for (const a of list) {
      const s = state.files[a.id] = state.files[a.id] || { name: a.name, tries: 0, since: now() };
      if (s.done || s.tries >= FILE_TRIES) continue;
      s.tries += 1;
      try {
        log(await takeFile(a));
        s.done = true; delete s.error;
        // Не удалился — исчезнет сам через сутки, второй раз не возьмём.
        await github(`/actions/artifacts/${a.id}`, "DELETE").catch(() => {});
      } catch (e) {
        s.error = String(e.message || e).slice(0, 200);
        log(`${a.name}: ${s.error} (попытка ${s.tries})`);
      }
      save();
    }
  }

  const git = (...a) => spawnSync("git", ["-C", gitDir, ...a], { encoding: "utf8" });
  const current = () => { try { return fs.readFileSync(deployed, "utf8").trim(); } catch { return git("rev-parse", "HEAD").stdout.trim(); } };
  const busy = () => spawnSync("flock", ["-n", lock, "true"]).status !== 0;

  async function code() {
    const have = current();
    const runs = (await github("/actions/workflows/server-deploy.yml/runs?branch=production&per_page=10")).workflow_runs || [];
    for (const run of runs.slice(0, 4)) {
      const sha = String(run.head_sha || "");
      if (!/^[0-9a-f]{40}$/.test(sha) || (run.head_repository && run.head_repository.full_name !== run.repository.full_name)) continue;
      // Эта версия уже внутри той, что стоит, — значит, и все прежние тоже.
      if (sha === have || git("merge-base", "--is-ancestor", sha, have).status === 0) { delete state.code; return; }
      const jobs = (await github(`/actions/runs/${run.id}/jobs?per_page=30`)).jobs || [];
      const tests = jobs.find((j) => j.name === "Автотесты");
      if (!tests || tests.conclusion !== "success") continue;
      if (now() - Date.parse(tests.completed_at) < DEPLOY_GRACE_MS) return;
      const s = state.code && state.code.sha === sha ? state.code : { sha, tries: 0, at: 0, since: now() };
      state.code = s;
      if (s.tries >= DEPLOY_TRIES || (s.tries && now() - s.at < DEPLOY_PAUSE_MS) || busy()) return;
      s.tries += 1; s.at = now();
      save();
      log(`версия ${sha.slice(0, 8)}: GitHub не донёс, ставим сами (попытка ${s.tries})`);
      const p = spawnSync("bash", [deploy], { stdio: "inherit", env: { ...env, HOME: env.HOME || "/root", SSH_ORIGINAL_COMMAND: "production", ZAL_SHA: sha } });
      if (p.status === 0) { delete state.code; log(`версия ${sha.slice(0, 8)}: стоит`); } else s.error = `обновление остановилось, код ${p.status}`;
      return;
    }
  }

  async function tick() {
    try {
      // Файлы важнее ждать не должны: сначала они, потом обновление сервера.
      if (secret) await files();
      await code();
      delete state.github;
      state.okAt = now();
    } catch (e) {
      state.github = state.github || { since: now() };
      state.github.error = String((e.cause && e.cause.code) || e.message || e).slice(0, 200);
      log(`GitHub: ${state.github.error}`);
    }
    save();
  }
  return { tick, state: () => state };
}

/** Что не так с запасным путём, одной фразой; всё в порядке — null. */
function pullProblem(s, nowMs) {
  if (!s) return null;
  const old = (since, min) => since && nowMs - since > min * MIN;
  const f = Object.values(s.files || {}).find((x) => !x.done && x.error && old(x.since, 20));
  if (f) return `Не могу забрать с GitHub готовый файл: ${f.error}.`;
  if (s.code && old(s.code.since, 40)) return `Не могу поставить новую версию ${s.code.sha.slice(0, 8)}: ${s.code.error || "идёт слишком долго"}.`;
  if (s.github && old(s.github.since, 120)) return `Сервер больше двух часов не может соединиться с GitHub (${s.github.error}).`;
  return null;
}

module.exports = { createPuller, unzipOne, unseal, pullProblem };

if (require.main === module) {
  // Из настроек берём только нужное — как auto-deploy.sh.
  const conf = (() => { try { return fs.readFileSync("/etc/saas-gateway.env", "utf8"); } catch { return ""; } })();
  const pick = (k) => ((new RegExp(`^${k}=(.*)$`, "m").exec(conf) || [])[1] || "").replace(/["' \r]/g, "");
  createPuller({
    repo: "Ghosts1996/pos", token: pick("GITHUB_PAT"), secret: pick("BUILD_CALLBACK_SECRET"),
    stateFile: "/var/lib/zalpos/pull.json", tmp: "/var/tmp/zalpos-pull", buildsDir: "/opt/saas-gateway/tenant-builds", publicDir: "/var/www/downloads",
    receiver: "/usr/local/bin/deploy-tenant-apk.sh", publicReceiver: "/usr/local/bin/deploy-public-apk.sh",
    gitDir: path.join(__dirname, ".."), deployed: "/var/lib/zalpos/deployed", lock: "/var/lock/zalpos-auto-deploy.lock", deploy: "/usr/local/bin/zalpos-auto-deploy.sh",
    log: (m) => console.log(`${new Date().toISOString().slice(0, 16)} ${m}`),
  }).tick();
}
