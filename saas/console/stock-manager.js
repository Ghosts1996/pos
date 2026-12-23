// Кабинет · «Склад» → «Остатки»: список продуктов и карточка каждого —
// приход, списание, фактический остаток, цена закупки, история с правкой и
// отменой ошибок, новый продукт, пересчёт всего склада. То же, что склад
// кассы, но с компьютера и телефона. Записывает сервер (saas-gateway/stock.js):
// остаток и журнал движений — одной записью, повтор запроса не задваивает.
//
// Модуль не знает о кабинете: всё нужное приходит параметрами (esc, call,
// confirm, toast), поэтому его проверяет e2e-stock-cabinet.js отдельно.

export const UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
export const PRICE_UNIT = { g: 'кг', kg: 'кг', ml: 'л', l: 'л', pcs: 'шт' };
const PER = { g: 'за килограмм', kg: 'за килограмм', ml: 'за литр', l: 'за литр', pcs: 'за штуку' };
const FAMILY = { g: ['kg', 'g'], kg: ['kg', 'g'], ml: ['l', 'ml'], l: ['l', 'ml'], pcs: ['pcs'] };
const FULL_UNIT = { g: 'Граммы (г)', kg: 'Килограммы (кг)', ml: 'Миллилитры (мл)', l: 'Литры (л)', pcs: 'Штуки (шт)' };
const REASONS = ['Порча / истёк срок', 'Бой / брак', 'Питание персонала', 'Угощение гостю', 'Проработка блюда'];
const TYPE = { receipt: 'Приход', writeoff: 'Списание', count: 'Инвентаризация', production: 'Заготовка', refund: 'Возврат', transfer: 'Перемещение', processing: 'Разделка', correction: 'Корректировка' };
const CANCELLED = { receipt: 'отменён', count: 'отменена', correction: 'отменена' };
const ROWS = 40;

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const inPrice = (q, u) => (u === 'g' || u === 'ml' ? q / 1000 : q);

/** Число из поля: «1 250,5» → 1250.5; не число — null. */
export function parseNum(v) {
  const s = String(v ?? '').replace(/[\s\u00a0\u202f₽]/g, '').replace(',', '.');
  return /^[+-]?(\d+\.?\d*|\.\d+)$/.test(s) && Math.abs(Number(s)) <= 1e9 ? Number(s) : null;
}
export const fmt = (n, digits = 3) => num(n).toLocaleString('ru-RU', { maximumFractionDigits: digits }).replace('-', '−');
export const rub = (n) => `${fmt(n, 2)} ₽`;
/** Для поля ввода: без пробелов, с запятой. */
const fieldNum = (n) => String(Math.round(num(n) * 1000) / 1000).replace('.', ',');
const convert = (v, from, to) => {
  if (from === to) return v;
  if ((from === 'g' && to === 'kg') || (from === 'ml' && to === 'l')) return v / 1000;
  if ((from === 'kg' && to === 'g') || (from === 'l' && to === 'ml')) return v * 1000;
  return v;
};

/** Средняя цена закупки после прихода — то же правило, что на сервере. */
export function averagePrice(item, addQty, price) {
  const old = num(item.costPrice);
  const have = Math.max(0, inPrice(num(item.quantity), item.unit));
  const add = inPrice(addQty, item.unit);
  if (!(price > 0)) return old;
  if (!(have > 0) || !(old > 0)) return Math.round(price * 100) / 100;
  return Math.round(((have * old + add * price) / (have + add)) * 100) / 100;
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

export function filterItems(items, { q = '', view = 'all' } = {}) {
  const words = String(q).toLowerCase().replace(/ё/g, 'е').split(/\s+/).filter(Boolean);
  const test = (VIEWS.find((v) => v[0] === view) || VIEWS[0])[2];
  return items.filter((x) => (view === 'off') === (x.active === false))
    .filter(test)
    .filter((x) => {
      const hay = `${x.name || ''} ${x.category || ''} ${x.gtin || ''}`.toLowerCase().replace(/ё/g, 'е');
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

const plural = (n, one, few, many) => {
  const a = Math.abs(n) % 100;
  const b = a % 10;
  return a > 10 && a < 20 ? many : b === 1 ? one : b > 1 && b < 5 ? few : many;
};
const newOp = () => {
  const a = new Uint8Array(12);
  (globalThis.crypto || window.crypto).getRandomValues(a);
  return [...a].map((x) => x.toString(16).padStart(2, '0')).join('');
};
const when = (ms) => {
  const d = new Date(ms);
  const p = (n) => String(n).padStart(2, '0');
  const year = d.getFullYear() === new Date().getFullYear() ? '' : `.${d.getFullYear()}`;
  return `${p(d.getDate())}.${p(d.getMonth() + 1)}${year}, ${p(d.getHours())}:${p(d.getMinutes())}`;
};
const ymdRu = (s) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(s || ''); return m ? `${m[3]}.${m[2]}.${m[1]}` : ''; };

const ICON = {
  pen: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 20h4L19 9l-4-4L4 16z"/><path d="M13.5 6.5l4 4"/></svg>',
  plus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg>',
  minus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12h14"/></svg>',
  scale: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h16M7 12h10M10 17h4"/></svg>',
  ruble: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 20V4h5a4.5 4.5 0 0 1 0 9H6M6 16.5h8"/></svg>',
  close: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18"/></svg>',
};

/**
 * deps: { esc, call(body) → данные, confirm(text, opts) → bool, toast(text),
 *   canEdit, storeKey, redraw(), onStock() — остатки или цены изменились,
 *   who(move) → «кто», zones(item) → html или '' }.
 */
export function createStockManager(deps) {
  const { esc, call, toast, storeKey } = deps;
  // Окно вопроса, закрываясь, возвращает странице прокрутку — а карточка под
  // ним ещё открыта.
  const confirm = async (text, opts) => {
    const r = await deps.confirm(text, opts);
    if (document.querySelector('.stk-overlay:not(.closing)')) document.documentElement.classList.add('zd-open');
    return r;
  };
  let items = [];
  let canEdit = !!deps.canEdit;
  let q = '';
  let view = 'all';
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
    return `<div class="stk-bar-text"><b>Посчитано ${t.n} из ${items.filter((x) => x.active !== false).length}</b>
        <span class="small muted">${t.minus ? `недостача ${rub(t.minus)}` : ''}${t.minus && t.plus ? ' · ' : ''}${t.plus ? `излишек ${rub(t.plus)}` : ''}${!t.minus && !t.plus ? (t.n ? 'всё сходится' : 'впишите, сколько на полках') : ''}</span>
        ${counting.error ? `<span class="small bad" role="alert">${esc(counting.error)}</span>` : ''}</div>
      <div class="stk-bar-btns"><button type="button" class="btn btn-ghost" id="stk-c-exit">Отмена</button>
        <button type="button" class="btn btn-primary" id="stk-c-go" ${!t.n || t.bad || counting.busy ? 'disabled' : ''} ${counting.busy ? 'aria-busy="true"' : ''}>Провести</button></div>`;
  };

  // ------------------------------------------------------------- список
  const priceText = (x) => (byRecipe(x) ? 'по рецепту' : num(x.costPrice) > 0 ? `${fmt(x.costPrice, 2)} ₽/${PRICE_UNIT[x.unit] || 'шт'}` : 'нет цены');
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
    const t = stockTotals(items);
    if (view !== 'all' && !t.by[view]) view = 'all';
    const shown = filterItems(items, { q, view: counting ? 'all' : view });
    const cut = all || q || counting ? shown.slice(0, 1000) : shown.slice(0, ROWS);
    const draft = !counting && canEdit ? readDraft() : null;
    if (!items.length) {
      return `<div class="card stk"><div class="stk-head"><div><b>Остатки</b></div>${canEdit ? `<div class="stk-tools"><button type="button" class="btn btn-primary" id="stk-new">Новый продукт</button></div>` : ''}</div>
        <p class="small muted" style="margin:10px 0 0">На складе пока пусто. Заведите первый продукт, загрузите накладную ниже или перенесите склад из прежней системы («Перенос данных»).</p></div>`;
    }
    return `<div class="card stk${counting ? ' is-counting' : ''}">
      <div class="stk-head"><div><b>${counting ? 'Пересчёт склада' : 'Остатки'}</b>
          <div class="small muted">${counting ? 'Впишите, сколько на самом деле. Продажи во время пересчёта учтутся сами.' : `${fmt(t.count)} ${plural(t.count, 'продукт', 'продукта', 'продуктов')}${t.value ? ` на ${rub(Math.round(t.value))}` : ''}`}</div></div>
        ${canEdit && !counting ? `<div class="stk-tools"><button type="button" class="btn btn-ghost" id="stk-count">Пересчёт</button><button type="button" class="btn btn-primary" id="stk-new">Новый продукт</button></div>` : ''}</div>
      ${draft ? `<div class="stk-draft"><span>Пересчёт не закончен: посчитано ${Object.keys(draft.lines).length}.</span><button type="button" class="btn-link" id="stk-c-resume">Продолжить</button><button type="button" class="btn-link muted" id="stk-c-drop">Сбросить</button></div>` : ''}
      <div class="stk-filter"><input id="stk-q" type="search" placeholder="Название, категория или штрихкод" value="${esc(q)}" aria-label="Поиск по складу" autocomplete="off">
        ${counting ? '' : `<div class="stk-chips" role="group" aria-label="Показать">${VIEWS.filter(([k]) => k === 'all' || t.by[k]).map(([k, label]) => `<button type="button" data-view="${k}" class="${k === view ? 'on' : ''}" aria-pressed="${k === view}">${label}${k === 'all' ? '' : ` <i>${t.by[k]}</i>`}</button>`).join('')}</div>`}</div>
      <div class="stk-list">
        ${counting ? '' : '<div class="stk-row head" aria-hidden="true"><span>Продукт</span><span>Остаток</span><span>Цена закупки</span><span>На сумму</span></div>'}
        ${cut.map(rowHtml).join('') || '<p class="small muted" style="padding:14px 2px;margin:0">Ничего не нашлось.</p>'}</div>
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
    if (!(await confirm(text, { title: 'Провести пересчёт?', ok: 'Провести' }))) return;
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
      toast(changed ? `Пересчёт проведён: изменено ${changed}` : 'Пересчёт проведён: всё сошлось');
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
    if (search) search.oninput = () => { q = search.value; redraw(); };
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

  // ------------------------------------------------------ окно карточки
  function mountSheet(cls, label) {
    const prev = document.activeElement;
    const wrap = document.createElement('div');
    wrap.className = 'zd-overlay stk-overlay';
    wrap.innerHTML = `<div class="zd-card stk-sheet ${cls}" role="dialog" aria-modal="true" aria-label="${esc(label)}"></div>`;
    document.body.appendChild(wrap);
    document.documentElement.classList.add('zd-open');
    const card = wrap.firstElementChild;
    const vv = window.visualViewport;
    const fit = () => {
      if (!vv) return;
      wrap.style.top = `${Math.max(0, vv.offsetTop)}px`;
      wrap.style.height = `${vv.height}px`;
      wrap.style.bottom = 'auto';
    };
    if (vv) { vv.addEventListener('resize', fit); vv.addEventListener('scroll', fit); fit(); }
    let ask = null;
    const close = () => {
      if (vv) { vv.removeEventListener('resize', fit); vv.removeEventListener('scroll', fit); }
      document.removeEventListener('keydown', key, true);
      wrap.classList.add('closing');
      document.documentElement.classList.remove('zd-open');
      setTimeout(() => wrap.remove(), 160);
      sheet = null;
      try { if (prev && prev.isConnected) prev.focus({ preventScroll: true }); } catch (_) { /* элемента уже нет */ }
    };
    const tryClose = async () => { if (!ask || await ask()) close(); };
    const top = () => { const o = document.querySelectorAll('.zd-overlay:not(.closing)'); return o[o.length - 1] === wrap; };
    const key = (e) => {
      if (!top()) return;
      if (e.key === 'Escape') { e.preventDefault(); tryClose(); return; }
      if (e.key !== 'Tab') return;
      const f = [...card.querySelectorAll('button,input,select,textarea,a[href]')].filter((x) => !x.disabled && x.offsetParent !== null);
      if (!f.length) return;
      if (e.shiftKey && document.activeElement === f[0]) { e.preventDefault(); f[f.length - 1].focus(); } else if (!e.shiftKey && document.activeElement === f[f.length - 1]) { e.preventDefault(); f[0].focus(); }
    };
    document.addEventListener('keydown', key, true);
    wrap.addEventListener('mousedown', (e) => { if (e.target === wrap) tryClose(); });
    requestAnimationFrame(() => wrap.classList.add('open'));
    return { wrap, card, close, tryClose, guard: (fn) => { ask = fn; } };
  }

  const field = (label, inner, hint = '', cls = '') => `<label class="stk-f ${cls}"><span>${label}</span>${inner}${hint ? `<small>${hint}</small>` : ''}</label>`;
  const unitSelect = (name, unit) => (FAMILY[unit].length > 1 ? `<select name="${name}" aria-label="Единица">${FAMILY[unit].map((u) => `<option value="${u}" ${u === unit ? 'selected' : ''}>${UNIT[u]}</option>`).join('')}</select>` : `<i>${UNIT[unit]}</i>`);
  const datalist = (id, values) => `<datalist id="${id}">${[...new Set(values.filter(Boolean))].sort((a, b) => a.localeCompare(b, 'ru')).slice(0, 200).map((v) => `<option value="${esc(v)}"></option>`).join('')}</datalist>`;
  const categories = () => items.map((x) => String(x.category || ''));
  const cardFields = (x) => `
    ${field('Название', `<input name="name" type="text" maxlength="120" value="${esc(x.name || '')}" autocomplete="off">`, '', 'wide')}
    ${field('Категория', `<input name="category" type="text" maxlength="60" list="stk-cats" value="${esc(x.category || '')}" autocomplete="off" placeholder="например, Молочка">${datalist('stk-cats', categories())}`)}
    ${field('Единица', `<select name="unit">${Object.keys(FULL_UNIT).map((u) => `<option value="${u}" ${u === x.unit ? 'selected' : ''}>${FULL_UNIT[u]}</option>`).join('')}</select>`)}`;
  const moreFields = (x) => `
    ${field('Сигнал «мало», когда осталось', `<div class="stk-in"><input name="minQuantity" type="text" inputmode="decimal" autocomplete="off" value="${num(x.minQuantity) > 0 ? fieldNum(x.minQuantity) : ''}" placeholder="не следить"><i data-unit>${UNIT[x.unit]}</i></div>`)}
    ${field('Штрихкод упаковки', `<input name="gtin" type="text" inputmode="numeric" autocomplete="off" value="${esc(x.gtin || '')}" placeholder="8–14 цифр">`)}
    ${field('Заметка', `<input name="note" type="text" maxlength="500" autocomplete="off" value="${esc(x.note || '')}">`, '', 'wide')}`;

  function open(id, form = '', arg = null) {
    if (sheet) sheet.shut();
    const live = () => items.find((x) => x.id === id) || null;
    if (!live()) return;
    const w = mountSheet('', live().name || 'Продукт');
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
        <div class="stk-tile${noPrice(it) ? ' warn' : ''}"><span>Цена закупки</span><b>${byRecipe(it) ? 'по рецепту' : num(it.costPrice) > 0 ? `${fmt(it.costPrice, 2)} ₽` : 'не указана'}</b><small>${byRecipe(it) ? 'считается из продуктов' : num(it.costPrice) > 0 ? PER[it.unit] : 'себестоимость блюд не посчитать'}</small></div>`;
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
        ${field('Сколько на самом деле', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" value="${fieldNum(it.quantity)}"><i>${UNIT[it.unit]}</i></div>`)}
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
        const d = n - num(it.quantity);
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
        if (left < -1e-6 && !(await confirm(`На складе ${fmt(it.quantity)} ${UNIT[it.unit]}. После списания остаток станет ${fmt(left)} ${UNIT[it.unit]}.`, { title: 'Списать в минус?', ok: 'Списать' }))) return undefined;
        body = { action: 'writeoff', qty: val('qty'), unit: val('unit') || it.unit, reason: val('reason'), force: left < -1e-6 };
      } else if (st.form === 'count') {
        const n = need('qty', true);
        if (n === null) return fail('Остаток — число от нуля');
        body = { action: 'count', single: true, reason: val('reason'), lines: [{ itemId: id, qty: n, was: num(it.quantity) }] };
      } else if (st.form === 'price') {
        const n = need('price', true);
        if (n === null) return fail('Цена — число от нуля');
        const r = F.elements.fix && F.elements.fix.checked ? lastReceipt() : null;
        body = { action: 'price', price: n, ...(r ? { moveId: r.id } : {}) };
      } else if (st.form === 'edit') {
        if (!val('name')) return fail('Укажите название');
        if (val('minQuantity') && need('minQuantity', true) === null) return fail('Порог — число');
        body = { action: 'edit', patch: { name: val('name'), category: val('category'), unit: val('unit'), minQuantity: val('minQuantity'), gtin: val('gtin'), note: val('note') } };
      } else if (st.form === 'fix') {
        if (need('price') === null) return fail('Цена — число больше нуля');
        body = { action: 'move', moveId: st.arg.id, price: val('price'), supplier: val('supplier'), expiresAt: val('expiresAt'), setPrice: F.elements.setPrice.checked };
      }
      if (!body) return undefined;
      st.busy = true;
      F.querySelector('.stk-ok').disabled = true;
      F.querySelector('.stk-ok').setAttribute('aria-busy', 'true');
      try {
        const r = await call({ itemId: id, opId: st.opId, ...body });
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
      const uses = [...(d.dishes || []).map((m) => `<span title="${m.cost === null ? 'себестоимость не посчитать' : `себестоимость ${rub(m.cost)}`}">${esc(m.name)}${m.cost === null ? '' : ` <i>${rub(m.cost)}${m.pct === null ? '' : ` · ${fmt(m.pct, 0)} %`}</i>`}</span>`), ...(d.prepared || []).map((m) => `<span>${esc(m.name)} <i>заготовка</i></span>`)];
      b.innerHTML = `${uses.length ? `<h3>Где используется</h3><div class="stk-uses${st.allUses ? ' open' : ''}">${uses.join('')}</div>${uses.length > 6 && !st.allUses ? `<button type="button" class="btn-link stk-uses-all">Показать все ${uses.length}</button>` : ''}<p class="small muted" style="margin:6px 0 0">Рядом — себестоимость порции и её доля в цене.</p>` : ''}
        <div class="stk-hist-head"><h3>История</h3><div class="stk-chips"><button type="button" data-tab="main" class="${st.tab === 'main' ? 'on' : ''}">Без продаж</button><button type="button" data-tab="all" class="${st.tab === 'all' ? 'on' : ''}">Всё</button></div></div>
        ${d.moves.length ? `<ul class="stk-hist">${d.moves.map(moveHtml).join('')}</ul>` : '<p class="small muted" style="margin:4px 0 0">Движений пока не было.</p>'}
        ${d.more ? '<button type="button" class="btn btn-ghost stk-older">Показать раньше</button>' : ''}
        ${canEdit ? `<div class="stk-foot"><button type="button" class="btn-link" data-do="edit">Изменить карточку</button><button type="button" class="btn-link" data-do="active">${it.active === false ? 'Включить' : 'Выключить'}</button><button type="button" class="btn-link danger" data-do="remove">Удалить</button></div>` : ''}`;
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
      on('[data-do]', (n) => ({ edit: () => showForm('edit'), active: toggleActive, remove: removeItem })[n.dataset.do]());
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

  const stopText = (stop) => {
    if (!stop) return '';
    const some = (l) => `${l.slice(0, 3).join(', ')}${l.length > 3 ? ` и ещё ${l.length - 3}` : ''}`;
    return `${stop.on && stop.on.length ? `. Снова в продаже: ${some(stop.on)}` : ''}${stop.off && stop.off.length ? `. В стоп-листе: ${some(stop.off)}` : ''}`;
  };

  // --------------------------------------------------- новый продукт
  function openNew(name = '') {
    if (sheet) sheet.shut();
    const w = mountSheet('', 'Новый продукт');
    const opId = newOp();
    let dirty = false;
    let busy = false;
    const x = { name, category: '', unit: 'kg', minQuantity: 0, gtin: '', note: '' };
    w.card.innerHTML = `<div class="stk-top"><div class="stk-title"><h2>Новый продукт</h2></div><button type="button" class="stk-x" aria-label="Закрыть">${ICON.close}</button></div>
      <form class="stk-form solo" novalidate><div class="stk-grid">${cardFields(x)}
        ${field('Сколько уже есть', `<div class="stk-in"><input name="qty" type="text" inputmode="decimal" autocomplete="off" placeholder="0"><i data-unit>${UNIT[x.unit]}</i></div>`)}
        ${field('Цена закупки', `<div class="stk-in"><input name="costPrice" type="text" inputmode="decimal" autocomplete="off" placeholder="0"><i data-price-unit>₽ за ${PRICE_UNIT[x.unit]}</i></div>`)}</div>
        <details class="stk-more-f"><summary>Ещё: сигнал «мало», штрихкод, поставщик, срок</summary><div class="stk-grid">${moreFields(x)}
          ${field('Поставщик', '<input name="supplier" type="text" maxlength="120" autocomplete="off">')}${field('Годен до', '<input name="expiresAt" type="date">')}</div></details>
        <p class="zd-error" role="alert" hidden></p>
        <div class="stk-form-btns"><button type="button" class="btn btn-ghost stk-no">Отмена</button><button type="submit" class="btn btn-primary stk-ok">Добавить</button></div></form>`;
    const F = w.card.querySelector('form');
    const val = (n) => F.elements[n].value.trim();
    w.guard(async () => !dirty || confirm('Вы начали заполнять, но не сохранили.', { title: 'Закрыть без сохранения?', ok: 'Закрыть' }));
    w.card.querySelector('.stk-x').onclick = () => w.tryClose();
    F.querySelector('.stk-no').onclick = () => w.tryClose();
    F.oninput = () => { dirty = true; };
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
        await call({ action: 'create', opId, ...Object.fromEntries(['name', 'category', 'unit', 'qty', 'costPrice', 'minQuantity', 'gtin', 'note', 'supplier', 'expiresAt'].map((n) => [n, val(n)])) });
        toast('Продукт добавлен');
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
