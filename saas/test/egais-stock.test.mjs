/**
 * «Остатки ЕГАИС» в кабинете: сверка — те же случаи, что у кассы
 * (test_saas/egais_stock_flow_test.dart), листы Excel, справки и карточка.
 *   node saas/test/egais-stock.test.mjs
 */
import assert from 'node:assert/strict';
import { egaisView, egaisSheets, egaisCardHtml, markTitle, marksOf } from '../console/egais-stock.js';

const GIN = '0300000000000000011', RUM = '0300000000000000022', BEER = '0300000000000000033';
const rest = (code, name, qty, { packed = true, ...more } = {}) => ({
  product: { alcCode: code, fullName: name, capacity: packed ? '0.7000' : '', unitType: packed ? 'Packed' : 'Unpacked', alcVolume: '40.000', productVCode: '229', producer: { FullName: 'ООО «Завод»', ShortName: 'Завод & сыновья' } }, qty, ...more });
const at = new Date(2027, 0, 1, 10, 5).getTime();
const docs = [
  { id: 'state', asks: {} },
  { id: 'wh', at, parts: 2, rows: [rest(GIN, 'Джин', 1, { f1: 'FA-1', f2: 'FB-1' })] },
  { id: 'wh_1', rows: [rest(GIN, 'Джин', 1, { f1: 'FA-2', f2: 'FB-2' })] },
  { id: 'wh_2', rows: [rest('9', 'Лишняя часть', 9)] },
  { id: 'shop', at, parts: 1, rows: [rest(GIN, 'Джин', 1), rest(RUM, 'Ром', 2), rest(BEER, 'Пиво', 3.5, { packed: false })] },
  { id: 'forms', 'FA-1': { 'Дата розлива': '05.10.2026', 'Производитель или импортёр': 'Завод <b>' }, 'FB-1': { 'Получили': '20' }, 'FA-9': { 'Дата розлива': 'чужая' } },
];
const item = (code, unit, quantity, more) => ({ id: code, name: `К ${code.slice(-2)}`, unit, quantity, codes: [code], ...more });
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
let n = 0;
const test = (name, fn) => { fn(); n++; console.log(`✓ ${name}`); };
const match = (stock) => Object.fromEntries(egaisView(docs, stock).match.map((m) => [m.name, [m.egais, m.kassa, m.state]]));

test('остатки собраны из частей, сверка — как в кассе', () => {
  const v = egaisView(docs);
  assert.deepEqual(v.wh.map((r) => [r.name, r.qty, r.f1, r.f2]), [['Джин', 1, 'FA-1', 'FB-1'], ['Джин', 1, 'FA-2', 'FB-2']]);
  assert.deepEqual(match([item(GIN, 'l', 0.7 * 2.5), item(BEER, 'l', 30)]), { Джин: [3, 2.5, 'same'], Ром: [2, null, 'none'], Пиво: [35, 30, 'less'] });
  assert.deepEqual(match([item(GIN, 'pcs', 5), item(RUM, 'kg', 2)]), { Джин: [3, 5, 'more'], Ром: [2, null, 'unknown'], Пиво: [35, null, 'none'] });
  // Один код у выключенного и действующего продукта — берём действующий.
  assert.equal(match([item(GIN, 'pcs', 3), item(GIN, 'pcs', 99, { active: false })]).Джин[1], 3);
  assert.equal(egaisView([{ id: 'state', asks: {} }]), null);
  assert.equal(egaisView([]), null);
});

test('Excel: номера справок и их содержание, коды — текстом', () => {
  const s = Object.fromEntries(egaisSheets(egaisView(docs, [item(GIN, 'pcs', 2)])).map((x) => [x.name, x.rows]));
  assert.deepEqual(Object.keys(s), ['Склад ЕГАИС', 'Торговый зал ЕГАИС', 'Сверка с кассой', 'Справки А и Б']);
  assert.deepEqual(s['Склад ЕГАИС'][1], ['Джин', GIN, 0.7, 40, '229', 'Завод & сыновья', 1, 'бут.', 'FA-1', 'FB-1']);
  assert.equal(s['Склад ЕГАИС'][0][6], 'Количество на 01.01.2027 10:05');
  assert.deepEqual(s['Торговый зал ЕГАИС'].find((r) => r[0] === 'Пиво').slice(6), [3.5, 'дал']);
  assert.deepEqual(s['Сверка с кассой'].find((r) => r[0] === 'Джин'), ['Джин', GIN, 2, 1, 3, 2, -1, 'бут.', 'К 11', 'в кассе меньше']);
  assert.deepEqual(s['Справки А и Б'], [['Справка', 'Вид', 'Продукция', 'Дата розлива', 'Производитель или импортёр', 'Получили'],
    ['FA-1', 'А', 'Джин', '05.10.2026', 'Завод <b>', ''], ['FB-1', 'Б', 'Джин', '', '', '20']]);
  for (const rows of Object.values(s)) for (const r of rows) assert.equal(r.length, rows[0].length);
});

test('карточка: справки на виду, поиск, чужой текст не становится разметкой', () => {
  const v = egaisView(docs, []);
  const html = (ui) => egaisCardHtml(v, { tab: 'wh', q: '', open: new Set(), marks: new Map(), allMarks: new Set(), ...ui }, esc);
  for (const t of ['А: FA-1', 'Б: FB-1', 'Завод &lt;b&gt;', 'Содержание придёт после запроса']) assert.ok(html().includes(t), t);
  assert.ok(!html().includes('Завод <b>'));
  assert.equal((html({ q: 'fb-2' }).match(/class="eg-lot"/g) || []).length, 1);
  assert.ok(html({ q: 'виски' }).includes('Ничего не нашлось'));
  assert.ok(html({ open: new Set([`wh|${GIN}|FB-1`]) }).includes('FB-1" open'));
  assert.ok(html({ shown: 1 }).includes('Показать ещё: 1') && !html().includes('f-eg-more'));
  assert.ok(html({ tab: 'match' }).includes('нет на складе кассы'));
  assert.ok(egaisCardHtml(null, {}, esc).includes('Запросить остатки'));
});
const MARK = `18710112345678${'0'.repeat(7)}${'A'.repeat(129)}`;
test('марки: серия и номер, где бутылка — те же слова, что в кассе', () => {
  assert.equal(markTitle(MARK), 'Серия 101, № 12345678');
  assert.equal(markTitle(`22N0000${'X'.repeat(55)}ABCDEF`), '22N0000X…ABCDEF');
  const acts = { T1: { kind: 'accepted' }, T2: { kind: 'accepted', shopAt: {} }, T3: { kind: 'rejected' } };
  const b = (o) => ({ amc: MARK, name: 'Джин', alcCode: GIN, f2RegId: 'FB-1', ...o });
  const day = new Date(2026, 11, 29, 21, 5).getTime();
  const list = marksOf([b({ regId: 'T1', waybillNo: 385 }), b({ regId: 'T2' }), b({ regId: 'T3' }), b({ inShop: true }), b({ status: 'writtenOff', writtenOffAt: day }),
    b({ status: 'writtenOff', writtenOffAt: day, proved: true, writeOffType: 'Порча' }), b({ rejected: 'нет марки' }), { amc: '' }], acts);
  assert.deepEqual(list.map((m) => m.place.text), ['списание не прошло: нет марки', 'в торговом зале', 'в торговом зале', 'на складе', 'вскрыта 29.12, ждём ответ ЕГАИС', 'списана 29.12', 'от накладной отказались']);
  const v = egaisView(docs);
  const sheet = egaisSheets(v, list).at(-1);
  assert.deepEqual([sheet.name, sheet.rows.length, sheet.rows[4]], ['Марки', 8, ['Джин', GIN, 'Серия 101, № 12345678', 'на складе', 'FB-1', '385', MARK]]);
  const key = `wh|${GIN}|FB-1`;
  const html = (marks, all = []) => egaisCardHtml(v, { tab: 'wh', q: '', open: new Set([key]), marks: new Map(marks), allMarks: new Set(all) }, esc);
  assert.ok(html([]).includes('Загружаю'));
  assert.ok(html([['f|FB-1', []]]).includes('Запросить марки'));
  const many = Array.from({ length: 25 }, () => list[0]);
  assert.equal((html([['f|FB-1', many]]).match(/f-eg-copy/g) || []).length, 10);
  assert.equal((html([['f|FB-1', many]], [key]).match(/f-eg-copy/g) || []).length, 25);
  assert.ok(!html([['f|FB-1', marksOf([b({ rejected: '<img src=x>' })])]]).includes('<img'));
});
console.log(`egais-stock: ${n} проверки`);
