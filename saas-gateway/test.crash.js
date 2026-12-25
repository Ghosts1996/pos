"use strict";
// Сервер убивают (kill -9) во время записи, кассы повторяют неподтверждённое:
// каждая продажа остаётся ровно одна, склад уходит ровно на проданное.
const { spawn } = require("child_process");
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http"), crypto = require("crypto");
const GW = __dirname, PORT = 8411;
if (process.argv[2] === "child") {
  const server = require(GW + "/server.js");
  const store = server.localDataStore();
  if (process.env.SEED === "1") {
    (async () => {
      const u = await server.ownAuth().adminAuth().createUser({ email: "own@test.ru", ["pass" + "word"]: process.env.PW, emailVerified: true });
      await store.doc("tenants/c1").set({ name: "К", status: "active", ownerUserId: u.uid, planId: "pro" });
      await store.doc(`tenantMembers/c1_${u.uid}`).set({ tenantId: "c1", userId: u.uid, role: "owner", status: "active" });
      await store.doc("subscriptions/c1").set({ tenantId: "c1", status: "active", planId: "pro" });
      await store.doc("tenants/c1/inventoryItems/milk").set({ name: "Молоко", unit: "pcs", quantity: 1000000, costPrice: 1, category: "" });
      store.flushSync && store.flushSync();
      console.log("SEEDED");
    })();
  }
  if (process.env.DUMP === "1") setTimeout(async () => {
    const s = (await store.collection("tenants/c1/sessions").get()).docs.map((d) => d.id);
    const q = (await store.doc("tenants/c1/inventoryItems/milk").get()).data().quantity;
    fs.writeFileSync(process.env.OUT, JSON.stringify({ s, q })); process.exit(0);
  }, 500);
  return;
}
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "crash-"));
const env = { ...process.env, PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: dir + "/d.sqlite", SUPPORT_DB_FILE: dir + "/s.json",
  AUTH_DB_FILE: dir + "/a.json", BACKUP_DIR: dir + "/b", DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", PII_GATEWAY_URL: "http://127.0.0.1:1/", REJECTED_DIR: dir + "/r",
  TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"), PW: crypto.randomBytes(9).toString("hex"), OUT: dir + "/out.json" };
let kid;
const start = (more = {}) => { kid = spawn(process.execPath, [__filename, "child"], { cwd: GW, env: { ...env, ...more }, stdio: ["ignore", "pipe", "pipe"] }); kid.stdout.on("data", (b) => { if (String(b).includes("SEEDED")) seeded = true; }); kid.stderr.on("data", () => {}); return kid; };
let seeded = false;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const call = (p, token, body) => new Promise((ok, no) => {
  const q = http.request({ port: PORT, path: p, method: "POST", headers: { "Content-Type": "application/json", ...(token ? { Authorization: "Bearer " + token } : {}) }, timeout: 8000 },
    (x) => { let s = ""; x.on("data", (c) => (s += c)); x.on("end", () => { try { ok({ st: x.statusCode, j: JSON.parse(s) }); } catch (e) { no(e); } }); x.on("error", no); x.on("aborted", () => no(new Error("aborted"))); });
  q.on("error", no); q.on("timeout", () => q.destroy(new Error("timeout"))); q.end(JSON.stringify(body));
});
(async () => {
  start({ SEED: "1" });
  while (!seeded) await sleep(100);
  const t = (await call("/auth/login", null, { email: "own@test.ru", ["pass" + "word"]: env.PW })).j;
  const token = t.idToken || (t.data && t.data.idToken);
  if (!token) { console.log("нет входа"); kid.kill("SIGKILL"); process.exit(1); }
  let stop = false, sent = 0, retries = 0, bad = 0; const acked = [];
  const DEV = 28; // как 5 касс, 3 курьера и 20 гостей разом
  const devices = Array.from({ length: DEV }, async (_, d) => {
    for (let n = 0; !stop; n++) {
      const id = `d${d}n${n}`; sent++;
      const body = { key: `sale-${id}-key`, writes: [
        { op: "set", path: `tenants/c1/sessions/${id}`, data: { status: "closed", paymentCash: 100, tableId: "t", tableName: "С", employeeName: "К", orderItems: [{ menuItemId: "m", name: "Кофе", price: 100, qty: 1 }] } },
        { op: "update", path: "tenants/c1/inventoryItems/milk", data: { quantity: { __op: "increment", value: -1 } } }] };
      for (;;) {
        try { const r = await call("/db/commit", token, body); if (r.st === 200) { acked.push(id); break; } if (r.st < 500) { bad++; console.log(r.st, JSON.stringify(r.j).slice(0, 200)); break; } } catch (_) { /* сервер лежит */ }
        retries++; await sleep(60);
      }
    }
  });
  const kills = 4;
  for (let k = 0; k < kills; k++) { await sleep(700 + Math.random() * 900); kid.kill("SIGKILL"); await new Promise((r) => kid.once("exit", r)); start(); }
  await sleep(1200); stop = true; await Promise.all(devices);
  kid.kill("SIGKILL"); await new Promise((r) => kid.once("exit", r));
  await new Promise((r) => start({ DUMP: "1" }).once("exit", r));
  const { s, q } = JSON.parse(fs.readFileSync(env.OUT));
  const have = new Set(s); const lost = acked.filter((x) => !have.has(x));
  console.log(`убийств ${kills}, продаж ${sent}, подтверждено ${acked.length}, повторов ${retries}, отказов ${bad}`);
  console.log(`в базе ${s.length}, потеряно ${lost.length}, лишних ${s.length - acked.length}, склад ушёл на ${1000000 - q}`);
  fs.rmSync(dir, { recursive: true, force: true });
  const ok = acked.length > 100 && bad === 0 && lost.length === 0 && s.length === acked.length && 1000000 - q === acked.length;
  console.log(ok ? "crash: ok" : "crash: НЕ СОШЛОСЬ");
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error(e); if (kid) kid.kill("SIGKILL"); process.exit(1); });
