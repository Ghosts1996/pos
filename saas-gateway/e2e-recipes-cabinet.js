"use strict";
/**
 * Проверка рецептов кабинета в браузере (Playwright): список с себестоимостью
 * и фудкостом, правка состава, новый продукт прямо из рецепта, заготовки,
 * «Приготовить», чужая правка с кассы. Стенд — e2e-stock-stand.js.
 * Не входит в npm test (нужен браузер):
 *   NODE_PATH=<firebase-admin>:<playwright> node e2e-recipes-cabinet.js [--shots папка]
 */
const assert = require("assert/strict");
const { startStand } = require("./e2e-stock-stand");

async function main() {
  const { I, T, open, shot, noSide, lastToast, answer, errors, stop } = await startStand(async ({ T, I }) => {
    const seed = {
      beef: { name: "Говядина вырезка", unit: "kg", quantity: 4.2, costPrice: 950, category: "Мясо" },
      bun: { name: "Булочка бриошь", unit: "pcs", quantity: 40, costPrice: 22, category: "Хлеб" },
      tomato: { name: "Томаты", unit: "kg", quantity: 12, costPrice: 180, category: "Овощи" },
      onion: { name: "Лук красный", unit: "kg", quantity: 3, costPrice: 60, category: "Овощи" },
      cheese: { name: "Сыр чеддер", unit: "kg", quantity: 1.5, costPrice: 0, category: "Молочка" },
      milk: { name: "Молоко 3,2 %", unit: "l", quantity: 8, costPrice: 80, category: "Молочка" },
      gin: { name: "Джин", unit: "l", quantity: 1.4, costPrice: 1900, category: "Бар" },
      sauce: { name: "Соус томатный", unit: "kg", quantity: 1, costPrice: 240, category: "Заготовки", recipeOutput: 2,
        recipe: [{ inventoryItemId: "tomato", weight: 2.4, weightUnit: "kg", lossPercent: 20 }, { inventoryItemId: "onion", weight: 200, weightUnit: "g" }] },
      patty: { name: "Котлета говяжья", unit: "pcs", quantity: 0, costPrice: 0, category: "Заготовки", madeToOrder: true, recipeOutput: 10,
        recipe: [{ inventoryItemId: "beef", weight: 1.5, weightUnit: "kg", lossPercent: 5 }] },
      evil: { name: "<img src=x onerror=window.hacked=1>", unit: "pcs", quantity: 3, costPrice: 10 },
    };
    for (const [id, d] of Object.entries(seed)) await I.doc(id).set({ active: true, ...d });
    const C = T.collection("menuCategories");
    await C.doc("hot").set({ name: "Горячее", order: 1 });
    await C.doc("bar").set({ name: "Бар", order: 2 });
    await C.doc("coffee").set({ name: "Кофе", order: 1, parentId: "bar" });
    const D = T.collection("menuItems");
    await D.doc("burger").set({ name: "Бургер с говядиной", price: 590, categoryId: "hot", available: true, weight: 320, weightUnit: "g",
      components: [{ inventoryItemId: "bun", weight: 1, weightUnit: "pcs" }, { inventoryItemId: "patty", weight: 1, weightUnit: "pcs" }, { inventoryItemId: "sauce", weight: 40, weightUnit: "g" }] });
    await D.doc("soup").set({ name: "Томатный суп", price: 180, categoryId: "hot", available: true, recipePortions: 10,
      components: [{ inventoryItemId: "tomato", weight: 6, weightUnit: "kg" }, { inventoryItemId: "gone", weight: 100, weightUnit: "g" }] });
    await D.doc("cheeseburger").set({ name: "Чизбургер", price: 620, categoryId: "hot", available: false,
      components: [{ inventoryItemId: "bun", weight: 1, weightUnit: "pcs" }, { inventoryItemId: "cheese", weight: 30, weightUnit: "g" }] });
    await D.doc("shot").set({ name: "Джин 50 мл", price: 250, categoryId: "bar", available: true, inventoryItemId: "gin", weight: 50, weightUnit: "ml" });
    await D.doc("latte").set({ name: "Латте", price: 280, categoryId: "coffee", available: true });
    await D.doc("evil").set({ name: "<img src=x onerror=window.hacked=1>", price: 100, categoryId: "<b>x</b>", available: true });
    for (let i = 0; i < 44; i++) await D.doc(`d${i}`).set({ name: `Блюдо ${String(i).padStart(2, "0")}`, price: 300, categoryId: "hot", available: true, components: [{ inventoryItemId: "onion", weight: 100, weightUnit: "g" }] });
  });
  const item = async (id) => (await I.doc(id).get()).data();
  const dish = async (id) => (await T.collection("menuItems").doc(id).get()).data();
  const row = (page, name) => page.locator(".rcp-row[data-rec]", { hasText: name }).first();
  const names = (page) => page.locator(".rcp-row[data-rec] .stk-name b").allTextContents();
  /** Найти блюдо поиском и открыть. */
  const openRow = async (page, name) => { await page.fill("#rcp-q", name); await row(page, name).click(); await page.waitForSelector(".rcp-sheet .rcp-lines > *"); };
  const gone = (page) => page.waitForSelector(".stk-overlay", { state: "detached" });
  const line = (page, name) => page.locator(".rcp-line", { hasText: name }).first();
  const tiles = (page) => page.textContent(".rcp-sheet .stk-tiles");
  const error = (page) => page.textContent(".rcp-form .zd-error");

  try {
    // ---- компьютер: список по разделам, себестоимость, фудкост, фильтры
    let page = await open(1280, 900);
    await page.waitForSelector(".rcp-row[data-rec]");
    assert.match(await page.textContent(".rcp-tabs"), /Блюда 50.*Заготовки 2/);
    assert.equal(await page.locator(".rcp-row[data-rec]").count(), 40);
    assert.deepEqual(await page.locator(".rcp-cat").allTextContents(), ["Горячее"], "первые сорок — все из «Горячего»");
    await page.click("#rcp-more");
    assert.deepEqual(await page.locator(".rcp-cat").allTextContents(), ["Горячее", "Бар", "Бар · Кофе", "Без раздела"]);
    // Бургер: булка 22 + котлета «под заказ» 0,15/0,95·950 = 150 + соус 40 г × 240 = 9,6 → 181,6 ₽, 31 %.
    const burger = await row(page, "Бургер с говядиной").textContent();
    assert.match(burger, /3 продукта · хватит на 25/);
    assert.match(burger, /181,6 ₽/);
    assert.match(burger, /31 %/);
    assert.match(await row(page, "Джин 50 мл").textContent(), /Джин, 50 мл.*95 ₽.*38 %/s);
    assert.equal(await row(page, "Джин 50 мл").locator(".rcp-pct.bad").count(), 1, "выше порога — красным");
    assert.match(await row(page, "Томатный суп").textContent(), /техкарта на 10 порций.*продукт удалён со склада/s);
    assert.match(await row(page, "Чизбургер").textContent(), /в стоп-листе.*нет цены/s);
    assert.match(await row(page, "Латте").textContent(), /не списывает склад — добавьте техкарту/);
    await page.locator("#rcp").scrollIntoViewIfNeeded();
    await shot(page, "r1280-list");
    await page.click('[data-rview="none"]');
    assert.equal((await names(page)).length, 2, "без техкарты: латте и «злое» блюдо");
    await page.click('[data-rview="bad"]');
    assert.deepEqual(await names(page), ["Томатный суп"]);
    await page.click('[data-rview="price"]');
    assert.deepEqual(await names(page), ["Чизбургер"]);
    await page.click('[data-rview="all"]');
    await page.fill("#rcp-q", "котлета");
    assert.deepEqual(await names(page), ["Бургер с говядиной"], "поиск по продукту внутри техкарты");
    assert.equal(await page.evaluate(() => document.activeElement.id), "rcp-q");
    await page.fill("#rcp-q", "");
    assert.equal(await page.evaluate(() => window.hacked), undefined, "названия — текст, а не код");
    await noSide(page, "список 1280");

    // ---- правка: количество, отход, единица, новая строка — себестоимость на лету
    await openRow(page, "Бургер с говядиной");
    assert.match(await tiles(page), /Себестоимость порции181,6 ₽фудкост 31 %Продуктов хватит на25 порцийпервым кончится: Соус томатный/);
    await line(page, "Соус томатный").locator("[data-q]").fill("60");
    assert.match(await tiles(page), /186,4 ₽/);
    await line(page, "Булочка").locator("[data-l]").fill("abc");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /«Булочка бриошь»: отход — от 0 до 95 %/);
    await line(page, "Булочка").locator("[data-l]").fill("");
    await page.fill('[name="find"]', "лук");
    assert.match(await page.textContent(".rcp-found"), /Лук красный3 кг · 60 ₽\/кг/);
    await page.keyboard.press("Enter");
    assert.equal(await page.evaluate(() => document.activeElement.getAttribute("aria-label")), "Лук красный: сколько идёт", "после выбора — сразу количество");
    await page.keyboard.type("20");
    await page.keyboard.press("Enter");
    assert.equal(await page.evaluate(() => document.activeElement.name), "find", "Enter — к следующему продукту");
    await line(page, "Лук красный").locator("[data-l]").fill("20");
    assert.match(await line(page, "Лук красный").textContent(), /со склада 25 г · на складе 3 кг/);
    assert.match(await line(page, "Лук красный").textContent(), /1,5 ₽/);
    await line(page, "Лук красный").locator("[data-u]").selectOption("kg");
    assert.equal(await line(page, "Лук красный").locator("[data-q]").inputValue(), "0,02", "сменили единицу — количество прежнее");
    await line(page, "Лук красный").locator("[data-u]").selectOption("g");
    // Нового продукта на складе нет — заводим прямо здесь.
    await page.fill('[name="find"]', "Салат айсберг");
    await shot(page, "r1280-edit");
    await page.click('[data-create="kg"]');
    await line(page, "Салат айсберг").waitFor();
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /«Салат айсберг»: впишите, сколько идёт в техкарту/);
    await line(page, "Салат айсберг").locator("[data-q]").fill("15");
    // Цена закупки — не выходя из рецепта: карточка продукта поверх.
    await line(page, "Салат айсберг").locator("[data-setprice]").click();
    await page.waitForSelector('.stk-form [name="price"]');
    await page.fill('.stk-form [name="price"]', "400");
    await page.click(".stk-overlay:last-child .stk-form .stk-ok");
    await page.waitForSelector(".stk-overlay:last-child .stk-form", { state: "hidden" });
    await page.click(".stk-overlay:last-child .stk-x");
    await page.waitForFunction(() => document.querySelectorAll(".stk-overlay").length === 1);
    assert.match(await line(page, "Салат айсберг").textContent(), /6 ₽/);
    assert.match(await tiles(page), /193,9 ₽/);
    assert.equal(await line(page, "Салат айсберг").locator("[data-q]").inputValue(), "15", "начатая правка цела");
    await noSide(page, "редактор 1280");
    await shot(page, "r1280-edit2");
    await page.click(".rcp-sheet .stk-ok");
    await gone(page);
    assert.equal(await lastToast(page), "Техкарта сохранена");
    const b = await dish("burger");
    assert.equal(b.components.length, 5);
    assert.deepEqual(b.components[3], { inventoryItemId: "onion", weight: 20, weightUnit: "g", lossPercent: 20 });
    assert.equal(b.weight, 320, "выход для гостя цел");
    await page.waitForFunction(() => /193,9 ₽/.test(document.getElementById("rcp").textContent));

    // ---- закрыть с несохранённым — вопрос; удалённый продукт — убрать строку
    await openRow(page, "Томатный суп");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /удалённый продукт/);
    await line(page, "Продукт удалён").locator(".rcp-l-del").click();
    await page.keyboard.press("Escape");
    assert.match(await answer(page, false), /Техкарта изменена, но не сохранена/);
    assert.ok(await page.locator(".rcp-sheet").isVisible());
    assert.match(await tiles(page), /Себестоимость порции108 ₽фудкост 60 % — выше 35 %/);
    await page.fill('[name="portions"]', "12,5");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /целое число/);
    await page.fill('[name="portions"]', "20");
    await page.click(".rcp-sheet .stk-ok");
    await gone(page);
    assert.equal((await dish("soup")).recipePortions, 20);

    // ---- рецепт поменяли на кассе, пока он открыт: не трогали — обновится сам
    await openRow(page, "Латте");
    assert.equal(await page.locator(".rcp-empty").count(), 1);
    await T.collection("menuItems").doc("latte").update({ components: [{ inventoryItemId: "milk", weight: 200, weightUnit: "ml" }], recipePortions: 1 });
    await page.evaluate(() => window.rec.reload());
    await line(page, "Молоко").waitFor();
    // …а начатую правку не теряем: сервер скажет, что рецепт уже другой.
    await line(page, "Молоко").locator("[data-q]").fill("250");
    await T.collection("menuItems").doc("latte").update({ components: [{ inventoryItemId: "milk", weight: 180, weightUnit: "ml" }] });
    await page.click(".rcp-sheet .stk-ok");
    await page.waitForFunction(() => /уже изменили/.test(document.querySelector(".rcp-form .zd-error").textContent));
    assert.equal((await dish("latte")).components[0].weight, 180);
    await page.keyboard.press("Escape");
    await answer(page, true);
    await gone(page);
    // ---- убрать рецепт — с вопросом
    await openRow(page, "Латте");
    assert.equal(await line(page, "Молоко").locator("[data-q]").inputValue(), "180", "открылся свежий техкарта");
    await line(page, "Молоко").locator(".rcp-l-del").click();
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await answer(page, true), /больше ничего не спишет/);
    await gone(page);
    assert.deepEqual((await dish("latte")).components, []);

    // ---- заготовки: «Приготовить» с подсказкой и нехваткой
    await page.click('[data-rtab="prep"]');
    assert.deepEqual(await names(page), ["Котлета говяжья", "Соус томатный"]);
    assert.match(await row(page, "Соус томатный").textContent(), /2 продукта → 2 кг.*276 ₽\/кг.*1 кг/s);
    assert.equal(await row(page, "Котлета").locator("[data-make]").count(), 0, "под заказ — заранее не готовят");
    await shot(page, "r1280-prep");
    await row(page, "Соус томатный").locator("[data-make]").click();
    await page.waitForSelector('.rcp-make-form [name="qty"]');
    assert.match(await page.textContent(".rcp-make-form .stk-prev"), /Спишется: Томаты — 3 кг, Лук красный — 0,2 кг\.Станет 3 кг, партия — 552 ₽/);
    await shot(page, "r1280-make");
    await page.click(".rcp-make-form .stk-ok");
    await gone(page);
    assert.match(await lastToast(page), /Приготовлено: 2 кг/);
    assert.equal((await item("sauce")).quantity, 3);
    assert.equal((await item("sauce")).costPrice, 264, "1 кг по 240 и 2 кг по 276");
    assert.equal((await item("tomato")).quantity, 9);
    await page.waitForFunction(() => /3 кг/.test([...document.querySelectorAll(".rcp-row.prep")].map((r) => r.textContent).join(" ")));
    await row(page, "Соус томатный").locator("[data-make]").click();
    await page.fill('.rcp-make-form [name="qty"]', "10");
    assert.match(await page.textContent(".rcp-make-form .stk-prev"), /Томаты — 15 кг \(есть 9\)/);
    await page.click(".rcp-make-form .stk-ok");
    assert.match(await answer(page, false), /Томаты — нужно 15, есть 9 кг/);
    assert.equal((await item("sauce")).quantity, 3, "отказались — ничего не записано");
    await page.click(".rcp-sheet .stk-x");
    await gone(page);

    // ---- круг: соус нельзя положить в то, из чего он готовится
    await openRow(page, "Соус томатный");
    await page.fill('[name="find"]', "соус");
    assert.equal(await page.locator(".rcp-pick").count(), 0, "сам себя не предлагаем");
    await page.fill('[name="find"]', "");
    await page.check('[name="mto"]');
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await answer(page, true), /ещё 3 кг/);
    await gone(page);
    assert.equal((await item("sauce")).madeToOrder, true);

    // ---- новая заготовка
    await page.click("#rcp-new");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /Как называется/);
    await page.fill('.rcp-newf [name="name"]', "Луковый конфитюр");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /Добавьте продукты/);
    await page.fill('[name="find"]', "лук");
    await page.keyboard.press("Enter");
    await page.keyboard.type("1000");
    await page.click(".rcp-sheet .stk-ok");
    assert.match(await error(page), /сколько заготовки получается/);
    await page.fill('[name="output"]', "0,4");
    assert.match(await tiles(page), /150 ₽\/кг/);
    await shot(page, "r1280-new");
    await page.click(".rcp-sheet .stk-ok");
    await gone(page);
    const jam = (await I.where("name", "==", "Луковый конфитюр").get()).docs[0].data();
    assert.deepEqual([jam.unit, jam.recipeOutput, jam.recipe], ["kg", 0.4, [{ inventoryItemId: "onion", weight: 1000, weightUnit: "g" }]]);
    await page.waitForFunction(() => /Луковый конфитюр/.test(document.getElementById("rcp").textContent));

    // ---- из карточки продукта: блюда — кнопками, «Готовим сами»
    await page.evaluate(() => window.mgr.open("bun"));
    await page.waitForSelector(".stk-uses [data-dish]");
    await page.locator('.stk-uses [data-dish="burger"]').click();
    await page.waitForSelector(".rcp-sheet .rcp-line");
    assert.match(await page.textContent(".rcp-sheet .stk-title"), /Бургер с говядинойГорячее · цена 590 ₽/);
    await page.click(".rcp-sheet .stk-x");
    await page.waitForFunction(() => document.querySelectorAll(".stk-overlay").length === 1);
    assert.equal(await page.evaluate(() => document.documentElement.classList.contains("zd-open")), true, "страница под карточкой не прокручивается");
    await page.click('[data-do="recipe"]');
    await page.waitForSelector(".rcp-sheet .rcp-empty");
    await page.context().close();

    // ---- телефон
    page = await open(375, 740);
    await page.waitForSelector(".rcp-row[data-rec]");
    await page.locator("#rcp").scrollIntoViewIfNeeded();
    await noSide(page, "техкарты 375");
    await page.evaluate(() => document.getElementById("rcp").scrollIntoView());
    await shot(page, "r375-list");
    await openRow(page, "Бургер с говядиной");
    await noSide(page, "редактор 375");
    await shot(page, "r375-edit");
    await page.fill('[name="find"]', "то");
    await noSide(page, "поиск 375");
    await page.locator(".rcp-found").scrollIntoViewIfNeeded();
    await shot(page, "r375-find");
    const small = await page.evaluate(() => [...document.querySelectorAll(".rcp-sheet button, .rcp-row button")].filter((x) => x.offsetParent && x.getBoundingClientRect().height < 36).map((x) => x.className || x.textContent));
    assert.deepEqual(small, [], "кнопки не мельче 36 px");
    await page.fill('[name="find"]', "");
    await page.click(".rcp-sheet .stk-x");
    await gone(page);
    await page.click('[data-rtab="prep"]');
    await noSide(page, "заготовки 375");
    await page.evaluate(() => document.getElementById("rcp").scrollIntoView());
    await shot(page, "r375-prep");
    await page.context().close();

    // ---- управляющий: смотрит, но не меняет; тёмная тема; планшет
    page = await open(768, 1024, { dark: true, ro: true });
    await page.waitForSelector(".rcp-row[data-rec]");
    assert.equal(await page.locator("#rcp-new").count(), 0);
    await page.evaluate(() => document.getElementById("rcp").scrollIntoView());
    await shot(page, "r768-dark-list");
    await openRow(page, "Бургер с говядиной");
    assert.equal(await page.locator(".rcp-sheet .stk-ok, .rcp-l-del, .rcp-add, [data-setprice]").count(), 0);
    assert.equal(await line(page, "Булочка").locator("[data-q]").isDisabled(), true);
    await noSide(page, "редактор 768");
    // Техкарта на бумагу: брутто, отход, нетто.
    await page.evaluate(() => { window.print = () => { window.__card = document.querySelector(".jr-print").innerText; window.dispatchEvent(new Event("afterprint")); }; });
    await page.locator(".rcp-print").click();
    const card = await page.evaluate(() => window.__card);
    assert.match(card, /Технологическая карта: Бургер с говядиной/);
    assert.match(card, /Булочка/);
    assert.match(card, /Нетто/i);
    assert.equal(await page.locator(".jr-print").count(), 0, "лист убрали");
    await shot(page, "r768-dark-edit");
    await page.context().close();
    assert.deepEqual(errors, [], "ошибок в браузере нет");
    console.log("e2e-recipes-cabinet: ок");
  } finally {
    await stop();
  }
}
main().then(() => process.exit(0)).catch((e) => { console.error(e); process.exit(1); });
