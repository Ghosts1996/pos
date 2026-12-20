// Перенос «всей базой»: JSON/XML из API касс, SQL-дампы, DBF, SQLite, архивы.
// Запуск: node saas/test/import-db.test.mjs
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import * as I from '../console/import-core.js';
import * as D from '../console/import-db.js';

let passed = 0;
const tests = [];
const test = (name, fn) => tests.push([name, fn]);
const enc = (s) => new TextEncoder().encode(s);

/** Всё, что узнали в выгрузке: вид → записи (как делает кабинет). */
function understand(sheets) {
  const out = {};
  for (const sh of sheets) {
    const hi = I.findHeader(sh.rows);
    const kind = D.classify(sh);
    if (!kind) continue;
    const map = I.guessMapping(kind, sh.rows[hi]);
    const { items } = I.buildRows(kind, sh.rows.slice(hi + 1), map, { headerIndex: hi, headers: sh.rows[hi] });
    (out[kind] = out[kind] || []).push(...items);
  }
  return out;
}

/** zip без сжатия: имя → байты. */
function makeZip(files) {
  const parts = [];
  const central = [];
  let off = 0;
  const u16 = (n) => [n & 255, (n >> 8) & 255];
  const u32 = (n) => [n & 255, (n >> 8) & 255, (n >> 16) & 255, (n >>> 24) & 255];
  for (const [name, data] of Object.entries(files)) {
    const nb = enc(name);
    const body = typeof data === 'string' ? enc(data) : data;
    const local = [...u32(0x04034b50), ...u16(20), ...u16(0), ...u16(0), ...u16(0), ...u16(0), ...u32(0), ...u32(body.length), ...u32(body.length), ...u16(nb.length), ...u16(0)];
    parts.push(Uint8Array.from(local), nb, body);
    central.push(Uint8Array.from([...u32(0x02014b50), ...u16(20), ...u16(20), ...u16(0), ...u16(0), ...u16(0), ...u16(0), ...u32(0), ...u32(body.length), ...u32(body.length), ...u16(nb.length), ...u16(0), ...u16(0), ...u16(0), ...u16(0), ...u32(0), ...u32(off)]), nb);
    off += local.length + nb.length + body.length;
  }
  const cdSize = central.reduce((a, b) => a + b.length, 0);
  const end = Uint8Array.from([...u32(0x06054b50), ...u16(0), ...u16(0), ...u16(Object.keys(files).length), ...u16(Object.keys(files).length), ...u32(cdSize), ...u32(off), ...u16(0)]);
  const all = [...parts, ...central, end];
  const out = new Uint8Array(all.reduce((a, b) => a + b.length, 0));
  let p = 0;
  for (const a of all) { out.set(a, p); p += a.length; }
  return out;
}

test('заголовки: camelCase и подчёркивания', () => {
  assert.equal(D.humanHeader('assembledProductId'), 'assembled product id');
  assert.equal(D.humanHeader('product_name'), 'product name');
  assert.equal(D.humanHeader('[Name]'), 'name');
});

test('JSON с вложенными техкартами и ценами в копейках по точкам', async () => {
  const products = { response: [
    { product_id: '1', product_name: 'Борщ', category_name: 'Супы', price: { 1: '39000' },
      ingredients: [
        { ingredient_id: '10', ingredient_name: 'Свёкла', structure_unit: 'g', structure_brutto: '120' },
        { ingredient_id: '11', ingredient_name: 'Говядина', structure_unit: 'g', structure_brutto: '80' },
      ] },
    { product_id: '2', product_name: 'Морс', category_name: 'Напитки', price: { 1: '15000' }, modifications: [{ modificator_name: 'Большой', price: 50 }] },
  ] };
  const left = { response: [
    { ingredient_id: '10', ingredient_name: 'Свёкла', ingredient_unit: 'kg', ingredient_left: '12.5', prime_cost: '45' },
    { ingredient_id: '11', ingredient_name: 'Говядина', ingredient_unit: 'kg', ingredient_left: '4', prime_cost: '650' },
  ] };
  const { sheets, errors } = await D.readBundle([
    { name: 'products.json', bytes: enc(JSON.stringify(products)) },
    { name: 'leftovers.json', bytes: enc(JSON.stringify(left)) },
  ]);
  assert.deepEqual(errors, []);
  const got = understand(sheets);
  assert.deepEqual(got.menu.map((x) => [x.name, x.price, x.category]), [['Борщ', 390, 'Супы'], ['Морс', 150, 'Напитки']]);
  assert.deepEqual(got.stock.map((x) => [x.name, x.unit, x.quantity, x.cost]), [['Свёкла', 'kg', 12.5, 45], ['Говядина', 'kg', 4, 650]]);
  assert.deepEqual(got.recipes.map((x) => [x.dish, x.ingredient, x.amount, x.unit]), [['Борщ', 'Свёкла', 120, 'g'], ['Борщ', 'Говядина', 80, 'g']]);
  // Добавки (модификации) в меню не попадают.
  assert.ok(!got.menu.some((x) => x.name === 'Большой'));
});

test('номенклатура с видами и группами по uuid + техкарты с номерами продуктов', async () => {
  const g = '11111111-1111-4111-8111-111111111111';
  const dish = '22222222-2222-4222-8222-222222222222';
  const beet = '33333333-3333-4333-8333-333333333333';
  const water = '44444444-4444-4444-8444-444444444444';
  const nomenclature = {
    groups: [{ id: g, name: 'Горячее' }],
    products: [
      { id: dish, name: 'Борщ', type: 'Dish', parentGroup: g, measureUnit: 'порц', sizePrices: [{ price: { currentPrice: 420 } }] },
      { id: beet, name: 'Свёкла', type: 'Goods', parentGroup: g, measureUnit: 'кг', sizePrices: [{ price: { currentPrice: 0 } }] },
      { id: water, name: 'Вода', type: 'Goods', parentGroup: g, measureUnit: 'л', sizePrices: [] },
    ],
  };
  const charts = { assemblyCharts: [{ id: 'c1', assembledProductId: dish, assembledAmount: 1, items: [
    { productId: beet, amountIn: 0.15 }, { productId: water, amountIn: 0.3 },
  ] }] };
  const { sheets } = await D.readBundle([
    { name: 'nomenclature.json', bytes: enc(JSON.stringify(nomenclature)) },
    { name: 'charts.json', bytes: enc(JSON.stringify(charts)) },
  ]);
  const got = understand(sheets);
  assert.deepEqual(got.menu.map((x) => [x.name, x.price, x.category]), [['Борщ', 420, 'Горячее']]);
  assert.deepEqual(got.stock.map((x) => [x.name, x.unit]), [['Свёкла', 'kg'], ['Вода', 'l']]);
  // Номера продуктов в техкарте стали названиями, единица — из номенклатуры.
  assert.deepEqual(got.recipes.map((x) => [x.dish, x.ingredient, x.amount, x.unit]), [['Борщ', 'Свёкла', 0.15, 'kg'], ['Борщ', 'Вода', 0.3, 'l']]);
});

test('SQL-дамп MySQL: таблицы связаны номерами, техкарта — блюдо и продукт', async () => {
  const sql = `-- dump
CREATE TABLE \`categories\` (\`id\` int NOT NULL, \`name\` varchar(64), PRIMARY KEY (\`id\`));
INSERT INTO \`categories\` VALUES (1,'Супы'),(2,'Напитки');
CREATE TABLE \`products\` (\`id\` int, \`name\` varchar(99), \`price\` decimal(10,2), \`category_id\` int);
INSERT INTO \`products\` VALUES (1,'Борщ',390.00,1),(2,'Компот \\'домашний\\'',120.00,2);
CREATE TABLE \`ingredients\` (\`id\` int, \`name\` varchar(99), \`unit\` varchar(8), \`stock\` decimal(10,3), \`cost\` decimal(10,2));
INSERT INTO \`ingredients\` (\`id\`,\`name\`,\`unit\`,\`stock\`,\`cost\`) VALUES (1,'Свёкла','кг',12.5,45),(2,'Вишня','кг',3,300);
CREATE TABLE \`recipe_items\` (\`product_id\` int, \`ingredient_id\` int, \`qty\` decimal(10,3));
INSERT INTO \`recipe_items\` VALUES (1,1,0.12),(2,2,0.05);
`;
  const { sheets } = await D.readBundle([{ name: 'dump.sql', bytes: enc(sql) }]);
  const got = understand(sheets);
  assert.deepEqual(got.menu.map((x) => [x.name, x.price, x.category]), [['Борщ', 390, 'Супы'], ["Компот 'домашний'", 120, 'Напитки']]);
  assert.deepEqual(got.stock.map((x) => [x.name, x.quantity, x.cost]), [['Свёкла', 12.5, 45], ['Вишня', 3, 300]]);
  assert.deepEqual(got.recipes.map((x) => [x.dish, x.ingredient, x.amount, x.unit]), [['Борщ', 'Свёкла', 0.12, 'kg'], ["Компот 'домашний'", 'Вишня', 0.05, 'kg']]);
});

test('SQL MS SQL (N-строки, скобки) и COPY из pg_dump', () => {
  const ms = "INSERT [dbo].[Staff] ([Id], [Name], [Role]) VALUES (1, N'Анна', N'Официант')\nGO\nINSERT [dbo].[Staff] ([Id], [Name], [Role]) VALUES (2, N'Илья', N'Администратор')\nGO\n";
  const t1 = D.tablesFromSql(ms);
  assert.deepEqual(t1[0].rows, [['Id', 'Name', 'Role'], ['1', 'Анна', 'Официант'], ['2', 'Илья', 'Администратор']]);
  const pg = 'COPY public.cards (number, discount) FROM stdin;\n100245\t10\n100246\t\\N\n\\.\n';
  assert.deepEqual(D.tablesFromSql(pg)[0].rows, [['number', 'discount'], ['100245', '10'], ['100246', '']]);
});

test('XML-выгрузка номенклатуры', async () => {
  const xml = '<?xml version="1.0"?><productDtoes><productDto><id>1</id><name>Капучино &amp; корица</name><price>220</price><category>Кофе</category></productDto><productDto><id>2</id><name>Латте</name><price>250</price><category>Кофе</category></productDto></productDtoes>';
  const got = understand((await D.readBundle([{ name: 'products.xml', bytes: enc(xml) }])).sheets);
  assert.deepEqual(got.menu.map((x) => [x.name, x.price]), [['Капучино & корица', 220], ['Латте', 250]]);
});

test('DBF в DOS-кодировке', () => {
  const fields = [['NAME', 'C', 20], ['PRICE', 'N', 8]];
  const recs = [['Борщ', '390'], ['Чай', '90']];
  const headerLen = 32 + fields.length * 32 + 1;
  const recLen = 1 + fields.reduce((a, f) => a + f[2], 0);
  const buf = new Uint8Array(headerLen + recLen * recs.length + 1);
  const dv = new DataView(buf.buffer);
  buf[0] = 0x03;
  dv.setUint32(4, recs.length, true);
  dv.setUint16(8, headerLen, true);
  dv.setUint16(10, recLen, true);
  buf[29] = 0x65; // 866
  fields.forEach(([n, t, len], i) => {
    for (let k = 0; k < n.length; k++) buf[32 + i * 32 + k] = n.charCodeAt(k);
    buf[32 + i * 32 + 11] = t.charCodeAt(0);
    buf[32 + i * 32 + 16] = len;
  });
  buf[headerLen - 1] = 0x0d;
  // cp866: А-п = 0x80-0xAF, р-я = 0xE0-0xEF.
  const cp866 = (s) => [...s].map((ch) => {
    const c = ch.charCodeAt(0);
    if (c >= 0x410 && c <= 0x43f) return c - 0x410 + 0x80;
    if (c >= 0x440 && c <= 0x44f) return c - 0x440 + 0xe0;
    return c;
  });
  recs.forEach((r, ri) => {
    let p = headerLen + ri * recLen;
    buf[p++] = 0x20;
    r.forEach((v, fi) => { const b = cp866(v); for (let k = 0; k < fields[fi][2]; k++) buf[p + k] = k < b.length ? b[k] : 0x20; p += fields[fi][2]; });
  });
  const sh = D.readDbf(buf, 'MENU');
  assert.deepEqual(sh.rows, [['NAME', 'PRICE'], ['Борщ', '390'], ['Чай', '90']]);
});

test('база SQLite целиком', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'zal-sqlite-'));
  const db = join(dir, 'pos.db');
  try {
    execFileSync('python3', ['-c', `
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
c.execute('create table menu_items (id integer primary key, title text, price real, category text)')
c.executemany('insert into menu_items(title,price,category) values (?,?,?)', [('Борщ',390,'Супы')] + [('Блюдо %d' % i, 100+i, 'Разное') for i in range(1,400)])
c.execute('create table goods (id integer primary key, name text, unit text, quantity real, description text)')
c.execute('insert into goods(name,unit,quantity,description) values (?,?,?,?)', ('Мука','кг',25,'x'*9000))
c.commit()
`, db]);
  } catch (e) {
    console.log('  (python3 с sqlite3 нет — проверка SQLite пропущена)');
    return;
  }
  const { sheets } = await D.readBundle([{ name: 'pos.db', bytes: new Uint8Array(readFileSync(db)) }]);
  rmSync(dir, { recursive: true, force: true });
  const got = understand(sheets);
  assert.equal(got.menu.length, 400);
  assert.deepEqual([got.menu[0].name, got.menu[0].price], ['Борщ', 390]);
  assert.deepEqual(got.stock.map((x) => [x.name, x.unit, x.quantity]), [['Мука', 'kg', 25]]);
  // Длинное поле — на страницах переполнения — прочитано целиком.
  const goods = sheets.find((s) => s.name === 'goods');
  assert.equal(goods.rows[1][4].length, 9000);
});

test('архив с разными файлами выгрузки', async () => {
  const zip = makeZip({
    'export/menu.csv': 'Наименование;Цена;Группа\r\nЭспрессо;150;Кофе\r\n',
    'export/staff.json': JSON.stringify([{ fio: 'Анна', position: 'Официант' }]),
    'export/readme.txt': 'просто текст',
    '__MACOSX/._menu.csv': 'мусор',
  });
  const { sheets } = await D.readBundle([{ name: 'base.zip', bytes: zip }]);
  const got = understand(sheets);
  assert.deepEqual(got.menu.map((x) => [x.name, x.price, x.category]), [['Эспрессо', 150, 'Кофе']]);
  assert.deepEqual(got.staff.map((x) => x.name), ['Анна']);
});

test('резервная копия сервера — понятный отказ', async () => {
  const { sheets, errors } = await D.readBundle([{ name: 'iiko.bak', bytes: enc('TAPE....') }]);
  assert.equal(sheets.length, 0);
  assert.match(errors[0], /резервная копия/);
});

test('техкарта заготовки: рецепт встаёт позиции склада, выход — по сумме', () => {
  const plan = I.planImport('recipes', [
    { dish: 'Соус', ingredient: 'Томаты', amount: 1, unit: 'kg', loss: 0, portions: 1, output: 0 },
    { dish: 'Соус', ingredient: 'Масло', amount: 200, unit: 'g', loss: 0, portions: 1, output: 0 },
    { dish: 'Соус', ingredient: 'Соус', amount: 1, unit: 'kg', loss: 0, portions: 1, output: 0 },
  ], { menu: [], stock: [{ id: 's', name: 'Соус', unit: 'kg' }, { id: 't', name: 'Томаты', unit: 'kg' }, { id: 'm', name: 'Масло', unit: 'kg' }] });
  assert.equal(plan.create.length, 1);
  const d = plan.create[0];
  assert.equal(d.prepared, true);
  assert.equal(d.output, 1.2);
  assert.equal(d.lines.length, 2);
  assert.equal(plan.errors.length, 1);
});

for (const [name, fn] of tests) {
  try {
    await fn();
    passed++;
  } catch (e) {
    console.error(`✗ ${name}\n  ${e && e.stack ? e.stack : e}`);
    process.exitCode = 1;
  }
}
console.log(`import-db: ${passed} из ${tests.length} проверок`);
