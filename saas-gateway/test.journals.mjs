// Журналы для проверки (saas/console/journals.js): бланки за месяц по отметкам кассы.
import assert from 'node:assert/strict';
import { JOURNALS, buildJournal, degrees, monthTitle, shiftMonth } from '../saas/console/journals.js';

const at = (d, h, m = 0) => Date.UTC(2026, 11, d, h - 3, m);
const names = { a: 'Анна Иванова', b: 'Борис Кузнецов' };
const ctx = {
  month: '2026-12',
  tz: 'Europe/Moscow',
  nameOf: (id) => names[id] || '',
  postOf: (id) => (id === 'a' ? 'Официант' : ''),
  setup: {
    units: [{ id: 'c1', name: 'Холодильник', kind: 'cold' }, { id: 's1', name: 'Сухой склад', kind: 'store' }, { id: 'f1', name: 'Фритюр 1', kind: 'fryer' }],
    open: [{ id: 'o1', text: 'Проверить сроки' }, { id: 'o2', text: 'Включить вытяжку' }], close: [],
  },
  days: {
    '2026-12-02': {
      day: '2026-12-02', health: { b: { ok: false, at: at(2, 10), by: 'a' }, a: { ok: true, at: at(2, 9, 5), by: 'a' }, zz: { ok: true, at: at(2, 11) } },
      temps: { c1: { t: 4, at: 1 }, s1: { t: 19.5, h: 60, at: 1 }, old: { t: -18, at: 1, n: 'Старая камера', k: 'cold' } },
      fryer: { f1: { s: 'changed', at: at(2, 12), by: 'b' } }, open: { o1: { at: at(2, 9), by: 'a' } },
      dishes: { d2: { name: 'Борщ', made: at(2, 12), at: at(2, 12, 10), ok: false, note: 'пересолен', by: 'b' }, d1: { name: 'Солянка', made: at(2, 11), at: at(2, 11, 10), ok: true, by: 'a' } },
    },
    '2026-11-30': { day: '2026-11-30', health: { a: { ok: true, at: 1 } } },
  },
  receipts: [
    { type: 'receipt', itemName: 'Сливки', delta: 5, unit: 'l', supplier: 'Молочная база', reason: 'Накладная (по фото) № 15 от 02.12.2026, Молочная база', expiresAt: '2026-12-10', at: at(2, 9) },
    { type: 'receipt', itemName: 'Соль', delta: 1, unit: 'kg', at: at(2, 9) },
    { type: 'receipt', itemName: 'Сыр', delta: 1, unit: 'kg', expiresAt: '2026-12-10', cancelled: true, at: at(2, 9) },
  ],
};
const j = (k) => buildJournal(k, ctx);

for (const [id] of JOURNALS) {
  const x = j(id);
  assert.ok(x.title && x.rows.length, id);
  assert.ok(x.rows.every((r) => r.length === x.head.length), `${id}: в каждой строке столько же граф, сколько в шапке`);
}
assert.deepEqual(j('health').rows.map((r) => [r[0], r[2], r[3], r[6], r[7]]), [
  [1, 'Анна Иванова', 'Официант', 'допущен', 'Анна Иванова, 09:05'], [2, 'Борис Кузнецов', '', 'отстранён', 'Анна Иванова, 10:00'], [3, 'Сотрудник удалён', '', 'допущен', '11:00']]);
assert.equal(j('health').rows[1][4], '', 'отстранённому «нет признаков» не пишем');
assert.equal(j('cold').head.length, 33, '№, оборудование и 31 день');
assert.deepEqual(j('cold').rows.map((r) => [r[1], r[3]]), [['Холодильник', '+4'], ['Старая камера', '−18']], 'убранное оборудование остаётся в бланке');
assert.deepEqual(j('store').rows.map((r) => r[3]), ['+19,5 / 60']);
assert.deepEqual(j('fryer').rows, [['02.12.2026', 'Фритюр 1', '12:00', 'жир заменён', 'Борис Кузнецов']]);
assert.deepEqual(j('dishes').rows.map((r) => [r[2], r[4]]), [['Солянка', 'разрешено'], ['Борщ', 'не допущено']]);
assert.deepEqual(j('incoming').rows.map((r) => [r[1], r[6], r[7], r[9]]), [['Сливки', '5 л', '15', 'до 10.12.2026']], 'без срока и отменённые — не в журнале');
assert.deepEqual(j('checks').rows, [['02.12.2026', 'Открытие', '1 из 2', 'Включить вытяжку', 'Анна Иванова, 09:00']]);
// Пустой месяц и мусор в базе бланк не роняют.
for (const [id] of JOURNALS) assert.deepEqual(buildJournal(id, { ...ctx, days: { '2026-12-01': { health: 5, temps: [], dishes: null, open: 'x' } }, receipts: [], setup: {} }).rows, [], id);
assert.deepEqual([degrees(0), degrees(-18.04), degrees(undefined)], ['0', '−18', '']);
assert.deepEqual([monthTitle('2026-12'), shiftMonth('2026-12', 1), shiftMonth('2026-01', -1)], ['декабрь 2026', '2027-01', '2025-12']);
console.log('journals: ok');
