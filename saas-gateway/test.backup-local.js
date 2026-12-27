"use strict";
// Копия своей базы на сервере: большая база копируется целиком, читается
// обратно, старые копии на месте, пока новая не проверена.
const assert = require("assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");
const zlib = require("zlib");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "backup-local-"));
Object.assign(process.env, {
  DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "d.sqlite"), AUTH_DB_FILE: path.join(dir, "a.json"), SUPPORT_DB_FILE: path.join(dir, "s.json"),
  PARTNERS_DB_FILE: path.join(dir, "p.json"), BACKUP_DIR: path.join(dir, "b"), BACKUP_KEEP: "3", BACKUP_MAX_DOCS: "100", DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: "x".repeat(32), PII_GATEWAY_URL: "http://127.0.0.1:9/",
});
const srv = require("./server.js");
const admin = require("firebase-admin");
const store = srv.localDataStore();

(async () => {
  await assert.rejects(srv.runFirestoreBackup({}), /база пуста/);
  const at = admin.firestore.Timestamp.fromMillis(1798370000123);
  for (let i = 0; i < 25000; i++) store.write(`tenants/t${i % 40}/sessions/s${i}`, { status: "closed", total: i / 100, closedAt: at, items: [{ name: "Кофе «Латте»\n×2", tags: [null, true] }] }, {});
  store.write("tenants/t1", { name: "Кафе" }, {});
  fs.mkdirSync(process.env.BACKUP_DIR, { recursive: true });
  for (const d of ["01", "02", "03", "04"]) fs.writeFileSync(path.join(process.env.BACKUP_DIR, `firestore-2026-12-${d}T03-00.json.gz`), zlib.gzipSync("{}"));

  const r = await srv.runFirestoreBackup({ reason: "test" });
  assert.equal(r.status, "ok", JSON.stringify(r));
  assert.equal(r.docs, 25002); // и отметка о прошлой попытке
  const copy = JSON.parse(zlib.gunzipSync(fs.readFileSync(path.join(process.env.BACKUP_DIR, r.file))).toString("utf8"));
  assert.equal(Object.keys(copy.docs).length, 25002);
  assert.deepEqual(copy.collections, ["platformStatus", "sessions", "tenants"]);
  assert.deepEqual(copy.docs["tenants/t7/sessions/s7"], { status: "closed", total: 0.07, closedAt: { __t: "ts", v: 1798370000123 }, items: [{ name: "Кофе «Латте»\n×2", tags: [null, true] }] });
  const left = fs.readdirSync(process.env.BACKUP_DIR).sort();
  assert.equal(left.length, 3, "хранятся последние три");
  assert.ok(left.includes(r.file) && !left.some((f) => f.endsWith(".part")));
  const st = (await store.doc("platformStatus/backup").get()).data();
  assert.ok(st.lastOkAt && st.status === "ok" && st.error === null);

  // Писать некуда — ошибка видна, прежние копии целы.
  const real = fs.promises.writeFile;
  fs.promises.writeFile = async () => { throw new Error("ENOSPC"); };
  await assert.rejects(srv.runFirestoreBackup({}), /ENOSPC/);
  fs.promises.writeFile = real;
  assert.deepEqual(fs.readdirSync(process.env.BACKUP_DIR).sort(), left);
  assert.equal((await store.doc("platformStatus/backup").get()).data().status, "error");

  console.log("test.backup-local: ok");
  fs.rmSync(dir, { recursive: true, force: true });
  process.exit(0);
})().catch((e) => { process.stderr.write(`${e.stack}\n`); process.exit(1); });
