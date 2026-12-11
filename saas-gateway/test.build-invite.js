"use strict";
// Код приглашения кассы в параметрах сборки — шифром (server.js
// encryptBuildInvite), сборка расшифровывает (.github/scripts/invite-decode.js).
const assert = require("assert/strict");
const path = require("path");
const fs = require("fs");
const os = require("os");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "binv-"));
Object.assign(process.env, {
  PORT: "0", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "d.sqlite"),
  AUTH_DB_FILE: path.join(dir, "a.json"), SUPPORT_DB_FILE: path.join(dir, "s.json"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
});
const { encryptBuildInvite } = require("./server.js");
const { decodeInvite } = require("../.github/scripts/invite-decode.js");

const secret = "build-callback-secret-1234567890";
const enc = encryptBuildInvite("AB12cd34", secret, true);
assert.ok(enc.startsWith("enc1:"));
assert.ok(!enc.includes("AB12cd34"), "в параметрах сборки код не виден");
assert.ok(enc.length < 200, "влезает в параметр запуска");
assert.notEqual(encryptBuildInvite("AB12cd34", secret, true), enc, "каждый раз свой шифр");
assert.equal(decodeInvite(enc, secret), "AB12cd34");
assert.throws(() => decodeInvite(enc, "другой секрет"), "чужой секрет — не расшифровать");
assert.throws(() => decodeInvite(enc, ""), /BUILD_CALLBACK_SECRET/);
assert.throws(() => decodeInvite("enc1:" + Buffer.from("x").toString("base64url"), secret), /повреждён/);
assert.equal(encryptBuildInvite("AB12cd34", "", true), "AB12cd34", "без секрета (стенд) — как раньше");
assert.equal(encryptBuildInvite("AB12cd34", secret), "AB12cd34", "пока сборка не умеет расшифровывать — код как раньше");
assert.equal(decodeInvite("AB12cd34", secret), "AB12cd34", "старый сервер шлёт код как есть");
// Скрипт сборки: код скрыт в логе, в GITHUB_OUTPUT — для шага сборки.
const out = path.join(dir, "gh_out");
const r = require("child_process").spawnSync(process.execPath, [path.join(__dirname, "..", ".github/scripts/invite-decode.js")],
  { env: { ...process.env, INVITE_IN: enc, INVITE_KEY: secret, GITHUB_OUTPUT: out }, encoding: "utf8" });
assert.equal(r.status, 0, r.stdout + r.stderr);
assert.match(r.stdout, /::add-mask::AB12cd34/);
assert.equal(fs.readFileSync(out, "utf8"), "code=AB12cd34\n");
const bad = require("child_process").spawnSync(process.execPath, [path.join(__dirname, "..", ".github/scripts/invite-decode.js")],
  { env: { ...process.env, INVITE_IN: "a b;rm", INVITE_KEY: secret }, encoding: "utf8" });
assert.equal(bad.status, 1, "мусор вместо кода — сборка останавливается");
fs.rmSync(dir, { recursive: true, force: true });
console.log("build-invite: ok");
process.exit(0);
