"use strict";
// Потолки (usage-limits.js) и что гость не может сделать с базой: на настоящем
// server.js — заявки гостя без счёта, чужой счёт, рост документа, бесконечные
// числа, чужая почта; персонал при этом не ограничен.
const assert = require("assert");
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const { createUsageLimits, LIMITS } = require("./usage-limits");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "usage-"));
const PORT = 8104;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  BRANDING_UPLOADS_DIR: path.join(dir, "brand"), SUPPORT_UPLOADS_DIR: path.join(dir, "support"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", REJECTED_DIR: path.join(dir, "rejected"), GITHUB_PAT: "",
});
if (!process.env.TELEGRAM_SECRET_KEY) process.env.TELEGRAM_SECRET_KEY = crypto.randomBytes(24).toString("hex");

let n = 0;
const ok = (name) => { n++; console.log(`✓ ${name}`); };

// ---------------------------------------------------------------- счётчики
{
  let t = 1e12;
  const u = createUsageLimits({ now: () => t });
  const HOUR = 3600 * 1000;
  const w = (col, id, data = { a: 1 }) => [{ op: "set", path: `tenants/x/${col}/${id}`, data }];
  for (let i = 0; i < 6; i++) assert.strictEqual(u.write("g1", "ip1", w("reservations", i)), null);
  assert.strictEqual(u.write("g1", "ip1", w("reservations", 7)).code, "resource-exhausted");
  assert.strictEqual(u.write("g2", "ip1", w("reservations", 8)), null, "другой гость с того же адреса — можно");
  assert.strictEqual(u.write("g1", "ip1", w("reservations", 7), () => false), null, "правка своей брони — не новая бронь");
  assert.strictEqual(u.write("g1", "ip1", [{ op: "delete", path: "tenants/x/reservations/1" }]), null);
  t += HOUR + 1;
  assert.strictEqual(u.write("g1", "ip1", w("reservations", 9)), null, "через час — снова можно");
  // Адрес: много «разных» гостей с одного телефона не занимают все столы.
  let taken = 0;
  for (let i = 0; i < 300; i++) if (!u.write(`many${i}`, "ip2", w("reservations", `m${i}`))) taken++;
  assert.strictEqual(taken, LIMITS.create.reservations.address[0][0]);
  assert.strictEqual(u.write("p1", "", w("reservations", "q")), null, "свой (внутренний) адрес не считается");
  // Объём.
  assert.strictEqual(u.write("big", "ip3", w("aiLogs", 1, { t: "x".repeat(40000) })).status, 400);
  let sent = 0;
  for (let i = 0; i < 100; i++) if (!u.write("big", "ip3", w("aiLogs", i, { t: "x".repeat(30000) }))) sent++;
  assert.ok(sent >= 30 && sent <= 36, `гость записал ${sent} × 30 КБ`);
  ok("гость: число и объём записей, на человека и на адрес");

  assert.strictEqual(u.costly("g1", "ip1"), false);
  u.cost("g1", "ip1", 5100);
  assert.strictEqual(u.costly("g1", "ip1"), true, "свои тяжёлые запросы");
  assert.strictEqual(u.costly("g2", "ip1"), false, "сосед по Wi-Fi не страдает");
  u.cost("", "ip4", 5100);
  assert.strictEqual(u.costly("", "ip4"), true);
  assert.strictEqual(u.costly("", "ip5"), false);
  for (let i = 0; i < 6; i++) u.cost(`c${i}`, "ip6", 4900);
  assert.strictEqual(u.costly("новый", "ip6"), true, "много «разных» гостей с одного адреса");
  t += 61 * 1000;
  assert.strictEqual(u.costly("g1", "ip1"), false, "через минуту — снова можно");
  ok("процессор: тяжёлые запросы гостя — не больше отведённого");

  const over = [];
  const v = createUsageLimits({ now: () => t, onVenueOver: (p) => over.push(p) });
  let acc = 0;
  for (let i = 0; i < 40; i++) if (!v.venueWrite("tenants/demo1", "demo", 1048576)) acc++;
  assert.strictEqual(acc, 15);
  assert.ok(over.includes("tenants/demo1"));
  assert.strictEqual(v.venueWrite("tenants/demo1", "demo", 1).status, 503, "касса держит записи у себя");
  assert.strictEqual(v.venueWrite("tenants/paid1", "active", 100 * 1048576), null);
  u.sweep();
  t += 2 * 24 * HOUR;
  u.sweep(); v.sweep();
  assert.strictEqual(u.size() + v.size(), 0, "старые счётчики убраны");
  u.stop(); v.stop();
  ok("заведение: потолок объёма, демо — меньше");
}

// ---------------------------------------------------------------- файлы
async function files() {
  const { reserve, MB } = require("./uploads-guard");
  const d = path.join(dir, "quota");
  fs.mkdirSync(path.join(d, "menu", "items"), { recursive: true });
  fs.writeFileSync(path.join(d, "logo.png"), Buffer.alloc(3 * MB));
  fs.writeFileSync(path.join(d, "menu", "items", "a.jpg"), Buffer.alloc(2 * MB));
  const free = async () => 50 * 1024 * MB;
  await reserve(d, 4 * MB, 10 * MB, { free });
  await assert.rejects(reserve(d, 2 * MB, 10 * MB, { free }), (e) => e.status === 413 && /10 МБ/.test(e.message));
  await reserve(d, 1 * MB, 10 * MB, { free });
  await assert.rejects(reserve(path.join(dir, "q2"), 1, 10 * MB, { free: async () => 1024 * MB }), (e) => e.status === 507);
  const sf = require("./support-files");
  const id = (n) => String(n).padStart(24, "a");
  await assert.rejects(sf.savePart({ uid: "u1", uploadId: id(0), part: 1, parts: 3, buffer: Buffer.alloc(10) }), /не целиком/);
  for (let i = 0; i < 12; i++) await sf.savePart({ uid: "u1", uploadId: id(i), part: 0, parts: 3, buffer: Buffer.alloc(10) });
  await sf.savePart({ uid: "u2", uploadId: id(1), part: 0, parts: 3, buffer: Buffer.alloc(10) });
  const open = fs.readdirSync(path.join(sf.DIR, "_parts"));
  assert.strictEqual(open.filter((x) => x.startsWith("u1_")).length, 8);
  assert.strictEqual(open.filter((x) => x.startsWith("u2_")).length, 1);
  ok("файлы: место на заведение и запас диска, недогруженное не копится");
}

// ---------------------------------------------------------------- настоящий сервер
const server = require("./server.js");
const store = server.localDataStore();
const secret = crypto.randomBytes(9).toString("hex");

function request(method, p, { token, body, raw, ip } = {}) {
  return new Promise((resolve, reject) => {
    const data = raw !== undefined ? raw : body !== undefined ? JSON.stringify(body) : undefined;
    const req = http.request({
      hostname: "127.0.0.1", port: PORT, path: p, method,
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}), ...(ip ? { "X-Real-IP": ip } : {}) },
    }, (res) => {
      let out = "";
      res.on("data", (c) => { out += c; });
      res.on("end", () => { let json = null; try { json = JSON.parse(out); } catch (_) { /* не JSON */ } resolve({ status: res.statusCode, json, raw: out }); });
    });
    req.on("error", reject);
    if (data) req.write(data);
    req.end();
  });
}
const commit = (token, writes, ip) => request("POST", "/db/commit", { token, body: { writes }, ip });
const put = (p, data) => ({ op: "set", path: p, data });
const V = "tenants/ven1";

async function main() {
  await new Promise((r) => setTimeout(r, 300));
  const auth = server.ownAuth();
  const boss = await auth.adminAuth().createUser({ email: "boss@cafe.ru", password: secret, emailVerified: true });
  const owner = await auth.signIn("boss@cafe.ru", secret);
  const seed = {
    "tenants/ven1": { name: "Кафе", slug: "ven1", status: "active", ownerUserId: boss.uid },
    "subscriptions/ven1": { tenantId: "ven1", status: "active" }, // оплачено — в счёт пробных не идёт
    [`tenantMembers/ven1_${boss.uid}`]: { tenantId: "ven1", userId: boss.uid, role: "owner", status: "active" },
    [`${V}/tables/t1`]: { name: "Стол 1" }, [`${V}/tableKeys/t1`]: { key: "key-on-table-1" },
    [`${V}/sessions/s1`]: { tableId: "t1", status: "active" }, [`${V}/sessions/s2`]: { tableId: "t1", status: "active" },
  };
  for (const [p, d] of Object.entries(seed)) store.write(p, d, {});

  // За столом: занял чек кодом с наклейки; код в базу не попадает.
  const g = await auth.anonymous();
  let r = await commit(g.idToken, [put(`${V}/clients/${g.uid}`, { name: "Аня", phone: "79005550011" })]);
  assert.strictEqual(r.status, 200, r.raw);
  r = await commit(g.idToken, [put(`${V}/sessionClaims/s1`, { uid: g.uid, tableId: "t1", key: "key-on-table-1" })]);
  assert.strictEqual(r.status, 200, r.raw);
  assert.deepStrictEqual(Object.keys(store.raw(`${V}/sessionClaims/s1`)).sort(), ["tableId", "uid"]);
  // Из дома: ни списка, ни кода — чужой счёт не занять.
  const x = await auth.anonymous();
  await commit(x.idToken, [put(`${V}/clients/${x.uid}`, { name: "X", phone: "79990000000" })]);
  r = await request("POST", "/db/query", { token: x.idToken, body: { query: { col: `${V}/sessionClaims` } } });
  assert.strictEqual(r.status, 403);
  r = await request("POST", "/db/get", { token: x.idToken, body: { paths: [`${V}/sessionClaims/s1`] } });
  assert.ok(!r.raw.includes("key-on-table-1"));
  r = await commit(x.idToken, [put(`${V}/sessionClaims/s2`, { uid: x.uid, tableId: "t1" })]);
  assert.strictEqual(r.status, 403);
  ok("код стола с наклейки наружу не отдаётся, чужой счёт не занять");

  // Гость с одного телефона.
  let took = 0;
  for (let i = 0; i < 80; i++) {
    const ref = `${V}/reservations/b${i}`;
    r = await commit(x.idToken, [put(ref, { clientUid: x.uid, status: "new", tableId: `t${i}`, phone: "79990000000", startTime: { __ts: Date.now() + 3600000 * (i + 1) }, durationMinutes: 120, guestsCount: 2 })], "203.0.113.7");
    if (r.status === 200) took++;
  }
  assert.strictEqual(took, LIMITS.create.reservations.user[0][0]);
  assert.strictEqual(r.status, 429);
  let grown = 0;
  for (let i = 0; i < 12; i++) if ((await commit(x.idToken, [{ op: "set", merge: true, path: `users/${x.uid}`, data: { [`f${i}`]: "x".repeat(20000) } }])).status === 200) grown++;
  assert.ok(JSON.stringify(store.raw(`users/${x.uid}`)).length <= LIMITS.grownBytes, `документ гостя вырос до ${JSON.stringify(store.raw(`users/${x.uid}`)).length}`);
  assert.ok(grown >= 2 && grown < 4, `дозаписей принято: ${grown}`);
  ok("гость не занимает все столы и не растит документ");

  // Персонал не ограничен: перенос меню тысячей позиций подряд.
  const kassa = await auth.anonymous();
  store.write(`tenantMembers/ven1_${kassa.uid}`, { tenantId: "ven1", userId: kassa.uid, role: "employee", status: "active" }, {});
  store.write(`${V}/devices/${kassa.uid}`, { status: "active", deviceName: "Касса" }, {});
  for (let i = 0; i < 4; i++) {
    const many = Array.from({ length: 400 }, (_, k) => put(`${V}/menuItems/m${i}_${k}`, { name: `Блюдо ${k}`, price: 100 }));
    assert.strictEqual((await commit(owner.idToken, many, "203.0.113.8")).status, 200);
  }
  for (let i = 0; i < 350; i++) assert.strictEqual((await commit(kassa.idToken, [put(`${V}/auditLog/k${i}`, { type: "x" })], "203.0.113.8")).status, 200);
  ok("персонал и кассы: больше полутора тысяч записей подряд — без отказов");

  // Числа и запросы.
  r = await request("POST", "/db/commit", { token: owner.idToken, raw: `{"writes":[{"op":"set","path":"${V}/menuItems/inf","data":{"name":"A","price":1e999}}]}` });
  assert.strictEqual(r.status, 400);
  assert.strictEqual(store.raw(`${V}/menuItems/inf`), undefined);
  for (const v of ["1e999", -Infinity, "-1e999"]) {
    r = await commit(owner.idToken, [put(`${V}/menuItems/inc`, { price: { __op: "increment", value: v } })]);
    const p = (store.raw(`${V}/menuItems/inc`) || { price: 0 }).price;
    assert.ok(Number.isFinite(p), `прибавка ${v} → ${p}`);
  }
  r = await request("POST", "/db/query", { body: { query: { col: "sessions", group: true } } });
  assert.strictEqual(r.status, 403);
  for (const q of [{ col: `${V}/tables`, where: ["x"] }, { col: `${V}/tables`, where: [["a", "~", 1]] }, { col: `${V}/tables`, orderBy: [5] }]) {
    r = await request("POST", "/db/query", { token: owner.idToken, body: { query: q } });
    assert.strictEqual(r.status, 400, JSON.stringify(q));
  }
  ok("бесконечные числа и битые запросы — отказ 400, без падений");

  // Фото меню: демо — тридцать мегабайт, дальше отказ; оплаченному хватает.
  store.write("tenants/demo9", { name: "Демо", slug: "demo9", status: "active", demo: true }, {});
  store.write(`tenantMembers/demo9_${kassa.uid}`, { tenantId: "demo9", userId: kassa.uid, role: "employee", status: "active" }, {});
  const png = Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), Buffer.alloc(4 * 1048576)]);
  const photo = (tid, id) => new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: `/uploadMenuImage?tenantId=${tid}&folder=items&entityId=${id}`, method: "POST",
      headers: { "Content-Type": "image/png", Authorization: `Bearer ${kassa.idToken}`, "Content-Length": png.length } }, (res) => { res.resume(); res.on("end", () => resolve(res.statusCode)); });
    req.on("error", reject);
    req.end(png);
  });
  const demo = [];
  for (let i = 0; i < 9; i++) demo.push(await photo("demo9", `m${i}`));
  assert.deepStrictEqual(demo, [200, 200, 200, 200, 200, 200, 200, 413, 413]);
  for (let i = 0; i < 9; i++) assert.strictEqual(await photo("ven1", `m${i}`), 200);
  ok("фото меню: у демо и у заведения — своё место");

  // Пробные заведения: пять неоплаченных, шестое — после оплаты или удаления.
  const made = [];
  for (let i = 0; i < 6; i++) {
    r = await request("POST", i % 2 ? "/createChain" : "/createTenant", { token: owner.idToken, body: { name: `Кафе ${i}`, slug: `cafe-test-${i}` } });
    made.push(r.status);
  }
  assert.deepStrictEqual(made, [200, 200, 200, 200, 200, 409]);
  assert.match(r.json.error, /неоплаченных/);
  const two = await Promise.all([1, 2].map(() => request("POST", "/createChain", { token: owner.idToken, body: { name: "Двое", slug: "same-slug" } })));
  assert.ok(two.every((x) => x.status === 409));
  const boss2 = await auth.adminAuth().createUser({ email: "boss2@cafe.ru", password: secret, emailVerified: true });
  const owner2 = await auth.signIn("boss2@cafe.ru", secret);
  const race = await Promise.all([1, 2, 3].map(() => request("POST", "/createTenant", { token: owner2.idToken, body: { name: "Один адрес", slug: "one-slug" } })));
  assert.deepStrictEqual(race.map((x) => x.status).sort(), [200, 409, 409], "один адрес — одному заведению");
  assert.ok(boss2.uid);
  ok("пробные заведения: не больше пяти, один адрес — одному");

  // Приглашение в команду — только хозяину почты.
  await request("POST", "/auth/signup", { body: { email: "manager@cafe.ru", password: secret } });
  r = await request("POST", "/inviteTenantMember", { token: owner.idToken, body: { tenantId: "ven1", email: "manager@cafe.ru", role: "manager" } });
  assert.strictEqual(r.status, 409, r.raw);
  assert.match(r.json.error, /подтвердил/);
  ok("приглашение не уходит тому, кто занял чужую почту");

  // Поток и подписки гостя.
  r = await request("POST", "/db/session", { token: x.idToken, body: {} });
  const sid = r.json.sid;
  const add = Array.from({ length: 200 }, (_, i) => ({ id: `s${i}`, doc: `${V}/tables/t${i}` }));
  r = await request("POST", "/db/listen", { token: x.idToken, body: { sid, inline: true, add } });
  assert.strictEqual(r.json.errors.filter((e) => e.code === "resource-exhausted").length, 200 - LIMITS.subs.guest);
  for (let i = 0; i < 30; i++) await request("POST", "/db/session", { token: x.idToken, body: {} });
  r = await request("POST", "/db/listen", { token: x.idToken, body: { sid, add: [] } });
  assert.strictEqual(r.status, 404, "самый старый сеанс уступил место новым");
  ok("подписки и сеансы гостя — в пределах");

  // Чужое баловство на Wi-Fi заведения: адрес закрыт — касса работает.
  const wifi = "203.0.113.50";
  for (let i = 0; i < 4; i++) await request("GET", "/wp-login.php", { ip: wifi });
  r = await request("POST", "/db/query", { body: { query: { col: `${V}/tables` } }, ip: wifi });
  assert.strictEqual(r.status, 429, "без входа — закрыто");
  r = await commit(kassa.idToken, [put(`${V}/auditLog/wifi`, { type: "x" })], wifi);
  assert.strictEqual(r.status, 200, r.raw);
  r = await request("POST", "/auth/refresh", { body: { refreshToken: kassa.refreshToken }, ip: wifi });
  assert.strictEqual(r.status, 200, "вход кассы продлевается");
  r = await commit("broken.token.x", [put(`${V}/auditLog/wifi2`, { type: "x" })], wifi);
  assert.strictEqual(r.status, 503, "запись без живого входа — «позже», касса её не выбросит");
  assert.strictEqual(r.json.code, "unavailable");
  ok("адрес закрыт щитом — касса со своим входом продолжает работать");

  console.log(`usage-limits: ${n} из ${n} проверок`);
}

files().then(main).then(() => { require("./tools/rm-tmp")(dir); process.exit(0); }, (e) => { console.error(e); process.exit(1); });
