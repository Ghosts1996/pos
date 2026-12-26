/**
 * «Перенос данных» → «Скачать»: меню, склад, техкарты, сотрудники, скидочные
 * карты и схема зала — одним файлом Excel. Столбцы те же, что понимает
 * загрузка (import-core.js): файл можно поправить и загрузить обратно, отдать
 * в другую точку сети или в новое заведение. Имён и телефонов гостей здесь нет.
 *
 * Чистые функции, без обращений к базе. Тест — saas/test/export-core.test.mjs:
 * выгрузили → загрузили → получили то же самое.
 */
import { STATION, VAT, SUBJECT, SOFT_EXCISE, modsText, nameKey, parseNumber } from './import-core.js';

const UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
const SHAPE = { rect: 'Квадратный', circle: 'Круглый', long: 'Длинный', oval: 'Овальный', corner: 'Угловой', bar: 'Барная стойка' };
const POSITION = { waiter: 'Официант', hookah_master: 'Мастер миксов', bartender: 'Бармен', cook: 'Повар', host: 'Хостес', universal: 'Универсал' };
const HALL_HEAD = ['Зона', 'Что', 'Название', 'Мест', 'Форма', 'Поворот', 'X', 'Y', 'Точки', 'Чеков за столом', 'Цена часа', 'Депозит стола'];

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const round = (v, k = 1000) => Math.round(num(v) * k) / k;
const text = (v) => String(v ?? '').replace(/\r\n?/g, '\n').trim();
const byName = (a, b) => text(a.name).localeCompare(text(b.name), 'ru', { numeric: true });
const yes = (v) => (v ? 'да' : '');
const mapOf = (list) => new Map((list || []).map((x) => [x.id, x]));
const numRu = (v) => String(round(v)).replace('.', ',');

/** «24.12.2026 03:10» — на какую минуту остатки в файле. */
export function stampOf(date = new Date()) {
  const p = (n) => String(n).padStart(2, '0');
  return `${p(date.getDate())}.${p(date.getMonth() + 1)}.${date.getFullYear()} ${p(date.getHours())}:${p(date.getMinutes())}`;
}

/** Разделы по порядку: раздел, под ним его подкатегории. */
function categoryPlaces(categories) {
  const cats = mapOf(categories);
  const order = (c) => (c ? num(c.order) : 1e9);
  return (id) => {
    const c = cats.get(id);
    const parent = c && c.parentId ? cats.get(c.parentId) : null;
    const top = parent || c;
    return {
      top: top ? text(top.name) : 'Без раздела', sub: parent ? text(c.name) : '', station: STATION[(top && top.kind) || ''] || '',
      sort: [order(top), top ? text(top.name) : '', parent ? 1 + order(c) : 0],
    };
  };
}

const subjectOf = (m) => (m.fiscalSubject === 'excise' && m.exciseKind === 'soft' ? SOFT_EXCISE : SUBJECT[m.fiscalSubject] || '');
/** Бонус сотруднику за продажу: «5 %» или «50 ₽». */
const bonusOf = (m) => (num(m.staffBonusPct) > 0 ? `${numRu(m.staffBonusPct)} %` : num(m.staffBonus) > 0 ? `${numRu(m.staffBonus)} ₽` : '');

function menuSheet({ categories, menu, stock }) {
  const place = categoryPlaces(categories);
  const names = { stock: mapOf(stock), menu: mapOf(menu) };
  const look = { stockName: (id) => (names.stock.get(id) || {}).name, menuName: (id) => (names.menu.get(id) || {}).name };
  const rows = menu.map((m) => ({ m, p: place(m.categoryId) }))
    .sort((a, b) => a.p.sort[0] - b.p.sort[0] || a.p.sort[1].localeCompare(b.p.sort[1], 'ru') || a.p.sort[2] - b.p.sort[2] || byName(a.m, b.m));
  return {
    name: 'Меню',
    rows: [
      ['Категория', 'Подкатегория', 'Название', 'Цена', 'Описание', 'Выход', 'Цех', 'В продаже', 'Цена на доставку', 'НДС', 'Предмет расчёта', 'Название в чеке', 'На вес', 'По часам', 'Позиция 18+', 'Бонус сотруднику', 'Добавки', 'Фото'],
      ...rows.map(({ m, p }) => [
        p.top, p.sub, text(m.name), round(m.price, 100), text(m.description),
        num(m.weight) > 0 && !m.inventoryItemId ? `${numRu(m.weight)} ${UNIT[m.weightUnit] || 'г'}` : '',
        p.station, m.available === false ? 'нет' : 'да', num(m.deliveryPrice) > 0 ? round(m.deliveryPrice, 100) : '',
        VAT[m.vat] || '', subjectOf(m), text(m.fiscalName), yes(m.byWeight === true), yes(m.hourly === true), yes(m.tobacco === true), bonusOf(m),
        modsText(m.modifierGroups, look), text(m.imageUrl),
      ]),
    ],
  };
}

/** Все коды продукта одной ячейкой: первый — главный. */
const codesText = (i) => {
  const seen = new Set();
  return [i.gtin, ...(Array.isArray(i.codes) ? i.codes : [])].filter((c) => typeof c === 'string' && c.trim()).map((c) => c.trim())
    .filter((c) => { const k = c.replace(/^0+/, ''); if (seen.has(k)) return false; seen.add(k); return true; }).join(', ');
};

function stockSheet({ stock }, at) {
  return {
    name: 'Склад',
    rows: [
      ['Продукт', 'Категория', 'Единица', `Остаток на ${stampOf(at)}`, 'Цена закупки за кг, л, шт', 'Мин. остаток', 'Штрихкод', 'Маркировка', 'Готовим под заказ', 'Посуда'],
      ...[...stock].sort((a, b) => text(a.category).localeCompare(text(b.category), 'ru') || byName(a, b)).map((i) => [
        text(i.name), text(i.category), UNIT[i.unit] || 'шт', round(i.quantity), num(i.costPrice) > 0 ? round(i.costPrice, 100) : '',
        num(i.minQuantity) > 0 ? round(i.minQuantity) : '', codesText(i), yes(i.isMarked === true), yes(i.madeToOrder === true), yes(i.ware === true),
      ]),
    ],
  };
}

/** Строки техкарт: блюда, позиции прямо со склада (бутылка, пачка) и заготовки. */
function recipeSheet({ menu, stock }) {
  const items = mapOf(stock);
  const out = [];
  const line = (dish, what, c, extra) => {
    const it = items.get(c.inventoryItemId);
    if (!it || !(num(c.weight) > 0)) return;
    out.push([dish, what, text(it.name), round(c.weight), UNIT[c.weightUnit] || 'г', num(c.lossPercent) > 0 ? round(c.lossPercent, 100) : '', ...extra]);
  };
  const done = new Set();
  for (const m of [...menu].sort(byName)) {
    // Два блюда с одним названием при загрузке стали бы одним с двойной нормой.
    const k = nameKey(m.name);
    const lines = (m.components || []).length ? m.components
      : m.inventoryItemId ? [{ inventoryItemId: m.inventoryItemId, weight: num(m.weight) || 1, weightUnit: num(m.weight) ? m.weightUnit : (items.get(m.inventoryItemId) || {}).unit }] : [];
    if (!lines.length || done.has(k)) continue;
    done.add(k);
    for (const c of lines) line(text(m.name), 'блюдо', c, [Math.max(1, Math.trunc(num(m.recipePortions)) || 1), '']);
  }
  for (const i of [...stock].sort(byName)) {
    for (const c of i.recipe || []) line(text(i.name), 'заготовка', c, ['', num(i.recipeOutput) > 0 ? round(i.recipeOutput) : '']);
  }
  return { name: 'Техкарты', rows: [['Блюдо', 'Блюдо или заготовка', 'Продукт', 'Количество', 'Единица', 'Отход, %', 'Порций в техкарте', 'Выход заготовки'], ...out] };
}

function staffSheet({ staff }) {
  const role = (e) => {
    const job = POSITION[e.position] || POSITION.universal;
    return e.role === 'admin' ? (e.position && e.position !== 'universal' ? `Администратор, ${job.toLowerCase()}` : 'Администратор') : job;
  };
  return { name: 'Сотрудники', rows: [['Имя', 'Должность'], ...staff.filter((e) => text(e.name)).sort(byName).map((e) => [text(e.name), role(e)])] };
}

function cardsSheet({ cards }) {
  return {
    name: 'Скидочные карты',
    rows: [['Номер карты', 'Скидка, %', 'Действует'],
      ...[...cards].sort((a, b) => text(a.cardNumber).localeCompare(text(b.cardNumber), 'ru', { numeric: true }))
        .map((c) => [text(c.cardNumber), round(c.discountPercent, 100), c.active === false ? 'нет' : 'да'])],
  };
}

// ---------------------------------------------------------------- схема зала

/** Двери и лестницы лежат вместе с подписями: поле kind и свои размеры. */
const FIXTURE = {
  door: { name: 'дверь', shapes: { single: 'Обычная', double: 'Двойная', slide: 'Раздвижная', arch: 'Проём' } },
  stairs: { name: 'лестница', shapes: { path: 'По линии', spiral: 'Винтовая' } },
};
function fixtureOf(l) {
  if (!FIXTURE[l.kind]) return {};
  return { kind: l.kind, shape: FIXTURE[l.kind].shapes[l.shape] ? l.shape : Object.keys(FIXTURE[l.kind].shapes)[0], angle: round(l.angle, 10), mirror: l.mirror === true, w: round(l.w, 10) || 78, len: round(l.len, 10) || 104,
    ...(Array.isArray(l.points) && l.points.length >= 4 ? { points: l.points.map((v) => round(v, 10)) } : {}) };
}

/** Столы, стены и подписи из базы → план по зонам (как у «Схемы зала по фото»). */
export function hallPlanOf({ tables = [], walls = [], labels = [] }) {
  const zones = new Map();
  const zone = (name) => {
    const key = text(name);
    if (!zones.has(key)) zones.set(key, { name: key, tables: [], walls: [], labels: [] });
    return zones.get(key);
  };
  for (const t of [...tables].filter((x) => x.id !== 'takeaway').sort(byName)) {
    zone(t.zone).tables.push({
      name: text(t.name), x: round(t.x, 1e4), y: round(t.y, 1e4), seats: Math.max(1, Math.round(num(t.seats) || 4)),
      shape: SHAPE[t.shape] ? t.shape : 'rect', rotation: ((Math.round(num(t.rotation)) % 4) + 4) % 4,
      ...(num(t.maxOpenSessions) > 0 ? { checks: Math.round(num(t.maxOpenSessions)) } : {}),
      ...(num(t.hourlyPrice) > 0 ? { hourlyPrice: round(t.hourlyPrice, 100) } : {}),
      ...(num(t.deposit) > 0 ? { deposit: round(t.deposit, 100) } : {}),
    });
  }
  for (const w of walls) if ((w.points || []).length >= 4) zone(w.zone).walls.push({ points: w.points.map((v) => round(v, 10)), closed: w.closed === true });
  for (const l of labels) if (text(l.text)) zone(l.zone).labels.push({ text: text(l.text), x: round(l.x, 10), y: round(l.y, 10), ...fixtureOf(l) });
  return { zones: [...zones.values()].sort((a, b) => b.tables.length - a.tables.length) };
}

function hallSheet(plan) {
  const rows = [HALL_HEAD];
  for (const z of plan.zones) {
    for (const t of z.tables) rows.push([z.name, 'стол', t.name, t.seats, SHAPE[t.shape], t.rotation || '', t.x, t.y, '', t.checks || '', t.hourlyPrice || '', t.deposit || '']);
    for (const w of z.walls) rows.push([z.name, w.closed ? 'комната' : 'стена', '', '', '', '', '', '', w.points.join(' ')]);
    for (const l of z.labels) {
      if (l.kind) rows.push([z.name, FIXTURE[l.kind].name, l.text, '', FIXTURE[l.kind].shapes[l.shape], l.angle || '', l.x, l.y, `${l.len} ${l.w}${(l.points || []).map((v) => ` ${v}`).join('')}${l.mirror ? ' зеркально' : ''}`]);
      else rows.push([z.name, 'подпись', l.text, '', '', '', l.x, l.y]);
    }
  }
  return { name: 'Схема зала', rows };
}

/** Лист «Схема зала» из нашего файла → план или null, если это не он. */
export function hallPlanFromSheet(sheet) {
  const rows = (sheet && sheet.rows) || [];
  const same = (cell, h) => text(cell).toLowerCase() === h.toLowerCase();
  const hi = rows.slice(0, 10).findIndex((r) => ['Зона', 'Что', 'Форма', 'X', 'Y'].every((h) => (r || []).some((c) => same(c, h))));
  if (hi < 0) return null;
  const col = (name) => rows[hi].findIndex((c) => same(c, name));
  const at = Object.fromEntries(HALL_HEAD.map((h) => [h, col(h)]));
  const get = (r, h) => (at[h] < 0 ? '' : text(r[at[h]]));
  const n = (r, h) => parseNumber(get(r, h));
  const zones = new Map();
  for (const r of rows.slice(hi + 1)) {
    const what = get(r, 'Что').toLowerCase();
    if (!what) continue;
    const name = get(r, 'Зона');
    if (!zones.has(name)) zones.set(name, { name, tables: [], walls: [], labels: [] });
    const z = zones.get(name);
    if (what === 'стол') {
      const shape = Object.keys(SHAPE).find((k) => SHAPE[k].toLowerCase() === get(r, 'Форма').toLowerCase()) || 'rect';
      z.tables.push({
        name: get(r, 'Название'), seats: n(r, 'Мест') || 4, shape, rotation: n(r, 'Поворот') || 0, x: n(r, 'X') || 0, y: n(r, 'Y') || 0,
        checks: n(r, 'Чеков за столом') || 0, hourlyPrice: n(r, 'Цена часа') || 0, deposit: n(r, 'Депозит стола') || 0,
      });
    } else if (what === 'стена' || what === 'комната') {
      const points = get(r, 'Точки').split(/[\s;]+/).map(parseNumber).filter((v) => v != null);
      if (points.length >= 4) z.walls.push({ points: points.slice(0, points.length - (points.length % 2)), closed: what === 'комната' });
    } else if (Object.values(FIXTURE).some((f) => f.name === what)) {
      const kind = Object.keys(FIXTURE).find((k) => FIXTURE[k].name === what), shapes = FIXTURE[kind].shapes;
      const [len, w, ...points] = get(r, 'Точки').split(/\s+/).map(parseNumber).filter((v) => v != null);
      z.labels.push({ text: get(r, 'Название') || what[0].toUpperCase() + what.slice(1), x: n(r, 'X') || 0, y: n(r, 'Y') || 0,
        ...fixtureOf({ kind, shape: Object.keys(shapes).find((k) => shapes[k].toLowerCase() === get(r, 'Форма').toLowerCase()), angle: n(r, 'Поворот') || 0, len, w, points, mirror: /зеркально/i.test(get(r, 'Точки')) }) });
    } else if (what === 'подпись') z.labels.push({ text: get(r, 'Название'), x: n(r, 'X') || 0, y: n(r, 'Y') || 0 });
  }
  const plan = { zones: [...zones.values()].filter((z) => z.tables.length || z.walls.length || z.labels.length) };
  return plan.zones.length ? plan : null;
}

// ---------------------------------------------------------------- вся выгрузка

/** Что есть в заведении — для списка с галочками. */
export function exportParts(data) {
  const dishes = data.menu.filter((m) => (m.components || []).length || m.inventoryItemId).length;
  const preps = data.stock.filter((i) => (i.recipe || []).length).length;
  const tables = data.hall.zones.reduce((n, z) => n + z.tables.length, 0);
  return [
    { id: 'menu', label: 'Меню', count: data.menu.length, note: 'разделы, цены, описания, граммовка, добавки, цеха, НДС, ссылки на фото' },
    { id: 'stock', label: 'Склад', count: data.stock.length, note: 'остатки, цены закупки, минимальные остатки, штрихкоды' },
    { id: 'recipes', label: 'Техкарты', count: dishes + preps, note: preps ? `блюд — ${dishes}, заготовок — ${preps}` : 'состав блюд, отход, порции' },
    { id: 'staff', label: 'Сотрудники', count: data.staff.length, note: 'имя и должность, без PIN-кодов' },
    { id: 'cards', label: 'Скидочные карты', count: data.cards.length, note: 'номера и проценты' },
    { id: 'hall', label: 'Схема зала', count: tables, note: 'столы, места, стены и подписи — встанут на те же места' },
  ];
}

/** Листы Excel для выбранных частей. */
export function buildExportSheets(data, ids, at = new Date()) {
  const make = {
    menu: () => menuSheet(data), stock: () => stockSheet(data, at), recipes: () => recipeSheet(data),
    staff: () => staffSheet(data), cards: () => cardsSheet(data), hall: () => hallSheet(data.hall),
  };
  return Object.keys(make).filter((k) => ids.includes(k)).map((k) => make[k]());
}

/** Имя файла: «ZalPOS Кафе у моря 2026-12-24.xlsx» — без знаков, которые не примет диск. */
export function exportFileName(venue, ext = 'xlsx', at = new Date()) {
  const name = text(venue).replace(/[\\/:*?"<>|\n]+/g, ' ').replace(/\s+/g, ' ').slice(0, 60).trim();
  const p = (n) => String(n).padStart(2, '0');
  return `ZalPOS ${name ? `${name} ` : ''}${at.getFullYear()}-${p(at.getMonth() + 1)}-${p(at.getDate())}.${ext}`;
}
