// «Для бухгалтера»: листы выгрузки и файл .xlsx (saas/console/accounting-export.js).
import assert from 'node:assert/strict';
import { writeFileSync, mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync } from 'node:child_process';
import { buildAccountingSheets, buildStockReportSheets, buildXlsx, checkTotal, isFiscalCheck, applyBasis, unfiscalized } from '../saas/console/accounting-export.js';
import { readXlsx } from '../saas/console/import-core.js';

let n = 0;
const ts = (iso) => ({ toDate: () => new Date(iso) });
const data = {
  sessions: [
    { id: 's1', status: 'closed', closedAt: ts('2026-11-14T10:00:00Z'), checkNumber: 101, tableName: 'Стол 1', discountPercent: 10,
      orderItems: [{ name: 'Латте', price: 200, qty: 2 }, { name: 'Кальян классика', price: 1500, qty: 1 }],
      paymentCash: 1860, paymentCard: 0, paymentTerminal: 0, tipsCash: 100, fiscalReceiptPrinted: true },
    { id: 's2', status: 'closed', closedAt: ts('2026-11-14T12:00:00Z'), checkNumber: 102, orderItems: [{ name: '=HYPERLINK("x")', price: 300, qty: 1 }],
      paymentTerminal: 300 },
    { id: 's3', status: 'closed', closedAt: ts('2026-11-14T13:00:00Z'), closedWithoutPayment: true, orderItems: [{ name: 'Чай', price: 100, qty: 1 }] },
    { id: 's4', status: 'closed', closedAt: ts('2026-11-14T14:00:00Z'), training: true, orderItems: [{ name: 'Учебный', price: 999, qty: 1 }], paymentCash: 999 },
  ],
  refunds: [{ id: 's1', refunded: true, refundedAt: ts('2026-11-14T15:00:00Z'), checkNumber: 101, refundedBy: 'Анна',
    orderItems: [{ name: 'Латте', price: 200, qty: 2 }] }],
  movements: [
    { type: 'receipt', createdAt: ts('2026-11-13T09:00:00Z'), itemName: 'Молоко', delta: 12, unit: 'l', reason: 'УПД №55 от ООО «Ферма»' },
    { type: 'writeoff', createdAt: ts('2026-11-13T09:00:00Z'), itemName: 'Молоко', delta: -1, unit: 'l' },
  ],
  shifts: [{ employeeName: 'Анна', startedAt: ts('2026-11-14T08:00:00Z'), endedAt: ts('2026-11-14T16:30:00Z') }],
  adjustments: [{ type: 'bonus', amount: 1000, employeeName: 'Анна', at: ts('2026-11-14T16:00:00Z'), comment: 'План' }],
};

// Сумма чека — как в «Обзоре»: скидка 10% только на латте, кальян без скидки.
assert.equal(checkTotal(data.sessions[0]), 400 - 40 + 1500); n++;

const sheets = buildAccountingSheets(data, { tz: 'Europe/Moscow' });
const by = Object.fromEntries(sheets.map((s) => [s.name, s.rows]));
assert.deepEqual(Object.keys(by), ['Сводка', 'Чеки', 'Продажи по позициям', 'Возвраты', 'Приходы по накладным', 'Смены сотрудников', 'Зарплата — корректировки',
  '1С — розничные продажи', '1С — оплаты по дням', '1С — номенклатура']); n++;
assert.equal(by['Чеки'].length, 1 + 2 + 1, 'без «закрыт без оплаты» и учебного чека'); n++;
assert.equal(by['Чеки'][1][0], '14.11.2026 13:00', 'время по поясу заведения'); n++;
assert.equal(by['Чеки'].at(-1)[3], 1860 + 300); n++;

// 1С: по дням, скидка разнесена по строкам, сумма дня = сумме чеков, НДС из меню.
{
  const s1c = buildAccountingSheets({ ...data, menu: { latte: { vat: 'vat22' }, hk: { vat: 'none', fiscalSubject: 'service' } } }, { tz: 'Europe/Moscow' });
  const b = Object.fromEntries(s1c.map((x) => [x.name, x.rows]));
  const sales = b['1С — розничные продажи'];
  assert.deepEqual(sales[0], ['Дата', 'Номенклатура', 'Количество', 'Цена, ₽', 'Сумма, ₽', 'Ставка НДС', 'Вид']); n++;
  const total = sales.slice(1).reduce((a, r) => a + r[4], 0);
  assert.equal(Math.round(total * 100) / 100, 1860 + 300, 'сумма продаж дня = сумма чеков (без учебных и без оплаты)'); n++;
  const latte = sales.find((r) => r[1] === 'Латте');
  assert.deepEqual(latte.slice(0, 5), ['14.11.2026', 'Латте', 2, 180, 360], 'скидка 10% на латте'); n++;
  assert.equal(sales.find((r) => r[1] === 'Кальян классика')[4], 1500, 'кальян без скидки'); n++;
  const pays = b['1С — оплаты по дням'];
  assert.deepEqual(pays[1], ['14.11.2026', 1860, 300, 0, 0, 2160]); n++;
  assert.ok(b['1С — номенклатура'].some((r) => r[0] === 'Латте'));
  const withVat = buildAccountingSheets({ ...data, sessions: [{ ...data.sessions[0], orderItems: [{ menuItemId: 'latte', name: 'Латте', price: 200, qty: 2 }] }],
    menu: { latte: { vat: 'vat22' } } }, { tz: 'Europe/Moscow' });
  assert.equal(Object.fromEntries(withVat.map((x) => [x.name, x.rows]))['1С — розничные продажи'][1][5], '22%'); n++;
  // Неровная скидка: копейки не теряются.
  const odd = buildAccountingSheets({ sessions: [{ status: 'closed', closedAt: ts('2026-11-15T10:00:00Z'), discountPercent: 7,
    orderItems: [{ name: 'А', price: 33.33, qty: 3 }, { name: 'Б', price: 17.17, qty: 1 }], paymentCash: 108 }] }, { tz: 'Europe/Moscow' });
  const oddSales = Object.fromEntries(odd.map((x) => [x.name, x.rows]))['1С — розничные продажи'];
  assert.equal(Math.round(oddSales.slice(1).reduce((a, r) => a + r[4], 0) * 100) / 100, checkTotal({ discountPercent: 7, orderItems: [{ name: 'А', price: 33.33, qty: 3 }, { name: 'Б', price: 17.17, qty: 1 }] })); n++;
}
assert.equal(by['Возвраты'].at(-1)[2], 400); n++;
assert.equal(by['Приходы по накладным'].length, 2, 'только приходы'); n++;
assert.equal(by['Смены сотрудников'][1][3], 8.5); n++;
assert.equal(by['Зарплата — корректировки'][1][2], 'Премия'); n++;
const summary = Object.fromEntries(by['Сводка'].slice(1));
assert.equal(summary['Выручка за вычетом возвратов, ₽'], 2160 - 400); n++;
assert.equal(summary['Картой и переводом, ₽'], 300); n++;

// Файл .xlsx: собирается и читается обратно (тот же разбор, что у «Переноса данных»).
const bytes = buildXlsx(sheets);
const back = await readXlsx(bytes);
assert.deepEqual(back.map((s) => s.name), Object.keys(by)); n++;
const checksBack = back.find((s) => s.name === 'Чеки').rows;
assert.equal(checksBack[0][0], 'Дата');
assert.equal(Number(checksBack[1][3]), 1860, 'числа — числами');
assert.equal(back.find((s) => s.name === 'Продажи по позициям').rows[3][2], '=HYPERLINK("x")', 'формула осталась текстом'); n++;

// Независимая проверка: файл открывает Python zipfile + XML-разбор (как Excel — по стандарту OOXML).
const dir = mkdtempSync(join(tmpdir(), 'acc-'));
const file = join(dir, 'export.xlsx');
writeFileSync(file, bytes);
const out = execFileSync('python3', ['-I', '-c', `
import zipfile, sys, xml.dom.minidom
z = zipfile.ZipFile(sys.argv[1])
assert z.testzip() is None
for n in z.namelist():
    if n.endswith('.xml') or n.endswith('.rels'): xml.dom.minidom.parseString(z.read(n))
print(len(z.namelist()))
`, file]).toString().trim();
assert.equal(Number(out), 5 + sheets.length); n++;
// Основа учёта: «только кассовые чеки» — пробитые на кассе и возвраты по ним.
assert.equal(isFiscalCheck({ fiscalReceiptPrinted: true }), true); n++;
assert.equal(isFiscalCheck({ fiscalAuto: { full: { ok: true } } }), true); n++;
assert.equal(isFiscalCheck({ fiscalAuto: { full: { error: 'касса отклонила' } } }), false); n++;
assert.equal(isFiscalCheck({}), false); n++;
// Возврат — тот же документ чека: флаг пробития у него свой, как при оплате.
const fdata = applyBasis({ ...data, refunds: [{ id: 'r1', refunded: true, fiscalReceiptPrinted: true }, { id: 'r2', refunded: true }] }, 'fiscal');
assert.deepEqual(fdata.sessions.map((s) => s.id), ['s1']); n++;
assert.deepEqual(fdata.refunds.map((s) => s.id), ['r1']); n++;
assert.equal(applyBasis(data, 'all'), data); n++;
const fsheets = buildAccountingSheets(data, { tz: 'Europe/Moscow', basis: 'fiscal' });
const fby = Object.fromEntries(fsheets.map((s) => [s.name, s.rows]));
const fsum = Object.fromEntries(fby['Сводка'].slice(1));
assert.equal(fsum['Чеков'], 1); n++;
assert.equal(fsum['Выручка по чекам, ₽'], 1860); n++;
assert.match(fsum['Учёт'], /пробитые на кассе/); n++;
assert.match(Object.fromEntries(by['Сводка'].slice(1))['Учёт'], /Все чеки/); n++;
// Не пробито: s2 (300 ₽); без оплаты и учебные не считаются.
assert.deepEqual(unfiscalized(data.sessions), { count: 1, sum: 300 }); n++;
// Приходы бухгалтеру: единицы по-русски, отменённого прихода нет.
{
  const at = new Date('2026-12-05T10:00:00Z');
  const book = Object.fromEntries(buildAccountingSheets({ ...data, movements: [
    { itemName: 'Картофель', unit: 'kg', type: 'receipt', delta: 10, reason: 'УПД 7', createdAt: at },
    { itemName: 'Ошибка', unit: 'kg', type: 'receipt', delta: 100, cancelled: true, createdAt: at },
  ] }, { tz: 'Europe/Moscow' }).map((x) => [x.name, x.rows]));
  assert.deepEqual(book['Приходы по накладным'].slice(1).map((r) => r.slice(1)), [['Картофель', 10, 'кг', 'УПД 7']]); n++;
}
// Отчёт по складу: поступления с суммой (г → кг × цена за кг), итоги, остатки.
{
  const at = (d) => new Date(`2026-12-${d}T10:00:00Z`);
  const rep = buildStockReportSheets({
    movements: [
      { itemId: 'm', itemName: 'Молоко', unit: 'ml', type: 'receipt', delta: 2000, unitCost: 90, supplier: 'ООО Ферма', reason: 'УПД 5', createdAt: at('05') },
      { itemId: 'c', itemName: 'Сыр', unit: 'g', type: 'receipt', delta: 500, unitCost: 800, createdAt: at('06') },
      { itemId: 'c', itemName: 'Сыр', unit: 'g', type: 'writeoff', delta: -120, reason: 'Продажа', createdAt: at('07') },
    ],
    items: [{ id: 'c', name: 'Сыр', unit: 'g', quantity: 380, costPrice: 800 }],
  }, { tz: 'Europe/Moscow' });
  const sh = Object.fromEntries(rep.map((x) => [x.name, x.rows]));
  assert.deepEqual(Object.keys(sh), ['Поступления', 'Итоги по позициям', 'Все движения', 'Остатки сейчас']); n++;
  assert.equal(sh['Поступления'][1][6], 180); n++; // 2 л × 90 ₽
  assert.equal(sh['Поступления'][2][6], 400); n++; // 0,5 кг × 800 ₽
  assert.deepEqual(sh['Поступления'].at(-1).slice(0, 7), ['Итого закупок, ₽', '', '', '', '', '', 580]); n++;
  const cheese = sh['Итоги по позициям'].find((r) => r[0] === 'Сыр');
  assert.deepEqual(cheese, ['Сыр', 'г', 500, 120, 400, 380]); n++;
  assert.equal(sh['Все движения'][3][1], 'Списание'); n++;
  assert.equal(sh['Остатки сейчас'][1][7], 304); n++; // 0,38 кг × 800
  assert.ok(buildXlsx(rep).length > 1000); n++;
  // Килограммы и литры — по-русски; отменённый приход виден, но в итогах его нет;
  // сменили граммы на килограммы — итог в нынешней единице.
  const kg = Object.fromEntries(buildStockReportSheets({
    movements: [
      { itemId: 'p', itemName: 'Картофель', unit: 'kg', type: 'receipt', delta: 10, unitCost: 50, createdAt: at('05') },
      { itemId: 'p', itemName: 'Картофель', unit: 'kg', type: 'receipt', delta: 100, unitCost: 50, cancelled: true, createdAt: at('06') },
      { itemId: 'p', itemName: 'Картофель', unit: 'kg', type: 'correction', delta: -100, cancelOf: 'x', createdAt: at('07') },
      { itemId: 'f', itemName: 'Мука', unit: 'g', type: 'receipt', delta: 2000, unitCost: 60, createdAt: at('05') },
      { itemId: 'f', itemName: 'Мука', unit: 'kg', type: 'writeoff', delta: -0.5, createdAt: at('08') },
    ],
    items: [{ id: 'p', name: 'Картофель', unit: 'kg', quantity: 10, costPrice: 50 }, { id: 'f', name: 'Мука', unit: 'kg', quantity: 1.5, costPrice: 60 }],
  }).map((x) => [x.name, x.rows]));
  assert.deepEqual(kg['Поступления'].slice(1, 3).map((r) => [r[1], r[3], r[5], r[6]]), [['Картофель', 'кг', 'кг', 500], ['Мука', 'г', 'кг', 120]]); n++;
  assert.equal(kg['Поступления'].at(-1)[6], 620); n++;
  assert.deepEqual(kg['Итоги по позициям'].slice(1), [['Картофель', 'кг', 10, 0, 500, 10], ['Мука', 'кг', 2, 0.5, 120, 1.5]]); n++;
  assert.deepEqual(kg['Все движения'].slice(1).map((r) => r[1]).filter((x) => /тмен/.test(x)), ['Приход (отменено)', 'Отмена']); n++;
  assert.deepEqual(kg['Остатки сейчас'].slice(1).map((r) => [r[0], r[3], r[6], r[7]]), [['Картофель', 'кг', 'кг', 500], ['Мука', 'кг', 'кг', 90]]); n++;
}
console.log(`accounting: ${n} проверок`);
