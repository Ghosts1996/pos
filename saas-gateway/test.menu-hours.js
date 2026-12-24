"use strict";
// Меню по времени суток (menu-hours.js) и часовой пояс заведения (venue-tz.js).
const assert = require("assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { parseServe, serveOf, servedAt, serveLabel } = require("./menu-hours");
const { priceItems } = require("./guest-delivery");
const { syncTimezones } = require("./venue-tz");

const at = (wd, h, min = 0) => ({ wd, h, min });
const morning = { from: 480, to: 720, days: [1, 2, 3, 4, 5] };
const night = { from: 22 * 60, to: 120, days: [5] };

// Часы и дни; ночь — день, когда окно началось; испорченное поле меню не прячет.
assert.equal(servedAt(morning, at(1, 8)), true);
assert.equal(servedAt(morning, at(1, 7, 59)), false);
assert.equal(servedAt(morning, at(1, 12)), false);
assert.equal(servedAt(morning, at(6, 9)), false);
assert.equal(servedAt(night, at(6, 1)), true, "час ночи субботы — ещё пятница");
assert.equal(servedAt(night, at(5, 1)), false);
assert.equal(servedAt({ ...night, days: [7] }, at(1, 1)), true, "ночь с воскресенья");
for (const bad of [null, 5, {}, { from: 1, to: 1, days: [1] }, { from: "8", to: 12, days: [1] }, { from: 1, to: 2, days: [] }, { from: 1, to: 2, days: ["x"] }]) assert.equal(parseServe(bad), null);
assert.equal(serveLabel(morning), "08:00–12:00, Пн–Пт");
assert.equal(serveLabel({ from: 0, to: 1440, days: [1, 2, 3, 4, 5, 6, 7] }), "00:00–00:00");
const cats = { b: { name: "Завтраки", serve: morning }, k: { name: "Каши", parentId: "b" }, own: { name: "Поздние", parentId: "b", serve: { from: 600, to: 900, days: [1] } }, d: { name: "Супы" } };
assert.deepEqual(serveOf("k", cats), morning, "подкатегория — по часам раздела");
assert.equal(serveOf("own", cats).to, 900);
assert.equal(serveOf("d", cats), null);
assert.equal(serveOf("нет", cats), null);

// Заказ: вне часов — понятный отказ, без времени (агрегатор уже взял деньги) — принимаем.
const menu = { kasha: { name: "Каша", price: 200, categoryId: "k" }, soup: { name: "Суп", price: 300, categoryId: "d" } };
const lines = [{ menuItemId: "kasha", qty: 1 }, { menuItemId: "soup", qty: 1 }];
assert.throws(() => priceItems(lines, menu, cats, null, at(1, 15)), /«Каша» подают 08:00–12:00, Пн–Пт/);
assert.equal(priceItems(lines, menu, cats, null, at(1, 9)).items.length, 2);
assert.equal(priceItems(lines, menu, cats).items.length, 2);

(async () => {
  // Пояс: выбран в кабинете (settings/general), а модули читают документ заведения.
  process.env.DATA_DB_FILE = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "tz-")), "d.sqlite");
  {
    Object.assign(process.env, { PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", TELEGRAM_SECRET_KEY: "k".repeat(40),
      AUTH_DB_FILE: path.join(path.dirname(process.env.DATA_DB_FILE), "a.json"), SUPPORT_DB_FILE: path.join(path.dirname(process.env.DATA_DB_FILE), "s.json"), BACKUP_DIR: path.join(path.dirname(process.env.DATA_DB_FILE), "b") });

  }
  const store = require("./server.js").localDataStore();
  const put = (id, t, tz) => Promise.all([store.doc(`tenants/${id}`).set(t), tz === undefined ? null : store.doc(`tenants/${id}/settings/general`).set({ timezone: tz })]);
  await put("ekb", { name: "Урал", status: "active", timezone: "Europe/Moscow" }, "Asia/Yekaterinburg");
  await put("msk", { name: "Москва", status: "active", timezone: "Europe/Moscow" });
  await put("bad", { name: "Опечатка", status: "active", timezone: "Europe/Moscow" }, "Марс/База");
  await put("del", { name: "Нет", status: "deleted", timezone: "Europe/Moscow" }, "Asia/Omsk");
  assert.equal(await syncTimezones(() => store), 1);
  const tz = async (id) => (await store.doc(`tenants/${id}`).get()).data().timezone;
  assert.deepEqual([await tz("ekb"), await tz("msk"), await tz("bad"), await tz("del")], ["Asia/Yekaterinburg", "Europe/Moscow", "Europe/Moscow", "Europe/Moscow"]);
  assert.equal((await store.doc("tenants/ekb").get()).data().name, "Урал", "остальное не тронуто");
  assert.equal(await syncTimezones(() => store), 0, "второй раз ничего не пишет");
  console.log("menu-hours: все проверки прошли");
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
