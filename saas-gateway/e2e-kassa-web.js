"use strict";
/**
 * Касса на айфоне целиком: Safari → значок → код приглашения → PIN → зал →
 * заказ → оплата; без интернета; второй телефон с тем же входом; лимит
 * устройств; переставленный значок; обновление.
 *
 *   KASSA_WEB_BUNDLE=<сборка.tgz> node e2e-kassa-web.js [части через запятую] [--shots папка]
 *
 * Части независимы — для скорости их запускают разом на разных STAND_PORT.
 */
const assert = require("assert/strict");
const fs = require("fs");
const path = require("path");
const k = require("./e2e-kassa-stand");
const zlib = require("zlib");
const { pinHash2 } = require("./pin-pepper");

const only = (process.argv[2] || "").startsWith("--") ? [] : (process.argv[2] || "").split(",").filter(Boolean);
const PEPPER = "p".repeat(64);
const shot = async (page, name) => { if (k.shots) await page.screenshot({ path: path.join(k.shots, `${name}.png`) }); };

async function venue(id, { max = 0 } = {}) {
  await k.venue(id, "Кафе Лето");
  const t = `tenants/${id}`;
  await k.ref(`${t}/settings/deviceInvite`).set({ code: "ABCD2345" });
  await k.ref(`${t}/public/features`).set({ maxDevices: max });
  await k.ref(`plans/pro`).set({ name: "Про", maxDevices: max, active: true, priceRub: 1 });
  await k.ref(`pinPeppers/${id}`).set({ pepper: PEPPER, v1Off: true });
  const staff = (name, role, position, pin) => ({ name, role, position, pinHash2: pinHash2(pin, id, PEPPER) });
  await k.ref(`${t}/employees/e1`).set(staff("Анна", "employee", "universal", "1111"));
  await k.ref(`${t}/employees/e2`).set(staff("Борис", "admin", "admin", "2222"));
  for (let i = 1; i <= 3; i++) await k.ref(`${t}/tables/t${i}`).set({ name: `Стол ${i}`, zone: "Зал", seats: 4, status: "free", x: 0.1 + i * 0.12, y: 0.2, maxOpenSessions: 2 });
  await k.ref(`${t}/inventoryItems/coffee`).set({ name: "Кофе", unit: "г", quantity: 1000, costPrice: 1500, active: true, category: "Бар" });
  await k.ref(`${t}/menuCategories/c1`).set({ name: "Напитки", order: 1, kind: "bar" });
  await k.ref(`${t}/menuItems/m1`).set({ name: "Капучино", categoryId: "c1", price: 240, available: true, order: 1, components: [{ inventoryItemId: "coffee", weight: 10, weightUnit: "g" }], recipePortions: 1 });
  return t;
}
async function type(page, re, text) {
  await k.tap(page, re);
  await page.waitForTimeout(150);
  await page.keyboard.type(text, { delay: 8 });
}
async function connect(page, slug, name, { link = false } = {}) {
  await page.goto(k.URL + (link ? `?v=${slug}` : ""));
  await k.ready(page);
  if (link) assert.ok(!(await k.texts(page)).some((x) => /^Код заведения/.test(x)), "код заведения — из ссылки");
  else await type(page, /^Код заведения/, slug);
  await type(page, /^Код приглашения/, "ABCD2345");
  await type(page, /^Название устройства/, name);
  await k.tap(page, /^Присоединить/);
}
async function pin(page, code) {
  await k.wait(page, /^1$/);
  for (const d of code) await k.tap(page, new RegExp(`^${d}$`));
}
async function enter(page, code = "1111", who = /Анна/) {
  await pin(page, code);
  await k.tap(page, who); // «Кто на смене?»
  await k.wait(page, /Стол 1/);
  await page.waitForTimeout(3500); // «Смена открыта» закрывает низ экрана
}
async function openTable(page, n) {
  await k.tap(page, new RegExp(`^Стол ${n}`));
  await k.tap(page, /^Открыть стол/);
  await k.tap(page, /^Начать сеанс/);
  await k.wait(page, /^Добавить/);
}
async function addCoffee(page) {
  await k.tap(page, /^Добавить/);
  await k.tap(page, /^Напитки/);
  await k.tap(page, /^Капучино/);
  await k.tap(page, /^К счёту/);
  await k.wait(page, /^Оплатить/);
}
const devices = async (t) => (await k.rows(`${t}/devices`)).filter((d) => !["removed", "disabled"].includes(d.status));
const until = async (what, job, ms = 12000) => {
  const end = Date.now() + ms;
  for (;;) {
    const v = await job();
    if (v) return v;
    if (Date.now() > end) throw new Error(`не дождались: ${what}`);
    await new Promise((r) => setTimeout(r, 200));
  }
};

const parts = {
  // Открыли в браузере — ничего не подключилось; со значка — ровно одно устройство.
  async path() {
    const t = await venue("cafe1");
    const safari = await k.phone({ installed: false });
    await safari.page.goto(`${k.URL}?v=cafe1`);
    await safari.page.waitForSelector("#boot ol");
    await until("название заведения", () => safari.page.evaluate(() => /Кафе Лето/.test(document.body.innerText)));
    assert.equal(await safari.page.evaluate(() => document.querySelector('link[rel="manifest"]').getAttribute("href")), "manifest.json?v=cafe1");
    await shot(safari.page, "safari");
    await safari.page.waitForTimeout(1500);
    assert.equal(await safari.page.evaluate(() => !!document.querySelector("flutter-view") || !!document.querySelector("script[src*=main]")), false, "в Safari касса не запускается");
    assert.equal((await devices(t)).length, 0);
    assert.equal(await safari.page.evaluate(() => localStorage.length), 0, "и ничего не запоминает");
    await safari.ctx.close();

    const { page, ctx } = await k.phone();
    await connect(page, "cafe1", "Телефон Анны", { link: true });
    await k.wait(page, /^1$/);
    await shot(page, "pin");
    let d = await devices(t);
    assert.deepEqual([d.length, d[0].platform, d[0].model, d[0].deviceName], [1, "web", "iPhone", "Телефон Анны"]);
    await enter(page);
    await shot(page, "hall");
    await openTable(page, 1);
    await addCoffee(page);
    await shot(page, "bill");
    const s = await until("чек на сервере", async () => (await k.rows(`${t}/sessions`)).find((x) => x.orderItems && x.orderItems.length));
    assert.equal(s.orderItems[0].price, 240);
    await k.tap(page, /^Оплатить/);
    await k.wait(page, /^Наличные/);
    await shot(page, "pay");
    await k.tap(page, /^Наличные/);
    await k.tap(page, /^Оплатить/);
    await page.waitForTimeout(1500);
    await shot(page, "paid");
    if ((await k.texts(page)).some((x) => /Без смены/.test(x))) await k.tap(page, /^Открыть/); // смена заведения ещё не открыта
    const closed = await until("оплата", async () => (await k.rows(`${t}/sessions`)).find((x) => x.status === "closed"));
    assert.equal(closed.paymentCash, 240);
    await until("склад списан", async () => (await k.rows(`${t}/inventoryItems`))[0].quantity === 990);

    // Закрыли значок и открыли снова — та же касса, снова PIN.
    await page.close();
    const again = await ctx.newPage();
    again.setDefaultTimeout(30000);
    await again.goto(k.URL);
    await k.ready(again);
    await k.wait(again, /^1$/);
    d = await devices(t);
    assert.equal(d.length, 1, "второй запуск места не занял");
    // Свернули — при возвращении PIN.
    await pin(again, "1111");
    await k.wait(again, /Стол 2/);
    await again.evaluate(() => {
      Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await again.waitForTimeout(600);
    await again.evaluate(() => {
      Object.defineProperty(document, "visibilityState", { value: "visible", configurable: true });
      document.dispatchEvent(new Event("visibilitychange"));
    });
    await k.wait(again, /^1$/);
    await shot(again, "locked");
  },

  // Интернет пропал: касса открывается из памяти, заказ не теряется.
  async offline() {
    const t = await venue("cafe2");
    const { page, ctx } = await k.phone();
    await connect(page, "cafe2", "Телефон");
    await enter(page);
    await openTable(page, 1);
    await page.waitForTimeout(1500);
    k.net(false);
    await addCoffee(page);
    await shot(page, "offline-bill");
    assert.equal((await k.rows(`${t}/sessions`)).some((x) => (x.orderItems || []).length), false);
    await page.waitForTimeout(800);
    await page.close();
    const again = await ctx.newPage();
    again.setDefaultTimeout(30000);
    await again.goto(k.URL);
    await k.ready(again);
    await shot(again, "offline-start");
    // Администратор без связи не входит, официант, который уже входил, — входит.
    await pin(again, "2222");
    await k.wait(again, /Нет интернета/);
    await pin(again, "1111");
    await k.wait(again, /Стол 1/, 20000);
    await shot(again, "offline-hall");
    k.net(true);
    const s = await until("заказ дошёл", async () => (await k.rows(`${t}/sessions`)).find((x) => (x.orderItems || []).length), 40000);
    assert.equal(s.orderItems.length, 1);
    assert.equal(s.orderItems[0].quantity ?? s.orderItems[0].qty, 1);
    assert.equal((await devices(t)).length, 1);
  },

  // Память скопировали на второй телефон — место одно, работает один.
  async copy() {
    const t = await venue("cafe3");
    const a = await k.phone();
    await connect(a.page, "cafe3", "Телефон");
    await enter(a.page);
    const b = await k.phone({ state: await a.ctx.storageState() });
    await b.page.goto(k.URL);
    await k.ready(b.page);
    await k.wait(b.page, /^1$/);
    await k.wait(a.page, /Работать здесь/, 20000);
    await shot(a.page, "replaced");
    assert.equal((await devices(t)).length, 1);
    await a.page.waitForTimeout(4000);
    await k.tap(a.page, /Работать здесь/);
    await k.wait(b.page, /Работать здесь/, 20000);
    // Второе окно на том же телефоне.
    const tab = await a.ctx.newPage();
    tab.setDefaultTimeout(30000);
    await tab.goto(k.URL);
    await k.ready(tab);
    await k.wait(tab, /Открыть здесь/);
    await shot(tab, "second-tab");
  },

  // Мест по тарифу одно: второй айфон не работает, а переставленный — на прежнем месте.
  async limit() {
    const t = await venue("cafe4", { max: 1 });
    const a = await k.phone();
    await connect(a.page, "cafe4", "Телефон Анны");
    await k.wait(a.page, /^1$/);
    await a.ctx.close(); // значок удалили вместе с памятью
    const b = await k.phone();
    await connect(b.page, "cafe4", "Новый");
    await k.wait(b.page, /Да, новый/);
    await shot(b.page, "replace");
    await k.tap(b.page, /Телефон Анны/);
    await k.wait(b.page, /^1$/);
    const d = await devices(t);
    assert.equal(d.length, 1, "место одно");
    await enter(b.page);
    const c = await k.phone();
    await connect(c.page, "cafe4", "Лишний");
    await k.tap(c.page, /Да, новый/);
    await k.wait(c.page, /Лимит устройств|сверх лимита|лимит/i, 20000);
    await shot(c.page, "limit");
    assert.equal((await devices(t)).length, 2, "владелец видит оба и решает, какой убрать");
  },

  // Пять неверных PIN — пауза, и перезапуск её не снимает.
  async pins() {
    await venue("cafe5");
    const { page, ctx } = await k.phone();
    await connect(page, "cafe5", "Телефон");
    for (let i = 0; i < 5; i++) {
      await pin(page, "7777");
      await page.waitForTimeout(500);
    }
    await k.wait(page, /через \d+:\d+|Попробуйте снова/);
    await shot(page, "pin-lock");
    await ctx.clearCookies();
    await page.evaluate(() => { for (const x of Object.keys(localStorage)) if (/pin_guard/.test(x)) localStorage.removeItem(x); });
    await page.reload();
    await k.ready(page);
    await pin(page, "2222");
    await k.wait(page, /Слишком много|через \d+:\d+/);
    await page.waitForTimeout(800);
    assert.ok(!(await k.texts(page)).some((x) => /Управление|Стол 1/.test(x)), "стёрли счётчик в телефоне — сервер помнит");
  },

  // Вышла новая версия: строка «Обновить», данные и вход на месте.
  async update() {
    const next = process.env.KASSA_WEB_NEXT;
    if (!next) return k.say("  (пропущено: нет второй сборки, KASSA_WEB_NEXT)");
    await venue("cafe6");
    const { page } = await k.phone();
    await connect(page, "cafe6", "Телефон");
    await k.wait(page, /^1$/);
    const ver = () => page.evaluate(async () => (await caches.keys()).filter((x) => x.startsWith("zal-kassa-")));
    const was = await ver();
    fs.copyFileSync(next, `${process.env.KASSA_WEB_BUNDLE}.tmp`);
    fs.renameSync(`${process.env.KASSA_WEB_BUNDLE}.tmp`, process.env.KASSA_WEB_BUNDLE);
    const seen = await page.evaluate(async () => {
      await window.zalHost.checkUpdate();
      const r = await navigator.serviceWorker.getRegistration();
      const t = await (await fetch("sw.js", { cache: "reload" })).text();
      return { installing: !!(r && r.installing), waiting: !!(r && r.waiting), controller: !!navigator.serviceWorker.controller, ver: /VERSION = "([^"]+)/.exec(t)?.[1] };
    });
    k.say(`  ${JSON.stringify(seen)}`);
    await k.wait(page, /^Обновить/, 30000);
    await shot(page, "update");
    await Promise.all([page.waitForNavigation(), k.tap(page, /^Обновить/)]);
    await k.ready(page);
    await k.wait(page, /^1$/);
    const now = await until("новая версия", async () => { const v = await ver(); return v.length === 1 && v[0] !== was[0] && v; });
    k.say(`  ${was[0]} → ${now[0]}`);
    return undefined;
  },

  // Меню сотрудника, кухня, вызов гостя со звуком, предчек через кассу заведения.
  async staff() {
    const t = await venue("cafe8");
    await k.ref(`${t}/settings/integrations`).set({ printHub: true });
    const { page } = await k.phone();
    await connect(page, "cafe8", "Телефон");
    await enter(page);
    // Стенд — касса заведения: отметилась и забирает задания печати.
    const jobs = [];
    const beat = () => k.ref(`${t}/printJobs/_hub`).set({ seenAt: Date.now(), hubId: "stand", label: "Касса у бара" });
    await beat();
    const off = k.ref(`${t}/printJobs/_hub`).parent.onSnapshot((q) => q.docs.forEach((d) => {
      if (d.id === "_hub" || !d.data().data) return;
      jobs.push({ bytes: Buffer.from(d.data().data, "base64").length, ...d.data(), data: undefined });
      d.ref.delete();
    }));
    const [part, of] = (process.env.PART || "1/1").split("/").map(Number);
    if (part === 1 && !process.env.FROM8) {
    await openTable(page, 1);
    await addCoffee(page);
    await k.tap(page, /^Предчек/);
    await until("предчек ушёл на кассу заведения", async () => jobs.length > 0).catch(async (e) => { await shot(page, "precheck"); throw new Error(`${e.message}; ${(await k.texts(page)).join(" | ").slice(0, 400)}`); });
    assert.ok(jobs[0].bytes > 500, `пустой предчек: ${JSON.stringify(jobs[0])}`);
    await page.waitForTimeout(1200);
    await shot(page, "precheck");
    // Гость зовёт официанта: карточка и звук.
    const beeps = () => page.evaluate(() => window.zalHost.beeps || 0);
    const was = await beeps();
    await k.ref(`${t}/waiterCalls/w1`).set({ tableId: "t2", tableName: "Стол 2", type: "waiter", status: "new", createdAt: new Date() });
    await until("звук вызова", async () => (await beeps()) > was);
    await shot(page, "call");
    if ((await k.texts(page)).some((x) => /^Назад/.test(x))) await k.tap(page, /^Назад/);
    await k.wait(page, /Стол 2/);
    }
    const names = (process.env.FROM8 ? [] : ["Кухня и бар", "Очередь заказов", "Брони", "Лист ожидания", "X-отчёт", "Касса", "История чеков", "Остатки склада"]).concat(["Ревизия", "Бой посуды", "Журналы и чек-листы", "Полка миксов", "Барная полка", "Кеги на кране", "Вскрытие бутылок", "Обновления"]);
    const bad = [], open = [];
    for (const name of names.filter((_, i) => i % of === part - 1)) {
      const before = k.kassaErrors.length;
      try {
        await k.tap(page, /^Открыть меню/);
        await page.waitForTimeout(500);
        const there = async () => (await k.texts(page)).some((x) => x.startsWith(name));
        for (let i = 0; i < 6 && !(await there()); i++) { await page.mouse.move(120, 420); await page.mouse.wheel(0, 260); await page.waitForTimeout(200); }
        if (!(await there())) { await page.touchscreen.tap(380, 400); await page.waitForTimeout(400); continue; } // у этого заведения выключено
        await k.tap(page, new RegExp(`^${name}`));
        await page.waitForTimeout(1200);
        open.push(name);
        await shot(page, `st-${names.indexOf(name)}`);
        const seen = (await k.texts(page)).join(" | ");
        if (/не загрузил|Ошибка|Exception|Unsupported/i.test(seen)) bad.push(`${name}: ${seen.slice(0, 250)}`);
        for (let i = 0; i < 3 && !(await k.texts(page)).some((x) => /^Открыть меню/.test(x)); i++) {
          const back = (await k.texts(page)).find((x) => /^(Назад|Закрыть|Понятно|Отмена|Позже)/.test(x));
          if (back) await k.tap(page, new RegExp(`^${back.split(/\n/)[0]}`)); else await page.keyboard.press("Escape");
          await page.waitForTimeout(500);
        }
      } catch (e) { bad.push(`${name}: ${e.message.slice(0, 250)}`); break; }
      const errs = k.kassaErrors.slice(before);
      if (errs.length) bad.push(`${name}: ${errs.join("; ").slice(0, 300)}`);
    }
    off();
    k.say(`  открыто: ${open.join(", ")}`);
    assert.deepEqual(bad, []);
  },

  // Оборудование подключено к кассе заведения: терминал, весы, ЕГАИС и печать
  // работают и с айфона. Кассу изображает стенд.
  async gear() {
    const t = await venue("cafe9");
    await k.ref(`${t}/settings/integrations`).set({ kassaPrints: true, terminalProvider: "sber_upos", egaisEnabled: true, utmHost: "192.168.0.5", egaisFsrarId: "030000000001" });
    await k.ref(`${t}/menuItems/m2`).set({ name: "Стейк", categoryId: "c1", price: 3000, byWeight: true, available: true, order: 2 });
    await k.ref(`${t}/egaisBottles/b1`).set({ name: "Водка", status: "writtenOff", writtenOffAt: Date.now(), writeOffReq: "req-9" });
    const { page } = await k.phone();
    await connect(page, "cafe9", "Телефон");
    await enter(page);
    const asked = [], printed = [];
    const gz = (x) => zlib.gzipSync(Buffer.from(x)).toString("base64");
    const utm = {
      "/opt/out": '<?xml version="1.0"?><A><url replyId="req-9">http://localhost:8080/opt/out/Ticket/5</url><ver>2</ver></A>',
      "/opt/out/Ticket/5": "<tc:Ticket><tc:Result><tc:Conclusion>Accepted</tc:Conclusion></tc:Result><tc:OperationResult><tc:OperationName>Confirm</tc:OperationName><tc:OperationResult>Rejected</tc:OperationResult><tc:OperationComment>Марка уже списана</tc:OperationComment></tc:OperationResult></tc:Ticket>",
    };
    const col = (name) => k.ref(`${t}/${name}/_`).parent;
    const off = [col("deviceJobs").onSnapshot((q) => q.docChanges().forEach(async ({ type, doc }) => {
      const d = doc.data();
      if (type !== "added" || d.status !== "new") return;
      asked.push(d.kind === "utm" ? `${d.method} ${d.path}` : `${d.kind} ${d.kop || ""}`.trim());
      await doc.ref.update({ status: "sending", claimAt: Date.now() });
      const result = d.kind === "pay" ? { ok: true, op: "77", bank: "Сбер" } : d.kind === "scale" ? { g: 350, stable: true } : { code: 200, body: gz(utm[d.path] || "<A></A>") };
      await doc.ref.update({ status: "done", result, doneAt: Date.now() });
    })), col("printJobs").onSnapshot((q) => q.docs.forEach((d) => { if (d.data().data) { printed.push(d.data()); d.ref.delete(); } }))];

    await openTable(page, 1);
    await k.tap(page, /^Добавить/);
    await k.tap(page, /^Напитки/);
    await k.tap(page, /^Стейк/);
    await k.tap(page, /^Взять вес/);
    await k.tap(page, /^Добавить 0,350/);
    await k.tap(page, /^К счёту/);
    await k.wait(page, /^Оплатить/);
    await shot(page, "gear-bill");
    await k.tap(page, /^Предчек/);
    await until("предчек без включённой раздачи", async () => printed.length > 0);
    assert.equal(printed[0].web, true);
    await page.waitForTimeout(1500);
    await k.tap(page, /^Оплатить/);
    await k.tap(page, /^Терминал/);
    await k.tap(page, /^Провести/);
    await until("сумма ушла на терминал", async () => asked.some((x) => x.startsWith("pay")));
    await page.waitForTimeout(1500);
    await shot(page, "gear-paid");
    await k.tap(page, /^Оплатить/);
    await page.waitForTimeout(1500);
    if ((await k.texts(page)).some((x) => /Без смены/.test(x))) await k.tap(page, /^Открыть/);
    const s = await until("счёт закрыт", async () => (await k.rows(`${t}/sessions`)).find((x) => x.status === "closed"));
    assert.deepEqual([s.paymentTerminal, asked.filter((x) => x.startsWith("pay"))], [1050, ["pay 105000"]]);

    // Меню → «Вскрытие бутылок»: квитанция ЕГАИС пришла через кассу.
    await k.wait(page, /^Открыть меню/);
    await page.waitForTimeout(3500);
    await k.tap(page, /^Открыть меню/);
    await page.waitForTimeout(500);
    for (let i = 0; i < 8 && !(await k.texts(page)).some((x) => /^Вскрытие бутылок/.test(x)); i++) { await page.mouse.move(120, 420); await page.mouse.wheel(0, 260); await page.waitForTimeout(200); }
    await k.tap(page, /^Вскрытие бутылок/);
    const b = await until("отказ ЕГАИС виден", async () => (await k.rows(`${t}/egaisBottles`)).find((x) => x.rejected));
    assert.equal(b.rejected, "Марка уже списана");
    assert.deepEqual(asked.filter((x) => /opt/.test(x)), ["GET /opt/out", "GET /opt/out/Ticket/5"]);
    await shot(page, "gear-egais");
    await until("задания убраны", async () => (await k.rows(`${t}/deviceJobs`)).length === 0);
    off.forEach((f) => f());
  },

  // Все экраны меню администратора открываются.
  async screens() {
    await venue("cafe7");
    const { page } = await k.phone({ model: "iPhone 13" });
    await connect(page, "cafe7", "Телефон");
    await pin(page, "2222");
    await page.waitForTimeout(2500);
    for (let i = 0; i < 4 && (await k.texts(page)).some((x) => /^(Позже|Анна)$/.test(x)); i++) { await k.tap(page, /^Позже/).catch(() => {}); await page.waitForTimeout(700); }
    await shot(page, "admin");
    // Плитки берём с экрана: появится новый раздел — проверится сам.
    const { width, height } = page.viewportSize();
    const found = new Set();
    const wheel = async (dy) => { await page.mouse.move(width / 2, height / 2); await page.mouse.wheel(0, dy); await page.waitForTimeout(250); };
    for (let i = 0; i < 12; i++) {
      for (const x of await k.texts(page)) if (/\S\s*(\n| \/ )\s*\S/.test(x) && !/^Управление/.test(x)) found.add(x.split(/\n| \/ /)[0].trim());
      await wheel(500);
    }
    for (let i = 0; i < 12; i++) await wheel(-600);
    const all = [...found].filter((x) => x && !/^Выйти|^Обновления/.test(x));
    const [part, of] = (process.env.PART || "1/1").split("/").map(Number);
    const bad = [];
    for (const name of all.filter((x, i) => (process.env.ONLY ? process.env.ONLY.split(",").includes(x) : i % of === part - 1))) {
      const before = k.kassaErrors.length;
      try {
        await k.tap(page, new RegExp(`^${name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}`));
        await page.waitForTimeout(1300);
        await shot(page, `adm-${all.indexOf(name)}`);
        const seen = (await k.texts(page)).join(" | ");
        if (/не загрузил|Ошибка|Exception|Unsupported/i.test(seen)) bad.push(`${name}: ${seen.slice(0, 200)}`);
        if (/КАЖДЫЙ ДЕНЬ/.test(seen)) bad.push(`${name}: не открылся`);
        else if ((await k.texts(page)).some((x) => /^Назад/.test(x))) await k.tap(page, /^Назад/);
        else await page.keyboard.press("Escape");
        await page.waitForTimeout(500);
        await k.wait(page, /^Управление|КАЖДЫЙ ДЕНЬ/, 5000);
      } catch (e) { bad.push(`${name}: ${e.message.slice(0, 160)}`); break; }
      const errs = k.kassaErrors.slice(before);
      if (errs.length) bad.push(`${name}: ${errs.join("; ").slice(0, 300)}`);
    }
    k.say(`  разделов ${all.length}: ${all.map((x, i) => `${i} ${x}`).join(", ")}`);
    assert.deepEqual(bad, []);
    assert.ok(!(await k.texts(page)).some((x) => /Раздача с этого/.test(x)));
  },
};

(async () => {
  let failed = 0;
  for (const [name, job] of Object.entries(parts)) {
    if (only.length && !only.includes(name)) continue;
    const from = k.kassaErrors.length;
    const t0 = Date.now();
    try {
      await job();
      const errs = k.kassaErrors.slice(from).filter((e) => !/Failed to load resource|ERR_|net::/.test(e));
      assert.deepEqual(errs, [], "ошибки страницы");
      k.say(`✓ ${name} (${Math.round((Date.now() - t0) / 1000)} с)`);
    } catch (e) {
      failed++;
      k.net(true);
      k.say(`✗ ${name}: ${e.message}\n${k.kassaErrors.slice(from).join("\n").slice(0, 1200)}`);
    }
  }
  if (k.outside.size) { failed++; k.say(`✗ касса обращалась к чужим адресам: ${[...k.outside].join(", ")}`); }
  await Promise.race([k.close(), new Promise((r) => setTimeout(r, 3000))]);
  process.exit(failed ? 1 : 0);
})();
