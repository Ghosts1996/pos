"use strict";
/**
 * «Автообновление приложений заведений» на GitHub: шаг берём прямо из файла
 * и выполняем с подставными curl и sleep. Нет связи — повторяет, отказ — нет.
 */
const assert = require("assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawnSync } = require("child_process");

const yml = fs.readFileSync(path.join(__dirname, "../.github/workflows/saas-rollout.yml"), "utf8");
const step = yml.slice(yml.indexOf("        run: |\n") + 15).split("\n").map((l) => l.replace(/^ {10}/, "")).join("\n");

/** answers — что ответит curl по очереди: код или "-" (не соединился). */
function run(answers, env = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rollout-"));
  const exe = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, "answers"), answers.join("\n") + "\n");
  exe("curl", `cd "${dir}"; echo "$*" >> calls; a=$(head -n 1 answers); sed -i 1d answers
if [ "$a" = "-" ]; then printf 000; echo "curl: (28) Could not connect" >&2; exit 28; fi
echo '{"ok":true}' > resp.json; printf '%s' "$a"`);
  exe("sleep", `echo "$1" >> "${dir}/pauses"`);
  const r = spawnSync("bash", ["-e", "-c", step], {
    cwd: dir, encoding: "utf8", env: { PATH: `${dir}:${process.env.PATH}`, SECRET: "s", EVENT: "push", MSG: "Правка", GITHUB_SHA: "abc1234", ...env },
  });
  const lines = (f) => (fs.existsSync(path.join(dir, f)) ? fs.readFileSync(path.join(dir, f), "utf8").trim().split("\n") : []);
  const out = { code: r.status, text: r.stdout + r.stderr, calls: lines("calls"), pauses: lines("pauses").map(Number) };
  fs.rmSync(dir, { recursive: true, force: true });
  return out;
}

let r = run(["200"]);
assert.deepEqual([r.code, r.calls.length, r.pauses], [0, 1, []]);
assert.match(r.calls[0], /"now":false/);

r = run(["-", "502", "429", "200"]);
assert.deepEqual([r.code, r.calls.length, r.pauses], [0, 4, [15, 30, 45]], r.text);

// Не достучались совсем — без крестика: сервер спросит GitHub сам (test.build-watch.js).
r = run(Array(4).fill("-"));
assert.deepEqual([r.code, r.calls.length], [0, 4]);
assert.match(r.text, /::notice::.*узнает сам/);

// Отказ — не сбой связи: повторять нечего.
r = run(["403"]);
assert.deepEqual([r.code, r.calls.length], [1, 1]);
assert.match(r.text, /Сервер ответил 403/);
r = run(["404"]);
assert.deepEqual([r.code, r.calls.length], [0, 1]);

assert.match(run(["-", "200"], { MSG: "Срочно [rollout now]" }).calls[1], /"now":true/, "срочность не теряется при повторе");
assert.match(run(["200"], { EVENT: "workflow_dispatch" }).calls[0], /"now":true/);
r = run(["200"], { SECRET: "" });
assert.deepEqual([r.code, r.calls.length], [1, 0]);
assert.match(yml, /cancel-in-progress: false/, "новая отправка не обрывает срочную прежнюю");
console.log("rollout-notify: ок");
