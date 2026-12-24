"use strict";
/**
 * Проверка склада кабинета в браузере (Playwright): остатки, карточка
 * продукта (приход, списание, остаток, цена, история, отмена), новый продукт,
 * пересчёт. Стенд — e2e-stock-stand.js.
 * Не входит в npm test (нужен браузер):
 *   NODE_PATH=<firebase-admin>:<playwright> node e2e-stock-cabinet.js [--shots папка]
 */
const assert = require("assert/strict");
const { startStand } = require("./e2e-stock-stand");

async function main() {
  const { I, T, open, shot, noSide, lastToast, errors, stop } = await startStand(async ({ T, I, M, ago }) => {
  const seed = {
    milk: { name: "Молоко 3,2 %", unit: "l", quantity: 12.4, costPrice: 80, minQuantity: 5, category: "Молочка" },
    beans: { name: "Зерно кофе «Бразилия Сантос» средней обжарки", unit: "kg", quantity: 1.25, costPrice: 1500, minQuantity: 2, category: "Кофе" },
    potato: { name: "Картофель", unit: "kg", quantity: 38, costPrice: 0, category: "Овощи" },
    lemon: { name: "Лимон", unit: "kg", quantity: -0.4, costPrice: 190, category: "Овощи" },
    evil: { name: "<img src=x onerror=window.hacked=1>", unit: "pcs", quantity: 3, costPrice: 10, category: "<b>x</b>" },
    sauce: { name: "Соус терияки", unit: "l", quantity: 0, costPrice: 0, madeToOrder: true, recipeOutput: 1, recipe: [{ inventoryItemId: "milk", weight: 500, weightUnit: "ml" }] },
    old: { name: "Старый сироп", unit: "l", quantity: 0, costPrice: 100, active: false },
  };
  for (const [id, d] of Object.entries(seed)) await I.doc(id).set(d);
  for (let i = 0; i < 45; i++) await I.doc(`x${i}`).set({ name: `Продукт ${String(i).padStart(2, "0")}`, unit: "pcs", quantity: i, costPrice: 25, category: "Прочее" });
  await T.collection("menuItems").doc("cap").set({ name: "Капучино", price: 250, available: true, components: [{ inventoryItemId: "milk", weight: 150, weightUnit: "ml" }, { inventoryItemId: "beans", weight: 18, weightUnit: "g" }] });
  await M.doc("r1").set({ itemId: "milk", itemName: "Молоко", unit: "l", type: "receipt", delta: 10, resultingQty: 13, unitCost: 80, prevCost: 75, supplier: "Молочный двор", reason: "Накладная № 15", createdAt: ago(600), expiresAt: "2027-01-05" });
  for (let i = 0; i < 60; i++) await M.doc(`s${i}`).set({ itemId: "milk", unit: "l", type: "writeoff", delta: -0.15, resultingQty: 12.4, reason: "Продажа: Стол 4", createdAt: ago(i + 1) });
  });
  const M = T.collection("inventoryMovements");
  const item = async (id) => (await I.doc(id).get()).data();
  const row = (page, name) => page.locator(".stk-row[data-open]", { hasText: name }).first();
  const act = (page, k) => page.click(`.stk-acts [data-act="${k}"]`);
  const save = async (page) => { await page.click(".stk-ok"); await page.waitForSelector(".stk-form", { state: "hidden" }); };
  const shut = async (page) => { await page.click(".stk-x"); await page.waitForSelector(".stk-overlay", { state: "detached" }); };

  try {
    // ---- компьютер: список, фильтры, поиск
    let page = await open(1280, 900);
    assert.match(await page.textContent(".stk-head"), /51 продукт на /);
    assert.equal(await page.locator(".stk-row[data-open]").count(), 40, "сначала 40 строк");
    await shot(page, "1280-list");
    await page.click("#stk-more");
    assert.equal(await page.locator(".stk-row[data-open]").count(), 51);
    await page.click('.stk-chips [data-view="low"]');
    assert.deepEqual(await page.locator(".stk-row[data-open] .stk-name b").allTextContents(), ["Зерно кофе «Бразилия Сантос» средней обжарки"]);
    await page.click('.stk-chips [data-view="noprice"]');
    assert.deepEqual(await page.locator(".stk-row[data-open] .stk-name b").allTextContents(), ["Картофель"], "заготовка по рецепту — не «без цены»");
    await page.click('.stk-chips [data-view="all"]');
    await page.fill("#stk-q", "молоч");
    assert.equal(await page.locator(".stk-row[data-open]").count(), 1, "поиск по категории");
    assert.equal(await page.evaluate(() => document.activeElement.id), "stk-q", "поле поиска не теряет фокус");
    assert.equal(await page.evaluate(() => window.hacked), undefined, "название — текст, а не код");
    await noSide(page, "список 1280");

    // ---- карточка: история без продаж, где используется
    await row(page, "Молоко").click();
    await page.waitForSelector(".stk-hist");
    assert.equal(await page.locator(".stk-move").count(), 1, "продажи скрыты, приход виден");
    assert.match(await page.textContent(".stk-uses"), /Капучино/);
    assert.match(await page.textContent(".stk-move"), /80 ₽\/л · Молочный двор · Накладная № 15 · годен до 05\.01\.2027/);
    await shot(page, "1280-card");
    await page.click('[data-tab="all"]');
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 40);
    await page.click(".stk-older");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 61);
    assert.equal(await page.locator(".stk-older").count(), 0, "дальше ничего нет");
    await page.click('[data-tab="main"]');

    // ---- приход: подсказка средней цены, сумма за всё
    await act(page, "receipt");
    await page.fill('[name="qty"]', "7,6");
    await page.fill('[name="price"]', "100");
    assert.match(await page.textContent(".stk-prev"), /Станет 20 л, цена закупки 87,6 ₽\/л — средняя/);
    await page.selectOption('[name="per"]', "all");
    await page.fill('[name="price"]', "760");
    assert.match(await page.textContent(".stk-prev"), /87,6 ₽\/л/);
    await page.fill('[name="supplier"]', "Ферма");
    await shot(page, "1280-receipt");
    await save(page);
    assert.equal((await item("milk")).quantity, 20);
    assert.equal((await item("milk")).costPrice, 87.6);
    assert.equal(await lastToast(page), "Приход проведён");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 2);

    // ---- пустая форма и буквы — понятная ошибка, ничего не записано
    await act(page, "receipt");
    await page.click(".stk-ok");
    assert.match(await page.textContent(".stk-form .zd-error"), /количество/i);
    await page.fill('[name="qty"]', "два");
    await page.click(".stk-ok");
    assert.match(await page.textContent(".stk-form .zd-error"), /количество/i);
    // Закрыть с начатой формой — вопрос.
    await page.keyboard.press("Escape");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    assert.ok(await page.locator(".stk-sheet").isVisible(), "карточка осталась");
    await page.click(".stk-no");

    // ---- списание в минус — с вопросом; стоп-лист
    await act(page, "writeoff");
    await page.fill('[name="qty"]', "25");
    await page.click('[data-reason="Порча / истёк срок"]');
    assert.match(await page.textContent(".stk-prev"), /Останется −5 л/);
    await page.click(".stk-ok");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-ok");
    await page.waitForSelector(".stk-form", { state: "hidden" });
    assert.equal((await item("milk")).quantity, -5);
    assert.match(await lastToast(page), /Списано\. В стоп-листе: Капучино/);
    // ---- отмена списания: остаток и блюдо возвращаются
    await page.waitForFunction(() => document.querySelectorAll(".stk-move").length === 3);
    await page.locator(".stk-move").first().locator("[data-cancel]").click();
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await shot(page, "1280-cancel");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-ok");
    await page.waitForFunction(() => document.querySelectorAll(".stk-move.cancelled").length === 1);
    assert.equal((await item("milk")).quantity, 20);
    assert.match(await lastToast(page), /Отменено\. Снова в продаже: Капучино/);

    // ---- цена: исправить и в приходе
    await act(page, "price");
    await page.waitForSelector('[name="fix"]');
    await page.fill('[name="price"]', "90,5");
    await page.check('[name="fix"]');
    await shot(page, "1280-price");
    await save(page);
    assert.equal((await item("milk")).costPrice, 90.5);
    const lots = (await M.where("itemId", "==", "milk").get()).docs.map((d) => d.data()).filter((m) => m.type === "receipt");
    assert.deepEqual(lots.map((m) => m.unitCost).sort(), [80, 90.5], "исправлен только последний приход");
    // ---- исправить старый приход
    await page.locator(".stk-move", { hasText: "Накладная № 15" }).locator("[data-fix]").click();
    assert.equal(await page.isChecked('[name="setPrice"]'), false, "старый приход — текущую цену не трогаем");
    await page.fill('[name="price"]', "85");
    await save(page);
    assert.equal((await M.doc("r1").get()).data().unitCost, 85);
    assert.equal((await item("milk")).costPrice, 90.5);
    // ---- остаток
    await act(page, "count");
    assert.equal(await page.inputValue('[name="qty"]'), "20");
    await page.fill('[name="qty"]', "18,5");
    assert.match(await page.textContent(".stk-prev"), /Недостача 1,5 л на 135,75 ₽/);
    await save(page);
    assert.equal((await item("milk")).quantity, 18.5);
    // ---- карточка: единица и порог
    await page.click('[data-do="edit"]');
    await page.selectOption('[name="unit"]', "ml");
    assert.equal(await page.inputValue('[name="minQuantity"]'), "5000", "порог пересчитан");
    await page.fill('[name="note"]', "полка 2");
    await save(page);
    assert.deepEqual([(await item("milk")).unit, (await item("milk")).quantity, (await item("milk")).minQuantity], ["ml", 18500, 5000]);
    // ---- удалить нельзя — предложит выключить
    await page.click('[data-do="remove"]');
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    assert.match(await page.textContent(".zd-overlay:not(.stk-overlay)"), /Капучино/);
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    await shut(page);

    // ---- цена прямо из списка
    await page.fill("#stk-q", "карт");
    await row(page, "Картофель").locator("[data-price]").click();
    await page.fill('[name="price"]', "45");
    await page.keyboard.press("Enter");
    await page.waitForSelector(".stk-form", { state: "hidden" });
    assert.equal((await item("potato")).costPrice, 45);
    await shut(page);
    assert.match(await row(page, "Картофель").textContent(), /45 ₽\/кг/);

    // ---- новый продукт, предупреждение о двойнике
    await page.fill("#stk-q", "");
    await page.click("#stk-new");
    await page.fill('[name="name"]', "картофель");
    await page.fill('[name="qty"]', "5");
    await page.click(".stk-ok");
    await page.waitForSelector(".zd-overlay:not(.stk-overlay)");
    await page.click(".zd-overlay:not(.stk-overlay) .zd-cancel");
    await page.waitForFunction(() => document.querySelectorAll(".zd-overlay").length === 1);
    await page.fill('[name="name"]', "Базилик");
    await page.selectOption('[name="unit"]', "g");
    await page.fill('[name="qty"]', "300");
    await page.fill('[name="costPrice"]', "1 200");
    await shot(page, "1280-new");
    await page.click(".stk-ok");
    await page.waitForSelector(".stk-overlay", { state: "detached" });
    const bas = (await I.where("name", "==", "Базилик").get()).docs[0].data();
    assert.deepEqual([bas.unit, bas.quantity, bas.costPrice], ["g", 300, 1200]);
    // ---- новый товар сканером: Enter сканера не сохраняет, название подсказано
    await page.click("#stk-new");
    // камера телефона: сначала неудачный снимок, потом код
    const photo = async (code) => {
      const url = await page.evaluate((c) => {
        const L = ["0001101", "0011001", "0010011", "0111101", "0100011", "0110001", "0101111", "0111011", "0110111", "0001011"];
        const P = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG", "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"];
        const inv = (s) => [...s].map((x) => (x === "1" ? "0" : "1")).join("");
        const cv = document.createElement("canvas");
        cv.width = 1600; cv.height = 1200;
        const g = cv.getContext("2d");
        g.fillStyle = "#cbb898"; g.fillRect(0, 0, 1600, 1200);
        if (c) {
          const d = [...c].map(Number);
          const bits = "101" + d.slice(1, 7).map((x, i) => (P[d[0]][i] === "L" ? L[x] : [...inv(L[x])].reverse().join(""))).join("") + "01010" + d.slice(7).map((x) => inv(L[x])).join("") + "101";
          g.translate(800, 600); g.rotate(0.07);
          g.fillStyle = "#fff"; g.fillRect(-420, -220, 840, 440);
          g.fillStyle = "#1a1a1a";
          [...bits].forEach((x, i) => { if (x === "1") g.fillRect(-332 + i * 7, -170, 7, 340); });
        }
        return cv.toDataURL("image/jpeg", 0.8);
      }, code);
      await page.setInputFiles(".stk-shot-file", { name: "code.jpg", mimeType: "image/jpeg", buffer: Buffer.from(url.split(",")[1], "base64") });
    };
    await photo("");
    await page.waitForFunction(() => /не прочитался/.test(document.querySelector(".stk-shot-note").textContent));
    const juiceCode = "4607001234562";
    await photo(juiceCode);
    await page.waitForFunction(() => /Код прочитан/.test(document.querySelector(".stk-shot-note").textContent));
    assert.equal(await page.inputValue('[name="codes"]'), juiceCode);
    await shot(page, "1280-new-photo");
    const codeBox = await page.locator('[name="codes"]').boundingBox();
    assert.ok(codeBox.width > 300, `код виден целиком: ${codeBox.width}`);
    await page.locator('[name="codes"]').press("End");
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => document.querySelector('[name="name"]').value === "Сок яблочный 1 л");
    await page.locator('[name="codes"]').pressSequentially("14607001234564");
    await page.keyboard.press("Enter");
    assert.equal(await page.locator(".stk-overlay").count(), 1, "форма не ушла сама");
    assert.equal(await page.inputValue('[name="unit"]'), "pcs");
    await shot(page, "1280-new-scan");
    await page.click(".stk-ok");
    await page.waitForSelector(".stk-overlay", { state: "detached" });
    const juice = (await I.where("name", "==", "Сок яблочный 1 л").get()).docs[0].data();
    assert.deepEqual([juice.gtin, juice.codes], ["4607001234562", ["04607001234562", "14607001234564"]]);
    // тот же код у другого продукта — отказ с названием
    await row(page, "Лимон").click();
    await page.click('[data-do="edit"]');
    await page.fill('[name="codes"]', "4607001234562");
    await page.click(".stk-ok");
    await page.waitForFunction(() => /Сок яблочный/.test((document.querySelector(".stk-form .zd-error") || {}).textContent || ""));
    await page.click(".stk-no");
    await shut(page);
    await page.context().close();

    // ---- телефон: список, карточка, пересчёт с перезагрузкой страницы
    page = await open(375, 740);
    await noSide(page, "список 375");
    await shot(page, "375-list");
    await row(page, "Зерно").click();
    await page.waitForSelector(".stk-foot");
    await noSide(page, "карточка 375");
    await shot(page, "375-card");
    await page.click('[data-do="edit"]');
    await noSide(page, "правка 375");
    const narrow = await page.locator('[name="codes"]').boundingBox();
    assert.ok(narrow.width > 150, `код на телефоне: ${narrow.width}`);
    await page.locator('[name="codes"]').scrollIntoViewIfNeeded();
    await shot(page, "375-edit");
    await page.click(".stk-no");
    for (const k of ["receipt", "writeoff", "count", "price"]) { await act(page, k); await noSide(page, `форма ${k} 375`); await shot(page, `375-${k}`); }
    const small = await page.evaluate(() => [...document.querySelectorAll(".stk-sheet button, .stk-row button")].filter((b) => b.offsetParent && b.getBoundingClientRect().height < 32).map((b) => b.className || b.textContent));
    assert.deepEqual(small, [], "кнопки не мельче 32 px");
    await shut(page);
    await page.click("#stk-count");
    await page.fill("#stk-c-potato", "36,5");
    await page.fill("#stk-c-beans", "1,25");
    await page.fill("#stk-c-lemon", "abc");
    assert.match(await page.textContent('[data-diff="potato"]'), /−1,5 кг−67,5 ₽/);
    assert.match(await page.textContent('[data-diff="beans"]'), /сходится/);
    assert.match(await page.textContent(".stk-bar"), /Посчитано 2 из 53/);
    await noSide(page, "пересчёт 375");
    await shot(page, "375-recount");
    // Пока считали, касса продала 1 кг; страницу перезагрузили — цифры на месте.
    await I.doc("potato").update({ quantity: 37 });
    await page.reload();
    await page.waitForSelector("#stk-c-resume");
    await page.click("#stk-c-resume");
    assert.equal(await page.inputValue("#stk-c-potato"), "36,5");
    await page.click("#stk-c-go");
    await page.waitForSelector(".zd-overlay");
    await page.click(".zd-ok");
    await page.waitForFunction(() => window.toasts.length > 0);
    assert.equal((await item("potato")).quantity, 35.5, "36,5 насчитали − 1 продали");
    assert.equal((await item("lemon")).quantity, -0.4, "непонятное не проводим");
    assert.equal(await page.locator("#stk-c-resume").count(), 0, "черновик стёрт");
    await page.context().close();

    // ---- управляющий: только смотрит; тёмная тема; планшет
    page = await open(768, 1024, { dark: true, ro: true });
    assert.equal(await page.locator("#stk-new, #stk-count, [data-price]").count(), 0);
    await noSide(page, "список 768");
    await shot(page, "768-dark-list");
    await row(page, "Молоко").click();
    await page.waitForSelector(".stk-hist");
    assert.equal(await page.locator(".stk-acts button, [data-fix], [data-cancel], .stk-foot").count(), 0);
    await shot(page, "768-dark-card");
    await page.context().close();
    assert.deepEqual(errors, [], "ошибок в браузере нет");
    console.log("e2e-stock-cabinet: ок");
  } finally {
    await stop();
  }
}
main().then(() => process.exit(0)).catch((e) => { console.error(e); process.exit(1); });
