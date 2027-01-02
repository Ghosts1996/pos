"use strict";
// Уборка диска (disk-clean.sh): мусор удаляется, данные — никогда.
//   node test.disk-clean.js
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

const SH = path.join(__dirname, "disk-clean.sh");
const DAY = 86400;
function stand(files) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "clean-"));
  for (const d of ["var/log", "var/tmp", "tmp", "opt/zalpos-maps", "opt/saas-gateway/tenant-builds/t1"]) fs.mkdirSync(path.join(root, d), { recursive: true });
  for (const [name, days, size] of files) {
    const dir = name.endsWith("/");
    const f = path.join(root, name);
    fs.mkdirSync(dir ? f : path.dirname(f), { recursive: true });
    if (!dir) { fs.writeFileSync(f, "x"); fs.truncateSync(f, size || 10); }
    const at = Date.now() / 1000 - days * DAY;
    fs.utimesSync(f, at, at);
  }
  return root;
}
const run = (root, freeMb, ...args) => execFileSync("bash", [SH, ...args], { env: { ...process.env, CLEAN_ROOT: root, CLEAN_FREE_MB: String(freeMb) } }).toString();
const has = (root, f) => fs.existsSync(path.join(root, f));
const MB = 1048576;

const KEEP = [
  ["opt/saas-gateway/state/data.sqlite", 400, 5 * MB], ["opt/saas-gateway/backups/2026-01-01.gz", 400, 5 * MB], ["opt/saas-gateway/support-uploads/t/a.png", 400, 5 * MB],
  ["opt/saas-gateway/branding-uploads/t/logo.png", 400, 5 * MB], ["opt/saas-gateway/tenant-builds/t1/j1.apk", 400, 5 * MB], ["opt/zalpos-maps/russia.pmtiles", 90, 5 * MB],
  ["opt/zalpos-maps/districts-spb.json", 90], ["opt/zalpos-site/index.html", 90], ["opt/hookahpos-promo/a", 400], ["var/log/syslog", 30], ["var/log/zalpos-heal.log", 30, 2 * MB],
  ["var/lib/postgresql/base.1", 400, 5 * MB], ["etc/saas-gateway.env", 400], ["tmp/small", 40], ["tmp/systemd-private-x/big", 40, 3 * MB],
];
const JUNK = [
  ["var/log/syslog.2.gz", 20], ["var/log/auth.log.1", 20], ["tmp/big", 10, 3 * MB], ["var/tmp/big", 10, 3 * MB], ["opt/.zalpos-site.aB12cD/", 2],
  ["var/tmp/zalpos-offsite.aB12cD/", 2], ["opt/saas-gateway/tenant-builds/t1/.upload.aB12cD", 2, 3 * MB], ["opt/zalpos-maps/a.part", 1], ["opt/zalpos-maps/work/x", 1],
];
// Свежее: в обычный день остаётся, в тесноте — уходит.
const FRESH = [["var/log/kern.log.1", 5], ["tmp/recent", 3, 3 * MB]];
// Идёт прямо сейчас — не трогаем никогда.
const LIVE = [["opt/.zalpos-site.zZ99yY/", 0], ["var/tmp/zalpos-offsite.zZ99yY/", 0], ["opt/saas-gateway/tenant-builds/t1/.upload.zZ99yY", 0, 3 * MB], ["tmp/now", 0, 3 * MB]];

for (const [free, tight] of [[9000, false], [1200, true]]) {
  const root = stand([...KEEP, ...JUNK, ...FRESH, ...LIVE, ["var/log/zalpos-map.log", 0, 60 * MB]]);
  const out = run(root, free);
  for (const [f] of [...KEEP, ...LIVE]) assert.ok(has(root, f), `удалено нужное: ${f} (свободно ${free})`);
  for (const [f] of JUNK) assert.ok(!has(root, f), `мусор остался: ${f} (свободно ${free})`);
  for (const [f] of FRESH) assert.strictEqual(has(root, f), !tight, `${f} при свободных ${free} МБ`);
  assert.strictEqual(fs.statSync(path.join(root, "var/log/zalpos-map.log")).size, 5 * MB, "большой журнал не укорочен");
  assert.match(out, /освобождено: \d+ МБ/);
  // Второй раз убирать нечего — тихий режим молчит.
  assert.strictEqual(run(root, free, "--quiet"), "");
  fs.rmSync(root, { recursive: true, force: true });
}
// Пустой сервер без наших папок — не ошибка.
const empty = fs.mkdtempSync(path.join(os.tmpdir(), "clean-"));
run(empty, 9000);
fs.rmSync(empty, { recursive: true, force: true });
// Обновление и сторож зовут одну и ту же уборку, ночной таймер стоит.
const upd = fs.readFileSync(path.join(__dirname, "update-server.sh"), "utf8");
assert.ok(/timer zalpos-clean "\*-\*-\* 05:10:00 Europe\/Moscow"/.test(upd) && upd.indexOf("timer() {") < upd.indexOf("timer zalpos-clean"), "нет ночного таймера");
assert.ok(upd.includes('bash "$REPO/saas-gateway/disk-clean.sh"'));
const heal = fs.readFileSync(path.join(__dirname, "self-heal.sh"), "utf8");
assert.ok(heal.includes("disk-clean.sh") && /free_mb < 3072/.test(heal));
for (const f of ["disk-clean.sh", "update-server.sh", "self-heal.sh"]) execFileSync("bash", ["-n", path.join(__dirname, f)]);
console.log("disk-clean: мусор убран, данные на месте");
