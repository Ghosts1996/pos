"use strict";
// Запуск: NODE_PATH=/opt/node22/lib/node_modules node e2e-guest-xss.js (нужен Playwright).
// Веб-версия гостя против вредоносных данных заведения: XSS в названиях,
// ленте, меню, столах, ссылках на картинки. Стенд: настоящий server.js +
// статика веб-гостя с тем же адресом сервера.
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const GW = __dirname, APP = path.join(__dirname, "..", "saas", "guest-web", "app");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "xss-"));
Object.assign(process.env, {
  PORT: "8131", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "d.sqlite"), SUPPORT_DB_FILE: path.join(dir, "s.json"),
  AUTH_DB_FILE: path.join(dir, "a.json"), BACKUP_DIR: path.join(dir, "b"), DATA_AUTO_MIGRATE: "0", REJECTED_DIR: path.join(dir, "r"), GITHUB_PAT: "",
  TOBACCO_STATE_DIR: dir, TELEGRAM_SECRET_KEY: "xss-secret-key-0123456789abcdef0123", PII_GATEWAY_URL: "http://127.0.0.1:8141/",
});
const server = require(GW + "/server.js");
const admin = require(GW + "/node_modules/firebase-admin");
const { chromium } = require("playwright");
const store = server.localDataStore();
const set = (p, d) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).set(d);
const X = (tag) => `"><img src=x onerror="window.__pwn='${tag}'"><script>window.__pwn='${tag}s'</script><svg onload="window.__pwn='${tag}v'">'`;
// Заглушка справочника ПДн.
http.createServer((req, res) => {
  let b = "";
  req.on("data", (c) => (b += c));
  req.on("end", () => {
    res.writeHead(200, { "Content-Type": "application/json", "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "*" });
    res.end(JSON.stringify({ ok: true, id: "x", receipt: "r" }));
  });
}).listen(8141);
// Статика веб-гостя + прокси на сервер.
http.createServer((req, res) => {
  const u = new URL(req.url, "http://x");
  if (u.pathname.startsWith("/saas/") || u.pathname.startsWith("/pii/")) {
    const target = u.pathname.startsWith("/pii/") ? { port: 8141, path: u.pathname.slice(4) + u.search } : { port: 8131, path: u.pathname.slice(5) + u.search };
    const p = http.request({ hostname: "127.0.0.1", port: target.port, path: target.path, method: req.method, headers: { ...req.headers, "x-real-ip": "127.0.0.1" } }, (pr) => {
      res.writeHead(pr.statusCode, pr.headers);
      pr.pipe(res);
    });
    req.pipe(p);
    return;
  }
  let f = path.join(APP, decodeURIComponent(u.pathname.replace(/^\/app\/?/, "/")));
  if (u.pathname === "/app/" || u.pathname === "/app") f = path.join(APP, "index.html");
  if (!f.startsWith(APP) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end(); }
  let body = fs.readFileSync(f);
  if (/\.(js|html)$/.test(f)) {
    body = String(body)
      .replace(/https:\/\/pii\.zalpos\.ru\/saas/g, `http://${req.headers.host}/saas`)
      .replace(/https:\/\/pii\.zalpos\.ru\//g, `http://${req.headers.host}/pii/`)
      .replace(/connect-src 'self'/, "connect-src 'self' http://*.localhost:8140");
  }
  const type = { ".js": "text/javascript", ".html": "text/html", ".css": "text/css", ".png": "image/png", ".webp": "image/webp", ".webmanifest": "application/manifest+json" }[path.extname(f)] || "application/octet-stream";
  res.writeHead(200, { "Content-Type": type });
  res.end(body);
}).listen(8140);

(async () => {
  await new Promise((r) => setTimeout(r, 500));
  const now = Date.now();
  const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
  await set("tenants/tx", { name: X("tname"), slug: "xss", status: "active", ownerUserId: "own1", planId: "pro", timezone: "Europe/Moscow", createdAt: T(now) });
  await set("subscriptions/tx", { status: "active", currentPeriodEnd: T(now + 30 * 86400000), planId: "pro" });
  await set("tenants/tx/public/features", { guestApp: true });
  await set("tenants/tx/meta/venueProfile", {
    name: X("vname"), address: X("addr"), deliveryEnabled: true, bookingEnabled: true, phone: X("phone"),
    workingHours: {}, referralEnabled: true, reviewLinks: { yandex: "javascript:alert(1)", gis: X("gis") }, about: X("about"),
  });
  await set("tenants/tx/meta/branding", { appName: X("app"), primaryColor: "red;background:url(javascript:alert(1))", logoUrl: "javascript:alert(1)" });
  await set("tenants/tx/menuCategories/c1", { name: X("cat"), order: 1, imageUrl: "javascript:alert(1)" });
  await set("tenants/tx/menuItems/m1", {
    name: X("item"), description: X("desc"), price: 100, available: true, categoryId: "c1", imageUrl: `x" onerror="window.__pwn='img'`,
    modifierGroups: [{ name: X("grp"), min: 0, max: 2, options: [{ name: X("opt"), price: 10 }] }],
  });
  await set("tenants/tx/stories/s1", {
    title: X("st"), text: X("stt") + " https://a.ru/\"onmouseover=\"window.__pwn='lnk'", imageUrl: "https://x.ru/a.jpg\" onerror=\"window.__pwn='simg'",
    action: "menu", actionLabel: X("cta"), published: true, order: 0, createdAt: T(now),
  });
  await set("tenants/tx/stories/s2", { title: "Без фото", text: "Подпишитесь на [наш канал](https://t.me/k_l) и [зло](javascript:alert(1)) [x\"onmouseover=\"window.__pwn='md'](https://a.ru/\"onmouseover=\"window.__pwn='md2')\nИтоги — 5 декабря.", imageUrl: "javascript:alert(1)", action: "booking", actionLabel: "Бронь", published: true, order: 1, createdAt: T(now) });
  await set("tenants/tx/tables/t1", { name: X("table"), zone: X("zone"), seats: 4, status: "free", x: 100, y: 100, maxOpenSessions: 2 });
  const ALL = [1, 2, 3, 4, 5, 6, 7];
  await set("tenants/tx/happyHours/h1", { title: X("happy"), weekdays: ALL, fromMinutes: 0, toMinutes: 1440, discountPercent: 20, categoryIds: ["c1"], active: true, confirmed: true });
  await set("tenants/tx/happyHours/h2", { title: "Старая", weekdays: ALL, fromMinutes: 0, toMinutes: 1440, discountPercent: 70, categoryIds: [], active: true });
  await set("tenants/tx/settings/loyalty", { birthdayBonus: 300 });
  await set("tenants/tx/settings/serviceCharge", { enabled: true, percent: 10, title: X("svc") });

  const browser = await chromium.launch({ args: ["--host-resolver-rules=MAP *.localhost 127.0.0.1"] });
  const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
  const errors = [];
  page.on("dialog", (d) => { errors.push("DIALOG " + d.message()); d.dismiss(); });
  page.on("pageerror", (e) => errors.push("PAGEERROR " + e.message));
  page.on("console", (m) => { if (m.type() === "error") errors.push("CONSOLE " + m.text().slice(0, 160)); });
  // «На главный экран»: название заведения — с первой секунды, пока app.js ещё не загрузился.
  for (const [ua, dev] of [["iPhone", "iPhone 13"], ["Android", "Pixel 5"]]) {
    const c2 = await browser.newContext({ ...require("playwright").devices[dev] });
    const p2 = await c2.newPage();
    await p2.route("**/app.js*", (r) => r.abort());
    await p2.goto("http://xss.localhost:8140/app/", { waitUntil: "domcontentloaded" });
    await p2.waitForTimeout(900);
    const h = await p2.evaluate(async () => {
      const m = document.querySelector('link[rel="manifest"]').href;
      return { title: document.title, apple: document.querySelector('meta[name="apple-mobile-web-app-title"]').content, man: (await (await fetch(m)).json()).name };
    });
    if (!h.title.includes("tname") || !h.man.includes("tname") || /Гость|кабинет|^Меню$/.test(h.apple)) errors.push(`НАЗВАНИЕ НА ГЛАВНОМ ЭКРАНЕ ${ua} ${JSON.stringify(h)}`);
    await c2.close();
  }
  await page.goto("http://xss.localhost:8140/app/", { waitUntil: "domcontentloaded" });
  await page.waitForTimeout(5000);
  for (const h of ["#/", "#/menu", "#/booking", "#/profile", "#/table", "#/delivery", "#/"]) {
    await page.evaluate((x) => { location.hash = x; }, h);
    await page.waitForTimeout(2500);
    for (const sel of [".story", ".menu-item", ".card", ".chip", "a"]) {
      const els = await page.$$(sel);
      for (const el of els.slice(0, 4)) { try { await el.hover({ timeout: 500 }); } catch (_) {} }
    }
  }
    // Афиша: нажатие на карточку — карточка целиком, слово-ссылка, кнопка.
  await page.evaluate(() => { location.hash = "#/"; });
  await page.waitForTimeout(2500);
  await page.click('.story[data-story="1"] .story-title');
  await page.waitForSelector(".story-sheet", { timeout: 5000 });
  const sheet = await page.evaluate(() => {
    const el = document.querySelector(".story-sheet");
    const a = el.querySelector('a[href="https://t.me/k_l"]');
    return { text: el.innerText, link: a ? a.textContent : null, js: !!el.querySelector('a[href^="javascript"]') };
  });
  for (const a of await page.$$(".story-sheet a")) { try { await a.hover({ timeout: 500 }); } catch (_) {} }
  if (sheet.link !== "наш канал" || !/Итоги.{1,3}5.декабря/.test(sheet.text) || sheet.js) errors.push("АФИША " + JSON.stringify(sheet));
  await page.click(".story-sheet [data-go]");
  await page.waitForTimeout(800);
  if (!/#\/booking/.test(page.url())) errors.push("АФИША: кнопка не ведёт на бронь " + page.url());

  // Счастливые часы: гостю не за столом — обычная цена, за столом — со скидкой,
  // акция прежней версии (без подтверждения) не действует.
  await page.evaluate(() => { location.hash = "#/menu"; });
  await page.waitForTimeout(1500);
  const open = async () => { await page.click("[data-cat]"); await page.waitForSelector(".mcard .mprice"); return (await page.innerText(".mcard .mprice")).replace(/\s+/g, " "); };
  const outside = await open();
  const guests = await store.collection("tenants/tx/clients").get();
  await store.collection("tenants/tx/sessions").doc("s1").set({ status: "active", tableId: "t1", tableName: "1", startTime: T(now), orderItems: [] });
  for (const d of guests.docs) await d.ref.update({ activeSessionId: "s1", activeTenantId: "tx" });
  await page.waitForTimeout(1500);
  await page.evaluate(() => { location.hash = "#/"; });
  await page.waitForTimeout(800);
  await page.evaluate(() => { location.hash = "#/menu"; });
  await page.waitForTimeout(1500);
  const inside = await open();
  // «Завтраки» вне часов: раздел виден с часами, кнопки «+» нет.
  await store.collection("tenants/tx/menuCategories").doc("c1").update({ serve: { from: (new Date().getHours() * 60 + 120) % 1440, to: (new Date().getHours() * 60 + 240) % 1440, days: ALL } });
  await page.waitForTimeout(1200);
  const off = (await page.innerText(".mcard .mfoot")).replace(/\s+/g, " ");
  if (!/Подаём \d\d:00–\d\d:00/.test(off) || await page.$(".mcard [data-plus]")) errors.push("ЧАСЫ РАЗДЕЛА " + off);
  const note = (await page.innerText("#happyNote")).replace(/\s+/g, " ");
  if (process.env.SHOT) await page.screenshot({ path: process.env.SHOT });
  if (!/^100 ₽$/.test(outside) || !/^100 ₽ 80 ₽$/.test(inside) || !/до 24:00: −20 %/.test(note)) errors.push(`СЧАСТЛИВЫЕ ЧАСЫ ${JSON.stringify([outside, inside, note])}`);

  // Сроки бонусов и поздравление именинника.
  const soon = T(now + 5 * 86400000), dd = new Date(now + 5 * 86400000);
  const ruDay = [dd.getDate(), dd.getMonth() + 1].map((x) => String(x).padStart(2, "0")).join(".") + "." + dd.getFullYear();
  for (const d of (await store.collection("tenants/tx/clients").get()).docs) {
    await d.ref.update({ bonusBalance: 300, bonusBurnAt: soon, birthdayGift: { amount: 300, at: T(now), until: soon },
      promo: { id: "birthday-gift-2026", title: "С наступающим днём рождения!", text: "Поздравляем и дарим вам бонусы.", bonus: 300, until: soon } });
  }
  await page.evaluate(() => { location.hash = "#/"; });
  await page.waitForTimeout(1200);
  const homeText = await page.evaluate(() => document.body.innerText);
  if (process.env.SHOT_HOME) await page.screenshot({ path: process.env.SHOT_HOME });
  for (const x of ["С наступающим днём рождения!", `Подарок ко дню рождения действует до ${ruDay}`, `Бонусы сгорят ${ruDay}`]) {
    if (!homeText.replace(/\u00a0/g, " ").includes(x)) errors.push("НЕТ НА ГЛАВНОЙ: " + x);
  }

  // День рождения: заведение дарит бонусы — гость вписывает дату, один раз.
  await page.evaluate(() => { location.hash = "#/profile"; });
  await page.waitForSelector("#bdSave");
  for (const c of await page.$$("[data-consent]")) await c.check();
  await page.fill("#pName", "Анна");
  await page.click("#pSave");
  await page.waitForTimeout(1200);
  if (process.env.SHOT_BD) { await page.$eval("#bdCard", (e) => e.scrollIntoView({ block: "center" })); await page.screenshot({ path: process.env.SHOT_BD }); }
  await page.selectOption("#bdDay", "31");
  await page.selectOption("#bdMonth", "4");
  await page.click("#bdSave");
  await page.waitForTimeout(300);
  await page.selectOption("#bdDay", "7");
  await page.click("#bdSave");
  await page.waitForTimeout(1500);
  const me = (await store.collection("tenants/tx/clients").get()).docs[0].data();
  const shown = await page.evaluate(() => document.body.innerText);
  if (me.birthdayDay !== 7 || me.birthdayMonth !== 4 || !/День рождения: 07\.04/.test(shown) || await page.$("#bdSave")) {
    errors.push(`ДЕНЬ РОЖДЕНИЯ ${JSON.stringify([me.birthdayDay, me.birthdayMonth, /07\.04/.test(shown)])}`);
  }

  // Карта зала: та же мебель, что на кассе; палец двигает, стол нажимается, замок держит вид.
  const HT = [["h1", "Стол 1", "circle", 0, 2, 0.05, 0.05, 1], ["h2", "Стол 2", "square", 0, 4, 0.22, 0.05], ["h3", "Стол 3", "long", 0, 6, 0.44, 0.05, 1],
    ["h4", "Стол 4", "oval", 0, 8, 0.78, 0.05], ["h5", "Барная стойка", "bar", 0, 5, 0.05, 0.42], ["h6", "VIP", "corner", 1, 8, 0.52, 0.45, 1],
    ["h7", "Стол 7", "corner", 3, 6, 0.86, 0.45], ["h8", "Стол 8", "bar", 1, 4, 0.05, 0.75], ["h9", "Стол 9", "long", 1, 6, 0.26, 0.75]];
  for (const [id, name, shape, rotation, seats, x, y, busy] of HT) await set(`tenants/tx/tables/${id}`, { name, shape, rotation, seats, x, y, zone: "Зал", status: busy ? "occupied" : "free", activeSessionIds: busy ? ["q"] : [], ...(busy ? { busyUntil: T(now + 3600000) } : {}), maxOpenSessions: 2 });
  await set("tenants/tx/hallLabels/l1", { zone: "Зал", text: "Вход", x: 470, y: 760 });
  await set("tenants/tx/hallLabels/l2", { zone: "Зал", text: "Дверь", x: 760, y: 760, kind: "door", shape: "double", angle: 0, mirror: false, w: 13, len: 130 });
  await set("tenants/tx/hallLabels/l3", { zone: "Зал", text: "2 этаж", x: 850, y: 300, kind: "stairs", shape: "path", angle: 0, mirror: false, w: 78, len: 156, points: [-90, 200, -90, 0, 60, 0, 60, -170] });
  await set("tenants/tx/hallLabels/l4", { zone: "Зал", text: X("fix"), x: 560, y: 560, kind: "stairs", shape: X("fix"), angle: X("fix"), mirror: X("fix"), w: X("fix"), len: X("fix"), points: [X("fix"), 1, 2] });
  // Стены двумя кусками с проёмом двери: пол — внутри них.
  await set("tenants/tx/hallWalls/w1", { zone: "Зал", points: [420, 760, 14, 760, 14, 14, 1010, 14], closed: false });
  await set("tenants/tx/hallWalls/w2", { zone: "Зал", points: [1010, 14, 1010, 760, 520, 760], closed: false });
  const hallShot = async (n) => { if (process.env.SHOTS_HALL) await page.screenshot({ path: `${process.env.SHOTS_HALL}/${n}.png` }); };
  const view = () => page.$eval(".hall-field", (e) => e.style.transform);
  await page.evaluate(() => { location.hash = "#/hall"; });
  await page.waitForSelector('[data-zone="Зал"]'); await page.click('[data-zone="Зал"]'); await page.waitForTimeout(500);
  const drawn = await page.evaluate(() => ({ tables: document.querySelectorAll(".ht").length, seats: document.querySelectorAll(".ha-seat").length, sofas: document.querySelectorAll(".ha-shine").length, busy: document.querySelectorAll(".ht.busy").length, text: document.querySelector("#hall").innerText }));
  if (drawn.tables !== 9 || drawn.sofas < 10 || drawn.busy !== 3 || drawn.seats < 30 || !/Вход/.test(await page.innerHTML("#hall"))) errors.push("КАРТА ЗАЛА " + JSON.stringify(drawn));
  await hallShot("phone");
  const box = await page.$eval("#hall", (e) => { const r = e.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; });
  const was = await view();
  await page.mouse.move(box.x, box.y); await page.mouse.down(); await page.mouse.move(box.x - 90, box.y - 10, { steps: 4 }); await page.mouse.up();
  const pulled = await view();
  if (pulled === was) errors.push("КАРТА: палец не двигает");
  await page.click('[data-z="in"]'); const near = await view();
  await page.click(".hall-lock"); await page.mouse.move(box.x, box.y); await page.mouse.down(); await page.mouse.move(box.x + 60, box.y, { steps: 3 }); await page.mouse.up(); await page.mouse.wheel(0, 200);
  if (near === pulled || await view() !== near) errors.push("КАРТА: замок не держит вид");
  await page.evaluate(() => { location.hash = "#/"; }); await page.waitForTimeout(400); await page.evaluate(() => { location.hash = "#/hall"; });
  await page.waitForSelector('[data-zone="Зал"]'); await page.click('[data-zone="Зал"]'); await page.waitForTimeout(400);
  if (Math.abs(parseFloat((await view()).split("(")[1]) - parseFloat(near.split("(")[1])) > 1) errors.push("КАРТА: закреплённый вид забыт");
  await page.click(".hall-lock"); await page.click('[data-z="fit"]');
  for (const [n, w, h, brand] of [["tablet-green", 1024, 768, { backgroundColor: "#0E1F1A", textColor: "#F1EFE6", primaryColor: "#C9A227" }], ["pc-light", 1440, 900, { backgroundColor: "#FAF7F2", textColor: "#2A211A", primaryColor: "#A8743A" }], ["phone-blue", 390, 844, { backgroundColor: "#F4F7FB", textColor: "#14233A", primaryColor: "#1F6FEB" }]]) {
    await page.setViewportSize({ width: w, height: h }); await page.evaluate((b) => window.applyBrandPalette(b), brand); await page.waitForTimeout(400);
    const out = await page.evaluate(() => { const b = document.querySelector("#hall").getBoundingClientRect(); return [...document.querySelectorAll(".ht")].filter((e) => { const r = e.getBoundingClientRect(); return r.left < b.left - 2 || r.right > b.right + 2 || r.top < b.top - 2 || r.bottom > b.bottom + 2; }).length; });
    if (w >= 700 && out) errors.push(`КАРТА ${n}: ${out} столов за краем`);
    await hallShot(n);
  }
  // Бронь: нажатие выбирает стол, сдвиг пальцем — нет, занятый объясняет почему.
  await page.setViewportSize({ width: 390, height: 844 }); await page.evaluate(() => window.applyBrandPalette({}));
  await page.evaluate(() => { location.hash = "#/booking"; }); await page.waitForTimeout(1500);
  await page.evaluate(() => { location.hash = "#/hall/pick"; });
  await page.waitForSelector('[data-zone="Зал"]'); await page.click('[data-zone="Зал"]'); await page.waitForTimeout(500);
  await hallShot("pick");
  const spot = await page.$eval('.ht.pick', (e) => { const r = e.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; });
  await page.mouse.move(spot.x, spot.y); await page.mouse.down(); await page.mouse.move(spot.x + 40, spot.y + 5, { steps: 4 }); await page.mouse.up(); await page.waitForTimeout(200);
  if (!/hall\/pick/.test(page.url())) errors.push("КАРТА: сдвиг выбрал стол");
  await page.click(".ht.pick"); await page.waitForTimeout(600);
  if (!/#\/booking/.test(page.url())) errors.push("КАРТА: стол не выбирается " + page.url());

  // Все телефоны и планшеты: вбок не вылезает, часы и полоска снизу ничего не закрывают.
  await require("./e2e-devices.js").checkDevices(page, { hashes: ["#/", "#/menu", "#/booking", "#/table", "#/profile"], errors, name: "гость", shots: process.env.SHOTS });

  const pwn = await page.evaluate(() => window.__pwn || null);
  const text = (await page.evaluate(() => document.body.innerText)).slice(0, 500);
  const bad = errors.filter((e) => !/favicon/.test(e));
  console.log(pwn || bad.length ? `e2e-guest-xss: ПРОВАЛ — ${pwn ? "выполнился чужой код " + pwn : ""} ${bad.join(" | ")}` : "e2e-guest-xss: чужой код не выполнился, ошибок нет");
  await browser.close();
  process.exit(pwn || bad.length ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
