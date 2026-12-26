"use strict";
// Почта заведения для чеков (venue-mail.js): только российская — и по адресу,
// и по серверу домена; пароль проверяется письмом, хранится шифром и наружу не
// отдаётся; сеть; отключение; отметка для кассы; весь путь чека — настоящим
// письмом в подставной почтовый сервер.
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http"), net = require("net"), crypto = require("crypto");
const rnd = () => crypto.randomBytes(24).toString("hex");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "vmail-"));
const PORT = 8189;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: rnd(),
});
const assert = require("assert/strict");
const admin = require("firebase-admin");
const server = require("./server.js");
const { createVenueMail, mailError, FOREIGN } = require("./venue-mail");
const { createGuestReceipts } = require("./guest-receipt");
const store = server.localDataStore();
const doc = (p) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop());
const get = async (p) => (await doc(p).get()).data();

class HttpError extends Error { constructor(status, m) { super(m); this.status = status; } }
const letters = [], alerts = [];
const appPass = rnd();
let fail = null, clock = Date.now(), caller = "u1";
const mx = { "kafe.ru": ["emx.mail.ru"], "bar.ru": ["aspmx.l.google.com"], "ya-kafe.ru": ["mx.yandex.net."], "host.ru": ["mx1.host.ru"] };
const nodemailer = { createTransport: (o) => ({ close() {}, sendMail: async (m) => { if (fail) throw fail; letters.push({ ...m, o }); } }) };
const only = (uid) => { if (uid !== "u1") throw new HttpError(403, "нет прав"); };
const vm = createVenueMail({
  db: () => store, admin, HttpError, nodemailer, now: () => clock, allowPrivate: true, log: { warn() {} },
  resolveMx: async (d) => { if (!mx[d]) throw new Error("ENODATA"); return mx[d].map((exchange) => ({ exchange })); },
  resolveHost: async () => ({ address: "127.0.0.1" }),
  verifyAuth: async () => ({ uid: caller }), parseJsonBody: async (r) => r.body, sendJson: (res, s, b) => { res.status = s; res.body = b; },
  requireTenantRole: async (_t, uid, roles) => { assert.deepEqual(roles, ["owner", "admin"]); only(uid); },
  requireChainRole: async (_c, uid) => only(uid),
  encrypt: (v) => `enc:${Buffer.from(v).toString("base64")}`, decrypt: (v) => Buffer.from(v.slice(4), "base64").toString(),
  ownerAlert: async (tid, t) => alerts.push(`${tid}: ${t}`),
});
const call = async (body) => { const res = {}; await vm.handle({ body: { tenantId: "m1", ...body } }, res); return res.body; };
const connect = (more = {}) => call({ action: "connect", email: "Chek@Kafe.ru ", password: appPass, accepted: true, ...more });
const no = (p, re, status) => assert.rejects(p, (e) => { assert.match(e.message, re); if (status) assert.equal(e.status, status); return true; });
const denied = () => Object.assign(new Error("x"), { code: "EAUTH", responseCode: 535 });

const tests = [];
const test = (n, f) => tests.push([n, f]);

test("какая почта подходит: своя служба — по адресу и по серверу домена, зарубежная — нет", async () => {
  assert.deepEqual(await Promise.all(["a@mail.ru", "a@bk.ru", "a@yandex.ru", "a@ya.ru", "a@rambler.ru", "a@kafe.ru", "a@ya-kafe.ru", "a@host.ru", "a@gone.ru"].map(vm.providerOf)),
    ["mailru", "mailru", "yandex", "yandex", "rambler", "mailru", "yandex", "", ""]);
  for (const m of ["a@gmail.com", "a@outlook.com", "a@icloud.com", "a@yahoo.com", "a@proton.me", "a@bar.ru"]) await no(vm.providerOf(m), /152-ФЗ/, 400);
  for (const h of ["smtp.gmail.com", "smtp.office365.com", "email-smtp.eu-west-1.amazonaws.com", "smtp.sendgrid.net"]) assert.ok(FOREIGN.test(h), h);
  for (const h of ["smtp.mail.ru", "mx.yandex.net", "smtp.beget.com", "home.ru", "name.me"]) assert.ok(!FOREIGN.test(h), h);
});

test("отказы: без согласия, чужой, зарубежный сервер, чужой порт, неизвестная служба, неверный пароль", async () => {
  await doc("tenants/m1").set({ name: "Веранда", timezone: "Europe/Moscow" });
  await no(connect({ accepted: false }), /Подтвердите/, 400);
  await no(connect({ email: "нет" }), /адрес почты/, 400);
  await no(connect({ email: "a@gmail.com" }), /152-ФЗ/, 400);
  await no(connect({ host: "smtp.gmail.com" }), /152-ФЗ/, 400);
  await no(connect({ host: "smtp.host.ru", port: 25 }), /Порт/, 400);
  await no(connect({ email: "a@host.ru" }), /Выберите службу/, 400);
  await no(connect({ password: "" }), /пароль/, 400);
  await no(connect({ wholeChain: true }), /не в сети/, 400);
  caller = "u2"; await no(connect(), /нет прав/, 403); caller = "u1";
  fail = denied();
  await no(connect({ host: "smtp.host.ru" }), /не приняла пароль/, 422);
  fail = null;
  assert.equal(await get("venueMail/t_m1"), undefined, "неудачное подключение ничего не сохраняет");
  assert.match(mailError({ code: "ETIMEDOUT" }), /не отвечает/);
  assert.match(mailError({ responseCode: 554, response: "554 5.7.1 spam" }), /ящик новый/);
});

test("подключили: проверочное письмо самому себе, пароль — шифром и не наружу, касса видит отметку", async () => {
  const r = await connect({ host: "smtp.host.ru" });
  assert.deepEqual([r.connected, r.email, r.wholeChain, r.broken], [true, "chek@kafe.ru", false, false]);
  assert.ok(!JSON.stringify(r).includes(appPass) && !JSON.stringify(r).includes("enc:"));
  assert.deepEqual([letters.at(-1).to, letters.at(-1).from.address, letters.at(-1).o.auth.pass], ["chek@kafe.ru", "chek@kafe.ru", appPass]);
  const d = await get("venueMail/t_m1");
  assert.ok(d.passwordEnc && !JSON.stringify(d).includes(appPass) && d.acceptedBy === "u1" && d.acceptedAt);
  assert.equal((await get("tenants/m1/meta/venueProfile")).receiptMailReady, true);
  assert.ok(!JSON.stringify(await call({ action: "status" })).includes("enc:"));
});

test("чек уходит с почты заведения; пароль сменили — владельцу одно сообщение; снова работает — отметка снята", async () => {
  await (await vm.mailerFor("m1")).send({ to: "g@mail.ru", fromName: "Веранда", subject: "Счёт", text: "t", html: "h" });
  assert.deepEqual(letters.at(-1).from, { name: "Веранда", address: "chek@kafe.ru" });
  fail = denied();
  for (let i = 0; i < 3; i++) await assert.rejects((await vm.mailerFor("m1")).send({ to: "g@mail.ru" }));
  assert.equal(alerts.length, 1);
  assert.equal((await call({ action: "status" })).broken, true);
  fail = null;
  await (await vm.mailerFor("m1")).send({ to: "g@mail.ru" });
  assert.equal((await call({ action: "status" })).broken, false);
});

test("сеть: один ящик на все точки, свой ящик точки главнее, отключение снимает отметку", async () => {
  await doc("tenants/m1").set({ chainId: "cc", name: "Точка 1" });
  await doc("tenants/m2").set({ chainId: "cc", name: "Точка 2" });
  assert.equal(await vm.mailerFor("m2"), null, "ящик точки — не для соседней");
  assert.equal((await connect({ wholeChain: true, host: "smtp.host.ru" })).wholeChain, true);
  assert.equal(await get("venueMail/t_m1"), undefined);
  assert.deepEqual([(await vm.mailerFor("m1")).key, (await vm.mailerFor("m2")).key], ["c_cc", "c_cc"]);
  assert.equal((await get("tenants/m2/meta/venueProfile")).receiptMailReady, true);
  await connect({ tenantId: "m2", email: "two@mail.ru", host: "smtp.host.ru" });
  assert.equal((await vm.mailerFor("m2")).key, "t_m2");
  await call({ action: "disconnect" });
  assert.deepEqual([await vm.mailerFor("m1"), (await vm.mailerFor("m2")).key], [null, "t_m2"]);
  assert.deepEqual([(await get("tenants/m1/meta/venueProfile")).receiptMailReady, (await get("tenants/m2/meta/venueProfile")).receiptMailReady], [false, true]);
});

test("перебирать чужие пароли через нас нельзя: 10 попыток в час", async () => {
  clock += 2 * 3600000;
  fail = denied();
  for (let i = 0; i < 10; i++) await no(connect({ host: "smtp.host.ru" }), /не приняла/, 422);
  await no(connect({ host: "smtp.host.ru" }), /Слишком много/, 429);
  fail = null;
});

test("настоящее письмо: чек закрытого счёта — в подставной почтовый сервер, вход по паролю заведения", async () => {
  const seen = { auth: "", from: "", to: "", body: "" };
  const smtp = net.createServer((s) => {
    let data = false, buf = "";
    s.on("error", () => {});
    s.write("220 test\r\n");
    s.on("data", (c) => {
      buf += c;
      for (let i; (i = buf.indexOf("\r\n")) >= 0;) {
        const l = buf.slice(0, i); buf = buf.slice(i + 2);
        if (data) { if (l === ".") { data = false; s.write("250 ok\r\n"); } else seen.body += `${l}\n`; continue; }
        if (/^EHLO/i.test(l)) s.write("250-test\r\n250 AUTH PLAIN\r\n");
        else if (/^AUTH PLAIN/i.test(l)) { seen.auth = Buffer.from(l.split(" ")[2], "base64").toString(); s.write("235 ok\r\n"); }
        else if (/^MAIL/i.test(l)) { seen.from = l; s.write("250 ok\r\n"); }
        else if (/^RCPT/i.test(l)) { seen.to = l; s.write("250 ok\r\n"); }
        else if (/^DATA/i.test(l)) { data = true; seen.body = ""; s.write("354 go\r\n"); }
        else if (/^QUIT/i.test(l)) { s.write("221 bye\r\n"); s.end(); }
        else s.write("250 ok\r\n");
      }
    });
  });
  await new Promise((ok) => smtp.listen(0, "127.0.0.1", ok));
  const real = createVenueMail({ db: () => store, admin, HttpError, allowPrivate: true, encrypt: (v) => v, decrypt: (v) => v });
  await doc("tenants/m3").set({ name: "Веранда", timezone: "Europe/Moscow" });
  await doc("venueMail/t_m3").set({ email: "chek@kafe.ru", host: "127.0.0.1", port: smtp.address().port, passwordEnc: appPass });
  await doc("tenants/m3/sessions/s1").set({ status: "closed", closedAt: admin.firestore.Timestamp.now(), tableName: "4", paymentCash: 980, orderItems: [{ name: "Борщ", qty: 2, price: 490 }] });
  await doc("tenants/m3/receiptMails/s1").set({ status: "new", at: admin.firestore.Timestamp.now() });
  const rc = createGuestReceipts({ db: () => store, admin, pii: { lookup: async () => new Map([["session:s1", { extra: { guestContact: "anna@mail.ru" } }]]) }, mailerOf: (t) => real.mailerFor(t) });
  assert.deepEqual(await rc.sweep(), ["sent"]);
  assert.equal(seen.auth, `\0chek@kafe.ru\0${appPass}`);
  assert.ok(seen.from.includes("chek@kafe.ru") && seen.to.includes("anna@mail.ru") && /From: .*<chek@kafe\.ru>/.test(seen.body), seen.body.slice(0, 400));
  smtp.close();
});

test("настоящий сервер: без входа — 401, чужому заведению — 403, зарубежная почта — 400", async () => {
  const req = (p, body, token) => new Promise((ok, bad) => {
    const r = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method: "POST", headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } },
      (res) => { let o = ""; res.on("data", (c) => (o += c)); res.on("end", () => ok({ status: res.statusCode, body: JSON.parse(o || "{}") })); });
    r.on("error", bad);
    r.end(JSON.stringify(body));
  });
  const me = (await req("/auth/signup", { email: "o@test.ru", password: rnd() })).body;
  const uid = me.uid || me.localId || (me.user && me.user.uid);
  for (const [t, role] of [["v1", "owner"], ["v2", ""], ["v3", "employee"]]) {
    await doc(`tenants/${t}`).set({ name: t, status: "active", ownerUid: "x" });
    if (role) await doc(`tenantMembers/${t}_${uid}`).set({ tenantId: t, uid, role, status: "active" });
  }
  assert.equal((await req("/venueMail", { tenantId: "v1", action: "status" })).status, 401);
  assert.equal((await req("/venueMail", { tenantId: "v2", action: "status" }, me.idToken)).status, 403);
  assert.equal((await req("/venueMail", { tenantId: "v3", action: "status" }, me.idToken)).status, 403, "сотруднику — нельзя");
  const own = await req("/venueMail", { tenantId: "v1", action: "status" }, me.idToken);
  assert.deepEqual([own.status, own.body.connected], [200, false]);
  assert.equal((await req("/venueMail", { tenantId: "v1", action: "connect", email: "a@gmail.com", password: rnd(), accepted: true }, me.idToken)).status, 400);
});

(async () => {
  await new Promise((ok) => setTimeout(ok, 300));
  for (const [n, f] of tests) { await f(); console.log("✓", n); }
  console.log(`venue-mail: ${tests.length} из ${tests.length}`);
  fs.rmSync(dir, { recursive: true, force: true });
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
