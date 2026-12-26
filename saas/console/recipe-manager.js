// Кабинет · «Склад» → «Рецепты и заготовки»: из чего состоит блюдо или
// заготовка, себестоимость и фудкост на лету, «Приготовить». То же, что
// вкладка «Рецепты» склада на кассе. Пишет сервер (saas-gateway/stock-recipes.js),
// считает recipe-math.js — теми же правилами, что касса и сервер.
//
// Модуль не знает о кабинете: всё нужное приходит параметрами, поэтому его
// проверяет e2e-stock-cabinet.js отдельно.

import {
  UNIT, PRICE_UNIT, num, inPrice, parseNum, fmt, rub, fieldNum, plural, newOp, searchWords, searchHay,
  ICON, field, stopText, keepLock, mountSheet,
} from './stock-ui.js';
import { printSheet } from './journals.js';
import {
  FAMILY, unitOf, convert, isPrepared, gross, preparedRecipe, revOf, lineCost, recipeCost, noPriceItems, draws, enoughFor, contains, lineProblem,
} from './recipe-math.js';

const ROWS = 40;
const MAX_LINES = 100;
/** Склад в кг и литрах — граммовку удобнее писать в граммах и миллилитрах. */
const handy = (u) => ({ kg: 'g', l: 'ml' }[u] || unitOf(u));
const pctText = (x) => `${fmt(x, x < 10 ? 1 : 0)} %`;
const products = (n) => `${n} ${plural(n, 'продукт', 'продукта', 'продуктов')}`;
const portionsText = (n) => `${fmt(n)} ${plural(n, 'порцию', 'порции', 'порций')}`;

/** Что показать о рецепте блюда: себестоимость порции, фудкост, ошибки, запас. */
export function dishInfo(d, stock) {
  const bad = d.lines.map((l) => lineProblem(l, stock)).filter(Boolean);
  const whole = d.lines.length && d.lines.every((l) => stock[l.itemId]) ? recipeCost(d.lines, stock) : null;
  const cost = whole === null ? null : whole / d.portions;
  const left = enoughFor(d.lines, stock);
  return { bad, cost, pct: cost !== null && num(d.price) > 0 ? (cost / d.price) * 100 : null, left: left ? Math.floor(left.n * d.portions) : null };
}

const VIEWS = [
  ['all', 'Все', () => true],
  ['none', 'Без техкарты', (x) => !x.lines.length],
  ['price', 'Нет цены закупки', (x) => x.lines.length > 0 && !x.info.bad.length && x.info.cost === null],
  ['bad', 'С ошибками', (x) => x.info.bad.length > 0],
];

/**
 * deps: { esc, call(body) → данные, confirm(text, opts) → bool, toast(text), redraw(),
 *   onSaved() — рецепты или остатки изменились, openItem(id, form) — карточка
 *   продукта в «Остатках», threshold() — порог фудкоста, % }.
 */
/** Технологическая карта на бумагу: на кухню и для проверки. */
export function techCardHtml({ name, dish, portions, output, unit, lines, byWeight }, have, venue, today, esc) {
  const n = dish ? Math.max(1, num(portions) || 1) : 1;
  const q = (v, u) => `${fmt(v)} ${UNIT[u]}`;
  const rows = lines.map((l) => {
    const g = gross(l.qty, l.loss);
    return `<tr><td>${esc((have[l.itemId] || {}).name || 'Продукт удалён')}</td>${n > 1 ? `<td>${q(g / n, l.unit)}</td><td>${q(l.qty / n, l.unit)}</td>` : ''}<td>${q(g, l.unit)}</td><td>${l.loss > 0 ? fmt(l.loss) : ''}</td><td>${q(l.qty, l.unit)}</td></tr>`;
  }).join('');
  const what = byWeight ? 'кг' : 'порц.';
  const total = dish ? `${fmt(n)} ${what}` : num(output) > 0 ? q(num(output), unit) : 'не указан';
  return `<h1>Технологическая карта: ${esc(name)}</h1><p>${esc(venue)}, ${esc(today)}. Выход: ${total}</p>
    <table class="jr-table"><thead><tr><th>Продукт</th>${n > 1 ? `<th>Брутто на 1 ${what}</th><th>Нетто на 1 ${what}</th>` : ''}<th>Брутто${n > 1 ? ` на ${total}` : ''}</th><th>Отход, %</th><th>Нетто${n > 1 ? ` на ${total}` : ''}</th></tr></thead><tbody>${rows}</tbody></table>
    <p style="margin-top:6mm">Приготовление:</p>${'<p style="border-bottom:.3mm solid #000;height:7mm;margin:0"></p>'.repeat(5)}
    <p class="jr-sign" style="margin-top:8mm">Ответственный ______________________ / ______________________ /</p>`;
}

export function createRecipeManager(deps) {
  const { esc, call, toast } = deps;
  const confirm = keepLock(deps.confirm);
  let data = null; // { dishes, categories }
  let error = '';
  let loading = null;
  let stale = false; // пока шла загрузка, попросили свежее
  let items = [];
  let stock = {};
  let canEdit = false;
  let tab = 'dish';
  let view = 'all';
  let q = '';
  let all = false;
  let sheet = null;

  const load = () => {
    if (loading) return loading;
    error = '';
    loading = call({ action: 'recipes' })
      .then((r) => { data = r; }, (e) => { error = e?.message || 'Техкарты не загрузились'; })
      .then(() => {
        loading = null;
        // Пока ждали ответ, данные успели поменяться: ответ уже старый.
        if (stale) { stale = false; return load(); }
        deps.redraw();
        if (sheet) sheet.live();
      });
    return loading;
  };
  const reload = () => { if (loading) stale = true; return load(); };

  // -------------------------------------------------------------- список
  const catNames = () => {
    const by = Object.fromEntries((data ? data.categories : []).map((c) => [c.id, c]));
    return Object.fromEntries(Object.values(by).map((c) => [c.id, by[c.parentId] ? `${by[c.parentId].name} · ${c.name}` : c.name]));
  };
  const catOrder = () => {
    const list = data ? data.categories : [];
    const ids = new Set(list.map((c) => c.id));
    const sort = (a, b) => a.order - b.order || a.name.localeCompare(b.name, 'ru');
    const out = [];
    for (const top of list.filter((c) => !ids.has(c.parentId)).sort(sort)) out.push(top.id, ...list.filter((c) => c.parentId === top.id).sort(sort).map((c) => c.id));
    return Object.fromEntries(out.map((id, i) => [id, i]));
  };
  const byName = (a, b) => String(a.name || '').localeCompare(String(b.name || ''), 'ru');
  const matches = (hay) => searchWords(q).every((w) => hay.includes(w));
  const itemUnit = (x) => unitOf(x && x.unit);

  const dishRow = (d) => {
    const { info } = d;
    const one = d.lines[0];
    const what = !d.lines.length ? 'не списывает склад — добавьте техкарту'
      : d.simple ? `${esc((stock[one.itemId] || {}).name || 'продукт удалён')}, ${fmt(one.qty)} ${UNIT[one.unit]}`
        : `${products(d.lines.length)}${d.portions > 1 ? ` · техкарта на ${d.byWeight ? `${fmt(d.portions)} кг` : portionsText(d.portions)}` : ''}`;
    const left = info.left === null ? '' : info.left > 0 ? ` · хватит на ${fmt(info.left)}` : ' · продуктов не хватает';
    return `<div class="stk-row rcp-row${d.available ? '' : ' off'}" data-rec="${esc(d.id)}">
      <button type="button" class="stk-name"><b>${esc(d.name)}</b><small>${what}${left}${d.available ? '' : ' · в стоп-листе'}</small>${info.bad.length ? `<small class="bad">${esc(info.bad[0])}${info.bad.length > 1 ? ` и ещё ${info.bad.length - 1}` : ''}</small>` : ''}</button>
      <span class="rcp-cost${d.lines.length && info.cost === null ? ' none' : ''}">${info.cost !== null ? rub(info.cost) : d.lines.length ? 'нет цены' : '—'}</span>
      <span class="rcp-pct${info.pct !== null && info.pct >= deps.threshold() ? ' bad' : ''}">${info.pct === null ? '' : pctText(info.pct)}</span>
      <span class="rcp-price">${num(d.price) > 0 ? `${fmt(d.price, 2)} ₽${d.byWeight ? '/кг' : ''}` : ''}</span></div>`;
  };

  /** Себестоимость заготовки, ₽ за кг, литр или штуку. */
  const prepCost = (r, unit) => {
    const whole = r.lines.every((l) => stock[l.itemId]) ? recipeCost(r.lines, stock) : null;
    const out = inPrice(num(r.output), unit);
    return whole === null || !(out > 0) ? null : whole / out;
  };
  const prepRow = (x) => {
    const r = preparedRecipe(x);
    const u = itemUnit(x);
    const cost = prepCost(r, u);
    const bad = r.lines.map((l) => lineProblem(l, stock)).filter(Boolean);
    return `<div class="stk-row rcp-row prep${x.active === false ? ' off' : ''}" data-rec="${esc(x.id)}">
      <button type="button" class="stk-name"><b>${esc(x.name || '')}</b><small>${products(r.lines.length)} → ${fmt(r.output)} ${UNIT[u]}${r.madeToOrder ? ' · под заказ' : ''}</small>${bad.length ? `<small class="bad">${esc(bad[0])}</small>` : ''}</button>
      <span class="rcp-cost${cost === null ? ' none' : ''}">${cost === null ? 'нет цены' : `${fmt(cost, 2)} ₽/${PRICE_UNIT[u]}`}</span>
      <span class="stk-qty${num(x.quantity) < -1e-6 ? ' bad' : ''}">${r.madeToOrder && Math.abs(num(x.quantity)) < 1e-6 ? '—' : `${fmt(x.quantity)} ${UNIT[u]}`}</span>
      ${canEdit && !r.madeToOrder ? `<button type="button" class="btn btn-ghost rcp-make" data-make="${esc(x.id)}">Приготовить</button>` : '<span></span>'}</div>`;
  };

  function html(list, opts = {}) {
    items = list || [];
    stock = Object.fromEntries(items.map((x) => [x.id, x]));
    if (opts.canEdit !== undefined) canEdit = !!opts.canEdit;
    const head = (sub, tools = '') => `<div class="stk-head"><div><b>Техкарты и заготовки</b><div class="small muted">${sub}</div></div>${tools}</div>`;
    if (!data) {
      return `<div class="card stk rcp">${head('Из чего состоит блюдо и сколько оно стоит')}${error
        ? `<p class="small bad" role="alert">${esc(error)}</p><button type="button" class="btn btn-ghost" id="rcp-retry" style="width:auto">Повторить</button>` : '<div class="spinner"></div>'}</div>`;
    }
    const prepared = items.filter(isPrepared);
    const names = catNames();
    const order = catOrder();
    const place = (d) => (order[d.categoryId] === undefined ? 1e6 : order[d.categoryId]);
    const dishes = data.dishes.map((d) => ({ ...d, info: dishInfo(d, stock) }));
    const counts = Object.fromEntries(VIEWS.map(([k, , t]) => [k, dishes.filter(t).length]));
    if (view !== 'all' && !counts[view]) view = 'all';
    const test = VIEWS.find((v) => v[0] === view)[2];
    const inside = (lines) => lines.map((l) => (stock[l.itemId] || {}).name || '').join(' ');
    const shown = tab === 'dish'
      ? dishes.filter(test).filter((d) => matches(searchHay(d.name, names[d.categoryId] || '', inside(d.lines)))).sort((a, b) => place(a) - place(b) || byName(a, b))
      : prepared.filter((x) => matches(searchHay(x.name || '', x.category || '', inside(preparedRecipe(x).lines)))).sort(byName);
    const cut = shown.slice(0, all || q ? 1000 : ROWS);
    let last = null;
    const rows = cut.map((x) => {
      if (tab !== 'dish') return prepRow(x);
      const section = names[x.categoryId] || 'Без раздела';
      const title = section === last ? '' : `<div class="rcp-cat">${esc(section)}</div>`;
      last = section;
      return title + dishRow(x);
    }).join('');
    const empty = tab === 'prep' && !prepared.length
      ? 'Заготовок пока нет. Соус, тесто, маринад — всё, что готовите заранее, а потом кладёте в блюда.'
      : tab === 'dish' && !dishes.length ? 'В меню пока нет блюд. Добавьте их на кассе («Меню») или перенесите из прежней системы («Перенос данных»).' : 'Ничего не нашлось.';
    const tabBtn = (k, label, n) => `<button type="button" role="tab" aria-selected="${tab === k}" data-rtab="${k}" class="${tab === k ? 'on' : ''}">${label} <i>${n}</i></button>`;
    return `<div class="card stk rcp">
      ${head(tab === 'dish' ? 'Продали блюдо — продукты по техкарте спишутся сами' : 'Приготовили — продукты спишутся, заготовка придёт на склад',
    canEdit ? '<div class="stk-tools"><button type="button" class="btn btn-ghost" id="rcp-new">Новая заготовка</button></div>' : '')}
      <div class="rcp-tabs" role="tablist" aria-label="Техкарты">${tabBtn('dish', 'Блюда', dishes.length)}${tabBtn('prep', 'Заготовки', prepared.length)}</div>
      <div class="stk-filter"><input id="rcp-q" type="search" placeholder="${tab === 'dish' ? 'Блюдо или продукт из техкарты' : 'Заготовка или продукт'}" value="${esc(q)}" aria-label="Поиск по техкартам" autocomplete="off">
        ${tab === 'dish' ? `<div class="stk-chips">${VIEWS.filter(([k]) => k === 'all' || counts[k] > 0).map(([k, label]) => `<button type="button" data-rview="${k}" class="${view === k ? 'on' : ''}" aria-pressed="${view === k}">${label} <i>${counts[k]}</i></button>`).join('')}</div>` : ''}</div>
      ${cut.length ? `<div class="stk-row rcp-row head${tab === 'prep' ? ' prep' : ''}" aria-hidden="true">${tab === 'dish' ? '<span>Блюдо</span><span>Себестоимость</span><span>Фудкост</span><span>Цена</span>' : '<span>Заготовка</span><span>Себестоимость</span><span>На складе</span><span></span>'}</div>${rows}`
    : `<p class="small muted" style="margin:10px 0 0">${empty}</p>`}
      ${shown.length > cut.length ? `<button type="button" class="btn btn-ghost stk-more" id="rcp-more" style="width:auto">Показать все · ${shown.length}</button>` : ''}
    </div>`;
  }

  function bind(root) {
    if (!root) return;
    const on = (sel, fn) => root.querySelectorAll(sel).forEach((n) => { n.onclick = (e) => fn(n, e); });
    if (!data && !error && !loading) load();
    on('#rcp-retry', () => { load(); deps.redraw(); });
    const search = root.querySelector('#rcp-q');
    if (search) {
      // Перерисовка возвращает в поле прежний текст; поиск сбросили — чистим.
      if (search.value !== q) search.value = q;
      search.oninput = () => { q = search.value; deps.redraw(); };
    }
    on('[data-rtab]', (n) => { tab = n.dataset.rtab; q = ''; all = false; view = 'all'; deps.redraw(); });
    on('[data-rview]', (n) => { view = n.dataset.rview; all = false; deps.redraw(); });
    on('#rcp-more', () => { all = true; deps.redraw(); });
    on('#rcp-new', () => openNew());
    on('[data-make]', (n, e) => { e.stopPropagation(); openPrepared(n.dataset.make, true); });
    on('.rcp-row[data-rec]', (n) => (tab === 'dish' ? openDish(n.dataset.rec) : openPrepared(n.dataset.rec)));
    if (sheet) sheet.live();
  }

  // ------------------------------------------------------------ редактор
  const editable = (r) => ({
    lines: r.lines.map((l) => ({ itemId: l.itemId, qty: l.qty > 0 ? fieldNum(l.qty) : '', unit: l.unit, loss: l.loss > 0 ? fieldNum(l.loss) : '' })),
    portions: String(r.portions || 1), output: num(r.output) > 0 ? fieldNum(r.output) : '', madeToOrder: r.madeToOrder === true,
  });

  /** kind: dish | prepared; id пустой — новая заготовка; make — сразу «Приготовить». */
  function openEditor({ kind, id = '', make = false }) {
    if (sheet) sheet.shut();
    const dish = kind === 'dish';
    const isNew = !id;
    const src = () => (dish ? (data ? data.dishes.find((d) => d.id === id) : null) : stock[id] || null);
    const saved = () => (dish ? src() : preparedRecipe(src() || {}));
    if (!isNew && !src()) return;
    let was = isNew ? { lines: [], output: 0, madeToOrder: false } : saved();
    let rev = revOf(was);
    let ed = editable(was);
    let dirty = false;
    let busy = false;
    let found = [];
    const fresh = {}; // продукты, заведённые прямо отсюда: снимок базы придёт чуть позже
    const createOp = newOp();
    let createdId = '';
    const known = () => ({ ...fresh, ...stock });

    const w = mountSheet({ label: isNew ? 'Новая заготовка' : `Техкарта: ${src().name || ''}`, cls: 'rcp-sheet', onClose: () => { sheet = null; } });
    const perKg = dish && src().byWeight;
    w.card.innerHTML = `<div class="stk-top"><div class="stk-title"></div><button type="button" class="stk-x" aria-label="Закрыть">${ICON.close}</button></div>
      <div class="stk-tiles"></div><div class="stk-acts"></div>
      <form class="stk-form rcp-make-form" hidden novalidate></form>
      <form class="rcp-form" novalidate>
        ${isNew ? `<div class="stk-grid rcp-newf">${field('Название', '<input name="name" type="text" maxlength="120" autocomplete="off" placeholder="например, Соус томатный">', '', 'wide')}
          ${field('В чём считаем', `<select name="unit">${[['kg', 'Килограммы'], ['l', 'Литры'], ['pcs', 'Штуки'], ['g', 'Граммы'], ['ml', 'Миллилитры']].map(([u, t]) => `<option value="${u}">${t}</option>`).join('')}</select>`)}
          ${field('Категория', '<input name="category" type="text" maxlength="60" autocomplete="off" placeholder="например, Заготовки">')}</div>` : ''}
        <h3>Состав</h3><div class="rcp-lines"></div>
        ${canEdit ? '<div class="rcp-add"><input type="search" name="find" autocomplete="off" aria-label="Добавить продукт" placeholder="Добавить продукт — начните писать название"><div class="rcp-found" hidden></div></div>' : ''}
        <div class="stk-grid rcp-yield">${dish
    ? field(perKg ? 'Техкарта на сколько килограммов' : 'Техкарта на сколько порций', '<input name="portions" type="text" inputmode="numeric" autocomplete="off">', perKg ? '' : 'Варите кастрюлей — впишите, сколько порций выходит')
    : field('Сколько получается', '<div class="stk-in"><input name="output" type="text" inputmode="decimal" autocomplete="off" placeholder="0"><i data-own></i></div>', 'Сколько готовой заготовки выходит из этих продуктов')}</div>
        ${dish ? '' : '<label class="stk-check"><input type="checkbox" name="mto"><span><b>Готовим под заказ</b><br><span class="muted small">Заранее не готовите: продали блюдо — спишутся сразу продукты этой техкарты. Выключено — готовите кнопкой «Приготовить», а блюда списывают готовую заготовку.</span></span></label>'}
        <p class="zd-error" role="alert" hidden></p>
        ${isNew ? '' : '<button type="button" class="btn btn-ghost rcp-print">Распечатать техкарту</button>'}
        ${canEdit ? '<div class="stk-form-btns rcp-save"><button type="button" class="btn btn-ghost stk-no">Отмена</button><button type="submit" class="btn btn-primary stk-ok">Сохранить</button></div>' : ''}
      </form>`;
    const el = (c) => w.card.querySelector(c);
    const F = el('.rcp-form');
    const M = el('.rcp-make-form');
    const E = F.elements;
    const err = F.querySelector('.zd-error');
    const setErr = (m) => { err.textContent = m || ''; err.hidden = !m; };
    const ownUnit = () => (isNew ? E.unit.value : itemUnit(src()));
    w.guard(async () => !dirty || confirm('Техкарта изменена, но не сохранена.', { title: 'Закрыть без сохранения?', ok: 'Закрыть' }));
    el('.stk-x').onclick = () => w.tryClose();
    if (!canEdit) F.querySelectorAll('input,select').forEach((n) => { n.disabled = true; });

    /** Строки с разобранными числами: не число — null. */
    const parsed = () => ed.lines.map((l) => ({ itemId: l.itemId, unit: l.unit, qty: parseNum(l.qty), loss: l.loss === '' ? 0 : parseNum(l.loss) }));
    const goodLines = () => parsed().filter((l) => l.qty > 0).map((l) => ({ ...l, loss: Math.max(0, Math.min(95, num(l.loss))) }));

    const drawTop = () => {
      const s = src();
      if (isNew) el('.stk-title').innerHTML = '<h2>Новая заготовка</h2><small>Соус, тесто, маринад — то, что потом идёт в блюда</small>';
      else if (s) {
        el('.stk-title').innerHTML = `<h2>${esc(s.name || '')}</h2><small>${dish
          ? [esc(catNames()[s.categoryId] || ''), num(s.price) > 0 ? `цена ${fmt(s.price, 2)} ₽${s.byWeight ? ' за кг' : ''}` : ''].filter(Boolean).join(' · ') : 'заготовка'}</small>`;
      }
      const lines = goodLines();
      const have = known();
      const whole = lines.length && lines.every((l) => have[l.itemId]) ? recipeCost(lines, have) : null;
      const noCost = lines.length > 0 && (whole === null || noPriceItems(lines, have).length > 0);
      const left = enoughFor(lines, have, id);
      const tile = (label, value, small, cls = '') => `<div class="stk-tile ${cls}"><span>${label}</span><b>${value}</b><small>${small}</small></div>`;
      if (dish) {
        const n = Math.max(1, Math.round(parseNum(ed.portions) || 1));
        const cost = whole === null ? null : whole / n;
        const price = num(s && s.price);
        const pct = cost !== null && price > 0 ? (cost / price) * 100 : null;
        const over = pct !== null && pct >= deps.threshold();
        const can = left ? Math.floor(left.n * n) : null;
        const small = cost === null ? (noCost ? 'не у всех продуктов есть цена' : 'добавьте продукты') : pct === null ? 'у блюда нет цены' : `фудкост ${pctText(pct)}${over ? ` — выше ${fmt(deps.threshold())} %` : ''}`;
        el('.stk-tiles').innerHTML = tile(perKg ? 'Себестоимость 1 кг' : 'Себестоимость порции', cost === null ? '—' : rub(cost), small, over ? 'warn' : '')
          + tile('Продуктов хватит на', can === null ? '—' : perKg ? `${fmt(can)} кг` : portionsText(can), left ? `${can ? 'первым кончится' : 'не хватает'}: ${esc((have[left.id] || {}).name || '')}` : '', can === 0 ? 'bad' : '');
      } else {
        const u = ownUnit();
        const out = parseNum(ed.output);
        const cost = whole === null || !(out > 0) ? null : whole / inPrice(out, u);
        const small = cost !== null ? `вся техкарта — ${rub(whole)}` : !lines.length ? 'добавьте продукты' : noCost ? 'не у всех продуктов есть цена' : 'впишите, сколько получается';
        el('.stk-tiles').innerHTML = tile('Себестоимость', cost === null ? '—' : `${fmt(cost, 2)} ₽/${PRICE_UNIT[u]}`, small)
          + tile(isNew ? 'Продуктов хватит на' : 'На складе', isNew ? (left && out > 0 ? `${fmt(left.n * out, 2)} ${UNIT[u]}` : '—') : `${fmt((s || {}).quantity)} ${UNIT[u]}`,
            isNew ? '' : left && out > 0 ? `продуктов хватит ещё на ${fmt(left.n * out, 2)} ${UNIT[u]}` : '', !isNew && num((s || {}).quantity) < -1e-6 ? 'bad' : '');
        F.querySelector('[data-own]').textContent = UNIT[u];
      }
    };

    const noteHtml = (l, p) => {
      const have = known();
      const it = have[l.itemId];
      const bad = lineProblem({ itemId: l.itemId, unit: l.unit, qty: 1 }, have);
      if (bad) return `<span class="bad">${esc(bad)}</span>`;
      const parts = [`на складе ${fmt(it.quantity)} ${UNIT[itemUnit(it)]}`];
      if (p.loss > 0 && p.qty > 0) parts.unshift(`со склада ${fmt(gross(p.qty, p.loss))} ${UNIT[l.unit]}`);
      if (isPrepared(it)) parts.push(it.madeToOrder ? 'заготовка под заказ' : 'заготовка');
      else if (!(num(it.costPrice) > 0)) parts.push(canEdit ? `<button type="button" class="btn-link rcp-noprice" data-setprice="${esc(l.itemId)}">нет цены закупки — указать</button>` : 'нет цены закупки');
      return parts.join(' · ');
    };
    const lineHtml = (l, i) => {
      const it = known()[l.itemId];
      const name = esc((it && it.name) || 'Продукт удалён');
      const units = it ? FAMILY[itemUnit(it)] : [l.unit];
      const opts = units.includes(l.unit) ? units : [l.unit, ...units];
      const off = canEdit ? '' : 'disabled';
      return `<div class="rcp-line" data-i="${i}">
        <div class="rcp-l-name"><b>${name}</b><small data-note></small></div>
        <div class="stk-in rcp-l-qty"><input data-q type="text" inputmode="decimal" autocomplete="off" placeholder="0" value="${esc(l.qty)}" aria-label="${name}: сколько идёт" ${off}>${opts.length > 1
  ? `<select data-u aria-label="${name}: единица" ${off}>${opts.map((u) => `<option value="${u}" ${u === l.unit ? 'selected' : ''}>${UNIT[u]}</option>`).join('')}</select>` : `<i>${UNIT[l.unit]}</i>`}</div>
        <div class="stk-in rcp-l-loss" title="Сколько теряется при очистке, разделке, уварке"><em>отход</em><input data-l type="text" inputmode="decimal" autocomplete="off" placeholder="0" value="${esc(l.loss)}" aria-label="${name}: отход при обработке, %" ${off}><i>%</i></div>
        <span class="rcp-l-cost"></span>
        ${canEdit ? `<button type="button" class="stk-x rcp-l-del" aria-label="Убрать: ${name}">${ICON.close}</button>` : ''}</div>`;
    };
    const drawSums = () => {
      const have = known();
      parsed().forEach((p, i) => {
        const row = F.querySelector(`.rcp-line[data-i="${i}"]`);
        if (!row) return;
        const cost = p.qty > 0 && have[p.itemId] ? lineCost({ ...p, loss: num(p.loss) }, have) : null;
        row.querySelector('.rcp-l-cost').textContent = cost === null ? '' : rub(Math.round(cost * 100) / 100);
        const note = row.querySelector('[data-note]');
        const next = noteHtml(ed.lines[i], p);
        if (note.dataset.html !== next) { note.innerHTML = next; note.dataset.html = next; }
      });
      F.querySelectorAll('[data-setprice]').forEach((b) => { b.onclick = () => deps.openItem(b.dataset.setprice, 'price'); });
      drawTop();
    };
    const drawLines = () => {
      const box = F.querySelector('.rcp-lines');
      box.innerHTML = ed.lines.length ? ed.lines.map(lineHtml).join('')
        : `<p class="small muted rcp-empty">${dish ? 'Техкарты пока нет — при продаже блюдо ничего не списывает.' : 'Из чего готовите? Добавьте продукты с количеством.'}</p>`;
      box.querySelectorAll('.rcp-line').forEach((row) => {
        const i = Number(row.dataset.i);
        const l = ed.lines[i];
        for (const [sel, key] of [['[data-q]', 'qty'], ['[data-l]', 'loss']]) {
          const n = row.querySelector(sel);
          n.oninput = () => { l[key] = n.value.trim(); dirty = true; setErr(''); n.closest('.stk-in').classList.remove('bad'); drawSums(); };
          n.onkeydown = (e) => { if (e.key === 'Enter' && E.find) { e.preventDefault(); E.find.focus(); } };
        }
        const u = row.querySelector('[data-u]');
        if (u) {
          u.onchange = () => {
            // «2 кг» → «2000 г»: сменили единицу — количество прежнее.
            const n = parseNum(l.qty);
            if (n !== null) l.qty = fieldNum(convert(n, l.unit, u.value));
            l.unit = u.value;
            dirty = true;
            drawLines();
          };
        }
        const del = row.querySelector('.rcp-l-del');
        if (del) del.onclick = () => { ed.lines.splice(i, 1); dirty = true; setErr(''); drawLines(); };
      });
      drawSums();
    };

    // ---- поиск продукта
    const hideFound = () => { const b = F.querySelector('.rcp-found'); b.hidden = true; b.innerHTML = ''; found = []; };
    const addLine = (it) => {
      if (ed.lines.length >= MAX_LINES) { setErr(`В техкарте — до ${MAX_LINES} продуктов`); return; }
      ed.lines.push({ itemId: it.id, qty: '', unit: handy(it.unit), loss: '' });
      dirty = true;
      setErr('');
      E.find.value = '';
      hideFound();
      drawLines();
      const inputs = F.querySelectorAll('.rcp-line [data-q]');
      inputs[inputs.length - 1].focus();
    };
    async function createProduct(name, unit) {
      F.querySelectorAll('.rcp-found button').forEach((n) => { n.disabled = true; });
      try {
        const r = await call({ action: 'create', name, unit, opId: newOp() });
        fresh[r.itemId] = { name, unit, quantity: 0, costPrice: 0, active: true };
        addLine({ id: r.itemId, unit });
        toast(`«${name}» — теперь на складе. Цену и остаток впишите приходом`);
        deps.onSaved();
      } catch (e) {
        drawFound();
        setErr(e?.message || 'Не получилось завести продукт');
      }
    }
    function drawFound() {
      const text = E.find.value.trim();
      if (!text) { hideFound(); return; }
      const box = F.querySelector('.rcp-found');
      const words = searchWords(text);
      const start = searchHay(text);
      const have = known();
      const nameOf = (it) => searchHay(it.name || '').trim();
      found = Object.entries(have).map(([key, it]) => ({ ...it, id: key }))
        .filter((it) => it.active !== false && it.ware !== true && it.id !== id && (dish || isNew || !contains(it.id, id, have)))
        .filter((it) => { const hay = searchHay(it.name || '', it.category || ''); return words.every((x) => hay.includes(x)); })
        .sort((a, b) => (nameOf(b).startsWith(start) ? 1 : 0) - (nameOf(a).startsWith(start) ? 1 : 0) || byName(a, b));
      const same = found.some((it) => nameOf(it) === start);
      const used = new Set(ed.lines.map((l) => l.itemId));
      box.innerHTML = found.slice(0, 7).map((it) => `<button type="button" class="rcp-pick" data-add="${esc(it.id)}"><b>${esc(it.name || '')}</b><small>${[
        `${fmt(it.quantity)} ${UNIT[itemUnit(it)]}`, isPrepared(it) ? 'заготовка' : num(it.costPrice) > 0 ? `${fmt(it.costPrice, 2)} ₽/${PRICE_UNIT[itemUnit(it)]}` : 'нет цены',
        used.has(it.id) ? 'уже в техкарте' : ''].filter(Boolean).join(' · ')}</small></button>`).join('')
        + (found.length > 7 ? `<p class="small muted rcp-hint">и ещё ${found.length - 7} — уточните название</p>` : '')
        + (same ? '' : `<div class="rcp-create"><span class="small">Нет на складе? Завести «${esc(text.slice(0, 120))}», считать в:</span>${['kg', 'l', 'pcs'].map((u) => `<button type="button" data-create="${u}">${UNIT[u]}</button>`).join('')}</div>`);
      box.hidden = false;
      box.querySelectorAll('[data-add]').forEach((b) => { b.onclick = () => addLine(found.find((it) => it.id === b.dataset.add)); });
      box.querySelectorAll('[data-create]').forEach((b) => { b.onclick = () => createProduct(text.slice(0, 120), b.dataset.create); });
    }
    if (E.find) {
      E.find.oninput = drawFound;
      E.find.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); if (found.length) addLine(found[0]); } };
    }

    // ---- «Приготовить»
    let makeOp = newOp();
    const needFor = (n) => { const r = preparedRecipe(src()); return Object.entries(draws(r.lines, stock, n / r.output, id)); };
    const lacks = ([k, v]) => num(stock[k].quantity) < v - 1e-6;
    const drawMake = () => {
      const s = src();
      const n = parseNum(M.elements.qty.value);
      const box = M.querySelector('.stk-prev');
      box.hidden = !(n > 0);
      if (box.hidden) return;
      const u = itemUnit(s);
      const cost = prepCost(preparedRecipe(s), u);
      box.innerHTML = `Спишется: ${needFor(n).map((x) => {
        const it = stock[x[0]];
        const t = `${esc(it.name || '')} — ${fmt(x[1])} ${UNIT[itemUnit(it)]}`;
        return lacks(x) ? `<b class="bad">${t} (есть ${fmt(it.quantity)})</b>` : t;
      }).join(', ')}.<br>Станет <b>${fmt(num(s.quantity) + n)} ${UNIT[u]}</b>${cost === null ? '' : `, партия — ${rub(cost * inPrice(n, u))}`}`;
    };
    const setBusy = (form, on) => {
      busy = on;
      const btn = form.querySelector('.stk-ok');
      btn.disabled = on;
      if (on) btn.setAttribute('aria-busy', 'true'); else btn.removeAttribute('aria-busy');
    };
    async function submitMake() {
      if (busy) return;
      const box = M.querySelector('.zd-error');
      const fail = (m) => { box.textContent = m; box.hidden = !m; };
      fail('');
      const n = parseNum(M.elements.qty.value);
      if (!(n > 0)) { fail('Впишите, сколько приготовили'); return; }
      const short = needFor(n).filter(lacks);
      const text = short.slice(0, 5).map(([k, v]) => `${stock[k].name} — нужно ${fmt(v)}, есть ${fmt(stock[k].quantity)} ${UNIT[itemUnit(stock[k])]}`).join('; ');
      if (short.length && !(await confirm(`Не хватает: ${text}${short.length > 5 ? ` и ещё ${short.length - 5}` : ''}. Остаток уйдёт в минус.`, { title: 'Приготовить всё равно?', ok: 'Приготовить' }))) return;
      setBusy(M, true);
      try {
        const res = await call({ action: 'produce', itemId: id, qty: n, opId: makeOp, force: short.length > 0 });
        toast(`Приготовлено: ${fmt(n)} ${UNIT[itemUnit(src())]}${stopText(res.stop)}`);
        makeOp = newOp();
        deps.onSaved();
        w.close();
      } catch (e) {
        setBusy(M, false);
        fail(e?.message || 'Не получилось — попробуйте ещё раз');
      }
    }
    const showMake = (on) => {
      M.hidden = !on;
      el('.stk-acts').hidden = on;
      if (!on) return;
      const s = src();
      M.innerHTML = `<h3>Приготовить</h3><div class="stk-grid">${field('Сколько приготовили', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" value="${fieldNum(preparedRecipe(s).output)}"><i>${UNIT[itemUnit(s)]}</i></div>`)}</div>
        <p class="stk-prev small" hidden></p><p class="zd-error" role="alert" hidden></p>
        <div class="stk-form-btns"><button type="button" class="btn btn-ghost stk-no">Отмена</button><button type="submit" class="btn btn-primary stk-ok">Приготовить</button></div>`;
      M.oninput = drawMake;
      M.onsubmit = (e) => { e.preventDefault(); submitMake(); };
      M.querySelector('.stk-no').onclick = () => (make ? w.tryClose() : showMake(false));
      drawMake();
      M.elements.qty.focus({ preventScroll: true });
      M.elements.qty.select();
    };

    // ---- сохранение
    /** Что не так с рецептом: текст ошибки и поле, куда встать; null — можно сохранять. */
    function problem(list) {
      if (isNew && !E.name.value.trim()) return ['Как называется заготовка?', E.name];
      const have = known();
      for (let i = 0; i < list.length; i++) {
        const it = have[list[i].itemId];
        const cell = (sel) => F.querySelector(`.rcp-line[data-i="${i}"] ${sel}`);
        if (!it) return ['В техкарте есть удалённый продукт — уберите эту строку', cell('.rcp-l-del')];
        const title = `«${it.name || 'Продукт'}»`;
        if (!(list[i].qty > 0)) return [`${title}: впишите, сколько идёт в техкарту`, cell('[data-q]')];
        if (list[i].loss === null || list[i].loss < 0 || list[i].loss > 95) return [`${title}: отход — от 0 до 95 %`, cell('[data-l]')];
        if (!FAMILY[itemUnit(it)].includes(list[i].unit)) return [`${title} на складе в «${UNIT[itemUnit(it)]}» — выберите подходящую единицу`, cell('[data-u]')];
      }
      if (isNew && !list.length) return ['Добавьте продукты, из которых готовите', E.find];
      if (!list.length) return null;
      const n = parseNum(dish ? ed.portions : ed.output);
      if (dish && (!Number.isInteger(n) || n < 1 || n > 10000)) return [perKg ? 'На сколько килограммов техкарта — целое число от 1' : 'На сколько порций техкарта — целое число от 1', E.portions];
      if (!dish && !(n > 0)) return ['Впишите, сколько заготовки получается по техкарте', E.output];
      return null;
    }
    async function save() {
      if (busy || !canEdit) return;
      setErr('');
      const list = parsed();
      const p = problem(list);
      if (p) {
        setErr(p[0]);
        if (p[1]) { const box = p[1].closest('.stk-in'); if (box) box.classList.add('bad'); p[1].focus(); }
        return;
      }
      if (!isNew && was.lines.length && !list.length && !(await confirm(dish ? 'При продаже это блюдо больше ничего не спишет со склада, и себестоимость считать будет не из чего.'
        : 'Позиция останется на складе обычным продуктом, кнопка «Приготовить» пропадёт.', { title: 'Убрать техкарту?', ok: 'Убрать', danger: true }))) return;
      const own = isNew || dish ? null : src();
      const leaves = !!own && ed.madeToOrder && !was.madeToOrder && num(own.quantity) > 1e-6;
      if (leaves && !(await confirm(`На складе ещё ${fmt(own.quantity)} ${UNIT[itemUnit(own)]}. «Под заказ» списывает продукты техкарты, а этот остаток останется лежать — спишите его в «Остатках», когда закончится.`, { title: 'Включить «под заказ»?', ok: 'Включить' }))) return;
      const name = isNew ? E.name.value.trim() : '';
      const same = isNew && !createdId ? items.find((x) => searchHay(String(x.name || '').trim()) === searchHay(name)) : null;
      if (same && !(await confirm(`«${same.name}» уже есть на складе. Техкарту для неё можно добавить в её карточке. Завести вторую с таким же названием?`, { title: 'Такая позиция уже есть', ok: 'Завести ещё одну' }))) return;
      setBusy(F, true);
      try {
        if (isNew && !createdId) createdId = (await call({ action: 'create', name, unit: E.unit.value, category: E.category.value.trim(), opId: createOp })).itemId;
        const r = await call({
          action: 'recipe', kind, id: id || createdId, lines: list, force: leaves, ...(isNew ? {} : { rev }),
          ...(dish ? { portions: list.length ? parseNum(ed.portions) : 1 } : { output: list.length ? parseNum(ed.output) : 0, madeToOrder: ed.madeToOrder }),
        });
        toast(`${isNew ? 'Заготовка добавлена' : list.length ? 'Техкарта сохранена' : 'Техкарта убрана'}${stopText(r.stop)}`);
        if (isNew) { tab = 'prep'; q = ''; } // новую заготовку сразу видно в списке
        load();
        deps.onSaved();
        w.close();
      } catch (e) {
        setBusy(F, false);
        setErr(e?.message || 'Не получилось сохранить — попробуйте ещё раз');
        if (e?.status === 409) load();
      }
    }
    F.onsubmit = (e) => { e.preventDefault(); save(); };
    if (!isNew) {
      F.querySelector('.rcp-print').onclick = () => printSheet(techCardHtml({
        name: src().name || '', dish, byWeight: perKg, unit: src().unit, lines: goodLines(), portions: E.portions ? parseNum(E.portions.value) : 1, output: E.output ? parseNum(E.output.value) : 0,
      }, known(), deps.venue ? deps.venue() : '', new Date().toLocaleDateString('ru-RU'), esc));
    }
    if (canEdit) F.querySelector('.rcp-save .stk-no').onclick = () => w.tryClose();

    // ---- поля под составом
    const fillYield = () => {
      if (dish) E.portions.value = ed.portions;
      else { E.output.value = ed.output; E.mto.checked = ed.madeToOrder; }
    };
    const watchField = (n, key) => { n.oninput = () => { ed[key] = n.value.trim(); dirty = true; setErr(''); drawSums(); }; };
    fillYield();
    if (dish) watchField(E.portions, 'portions');
    else {
      watchField(E.output, 'output');
      E.mto.onchange = () => { ed.madeToOrder = E.mto.checked; dirty = true; };
    }
    if (isNew) {
      E.unit.onchange = () => { dirty = true; drawSums(); };
      E.name.oninput = () => { dirty = true; setErr(''); };
      E.name.focus();
    }

    sheet = {
      shut: () => w.close(),
      // Пришли свежие остатки или цены, или сам рецепт поменяли на кассе.
      live: () => {
        if (!isNew && !src()) return;
        const now = isNew ? was : saved();
        if (!dirty && !busy && revOf(now) !== rev) {
          was = now;
          rev = revOf(now);
          ed = editable(now);
          fillYield();
          drawLines();
        } else drawSums();
        if (!M.hidden) drawMake();
      },
    };
    drawLines();
    if (!isNew && !dish && canEdit && was.lines.length && !was.madeToOrder) {
      el('.stk-acts').innerHTML = `<button type="button">${ICON.plus}<span>Приготовить</span></button>`;
      el('.stk-acts button').onclick = () => { if (dirty) toast('Сначала сохраните техкарту'); else showMake(true); };
    }
    if (make) showMake(true);
    else if (dish) load(); // список мог устареть: техкарту меняли на кассе
  }

  const openDish = (id) => openEditor({ kind: 'dish', id });
  const openPrepared = (id, make = false) => openEditor({ kind: 'prepared', id, make });
  const openNew = () => openEditor({ kind: 'prepared' });

  return { html, bind, openDish, openPrepared, openNew, reload };
}
