"use strict";
/**
 * Выкладка сервера с GitHub (.github/scripts/server-deploy.sh): настоящий
 * скрипт с подставными ssh, curl и sleep. Нет соединения — не ошибка, а
 * переход на другую машину; настоящая ошибка обновления — сразу красная.
 */
const assert = require("assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawnSync } = require("child_process");

const script = path.join(__dirname, "../.github/scripts/server-deploy.sh");
const yml = fs.readFileSync(path.join(__dirname, "../.github/workflows/server-deploy.yml"), "utf8");
const SHA = "abcdef1234567890abcdef1234567890abcdef12";

function run(step, { ssh = [], curl = "", env = {} } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "srvdep-"));
  const exe = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, "answers"), `${ssh.join("\n")}\n`);
  fs.writeFileSync(path.join(dir, "out"), "");
  exe("ssh", `echo "$*" >> "${dir}/ssh.log"; a=$(head -n 1 "${dir}/answers"); sed -i 1d "${dir}/answers"; exit "$a"`);
  exe("curl", `echo "$*" >> "${dir}/curl.log"; ${curl}`);
  exe("sleep", `echo "$1" >> "${dir}/sleep.log"`);
  const r = spawnSync("bash", [script, step], {
    cwd: dir, encoding: "utf8",
    env: { PATH: `${dir}:${process.env.PATH}`, HOME: dir, GITHUB_OUTPUT: path.join(dir, "out"), GITHUB_SHA: SHA, GITHUB_REPOSITORY: "o/r", GH_TOKEN: "t", BRANCH: "production", SSH_KEY: "ключ", ...env },
  });
  const read = (f) => (fs.existsSync(path.join(dir, f)) ? fs.readFileSync(path.join(dir, f), "utf8") : "");
  const out = { code: r.status, text: r.stdout + r.stderr, net: read("out").trim(), ssh: read("ssh.log").split("\n").filter(Boolean), sleeps: read("sleep.log").split("\n").filter(Boolean).map(Number), curl: read("curl.log") };
  fs.rmSync(dir, { recursive: true, force: true });
  return out;
}

let r = run("push", { ssh: [0] });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=ok", 1]);
assert.match(r.ssh[0], new RegExp(`root@pii\\.zalpos\\.ru production@${SHA}$`), "ставим то, что прошло автотесты, а не конец ветки");
r = run("push", { ssh: [2, 0] });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=ok", 2], "на сервере прежний скрипт приёма");
assert.match(r.ssh[1], /root@pii\.zalpos\.ru production$/);
r = run("push", { ssh: [255, 0] });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=ok", 2], "моргнула сеть — та же машина");
r = run("push", { ssh: [255, 255, 255] });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=down", 3], "не пройти — без крестика, берётся другая машина");
assert.ok(r.sleeps.reduce((a, b) => a + b, 0) + 3 * 20 <= 120, "решаем за пару минут, а не за 15");
r = run("push", { ssh: [255, 255, 255], env: { LAST: "1" } });
assert.deepEqual([r.code, r.net], [1, "net=down"]);
assert.match(r.text, /::error::/);
// Сервер принял нас, но обновиться не смог — это ошибка, повторять и прятать нельзя.
r = run("push", { ssh: [3, 0] });
assert.deepEqual([r.code, r.net, r.ssh.length], [3, "", 1]);
r = run("push", { ssh: [0], env: { MSG: "Правка [server pull]" } });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=off", 0], "сервер заберёт сам");
r = run("push", { env: { SSH_KEY: "" } });
assert.deepEqual([r.code, r.net, r.ssh.length], [0, "net=off", 0]);
assert.ok(!r.text.includes("ключ\n"), "ключ в журнал не попадает");

const health = (v) => `echo '{"ok":true,"version":"${v}","schema":{"vision":1}}'`;
assert.equal(run("verify", { curl: health(SHA.slice(0, 8)) }).code, 0);
r = run("verify", { curl: health("0000000a") });
assert.equal(r.code, 1, "на сервере старая версия");
assert.match(r.text, /::error::/);

// Снаружи: всё открывается — ок, сайт отвечает ошибкой — красный.
const site = (main) => `out=""; url=""; want=200; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; -w|--max-time|-X|-H) [ "$2" = "Content-Type: image/jpeg" ] && want=415; shift 2;; --data) shift 2;; -*) shift;; *) url="$1"; shift;; esac; done
echo "ZalPOS Блог Роскомнадзор видеоконтроль" > "$out"
case "$url" in */inbound/*) [ $want = 415 ] && printf 415 || printf 404;; */saas/vision) printf 401;; https://zalpos.ru/) printf ${main};; *) printf 200;; esac`;
r = run("outside", { curl: site(200) });
assert.equal(r.code, 0, r.text);
r = run("outside", { curl: site(502) });
assert.equal(r.code, 1);
assert.match(r.text, /::error::https:\/\/zalpos\.ru\/ → 502/);

// Цепочка машин: следующая — только если прежняя не достучалась.
const jobs = yml.split(/\n {2}(?=deploy\d?:)/).slice(1);
assert.equal(jobs.length, 4);
jobs.forEach((j, i) => {
  const prev = i === 1 ? "deploy" : `deploy${i}`;
  assert.ok(j.includes(i ? `needs: ${prev}\n    if: \${{ needs.${prev}.outputs.net == 'down' }}` : "needs: tests"), `машина ${i + 1}`);
  assert.equal(j.includes("LAST: '1'"), i === 3);
  assert.equal(j.includes("net: ${{ steps.push.outputs.net }}"), i < 3);
  assert.equal((j.match(/if: \$\{\{ steps\.push\.outputs\.net == 'ok' \}\}/g) || []).length, 2);
});
console.log("server-deploy: ок");
