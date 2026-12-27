"use strict";
/**
 * Копия в другой город целиком, с подставным хранилищем: загрузка, проверка,
 * битая и опустевшая база, старые копии при сбитых часах.
 */
const assert = require("assert/strict");
const fs = require("fs"), http = require("http"), os = require("os"), path = require("path");
const { spawn, spawnSync } = require("child_process");
const { DatabaseSync } = require("node:sqlite");
for (const c of ["bash", "curl", "openssl", "tar", "flock"]) {
  if (spawnSync("sh", ["-c", `command -v ${c}`]).status) { console.log(`offsite-backup: нет ${c} — проверка пропущена`); process.exit(0); }
}
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "offsite-"));
const app = `${dir}/app`, st = `${dir}/st`;
fs.mkdirSync(`${app}/state`, { recursive: true });
let n = 0;
const ok = (x, t) => { n++; assert.ok(x, t); };
const objects = new Map();
let skew = 0; // насколько «внешнее» время отличается от нашего
const srv = http.createServer((q, r) => {
  r.setHeader("Date", new Date(Date.now() + skew).toUTCString());
  if (q.url.startsWith("/clock")) return r.end();
  if (!q.headers.authorization) { r.statusCode = 403; return r.end(); }
  const u = new URL(q.url, "http://x");
  const key = decodeURIComponent(u.pathname.replace(/^\/bucket\/?/, ""));
  const parts = [];
  q.on("data", (c) => parts.push(c));
  q.on("end", () => {
    if (q.method === "PUT") { objects.set(key, { body: Buffer.concat(parts), at: new Date().toISOString() }); return r.end(); }
    if (q.method === "DELETE") { objects.delete(key); return r.end(); }
    if (key) { const o = objects.get(key); if (!o) r.statusCode = 404; return r.end(o ? o.body : ""); }
    const p = u.searchParams.get("prefix") || "";
    r.end(`<L>${[...objects].filter(([k]) => k.startsWith(p)).map(([k, o]) => `<Contents><Key>${k}</Key><LastModified>${o.at}</LastModified><Size>${o.body.length}</Size></Contents>`).join("")}</L>`);
  });
});
const seed = (docs) => {
  for (const f of fs.readdirSync(`${app}/state`)) fs.unlinkSync(`${app}/state/${f}`);
  const db = new DatabaseSync(`${app}/state/data.sqlite`);
  db.exec("CREATE TABLE docs (path TEXT PRIMARY KEY, data TEXT NOT NULL, ver INTEGER NOT NULL); BEGIN");
  const put = db.prepare("INSERT INTO docs VALUES (?, ?, 1)");
  if (docs) put.run("tenants/a", "{}");
  for (let i = 1; i < docs; i++) put.run(`tenants/a/sessions/${i}`, JSON.stringify({ n: i, s: "x".repeat(40) }));
  db.exec("COMMIT"); db.close();
};
async function main() {
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const at = `http://127.0.0.1:${srv.address().port}`;
  fs.writeFileSync(`${dir}/conf`, `OFFSITE_S3_ENDPOINT=${at}\nOFFSITE_S3_BUCKET=bucket\nOFFSITE_S3_ACCESS_KEY=k\nOFFSITE_S3_SECRET_KEY=s\nOFFSITE_BACKUP_${"PASSWORD"}=proba\n`);
  const run = (args = [], more = {}) => new Promise((done) => {
    const p = spawn("bash", [path.join(__dirname, "offsite-backup.sh"), ...args], { env: { ...process.env, no_proxy: "*", NO_PROXY: "*", OFFSITE_CONF: `${dir}/conf`, OFFSITE_APP_DIR: app, OFFSITE_STATUS_DIR: st, OFFSITE_NODE: process.execPath, OFFSITE_CLOCK_HOSTS: `${at}/clock1 ${at}/clock2`, ...more } });
    let out = "";
    p.stdout.on("data", (d) => (out += d)); p.stderr.on("data", (d) => (out += d));
    p.on("close", (code) => done({ code, out, status: fs.existsSync(`${st}/status.json`) ? JSON.parse(fs.readFileSync(`${st}/status.json`, "utf8")) : {} }));
  });
  const old = () => { for (const k of ["hourly/2020-01-01/05.tar.gz.enc", "daily/2020-01-01.tar.gz.enc", "weekly/2020-01-01.tar.gz.enc"]) objects.set(k, { body: Buffer.from("x"), at: "2020-01-01T00:00:00Z" }); };
  const kept = () => [...objects.keys()].filter((k) => k.includes("2020-01-01")).length;

  seed(4000); old();
  let r = await run([], { OFFSITE_FORCE_DAILY: "1" });
  ok(r.code === 0 && r.status.state === "ok" && r.status.verifiedAt, `копия ушла и проверена: ${r.out}`);
  ok(kept() === 0, "старые копии убраны");
  ok(fs.readFileSync(`${st}/docs`, "utf8").trim() === "4000", "сколько документов — запомнено");

  old(); skew = -40 * 86400000; // наши часы убежали на сорок дней вперёд
  r = await run();
  ok(r.code === 0 && kept() === 3 && r.out.includes("время сервера не сверено"), `часы врут — старое не трогаем: ${r.out}`);
  skew = 0;

  seed(1500); const was = objects.size;
  r = await run();
  ok(r.code === 1 && r.status.state === "error" && r.status.message.includes("вдвое меньше") && kept() === 3 && objects.size >= was, `опустела — сигнал, копия есть, старые целы: ${r.out}`);
  r = await run();
  ok(r.code === 0 && kept() === 0, `сигнал один, дальше как обычно: ${r.out}`);

  for (const [text, make] of [["пустая", () => seed(0)], ["битая", () => {
    seed(4000);
    const f = `${app}/state/data.sqlite`, b = fs.readFileSync(f);
    b.fill(0xab, 4096, Math.min(b.length, 200000)); fs.writeFileSync(f, b);
  }]]) {
    make(); old();
    const before = objects.size;
    r = await run();
    ok(r.code === 1 && r.status.state === "error" && kept() === 3 && objects.size === before, `${text}: не отправлена, прежние целы — ${r.out}`);
  }

  // Архив читается, а базы внутри нет или она чужая — суточная проверка ловит.
  seed(4000);
  await run([], { OFFSITE_FORCE_DAILY: "1" });
  const key = [...objects.keys()].find((k) => k.startsWith("daily/") && !k.includes("2020"));
  ok((await run(["verify", key])).code === 0, "хорошая копия проходит проверку");
  fs.mkdirSync(`${dir}/bad/state`, { recursive: true });
  fs.writeFileSync(`${dir}/bad/state/data.sqlite`, "это не база");
  const enc = spawnSync("bash", ["-c", `tar -C ${dir}/bad -czf - . | openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 -salt -pass pass:proba`], { maxBuffer: 1e8 }).stdout;
  objects.set("daily/2030-01-01.tar.gz.enc", { body: enc, at: new Date().toISOString() });
  r = await run(["verify", "daily/2030-01-01.tar.gz.enc"]);
  ok(r.code === 1 && r.status.message.includes("не открывается"), `база внутри не открывается: ${r.out}`);
  console.log(`offsite-backup: ${n} проверок`);
}
main().then(() => process.exit(0), (e) => { console.error(e.message); process.exit(1); });
