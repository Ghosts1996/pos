// «Скачать» → «Загрузить»: выгрузка заведения читается обратно без потерь.
// Запуск: node saas/test/export-core.test.mjs
import assert from 'node:assert/strict';
import * as I from '../console/import-core.js';
import { classify, readBundle } from '../console/import-db.js';
import { buildExportSheets, exportParts, exportFileName, hallPlanOf, hallPlanFromSheet, stampOf } from '../console/export-core.js';
import { buildXlsx } from '../console/accounting-export.js';

let passed = 0;
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

const AT = new Date(2026, 11, 24, 3, 10);
const data = {
  categories: [
    { id: 'c1', name: 'Супы', order: 2, kind: 'kitchen' },
    { id: 'c2', name: 'Напитки', order: 1, kind: 'bar' },
    { id: 'c3', name: 'Кофе', order: 5, kind: 'bar', parentId: 'c2' },
    { id: 'c4', name: 'Кофе', order: 6, kind: 'kitchen', parentId: 'c1' }, // то же имя в другом разделе
    { id: 'c5', name: 'Аренда', order: 9, kind: 'service' },
  ],
  menu: [
    { id: 'm1', categoryId: 'c1', name: 'Борщ', price: 390.5, description: 'Свёкла; говядина\nсо сметаной', weight: 350, weightUnit: 'g', available: false, vat: 'vat10', fiscalSubject: 'commodity',
      components: [{ inventoryItemId: 'prep', weight: 300, weightUnit: 'ml' }, { inventoryItemId: 'beet', weight: 0.125, weightUnit: 'kg', lossPercent: 12.5 }], recipePortions: 2 },
    { id: 'm2', categoryId: 'c3', name: 'Капучино 0,3', price: 250, weight: 300, weightUnit: 'ml', deliveryPrice: 270,
      modifierGroups: [
        { name: 'Молоко', min: 1, max: 1, options: [{ name: 'обычное', price: 0 }, { name: 'кокосовое', price: 60, inventoryItemId: 'coco', weight: 200, weightUnit: 'ml' }] },
        { name: 'К кофе (по желанию)', min: 0, max: 0, options: [{ name: 'Борщ + сухарик', price: 300, menuItemId: 'm1' }] },
        { name: 'Сироп', min: 1, max: 3, options: [{ name: 'ваниль', price: 40.5 }, { name: 'мята', price: 40 }] },
      ], components: [{ inventoryItemId: 'coco', weight: 200, weightUnit: 'ml' }] },
    { id: 'm3', categoryId: 'c2', name: 'Вода 0,5', price: 120, inventoryItemId: 'water', weight: 1, weightUnit: 'pcs', vat: 'none', fiscalSubject: 'excise', tobacco: true },
    { id: 'm4', categoryId: 'c5', name: 'Кабинка', price: 1000, fiscalSubject: 'service', hourly: true, staffBonus: 50.5 },
    { id: 'm6', categoryId: 'c2', name: 'Кола', price: 220, fiscalSubject: 'excise', exciseKind: 'soft', fiscalName: 'Напиток газированный 0,33 л', staffBonusPct: 7.5 },
    { id: 'm7', categoryId: 'c5', name: 'Плед', price: 500, fiscalSubject: 'deposit' },
    { id: 'm5', categoryId: 'нет такой', name: '=СУММ(A1)', price: 10, byWeight: true, imageUrl: 'https://pii.zalpos.ru/saas/branding/t/menu/items/m5.webp?v=1' },
  ],
  stock: [
    { id: 'beet', name: 'Свёкла', unit: 'kg', quantity: 5.125, costPrice: 40, minQuantity: 1, category: 'Овощи' },
    { id: 'salt', name: 'Соль', unit: 'g', quantity: 900, costPrice: 4.5, category: 'Бакалея' }, // 4,5 ₽ за кг, а не за грамм
    { id: 'coco', name: 'Молоко кокосовое 5%', unit: 'l', quantity: -2, costPrice: 310.25, gtin: '04600000000017', codes: ['04600000000017', '14600000000014', '0010000000000000017'], isMarked: true },
    { id: 'water', name: 'Вода бут.', unit: 'pcs', quantity: 24 },
    { id: 'prep', name: 'Борщ', unit: 'l', quantity: 3, madeToOrder: true, recipeOutput: 10,
      recipe: [{ inventoryItemId: 'beet', weight: 1500, weightUnit: 'g' }, { inventoryItemId: 'salt', weight: 30, weightUnit: 'g' }] },
  ],
  staff: [{ name: 'Анна', role: 'employee', position: 'waiter' }, { name: 'Пётр', role: 'admin', position: 'bartender' }, { name: 'Олег', role: 'admin' }, { name: 'Ира', role: 'employee', position: 'cook' },
    { name: 'Лев', role: 'employee', position: 'host' }, { name: 'Иван', role: 'employee', position: 'hookah_master' }, { name: '', role: 'employee' }],
  cards: [{ cardNumber: '000123', discountPercent: 7.5 }, { cardNumber: '9', discountPercent: 10, active: false }],
};
const hallDocs = {
  tables: [
    { id: 't1', name: 'Стол 1', x: 0.12345, y: 0.5, seats: 4, shape: 'circle', zone: 'Зал', maxOpenSessions: 3 },
    { id: 't2', name: 'Кабинка', x: 1.4, y: 0, seats: 8, shape: 'corner', rotation: 2, zone: 'Зал', hourlyPrice: 500, deposit: 1500 },
    { id: 't3', name: '7', x: 0.2, y: 0.2, seats: 2, zone: '' },
    { id: 'takeaway', name: 'С собой', x: 0, y: 0, zone: '' },
  ],
  walls: [{ id: 'w', zone: 'Зал', points: [0, 0, 500.5, 0, 500.5, 300], closed: true }, { id: 'w2', zone: 'Зал', points: [10, 10, 90, 10], closed: false }],
  labels: [{ id: 'l', zone: 'Зал', text: 'Вход', x: 12.5, y: 700 },
    { id: 'd', zone: 'Зал', text: 'Дверь', x: 300, y: 14, kind: 'door', shape: 'double', angle: 180, mirror: false, w: 13, len: 130 },
    { id: 's', zone: 'Зал', text: '2 этаж', x: 500, y: 300, kind: 'stairs', shape: 'path', angle: 0, mirror: false, w: 104, len: 156, points: [0, 78, 0, -52, 91, -52.5] }],
};
data.hall = hallPlanOf(hallDocs);

const ALL = ['menu', 'stock', 'recipes', 'staff', 'cards', 'hall'];
/** Скачали файл → загрузили: листы, как их увидит «Перенос данных». */
const roundTrip = async (d = data, ids = ALL) => {
  const xlsx = buildXlsx(buildExportSheets(d, ids, AT));
  const { sheets, errors } = await readBundle([{ name: 'ZalPOS.xlsx', bytes: xlsx }]);
  assert.deepEqual(errors, []);
  return Object.fromEntries(sheets.map((s) => [s.name, s]));
};
const rowsOf = (sheet, kind) => {
  const hi = I.findHeader(sheet.rows);
  const map = I.guessMapping(kind, sheet.rows[hi]);
  return I.buildRows(kind, sheet.rows.slice(hi + 1), map, { headerIndex: hi, headers: sheet.rows[hi] });
};

test('каждый лист узнаётся сам, схема зала — отдельно', async () => {
  const s = await roundTrip();
  assert.deepEqual(Object.keys(s), ['Меню', 'Склад', 'Техкарты', 'Сотрудники', 'Скидочные карты', 'Схема зала']);
  assert.deepEqual(['Меню', 'Склад', 'Техкарты', 'Сотрудники', 'Скидочные карты'].map((n) => classify(s[n])), ['menu', 'stock', 'recipes', 'staff', 'cards']);
  assert.ok(hallPlanFromSheet(s['Схема зала']));
  for (const n of ['Меню', 'Склад', 'Техкарты']) assert.equal(hallPlanFromSheet(s[n]), null);
});

test('меню: разделы, подкатегории, граммовка, НДС, цеха, добавки', async () => {
  const { items, errors } = rowsOf((await roundTrip())['Меню'], 'menu');
  assert.deepEqual(errors, []);
  const by = Object.fromEntries(items.map((x) => [x.name, x]));
  assert.deepEqual(items.map((x) => x.name), ['Вода 0,5', 'Кола', 'Капучино 0,3', 'Борщ', 'Кабинка', 'Плед', '=СУММ(A1)'], 'порядок — как в меню');
  assert.deepEqual(by['Борщ'], {
    name: 'Борщ', price: 390.5, category: 'Супы', description: 'Свёкла; говядина\nсо сметаной', weight: 350, weightUnit: 'g',
    station: 'kitchen', available: false, vat: 'vat10', fiscalSubject: 'commodity',
  });
  const cap = by['Капучино 0,3'];
  assert.deepEqual([cap.category, cap.subcategory, cap.station, cap.weight, cap.weightUnit, cap.deliveryPrice], ['Напитки', 'Кофе', 'bar', 300, 'ml', 270]);
  assert.deepEqual(cap.mods, [
    { name: 'Молоко', min: 1, max: 1, options: [{ name: 'обычное', price: 0 }, { name: 'кокосовое', price: 60, stock: 'Молоко кокосовое 5%', weight: 200, weightUnit: 'ml' }] },
    { name: 'К кофе (по желанию)', min: 0, max: 0, options: [{ name: 'Борщ + сухарик', price: 300, dish: 'Борщ' }] },
    { name: 'Сироп', min: 1, max: 3, options: [{ name: 'ваниль', price: 40.5 }, { name: 'мята', price: 40 }] },
  ]);
  assert.deepEqual([by['Вода 0,5'].vat, by['Вода 0,5'].fiscalSubject, by['Вода 0,5'].tobacco], ['none', 'excise', true]);
  assert.deepEqual([by['Кабинка'].station, by['Кабинка'].fiscalSubject, by['Кабинка'].hourly, by['Кабинка'].bonus], ['service', 'service', true, { rub: 50.5 }]);
  assert.deepEqual([by['Кола'].fiscalSubject, by['Кола'].exciseKind, by['Кола'].fiscalName, by['Кола'].bonus], ['excise', 'soft', 'Напиток газированный 0,33 л', { pct: 7.5 }]);
  assert.deepEqual([by['Вода 0,5'].exciseKind, by['Плед'].fiscalSubject, by['Плед'].bonus], [undefined, 'deposit', undefined]);
  for (const [id, label] of Object.entries(I.SUBJECT)) assert.equal(I.parseSubject(label), id, label);
  assert.deepEqual(['5%', '0', '', '150 %', '30 руб.', 'много'].map(I.parseBonus), [{ pct: 5 }, null, null, null, { rub: 30 }, null]);
  assert.deepEqual([by['=СУММ(A1)'].byWeight, by['=СУММ(A1)'].imageUrl, by['=СУММ(A1)'].category], [true, data.menu.find((m) => m.id === 'm5').imageUrl, 'Без раздела']);
  // План: разделы с цехом и две разные подкатегории «Кофе».
  const plan = I.planImport('menu', items, { categories: [], menu: [], stock: [] });
  assert.equal(plan.create.length, 7);
  assert.deepEqual(plan.newSubs, [{ name: 'Кофе', parent: 'Напитки' }]);
  assert.deepEqual(plan.stations, { напитки: 'bar', супы: 'kitchen', аренда: 'service' });
  const again = I.planImport('menu', items, { categories: data.categories, menu: data.menu, stock: [] });
  assert.deepEqual([again.create.length, again.skip.length, again.newCategories, again.newSubs], [0, 7, ['Без раздела'], []], 'то же заведение — всё уже есть');
});

test('склад: копейки за килограмм, штрихкод, заготовка под заказ; остаток в файле — на минуту выгрузки', async () => {
  const { items, errors } = rowsOf((await roundTrip())['Склад'], 'stock');
  const by = Object.fromEntries(items.map((x) => [x.name, x]));
  assert.deepEqual(by['Свёкла'], { name: 'Свёкла', unit: 'kg', quantity: 5.125, cost: 40, min: 1, category: 'Овощи', keepQty: true });
  assert.equal(by['Соль'].cost, 4.5, '4,5 ₽ за килограмм не превращаются в 4500');
  assert.deepEqual([by['Молоко кокосовое 5%'].gtin, by['Молоко кокосовое 5%'].isMarked, by['Молоко кокосовое 5%'].quantity], ['04600000000017', true, 0]);
  assert.deepEqual(by['Молоко кокосовое 5%'].codes, ['04600000000017', '14600000000014', '0010000000000000017'], 'все коды, и алкокод тоже');
  assert.equal(errors.length, 1, 'минусовой остаток — предупреждение');
  assert.equal(by['Борщ'].madeToOrder, true);
  // Файл правили час, касса продавала: у того, что уже есть, меняем цену, а не остаток.
  const existing = { stock: [{ id: 'beet', name: 'Свёкла', unit: 'kg', quantity: 1.5 }] };
  const plan = I.planImport('stock', items, existing, { update: true });
  assert.deepEqual(plan.update.map((x) => [x.name, x.quantity, x.cost]), [['Свёкла', null, 40]]);
  assert.equal(plan.keptQty, 1);
  assert.equal(plan.errors.length, 0);
  assert.equal(plan.create.find((x) => x.name === 'Соль').quantity, 900, 'в новом заведении остаток встаёт начальным');
  // Чужая выгрузка («Остаток» без даты) по-прежнему обновляет остаток.
  const other = I.buildRows('stock', [['Свёкла', 'кг', '7']], { name: 0, unit: 1, quantity: 2 }, { headers: ['Продукт', 'Ед', 'Остаток'] });
  assert.equal(I.planImport('stock', other.items, existing, { update: true }).update[0].quantity, 7);
});

test('техкарты: блюдо «Борщ» и заготовка «Борщ» не смешиваются', async () => {
  const { items, errors } = rowsOf((await roundTrip())['Техкарты'], 'recipes');
  assert.deepEqual(errors, []);
  const plan = I.planImport('recipes', items, { menu: data.menu.map((m) => ({ id: m.id, name: m.name })), stock: data.stock.map((s) => ({ id: s.id, name: s.name, unit: s.unit })) });
  assert.deepEqual(plan.errors, []);
  assert.deepEqual(plan.newStock, []);
  const dish = plan.create.find((x) => x.dish === 'Борщ' && !x.prepared);
  const prep = plan.create.find((x) => x.dish === 'Борщ' && x.prepared);
  assert.deepEqual([dish.id, dish.portions, dish.lines], ['m1', 2, [{ ingredient: 'Борщ', unit: 'ml', amount: 300, loss: 0 }, { ingredient: 'Свёкла', unit: 'kg', amount: 0.125, loss: 12.5 }]]);
  assert.deepEqual([prep.id, prep.output, prep.lines.length], ['prep', 10, 2]);
  assert.deepEqual(plan.create.find((x) => x.dish === 'Вода 0,5').lines, [{ ingredient: 'Вода бут.', unit: 'pcs', amount: 1, loss: 0 }], 'бутылка со склада');
});

test('сотрудники и карты', async () => {
  const s = await roundTrip();
  assert.deepEqual(rowsOf(s['Сотрудники'], 'staff').items.sort((a, b) => a.name.localeCompare(b.name, 'ru')), [
    { name: 'Анна', role: 'employee', position: 'waiter' }, { name: 'Иван', role: 'employee', position: 'hookah_master' }, { name: 'Ира', role: 'employee', position: 'cook' },
    { name: 'Лев', role: 'employee', position: 'host' }, { name: 'Олег', role: 'admin', position: 'universal' }, { name: 'Пётр', role: 'admin', position: 'bartender' }]);
  assert.deepEqual(rowsOf(s['Скидочные карты'], 'cards').items, [{ number: '9', percent: 10, active: false }, { number: '000123', percent: 7.5 }]);
});

test('схема зала: столы, стены и подписи — на тех же местах; «С собой» не выгружается', async () => {
  const plan = hallPlanFromSheet((await roundTrip())['Схема зала']);
  const hall = plan.zones.find((z) => z.name === 'Зал');
  assert.deepEqual(hall.tables, [
    { name: 'Кабинка', seats: 8, shape: 'corner', rotation: 2, x: 1.4, y: 0, checks: 0, hourlyPrice: 500, deposit: 1500 },
    { name: 'Стол 1', seats: 4, shape: 'circle', rotation: 0, x: 0.1235, y: 0.5, checks: 3, hourlyPrice: 0, deposit: 0 },
  ]);
  assert.deepEqual(hall.walls, [{ points: [0, 0, 500.5, 0, 500.5, 300], closed: true }, { points: [10, 10, 90, 10], closed: false }]);
  assert.deepEqual(hall.labels, [{ text: 'Вход', x: 12.5, y: 700 },
    { text: 'Дверь', x: 300, y: 14, kind: 'door', shape: 'double', angle: 180, mirror: false, w: 13, len: 130 },
    { text: '2 этаж', x: 500, y: 300, kind: 'stairs', shape: 'path', angle: 0, mirror: false, w: 104, len: 156, points: [0, 78, 0, -52, 91, -52.5] }]);
  assert.deepEqual(plan.zones.find((z) => z.name === '').tables.map((t) => t.name), ['7'], 'стол без зоны');
  assert.equal(hallPlanFromSheet({ rows: [['Зона', 'Что', 'Форма', 'X', 'Y']] }), null, 'пустой лист — не схема');
});

test('пустое заведение и выбор частей', async () => {
  const empty = { categories: [], menu: [], stock: [], cards: [], staff: [], hall: hallPlanOf({}) };
  assert.ok(exportParts(empty).every((p) => p.count === 0));
  assert.deepEqual(exportParts(data).map((p) => [p.id, p.count]), [['menu', 7], ['stock', 5], ['recipes', 4], ['staff', 7], ['cards', 2], ['hall', 3]]);
  assert.deepEqual(buildExportSheets(data, ['menu', 'hall'], AT).map((s) => s.name), ['Меню', 'Схема зала']);
  assert.equal(stampOf(AT), '24.12.2026 03:10');
  assert.equal(exportFileName('Кафе «У моря»: зал/терраса?', 'xlsx', AT), 'ZalPOS Кафе «У моря» зал терраса 2026-12-24.xlsx');
});

test('чужие столбцы и значения не принимаем', async () => {
  assert.equal(I.parsePhoto('https://evil.example/a.png'), '', 'чужой адрес узнал бы, кто открыл меню');
  assert.equal(I.parsePhoto('https://zalpos.ru.evil.ru/a.png'), '');
  assert.deepEqual(['22%', 0.22, '20', 'без ндс', '13', ''].map(I.parseVat), ['vat22', 'vat22', 'vat20', 'none', '', '']);
  assert.deepEqual(I.parseMods('просто текст'), []);
  assert.deepEqual(I.parseMods('Соус: острый +30; сладкий'), [{ name: 'Соус', min: 0, max: 1, options: [{ name: 'острый', price: 30 }, { name: 'сладкий', price: 0 }] }]);
  // Столбцы «НДС» и «Цех» в чужой складской выгрузке не превращают её в меню.
  assert.equal(I.guessKind(['Наименование', 'Ед. изм.', 'Остаток', 'Цена', 'НДС', 'Цех', 'Фото']), 'stock');
});

for (const [name, fn] of tests) {
  try { await fn(); passed++; } catch (e) { console.error(`✗ ${name}\n`, e); }
}
console.log(`export-core: ${passed} из ${tests.length} проверок`);
if (passed !== tests.length) process.exit(1);
