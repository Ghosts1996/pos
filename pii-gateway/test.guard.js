"use strict";
// Потолки гостя, странные операции и «данные пока не стереть» — без PostgreSQL:
// сервер платформы подменён, до базы такие запросы не доходят.
const assert = require("assert");
const crypto = require("crypto");
const http = require("http");
const { createLimits, outside } = require("./limits");
const { createVault } = require("./vault");

let n = 0;
const ok = (name) => { n++; console.log(`✓ ${name}`); };

// ---- счётчики
{
  let t = 1e12;
  const l = createLimits({ limits: { phone: [3, 5], read: [100, 100] }, now: () => t });
  assert.deepStrictEqual([1, 2, 3, 4].map(() => l.over("phone", "a", "203.0.113.1")), [false, false, false, true]);
  assert.strictEqual(l.over("phone", "b", "203.0.113.1"), false);
  assert.strictEqual(l.over("phone", "c", "203.0.113.1"), true, "адрес перебирает номера разными входами");
  assert.strictEqual(l.over("phone", "d", "203.0.113.2"), false);
  for (let i = 0; i < 20; i++) assert.strictEqual(l.over("phone", `x${i}`, "127.0.0.1"), false, "свой сервер не считаем");
  assert.ok(!outside("192.168.0.5") && !outside("") && !outside("::1") && outside("8.8.8.8"));
  t += 2 * 3600 * 1000;
  assert.strictEqual(l.over("phone", "a", "203.0.113.1"), false);
  assert.ok(l.size() < 5, "старые счётчики убраны");
  ok("потолки: на человека и на адрес, через час — снова можно");
}

const PORT = 8112;
const SAAS = 8113;
process.env.PORT = String(PORT);
process.env.SAAS_INTERNAL_URL = `http://127.0.0.1:${SAAS}`;
process.env.PII_INTERNAL_TOKEN = crypto.randomBytes(24).toString("hex");
process.env.PGPORT = "1"; // базы нет — и не должна понадобиться
const docs = {
  "tenants/t1": { status: "active" }, "tenants/p1": { status: "active", chainId: "c1" },
  "tenants/t1/clients/debtor": { debtBalance: 1500.5 }, "tenants/t1/clients/saver": { depositBalance: 200 },
  "tenants/t1/clients/seated": { activeSessionId: "s1" }, "tenants/t1/sessions/s1": { status: "active" },
  "chains/c1/clients/chained": { debtBalance: 10 }, "tenants/t1/clients/free": { debtBalance: 0, activeSessionId: "s2" }, "tenants/t1/sessions/s2": { status: "closed" },
  "tenantMembers/t1_boss": { status: "active", role: "owner" },
};
http.createServer((q, s) => {
  let b = "";
  q.on("data", (c) => { b += c; });
  q.on("end", () => {
    const j = JSON.parse(b);
    const out = j.op === "verify" ? { decoded: { uid: String(j.token) } } : j.op === "get" ? { exists: !!docs[j.path], data: docs[j.path] || null } : { docs: [] };
    s.writeHead(200, { "Content-Type": "application/json" });
    s.end(JSON.stringify(out));
  });
}).listen(SAAS, "127.0.0.1");
console.error = () => {};
require("./server.js");

function post(uid, body, ip) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: "/", method: "POST", timeout: 8000,
      headers: { "Content-Type": "application/json", ...(uid ? { Authorization: `Bearer ${uid}` } : {}), ...(ip ? { "X-Real-IP": ip } : {}) } }, (res) => {
      let d = "";
      res.on("data", (c) => { d += c; });
      res.on("end", () => resolve({ status: res.statusCode, json: JSON.parse(d) }));
    });
    req.on("timeout", () => { req.destroy(); reject(new Error(`нет ответа на ${JSON.stringify(body)}`)); });
    req.on("error", reject);
    req.end(JSON.stringify(body));
  });
}

(async () => {
  await new Promise((r) => setTimeout(r, 300));
  for (const kind of ["constructor", "toString", "__proto__", "hasOwnProperty", 5, { a: 1 }, ["x"]]) {
    const r = await post("", { kind, tenantId: "t1" });
    assert.ok(r.status >= 400 && r.status < 500, `${JSON.stringify(kind)} → ${r.status}`);
  }
  ok("неизвестные операции — отказ, запрос не висит");

  const del = async (uid, tenantId = "t1") => post(uid, { kind: "guest_delete", tenantId });
  let r = await del("debtor");
  assert.deepStrictEqual([r.status, /долг заведению 1500,5 ₽/.test(r.json.error)], [409, true]);
  r = await del("saver");
  assert.ok(r.status === 409 && /депозите 200 ₽/.test(r.json.error));
  r = await del("seated");
  assert.ok(r.status === 409 && /открыт счёт/.test(r.json.error));
  r = await del("chained", "p1");
  assert.ok(r.status === 409 && /долг/.test(r.json.error), "у сети профиль общий");
  r = await del("free");
  assert.strictEqual(r.status, 500, "долгов нет — дошло до базы (её в тесте нет)");
  ok("удаление данных: сначала рассчитаться и закрыть счёт");

  let refused = 0;
  for (let i = 0; i < 34; i++) if ((await post("guest1", { kind: "pii_phone", tenantId: "t1", phone: `7900000${String(1000 + i)}` }, "203.0.113.9")).status === 429) refused++;
  assert.strictEqual(refused, 4, "перебор номеров остановлен");
  const staff = [];
  for (let i = 0; i < 34; i++) staff.push((await post("boss", { kind: "pii_phone", tenantId: "t1", phone: `7900000${String(1000 + i)}` }, "203.0.113.9")).status);
  assert.ok(!staff.includes(429), "персонал не ограничен");
  ok("«занят ли номер» — гостю не для перебора");

  const v = createVault({
    query: async () => ({ rows: [], rowCount: 0 }), verifyToken: async (t) => ({ uid: t }),
    firestore: () => ({ doc: (p) => ({ get: async () => ({ exists: !!docs[p], data: () => docs[p] }) }) }), guestOver: () => true,
  });
  assert.strictEqual((await v.handle({ token: "g" }, { kind: "pii_lookup", tenantId: "t1" })).status, 429);
  assert.strictEqual((await v.handle({ token: "boss" }, { kind: "pii_lookup", tenantId: "t1" })).status, 200);
  assert.strictEqual((await v.handle({ token: "boss" }, { kind: "toString", tenantId: "t1" })).status, 400);
  ok("справочник: потолок только гостям");

  console.log(`pii-guard: ${n} из ${n} проверок`);
  process.exit(0);
})().catch((e) => { console.log(e); process.exit(1); });
