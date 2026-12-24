// Общее для окон склада в кабинете: числа и единицы, окно-лист, значки.
// Берут stock-manager.js (остатки) и recipe-manager.js (рецепты).

export const UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
export const PRICE_UNIT = { g: 'кг', kg: 'кг', ml: 'л', l: 'л', pcs: 'шт' };

export const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
export const inPrice = (q, u) => (u === 'g' || u === 'ml' ? q / 1000 : q);

/** Число из поля: «1 250,5» → 1250.5; не число — null. */
export function parseNum(v) {
  const s = String(v ?? '').replace(/[\s\u00a0\u202f₽]/g, '').replace(',', '.');
  return /^[+-]?(\d+\.?\d*|\.\d+)$/.test(s) && Math.abs(Number(s)) <= 1e9 ? Number(s) : null;
}
export const fmt = (n, digits = 3) => num(n).toLocaleString('ru-RU', { maximumFractionDigits: digits }).replace('-', '−');
export const rub = (n) => `${fmt(n, 2)} ₽`;
/** Для поля правки: ровно то, что хранится (до шести знаков), без пробелов, с
 *  запятой. Округлённое «0,013» вместо 0,0125 кг при сохранении меняло рецепт. */
export const fieldNum = (n) => String(Math.round(num(n) * 1e6) / 1e6).replace('.', ',');
/** Для поля пересчёта: остаток до третьего знака — его вписывают заново. */
export const shortNum = (n) => String(Math.round(num(n) * 1000) / 1000).replace('.', ',');
export const convert = (v, from, to) => {
  if (from === to) return v;
  if ((from === 'g' && to === 'kg') || (from === 'ml' && to === 'l')) return v / 1000;
  if ((from === 'kg' && to === 'g') || (from === 'l' && to === 'ml')) return v * 1000;
  return v;
};

export const plural = (n, one, few, many) => {
  const a = Math.abs(n) % 100;
  const b = a % 10;
  return a > 10 && a < 20 ? many : b === 1 ? one : b > 1 && b < 5 ? few : many;
};
/** Номер действия: повтор запроса с ним сервер не проводит второй раз. */
export const newOp = () => {
  const a = new Uint8Array(12);
  (globalThis.crypto || window.crypto).getRandomValues(a);
  return [...a].map((x) => x.toString(16).padStart(2, '0')).join('');
};
/** Слова поиска: «Ёжик  МОЛОКО» → ['ежик', 'молоко']. */
export const searchWords = (q) => String(q || '').toLowerCase().replace(/ё/g, 'е').split(/\s+/).filter(Boolean);
export const searchHay = (...parts) => parts.join(' ').toLowerCase().replace(/ё/g, 'е');

export const ICON = {
  code: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 8V5h3M17 5h3v3M20 16v3h-3M7 19H4v-3M8 9v6M11 9v6M13.5 9v6M16 9v6"/></svg>',
  pen: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 20h4L19 9l-4-4L4 16z"/><path d="M13.5 6.5l4 4"/></svg>',
  plus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg>',
  minus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12h14"/></svg>',
  scale: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h16M7 12h10M10 17h4"/></svg>',
  ruble: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 20V4h5a4.5 4.5 0 0 1 0 9H6M6 16.5h8"/></svg>',
  close: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18"/></svg>',
};

export const field = (label, inner, hint = '', cls = '') => `<label class="stk-f ${cls}"><span>${label}</span>${inner}${hint ? `<small>${hint}</small>` : ''}</label>`;

/** Что сервер поменял в стоп-листе — хвост сообщения. */
export const stopText = (stop) => {
  if (!stop) return '';
  const some = (l) => `${l.slice(0, 3).join(', ')}${l.length > 3 ? ` и ещё ${l.length - 3}` : ''}`;
  return `${stop.on && stop.on.length ? `. Снова в продаже: ${some(stop.on)}` : ''}${stop.off && stop.off.length ? `. В стоп-листе: ${some(stop.off)}` : ''}`;
};

const lockPage = () => document.documentElement.classList.toggle('zd-open', !!document.querySelector('.zd-overlay:not(.closing)'));

/** Окно вопроса, закрываясь, возвращает странице прокрутку, а карточка под ним
 *  ещё открыта — прокрутку страницы держим. */
export const keepLock = (confirm) => async (text, opts) => {
  const r = await confirm(text, opts);
  if (document.querySelector('.stk-overlay:not(.closing)')) document.documentElement.classList.add('zd-open');
  return r;
};

/** Окно-лист поверх кабинета: на телефоне — снизу, над клавиатурой. */
export function mountSheet({ label, cls = '', onClose = () => {} }) {
  const prev = document.activeElement;
  const wrap = document.createElement('div');
  wrap.className = 'zd-overlay stk-overlay';
  const card = document.createElement('div');
  card.className = `zd-card stk-sheet ${cls}`;
  card.setAttribute('role', 'dialog');
  card.setAttribute('aria-modal', 'true');
  card.setAttribute('aria-label', label);
  wrap.appendChild(card);
  document.body.appendChild(wrap);
  lockPage();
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
    lockPage();
    setTimeout(() => wrap.remove(), 160);
    onClose();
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
