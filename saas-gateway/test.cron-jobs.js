"use strict";
// Каждая задача по расписанию (server.js, scheduleDailyJob) доходит до конца на
// настоящем сервере с данными: сбой такой задачи виден только через часы.
const assert = require("assert/strict");
const { spawn } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const { DatabaseSync } = require("node:sqlite");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cron-"));
const PORT = 8461;
const src = fs.readFileSync(path.join(__dirname, "server.js"), "utf8");
const names = [...src.matchAll(/^\s*(?:if \(require\.main === module\) )?scheduleDailyJob\("(\w+)"/gm)]
  .map((m) => m[1]).filter((n) => n !== "firebaseAuthPurge");
const wait = (ms) => new Promise((r) => { setTimeout(r, ms); });

function ran() {
  const db = new DatabaseSync(path.join(dir, "d.sqlite"), { readOnly: true });
  try {
    const row = db.prepare("SELECT data FROM docs WHERE path = ?").get("platformStatus/cronJobs");
    return row ? JSON.parse(row.data) : {};
  } finally { db.close(); }
}

const stub = http.createServer((q, s) => { q.resume(); s.setHeader("content-type", "application/json"); s.end("{}"); });
stub.listen(0, "127.0.0.1", async () => {
  const file = (n) => path.join(dir, n);
  const child = spawn(process.execPath, ["server.js"], {
    cwd: __dirname,
    env: {
      ...process.env, PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: file("d.sqlite"), AUTH_DB_FILE: file("a.json"),
      SUPPORT_DB_FILE: file("s.json"), PARTNERS_DB_FILE: file("p.json"), BACKUP_DIR: file("b"), TENANT_BUILDS_DIR: file("tb"), BRANDING_UPLOADS_DIR: file("br"),
      DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", TELEGRAM_SECRET_KEY: "x".repeat(32), WATCHMAN: "off", RUSH_HOUR: "off", CRON_FIRST_DELAY_MS: "2500",
      PII_GATEWAY_URL: `http://127.0.0.1:${stub.address().port}/`,
    },
  });
  let log = "";
  child.stdout.on("data", (d) => { log += d; });
  child.stderr.on("data", (d) => { log += d; });
  try {
    assert.ok(names.length >= 20, `нашлось задач: ${names.length}`);
    let demo = 0;
    for (let i = 0; i < 40 && demo !== 200; i++) {
      demo = await fetch(`http://127.0.0.1:${PORT}/createDemoTenant`, { method: "POST", headers: { "content-type": "application/json" }, body: "{}" }).then((r) => r.status, () => 0);
      if (demo !== 200) await wait(200);
    }
    assert.equal(demo, 200, log.slice(-800));
    let done = {};
    for (let i = 0; i < 60 && names.some((n) => !done[n]); i++) {
      await wait(500);
      done = ran();
    }
    assert.deepEqual(names.filter((n) => !done[n]), [], `не запустились\n${log.slice(-1500)}`);
    await wait(3000); // отметка о запуске ставится до работы — дать задачам закончить
    assert.deepEqual(log.split("\n").filter((l) => /задача \w+:|is not defined|is not a function|Cannot read prop/.test(l)), []);
    console.log(`test.cron-jobs: ok, задач ${names.length}`);
  } catch (e) {
    process.stderr.write(`${e.stack}\n`);
    process.exitCode = 1;
  } finally {
    const gone = new Promise((r) => { child.once("exit", r); });
    child.kill();
    await Promise.race([gone, wait(12000)]);
    stub.close();
    fs.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    process.exit();
  }
});
