"use strict";
/**
 * Веб-версия гостя целиком, в браузере, на настоящих server.js, правилах базы
 * и справочнике ПДн: первый запуск → профиль → стол по QR → заказ → вызов →
 * чаевые → оплата → оценка → код друга → сертификат → очередь → бронь →
 * с собой → новый телефон → вход по ссылке. Потом все экраны на всех
 * размерах и языках, и работа без связи.
 *   NODE_PATH=/opt/node22/lib/node_modules PII_TEST_PG=postgres://postgres@127.0.0.1:5499/postgres \
 *     node e2e-guest-path.js [--shots <папка>]
 */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http"), crypto = require("crypto");
const { spawn, execFileSync } = require("child_process");
const { chromium } = require("playwright");
const { checkDevices } = require("./e2e-devices");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "e2e-guest-"));
const PORT = Number(process.env.STAND_PORT) || 8231, WEB = PORT + 1, PII = PORT + 2;
const TOKEN = crypto.randomBytes(12).toString("hex");
const pg = new URL(process.env.PII_TEST_PG || "postgres://postgres@127.0.0.1:5499/postgres"), PGDB = "pii_e2e_guest";
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "d.sqlite"), AUTH_DB_FILE: path.join(dir, "a.json"),
  SUPPORT_DB_FILE: path.join(dir, "s.json"), PARTNERS_DB_FILE: path.join(dir, "p.json"), BACKUP_DIR: path.join(dir, "b"), REJECTED_DIR: path.join(dir, "r"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, BRANDING_UPLOADS_DIR: path.join(dir, "brand"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  PII_INTERNAL_TOKEN: TOKEN, PII_GATEWAY_URL: `http://127.0.0.1:${PII}/`, TELEGRAM_SECRET_KEY: crypto.randomBytes(24).toString("hex"),
});
const say = console.log.bind(console), serverLog = [];
for (const k of ["log", "warn", "error"]) console[k] = (...a) => serverLog.push(a.map(String).join(" ").slice(0, 300));
const shots = (() => { const i = process.argv.indexOf("--shots"); return i > 0 ? process.argv[i + 1] : ""; })();
if (shots) fs.mkdirSync(shots, { recursive: true });

const psql = (db, args) => execFileSync("psql", ["-q", "-h", pg.hostname, "-p", pg.port, "-U", pg.username, "-d", db, ...args], { stdio: ["ignore", "ignore", "pipe"] });
psql("postgres", ["-c", `drop database if exists ${PGDB}`]);
psql("postgres", ["-c", `create database ${PGDB}`]);
psql(PGDB, ["-f", path.join(__dirname, "..", "pii-gateway", "schema.sql")]);
const piiLog = [];
const pii = spawn("node", ["server.js"], {
  cwd: path.join(__dirname, "..", "pii-gateway"),
  env: { ...process.env, PORT: String(PII), PGHOST: pg.hostname, PGPORT: pg.port, PGUSER: pg.username, PGDATABASE: PGDB, SAAS_INTERNAL_URL: `http://127.0.0.1:${PORT}` },
});
for (const s of [pii.stdout, pii.stderr]) s.on("data", (d) => piiLog.push(String(d).slice(0, 300)));

const server = require("./server.js");
const store = server.localDataStore();
const admin = require("firebase-admin");
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

const SITE = path.join(__dirname, "..", "saas", "guest-web");
const TYPES = {
  ".js": "text/javascript", ".html": "text/html; charset=utf-8", ".css": "text/css", ".png": "image/png", ".webp": "image/webp",
  ".json": "application/json", ".svg": "image/svg+xml", ".webmanifest": "application/manifest+json", ".woff2": "font/woff2",
};
http.createServer((req, res) => {
  const p = decodeURIComponent(req.url.split("?")[0]);
  let f = path.join(SITE, p);
  if (p.endsWith("/")) f += "index.html";
  if (!f.startsWith(SITE) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.statusCode = 404; return res.end(); }
  let b = fs.readFileSync(f);
  if (/\.(js|html)$/.test(f)) {
    b = String(b).replaceAll("https://pii.zalpos.ru/saas", `http://127.0.0.1:${PORT}`).replaceAll("'https://pii.zalpos.ru/'", `'http://127.0.0.1:${PII}/'`);
  }
  res.setHeader("Content-Type", TYPES[path.extname(f)] || "application/octet-stream");
  res.end(b);
}).listen(WEB, "127.0.0.1");

const RU = { a: "а", b: "в", e: "е", k: "к", m: "м", h: "н", o: "о", p: "р", c: "с", t: "т", y: "у", x: "х" };

(async () => {
  const fails = [], errors = [];
  let page, step = "";
  await new Promise((r) => setTimeout(r, 1200));
  const demo = await (await fetch(`http://127.0.0.1:${PORT}/createDemoTenant`, { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" })).json();
  const slug = demo.slug || demo.chainSlug;
  const points = (await store.collection("tenants").get()).docs.filter((d) => String(d.data().slug).startsWith(slug));
  const center = points.find((d) => d.data().slug.endsWith("-center")) || points[0];
  const root = `tenants/${center.id}`, chain = center.data().chainId, loyal = chain ? `chains/${chain}` : root;
  // Почта заведения подключена — у гостя есть поле «Почта для чеков».
  await store.doc(`${root}/meta/venueProfile`).set({ receiptMailReady: true }, { merge: true });
  const ref = (p) => store.doc(p);
  const rows = async (p) => (await store.collection(p).get()).docs.map((d) => ({ id: d.id, ...d.data() }));
  const URL0 = `http://${center.data().slug}.localhost:${WEB}/app/`;
  const browser = await chromium.launch({ args: ["--host-resolver-rules=MAP *.localhost 127.0.0.1"] });

  async function phone(opts = {}) {
    const ctx = await browser.newContext({
      viewport: { width: 390, height: 844 }, locale: "ru-RU", timezoneId: "Europe/Moscow", hasTouch: true, bypassCSP: true,
      permissions: ["clipboard-read", "clipboard-write"], ...opts,
    });
    const p = await ctx.newPage();
    p.setDefaultTimeout(6000);
    p.on("pageerror", (e) => errors.push(`[${step}] ошибка страницы: ${e.message}`));
    p.on("response", (r) => {
      if (r.status() >= 400 && !/favicon|\/listen/.test(r.url())) errors.push(`[${step}] ${r.status()} ${r.request().method()} ${r.url().replace(/^http:\/\/[^/]+/, "").slice(0, 90)}`);
    });
    p.on("console", (m) => { if (m.type() === "error" && !/Failed to load resource/.test(m.text())) errors.push(`[${step}] консоль: ${m.text().slice(0, 200)}`); });
    p.on("dialog", (d) => { errors.push(`[${step}] системное окно: ${d.message()}`); d.accept(); });
    return p;
  }
  const go = async (h, p = page) => { await p.evaluate((x) => { location.hash = x; }, h); await p.waitForTimeout(700); };
  const text = (p = page) => p.evaluate(() => document.body.innerText);
  const until = async (fn, what, ms = 8000) => {
    for (const t0 = Date.now(); Date.now() - t0 < ms;) { const v = await fn(); if (v) return v; await new Promise((r) => setTimeout(r, 150)); }
    throw new Error("не дождались: " + what);
  };
  const seen = (sel, p = page) => p.locator(sel).first().isVisible().catch(() => false);
  // Добавить блюдо; у блюда есть добавки — подтвердить лист.
  const addDish = async (n) => {
    await page.locator("#menu [data-plus], [data-plus]").nth(n).click();
    await page.waitForTimeout(500);
    const ok = page.locator("#modsOk");
    if (await ok.isVisible().catch(() => false)) await ok.click();
    await until(() => seen("#goCheckout, #sendOrder"), "корзина");
  };
  async function it(name, fn) {
    step = name;
    const was = errors.length;
    let bad = "";
    try { await fn(); } catch (e) { bad = String(e.message || e).split("\n")[0]; fails.push(`${name}: ${bad}`); }
    if (page && (shots || bad)) await page.screenshot({ path: path.join(shots || dir, `${name.replace(/[^а-яёa-z0-9]+/gi, "_")}.png`) }).catch(() => {});
    say(`${bad ? "✗" : "✓"} ${name}${bad ? " — " + bad : ""}${errors.length > was ? "  ⚠ " + errors.slice(was).join(" | ").slice(0, 500) : ""}`);
  }

  let uid = "", table;
  const check = "check-e2e";
  await it("первый запуск", async () => {
    page = await phone();
    await page.goto(URL0);
    await until(async () => /бонус/i.test(await text()), "главная");
    const c = await until(async () => (await rows(`${loyal}/clients`)).find((x) => x.shortDeviceId), "профиль в базе");
    uid = c.id;
    if (!c.shortDeviceAt) throw new Error("нет отметки времени у ID устройства");
  });
  await it("профиль — имя, номер, согласие", async () => {
    await go("#/profile");
    await page.fill("#pName", "Дарья");
    await page.fill("#pPhone", "8 (921) 550-18-04");
    await page.fill("#pEmail", "darya@example.ru");
    await page.locator("input[type=checkbox]").first().check();
    await page.click("#pSave");
    await until(async () => (await ref(`${loyal}/clients/${uid}`).get()).data().phoneOnFile, "номер записан в РФ");
    await go("#/"); await go("#/profile");
    await until(async () => /Дарья/.test(await page.inputValue("#pName")), "имя осталось");
    // Под адресом — честно: придёт ли чек, решает почта заведения.
    const hint = (t) => until(async () => (await page.locator("body").innerText()).replace(/\s+/g, " ").includes(t), t);
    const mail = (on) => ref(`${root}/meta/venueProfile`).set({ receiptMailReady: on }, { merge: true });
    await hint("Чек придёт сюда после оплаты. Не пришёл");
    await mail(false); await go("#/"); await go("#/profile");
    await hint("Заведение не шлёт чеки на почту");
    if (shots) { await page.locator("#pSave").scrollIntoViewIfNeeded(); await page.screenshot({ path: path.join(shots, "mail-off-page.png") }); }
    await mail(true); await go("#/"); await go("#/profile");
    await hint("Чек придёт сюда после оплаты");
  });
  await it("код друга — русскими буквами", async () => {
    const other = await phone();
    await other.goto(URL0 + "#/extras");
    const code = await until(async () => ((await other.locator("#xMyCode").innerText().catch(() => "")).match(/[A-Z0-9]+-[A-Z0-9]{4,}/) || [])[0], "код друга");
    await other.context().close();
    await go("#/extras");
    await page.fill("#xRef", code.toLowerCase().replace(/[a-z]/g, (c) => RU[c] || c));
    await page.click("#xRefBtn");
    await until(async () => (await ref(`${loyal}/clients/${uid}`).get()).data().referredBy, "код принят");
  });
  await it("стол по QR", async () => {
    table = (await rows(`${root}/tables`)).find((t) => t.status === "free") || (await rows(`${root}/tables`))[0];
    const items = (await rows(`${root}/menuItems`)).filter((i) => i.available !== false).slice(0, 2);
    await ref(`${root}/sessions/${check}`).set({
      status: "active", tableId: table.id, tableName: table.name, employeeName: "Максим", guests: 2, guestTag: "", discountPercent: 0,
      startTime: T(Date.now() - 1200000), plannedEnd: T(Date.now() + 4200000),
      orderItems: items.map((i, n) => ({ menuItemId: i.id, name: i.name, price: i.price, qty: n + 1, lineId: "l" + n, sent: n + 1 })),
    });
    await ref(`${root}/tables/${table.id}`).set({ status: "occupied", activeSessionIds: [check], openChecks: [{ id: check, label: "Счёт 1" }] }, { merge: true });
    const key = ((await ref(`${root}/tableKeys/${table.id}`).get()).data() || {}).key || "";
    await go("#/t/" + table.id + (key ? "/" + key : ""));
    await until(async () => (await text()).includes(items[0].name), "свой счёт");
  });
  await it("заказ со стола", async () => {
    await page.click("#orderFromTable");
    await page.waitForTimeout(900);
    // Открыли добавки и нажали «Назад» — окно не висит поверх другого экрана.
    await page.locator("[data-plus]").first().click();
    await until(() => seen("#modsOk"), "добавки");
    await page.goBack();
    await page.waitForTimeout(500);
    if (await seen(".modsheet")) throw new Error("окно добавок осталось поверх экрана");
    await go("#/menu");
    await addDish(0);
    await page.click("#sendOrder");
    await until(async () => (await rows(`${root}/guestOrders`)).some((o) => o.sessionId === check), "заказ на кассе");
  });
  await it("вызов официанта", async () => {
    await go("#/table");
    await page.locator("[data-call]").first().click();
    await until(async () => (await rows(`${root}/waiterCalls`)).some((c) => c.sessionId === check), "вызов на кассе");
  });
  await it("чаевые", async () => {
    await ref(`${root}/meta/tipsTeam`).set({ staff: [{ id: "e1", name: "Максим", position: "waiter" }] }, { merge: true });
    await go("#/"); await go("#/table");
    await page.locator("#tipsPanel button, #tipsPanel .chip").filter({ hasText: /%|₽/ }).first().click();
    await page.click("#tipAdd");
    await until(async () => (await rows(`${root}/tips`)).some((c) => c.sessionId === check), "чаевые на кассе");
  });
  await it("счёт закрыт — спасибо и оценка", async () => {
    await ref(`${loyal}/clients/${uid}/visits/${check}`).set({ date: T(Date.now()), tableName: table.name, total: 900, paid: 900, bonusEarned: 27, bonusSpent: 0, items: [{ name: "Чай", qty: 1, price: 900 }] });
    await ref(`${root}/sessions/${check}`).set({ status: "closed", closedAt: T(Date.now()), paymentCash: 900 }, { merge: true });
    await ref(`${loyal}/clients/${uid}`).set({ activeSessionId: "", activeTableId: "", lastVisitId: check, lastVisitAt: T(Date.now()), visits: 1, totalSpent: 900, bonusBalance: 27 }, { merge: true });
    await until(() => seen("[data-star]"), "звёзды");
    // Касса ещё начисляет бонусы, а гость уже ставит звёзды — экран не сбрасывается.
    await page.locator("[data-star]").nth(4).click();
    await page.fill("#reviewText", "Очень вкусно");
    await ref(`${loyal}/clients/${uid}`).set({ bonusBalance: 28 }, { merge: true });
    await page.waitForTimeout(900);
    if ((await page.inputValue("#reviewText")) !== "Очень вкусно") throw new Error("отзыв стёрся");
    await page.click("#sendReview");
    await until(async () => (await rows(`${root}/reviews`)).some((r) => r.clientUid === uid && r.rating === 5), "отзыв в базе");
    await until(async () => !(await seen("[data-star]")), "второй раз не спрашиваем");
  });
  await it("сертификат и очередь", async () => {
    await go("#/extras");
    await ref(`${root}/giftCards/KLB-ABCE-2345`).set({ bonusAmount: 1000, active: true, maxUses: 1, usedCount: 0, createdAt: T(Date.now()), expiresAt: T(Date.now() + 86400000 * 30) });
    await page.fill("#xCard", "KLB-АВСЕ-2345");
    await page.click("#xCardBtn");
    await until(async () => (await rows(`${root}/giftCardClaims`)).some((c) => c.clientUid === uid && c.code === "KLB-ABCE-2345"), "заявка на сертификат");
    await page.locator("#xQueue button").last().click();
    await until(async () => (await rows(`${root}/waitlist`)).some((c) => c.clientUid === uid), "очередь на кассе");
  });
  await it("бронь", async () => {
    await go("#/booking");
    await page.locator("[data-day]").nth(1).click();
    await until(() => seen("[data-slot]"), "свободное время");
    await page.locator("[data-slot]:not(.off)").first().click();
    await page.waitForTimeout(400);
    await page.click("#bSend");
    await until(async () => (await rows(`${root}/reservations`)).some((c) => c.clientUid === uid && c.status === "new"), "бронь на кассе");
  });
  await it("карта зала: пол, который выбрало заведение, и обычный", async () => {
    const tile = () => page.evaluate(() => document.querySelector(".hall-walls pattern image")?.getAttribute("href") || "");
    for (const [set, want] of [["deco", "deco"], ["<нет такого>", "stone"], ["fans", "fans"]]) {
      await ref(`${root}/meta/venueProfile`).set({ hallFloor: set }, { merge: true });
      await page.waitForTimeout(500);
      await go("#/menu");
      await go("#/hall");
      await until(async () => new RegExp(`^hall/${want}-(dark|light)\\.webp$`).test(await tile()), `пол ${want}`);
      const ok = await page.evaluate(async (u) => { const i = new Image(); i.src = u; await i.decode(); return i.naturalWidth; }, await tile());
      if (ok !== (want === "stone" ? 1024 : 1536)) throw new Error(`картинка пола ${want} не открылась`);
    }
  });
  await it("заказ с собой", async () => {
    await go("#/menu");
    await addDish(1);
    await page.click("#goCheckout");
    await page.waitForTimeout(900);
    const pick = page.locator("text=/амовывоз|С собой|аберу/").first();
    if (await pick.count()) await pick.click();
    await page.click("#dSend");
    await until(async () => page.url().includes("#/order/"), "экран заказа", 12000);
    await page.waitForTimeout(1200);
  });
  await it("касса начислила бонусы — видно сразу", async () => {
    await go("#/profile");
    await ref(`${loyal}/clients/${uid}`).set({ bonusBalance: 533 }, { merge: true });
    await until(async () => (await text()).includes("533"), "533 бонуса на экране");
  });
  await it("выход и вход по ссылке", async () => {
    await page.click("#logoutBtn");
    await page.waitForTimeout(900);
    await page.locator("button", { hasText: /опировать/ }).first().click();
    const link = await until(async () => { const t = await page.evaluate(() => navigator.clipboard.readText()); return /#g=/.test(t) && t; }, "ссылка для входа");
    await page.click("#lgGo");
    await until(async () => !(await text()).includes("533"), "новый пустой профиль");
    const p2 = await phone();
    await p2.goto(link);
    await until(async () => (await text(p2)).includes("533"), "вернулись в свой профиль", 12000);
    await page.context().close();
    page = p2;
  });
  await it("связи нет — профиль на месте, вернулась — всё само", async () => {
    await go("#/");
    await page.context().setOffline(true);
    await page.waitForTimeout(2500);
    await go("#/menu"); await go("#/profile");
    if (!/533/.test(await text())) throw new Error("без связи профиль пропал");
    await page.context().setOffline(false);
    await page.waitForTimeout(1500);
    await ref(`${loyal}/clients/${uid}`).set({ bonusBalance: 534 }, { merge: true });
    await until(async () => (await text()).includes("534"), "после связи — новые бонусы", 25000);
  });
  await it("все экраны на всех размерах", async () => {
    const bad = await checkDevices(page, { hashes: ["#/", "#/menu", "#/booking", "#/table", "#/profile", "#/extras", "#/hall", "#/scan"], errors: [], name: "гость", wait: 250 });
    if (bad.length) throw new Error([...new Set(bad)].slice(0, 12).join(" ; "));
  });

  const bad = [...new Set(errors.filter((e) => !/ERR_INTERNET_DISCONNECTED/.test(e)))];
  if (bad.length) say("\nОшибки в браузере:\n" + bad.join("\n"));
  const lines = (l, re) => [...new Set(l.join("\n").split("\n").filter((x) => re.test(x)))].slice(0, 12);
  const pl = lines(piiLog, /error|Error|ошибк|: \d{5} /i);
  if (pl.length) say("\nСправочник:\n" + pl.join("\n"));
  const sl = lines(serverLog, /Error|ошибк|отклонен/i);
  if (sl.length) say("\nСервер:\n" + sl.join("\n"));
  say(fails.length ? `\nне прошло: ${fails.length}\n` + fails.join("\n") : "\nпуть гостя пройден");
  await browser.close();
  pii.kill();
  process.exit(fails.length || bad.length ? 1 : 0);
})().catch((e) => { say(e); pii.kill(); process.exit(1); });
