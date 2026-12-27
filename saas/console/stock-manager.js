// Кабинет · «Склад» → «Остатки»: список продуктов и карточка каждого —
// приход, списание, фактический остаток, цена закупки, история с правкой и
// отменой ошибок, новый продукт, пересчёт всего склада. То же, что склад
// кассы, но с компьютера и телефона. Записывает сервер (saas-gateway/stock.js):
// остаток и журнал движений — одной записью, повтор запроса не задваивает.
//
// Модуль не знает о кабинете: всё нужное приходит параметрами (esc, call,
// confirm, toast), поэтому его проверяет e2e-stock-cabinet.js отдельно.

import {
  UNIT, PRICE_UNIT, num, inPrice, parseNum, fmt, rub, fieldNum, shortNum, convert, plural, newOp, searchWords, searchHay,
  ICON, field, stopText, keepLock, mountSheet,
} from './stock-ui.js';
import { costKop } from './upd-import.js';

export { UNIT, PRICE_UNIT, parseNum, fmt, rub };
const PER = { g: 'за килограмм', kg: 'за килограмм', ml: 'за литр', l: 'за литр', pcs: 'за штуку' };
const FAMILY = { g: ['kg', 'g'], kg: ['kg', 'g'], ml: ['l', 'ml'], l: ['l', 'ml'], pcs: ['pcs'] };
const FULL_UNIT = { g: 'Граммы (г)', kg: 'Килограммы (кг)', ml: 'Миллилитры (мл)', l: 'Литры (л)', pcs: 'Штуки (шт)' };
const REASONS = ['Порча / истёк срок', 'Бой / брак', 'Питание персонала', 'Угощение гостю', 'Проработка блюда'];
const TYPE = { receipt: 'Приход', writeoff: 'Списание', count: 'Ревизия', production: 'Заготовка', refund: 'Возврат', transfer: 'Перемещение', processing: 'Разделка', correction: 'Корректировка' };
const CANCELLED = { receipt: 'отменён', count: 'отменена', correction: 'отменена' };
const ROWS = 40;

/** Средняя цена закупки после прихода — то же правило, что на сервере. */
export function averagePrice(item, addQty, price) {
  const old = num(item.costPrice);
  const have = Math.max(0, inPrice(num(item.quantity), item.unit));
  const add = inPrice(addQty, item.unit);
  if (!(price > 0)) return old;
  if (!(have > 0) || !(old > 0)) return costKop(price);
  return costKop((have * old + add * price) / (have + add));
}

const isPrepared = (x) => Array.isArray(x.recipe) && x.recipe.length > 0 && num(x.recipeOutput) > 0;
const byRecipe = (x) => x.madeToOrder === true && isPrepared(x);
export const isLow = (x) => num(x.minQuantity) > 0 && num(x.quantity) <= num(x.minQuantity);
const noPrice = (x) => !(num(x.costPrice) > 0) && !isPrepared(x);
const sumOf = (x) => Math.max(0, inPrice(num(x.quantity), x.unit)) * num(x.costPrice);

export const VIEWS = [
  ['all', 'Все', () => true],
  ['low', 'Мало', isLow],
  ['minus', 'В минусе', (x) => num(x.quantity) < -1e-6],
  ['noprice', 'Без цены', noPrice],
  ['off', 'Выключенные', () => true],
];

/** Посуда и инвентарь — свой раздел: в техкарты и закупку еды не идут. */
export const inSection = (items, ware) => items.filter((x) => (x.ware === true) === ware);

export function filterItems(items, { q = '', view = 'all' } = {}) {
  const words = searchWords(q);
  const test = (VIEWS.find((v) => v[0] === view) || VIEWS[0])[2];
  return items.filter((x) => (view === 'off') === (x.active === false))
    .filter(test)
    .filter((x) => {
      const hay = searchHay(x.name || '', x.category || '', codesText(x));
      return words.every((w) => hay.includes(w));
    })
    .sort((a, b) => String(a.name || '').localeCompare(String(b.name || ''), 'ru'));
}

export function stockTotals(items) {
  const on = items.filter((x) => x.active !== false);
  return {
    count: on.length, value: on.reduce((n, x) => n + sumOf(x), 0),
    by: Object.fromEntries(VIEWS.map(([k, , t]) => [k, k === 'off' ? items.length - on.length : on.filter(t).length])),
  };
}

const when = (ms) => {
  const d = new Date(ms);
  const p = (n) => String(n).padStart(2, '0');
  const year = d.getFullYear() === new Date().getFullYear() ? '' : `.${d.getFullYear()}`;
  return `${p(d.getDate())}.${p(d.getMonth() + 1)}${year}, ${p(d.getHours())}:${p(d.getMinutes())}`;
};
const ymdRu = (s) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(s || ''); return m ? `${m[3]}.${m[2]}.${m[1]}` : ''; };

/** Все коды продукта для человека: без нуля впереди, через запятую. */
function codesText(x) {
  const key = (c) => (/^\d{8,14}$/.test(c) ? c.padStart(14, '0') : c);
  const all = [x.gtin, ...(Array.isArray(x.codes) ? x.codes : [])].filter((c) => typeof c === 'string' && c.trim()).map((c) => key(c.trim()));
  return [...new Set(all)].map((c) => c.replace(/^0(?=\d{13}$)/, '')).join(', ');
}

/**
 * deps: { esc, call(body) → данные, confirm(text, opts) → bool, toast(text),
 *   canEdit, storeKey, redraw(), onStock() — остатки или цены изменились,
 *   who(move) → «кто», zones(item) → html или '',
 *   openDish(id), openRecipe(id) — рецепт блюда или заготовки (recipe-manager.js) }.
 */
export function createStockManager(deps) {
  const { esc, call, toast, storeKey } = deps;
  const confirm = keepLock(deps.confirm);
  let items = [];
  let canEdit = !!deps.canEdit;
  let q = '';
  let view = 'all';
  let ware = false; // раздел «Посуда»
  let all = false;
  let counting = null; // { at, lines: { id: { v, was } }, busy, error, opId }
  let sheet = null; // открытая карточка

  // ---------------------------------------------------------- пересчёт
  const readDraft = () => {
    try {
      const d = JSON.parse(window.localStorage.getItem(storeKey) || 'null');
      return d && d.lines && Object.keys(d.lines).length && Date.now() - num(d.at) < 3 * 86400000 ? d : null;
    } catch (_) { return null; }
  };
  const saveDraft = () => {
    try {
      if (counting && Object.keys(counting.lines).length) window.localStorage.setItem(storeKey, JSON.stringify({ at: counting.at, lines: counting.lines, opId: counting.opId }));
      else window.localStorage.removeItem(storeKey);
    } catch (_) { /* без памяти браузера — просто не сохраняем */ }
  };
  const countDiff = (x) => {
    const l = counting && counting.lines[x.id];
    const n = l ? parseNum(l.v) : null;
    if (n === null) return null;
    if (n < 0) return { bad: true };
    const d = Math.round((n - num(l.was)) * 1e6) / 1e6;
    return { d, sum: inPrice(Math.abs(d), x.unit) * num(x.costPrice) };
  };
  const countTotals = () => {
    const out = { n: 0, plus: 0, minus: 0, bad: 0 };
    if (!counting) return out;
    for (const x of items) {
      const r = countDiff(x);
      if (!r) continue;
      if (r.bad) { out.bad++; continue; }
      out.n++;
      if (r.d > 0) out.plus += r.sum; else out.minus += r.sum;
    }
    return out;
  };
  const diffHtml = (x) => {
    const r = countDiff(x);
    if (!r) return '<span class="stk-diff muted">—</span>';
    if (r.bad) return '<span class="stk-diff bad">от нуля</span>';
    if (!r.d) return '<span class="stk-diff ok">сходится</span>';
    return `<span class="stk-diff ${r.d < 0 ? 'bad' : 'up'}">${r.d > 0 ? '+' : '−'}${fmt(Math.abs(r.d))} ${UNIT[x.unit] || ''}${r.sum ? `<small>${r.d > 0 ? '+' : '−'}${rub(r.sum)}</small>` : ''}</span>`;
  };
  const barHtml = () => {
    const t = countTotals();
    return `<div class="stk-bar-text"><b>Посчитано ${t.n} из ${inSection(items, ware).filter((x) => x.active !== false).length}</b>
        <span class="small muted">${t.minus ? `недостача ${rub(t.minus)}` : ''}${t.minus && t.plus ? ' · ' : ''}${t.plus ? `излишек ${rub(t.plus)}` : ''}${!t.minus && !t.plus ? (t.n ? 'всё сходится' : 'впишите, сколько на полках') : ''}</span>
        ${counting.error ? `<span class="small bad" role="alert">${esc(counting.error)}</span>` : ''}</div>
      <div class="stk-bar-btns"><button type="button" class="btn btn-ghost" id="stk-c-exit">Отмена</button>
        <button type="button" class="btn btn-primary" id="stk-c-go" ${!t.n || t.bad || counting.busy ? 'disabled' : ''} ${counting.busy ? 'aria-busy="true"' : ''}>Провести</button></div>`;
  };

  // ------------------------------------------------------------- список
  const priceText = (x) => (byRecipe(x) ? 'по техкарте' : num(x.costPrice) > 0 ? `${fmt(x.costPrice, 2)} ₽/${PRICE_UNIT[x.unit] || 'шт'}` : 'нет цены');
  const rowHtml = (x) => {
    const u = UNIT[x.unit] || '';
    const minus = num(x.quantity) < -1e-6;
    if (counting) {
      const l = counting.lines[x.id] || { v: '' };
      return `<div class="stk-row counting" data-id="${esc(x.id)}">
        <span class="stk-name"><b>${esc(x.name || '')}</b><small>по учёту ${fmt(x.quantity)} ${u}</small></span>
        <label class="stk-fact"><span class="sr-only">Фактический остаток: ${esc(x.name || '')}</span>
          <input id="stk-c-${esc(x.id)}" data-count="${esc(x.id)}" type="text" inputmode="decimal" autocomplete="off" placeholder="факт" value="${esc(l.v)}"><i>${u}</i></label>
        <span class="stk-diff-box" data-diff="${esc(x.id)}">${diffHtml(x)}</span></div>`;
    }
    const z = deps.zones ? deps.zones(x) : '';
    const small = [x.category ? esc(x.category) : '', isPrepared(x) ? 'заготовка' : '', z].filter(Boolean).join(' · ');
    return `<div class="stk-row${x.active === false ? ' off' : ''}" data-open="${esc(x.id)}">
      <button type="button" class="stk-name"><b>${esc(x.name || '')}</b>${small ? `<small>${small}</small>` : ''}</button>
      <span class="stk-qty${minus || isLow(x) ? ' bad' : ''}">${byRecipe(x) && Math.abs(num(x.quantity)) < 1e-6 ? '—' : `${fmt(x.quantity)} ${u}`}${minus ? '<em>минус</em>' : isLow(x) ? '<em>мало</em>' : ''}</span>
      ${canEdit && !byRecipe(x)
        ? `<button type="button" class="stk-price${noPrice(x) ? ' none' : ''}" data-price="${esc(x.id)}" title="Исправить цену закупки" aria-label="Цена закупки ${esc(x.name || '')}: ${priceText(x)}. Исправить">${priceText(x)}${ICON.pen}</button>`
        : `<span class="stk-price plain${noPrice(x) ? ' none' : ''}">${priceText(x)}</span>`}
      <span class="stk-sum">${num(x.costPrice) > 0 && num(x.quantity) > 0 && !byRecipe(x) ? rub(Math.round(sumOf(x))) : ''}</span></div>`;
  };

  function html(list, opts = {}) {
    items = list || [];
    if (opts.canEdit !== undefined) canEdit = !!opts.canEdit;
    // Ищут — ищем везде: раздел не должен прятать найденное.
    const mine = q ? items : inSection(items, ware);
    const t = stockTotals(inSection(items, ware));
    if (view !== 'all' && !t.by[view]) view = 'all';
    const shown = filterItems(mine, { q, view: counting ? 'all' : view });
    const cut = all || q || counting ? shown.slice(0, 1000) : shown.slice(0, ROWS);
    const draft = !counting && canEdit ? readDraft() : null;
    if (!items.length) {
      return `<div class="card stk"><div class="stk-head"><div><b>Остатки</b></div>${canEdit ? `<div class="stk-tools"><button type="button" class="btn btn-primary" id="stk-new">Новый продукт</button></div>` : ''}</div>
        <p class="small muted" style="margin:10px 0 0">На складе пока пусто. Заведите первый продукт, загрузите накладную ниже или перенесите склад из прежней системы («Перенос данных»).</p></div>`;
    }
    return `<div class="card stk${counting ? ' is-counting' : ''}">
      <div class="stk-head"><div><b>${counting ? (ware ? 'Ревизия посуды' : 'Ревизия склада') : 'Остатки'}</b>
          <div class="small muted">${counting ? 'Впишите, сколько на самом деле. Продажи во время пересчёта учтутся сами.' : `${fmt(t.count)} ${ware ? plural(t.count, 'вид посуды', 'вида посуды', 'видов посуды') : plural(t.count, 'продукт', 'продукта', 'продуктов')}${t.value ? ` на ${rub(Math.round(t.value))}` : ''}`}</div></div>
        ${canEdit && !counting ? `<div class="stk-tools"><button type="button" class="btn btn-ghost" id="stk-count">Ревизия</button><button type="button" class="btn btn-primary" id="stk-new">${ware ? 'Добавить посуду' : 'Новый продукт'}</button></div>` : ''}</div>
      ${counting ? '' : `<div class="stk-chips stk-sec" role="group" aria-label="Раздел склада">${[[false, 'Продукты'], [true, 'Посуда']].map(([w, label]) => `<button type="button" data-ware="${w ? 1 : ''}" class="${w === ware ? 'on' : ''}" aria-pressed="${w === ware}">${label} <i>${inSection(items, w).filter((x) => x.active !== false).length}</i></button>`).join('')}</div>`}
      ${draft ? `<div class="stk-draft"><span>Ревизия не закончена: посчитано ${Object.keys(draft.lines).length}.</span><button type="button" class="btn-link" id="stk-c-resume">Продолжить</button><button type="button" class="btn-link muted" id="stk-c-drop">Сбросить</button></div>` : ''}
      <div class="stk-filter"><input id="stk-q" type="search" placeholder="Название, категория или штрихкод" value="${esc(q)}" aria-label="Поиск по складу" autocomplete="off">
        ${counting ? '' : `<div class="stk-chips" role="group" aria-label="Показать">${VIEWS.filter(([k]) => k === 'all' || t.by[k]).map(([k, label]) => `<button type="button" data-view="${k}" class="${k === view ? 'on' : ''}" aria-pressed="${k === view}">${label}${k === 'all' ? '' : ` <i>${t.by[k]}</i>`}</button>`).join('')}</div>`}</div>
      <div class="stk-list">
        ${counting ? '' : '<div class="stk-row head" aria-hidden="true"><span>Продукт</span><span>Остаток</span><span>Цена закупки</span><span>На сумму</span></div>'}
        ${cut.map(rowHtml).join('') || `<p class="small muted" style="padding:14px 2px;margin:0">${ware && !q && view === 'all' ? 'Бокалы, тарелки, приборы, инвентарь — заведите их здесь. Разбили — на кассе в счёте стола есть «Бой посуды»: спишется со склада и, если нужно, добавится гостю в счёт.' : 'Ничего не нашлось.'}</p>`}</div>
      ${shown.length > cut.length ? `<button type="button" class="btn btn-ghost stk-more" id="stk-more">Показать все ${fmt(shown.length)}</button>` : ''}
      ${counting ? `<div class="stk-bar" id="stk-bar">${barHtml()}</div>` : ''}
      ${canEdit || counting ? '' : '<p class="small muted" style="margin:10px 0 0">Менять остатки и цены может владелец или администратор.</p>'}</div>`;
  }

  const redraw = () => deps.redraw();

  async function finishCount() {
    const lines = [];
    for (const x of items) {
      const r = countDiff(x);
      if (r && !r.bad) lines.push({ itemId: x.id, qty: parseNum(counting.lines[x.id].v), was: counting.lines[x.id].was });
    }
    if (!lines.length || counting.busy) return;
    const t = countTotals();
    const text = `Посчитано ${lines.length} ${plural(lines.length, 'продукт', 'продукта', 'продуктов')}.${t.minus ? ` Недостача ${rub(t.minus)}.` : ''}${t.plus ? ` Излишек ${rub(t.plus)}.` : ''} Остатки станут такими, как вы вписали. Остальные продукты не изменятся.`;
    if (!(await confirm(text, { title: 'Провести ревизию?', ok: 'Провести' }))) return;
    counting.busy = true;
    counting.error = '';
    redraw();
    try {
      let changed = 0;
      for (let i = 0; i < lines.length; i += 300) {
        const r = await call({ action: 'count', lines: lines.slice(i, i + 300), opId: `${counting.opId}${i ? `_${i}` : ''}` });
        changed += num(r.changed) + num(r.already);
      }
      counting = null;
      saveDraft();
      toast(changed ? `Ревизия проведена: изменено ${changed}` : 'Ревизия проведена: всё сошлось');
      deps.onStock();
    } catch (e) {
      counting.busy = false;
      counting.error = e?.message || 'Не получилось провести. Цифры сохранены — попробуйте ещё раз';
    }
    redraw();
  }

  function bind(root) {
    const $ = (id) => root.querySelector(`#${id}`);
    const on = (id, fn) => { const el = $(id); if (el) el.onclick = fn; };
    const search = $('stk-q');
    if (search) {
      if (search.value !== q) search.value = q; // перерисовка вернула прежний текст, а поиск уже сброшен
      search.oninput = () => { q = search.value; redraw(); };
    }
    root.querySelectorAll('.stk-sec [data-ware]').forEach((b) => { b.onclick = () => { ware = !!b.dataset.ware; view = 'all'; all = false; redraw(); }; });
    root.querySelectorAll('.stk-chips [data-view]').forEach((b) => { b.onclick = () => { view = b.dataset.view; all = false; redraw(); }; });
    on('stk-more', () => { all = true; redraw(); });
    on('stk-new', () => openNew());
    const start = (d) => { counting = { at: Date.now(), opId: newOp(), ...(d || {}), lines: d ? { ...d.lines } : {}, busy: false, error: '' }; q = ''; redraw(); };
    on('stk-count', () => start(null));
    on('stk-c-resume', () => start(readDraft()));
    on('stk-c-drop', () => { counting = null; saveDraft(); redraw(); });
    const bindBar = () => {
      on('stk-c-go', finishCount);
      on('stk-c-exit', async () => {
        if (Object.keys(counting.lines).length && !(await confirm('Вписанные цифры не проведутся и сотрутся.', { title: 'Выйти из пересчёта?', ok: 'Выйти', danger: true }))) return;
        counting = null;
        saveDraft();
        redraw();
      });
    };
    bindBar();
    root.querySelectorAll('[data-count]').forEach((inp) => {
      inp.oninput = () => {
        const id = inp.dataset.count;
        const x = items.find((i) => i.id === id);
        if (!x || !counting) return;
        if (inp.value.trim()) counting.lines[id] = { v: inp.value, was: (counting.lines[id] || {}).was ?? num(x.quantity) };
        else delete counting.lines[id];
        saveDraft();
        const box = root.querySelector(`[data-diff="${CSS.escape(id)}"]`);
        if (box) box.innerHTML = diffHtml(x);
        const bar = $('stk-bar');
        if (bar) { bar.innerHTML = barHtml(); bindBar(); }
      };
      inp.onkeydown = (e) => {
        if (e.key !== 'Enter') return;
        const list = [...root.querySelectorAll('[data-count]')];
        const next = list[list.indexOf(inp) + 1];
        if (next) { e.preventDefault(); next.focus(); next.select(); }
      };
    });
    root.querySelectorAll('[data-price]').forEach((b) => { b.onclick = (e) => { e.stopPropagation(); open(b.dataset.price, 'price'); }; });
    root.querySelectorAll('.stk-row[data-open]').forEach((r) => { r.onclick = () => open(r.dataset.open); });
    if (sheet) sheet.live();
  }

  const unitSelect = (name, unit) => (FAMILY[unit].length > 1 ? `<select name="${name}" aria-label="Единица">${FAMILY[unit].map((u) => `<option value="${u}" ${u === unit ? 'selected' : ''}>${UNIT[u]}</option>`).join('')}</select>` : `<i>${UNIT[unit]}</i>`);
  const datalist = (id, values) => `<datalist id="${id}">${[...new Set(values.filter(Boolean))].sort((a, b) => a.localeCompare(b, 'ru')).slice(0, 200).map((v) => `<option value="${esc(v)}"></option>`).join('')}</datalist>`;
  /** Сканер после кода жмёт Enter: ставим запятую и ждём следующий код, а не сохраняем форму. */
  function scanField(input, onCode) {
    const wrap = input.closest('.stk-in').parentElement;
    const file = wrap.querySelector('.stk-shot-file');
    const shot = wrap.querySelector('.stk-shot');
    const note = wrap.querySelector('.stk-shot-note');
    const say = (text) => { note.textContent = text; note.hidden = !text; };
    // Кнопка внутри подписи поля: нажатие не должно уводить фокус в поле.
    shot.onclick = (e) => { e.preventDefault(); file.click(); };
    file.onclick = (e) => e.stopPropagation();
    file.onchange = async () => {
      const f = file.files && file.files[0];
      file.value = '';
      if (!f) return;
      say('Читаю код…');
      shot.disabled = true;
      let code = '';
      try { code = await (await import('./barcode-photo.js')).readBarcodePhoto(f); } catch { /* не картинка */ }
      shot.disabled = false;
      if (!input.isConnected) return;
      if (!code) { say('Код не прочитался. Снимите ближе и ровно, чтобы полосы были резкими, — или впишите цифры под штрихкодом.'); return; }
      const list = input.value.split(/[\s,;]+/).filter(Boolean);
      const known = list.some((c) => c.replace(/^0+/, '') === code.replace(/^0+/, ''));
      if (!known) { input.value = [...list, code].join(', '); input.dispatchEvent(new Event('input', { bubbles: true })); }
      say(known ? 'Этот код уже вписан' : `Код прочитан: ${code}`);
      if (!known && onCode) onCode(code);
    };
    input.addEventListener('keydown', (e) => {
      if (e.key !== 'Enter' || !input.value.trim()) return;
      e.preventDefault();
      const last = input.value.split(/[\s,;]+/).filter(Boolean).pop();
      input.value = `${input.value.replace(/[\s,;]+$/, '')}, `;
      if (onCode) onCode(last);
    });
    if (onCode) input.addEventListener('change', () => { const last = input.value.split(/[\s,;]+/).filter(Boolean).pop(); if (last) onCode(last); });
  }
  const categories = () => items.map((x) => String(x.category || ''));
  const cardFields = (x) => `
    ${field('Название', `<input name="name" type="text" maxlength="120" value="${esc(x.name || '')}" autocomplete="off">`, '', 'wide')}
    ${field('Категория', `<input name="category" type="text" maxlength="60" list="stk-cats" value="${esc(x.category || '')}" autocomplete="off" placeholder="например, Молочка">${datalist('stk-cats', categories())}`)}
    ${field('Единица', `<select name="unit">${Object.keys(FULL_UNIT).map((u) => `<option value="${u}" ${u === x.unit ? 'selected' : ''}>${FULL_UNIT[u]}</option>`).join('')}</select>`)}
    ${field('Штрихкоды', `<div class="stk-in"><input name="codes" type="text" autocomplete="off" value="${esc(codesText(x))}" placeholder="сканер или фото">
      <button type="button" class="stk-shot">${ICON.code}<span>Снять код</span></button></div><input type="file" accept="image/*" capture="environment" class="stk-shot-file" tabindex="-1" aria-label="Снимок штрихкода" hidden><small class="stk-shot-note muted" role="status" hidden></small>`, '', 'wide')}`;
  const moreFields = (x) => `
    ${field('Сигнал «мало», когда осталось', `<div class="stk-in"><input name="minQuantity" type="text" inputmode="decimal" autocomplete="off" value="${num(x.minQuantity) > 0 ? fieldNum(x.minQuantity) : ''}" placeholder="не следить"><i data-unit>${UNIT[x.unit]}</i></div>`)}
    <label class="stk-ware"><input name="ware" type="checkbox"${x.ware ? ' checked' : ''}> <span>Это посуда или инвентарь — отдельный раздел, в техкарты не идёт</span></label>
    ${field('Заметка', `<input name="note" type="text" maxlength="500" autocomplete="off" value="${esc(x.note || '')}">`, '', 'wide')}`;

  function open(id, form = '', arg = null) {
    if (sheet) sheet.shut();
    const live = () => items.find((x) => x.id === id) || null;
    if (!live()) return;
    const w = mountSheet({ label: live().name || 'Продукт', onClose: () => { sheet = null; } });
    const st = { data: null, error: '', tab: 'main', form: '', arg: null, busy: false, opId: '', dirty: false };
    w.card.innerHTML = `<div class="stk-top"><div class="stk-title"></div><button type="button" class="stk-x" aria-label="Закрыть">${ICON.close}</button></div>
      <div class="stk-tiles"></div><div class="stk-acts"></div><form class="stk-form" hidden novalidate></form><div class="stk-body"></div>`;
    const el = (c) => w.card.querySelector(c);
    const x = () => live() || (st.data && st.data.item) || { id, name: '', unit: 'pcs', quantity: 0 };
    el('.stk-x').onclick = () => w.tryClose();
    w.guard(async () => !st.dirty || confirm('Вы начали заполнять, но не сохранили.', { title: 'Закрыть без сохранения?', ok: 'Закрыть' }));

    const drawTop = () => {
      const it = x();
      el('.stk-title').innerHTML = `<h2>${esc(it.name || '')}</h2><small>${[it.category ? esc(it.category) : '', it.active === false ? 'выключен' : '', isPrepared(it) || it.prepared ? 'заготовка' : ''].filter(Boolean).join(' · ')}</small>`;
      const minus = num(it.quantity) < -1e-6;
      el('.stk-tiles').innerHTML = `<div class="stk-tile${minus || isLow(it) ? ' bad' : ''}"><span>На складе</span><b>${fmt(it.quantity)} ${UNIT[it.unit] || ''}</b><small>${minus ? 'продали больше, чем пришло' : isLow(it) ? `мало: порог ${fmt(it.minQuantity)} ${UNIT[it.unit]}` : num(it.costPrice) > 0 ? `на ${rub(Math.round(sumOf(it)))}` : ''}</small></div>
        <div class="stk-tile${noPrice(it) ? ' warn' : ''}"><span>Цена закупки</span><b>${byRecipe(it) ? 'по техкарте' : num(it.costPrice) > 0 ? `${fmt(it.costPrice, 2)} ₽` : 'не указана'}</b><small>${byRecipe(it) ? 'считается из продуктов' : num(it.costPrice) > 0 ? PER[it.unit] : 'себестоимость блюд не посчитать'}</small></div>`;
    };
    const ACTS = [['receipt', 'Приход', 'plus'], ['writeoff', 'Списание', 'minus'], ['count', 'Исправить остаток', 'scale'], ['price', 'Исправить цену', 'ruble']];
    const drawActs = () => {
      el('.stk-acts').innerHTML = canEdit ? ACTS.filter(([k]) => k !== 'price' || !byRecipe(x())).map(([k, label, i]) => `<button type="button" data-act="${k}" class="${st.form === k ? 'on' : ''}" aria-pressed="${st.form === k}">${ICON[i]}<span>${label}</span></button>`).join('') : '';
      el('.stk-acts').querySelectorAll('[data-act]').forEach((b) => { b.onclick = () => (st.form === b.dataset.act ? showForm('') : showForm(b.dataset.act)); });
    };

    const lastReceipt = () => (st.data ? st.data.moves.find((m) => m.canFix && m.unitCost > 0) : null);
    const forms = {
      receipt: (it) => `<h3>Приход</h3><div class="stk-grid">
        ${field('Количество', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" placeholder="0">${unitSelect('unit', it.unit)}</div>`)}
        ${field('Цена закупки', `<div class="stk-in"><input name="price" type="text" inputmode="decimal" autocomplete="off" placeholder="${num(it.costPrice) > 0 ? fieldNum(it.costPrice) : '0'}"><select name="per" aria-label="За что цена"><option value="one">₽ за ${PRICE_UNIT[it.unit]}</option><option value="all">₽ за всё</option></select></div>`)}
        ${field('Поставщик', `<input name="supplier" type="text" maxlength="120" list="stk-sup" autocomplete="off" placeholder="необязательно">${datalist('stk-sup', (st.data ? st.data.moves : []).map((m) => m.supplier))}`)}
        ${field('Годен до', '<input name="expiresAt" type="date">')}
        ${field('Комментарий', '<input name="reason" type="text" maxlength="300" autocomplete="off" placeholder="например, накладная № 15">', '', 'wide')}</div>`,
      writeoff: (it) => `<h3>Списание</h3><div class="stk-grid">
        ${field('Количество', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" placeholder="0">${unitSelect('unit', it.unit)}</div>`)}
        ${field('Причина', '<input name="reason" type="text" maxlength="300" autocomplete="off" placeholder="выберите ниже или впишите">')}</div>
        <div class="stk-reasons">${REASONS.map((r) => `<button type="button" data-reason="${esc(r)}">${esc(r)}</button>`).join('')}</div>
        <p class="small muted" style="margin:8px 0 0">Продажи списываются сами — здесь только то, что ушло мимо кассы.</p>`,
      count: (it) => `<h3>Исправить остаток</h3><div class="stk-grid">
        ${field('Сколько на самом деле', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" value="${shortNum(it.quantity)}"><i>${UNIT[it.unit]}</i></div>`)}
        ${field('Причина', '<input name="reason" type="text" maxlength="300" autocomplete="off" placeholder="необязательно">')}</div>`,
      price: (it) => {
        const r = lastReceipt();
        return `<h3>Исправить цену закупки</h3><div class="stk-grid">
          ${field(`Цена ${PER[it.unit]}`, `<div class="stk-in"><input name="price" type="text" inputmode="decimal" autocomplete="off" value="${num(it.costPrice) > 0 ? fieldNum(it.costPrice) : ''}" placeholder="0"><i>₽</i></div>`)}</div>
          ${r ? `<label class="stk-check"><input type="checkbox" name="fix"><span>Ошибка была в приходе ${when(r.at).slice(0, 5)} — ${fmt(r.delta)} ${UNIT[r.unit]} по ${fmt(r.unitCost, 2)} ₽. Исправить и там, чтобы пересчиталась прибыль</span></label>` : ''}
          <p class="small muted" style="margin:8px 0 0">Себестоимость блюд с этим продуктом пересчитается сразу. Количество не изменится.</p>`;
      },
      edit: (it) => `<h3>Карточка продукта</h3><div class="stk-grid">${cardFields(it)}${moreFields(it)}</div>`,
      fix: (it) => {
        const m = st.arg;
        return `<h3>Исправить приход ${when(m.at)}</h3><div class="stk-grid">
          ${field(`Цена ${PER[it.unit]}`, `<div class="stk-in"><input name="price" type="text" inputmode="decimal" autocomplete="off" value="${m.unitCost > 0 ? fieldNum(m.unitCost) : ''}"><i>₽</i></div>`)}
          ${field('Поставщик', `<input name="supplier" type="text" maxlength="120" autocomplete="off" value="${esc(m.supplier)}">`)}
          ${field('Годен до', `<input name="expiresAt" type="date" value="${esc(m.expiresAt)}">`)}</div>
          <label class="stk-check"><input type="checkbox" name="setPrice" ${lastReceipt() && lastReceipt().id === m.id ? 'checked' : ''}><span>Поставить эту цену и текущей ценой закупки</span></label>
          <p class="small muted" style="margin:8px 0 0">Ошиблись в количестве — отмените приход и проведите заново.</p>`;
      },
    };
    const OK = { receipt: 'Оприходовать', writeoff: 'Списать', count: 'Сохранить остаток', price: 'Сохранить цену', edit: 'Сохранить', fix: 'Сохранить' };

    const F = el('.stk-form');
    const val = (n) => (F.elements[n] ? F.elements[n].value.trim() : '');
    const preview = () => {
      const box = F.querySelector('.stk-prev');
      if (!box) return;
      const it = x();
      const u = UNIT[it.unit];
      const n = parseNum(val('qty'));
      let text = '';
      if (st.form === 'receipt' && n > 0) {
        const add = convert(n, val('unit') || it.unit, it.unit);
        const p = parseNum(val('price'));
        const one = p === null ? num(it.costPrice) : val('per') === 'all' ? p / inPrice(add, it.unit) : p;
        const avg = averagePrice(it, add, one);
        text = `Станет <b>${fmt(num(it.quantity) + add)} ${u}</b>${one > 0 ? `, цена закупки <b>${fmt(avg, 2)} ₽/${PRICE_UNIT[it.unit]}</b>${Math.abs(avg - one) > 0.004 && num(it.quantity) > 0 ? ' — средняя с тем, что уже лежит' : ''}` : ''}`;
      } else if (st.form === 'writeoff' && n > 0) {
        const less = convert(n, val('unit') || it.unit, it.unit);
        const left = num(it.quantity) - less;
        text = `Останется <b class="${left < -1e-6 ? 'bad' : ''}">${fmt(left)} ${u}</b>${num(it.costPrice) > 0 ? `, спишется на ${rub(inPrice(less, it.unit) * num(it.costPrice))}` : ''}`;
      } else if (st.form === 'count' && n !== null && n >= 0) {
        const d = val('qty') === shortNum(it.quantity) ? 0 : n - num(it.quantity);
        text = Math.abs(d) < 1e-6 ? 'Сходится с учётом' : `${d > 0 ? 'Излишек' : 'Недостача'} <b class="${d < 0 ? 'bad' : ''}">${fmt(Math.abs(d))} ${u}</b>${num(it.costPrice) > 0 ? ` на ${rub(inPrice(Math.abs(d), it.unit) * num(it.costPrice))}` : ''}`;
      } else if (st.form === 'price' && st.data && st.data.dishCount) {
        text = `Используется в ${st.data.dishCount} ${plural(st.data.dishCount, 'блюде', 'блюдах', 'блюдах')}`;
      }
      box.innerHTML = text;
      box.hidden = !text;
    };

    async function submit() {
      if (st.busy) return;
      const it = x();
      const err = F.querySelector('.zd-error');
      const fail = (m) => { err.textContent = m; err.hidden = false; st.busy = false; F.querySelector('.stk-ok').disabled = false; F.querySelector('.stk-ok').removeAttribute('aria-busy'); };
      err.hidden = true;
      const need = (n, zero) => { const v = parseNum(val(n)); return v === null || v < 0 || (!zero && !(v > 0)) ? null : v; };
      let body = null;
      if (st.form === 'receipt') {
        if (need('qty') === null) return fail('Укажите количество — число больше нуля');
        if (val('price') && need('price', true) === null) return fail('Цена — число');
        body = { action: 'receipt', qty: val('qty'), unit: val('unit') || it.unit, supplier: val('supplier'), reason: val('reason'), expiresAt: val('expiresAt'), ...(val('price') ? { [val('per') === 'all' ? 'sum' : 'price']: val('price') } : {}) };
      } else if (st.form === 'writeoff') {
        const n = need('qty');
        if (n === null) return fail('Укажите количество — число больше нуля');
        if (!val('reason')) return fail('Выберите или впишите причину');
        const left = num(it.quantity) - convert(n, val('unit') || it.unit, it.unit);
        // Заготовка «под заказ»: своего остатка нет, спишутся продукты её рецепта.
        const byRecipe = it.madeToOrder === true && Array.isArray(it.recipe) && it.recipe.length > 0;
        if (!byRecipe && left < -1e-6 && !(await confirm(`На складе ${fmt(it.quantity)} ${UNIT[it.unit]}. После списания остаток станет ${fmt(left)} ${UNIT[it.unit]}.`, { title: 'Списать в минус?', ok: 'Списать' }))) return undefined;
        body = { action: 'writeoff', qty: val('qty'), unit: val('unit') || it.unit, reason: val('reason'), force: !byRecipe && left < -1e-6 };
      } else if (st.form === 'count') {
        const n = need('qty', true);
        if (n === null) return fail('Остаток — число от нуля');
        body = { action: 'count', single: true, reason: val('reason'), lines: [{ itemId: id, qty: val('qty') === shortNum(it.quantity) ? Math.max(0, num(it.quantity)) : n, was: num(it.quantity) }] };
      } else if (st.form === 'price') {
        const n = need('price', true);
        if (n === null) return fail('Цена — число от нуля');
        const r = F.elements.fix && F.elements.fix.checked ? lastReceipt() : null;
        body = { action: 'price', price: n, ...(r ? { moveId: r.id } : {}) };
      } else if (st.form === 'edit') {
        if (!val('name')) return fail('Укажите название');
        if (val('minQuantity') && need('minQuantity', true) === null) return fail('Порог — число');
        body = { action: 'edit', patch: { name: val('name'), category: val('category'), unit: val('unit'), minQuantity: val('minQuantity'), ware: F.elements.ware.checked, codes: val('codes'), note: val('note') } };
      } else if (st.form === 'fix') {
        if (need('price') === null) return fail('Цена — число больше нуля');
        body = { action: 'move', moveId: st.arg.id, price: val('price'), supplier: val('supplier'), expiresAt: val('expiresAt'), setPrice: F.elements.setPrice.checked };
      }
      if (!body) return undefined;
      st.busy = true;
      F.querySelector('.stk-ok').disabled = true;
      F.querySelector('.stk-ok').setAttribute('aria-busy', 'true');
      try {
        const r = await call({ itemId: id, opId: st.opId, ...body }).catch(async (e) => {
          if (!/^Не хватает продуктов/.test(e?.message || '') || !(await confirm(e.message, { title: 'Списать в минус?', ok: 'Списать' }))) throw e;
          return call({ itemId: id, opId: st.opId, ...body, force: true });
        });
        const done = { receipt: 'Приход проведён', writeoff: 'Списано', count: 'Остаток исправлен', price: 'Цена закупки сохранена', edit: 'Сохранено', fix: 'Приход исправлен' }[st.form];
        toast(`${done}${stopText(r.stop)}`);
        st.busy = false;
        showForm('');
        deps.onStock();
        load();
      } catch (e) { fail(e?.message || 'Не получилось сохранить'); }
      return undefined;
    }

    function showForm(name, a = null) {
      st.form = name;
      st.arg = a;
      st.dirty = false;
      st.opId = newOp();
      drawActs();
      F.hidden = !name;
      F.innerHTML = name ? `${forms[name](x())}<p class="stk-prev small" hidden></p><p class="zd-error" role="alert" hidden></p>
        <div class="stk-form-btns"><button type="button" class="btn btn-ghost stk-no">Отмена</button><button type="submit" class="btn btn-primary stk-ok">${OK[name]}</button></div>` : '';
      if (!name) return;
      F.onsubmit = (e) => { e.preventDefault(); submit(); };
      F.oninput = () => { st.dirty = true; preview(); };
      F.onchange = () => preview();
      F.querySelector('.stk-no').onclick = () => showForm('');
      if (name === 'edit') scanField(F.elements.codes);
      F.querySelectorAll('[data-reason]').forEach((b) => { b.onclick = () => { F.elements.reason.value = b.dataset.reason; st.dirty = true; F.querySelectorAll('[data-reason]').forEach((o) => o.classList.toggle('on', o === b)); }; });
      if (name === 'edit') {
        F.elements.unit.addEventListener('change', () => { F.querySelector('[data-unit]').textContent = UNIT[F.elements.unit.value]; });
        const was = { unit: x().unit };
        F.elements.unit.addEventListener('change', () => {
          const m = parseNum(val('minQuantity'));
          if (m !== null) F.elements.minQuantity.value = fieldNum(convert(m, was.unit, F.elements.unit.value));
          was.unit = F.elements.unit.value;
        });
      }
      preview();
      const first = F.querySelector('input:not([type="checkbox"])');
      if (first) { first.focus({ preventScroll: true }); if (name === 'count' || name === 'price' || name === 'fix') first.select(); }
      F.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
    }

    // ---- история и где используется
    const moveHtml = (m) => {
      const u = UNIT[m.unit] || '';
      const sale = m.type === 'writeoff' && /^Продажа/.test(m.reason);
      const about = [m.unitCost > 0 && m.delta > 0 ? `${fmt(m.unitCost, 2)} ₽/${PRICE_UNIT[m.unit]}` : '', m.supplier, m.supplier && m.reason.includes(m.supplier) ? '' : m.reason, m.expiresAt ? `годен до ${ymdRu(m.expiresAt)}` : ''].filter(Boolean).map(esc).join(' · ');
      const who = deps.who ? deps.who(m) : m.who;
      return `<li class="stk-move${m.cancelled ? ' cancelled' : ''}"><i class="${m.delta > 0 ? 'in' : m.delta < 0 ? 'out' : ''}" aria-hidden="true">${m.delta > 0 ? '+' : m.delta < 0 ? '−' : '='}</i>
        <div><b>${sale ? 'Продажа' : m.cancels ? 'Отмена' : TYPE[m.type] || 'Движение'}</b> <span class="num">${m.delta > 0 ? '+' : m.delta < 0 ? '−' : ''}${fmt(Math.abs(m.delta))} ${u}</span>${m.cancelled ? ` <em>${CANCELLED[m.type] || 'отменено'}</em>` : ''}
          ${about ? `<small>${sale ? esc(m.reason.replace(/^Продажа:?\s*/, '')) : about}</small>` : ''}
          <small class="muted">${when(m.at)}${who ? ` · ${esc(who)}` : ''}${m.left !== null ? ` · стало ${fmt(m.left)} ${u}` : ''}</small></div>
        ${canEdit && (m.canFix || m.canCancel) ? `<span class="stk-move-btns">${m.canFix ? `<button type="button" class="btn-link" data-fix="${esc(m.id)}">Исправить</button>` : ''}${m.canCancel ? `<button type="button" class="btn-link muted" data-cancel="${esc(m.id)}">Отменить</button>` : ''}</span>` : ''}</li>`;
    };
    const drawBody = () => {
      const b = el('.stk-body');
      const it = x();
      if (st.error) { b.innerHTML = `<p class="small bad">${esc(st.error)}</p><button type="button" class="btn btn-ghost stk-retry">Повторить</button>`; b.querySelector('.stk-retry').onclick = load; return; }
      if (!st.data) { b.innerHTML = '<div class="spinner"></div>'; return; }
      const d = st.data;
      const uses = [...(d.dishes || []).map((m) => `<button type="button" data-dish="${esc(m.id)}" title="Открыть техкарту">${esc(m.name)}${m.cost === null ? '' : ` <i>${rub(m.cost)}${m.pct === null ? '' : ` · ${fmt(m.pct, 0)} %`}</i>`}</button>`), ...(d.prepared || []).map((m) => `<button type="button" data-prep="${esc(m.id)}" title="Открыть техкарту">${esc(m.name)} <i>заготовка</i></button>`)];
      b.innerHTML = `${uses.length ? `<h3>Где используется</h3><div class="stk-uses${st.allUses ? ' open' : ''}">${uses.join('')}</div>${uses.length > 6 && !st.allUses ? `<button type="button" class="btn-link stk-uses-all">Показать все ${uses.length}</button>` : ''}<p class="small muted" style="margin:6px 0 0">Рядом — себестоимость порции и её доля в цене. Нажмите, чтобы открыть техкарту.</p>` : ''}
        <div class="stk-hist-head"><h3>История</h3><div class="stk-chips"><button type="button" data-tab="main" class="${st.tab === 'main' ? 'on' : ''}">Без продаж</button><button type="button" data-tab="all" class="${st.tab === 'all' ? 'on' : ''}">Всё</button></div></div>
        ${d.moves.length ? `<ul class="stk-hist">${d.moves.map(moveHtml).join('')}</ul>` : '<p class="small muted" style="margin:4px 0 0">Движений пока не было.</p>'}
        ${d.more ? '<button type="button" class="btn btn-ghost stk-older">Показать раньше</button>' : ''}
        ${canEdit ? `<div class="stk-foot"><button type="button" class="btn-link" data-do="edit">Изменить карточку</button><button type="button" class="btn-link" data-do="recipe">${isPrepared(it) ? 'Техкарта заготовки' : 'Готовим сами — добавить техкарту'}</button><button type="button" class="btn-link" data-do="active">${it.active === false ? 'Включить' : 'Выключить'}</button><button type="button" class="btn-link danger" data-do="remove">Удалить</button></div>` : ''}`;
      const on = (c, fn) => b.querySelectorAll(c).forEach((n) => { n.onclick = () => fn(n); });
      on('.stk-uses-all', () => { st.allUses = true; drawBody(); });
      on('[data-tab]', (n) => { if (st.tab === n.dataset.tab) return; st.tab = n.dataset.tab; st.data = { ...st.data, moves: [], more: false }; load(); });
      on('.stk-older', async (n) => {
        n.disabled = true;
        n.setAttribute('aria-busy', 'true');
        try {
          const r = await call({ action: 'card', itemId: id, view: st.tab, before: d.moves[d.moves.length - 1].at });
          const have = new Set(d.moves.map((m) => m.id));
          const fresh = r.moves.filter((m) => !have.has(m.id));
          st.data = { ...d, moves: [...d.moves, ...fresh], more: r.more && fresh.length > 0 };
        } catch (e) { toast(e?.message || 'Не загрузилось'); }
        drawBody();
      });
      on('[data-fix]', (n) => showForm('fix', d.moves.find((m) => m.id === n.dataset.fix)));
      on('[data-cancel]', (n) => cancelMove(d.moves.find((m) => m.id === n.dataset.cancel)));
      on('[data-do]', (n) => ({ edit: () => showForm('edit'), active: toggleActive, remove: removeItem, recipe: () => deps.openRecipe(id) })[n.dataset.do]());
      on('[data-dish]', (n) => deps.openDish(n.dataset.dish));
      on('[data-prep]', (n) => deps.openRecipe(n.dataset.prep));
    };

    async function cancelMove(m) {
      const it = x();
      const u = UNIT[m.unit];
      const what = m.type === 'receipt' ? 'приход' : m.type === 'writeoff' ? 'списание' : 'изменение остатка';
      const left = num(it.quantity) - convert(m.delta, m.unit, it.unit);
      const text = `${TYPE[m.type]} ${when(m.at)}: ${m.delta > 0 ? '+' : '−'}${fmt(Math.abs(m.delta))} ${u}. Остаток станет ${fmt(left)} ${UNIT[it.unit]}.${left < -1e-6 ? ' Часть прихода уже израсходована, поэтому остаток уйдёт в минус.' : ''} В истории запись останется с пометкой «${CANCELLED[m.type] || 'отменено'}».`;
      if (!(await confirm(text, { title: `Отменить ${what}?`, ok: 'Отменить', cancel: 'Оставить', danger: true }))) return;
      try {
        const r = await call({ action: 'cancel', moveId: m.id, force: left < -1e-6 });
        toast(`Отменено${stopText(r.stop)}`);
        deps.onStock();
        await load();
        if (r.priceKept && canEdit) { showForm('price'); toast('Проверьте цену закупки: она могла остаться от отменённого прихода'); }
      } catch (e) { toast(e?.message || 'Не получилось отменить'); }
    }
    async function toggleActive() {
      const offNow = x().active !== false;
      if (offNow && !(await confirm('Продукт пропадёт из списков и пересчёта. Техкарты и история останутся, включить можно в любой момент — фильтр «Выключенные».', { title: 'Выключить продукт?', ok: 'Выключить' }))) return;
      try {
        await call({ action: 'edit', itemId: id, patch: { active: !offNow } });
        toast(offNow ? 'Продукт выключен' : 'Продукт включён');
        deps.onStock();
        if (offNow) w.close(); else drawBody();
      } catch (e) { toast(e?.message || 'Не получилось'); }
    }
    async function removeItem() {
      const used = st.data ? [...(st.data.dishes || []), ...(st.data.prepared || [])].map((m) => m.name) : [];
      if (used.length) {
        if (await confirm(`«${x().name}» есть в техкартах: ${used.slice(0, 5).join(', ')}${used.length > 5 ? ` и ещё ${used.length - 5}` : ''}. Если удалить, эти блюда перестанут списывать продукт. Выключите его — техкарты и история останутся.`, { title: 'Удалить нельзя', ok: 'Выключить' })) {
          try { await call({ action: 'edit', itemId: id, patch: { active: false } }); toast('Продукт выключен'); deps.onStock(); w.close(); } catch (e) { toast(e?.message || 'Не получилось'); }
        }
        return;
      }
      if (!(await confirm(`«${x().name}» и остаток ${fmt(x().quantity)} ${UNIT[x().unit]} будут удалены. История движений останется в отчётах.`, { title: 'Удалить продукт?', ok: 'Удалить', danger: true }))) return;
      try { await call({ action: 'remove', itemId: id }); toast('Продукт удалён'); deps.onStock(); w.close(); } catch (e) { toast(e?.message || 'Не получилось удалить'); }
    }

    async function load() {
      const tab = st.tab;
      st.error = '';
      if (!st.data || !st.data.moves.length) drawBody();
      try {
        const r = await call({ action: 'card', itemId: id, view: tab });
        if (tab !== st.tab) return;
        st.data = r;
      } catch (e) { st.error = e?.message || 'Не загрузилось'; }
      if (!w.wrap.isConnected) return;
      drawTop();
      drawBody();
      // Приход для «исправить и там» и поставщики приходят вместе с историей.
      if (st.form === 'price' && !st.dirty && lastReceipt()) showForm('price');
    }

    sheet = { id, live: () => { if (live()) { drawTop(); preview(); } }, shut: () => w.close() };
    drawTop();
    drawActs();
    drawBody();
    if (form && canEdit) showForm(form, arg);
    load();
  }

  // --------------------------------------------------- новый продукт
  function openNew(name = '') {
    if (sheet) sheet.shut();
    const w = mountSheet({ label: ware ? 'Новая посуда' : 'Новый продукт' });
    const opId = newOp();
    let dirty = false;
    let busy = false;
    const x = { name, category: '', unit: ware ? 'pcs' : 'kg', minQuantity: 0, note: '', ware };
    w.card.innerHTML = `<div class="stk-top"><div class="stk-title"><h2>${ware ? 'Новая посуда' : 'Новый продукт'}</h2></div><button type="button" class="stk-x" aria-label="Закрыть">${ICON.close}</button></div>
      <form class="stk-form solo" novalidate><div class="stk-grid">${cardFields(x)}
        ${field('Сколько уже есть', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" placeholder="0"><i data-unit>${UNIT[x.unit]}</i></div>`)}
        ${field('Цена закупки', `<div class="stk-in"><input name="costPrice" type="text" inputmode="decimal" autocomplete="off" placeholder="0"><i data-price-unit>₽ за ${PRICE_UNIT[x.unit]}</i></div>`)}</div>
        <p class="stk-hint small muted" hidden></p>
        <details class="stk-more-f"><summary>Ещё: сигнал «мало», поставщик, срок</summary><div class="stk-grid">${moreFields(x)}
          ${field('Поставщик', '<input name="supplier" type="text" maxlength="120" autocomplete="off">')}${field('Годен до', '<input name="expiresAt" type="date">')}</div></details>
        <p class="zd-error" role="alert" hidden></p>
        <div class="stk-form-btns"><button type="button" class="btn btn-ghost stk-no">Отмена</button><button type="submit" class="btn btn-primary stk-ok">Добавить</button></div></form>`;
    const F = w.card.querySelector('form');
    const val = (n) => F.elements[n].value.trim();
    w.guard(async () => !dirty || confirm('Вы начали заполнять, но не сохранили.', { title: 'Закрыть без сохранения?', ok: 'Закрыть' }));
    w.card.querySelector('.stk-x').onclick = () => w.tryClose();
    F.querySelector('.stk-no').onclick = () => w.tryClose();
    F.oninput = () => { dirty = true; };
    // Отсканировали новый товар — название, раздел и единицу подскажет сервер.
    scanField(F.elements.codes, async (code) => {
      if (val('name') || !deps.hint) return;
      const h = await deps.hint(code).catch(() => null);
      if (!h || !h.name || val('name')) return;
      F.elements.name.value = h.name;
      if (h.category && !val('category')) F.elements.category.value = h.category;
      if (UNIT[h.unit]) { F.elements.unit.value = h.unit; F.elements.unit.onchange(); }
      const p = F.querySelector('.stk-hint');
      p.textContent = `Нашли по штрихкоду: «${h.name}». Проверьте название и единицу.`;
      p.hidden = false;
    });
    F.elements.unit.onchange = () => {
      F.querySelectorAll('[data-unit]').forEach((n) => { n.textContent = UNIT[F.elements.unit.value]; });
      F.querySelector('[data-price-unit]').textContent = `₽ за ${PRICE_UNIT[F.elements.unit.value]}`;
    };
    F.onsubmit = async (e) => {
      e.preventDefault();
      if (busy) return;
      const err = F.querySelector('.zd-error');
      const fail = (m) => { err.textContent = m; err.hidden = false; };
      err.hidden = true;
      if (!val('name')) { fail('Укажите название'); return; }
      for (const [n, label] of [['qty', 'Остаток'], ['costPrice', 'Цена'], ['minQuantity', 'Порог']]) {
        const v = val(n);
        if (v && (parseNum(v) === null || parseNum(v) < 0)) { fail(`${label} — число от нуля`); return; }
      }
      const same = items.find((i) => String(i.name || '').trim().toLowerCase() === val('name').toLowerCase());
      if (same && !(await confirm(`«${same.name}» уже есть на складе${same.active === false ? ' (выключен)' : ''}: ${fmt(same.quantity)} ${UNIT[same.unit]}. Завести второй с таким же названием?`, { title: 'Такой продукт уже есть', ok: 'Завести второй' }))) return;
      busy = true;
      const okBtn = F.querySelector('.stk-ok');
      okBtn.disabled = true;
      okBtn.setAttribute('aria-busy', 'true');
      try {
        await call({ action: 'create', opId, ...Object.fromEntries(['name', 'category', 'unit', 'qty', 'costPrice', 'minQuantity', 'codes', 'note', 'supplier', 'expiresAt'].map((n) => [n, val(n)])), ware: F.elements.ware.checked });
        toast(F.elements.ware.checked ? 'Посуда добавлена' : 'Продукт добавлен');
        ware = F.elements.ware.checked;
        deps.onStock();
        w.close();
      } catch (er) {
        fail(er?.message || 'Не получилось добавить');
        busy = false;
        okBtn.disabled = false;
        okBtn.removeAttribute('aria-busy');
      }
    };
    F.elements.name.focus();
  }

  return {
    html, bind, open, openNew,
    close: () => { if (sheet) sheet.shut(); },
    isCounting: () => !!counting,
  };
}
