"use strict";
/** Кабинет · «Склад» → «Журнал поступлений» в браузере: найти приход, исправить
 *  строку, сменить поставщика, отменить накладную.
 *  node e2e-receipts-cabinet.js [--shots папка] */
const assert = require("assert/strict");
const { startStand } = require("./e2e-stock-stand");

(async () => {
  const { I, open, shot, noSide, lastToast, answer, errors, stop } = await startStand(async ({ I, M, ago }) => {
    const item = (name, unit, quantity, costPrice) => ({ name, unit, quantity, costPrice, category: "", active: true, minQuantity: 0 });
    await I.doc("water").set(item("Вода 0,5 л", "pcs", 60, 25));
    await I.doc("beef").set(item("Говядина", "g", 5000, 700));
    await I.doc("lemon").set(item("Лимон", "kg", 1, 200));
    const at = ago(90);
    const line = (itemId, itemName, unit, delta, resultingQty, unitCost, prevCost, extra) => ({ itemId, itemName, unit, type: "receipt", delta, resultingQty, unitCost, prevCost, createdAt: at, ...extra });
    const n15 = { invoiceKey: "k15", supplier: "ООО «Вода»", reason: "Накладная № 15 от 20.12.2026, ООО «Вода»", employeeName: "Анна" };
    await M.doc("a1").set(line("water", "Вода 0,5 л", "pcs", 50, 60, 26, 20, n15));
    await M.doc("a2").set(line("lemon", "Лимон", "kg", 5, 6, 200, 200, n15));
    await M.doc("b1").set({ ...line("beef", "Говядина", "g", 5000, 5000, 700, 0, { supplier: "Мясной двор <b>", reason: "Приход" }), createdAt: ago(5000) });
    for (let i = 0; i < 40; i++) await M.doc(`c${i}`).set({ ...line("lemon", "Лимон", "kg", 1, 1, 200, 200, { supplier: "Рынок", reason: "Приход" }), createdAt: ago(6000 + i * 60) });
  });
  const get = async (id) => (await I.doc(id).get()).data();
  const flat = (s) => String(s || "").replace(/\s/g, " ");
  let n = 0;
  const ok = (name) => { n += 1; console.log(`  ok ${name}`); };
  const find = async (page, q, count) => { await page.fill("#f-rcj-q", q); await page.waitForFunction((c) => document.querySelectorAll(".rcj-row").length === c, count); };

  const page = await open(1280, 900);
  await page.waitForSelector(".rcj-row");
  assert.equal(await page.locator(".rcj-row").count(), 30);
  // 50 × 26 + 5 × 200
  assert.match(flat(await page.locator(".rcj-row").first().innerText()), /ООО «Вода».*Вода 0,5 л, Лимон.*Накладная № 15 от 20\.12\.2026.*2 300 ₽/);
  await page.click("#f-rcj-more");
  await page.waitForFunction(() => document.querySelectorAll(".rcj-row").length === 42);
  ok("список: накладная одной строкой, сумма, «Показать ещё»");

  await find(page, "мясной", 1);
  assert.match(await page.textContent(".rcj-row"), /Мясной двор <b>/);
  assert.equal(await page.evaluate(() => document.activeElement.id), "f-rcj-q");
  await find(page, "вода № 15", 1);
  await find(page, "говядина", 1);
  await find(page, "ничего такого", 0);
  await find(page, "вода", 1);
  await shot(page, "rcj-list");
  ok("поиск по поставщику, продукту и номеру");

  await page.click(".rcj-row");
  await page.waitForSelector(".rcj-line");
  await shot(page, "rcj-open");
  await page.click('[data-fix="a1"]');
  await page.fill('.rcj-edit [name="qty"]', "40");
  await page.fill('.rcj-edit [name="price"]', "30");
  assert.equal(flat(await page.textContent(".rcj-out")), "1 200 ₽");
  await shot(page, "rcj-edit");
  await page.click(".rcj-edit .stk-ok");
  await page.waitForSelector(".rcj-edit", { state: "detached" });
  let w = await get("water");
  assert.equal(w.quantity, 50);
  assert.equal(w.costPrice, 28); // (10 × 20 + 40 × 30) / 50
  assert.match(flat(await lastToast(page)), /«Вода 0,5 л» исправлен, на складе 50 шт/);
  assert.match(flat(await page.textContent(".rcj-lines")), /40 шт × 30 ₽\/шт, было 50 шт/);
  ok("исправили количество и цену — остаток и средняя цена пересчитаны");

  await page.click('[data-fix="a2"]');
  await page.fill('.rcj-edit [name="qty"]', "0");
  await page.click(".rcj-edit .stk-ok");
  assert.match(await page.textContent(".rcj-err"), /больше нуля/);
  await page.fill('.rcj-edit [name="qty"]', "2");
  await page.click(".rcj-edit .stk-ok");
  assert.match(await answer(page, false), /в минус/);
  assert.equal((await get("lemon")).quantity, 1);
  await page.click(".rcj-edit .stk-ok");
  await answer(page, true);
  await page.waitForSelector(".rcj-edit", { state: "detached" });
  assert.equal((await get("lemon")).quantity, -2);
  ok("остаток уйдёт в минус — спрашиваем, отказ ничего не меняет");

  await page.fill("#rcj-sup", "ООО «Родник»");
  await page.click("#rcj-sup-ok");
  await page.waitForFunction(() => document.querySelector(".rcj-sheet h2").textContent === "ООО «Родник»");
  assert.match(await page.textContent(".rcj-sheet"), /Накладная № 15 от 20\.12\.2026/);
  ok("поставщик меняется у всей накладной");

  await page.click("#rcj-drop");
  const ask = ".zd-overlay:not(.stk-overlay):not(.closing)";
  await page.waitForSelector(ask);
  assert.match(flat(await page.textContent(ask)), /2 позиции на 1 600 ₽/);
  await page.click(`${ask} .zd-ok`);
  await page.waitForFunction((q) => /в минус/.test(document.querySelector(q)?.textContent || ""), ask); // лимон уже в минусе
  await answer(page, true);
  await page.waitForFunction(() => /Приход отменён/.test(document.querySelector(".rcj-total")?.textContent || ""));
  w = await get("water");
  assert.equal(w.quantity, 10);
  assert.equal(w.costPrice, 20);
  ok("отменили весь приход — остаток и цена вернулись");

  // Отменили зря: накладная возвращается целиком, потом в неё дописывают товар.
  await shot(page, "rcj-off");
  await page.click("#rcj-back");
  await page.waitForFunction(() => /2 позиции/.test(document.querySelector(".rcj-total")?.textContent || ""));
  w = await get("water");
  assert.deepEqual([w.quantity, w.costPrice], [50, 28], "остаток и цена, как до отмены");
  const lemon = (await get("lemon")).quantity;
  await page.click("#rcj-add");
  await page.fill('.rcj-add [name="product"]', "нет такого");
  await page.click(".rcj-add .stk-ok");
  assert.match(await page.textContent(".rcj-add .rcj-err"), /Выберите продукт/);
  await page.fill('.rcj-add [name="product"]', "лимон");
  await page.fill('.rcj-add [name="qty"]', "1,5");
  await page.fill('.rcj-add [name="price"]', "210");
  await shot(page, "rcj-add");
  await page.click(".rcj-add .stk-ok");
  await page.waitForFunction(() => /3 позиции/.test(document.querySelector(".rcj-total")?.textContent || ""));
  assert.equal((await get("lemon")).quantity, lemon + 1.5);
  assert.match(flat(await lastToast(page)), /«Лимон» добавлен в накладную/);
  await page.click(".rcj-sheet [data-close]");
  await page.waitForSelector(".stk-overlay", { state: "detached" });
  await find(page, "родник", 1);
  ok("вернули отменённую накладную и дописали в неё товар — она по-прежнему одна");
  await noSide(page, "1280");

  for (const [width, h, dark] of [[375, 740, false], [768, 1024, true]]) {
    const p = await open(width, h, { dark });
    await p.waitForSelector(".rcj-row");
    await noSide(p, `список ${width}`);
    await p.locator("#f-rcj-q").scrollIntoViewIfNeeded();
    await p.evaluate(() => document.querySelector(".rcj").scrollIntoView());
    await shot(p, `rcj-${width}-list`);
    await p.fill("#f-rcj-q", "мясной");
    await p.waitForFunction(() => document.querySelectorAll(".rcj-row").length === 1);
    await p.click(".rcj-row");
    await p.click('[data-fix="b1"]');
    await noSide(p, `правка ${width}`);
    await shot(p, `rcj-${width}-edit`);
  }
  const ro = await open(1280, 800, { ro: true });
  await ro.waitForSelector(".rcj-row");
  await ro.click(".rcj-row >> nth=1");
  await ro.waitForSelector(".rcj-line");
  assert.equal(await ro.locator("[data-fix], #rcj-drop, #rcj-sup, #rcj-add, #rcj-back, [data-restore]").count(), 0);
  ok("телефон, планшет; управляющий только смотрит");
  assert.deepEqual(errors, []);
  await stop();
  console.log(`receipts-cabinet: ${n} проверок`);
})().catch((e) => { console.error(e); process.exit(1); });
