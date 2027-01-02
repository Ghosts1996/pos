// «Для бухгалтера»: выгрузка за период одним файлом Excel (.xlsx) — продажи,
// чеки с видами оплаты, возвраты, приходы по накладным, смены сотрудников и
// корректировки зарплаты. Excel, «1С: загрузка из табличного документа» и
// бухгалтерские сервисы открывают такой файл без настроек. Листы «1С — …» —
// в виде табличных частей «Отчёта о розничных продажах» и справочника номенклатуры.
// Чистые функции без DOM и сети — их проверяет saas-gateway/test.accounting.mjs.

const toDate = (v) => {
  if (!v) return null;
  if (v instanceof Date) return v;
  if (typeof v.toDate === 'function') return v.toDate();
  if (typeof v.toMillis === 'function') return new Date(v.toMillis());
  if (typeof v === 'number') return new Date(v);
  if (typeof v.seconds === 'number') return new Date(v.seconds * 1000);
  const d = new Date(v);
  return Number.isNaN(d.getTime()) ? null : d;
};
// Как в «Обзоре» кабинета (BILL_TOBACCO_RE в console.js) и на кассе.
export const BILL_TOBACCO_RE = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар/i;
const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const num = (n) => (Number.isFinite(Number(n)) ? Number(n) : 0);

/** «14.11.2026 21:05» в поясе заведения. */
export function fmtDateTime(v, tz = 'Europe/Moscow') {
  const d = toDate(v);
  if (!d) return '';
  return new Intl.DateTimeFormat('ru-RU', { timeZone: tz, day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' })
    .format(d).replace(',', '');
}

/** Скидка чека, 0…100 % — рамки как в кассе (clampPercent). */
const discountOf = (s) => Math.min(100, Math.max(0, num(s.discountPercent)));

/** Скидка не действует никогда: обслуживание, доставка, недобор депозита стола (PromoPolicy.never на кассе). */
const NO_PROMO = new Set(['zalpos_service', 'zalpos_delivery', 'zalpos_table_deposit']);

/** Сумма чека — как на кассе и в «Обзоре» (sessionBill): позиции минус скидка, кальяны без скидки. */
export function checkTotal(s, excludeTobacco = true, tobaccoRe = BILL_TOBACCO_RE) {
  let total = 0;
  let promoBase = 0;
  for (const i of Array.isArray(s.orderItems) ? s.orderItems : []) {
    const sum = r2(num(i.price) * num(i.qty));
    total += sum;
    if (!(NO_PROMO.has(i.menuItemId) || (excludeTobacco && (i.noPromo === true || tobaccoRe.test(String(i.name || '')))))) promoBase += sum;
  }
  // В целых копейках — как касса (billAfterDiscount в lib/utils/parse.dart).
  return (Math.round(total * 100) - Math.round((Math.round(promoBase * 100) * discountOf(s)) / 100)) / 100;
}

/** Чек пробит на кассе (54-ФЗ): при оплате ушёл на ККТ или в её очередь,
 *  у доставки — автоматический чек (fiscalAuto: предоплата или полный расчёт). */
export function isFiscalCheck(s) {
  if (!s || typeof s !== 'object') return false;
  if (s.fiscalReceiptPrinted === true) return true;
  const a = s.fiscalAuto && typeof s.fiscalAuto === 'object' ? s.fiscalAuto : null;
  return !!(a && ['full', 'prepay'].some((k) => a[k] && typeof a[k] === 'object' && a[k].ok === true));
}

/** Основа учёта: 'all' — все чеки (общая), 'fiscal' — только пробитые на кассе. */
export const ACC_BASES = ['all', 'fiscal'];
export const accBasis = (v) => (v === 'fiscal' ? 'fiscal' : 'all');
export const ACC_BASIS_LABEL = { all: 'Все чеки (общая бухгалтерия)', fiscal: 'Только чеки, пробитые на кассе (54-ФЗ)' };

/** Данные выгрузки по основе учёта: в «фискальной» — только пробитые чеки и их возвраты. */
export function applyBasis(data, basis) {
  if (accBasis(basis) !== 'fiscal') return data;
  return { ...data, sessions: (data.sessions || []).filter(isFiscalCheck), refunds: (data.refunds || []).filter(isFiscalCheck) };
}

/** Сколько оплаченных чеков не пробито на кассе: { count, sum }. */
export function unfiscalized(sessions, excludeTobacco = true, tobaccoRe = BILL_TOBACCO_RE) {
  let count = 0;
  let sum = 0;
  for (const s of sessions || []) {
    if (!s || s.status !== 'closed' || s.closedWithoutPayment || s.training === true || isFiscalCheck(s)) continue;
    count++;
    sum += checkTotal(s, excludeTobacco, tobaccoRe);
  }
  return { count, sum: r2(sum) };
}

/**
 * Листы выгрузки. data: { sessions (закрытые за период), refunds (возвраты за
 * период), movements (движения склада за период), shifts (смены сотрудников),
 * adjustments (корректировки зарплаты) }. Возвращает [{ name, rows }], первая
 * строка — заголовки.
 */
export function buildAccountingSheets(data, { tz = 'Europe/Moscow', excludeTobacco = true, tobaccoRe, basis = 'all' } = {}) {
  data = applyBasis(data || {}, basis);
  const sessions = (data.sessions || []).filter((s) => s && s.status === 'closed' && !s.closedWithoutPayment && s.training !== true);
  const refunds = (data.refunds || []).filter((s) => s && s.refunded === true && !s.closedWithoutPayment && s.training !== true);

  const checks = [['Дата', 'Чек', 'Стол / заказ', 'Сумма, ₽', 'Скидка, %', 'Наличные, ₽', 'Карта (СБП/перевод), ₽', 'Терминал, ₽', 'Агрегатор, ₽', 'Агрегатор', 'За счёт заведения, ₽', 'Чаевые, ₽', 'Фискальный чек']];
  const items = [['Дата', 'Чек', 'Позиция', 'Количество', 'Цена, ₽', 'Сумма, ₽']];
  let sumChecks = 0;
  for (const s of sessions.slice().sort((a, b) => (toDate(a.closedAt) || 0) - (toDate(b.closedAt) || 0))) {
    const total = checkTotal(s, excludeTobacco, tobaccoRe);
    sumChecks += total;
    const no = String(s.checkNumber || s.number || s.id || '');
    checks.push([fmtDateTime(s.closedAt, tz), no, String(s.tableName || s.tableId || s.orderNumber || ''), total, num(s.discountPercent),
      r2(s.paymentCash), r2(s.paymentCard), r2(s.paymentTerminal), r2(s.paymentAggregator), String(s.aggregatorName || ''),
      r2(s.paymentComp), r2(num(s.tipsCash) + num(s.tipsCard)), s.fiscalReceiptPrinted ? 'да' : 'нет']);
    for (const i of Array.isArray(s.orderItems) ? s.orderItems : []) {
      items.push([fmtDateTime(s.closedAt, tz), no, String(i.name || ''), num(i.qty), r2(i.price), r2(num(i.price) * num(i.qty))]);
    }
  }
  checks.push(['Итого', '', '', r2(sumChecks), '', '', '', '', '', '', '', '', '']);

  const ret = [['Дата возврата', 'Чек', 'Сумма возврата, ₽', 'Кто оформил', 'Причина']];
  let sumRefunds = 0;
  for (const s of refunds) {
    const total = checkTotal(s, excludeTobacco, tobaccoRe);
    sumRefunds += total;
    ret.push([fmtDateTime(s.refundedAt, tz), String(s.checkNumber || s.number || s.id || ''), total, String(s.refundedBy || ''), String(s.refundReason || '')]);
  }
  ret.push(['Итого', '', r2(sumRefunds), '', '']);

  const rec = [['Дата', 'Позиция', 'Количество', 'Ед.', 'Основание (накладная)']];
  for (const m of (data.movements || []).filter((x) => x && x.type === 'receipt' && x.cancelled !== true)) {
    rec.push([fmtDateTime(m.createdAt, tz), String(m.itemName || ''), num(m.delta), SHOW_UNIT[m.unit] || String(m.unit || ''), String(m.reason || '')]);
  }

  const sh = [['Сотрудник', 'Начало', 'Конец', 'Часов', 'Отмечено без интернета']];
  for (const x of data.shifts || []) {
    const a = toDate(x.startedAt);
    const b = toDate(x.endedAt);
    const hours = a && b ? r2((b - a) / 3600000) : '';
    sh.push([String(x.employeeName || x.employeeId || ''), fmtDateTime(a, tz), fmtDateTime(b, tz), hours,
      x.offlineTap === true || (x.syncedAt && a && toDate(x.syncedAt) - a > 120000) ? 'да' : 'нет']);
  }

  const adj = [['Дата', 'Сотрудник', 'Вид', 'Сумма, ₽', 'Комментарий', 'Отменена']];
  const KIND = { bonus: 'Премия', penalty: 'Штраф', advance: 'Аванс', payout: 'Выплата', correction: 'Корректировка' };
  for (const x of data.adjustments || []) {
    adj.push([fmtDateTime(x.at || x.createdAt, tz), String(x.employeeName || x.employeeId || ''), KIND[x.type] || String(x.type || ''),
      r2(x.amount), String(x.comment || ''), x.cancelled === true || x.cancelledAt ? 'да' : 'нет']);
  }

  const summary = [['Показатель', 'Значение'], ['Учёт', ACC_BASIS_LABEL[accBasis(basis)]],
    ['Чеков', sessions.filter((s) => !s.refundOf).length], ['Выручка по чекам, ₽', r2(sumChecks)], ['Возвраты, ₽', r2(sumRefunds)],
    ['Выручка за вычетом возвратов, ₽', r2(sumChecks - sumRefunds)],
    ['Наличными, ₽', r2(sessions.reduce((a, s) => a + num(s.paymentCash), 0))],
    ['Картой и переводом, ₽', r2(sessions.reduce((a, s) => a + num(s.paymentCard) + num(s.paymentTerminal), 0))],
    ['Через агрегаторы, ₽', r2(sessions.reduce((a, s) => a + num(s.paymentAggregator), 0))]];
  // Депозиты и долги гостей (касса): оплачено внесённым раньше и отдано в долг.
  const depSum = r2(sessions.reduce((a, s) => a + num(s.paymentDeposit), 0));
  const debtSum = r2(sessions.reduce((a, s) => a + num(s.paymentDebt), 0));
  if (depSum) summary.push(['С депозитов гостей, ₽', depSum]);
  if (debtSum) summary.push(['Отдано в долг, ₽', debtSum]);

  const for1c = build1cSheets(sessions, data.menu || null, { tz, excludeTobacco, tobaccoRe });

  return [
    { name: 'Сводка', rows: summary },
    { name: 'Чеки', rows: checks },
    { name: 'Продажи по позициям', rows: items },
    { name: 'Возвраты', rows: ret },
    { name: 'Приходы по накладным', rows: rec },
    { name: 'Смены сотрудников', rows: sh },
    { name: 'Зарплата — корректировки', rows: adj },
    ...for1c,
  ];
}

// ------------------------------------------------------------- листы для 1С

// Ставка НДС позиции меню (FiscalVatRate в кассе) → как в 1С.
const VAT_1C = { none: 'Без НДС', vat0: '0%', vat5: '5%', vat7: '7%', vat10: '10%', vat20: '20%', vat22: '22%' };

/** «21.11.2026» в поясе заведения. */
export function fmtDay(v, tz = 'Europe/Moscow') {
  const d = toDate(v);
  return d ? new Intl.DateTimeFormat('ru-RU', { timeZone: tz, day: '2-digit', month: '2-digit', year: 'numeric' }).format(d) : '';
}

/**
 * Листы в виде табличных частей документов 1С («Загрузить из файла» /
 * «Загрузка данных из табличного документа»):
 *  • «1С — розничные продажи»: по дням — номенклатура, количество, цена,
 *    сумма со скидкой, ставка НДС (для «Отчёта о розничных продажах»).
 *    Скидка чека разнесена по строкам так же, как на кассе (кальяны и
 *    позиции «без скидок» — без скидки), сумма дня = сумма чеков дня.
 *  • «1С — оплаты по дням»: наличные, безналичные, агрегаторы, за счёт заведения.
 *  • «1С — номенклатура»: наименование, ед., ставка НДС, вид (товар/услуга).
 * menu — { id: позиция меню } (ставка НДС и вид); без него ставка пустая.
 */
export function build1cSheets(sessions, menu, { tz = 'Europe/Moscow', excludeTobacco = true, tobaccoRe = BILL_TOBACCO_RE } = {}) {
  const days = new Map(); // день → { lines: Map(ключ → {name, vat, kind, qty, sum}), total, pay }
  const items = new Map(); // наименование → {vat, kind}
  const vatOf = (i) => {
    const m = (menu && i.menuItemId && menu[i.menuItemId]) || null;
    return m && VAT_1C[m.vat] ? VAT_1C[m.vat] : '';
  };
  const kindOf = (i) => {
    const m = (menu && i.menuItemId && menu[i.menuItemId]) || null;
    const subj = m ? String(m.fiscalSubject || '') : '';
    return ['service', 'job', 'deposit', 'other'].includes(subj) || i.menuItemId === 'zalpos_delivery' || i.menuItemId === 'zalpos_service' ? 'Услуга' : 'Товар';
  };
  for (const s of sessions) {
    const day = fmtDay(s.closedAt, tz);
    if (!day) continue;
    if (!days.has(day)) days.set(day, { lines: new Map(), total: 0, pay: { cash: 0, card: 0, agg: 0, comp: 0 } });
    const d = days.get(day);
    const disc = discountOf(s);
    d.total += checkTotal(s, excludeTobacco, tobaccoRe);
    d.pay.cash += num(s.paymentCash);
    d.pay.card += num(s.paymentCard) + num(s.paymentTerminal);
    d.pay.agg += num(s.paymentAggregator);
    d.pay.comp += num(s.paymentComp);
    for (const i of Array.isArray(s.orderItems) ? s.orderItems : []) {
      const qty = num(i.qty);
      if (qty <= 0) continue;
      const name = String(i.name || '').trim() || 'Позиция';
      const noDisc = NO_PROMO.has(i.menuItemId) || (excludeTobacco && (i.noPromo === true || tobaccoRe.test(name)));
      const sum = num(i.price) * qty * (noDisc ? 1 : 1 - disc / 100);
      const vat = vatOf(i);
      const kind = kindOf(i);
      const key = `${name}\u0000${vat}`;
      const line = d.lines.get(key) || { name, vat, kind, qty: 0, sum: 0 };
      line.qty += qty;
      line.sum += sum;
      d.lines.set(key, line);
      if (!items.has(name)) items.set(name, { vat, kind });
    }
  }
  const sales = [['Дата', 'Номенклатура', 'Количество', 'Цена, ₽', 'Сумма, ₽', 'Ставка НДС', 'Вид']];
  const pays = [['Дата', 'Наличные, ₽', 'Безналичные (карта, СБП, терминал), ₽', 'Агрегаторы, ₽', 'За счёт заведения, ₽', 'Итого выручка, ₽']];
  const order = [...days.keys()].sort((a, b) => a.split('.').reverse().join('').localeCompare(b.split('.').reverse().join('')));
  for (const day of order) {
    const d = days.get(day);
    const lines = [...d.lines.values()].sort((a, b) => a.name.localeCompare(b.name, 'ru'));
    for (const l of lines) l.sum = r2(l.sum);
    // Копейки от разнесения скидки — в самую большую строку: сумма дня = сумме чеков.
    const diff = r2(r2(d.total) - lines.reduce((a, l) => a + l.sum, 0));
    if (diff && lines.length) { const big = lines.reduce((a, l) => (l.sum > a.sum ? l : a)); big.sum = r2(big.sum + diff); }
    for (const l of lines) sales.push([day, l.name, r2(l.qty), l.qty ? r2(l.sum / l.qty) : 0, l.sum, l.vat, l.kind]);
    pays.push([day, r2(d.pay.cash), r2(d.pay.card), r2(d.pay.agg), r2(d.pay.comp), r2(d.total)]);
  }
  const nom = [['Наименование', 'Единица', 'Ставка НДС', 'Вид номенклатуры']];
  for (const [name, x] of [...items.entries()].sort((a, b) => a[0].localeCompare(b[0], 'ru'))) nom.push([name, 'шт', x.vat, x.kind]);
  return [
    { name: '1С — розничные продажи', rows: sales },
    { name: '1С — оплаты по дням', rows: pays },
    { name: '1С — номенклатура', rows: nom },
  ];
}

// ------------------------------------------------------------- .xlsx без библиотек

const XML_ESC = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' };
// Управляющие символы Excel не открывает — убираем; формулы (=, +, -, @ в начале
// строки) не нужны и опасны (CSV/XLSX-инъекция) — такие строки идут как текст.
const xmlText = (s) => String(s).replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '').replace(/[&<>"]/g, (c) => XML_ESC[c]);
const colName = (i) => { let s = ''; for (let n = i + 1; n > 0; n = Math.floor((n - 1) / 26)) s = String.fromCharCode(65 + ((n - 1) % 26)) + s; return s; };

function sheetXml(rows) {
  const body = rows.map((row, r) => `<row r="${r + 1}">${row.map((v, c) => {
    const ref = `${colName(c)}${r + 1}`;
    if (typeof v === 'number' && Number.isFinite(v)) return `<c r="${ref}"><v>${v}</v></c>`;
    if (v === '' || v === null || v === undefined) return '';
    const style = r === 0 ? ' s="1"' : /\n/.test(String(v)) ? ' s="2"' : '';
    return `<c r="${ref}" t="inlineStr"${style}><is><t xml:space="preserve">${xmlText(v)}</t></is></c>`;
  }).join('')}</row>`).join('');
  const widths = (rows[0] || []).map((_, c) => {
    const longest = (v) => Math.max(...String(v ?? '').split('\n').map((x) => x.length));
    const w = Math.min(60, Math.max(10, ...rows.slice(0, 200).map((row) => longest(row[c]) + 2)));
    return `<col min="${c + 1}" max="${c + 1}" width="${w}" customWidth="1"/>`;
  }).join('');
  return `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>${widths ? `<cols>${widths}</cols>` : ''}<sheetData>${body}</sheetData></worksheet>`;
}

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xEDB88320 ^ (c >>> 1) : c >>> 1; t[n] = c >>> 0; }
  return t;
})();
function crc32(bytes) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xFF] ^ (c >>> 8);
  return (c ^ 0xFFFFFFFF) >>> 0;
}

/** ZIP без сжатия (store) — Excel его открывает. files: [{ name, data: Uint8Array }]. */
function zipStore(files) {
  const enc = new TextEncoder();
  const parts = [];
  const central = [];
  let offset = 0;
  for (const f of files) {
    const name = enc.encode(f.name);
    const crc = crc32(f.data);
    const head = new DataView(new ArrayBuffer(30));
    head.setUint32(0, 0x04034b50, true); head.setUint16(4, 20, true); head.setUint16(6, 0x0800, true);
    head.setUint16(8, 0, true); head.setUint32(14, crc, true); head.setUint32(18, f.data.length, true);
    head.setUint32(22, f.data.length, true); head.setUint16(26, name.length, true);
    parts.push(new Uint8Array(head.buffer), name, f.data);
    const cd = new DataView(new ArrayBuffer(46));
    cd.setUint32(0, 0x02014b50, true); cd.setUint16(4, 20, true); cd.setUint16(6, 20, true); cd.setUint16(8, 0x0800, true);
    cd.setUint32(16, crc, true); cd.setUint32(20, f.data.length, true); cd.setUint32(24, f.data.length, true);
    cd.setUint16(28, name.length, true); cd.setUint32(42, offset, true);
    central.push(new Uint8Array(cd.buffer), name);
    offset += 30 + name.length + f.data.length;
  }
  const cdSize = central.reduce((a, b) => a + b.length, 0);
  const end = new DataView(new ArrayBuffer(22));
  end.setUint32(0, 0x06054b50, true); end.setUint16(8, files.length, true); end.setUint16(10, files.length, true);
  end.setUint32(12, cdSize, true); end.setUint32(16, offset, true);
  const all = [...parts, ...central, new Uint8Array(end.buffer)];
  const out = new Uint8Array(all.reduce((a, b) => a + b.length, 0));
  let p = 0;
  for (const a of all) { out.set(a, p); p += a.length; }
  return out;
}

/** Книга Excel из листов [{ name, rows }] → Uint8Array (.xlsx). */
/** Отчёт по складу за период — листы Excel. movements — строки журнала
 *  inventoryMovements; items — позиции склада (для остатков). Цена закупки
 *  (unitCost) — за кг / л / шт, количество в журнале — в г / мл / шт. */
export const MOVE_LABEL = {
  receipt: 'Приход', writeoff: 'Списание', production: 'Производство', count: 'Ревизия', correction: 'Корректировка',
  refund: 'Возврат в склад', transfer: 'Перемещение', processing: 'Разделка', sale: 'Продажа',
};
const BASE_UNIT = { g: 'кг', kg: 'кг', ml: 'л', l: 'л', pcs: 'шт' };
const SHOW_UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
const perBase = (unit) => (unit === 'g' || unit === 'ml' ? 1000 : 1);

export function buildStockReportSheets({ movements = [], items = [] }, { tz = 'Europe/Moscow', from, to } = {}) {
  const ms = (v) => { const d = toDate(v); return d ? d.getTime() : 0; };
  // Отменённая строка и её отмена вместе дают ноль: в итоги не идут, а в
  // списке всех движений остаются с пометкой.
  const every = movements.filter((m) => m && Number.isFinite(Number(m.delta)))
    .sort((a, b) => ms(a.createdAt) - ms(b.createdAt));
  const list = every.filter((m) => m.cancelled !== true && !m.cancelOf);
  const rec = [['Дата', 'Позиция', 'Количество', 'Ед.', 'Цена закупки', 'За', 'Сумма, ₽', 'Поставщик', 'Основание', 'Годен до', 'Кто провёл']];
  let recSum = 0;
  for (const m of list.filter((x) => x.type === 'receipt' && Number(x.delta) > 0)) {
    const cost = Number(m.unitCost) || 0;
    const sum = cost ? r2((Number(m.delta) / perBase(m.unit)) * cost) : '';
    if (sum) recSum += sum;
    rec.push([fmtDateTime(m.createdAt, tz), String(m.itemName || ''), num(m.delta), SHOW_UNIT[m.unit] || String(m.unit || ''),
      cost ? r2(cost) : '', cost ? BASE_UNIT[m.unit] || '' : '', sum, String(m.supplier || ''), String(m.reason || ''),
      String(m.expiresAt || ''), String(m.employeeName || '')]);
  }
  rec.push([]);
  rec.push(['Итого закупок, ₽', '', '', '', '', '', r2(recSum)]);

  const all = [['Дата', 'Операция', 'Позиция', 'Изменение', 'Ед.', 'Остаток после', 'Причина', 'Кто']];
  for (const m of every) {
    all.push([fmtDateTime(m.createdAt, tz), `${m.cancelOf ? 'Отмена' : MOVE_LABEL[m.type] || String(m.type || '')}${m.cancelled === true ? ' (отменено)' : ''}`, String(m.itemName || ''), num(m.delta),
      SHOW_UNIT[m.unit] || String(m.unit || ''), m.resultingQty === undefined ? '' : num(m.resultingQty),
      String(m.reason || ''), String(m.employeeName || '')]);
  }

  // Единицу продукта могли сменить (граммы → килограммы): складываем в той,
  // в которой он учитывается сейчас.
  const left = new Map((items || []).map((i) => [String(i.id), i]));
  const by = new Map();
  for (const m of list) {
    const id = String(m.itemId || m.itemName || '');
    const it = left.get(id);
    const same = it && BASE_UNIT[it.unit] && BASE_UNIT[it.unit] === BASE_UNIT[m.unit];
    const unit = same ? it.unit : m.unit;
    const k = same || !it ? id : `${id}|${unit}`;
    const x = by.get(k) || { name: String(m.itemName || ''), unit, inc: 0, out: 0, cost: 0 };
    const d = (Number(m.delta) || 0) * (perBase(x.unit) / perBase(m.unit));
    if (d > 0) x.inc += d; else x.out -= d;
    if (m.type === 'receipt' && d > 0 && Number(m.unitCost) > 0) x.cost += (Number(m.delta) / perBase(m.unit)) * Number(m.unitCost);
    by.set(k, x);
  }
  const sum = [['Позиция', 'Ед.', 'Пришло', 'Ушло', 'Закуплено на, ₽', 'Остаток сейчас']];
  for (const [k, x] of [...by.entries()].sort((a, b) => a[1].name.localeCompare(b[1].name, 'ru'))) {
    const it = left.get(k);
    sum.push([x.name, SHOW_UNIT[x.unit] || String(x.unit || ''), num(x.inc), num(x.out), x.cost ? r2(x.cost) : '', it ? num(it.quantity) : '']);
  }

  const stock = [['Позиция', 'Категория', 'Остаток', 'Ед.', 'Минимум', 'Цена закупки', 'За', 'Стоимость остатка, ₽']];
  for (const i of [...(items || [])].filter((x) => x && x.active !== false).sort((a, b) => String(a.name || '').localeCompare(String(b.name || ''), 'ru'))) {
    const cost = Number(i.costPrice) || 0;
    stock.push([String(i.name || ''), String(i.category || ''), num(i.quantity), SHOW_UNIT[i.unit] || String(i.unit || ''), num(i.minQuantity || 0),
      cost ? r2(cost) : '', cost ? BASE_UNIT[i.unit] || '' : '', cost ? r2(((Number(i.quantity) || 0) / perBase(i.unit)) * cost) : '']);
  }
  const head = from && to ? `Период: ${fmtDateTime(from, tz).slice(0, 10)} — ${fmtDateTime(new Date(+to - 1), tz).slice(0, 10)}` : '';
  if (head) { rec.unshift([head]); all.unshift([head]); sum.unshift([head]); }
  return [
    { name: 'Поступления', rows: rec },
    { name: 'Итоги по позициям', rows: sum },
    { name: 'Все движения', rows: all },
    { name: 'Остатки сейчас', rows: stock },
  ];
}

export function buildXlsx(sheets) {
  const enc = new TextEncoder();
  const safeName = (s, i) => (String(s).replace(/[\\/?*[\]:]/g, ' ').slice(0, 31) || `Лист${i + 1}`);
  const files = [
    { name: '[Content_Types].xml', data: enc.encode(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>${sheets.map((_, i) => `<Override PartName="/xl/worksheets/sheet${i + 1}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`).join('')}</Types>`) },
    { name: '_rels/.rels', data: enc.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>') },
    { name: 'xl/workbook.xml', data: enc.encode(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>${sheets.map((s, i) => `<sheet name="${xmlText(safeName(s.name, i))}" sheetId="${i + 1}" r:id="rId${i + 1}"/>`).join('')}</sheets></workbook>`) },
    { name: 'xl/_rels/workbook.xml.rels', data: enc.encode(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">${sheets.map((_, i) => `<Relationship Id="rId${i + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${i + 1}.xml"/>`).join('')}<Relationship Id="rId${sheets.length + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>`) },
    { name: 'xl/styles.xml', data: enc.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border/></borders><cellStyleXfs count="1"><xf/></cellStyleXfs><cellXfs count="3"><xf/><xf fontId="1" applyFont="1"/><xf applyAlignment="1"><alignment wrapText="1" vertical="top"/></xf></cellXfs></styleSheet>') },
    ...sheets.map((s, i) => ({ name: `xl/worksheets/sheet${i + 1}.xml`, data: enc.encode(sheetXml(s.rows)) })),
  ];
  return zipStore(files);
}
