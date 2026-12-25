// «Пятница, 21:00» на главной — живая касса официанта в телефоне.
// Экраны — те же, что в приложении кассы и в анимациях инструкции
// (guide-scenes.js, стили guide.css, столы — gx-hall.js): зал схемой и
// списком, счёт стола, «Добавить» → меню, «На кухню», «Оплатить» → чек;
// меню ☰ — очередь заказов из приложения гостя, кухня и бар, брони,
// X-отчёт, история чеков. Здесь всё нажимается по-настоящему; данные —
// только в памяти страницы, на сервер ничего не уходит.
//
//   mountKassaDemo(элемент, { onEvent(text, kind), onRevenue(total, checks) })
//   → { guestCall(), guestOrder(itemId, qty), guestPay(), guestState(), onGuest(fn) }

import { hallFace, hallField } from './gx-hall.js';

const P = {
  rows: '<rect x="4" y="4.5" width="16" height="6" rx="2"/><rect x="4" y="13.5" width="16" height="6" rx="2"/>',
  map: '<path d="M9 4 3.5 6.5v13L9 17l6 2.5 5.5-2.5V4L15 6.5zM9 4v13M15 6.5v13"/>',
  chev: '<path d="m9.5 6 6 6-6 6"/>',
  bag: '<path d="M5.5 8.5h13l-1 11.5h-11zM9 8.5V7a3 3 0 0 1 6 0v1.5"/>',
  menu: '<path d="M4 7h16M4 12h16M4 17h16"/>',
  back: '<path d="M19 12H5M11 6l-6 6 6 6"/>',
  bell: '<path d="M6 16.5V11a6 6 0 0 1 12 0v5.5l1.5 1.5h-15zM10 20.5a2 2 0 0 0 4 0"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  minus: '<path d="M5 12h14"/>',
  timer: '<circle cx="12" cy="13.5" r="7.5"/><path d="M12 9.5v4l2.6 2M9.5 2.5h5"/>',
  store: '<path d="M4 9.5 5.6 4h12.8L20 9.5M4 9.5V20h16V9.5M4 9.5h16M9.5 20v-5.5h5V20"/>',
  table: '<path d="M3.5 8.5h17M6.5 8.5V19M17.5 8.5V19M8 13h8"/>',
  tray: '<path d="M3.5 17.5h17M5.5 17.5a6.5 6.5 0 0 1 13 0M12 9V7M10 7h4"/>',
  cal: '<rect x="4" y="5" width="16" height="15" rx="2.5"/><path d="M8.5 3v4M15.5 3v4M4 10h16"/>',
  receipt: '<path d="M6 3h12v18l-3-1.8-3 1.8-3-1.8L6 21zM9 8h6M9 12h6M9 16h3"/>',
  cash: '<rect x="3" y="6.5" width="18" height="11" rx="2"/><circle cx="12" cy="12" r="2.6"/><path d="M6.5 9.5v.01M17.5 14.5v.01"/>',
  hist: '<path d="M4.5 12a7.5 7.5 0 1 0 2.2-5.3M4.5 4.5v3.7h3.7M12 8v4.2l3 1.8"/>',
  check: '<path d="M5 12.5l4.5 4.5L19 7.5"/>',
  checks: '<path d="M10 6h10M10 12h10M10 18h10M3.5 6l1.2 1.2L7 5M3.5 12l1.2 1.2L7 11M3.5 18l1.2 1.2L7 17"/>',
  search: '<circle cx="11" cy="11" r="6.5"/><path d="m20 20-4.2-4.2"/>',
  user: '<circle cx="12" cy="8.5" r="3.8"/><path d="M4.5 20c1.4-3.6 4.4-5.2 7.5-5.2s6.1 1.6 7.5 5.2"/>',
  seat: '<path d="M6 11V8a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v3M4 12a1.8 1.8 0 0 1 3.6 0v2h8.8v-2a1.8 1.8 0 0 1 3.6 0v5H4zM6 17v2M18 17v2"/>',
  fork: '<path d="M7 3v7.5M5 3v4.5a2 2 0 0 0 4 0V3M7 10.5V21M17 3c-2.2 1.6-3.2 4.2-3.2 7.4h3.2V21"/>',
  cup: '<path d="M6 4h12l-1.6 14.6a2 2 0 0 1-2 1.9H9.6a2 2 0 0 1-2-1.9zM6.5 9h11"/>',
  split: '<path d="M12 21v-7M12 14 6 8M12 14l6-6M4.5 4.5h4v4M19.5 4.5h-4v4"/>',
  tag: '<path d="M3.5 12.5V4.5h8l9 9-8 8z"/><circle cx="8" cy="9" r="1.4"/>',
  card: '<rect x="3" y="6" width="18" height="12" rx="2"/><path d="M3 10h18M7 15h3"/>',
  swap: '<path d="M4 8h14l-3.5-3.5M20 16H6l3.5 3.5"/>',
  pen: '<path d="M4 20h4L19 9l-4-4L4 16zM13.5 6.5l4 4"/>',
  printer: '<path d="M7 9V3.5h10V9M7 17H4.5V9h15v8H17M7 13.5h10v7H7z"/>',
  wallet: '<path d="M4 7.5A2.5 2.5 0 0 1 6.5 5H18v3M4 7.5V18a2 2 0 0 0 2 2h14V8H6.5A2.5 2.5 0 0 1 4 7.5zM16.5 14h.01"/>',
  play: '<path d="M8 5.5v13l10.5-6.5z" fill="currentColor" stroke="none"/>',
  close: '<path d="M6 6l12 12M18 6 6 18"/>',
  wifi: '<path d="M3.5 9.5a12 12 0 0 1 17 0M6.5 12.5a7.6 7.6 0 0 1 11 0M9.5 15.5a3.4 3.4 0 0 1 5 0M12 19h.01"/>',
  phone: '<rect x="7" y="2.5" width="10" height="19" rx="2.5"/><path d="M11 18.5h2"/>',
  chart: '<path d="M5 20V11M12 20V4.5M19 20v-6.5"/>',
  percent: '<path d="M19 5 5 19"/><circle cx="7" cy="7" r="2.3"/><circle cx="17" cy="17" r="2.3"/>',
};
const ic = (name, size = 22, sw = 1.8) =>
  `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="${sw}" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${P[name] || ''}</svg>`;
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const rub = (n) => `${Math.round(n).toLocaleString('ru-RU')} ₽`;
const num = (n) => Math.round(n).toLocaleString('ru-RU');
const a = (act, arg = '') => ` data-a="${act}"${arg !== '' ? ` data-arg="${esc(arg)}"` : ''} role="button" tabindex="0"`;

// Меню демо-заведения — фото из saas/console/demo-menu (авторы — #/demo-photos).
const CATS = [
  { id: 'hot', n: 'Горячее', icon: 'fork', img: 'carbonara' },
  { id: 'snack', n: 'Салаты и закуски', icon: 'fork', img: 'caesar' },
  { id: 'dessert', n: 'Десерты', icon: 'cup', img: 'cheesecake' },
  { id: 'coffee', n: 'Кофе и чай', icon: 'cup', img: 'latte' },
  { id: 'drinks', n: 'Напитки', icon: 'cup', img: 'lemonade' },
];
// Выход порции — под названием блюда, как в меню гостя.
const WEIGHT = { pasta: '320 г', burger: '350 г', ramen: '450 мл', khachapuri: '380 г', caesar: '280 г', fries: '150 г', sticks: '160 г',
  greek: '250 г', cake: '150 г', fondant: '120 г', syrniki: '220 г', latte: '350 мл', cappuccino: '250 мл', tea: '500 мл',
  lemonade: '400 мл', mors: '300 мл', cola: '330 мл' };
const ITEMS = [
  ['pasta', 'hot', 'Паста карбонара', 690, 'carbonara', true], ['burger', 'hot', 'Бургер с говядиной', 610, 'burger', true],
  ['ramen', 'hot', 'Рамен', 590, 'ramen', true], ['khachapuri', 'hot', 'Хачапури по-аджарски', 560, 'khachapuri', true],
  ['caesar', 'snack', 'Цезарь с курицей', 520, 'caesar', true], ['fries', 'snack', 'Картофель фри', 290, 'fries', true],
  ['sticks', 'snack', 'Сырные палочки', 380, 'cheese-sticks', true], ['greek', 'snack', 'Греческий салат', 460, 'greek', true],
  ['cake', 'dessert', 'Чизкейк', 350, 'cheesecake', true], ['fondant', 'dessert', 'Шоколадный фондан', 380, 'fondant', true],
  ['syrniki', 'dessert', 'Сырники', 410, 'syrniki', true],
  ['latte', 'coffee', 'Латте', 260, 'latte', false], ['cappuccino', 'coffee', 'Капучино', 240, 'cappuccino', false],
  ['tea', 'coffee', 'Улун', 290, 'oolong', false],
  ['lemonade', 'drinks', 'Лимонад манго', 390, 'lemonade', false], ['mors', 'drinks', 'Морс клюквенный', 220, 'mors', false],
  ['cola', 'drinks', 'Кола', 180, 'cola', false],
].map(([id, cat, n, p, img, kitchen]) => ({ id, cat, n, p, img, kitchen, w: WEIGHT[id] || '' }));
const ITEM = new Map(ITEMS.map((i) => [i.id, i]));

// Зал — расстановка столов в gx-hall.js.
const TABLES = [
  { id: 'd8', n: 'Диван 8', s: 8, min: 81, who: 'День рождения', items: { pasta: 2, burger: 2, caesar: 2, lemonade: 4, cake: 2 } },
  { id: 'bar', n: 'Бар', s: 6, min: 30, who: 'Кирилл', items: { latte: 2, cola: 1, sticks: 1 } },
  { id: 't1', n: 'Стол 1', s: 2, min: 64, who: 'Аня', items: { caesar: 1, pasta: 1, tea: 2 } },
  { id: 't2', n: 'Стол 2', s: 2 },
  { id: 't3', n: 'Стол 3', s: 4, min: 47, who: 'Гость из приложения', guest: true, items: { lemonade: 1, pasta: 1, cake: 1 } },
  { id: 't4', n: 'Стол 4', s: 4, min: 79, who: 'Максим', items: { burger: 2, fries: 2, cola: 2 } },
  { id: 't5', n: 'Стол 5', s: 4, booking: { time: '21:30', name: 'Анна', guests: 4 } },
  { id: 't6', n: 'Стол 6', s: 6 },
];
const SESSION_MIN = 90;

export function mountKassaDemo(root, hooks = {}) {
  const now = () => Date.now();
  const tables = new Map();
  for (const t of TABLES) {
    tables.set(t.id, {
      id: t.id, n: t.n, s: t.s, guest: !!t.guest,
      booking: t.booking ? { ...t.booking, confirmed: false } : null,
      open: !!t.items, who: t.who || '', since: now() - (t.min || 0) * 60000, extra: 0,
      items: new Map(Object.entries(t.items || {})), sent: new Map(Object.entries(t.items || {})), notes: new Map(),
      discount: 0, call: false, paidOnline: 0, ready: true, served: !!t.items, toServe: false,
    });
  }
  const shift = { revenue: 48320, checks: 37, cash: 12400, card: 31900, term: 4020, no: 1057 };
  const history = [
    { no: 1054, table: 'Стол 4', time: '20:41', total: 3920, how: 'Картой', lines: [['Бургер с говядиной', 2, 610], ['Картофель фри', 4, 290], ['Лимонад манго', 4, 390]] },
    { no: 1055, table: 'Бар', time: '20:52', total: 780, how: 'Наличными', lines: [['Латте', 3, 260]] },
    { no: 1056, table: 'Стол 2', time: '20:58', total: 1490, how: 'По СБП', lines: [['Рамен', 1, 590], ['Сырники', 1, 410], ['Улун', 1, 290], ['Морс клюквенный', 1, 220]] },
  ];
  const queue = []; // заказы и вызовы из приложения гостя
  const guestSubs = [];

  const t3 = () => tables.get('t3');
  const sumOf = (t) => [...t.items.entries()].reduce((s, [id, q]) => s + (ITEM.get(id)?.p || 0) * q, 0);
  const totalOf = (t) => Math.max(0, sumOf(t) - Math.round(sumOf(t) * t.discount / 100));
  const unsent = (t) => [...t.items.entries()].reduce((s, [id, q]) => s + Math.max(0, q - (t.sent.get(id) || 0)), 0);
  const leftMs = (t) => t.since + (SESSION_MIN + t.extra) * 60000 - now();
  const stOf = (t) => {
    if (!t.open) return t.booking ? 'res' : 'free';
    if (t.call) return 'alert';
    if (queue.some((q) => !q.done && q.kind === 'order' && q.tid === t.id)) return 'order';
    if (t.toServe) return 'ready';
    const l = leftMs(t);
    return l < 0 ? 'alert' : l < 15 * 60000 ? 'warn' : 'busy';
  };
  // Часы демо идут от пятницы, 21:00 — как в подписи витрины.
  const born = now();
  const timeNow = () => { const d = new Date(2026, 10, 27, 21, 0, 0); d.setSeconds(Math.floor((now() - born) / 1000)); return d.toTimeString().slice(0, 5); };
  const ev = (text, kind = '') => hooks.onEvent?.(text, kind);
  const guestChanged = () => guestSubs.forEach((fn) => fn(guestState()));
  const guestState = () => {
    const t = t3();
    return { open: t.open, items: [...t.items.entries()].map(([id, q]) => ({ id, n: ITEM.get(id).n, q, sum: ITEM.get(id).p * q })),
      total: totalOf(t), call: t.call, paidOnline: t.paidOnline, since: t.since };
  };

  // ---- Рамка телефона и слои ----
  root.innerHTML = `<div class="gx kd"><div class="gx-phone"><div class="gx-screen"><div class="gx-island"></div></div></div></div>`;
  const screen = root.querySelector('.gx-screen');
  const fit = () => { const w = screen.clientWidth; if (w) screen.style.setProperty('--s', String(w / 360)); };
  fit();
  const ro = typeof ResizeObserver === 'function' ? new ResizeObserver(fit) : null;
  ro?.observe(screen);

  const stack = [{ name: 'hall' }];
  let over = null; // { kind, html }
  let picked = '', asList = false; // выбранный стол; зал списком
  let toastTimer = null;

  const layer = (cls, html) => {
    const d = document.createElement('div');
    d.className = `gx-layer ${cls}`;
    d.innerHTML = `<div class="gx-view">${html}</div>`;
    return d;
  };
  const base = () => screen.querySelector('.gx-layer.base:not(.leaving)');
  const draw = (anim = '') => {
    const top = stack[stack.length - 1];
    const html = SCREENS[top.name](top);
    const old = base();
    const fresh = layer('base', html);
    if (old && anim) {
      old.classList.add('leaving', anim === 'push' ? 'out-push' : 'out-back');
      fresh.classList.add(anim === 'push' ? 'in-push' : 'in-back');
      screen.insertBefore(fresh, screen.querySelector('.gx-layer.over'));
      setTimeout(() => old.remove(), 520);
    } else {
      const keepScroll = old?.querySelector('[data-scroll]')?.scrollTop || 0;
      screen.insertBefore(fresh, old || screen.querySelector('.gx-layer.over'));
      old?.remove();
      const sc = fresh.querySelector('[data-scroll]');
      if (sc && !anim) sc.scrollTop = keepScroll;
    }
    drawOver();
  };
  const drawOver = (animate = false) => {
    screen.querySelectorAll('.gx-layer.over').forEach((l) => l.remove());
    if (!over) return;
    const l = layer(`over ${over.kind}`, over.html());
    if (!animate) { l.style.animation = 'none'; l.querySelectorAll('.gx-panel, .gx-scrim').forEach((p) => { p.style.animation = 'none'; }); }
    screen.appendChild(l);
    l.querySelector('input')?.focus({ preventScroll: true });
  };
  const push = (name, params = {}) => { over = null; stack.push({ name, ...params }); draw('push'); };
  const back = () => { over = null; if (stack.length > 1) { stack.pop(); draw('back'); } };
  const home = () => { over = null; stack.length = 1; draw('back'); };
  const refresh = () => draw();
  const openOver = (kind, html) => { over = { kind, html }; drawOver(true); };
  const closeOver = () => {
    const l = screen.querySelector('.gx-layer.over');
    over = null;
    if (!l) return;
    l.classList.add('out');
    setTimeout(() => l.remove(), 300);
  };
  const toast = (text) => {
    clearTimeout(toastTimer);
    screen.querySelectorAll('.gx-layer.toastl').forEach((l) => l.remove());
    const l = layer('over toast toastl', `<div class="gx-panel gx-toastbox">${ic('check', 18, 2.2)}${esc(text)}</div>`);
    l.style.pointerEvents = 'none';
    screen.appendChild(l);
    toastTimer = setTimeout(() => { l.classList.add('out'); setTimeout(() => l.remove(), 260); }, 2200);
  };

  // ---- Общие кусочки экрана ----
  const status = () => `<div class="gx-status"><span>${timeNow()}</span><span style="display:flex;gap:6px;align-items:center">${ic('wifi', 13, 2)}<i></i></span></div>`;
  const bar = ({ title, sub = '', left = 'back', right = '' }) => `<div class="gx-bar">
    <div class="gx-bar-btn"${a(left === 'menu' ? 'drawer' : 'back')} aria-label="${left === 'menu' ? 'Меню' : 'Назад'}">${ic(left === 'menu' ? 'menu' : 'back', 24)}</div>
    <div class="gx-bar-title"><b>${esc(title)}</b>${sub ? `<span>${esc(sub)}</span>` : ''}</div>${right}</div>`;
  const btn = (label, act, arg = '', { kind = '', icon = '', style = '' } = {}) =>
    `<div class="gx-b ${kind}"${a(act, arg)}${style ? ` style="${style}"` : ''}>${icon ? ic(icon, 18, 2) : ''}${label}</div>`;
  const sheet = (body) => `<div class="gx-scrim"${a('closeOver')}></div><div class="gx-panel gx-sheet"><div class="gx-grab"></div>${body}</div>`;
  const dialog = (title, body, acts) => `<div class="gx-scrim"${a('closeOver')}></div><div class="gx-panel gx-dialog"><h4>${title}</h4>${body}<div class="gx-acts">${acts}</div></div>`;
  const pending = () => queue.filter((q) => !q.done).length;

  // ---- Экраны ----
  // Время на столе — как в кассе: «1 ч 04», «29 мин», «−4 мин».
  const mins = (ms) => Math.round(ms / 60000 + (ms > 0 ? 0.49 : -0.49));
  const hallTime = (ms) => { const m = mins(ms), h = Math.floor(Math.abs(m) / 60), r = Math.abs(m) % 60; return `${m < 0 ? '−' : ''}${h ? `${h} ч ${String(r).padStart(2, '0')}` : `${r} мин`}`; };
  const seatsOf = (n) => `${n} ${n < 5 ? 'места' : 'мест'}`;
  const endOf = (t) => { const d = new Date(2026, 10, 27, 21, 0, 0); d.setSeconds(Math.floor((now() - born + leftMs(t)) / 1000)); return d.toTimeString().slice(0, 5); };
  const isOpen = (st) => !['free', 'res'].includes(st);
  const ordered = (t) => queue.some((q) => !q.done && q.kind === 'order' && q.tid === t.id);
  // Одна строка о главном: к кому и зачем подойти.
  const msgOf = (t) => ({ alert: t.call ? 'Гость зовёт' : 'Время вышло', order: 'Новый заказ', ready: 'Готово, заберите', warn: 'Скоро уходят',
    busy: `ещё ${hallTime(leftMs(t))}`, res: `бронь ${t.booking?.time}, ${t.booking?.guests} гостя`, free: `свободен, ${seatsOf(t.s)}` })[stOf(t)];
  const onHall = (t, i) => {
    const st = stOf(t);
    return { i, n: t.n, s: t.s, st, left: leftMs(t) / ((SESSION_MIN + t.extra) * 60000),
      lines: isOpen(st) ? [t.call ? 'зовут' : hallTime(leftMs(t)), rub(totalOf(t))] : st === 'res' ? [t.booking.time] : [] };
  };
  const dishIcons = (t) => {
    const list = [...t.items.entries()], more = list.length - 4;
    return `<div class="gx-hp-p">${list.slice(0, 4).map(([iid, q], k) => `<i style="background-image:url(/demo-menu/${ITEM.get(iid).img}.jpg)">${more > 0 && k === 3 ? `<em>ещё ${more + 1}</em>` : q > 1 ? `<em>${q}</em>` : ''}</i>`).join('')}</div>`;
  };
  // Карточка внизу зала: «Сейчас в зале» или выбранный стол.
  const nowPanel = () => {
    const all = [...tables.values()], busy = all.filter((t) => t.open);
    const ICON = { alert: ['bell', 'var(--bad)'], order: ['bag', 'var(--order)'], ready: ['tray', 'var(--ok)'], warn: ['timer', 'var(--warn)'], res: ['cal', 'var(--res)'] };
    const rows = Object.keys(ICON).flatMap((k) => all.filter((t) => stOf(t) === k)).slice(0, 2);
    return `<div class="gx-hp"><h5>Сейчас в зале</h5>
      <div class="gx-hp-n"><span><b>${busy.length} из ${all.length}</b>занято</span><span><b>${busy.reduce((s, t) => s + Math.max(1, t.g || t.s - 1), 0)}</b>гостей</span><span><b>${rub(busy.reduce((s, t) => s + totalOf(t), 0))}</b>в счетах</span></div>
      <div>${rows.map((t) => { const [i, c] = ICON[stOf(t)]; return `<div class="gx-hp-r"${a('table', t.id)}><i style="color:${c}">${ic(i, 18, 2)}</i><span>${esc(t.n)}: ${msgOf(t).toLowerCase()}</span>${ic('chev', 17)}</div>`; }).join('')
        || '<div class="gx-hp-r"><span class="gx-mu">Нажмите на стол, чтобы открыть его счёт</span></div>'}</div></div>`;
  };
  const tablePanel = (t) => {
    const st = stOf(t);
    if (!t.open) {
      return `<div class="gx-hp"><div class="gx-hp-h"><div><h5>${esc(t.n)}</h5><span class="${st}">${msgOf(t)}</span>${t.booking ? `<span>${esc(t.booking.name)}${t.booking.confirmed ? ', подтверждена' : ''}</span>` : ''}</div></div>
        <div class="gx-hp-b">${t.booking && !t.booking.confirmed ? btn('Подтвердить', 'confirmBooking', t.id, { kind: 'ghost' }) : ''}${t.booking ? btn('Посадить', 'seat', t.id) : btn('Открыть стол', 'startAsk', t.id)}</div></div>`;
    }
    return `<div class="gx-hp"><div class="gx-hp-h"${a('check', t.id)}><div><h5>${esc(t.n)}</h5><span class="${st}">${msgOf(t)}${t.who ? `, ${esc(t.who)}` : ''}</span></div><b>${rub(totalOf(t))}</b></div>
      ${dishIcons(t)}
      <div class="gx-hp-b">${st === 'order' ? btn('Посмотреть заказ', 'go', 'queue') : t.items.size ? `${btn('Меню', 'menuOf', t.id, { kind: 'ghost', style: 'flex:0 0 96px' })}${btn('Оплатить', 'payOf', t.id)}` : btn('Добавить блюда', 'menuOf', t.id)}</div></div>`;
  };
  const counts = () => {
    const all = [...tables.values()].map(stOf);
    return { all: all.length, free: all.filter((s) => s === 'free').length, busy: all.filter(isOpen).length };
  };
  const row = (t) => {
    const st = stOf(t);
    return `<div class="gx-tr ${st}"${a('check', t.id)}>${hallFace(onHall(t))}<div class="gx-tr-b"><div><div class="gx-tr-h"><span>${esc(t.n)}</span><span>${t.open ? rub(totalOf(t)) : ''}</span></div>
      <div class="gx-tr-w">${esc(t.open ? t.who || 'Без имени' : `${t.booking.name}, ${t.booking.guests} гостя`)}</div></div><span class="gx-tr-s ${st}">${msgOf(t)}</span></div></div>`;
  };
  const qtyLine = (iid) => `<span class="gx-step"><span${a('qty-', iid)} aria-label="Меньше">${ic('minus', 13, 2.2)}</span><i>${tables.get(curTable()).items.get(iid) || 0}</i><span${a('qty+', iid)} aria-label="Больше">${ic('plus', 13, 2.2)}</span></span>`;
  const menuTop = () => `<div class="gx-bar"><div class="gx-bar-btn"${a('back')} aria-label="Назад">${ic('back', 22)}</div>
    <div class="gx-search" style="flex:1;margin:0"${a('push', 'all')}>${ic('search', 17)}Поиск по меню</div></div>`;
  const toCheck = () => {
    const t = tables.get(curTable()), n = [...t.items.values()].reduce((s, q) => s + q, 0);
    return `<div class="gx-bottom"><div class="gx-b gx-tocheck"${a('tocheck')}><span>К счёту${n ? `, ${n} ${n % 10 === 1 && n % 100 !== 11 ? 'блюдо' : n % 10 > 1 && n % 10 < 5 && (n < 10 || n > 20) ? 'блюда' : 'блюд'}` : ''}</span>${n ? `<b>${rub(totalOf(t))}</b>` : ''}</div></div>`;
  };
  const SCREENS = {
    hall() {
      const c = counts(), q = pending(), all = [...tables.values()];
      const chosen = picked && tables.get(picked);
      const head = `${status()}${bar({ title: 'Зал', sub: 'Анна, официант', left: 'menu',
        right: `<div class="gx-bar-btn" style="position:relative"${a('push', 'queue')} aria-label="Очередь заказов">${ic('tray', 20)}${q ? `<span class="gx-badge kd-badge">${q}</span>` : ''}</div>
          <div class="gx-bar-btn"${a('view')} aria-label="${asList ? 'Показать схему' : 'Показать списком'}">${ic(asList ? 'map' : 'rows', 20)}</div>` })}
        <div class="gx-chips"><span class="gx-chip on">Все <em>${c.all}</em></span><span class="gx-chip">Свободны <em>${c.free}</em></span><span class="gx-chip">Заняты <em>${c.busy}</em></span></div>`;
      if (asList) {
        const by = (...s) => all.filter((t) => s.includes(stOf(t)));
        const block = (title, list) => (list.length ? `<div class="gx-rows-t">${title}</div><div class="gx-rows">${list.map(row).join('')}</div>` : '');
        const free = by('free');
        return `<div class="gx-app">${head}<div class="kd-scroll" data-scroll style="top:136px">${block('Нужно подойти', by('alert', 'order', 'ready', 'warn'))}${block('Заняты', by('busy'))}${block('Бронь', by('res'))}
          ${free.length ? `<div class="gx-rows-t">Свободны</div><div class="gx-frees">${free.map((t) => `<div${a('table', t.id)}>${esc(t.n)}<span>${seatsOf(t.s)}</span></div>`).join('')}</div>` : ''}<div style="height:20px"></div></div></div>`;
      }
      return `<div class="gx-app">${head}
        <div class="gx-map"${chosen ? a('unpick') : ''}>${hallField(all.map((t) => ({ ...onHall(t), ...(t.id === picked ? { st: 'sel' } : {}), id: t.id })), (t) => a('table', t.id))}</div>
        ${chosen ? tablePanel(chosen) : nowPanel()}</div>`;
    },
    check({ id }) {
      const t = tables.get(id);
      const l = leftMs(t);
      const items = [...t.items.entries()];
      const n = unsent(t);
      const ACT = [['tag', 'Подписать'], ['card', t.discount ? `Скидка ${t.discount} %` : 'Скидка'], ['swap', 'Пересадить'], ['split', 'Разделить'], ['timer', 'Время'], ['receipt', 'Предчек']];
      const list = items.length ? `<div class="gx-card gx-lines">${items.map(([iid, q]) => {
        const m = ITEM.get(iid), fresh = q > (t.sent.get(iid) || 0), note = t.notes.get(iid);
        return `<div class="gx-line${fresh ? ' kd-fresh' : ''}"><i class="gx-sm${!fresh && t.served ? ' on' : ''}">${!fresh && t.served ? ic('check', 13, 3) : ''}</i>
          <div class="gx-line-t"><b>${esc(m.n)}</b><span>${rub(m.p)} × ${q}</span><em${note ? '' : ' class="kd-add"'}${a('note', iid)}>${ic(note ? 'pen' : 'plus', 11, 2)}${esc(note || 'пожелание')}</em></div>
          <div class="gx-line-s"><b>${rub(m.p * q)}</b>${qtyLine(iid)}</div></div>`;
      }).join('')}${t.discount ? `<div class="gx-line"><div class="gx-line-t"><b>Скидка ${t.discount} %</b><span>по карте гостя</span></div><div class="gx-line-s"><b>−${rub(sumOf(t) - totalOf(t))}</b></div></div>` : ''}</div>`
        : `<div class="gx-card kd-empty"${a('push', 'cats')}><span class="gx-brass">${ic('fork', 26)}</span><b>Заказ пока пуст</b><span class="gx-mu gx-small">Нажмите, чтобы открыть меню</span></div>`;
      const strip = (icon, title, sub, act = '', cls = '') => `<div class="gx-strip ${cls}">${ic(icon, 19)}<div style="flex:1;min-width:0"><b style="display:block;font-size:13.5px">${title}</b><span class="gx-mu" style="font-size:11.5px">${sub}</span></div>${act}</div>`;
      return `<div class="gx-app">${status()}${bar({ title: t.n })}
        <div class="kd-scroll" data-scroll>
        <div class="gx-time"><div><b data-left="${id}">${l < 0 ? 'Время вышло' : `Осталось ${hallTime(l)}`}</b><span>до ${endOf(t)}, за столом ${hallTime(now() - t.since)}</span></div>${btn('Время', 'act', `timer:${id}`, { kind: 'ghost sm', icon: 'timer' })}</div>
        <div class="gx-time-l"><i style="width:${Math.max(2, Math.min(100, 100 * l / ((SESSION_MIN + t.extra) * 60000)))}%${l < 15 * 60000 ? `;background:var(--${l < 0 ? 'bad' : 'warn'})` : ''}"></i></div>
        <div class="gx-who"><span>${ic('user', 13, 2)}${esc(t.who || 'Без имени')}</span></div>
        ${t.call ? strip('bell', 'Гость зовёт официанта', 'из приложения за столом', btn('Подошёл', 'answer', id, { kind: 'sm' }), 'kd-call') : ''}
        ${t.paidOnline ? strip('check', `Оплачено онлайн: ${rub(t.paidOnline)}`, 'гость заплатил по СБП — закройте стол', '', 'kd-paid') : ''}
        ${t.toServe ? strip('tray', 'Блюда готовы', 'кухня ждёт официанта', btn('Подать всё', 'serve', id, { kind: 'sm' }), 'kd-paid') : ''}
        <div class="gx-acts-grid">${ACT.map(([icn, ti]) => `<div class="gx-act"${a('act', `${icn}:${id}`)}>${ic(icn, 19)}<b>${ti}</b></div>`).join('')}</div>
        <div class="gx-order"><b>Заказ</b><span>${items.length ? `${items.length} поз.` : ''}</span>${btn('Добавить', 'push', 'cats', { kind: 'sm', icon: 'plus' })}</div>
        ${n ? strip('receipt', `Новое в заказе: ${n} шт.`, 'кухня его ещё не видит', btn('На кухню', 'send', id, { kind: 'sm' })) : ''}
        ${list}<div style="height:112px"></div></div>
        <div class="gx-foot-bar"><div><span>Итого</span><b>${rub(totalOf(t))}</b></div>
          <span class="gx-pre"${a('act', `receipt:${id}`)}>${ic('receipt', 17)}Предчек</span>${btn('Оплатить', 'pay', id)}</div>
      </div>`;
    },
    cats() {
      return `<div class="gx-app">${status()}${menuTop()}
        <div class="kd-scroll" data-scroll><div class="gx-tiles gx-cats">${CATS.map((c) => { const k = ITEMS.filter((i) => i.cat === c.id).length;
          return `<div class="gx-tile" style="--g:url('/demo-menu/${c.img}.jpg') center / cover"${a('cat', c.id)}><span>${c.n}<small>${k} ${k < 5 ? 'позиции' : 'позиций'}</small></span></div>`; }).join('')}
          <div class="gx-tile" style="--g:url('/demo-menu/burger.jpg') center / cover"${a('push', 'all')}><span>Всё меню<small>${ITEMS.length} позиций</small></span></div></div><div style="height:96px"></div></div>
        ${toCheck()}</div>`;
    },
    items({ cat }) {
      const t = tables.get(curTable());
      const list = cat === 'all' ? ITEMS : ITEMS.filter((i) => i.cat === cat);
      return `<div class="gx-app">${status()}${menuTop()}
        <div class="gx-chips kd-catbar">${[...CATS.map((c) => [c.id, c.n]), ['all', 'Всё меню']].map(([id, nm]) =>
          `<span class="gx-chip${id === cat ? ' on' : ''}"${a('catSwap', id)}>${esc(nm)}</span>`).join('')}</div>
        <div class="kd-scroll" data-scroll style="top:134px"><div class="gx-tiles">${list.map((it) => {
          const q = t.items.get(it.id) || 0;
          return `<div class="gx-dish${q ? ' on' : ''}"${a('add', it.id)}><i style="background-image:url(/demo-menu/${it.img}.jpg)"></i><span class="gx-dish-q">${q || ''}</span>
            <b>${esc(it.n)}${it.w ? `<small>${esc(it.w)}</small>` : ''}</b><span class="gx-dish-p">${rub(it.p)}</span></div>`;
        }).join('')}</div><div style="height:96px"></div></div>
        ${toCheck()}</div>`;
    },
    split({ id, people = 2 }) {
      const t = tables.get(id);
      const total = totalOf(t);
      const each = Math.ceil(total / people);
      return `<div class="gx-app">${status()}${bar({ title: 'Разделить счёт' })}
        <div style="padding:10px 16px">
          <div class="gx-card" style="padding:16px;text-align:center"><div class="gx-mu gx-small">Счёт ${esc(t.n)}</div><b style="font-size:26px">${rub(total)}</b></div>
          <div style="display:flex;align-items:center;justify-content:space-between;margin:22px 4px">
            <span style="font-size:15px">Сколько человек платят</span>
            <span style="display:flex;align-items:center;gap:14px"><span class="kd-round"${a('people-', id)}>${ic('minus', 18)}</span><b style="font-size:22px;min-width:22px;text-align:center">${people}</b><span class="kd-round"${a('people+', id)}>${ic('plus', 18)}</span></span></div>
          <div class="gx-card">${Array.from({ length: people }, (_, i) => `<div class="gx-row"><div class="gx-row-t"><b>Гость ${i + 1}</b><span>${i === people - 1 && each * people !== total ? 'с учётом округления' : 'равная доля'}</span></div><span class="gx-price">${rub(i === people - 1 ? total - each * (people - 1) : each)}</span></div>`).join('')}</div>
          <p class="gx-mu" style="font-size:12.5px;margin:14px 2px">Касса посчитала доли. Каждый платит своим способом на экране «Оплата» — наличными, картой или по QR.</p>
        </div>
        <div class="gx-bottom">${btn('Принять оплату', 'pay', id)}</div></div>`;
    },
    pay({ id }) {
      const t = tables.get(id);
      const p = payState;
      const due = payDue(t);
      const way = (k, icn, l) => `<div class="gx-way${p.way === k ? ' on' : ''}"${a('payTo', k)}>${ic(icn, 21)}${l}</div>`;
      const sw = (label, key, sub = '') => `<div class="gx-sw-row${p[key] ? ' on' : ''}"${a('sw', key)}><span>${label}${sub ? `<br><small class="gx-mu">${sub}</small>` : ''}</span><span class="gx-sw"></span></div>`;
      const notes = [...new Set([Math.ceil(due / 100) * 100, Math.ceil(due / 500) * 500, Math.ceil(due / 1000) * 1000, 5000])].filter((v) => v > due).slice(0, 3);
      const given = Math.max(p.given, due);
      const how = [p.bonus ? `бонусами −${num(p.bonus)}` : '', p.tip ? `чаевые +${num(p.tip)}` : '', t.paidOnline ? `онлайн −${num(t.paidOnline)}` : ''].filter(Boolean).join(', ');
      return `<div class="gx-app">${status()}${bar({ title: 'Оплата' })}
        <div class="kd-scroll" data-scroll>
        <div class="gx-due"><span>${esc(t.n)}${how ? `, счёт ${rub(totalOf(t))}: ${how}` : ''}</span><b>${rub(due)}</b></div>
        <div style="padding:0 14px"><div class="gx-card gx-opts">
          <div class="gx-opt"${p.guest ? '' : a('findGuest', id)}><span class="gx-brass">${ic('wallet', 18)}</span>${p.guest ? `<span style="flex:1">Анна, ${p.guestBonus} бонусов<br><small class="gx-mu">+7 (900) 111-44-33</small></span>${btn(p.bonus ? 'Не списывать' : `Списать ${Math.min(p.guestBonus, Math.floor(totalOf(t) / 2))}`, 'bonus', id, { kind: 'ghost sm' })}`
            : `<span style="flex:1">Бонусы гостя</span>${btn('Найти', 'findGuest', id, { kind: 'ghost sm' })}`}</div>
          <div class="gx-opt"${a('tip', id)}><span class="gx-brass">${ic(p.tip ? 'check' : 'plus', 18)}</span><span style="flex:1">${p.tip ? `Чаевые ${rub(p.tip)}` : 'Добавить чаевые'}</span>${p.tip ? '<span class="gx-mu">убрать</span>' : ''}</div>
          ${sw('Распечатать чек', 'print')}${sw('Закрыть без оплаты', 'noPay', 'в отчёте — отдельной строкой')}</div></div><div style="height:250px"></div></div>
        <div class="gx-pay kd-pay">${due && !p.noPay ? `<div class="gx-ways">${way('cash', 'cash', 'Наличные')}${way('card', 'card', 'Картой')}${way('term', 'phone', 'Терминал')}</div>
          ${p.way === 'cash' ? `<div class="gx-card gx-give"><div><span>Гость даёт<b>${rub(given)}</b></span><span style="text-align:right">Сдача<b>${rub(given - due)}</b></span></div>
            <div class="gx-chips" style="padding:0;margin:10px 0 0"><span class="gx-chip${given === due ? ' on' : ''}"${a('given', 0)}>Без сдачи</span>${notes.map((v) => `<span class="gx-chip${given === v ? ' on' : ''}"${a('given', v)}>${num(v)}</span>`).join('')}</div></div>` : ''}` : ''}
          ${btn(p.noPay ? 'Закрыть без оплаты' : due ? `Оплатить ${rub(due)}` : 'Закрыть стол', 'doPay', id)}</div></div>`;
    },
    queue() {
      return `<div class="gx-app">${status()}${bar({ title: 'Очередь заказов', sub: 'из приложения гостей' })}
        <div class="kd-scroll" data-scroll style="top:86px;padding:0 14px">${queue.length ? queue.slice().reverse().map((q) => `<div class="gx-card" style="padding:12px 14px;margin-bottom:10px;${q.done ? 'opacity:.55' : ''}">
          <div style="display:flex;align-items:center;gap:8px"><span class="gx-brass">${ic(q.kind === 'call' ? 'bell' : 'tray', 18)}</span><b style="flex:1">${esc(q.table)} · ${q.kind === 'call' ? 'Позвать официанта' : 'Заказ'}</b><span class="gx-mu gx-small">${q.time}</span></div>
          ${q.kind === 'order' ? `<div class="gx-mu" style="font-size:13px;margin:6px 0 0">${q.items.map(([iid, n]) => `${esc(ITEM.get(iid).n)} × ${n}`).join(', ')}</div>` : ''}
          ${q.done ? `<div class="gx-mu" style="font-size:12px;margin-top:8px">${q.kind === 'call' ? 'Выполнено' : 'Принято в чек'}</div>`
            : `<div style="display:flex;gap:8px;margin-top:10px">${q.kind === 'order' ? btn('Принять в чек', 'accept', q.id, { kind: 'sm' }) : btn('Выполнено', 'done', q.id, { kind: 'sm' })}</div>`}</div>`).join('')
          : `<div style="text-align:center;padding:90px 20px" class="gx-mu">${ic('tray', 30)}<div style="margin-top:10px;font-size:14px">Пока пусто. Закажите или позовите официанта во вкладке «Приложение гостя».</div></div>`}</div></div>`;
    },
    kitchen() {
      const tickets = [...tables.values()].filter((t) => t.open && !t.ready && t.sent.size);
      return `<div class="gx-app">${status()}${bar({ title: 'Кухня и бар', sub: 'что готовить по столам' })}
        <div class="kd-scroll" data-scroll style="top:86px;padding:0 14px">${tickets.length ? tickets.map((t) => `<div class="gx-card" style="padding:12px 14px;margin-bottom:10px">
          <div style="display:flex;align-items:center;gap:8px;margin-bottom:6px"><b style="flex:1;font-size:15px">${esc(t.n)}</b><span class="gx-mu gx-small">${esc(t.who)}</span></div>
          ${[...t.sent.entries()].map(([iid, q]) => `<div style="display:flex;justify-content:space-between;font-size:13.5px;padding:3px 0"><span>${esc(ITEM.get(iid).n)}${t.notes.get(iid) ? ` <i class="gx-brass">· ${esc(t.notes.get(iid))}</i>` : ''}</span><b>× ${q}</b></div>`).join('')}
          <div style="margin-top:10px">${btn('Всё готово', 'ready', t.id, { kind: 'ok sm', icon: 'check', style: 'width:100%' })}</div></div>`).join('')
          : `<div style="text-align:center;padding:90px 20px" class="gx-mu">${ic('fork', 30)}<div style="margin-top:10px;font-size:14px">Всё приготовлено. Добавьте блюда в счёт стола и нажмите «На кухню» — заказ появится здесь.</div></div>`}</div></div>`;
    },
    bookings() {
      const list = [...tables.values()].filter((t) => t.booking);
      return `<div class="gx-app">${status()}${bar({ title: 'Брони', sub: 'сегодня' })}
        <div style="padding:0 14px">${list.length ? list.map((t) => `<div class="gx-card" style="padding:12px 14px;margin-bottom:10px">
          <div style="display:flex;align-items:center;gap:8px"><span style="color:var(--res)">${ic('cal', 18)}</span><b style="flex:1">${t.booking.time} · ${esc(t.n)}</b><span class="gx-mu gx-small">${t.booking.confirmed ? 'Подтверждена' : 'Новая'}</span></div>
          <div class="gx-mu" style="font-size:13px;margin:6px 0 10px">${esc(t.booking.name)} · ${t.booking.guests} гостя · из приложения</div>
          <div style="display:flex;gap:8px">${t.booking.confirmed ? '' : btn('Подтвердить', 'confirmBooking', t.id, { kind: 'ghost sm' })}${btn('Посадить', 'seat', t.id, { kind: 'sm' })}</div></div>`).join('')
          : `<div style="text-align:center;padding:90px 20px" class="gx-mu">${ic('cal', 30)}<div style="margin-top:10px;font-size:14px">Броней на сегодня больше нет.</div></div>`}</div></div>`;
    },
    xreport() {
      const avg = shift.checks ? shift.revenue / shift.checks : 0;
      const line = (l, v, strong) => `<div class="gx-row"><div class="gx-row-t"><b style="font-weight:${strong ? 600 : 400}">${l}</b></div><span class="gx-price">${v}</span></div>`;
      return `<div class="gx-app">${status()}${bar({ title: 'X-отчёт', sub: 'текущая смена · без закрытия' })}
        <div style="padding:0 14px"><div class="gx-card">${line('Выручка', rub(shift.revenue), true)}${line('Наличными', rub(shift.cash))}${line('Картой', rub(shift.card))}${line('Терминал и СБП', rub(shift.term))}${line('Чеков', num(shift.checks))}${line('Средний чек', rub(avg))}</div>
        <p class="gx-mu" style="font-size:12.5px;margin:14px 2px">Те же цифры — в кабинете владельца и в боте. Z-отчёт закрывает смену и на онлайн-кассе.</p></div></div>`;
    },
    history() {
      return `<div class="gx-app">${status()}${bar({ title: 'История чеков', sub: 'эта смена' })}
        <div class="kd-scroll" data-scroll style="top:86px;padding:0 14px"><div class="gx-card">${history.slice().reverse().map((h) => `<div class="gx-row"${a('receipt', h.no)}>
          <div class="gx-row-t"><b>Чек № ${h.no} · ${esc(h.table)}</b><span>${h.time} · ${esc(h.how)}</span></div><span class="gx-price">${rub(h.total)}</span></div>`).join('')}</div></div></div>`;
    },
  };

  // Стол, с которым сейчас работаем (меню и оплата открываются поверх его счёта).
  const curTable = () => { for (let i = stack.length - 1; i >= 0; i--) if (stack[i].id) return stack[i].id; return 't2'; };

  // ---- Оплата ----
  let payState = null;
  const payDue = (t) => Math.max(0, totalOf(t) - payState.bonus + payState.tip - t.paidOnline);
  const resetPay = () => { payState = { way: 'card', given: 0, bonus: 0, tip: 0, guest: false, guestBonus: 240, noPay: false, print: true }; };

  const receiptHtml = (h) => `<div class="gx-scrim"${a('closeOver')}></div><div class="gx-panel gx-sheet kd-receipt-wrap">
    <div class="kd-receipt"><div class="kd-r-c"><b>КАФЕ «ПЯТНИЦА»</b><br>Демо-заведение ZalPOS</div>
      <div class="kd-r-c">КАССОВЫЙ ЧЕК · ПРИХОД</div>
      <div class="kd-r-row"><span>Чек № ${h.no}</span><span>${h.time}</span></div><div class="kd-r-row"><span>${esc(h.table)}</span><span>Кассир: Анна</span></div>
      <div class="kd-r-hr"></div>
      ${h.lines.map(([n, q, p]) => `<div class="kd-r-item"><span>${esc(n)}</span><span>${q} × ${num(p)}</span><b>${num(q * p)}</b></div>`).join('')}
      ${h.discount ? `<div class="kd-r-row"><span>Скидка</span><b>−${num(h.discount)}</b></div>` : ''}
      ${h.bonus ? `<div class="kd-r-row"><span>Бонусами</span><b>−${num(h.bonus)}</b></div>` : ''}
      <div class="kd-r-hr"></div>
      <div class="kd-r-row big"><span>ИТОГ</span><b>${num(h.total)}</b></div>
      <div class="kd-r-row"><span>${esc(h.how)}</span><b>${num(h.total)}</b></div>
      ${h.tip ? `<div class="kd-r-row"><span>Чаевые (вне чека)</span><b>${num(h.tip)}</b></div>` : ''}
      <div class="kd-r-hr"></div>
      <div class="kd-r-c kd-r-small">Демо: чек не фискальный. В заведении его пробивает ваша онлайн-касса и отправляет в ОФД.</div></div>
    <div style="margin-top:12px">${btn('Готово', 'closeOver', '', { style: 'width:100%' })}</div></div>`;

  // ---- Действия ----
  const startSession = (id, who = '') => {
    const t = tables.get(id);
    t.open = true; t.since = now(); t.extra = 0; t.who = who; t.items = new Map(); t.sent = new Map(); t.notes = new Map();
    t.discount = 0; t.ready = true; t.served = false; t.toServe = false; t.paidOnline = 0; t.call = false; picked = '';
    ev(`${t.n}: новый сеанс${who ? ` · ${who}` : ''}`);
  };
  const closeTable = (t) => {
    t.open = false; t.items = new Map(); t.sent = new Map(); t.notes = new Map(); t.call = false; t.paidOnline = 0; t.discount = 0; t.who = ''; t.extra = 0; t.ready = true; t.toServe = false; picked = '';
    if (t.id === 't3') guestChanged();
  };
  const sendKitchen = (t) => {
    const n = unsent(t);
    if (!n) return;
    const k = [...t.items.entries()].filter(([iid, q]) => q > (t.sent.get(iid) || 0) && ITEM.get(iid).kitchen).length;
    t.sent = new Map(t.items); t.ready = false; t.served = false;
    toast('Бегунок ушёл на кухню и в бар');
    ev(`${t.n}: ${n} поз. → ${k ? 'кухня и бар' : 'бар'}`);
  };
  const doPay = (id) => {
    const t = tables.get(id);
    const p = payState;
    const total = totalOf(t);
    const due = payDue(t);
    const how = p.noPay ? 'Без оплаты' : t.paidOnline && !due ? 'Оплачено онлайн (СБП)' : { cash: 'Наличными', card: 'Картой', term: 'Терминал' }[p.way];
    const rec = { no: ++shift.no, table: t.n, time: timeNow(), total: Math.max(0, total - p.bonus), how, tip: p.tip, bonus: p.bonus,
      discount: sumOf(t) - total, lines: [...t.items.entries()].map(([iid, q]) => [ITEM.get(iid).n, q, ITEM.get(iid).p]) };
    if (!p.noPay) {
      shift.revenue += rec.total; shift.checks += 1;
      shift[p.way] += due; shift.term += t.paidOnline;
      hooks.onRevenue?.(shift.revenue, shift.checks);
      ev(`${t.n}: чек № ${rec.no} · ${rub(rec.total)} · ${how}`, 'ok');
      if (p.bonus) ev(`Списано ${num(p.bonus)} бонусов гостя`, 'ok');
    } else {
      ev(`${t.n}: закрыт без оплаты`, 'warn');
    }
    history.push(rec);
    closeTable(t);
    home();
    if (p.print && !p.noPay) setTimeout(() => openOver('sheet', () => receiptHtml(rec)), 420);
    else toast(`${t.n} свободен`);
  };

  const ACTIONS = {
    back, closeOver,
    drawer() {
      const q = pending();
      const item = (icon, t, s, act, arg = '', badge = '') => `<div class="gx-di"${a(act, arg)}>${ic(icon, 22)}<div class="gx-di-t"><b>${t}</b>${s ? `<span>${s}</span>` : ''}</div>${badge ? `<span class="gx-badge">${badge}</span>` : ''}</div>`;
      openOver('drawer', () => `<div class="gx-scrim"${a('closeOver')}></div><div class="gx-panel gx-drawer">
        <div class="gx-dr-head"><div class="gx-ava">А</div><div><b>Анна</b><span>Официант</span></div></div>
        <div style="padding-top:6px">${item('timer', 'Моя смена идёт', 'С 17:40, нажмите, уходя', 'toast', 'Смена отмечается временем сервера — так считается зарплата.')}</div>
        <div class="gx-di-h">Зал</div>
        ${item('table', 'Столы и счета', '', 'go', 'hall')}
        ${item('tray', 'Очередь заказов', 'Заказы и вызовы из приложения', 'go', 'queue', q ? String(q) : '')}
        ${item('fork', 'Кухня и бар', 'Что готовить по всем столам', 'go', 'kitchen')}
        ${item('cal', 'Брони', 'Подтверждение и посадка гостей', 'go', 'bookings')}
        <div class="gx-di-h">Касса</div>
        ${item('receipt', 'X-отчёт', 'Продажи без закрытия смены', 'go', 'xreport')}
        ${item('hist', 'История чеков', 'Закрытые чеки этой смены', 'go', 'history')}</div>`);
    },
    go(name) { over = null; stack.length = 1; if (name !== 'hall') stack.push({ name }); draw(name === 'hall' ? 'back' : 'push'); },
    push(name) { push(name === 'all' ? 'items' : name, name === 'all' ? { cat: 'all' } : {}); },
    toast(text) { toast(text); },
    view() { asList = !asList; picked = ''; refresh(); },
    unpick() { picked = ''; refresh(); },
    // Первое нажатие — карточка стола внизу, второе — весь счёт.
    table(id) {
      if (stack[stack.length - 1].name !== 'hall') { stack.length = 1; draw('back'); }
      asList = false;
      if (picked === id) { ACTIONS[tables.get(id).open ? 'check' : tables.get(id).booking ? 'seat' : 'startAsk'](id); return; }
      picked = id; refresh();
    },
    check(id) {
      if (!tables.get(id).open) { ACTIONS.table(id); return; }
      over = null; stack.length = 1; stack.push({ name: 'check', id }); draw('push');
    },
    menuOf(id) { over = null; stack.length = 1; stack.push({ name: 'check', id }, { name: 'cats' }); draw('push'); },
    payOf(id) { stack.length = 1; stack.push({ name: 'check', id }); ACTIONS.pay(id); },
    serve(id) { const t = tables.get(id); t.toServe = false; t.served = true; ev(`${t.n}: блюда поданы`, 'ok'); refresh(); toast('Блюда у гостей'); },
    startAsk(id) {
      openOver('dialog', () => dialog('Кто за столом?', `<label class="gx-f focus kd-input"><span class="gx-f-l">Имя гостя (необязательно)</span><input id="kd-who" maxlength="40" placeholder="Например, Константин"></label>`,
        `${btn('Отмена', 'closeOver', '', { kind: 'text' })}${btn('Открыть стол', 'start', id, { kind: 'sm' })}`));
    },
    start(id) {
      const who = (screen.querySelector('#kd-who')?.value || '').trim();
      startSession(id, who);
      over = null; stack.length = 1; stack.push({ name: 'check', id });
      draw('push');
    },
    seat(id) {
      const t = tables.get(id);
      const name = t.booking?.name || '';
      t.booking = null;
      startSession(id, name);
      over = null; stack.length = 1; stack.push({ name: 'check', id }); draw('push');
      toast('Гость посажен, чек открыт');
    },
    confirmBooking(id) { tables.get(id).booking.confirmed = true; ev(`Бронь ${tables.get(id).n} подтверждена`); refresh(); toast('Бронь подтверждена — гость увидит это в приложении'); },
    cat(id) { push('items', { cat: id }); },
    catSwap(id) {
      const top = stack[stack.length - 1];
      if (top.name !== 'items' || top.cat === id) return;
      top.cat = id; refresh();
      const c = root.querySelector('.kd-catbar .on'), line = c?.parentElement;
      if (line) line.scrollLeft = Math.max(0, c.offsetLeft - (line.clientWidth - c.offsetWidth) / 2);
    },
    add(itemId) {
      const t = tables.get(curTable());
      if (!t.open) startSession(t.id);
      t.items.set(itemId, (t.items.get(itemId) || 0) + 1);
      if (t.id === 't3') guestChanged();
      refresh();
    },
    tocheck() {
      const id = curTable();
      over = null; while (stack.length > 1 && stack[stack.length - 1].name !== 'check') stack.pop();
      if (stack[stack.length - 1].name !== 'check') stack.push({ name: 'check', id });
      draw('back');
    },
    'qty+'(iid) { const t = tables.get(curTable()); t.items.set(iid, (t.items.get(iid) || 0) + 1); if (t.id === 't3') guestChanged(); refresh(); },
    'qty-'(iid) {
      const t = tables.get(curTable());
      const q = (t.items.get(iid) || 0) - 1;
      if (q < (t.sent.get(iid) || 0)) { t.sent.set(iid, Math.max(0, q)); ev(`Отмена позиции: ${ITEM.get(iid).n} · ${t.n}`, 'warn'); }
      if (q > 0) t.items.set(iid, q); else { t.items.delete(iid); t.sent.delete(iid); t.notes.delete(iid); }
      if (t.id === 't3') guestChanged();
      refresh();
    },
    note(iid) {
      const t = tables.get(curTable());
      openOver('dialog', () => dialog(`Пожелание · ${esc(ITEM.get(iid).n)}`, `<label class="gx-f focus kd-input"><span class="gx-f-l">Для кухни</span><input id="kd-note" maxlength="60" value="${esc(t.notes.get(iid) || '')}" placeholder="Например, без лука"></label>
        <div class="kd-chips">${['без лука', 'острее', 'без льда', 'подать позже'].map((x) => `<span class="gx-chip"${a('noteChip', x)}>${x}</span>`).join('')}</div>`,
        `${btn('Отмена', 'closeOver', '', { kind: 'text' })}${btn('Сохранить', 'noteSave', iid, { kind: 'sm' })}`));
    },
    noteChip(x) { const i = screen.querySelector('#kd-note'); if (i) i.value = x; },
    noteSave(iid) {
      const t = tables.get(curTable());
      const v = (screen.querySelector('#kd-note')?.value || '').trim();
      if (v) t.notes.set(iid, v); else t.notes.delete(iid);
      over = null; refresh();
    },
    send(id) { sendKitchen(tables.get(id)); refresh(); },
    answer(id) { const t = tables.get(id); t.call = false; ev(`${t.n}: официант подошёл`); queue.filter((q) => q.kind === 'call' && q.tid === id).forEach((q) => { q.done = true; }); if (id === 't3') guestChanged(); refresh(); },
    act(arg) {
      const [k, id] = arg.split(':');
      const t = tables.get(id);
      if (k === 'split') push('split', { id, people: 2 });
      else if (k === 'timer') openOver('sheet', () => sheet(`<div class="gx-sheet-h"><b>Добавить время · ${esc(t.n)}</b></div><div class="kd-row3">${[5, 10, 30].map((m) => btn(`+ ${m} мин`, 'addTime', `${id}:${m}`, { kind: 'tonal' })).join('')}</div><p class="gx-mu" style="font-size:12.5px;margin:12px 2px 0">Сеанс продлится, таймер на схеме зала пересчитается.</p>`));
      else if (k === 'tag') openOver('dialog', () => dialog('Кто за столом?', `<label class="gx-f focus kd-input"><span class="gx-f-l">Подпись стола</span><input id="kd-who" maxlength="40" value="${esc(t.who)}" placeholder="Имя гостя или компания"></label>`,
        `${btn('Отмена', 'closeOver', '', { kind: 'text' })}${btn('Сохранить', 'tagSave', id, { kind: 'sm' })}`));
      else if (k === 'card') openOver('sheet', () => sheet(`<div class="gx-sheet-h"><b>Скидка по карте гостя</b></div><div class="kd-row3">${[0, 5, 10, 15].map((d) => btn(d ? `${d} %` : 'Без скидки', 'discount', `${id}:${d}`, { kind: t.discount === d ? '' : 'tonal' })).join('')}</div><p class="gx-mu" style="font-size:12.5px;margin:12px 2px 0">На позиции 18+ скидки не действуют — так требует закон, касса следит сама.</p>`));
      else if (k === 'swap') {
        const free = [...tables.values()].filter((x) => !x.open && !x.booking);
        openOver('sheet', () => sheet(`<div class="gx-sheet-h"><b>Пересадить · ${esc(t.n)}</b></div>${free.length ? `<div class="gx-card">${free.map((x) => `<div class="gx-row"${a('move', `${id}:${x.id}`)}><div class="gx-row-t"><b>${esc(x.n)}</b><span>${x.s} ${x.s < 5 ? 'места' : 'мест'} · свободен</span></div>${ic('swap', 18)}</div>`).join('')}</div>` : '<p class="gx-mu">Свободных столов нет.</p>'}`));
      } else if (k === 'receipt') {
        const lines = [...t.items.entries()].map(([iid, q]) => [ITEM.get(iid).n, q, ITEM.get(iid).p]);
        openOver('sheet', () => receiptHtml({ no: 'предчек', table: t.n, time: timeNow(), total: totalOf(t), how: 'К оплате', lines, discount: sumOf(t) - totalOf(t) }).replace('КАССОВЫЙ ЧЕК · ПРИХОД', 'ПРЕДВАРИТЕЛЬНЫЙ СЧЁТ').replace(/Демо: чек не фискальный[^<]*/, 'Предчек гостю: не фискальный документ, печатается на чековом принтере.'));
      }
    },
    addTime(arg) { const [id, m] = arg.split(':'); tables.get(id).extra += Number(m); closeOver(); refresh(); toast(`Добавили ${m} мин`); },
    tagSave(id) { tables.get(id).who = (screen.querySelector('#kd-who')?.value || '').trim(); over = null; refresh(); },
    discount(arg) { const [id, d] = arg.split(':'); tables.get(id).discount = Number(d); over = null; refresh(); if (id === 't3') guestChanged(); },
    move(arg) {
      const [from, to] = arg.split(':');
      const f = tables.get(from), t = tables.get(to);
      Object.assign(t, { open: true, who: f.who, since: f.since, extra: f.extra, items: f.items, sent: f.sent, notes: f.notes, discount: f.discount, ready: f.ready, served: f.served, toServe: f.toServe, call: false, paidOnline: f.paidOnline });
      ev(`Пересадка: ${f.n} → ${t.n}`);
      f.items = new Map(); f.sent = new Map(); f.notes = new Map();
      closeTable(f);
      over = null; stack.length = 1; stack.push({ name: 'check', id: to }); draw('push');
      toast(`Гости пересажены за ${t.n}`);
    },
    'people+'(id) { const top = stack[stack.length - 1]; top.people = Math.min(10, (top.people || 2) + 1); refresh(); },
    'people-'(id) { const top = stack[stack.length - 1]; top.people = Math.max(2, (top.people || 2) - 1); refresh(); },
    pay(id) {
      const t = tables.get(id);
      if (!t.items.size && !t.paidOnline) { toast('В счёте пусто — добавьте позиции'); return; }
      resetPay();
      push('pay', { id });
    },
    payTo(key) { payState.way = key; payState.given = 0; refresh(); },
    given(v) { payState.given = Number(v); refresh(); },
    findGuest() { payState.guest = true; refresh(); toast('Гость найден по номеру'); },
    bonus(id) { payState.bonus = payState.bonus ? 0 : Math.min(payState.guestBonus, Math.floor(totalOf(tables.get(id)) / 2)); payState.given = 0; refresh(); },
    tip(id) { payState.tip = payState.tip ? 0 : Math.round(totalOf(tables.get(id)) * 0.1 / 10) * 10; payState.given = 0; refresh(); },
    sw(key) { payState[key] = !payState[key]; refresh(); },
    doPay(id) { doPay(id); },
    accept(qid) {
      const q = queue.find((x) => x.id === Number(qid));
      if (!q || q.done) return;
      const t = tables.get(q.tid);
      if (!t.open) startSession(t.id, 'Гость из приложения');
      q.items.forEach(([iid, n]) => t.items.set(iid, (t.items.get(iid) || 0) + n));
      q.done = true;
      ev(`${t.n}: заказ из приложения принят в чек`);
      if (t.id === 't3') guestChanged();
      refresh();
      toast('Позиции в счёте стола — отправьте их на кухню');
    },
    done(qid) { const q = queue.find((x) => x.id === Number(qid)); if (q) { q.done = true; ACTIONS.answer(q.tid); } },
    ready(id) { const t = tables.get(id); t.ready = true; t.toServe = true; ev(`Кухня: ${t.n} — всё готово`, 'ok'); refresh(); toast(`Официант видит: ${t.n} готов`); },
    receipt(no) { const h = history.find((x) => String(x.no) === String(no)); if (h) openOver('sheet', () => receiptHtml(h)); },
  };

  const onClick = (e) => {
    const el = e.target.closest('[data-a]');
    if (!el || !screen.contains(el)) return;
    if (e.target.closest('input')) return;
    const fn = ACTIONS[el.dataset.a];
    if (!fn) return;
    el.classList.add('pressed');
    setTimeout(() => el.classList.remove('pressed'), 160);
    const r = el.getBoundingClientRect(), s = screen.getBoundingClientRect();
    const rip = document.createElement('div');
    rip.className = 'gx-ripple';
    rip.style.left = `${e.clientX ? e.clientX - s.left : r.left - s.left + r.width / 2}px`;
    rip.style.top = `${e.clientY ? e.clientY - s.top : r.top - s.top + r.height / 2}px`;
    screen.appendChild(rip);
    setTimeout(() => rip.remove(), 620);
    fn(el.dataset.arg);
  };
  screen.addEventListener('click', onClick);
  screen.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && e.target.tagName === 'INPUT') {
      const ok = screen.querySelector('.gx-layer.over .gx-acts .gx-b:last-child');
      ok?.click();
      return;
    }
    if ((e.key === 'Enter' || e.key === ' ') && e.target.matches?.('[data-a]')) { e.preventDefault(); e.target.click(); }
  });

  // Таймеры столов тикают каждую секунду, не перерисовывая экран.
  let lastState = '';
  const tick = setInterval(() => {
    if (!root.isConnected) { clearInterval(tick); ro?.disconnect(); return; }
    screen.querySelectorAll('[data-left]').forEach((el) => { const t = tables.get(el.dataset.left), l = t && leftMs(t); if (t) el.textContent = l < 0 ? 'Время вышло' : `Осталось ${hallTime(l)}`; });
    const st = [...tables.values()].map((t) => (t.open ? stOf(t) + mins(leftMs(t)) : stOf(t))).join();
    if (st !== lastState) { lastState = st; if (stack[stack.length - 1].name === 'hall' && !over) refresh(); }
    const s = screen.querySelector('.gx-status span'); if (s) s.textContent = timeNow();
  }, 1000);

  draw();

  // ---- Связь с телефоном гостя за столом 3 ----
  let qid = 0;
  const api = {
    guestState,
    onGuest(fn) { guestSubs.push(fn); fn(guestState()); },
    guestCall() {
      const t = t3();
      if (!t.open || t.call) return;
      t.call = true;
      queue.push({ id: ++qid, kind: 'call', tid: 't3', table: t.n, time: timeNow() });
      ev('Стол 3 зовёт официанта', 'call');
      guestChanged();
      if (!over && ['hall', 'queue'].includes(stack[stack.length - 1].name)) refresh();
      else if (stack[stack.length - 1].id === 't3') refresh();
      toast('Стол 3 зовёт официанта');
    },
    guestOrder(itemId, qty = 1) {
      const t = t3();
      const k = Math.max(1, Math.min(20, Math.floor(Number(qty) || 1)));
      if (!t.open || !ITEM.has(itemId)) return;
      const open = queue.find((q) => q.kind === 'order' && !q.done && q.tid === 't3');
      if (open) { const it = open.items.find(([i]) => i === itemId); if (it) it[1] += k; else open.items.push([itemId, k]); }
      else queue.push({ id: ++qid, kind: 'order', tid: 't3', table: t.n, time: timeNow(), items: [[itemId, k]] });
      ev(`Стол 3 дозаказал из приложения: ${ITEM.get(itemId).n}${k > 1 ? ` ×${k}` : ''}`);
      if (!over && ['hall', 'queue'].includes(stack[stack.length - 1].name)) refresh();
      toast('Новый заказ из приложения гостя');
    },
    guestPay() {
      const t = t3();
      if (!t.open) return 0;
      const due = Math.max(0, totalOf(t) - t.paidOnline);
      t.paidOnline += due;
      ev(`Стол 3 оплатил онлайн по СБП · ${rub(due)}`, 'ok');
      guestChanged();
      if (stack[stack.length - 1].id === 't3' || stack[stack.length - 1].name === 'hall') refresh();
      toast('Стол 3: оплачено онлайн — закройте стол');
      return due;
    },
    reseatGuest() {
      const def = TABLES.find((x) => x.id === 't3');
      const t = t3();
      if (t.open) return;
      t.open = true; t.since = now(); t.who = def.who; t.items = new Map(Object.entries(def.items)); t.sent = new Map(t.items);
      ev('За стол 3 сели гости с приложением');
      guestChanged();
      if (stack[stack.length - 1].name === 'hall' && !over) refresh();
    },
  };
  return api;
}
