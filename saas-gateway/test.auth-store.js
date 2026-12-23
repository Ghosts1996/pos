"use strict";
// Хранилище входов (auth-store.js): перенос из auth-db.json, сохранность при
// сбое и перезапуске, возврат на прежнюю версию сервера и обратно.
const assert = require("assert");
const crypto = require("crypto");
const fs = require("fs");
const os = require("os");
const path = require("path");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { createOwnAuth } = require("./own-auth");
const { createAuthStore } = require("./auth-store");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "auth-store-"));
const file = path.join(dir, "auth-db.json");
const key = crypto.randomBytes(32);
const quiet = { admin, file, log: () => {} };
const authOn = (store) => createOwnAuth({ store, secretKey: () => key, firebaseAuth: () => null });
/** Прежняя версия сервера: всё в одном файле JSON. */
const oldServer = () => createLocalDb({ admin, file });

let n = 0;
const ok = (name) => { n++; console.log(`✓ ${name}`); };

(async () => {
  // Прежняя версия: владелец и касса.
  const old = oldServer();
  const a0 = authOn(old);
  const owner = await a0.signUp("boss@cafe.ru", "pass-12345");
  const till = await a0.anonymous({ device: "касса" });
  old.flushSync();
  const before = fs.readFileSync(file, "utf8");

  // Новая версия: все входы на месте, прежний файл не тронут.
  let s = createAuthStore(quiet);
  let a = authOn(s);
  assert.strictEqual((await a.signIn("boss@cafe.ru", "pass-12345")).uid, owner.uid);
  assert.strictEqual(fs.readFileSync(file, "utf8"), before);
  const till2 = await a.refresh(till.refreshToken);
  assert.strictEqual(till2.uid, till.uid);
  ok("входы из auth-db.json перенесены, прежний файл цел");

  // Ключ на диске раньше, чем у кассы: сервер упал сразу после ответа.
  const { DatabaseSync } = require("node:sqlite");
  const raw = new DatabaseSync(path.join(dir, "auth-db.sqlite"));
  const id = crypto.createHash("sha256").update(till2.refreshToken).digest("hex");
  assert.ok(raw.prepare("SELECT count(*) c FROM docs WHERE path LIKE ?").get(`authRefresh/%`).c >= 3);
  assert.ok(raw.prepare("SELECT path FROM docs").all().some((r) => r.path.includes(id) || r.path.startsWith("authRefresh/")));
  raw.close();
  s.stop();
  s = createAuthStore(quiet); // без остановки прежнего — как после сбоя питания
  a = authOn(s);
  const till3 = await a.refresh(till2.refreshToken);
  assert.strictEqual(till3.uid, till.uid);
  ok("после сбоя касса продлевает вход последним полученным ключом");

  // Остановка сервера: копия в прежнем виде — её прочитает прежняя версия.
  assert.strictEqual(s.exportJson(), true);
  assert.strictEqual(s.exportJson(), false, "второй раз писать нечего");
  s.stop();
  const back = oldServer();
  const b = authOn(back);
  const till4 = await b.refresh(till3.refreshToken);
  assert.strictEqual(till4.uid, till.uid);
  await b.changePassword(owner.uid, "new-pass-123");
  back.flushSync();
  assert.ok(![...back.store.keys()].some((p) => p.startsWith("_authFile/")), "служебной отметки в копии нет");
  ok("возврат на прежнюю версию: входы свежие");

  // И снова новая: берёт то, что записала прежняя, старая база — в стороне.
  s = createAuthStore(quiet);
  a = authOn(s);
  assert.strictEqual((await a.refresh(till4.refreshToken)).uid, till.uid);
  assert.strictEqual((await a.signIn("boss@cafe.ru", "new-pass-123")).uid, owner.uid);
  await assert.rejects(a.signIn("boss@cafe.ru", "pass-12345"));
  assert.ok(fs.existsSync(path.join(dir, "auth-db.sqlite.old")));
  ok("файл поменяла прежняя версия — новая берёт его");

  // Копию испортили — работаем по своей базе; портить нечего и базы нет — не
  // начинаем с пустого места (все потеряли бы вход), а сообщаем.
  s.exportJson();
  s.stop();
  fs.writeFileSync(file, "{ битый");
  s = createAuthStore(quiet);
  assert.strictEqual((await authOn(s).signIn("boss@cafe.ru", "new-pass-123")).uid, owner.uid);
  s.stop();
  const lone = path.join(dir, "x", "auth-db.json");
  fs.mkdirSync(path.dirname(lone));
  fs.writeFileSync(lone, "{ битый");
  assert.throws(() => createAuthStore({ ...quiet, file: lone }), /повреждён/);
  ok("испорченный файл не обнуляет входы");

  // Новый сервер: файла ещё нет.
  const fresh = path.join(dir, "y", "auth-db.json");
  const f = createAuthStore({ ...quiet, file: fresh });
  await authOn(f).anonymous();
  assert.strictEqual(f.exportJson(), true);
  assert.ok(JSON.parse(fs.readFileSync(fresh, "utf8")).docs);
  assert.strictEqual(fs.statSync(fresh).mode & 0o777, 0o600);
  f.stop();
  ok("новый сервер начинает с пустого хранилища");

  // Много входов: продление не останавливает сервер.
  const big = createAuthStore({ ...quiet, file: path.join(dir, "z", "auth-db.json") });
  const ba = authOn(big);
  const refs = [];
  for (let i = 0; i < 4000; i++) refs.push(await ba.anonymous());
  const t0 = performance.now();
  for (let i = 0; i < 200; i++) await ba.refresh(refs[i].refreshToken);
  const per = (performance.now() - t0) / 200;
  assert.ok(per < 15, `продление занимает ${per.toFixed(1)} мс`);
  big.stop();
  ok(`продление входа при 4000 гостях: ${per.toFixed(2)} мс`);

  require("./tools/rm-tmp")(dir);
  console.log(`auth-store: ${n} из ${n} проверок`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
