// «Пятница, 21:00» на главной — живая касса официанта в телефоне.
// Экраны — те же, что в приложении кассы и в анимациях инструкции
// (guide-scenes.js, стили guide.css): зал схемой, счёт стола с таймером,
// «Добавить» → меню, «На кухню», «Закрыть стол» → «К оплате» → чек;
// меню ☰ — очередь заказов из приложения гостя, кухня и бар, брони,
// X-отчёт, история чеков. Здесь всё нажимается по-настоящему; данные —
// только в памяти страницы, на сервер ничего не уходит.
//
//   mountKassaDemo(элемент, { onEvent(text, kind), onRevenue(total, checks) })
//   → { guestCall(), guestOrder(itemId, qty), guestPay(), guestState(), onGuest(fn) }

const P = {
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

// Зал — расстановка как в анимациях инструкции (холст 336 × 340).
const TABLES = [
  { id: 'd8', n: 'Диван 8', s: 8, at: [16, 16, 198], min: 81, who: 'День рождения', items: { pasta: 2, burger: 2, caesar: 2, lemonade: 4, cake: 2 } },
  { id: 'bar', n: 'Бар', s: 6, at: [228, 16], min: 30, who: 'Кирилл', items: { latte: 2, cola: 1, sticks: 1 } },
  { id: 't1', n: 'Стол 1', s: 2, at: [16, 122], min: 64, who: 'Аня', items: { caesar: 1, pasta: 1, tea: 2 } },
  { id: 't2', n: 'Стол 2', s: 2, at: [122, 122] },
  { id: 't3', n: 'Стол 3', s: 4, at: [228, 122], min: 47, who: 'Гость из приложения', guest: true, items: { lemonade: 1, pasta: 1, cake: 1 } },
  { id: 't4', n: 'Стол 4', s: 4, at: [16, 228], min: 79, who: 'Максим', items: { burger: 2, fries: 2, cola: 2 } },
  { id: 't5', n: 'Стол 5', s: 4, at: [122, 228], booking: { time: '21:30', name: 'Анна', guests: 4 } },
  { id: 't6', n: 'Стол 6', s: 6, at: [228, 228] },
];
const SESSION_MIN = 90;

export function mountKassaDemo(root, hooks = {}) {
  const now = () => Date.now();
  const tables = new Map();
  for (const t of TABLES) {
    tables.set(t.id, {
      id: t.id, n: t.n, s: t.s, at: t.at, guest: !!t.guest,
      booking: t.booking ? { ...t.booking, confirmed: false } : null,
      open: !!t.items, who: t.who || '', since: now() - (t.min || 0) * 60000, extra: 0,
      items: new Map(Object.entries(t.items || {})), sent: new Map(Object.entries(t.items || {})), notes: new Map(),
      discount: 0, call: false, paidOnline: 0, ready: true,
    });
  }
  const shift = { revenue: 48320, checks: 37, cash: 12400, card: 31900, term: 4020, house: 0, no: 1057 };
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
  const clock = (ms) => {
    const neg = ms < 0; let s = Math.floor(Math.abs(ms) / 1000);
    const h = Math.floor(s / 3600); s -= h * 3600; const m = Math.floor(s / 60); s -= m * 60;
    return `${neg ? '−' : ''}${h ? `${String(h).padStart(2, '0')}:` : ''}${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
  };
  const stOf = (t) => {
    if (!t.open) return t.booking ? 'res' : 'free';
    if (t.call) return 'alert';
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
  const tile = (t) => {
    const st = stOf(t);
    const [x, y, w = 92] = t.at;
    const body = st === 'free' ? '<span class="gx-mt-st"><i></i>Свободен</span>'
      : st === 'res' ? `<span class="gx-mt-st res"><i></i>Бронь ${t.booking.time}</span>`
        : `<span class="gx-mt-time" data-left="${t.id}">${clock(leftMs(t))}</span><span class="gx-mt-sum">${rub(totalOf(t))}</span>`;
    return `<div class="gx-mt ${st}" style="left:${x}px;top:${y}px;width:${w}px"${a('table', t.id)}>
      ${t.call ? `<span class="gx-mt-bell">${ic('bell', 11, 2.4)}</span>` : ''}
      <b>${esc(t.n)}</b><span class="gx-mt-s">${t.s} ${t.s < 5 ? 'места' : 'мест'}</span>${body}</div>`;
  };
  const counts = () => {
    const all = [...tables.values()].map(stOf);
    return { all: all.length, free: all.filter((s) => s === 'free').length, busy: all.filter((s) => s === 'busy').length, soon: all.filter((s) => s === 'warn' || s === 'alert').length };
  };
  const SCREENS = {
    hall() {
      const c = counts();
      const calls = [...tables.values()].filter((t) => t.call);
      const q = pending();
      const banner = calls.length
        ? `<div class="gx-banner"${a('table', calls[0].id)}>${ic('bell', 17)}<span>Гости зовут: ${calls.map((t) => t.n).join(', ')}</span><span class="gx-mu">Открыть ›</span></div>`
        : q ? `<div class="gx-banner"${a('push', 'queue')}>${ic('tray', 17)}<span>Заказ из приложения: ${q}</span><span class="gx-mu">Показать ›</span></div>`
          : `<div class="gx-banner calm">${ic('check', 17)}<span>Вызовов нет · пятница, полная посадка</span></div>`;
      return `<div class="gx-app">${status()}
        ${bar({ title: 'Зал', sub: 'Анна · официант', left: 'menu', right: `<div class="gx-bar-btn" style="position:relative"${a('push', 'queue')} aria-label="Очередь заказов">${ic('tray', 22)}${q ? `<span class="gx-badge kd-badge">${q}</span>` : ''}</div>` })}
        ${banner}
        <div class="gx-chips"><span class="gx-chip on">Основной зал</span><span class="gx-chip"${a('toast', 'В демо один зал. В кассе залов сколько угодно: этаж, терраса, VIP.')}>Терраса</span></div>
        <div class="gx-chips"><span class="gx-chip on">Все ${c.all}</span><span class="gx-chip"><span class="dot" style="background:var(--ok)"></span>Свободны ${c.free}</span><span class="gx-chip"><span class="dot" style="background:var(--busy)"></span>Заняты ${c.busy}</span><span class="gx-chip"><span class="dot" style="background:var(--warn)"></span>Скоро освободятся ${c.soon}</span></div>
        <div class="gx-map"><div class="gx-map-in">
          <svg class="gx-walls" viewBox="0 0 336 340" fill="none"><path d="M6 6h236M276 6h54v328H6V6"/></svg>
          <span class="gx-map-lbl" style="left:244px;top:-1px">Вход</span><span class="gx-map-lbl" style="left:132px;top:318px">Кухня</span>
          ${[...tables.values()].map(tile).join('')}
        </div><div class="gx-map-pill"${a('list')}>${ic('checks', 17, 2)}Показать список · ${c.all}</div></div>
      </div>`;
    },
    free({ id }) {
      const t = tables.get(id);
      const b = t.booking;
      return `<div class="gx-app">${status()}${bar({ title: t.n })}<div class="gx-sep"></div>
        <div style="display:flex;flex-direction:column;align-items:center;padding:${b ? 110 : 150}px 18px 0">
          <div style="width:64px;height:64px;border-radius:50%;background:var(--el);display:flex;align-items:center;justify-content:center;color:${b ? 'var(--res)' : 'var(--ok)'}">${ic(b ? 'cal' : 'table', 30)}</div>
          <div style="font-size:21px;font-weight:600;margin-top:18px">${b ? `Бронь на ${b.time}` : 'Стол свободен'}</div>
          <div class="gx-mu" style="font-size:13px;margin:6px 0 22px;text-align:center">${b ? `${esc(b.name)} · ${b.guests} гостя${b.confirmed ? ' · подтверждена' : ''}` : `${t.s} ${t.s < 5 ? 'места' : 'мест'} · сеанс 1,5 часа`}</div>
          ${b ? btn('Гости пришли — посадить', 'seat', id, { icon: 'seat', style: 'width:100%' }) : btn('Начать сеанс', 'startAsk', id, { icon: 'play', style: 'width:100%' })}
          ${b && !b.confirmed ? `<div style="height:10px"></div>${btn('Подтвердить бронь', 'confirmBooking', id, { kind: 'ghost', style: 'width:100%' })}` : ''}
        </div></div>`;
    },
    check({ id }) {
      const t = tables.get(id);
      const l = leftMs(t);
      const items = [...t.items.entries()];
      const n = unsent(t);
      const ACT = [['split', 'Разделить', 'счёт на части'], ['timer', 'Время', '+ 5 · 10 · 30 мин'], ['tag', 'Подписать', 'кто за столом'],
        ['card', 'Скидка', t.discount ? `${t.discount} % на счёт` : 'по карте'], ['swap', 'Пересадить', 'за другой стол'], ['receipt', 'Предчек', 'счёт гостю']];
      const list = items.length ? `<div class="gx-card" style="margin:0 14px">${items.map(([iid, q]) => {
        const m = ITEM.get(iid), fresh = q > (t.sent.get(iid) || 0), note = t.notes.get(iid);
        return `<div class="gx-row${fresh ? ' kd-fresh' : ''}">
          <div class="gx-row-t"><b>${esc(m.n)}</b><span>${rub(m.p)} × ${q}</span>
            <span class="kd-note${note ? ' on' : ''}"${a('note', iid)}>${ic(note ? 'pen' : 'plus', 12)}${esc(note || 'пожелание')}</span></div>
          <span class="gx-mu" style="display:flex;align-items:center;gap:4px"><span class="kd-q"${a('qty-', iid)} aria-label="Меньше">${ic('minus', 16)}</span><b style="color:var(--tx);min-width:14px;text-align:center">${q}</b><span class="kd-q"${a('qty+', iid)} aria-label="Больше">${ic('plus', 16)}</span></span>
          <span class="gx-price" style="min-width:62px;text-align:right">${rub(m.p * q)}</span></div>`;
      }).join('')}${t.discount ? `<div class="gx-row"><div class="gx-row-t"><b>Скидка ${t.discount} %</b><span>по карте гостя</span></div><span class="gx-price">−${rub(sumOf(t) - totalOf(t))}</span></div>` : ''}</div>`
        : `<div class="gx-card" style="margin:0 14px;height:112px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:4px"${a('push', 'cats')}>
            <span class="gx-mu">${ic('fork', 26)}</span><b style="font-size:14.5px">Заказ пока пуст</b><span class="gx-mu gx-small">Нажмите, чтобы открыть меню</span></div>`;
      return `<div class="gx-app">${status()}${bar({ title: t.n })}
        <div class="kd-scroll" data-scroll>
        ${t.call ? `<div class="gx-strip kd-call">${ic('bell', 19)}<div style="flex:1;min-width:0"><b style="display:block;font-size:13.5px">Гость зовёт официанта</b><span class="gx-mu" style="font-size:11.5px">из приложения за столом</span></div>${btn('Подошёл', 'answer', id, { kind: 'sm' })}</div>` : ''}
        ${t.paidOnline ? `<div class="gx-strip kd-paid">${ic('check', 19)}<div style="flex:1;min-width:0"><b style="display:block;font-size:13.5px">Оплачено онлайн: ${rub(t.paidOnline)}</b><span class="gx-mu" style="font-size:11.5px">гость заплатил по СБП — закройте стол</span></div></div>` : ''}
        <div class="gx-timer"><small>${l < 0 ? 'Время вышло' : 'Осталось'}</small><strong style="color:${l < 0 ? 'var(--bad)' : l < 15 * 60000 ? 'var(--warn)' : 'var(--ok)'}" data-left="${id}">${clock(l)}</strong>
          <span class="gx-mu gx-small">за столом ${Math.floor((now() - t.since) / 60000)} мин</span>
          <div style="margin-top:9px;display:inline-flex;align-items:center;gap:6px;padding:4px 10px;border-radius:14px;background:var(--el);font-size:12px">${ic('user', 13)} ${esc(t.who || 'Без имени')}</div></div>
        <div class="gx-acts-grid">${ACT.map(([icn, ti, s]) => `<div class="gx-act"${a('act', `${icn}:${id}`)}>
          <span style="display:flex;align-items:center;gap:6px">${ic(icn, 15)}<b>${ti}</b></span><span>${s}</span></div>`).join('')}</div>
        <div style="display:flex;align-items:center;justify-content:space-between;padding:4px 14px 10px">
          <b style="font-size:17px">Заказ${items.length ? `<span class="gx-mu" style="font-weight:400;font-size:13px"> · ${items.length} поз.</span>` : ''}</b>
          ${btn('Добавить', 'push', 'cats', { kind: 'sm', icon: 'plus' })}</div>
        ${n ? `<div class="gx-strip">${ic('receipt', 19)}<div style="flex:1;min-width:0"><b style="display:block;font-size:13.5px">Новое в заказе: ${n} шт.</b><span class="gx-mu" style="font-size:11.5px">бегунок ещё не печатали</span></div>${btn('На кухню', 'send', id, { kind: 'sm', icon: 'printer' })}</div>` : ''}
        ${list}<div style="height:110px"></div></div>
        <div class="kd-foot"><div><div class="gx-mu gx-small">Итого</div><b style="font-size:22px">${rub(totalOf(t))}</b></div>
          ${btn('Закрыть стол', 'pay', id, { kind: 'ok', icon: 'cash', style: 'padding:0 18px' })}</div>
      </div>`;
    },
    cats() {
      const t = tables.get(curTable());
      const n = unsent(t);
      return `<div class="gx-app">${status()}${bar({ title: 'Меню' })}
        <div class="gx-search"${a('push', 'all')}>${ic('search', 18)}Поиск по меню…</div>
        <div class="gx-tiles" style="grid-template-columns:repeat(2,1fr)">${CATS.map((c) =>
          `<div class="gx-tile kd-cat" style="height:100px;--g:url('/demo-menu/${c.img}.jpg') center / cover"${a('cat', c.id)}><span style="font-size:14px">${c.n}</span><em>${ITEMS.filter((i) => i.cat === c.id).length}</em></div>`).join('')}
          <div class="gx-tile kd-cat" style="height:100px;--g:url('/demo-menu/burger.jpg') center / cover"${a('push', 'all')}><span style="font-size:14px">Всё меню</span><em>${ITEMS.length}</em></div></div>
        <div class="gx-bottom">${btn(`Перейти к чеку${n ? ` (${n})` : ''}`, 'tocheck')}</div></div>`;
    },
    items({ cat }) {
      const t = tables.get(curTable());
      const list = cat === 'all' ? ITEMS : ITEMS.filter((i) => i.cat === cat);
      const title = cat === 'all' ? 'Всё меню' : CATS.find((c) => c.id === cat).n;
      const n = unsent(t);
      return `<div class="gx-app">${status()}${bar({ title })}
        <div class="kd-catbar">${[['all', 'Всё меню'], ...CATS.map((c) => [c.id, c.n])].map(([id, nm]) =>
          `<span class="kd-catchip${id === cat ? ' on' : ''}"${a('catSwap', id)}>${esc(nm)}</span>`).join('')}</div>
        <div class="kd-scroll" data-scroll style="top:134px"><div class="gx-tiles" style="gap:10px">${list.map((it) => {
          const q = (t.items.get(it.id) || 0);
          return `<div class="gx-card kd-item"${a('add', it.id)}>
            <img src="/demo-menu/${it.img}.jpg" alt="" loading="lazy">
            <div class="kd-item-body"><b>${esc(it.n)}</b>${it.w ? `<span class="kd-item-w">${esc(it.w)}</span>` : ''}
            <div class="kd-item-row"><span class="gx-brass" style="font-size:12.5px;font-weight:600">${rub(it.p)}</span>
            <span style="display:flex;align-items:center;gap:6px">${q ? `<span class="gx-qty on">${q}</span>` : ''}<span class="kd-plus">${ic('plus', 15, 2.4)}</span></span></div></div></div>`;
        }).join('')}</div><div style="height:96px"></div></div>
        <div class="gx-bottom">${btn(`Перейти к чеку${n ? ` (${n})` : ''}`, 'tocheck')}</div></div>`;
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
          <p class="gx-mu" style="font-size:12.5px;margin:14px 2px">Касса посчитала доли. Каждый платит своим способом на экране «Закрыть стол» — наличными, картой или по QR.</p>
        </div>
        <div class="gx-bottom">${btn('Принять оплату', 'pay', id)}</div></div>`;
    },
    pay({ id }) {
      const t = tables.get(id);
      const p = payState;
      const due = payDue(t);
      const row = (label, key) => `<div style="display:flex;align-items:center;gap:10px;margin-bottom:10px">
        <span style="flex:1;font-size:14px">${label}</span><div class="gx-f kd-pf${p.rows[key] ? ' on' : ''}" style="width:132px;height:42px;justify-content:flex-end;color:var(--tx)"${a('payTo', key)}>${num(p.rows[key])}</div></div>`;
      const sw = (label, key, sub = '') => `<div class="${p[key] ? 'on' : ''}" style="display:flex;align-items:center;justify-content:space-between;padding:9px 0"${a('sw', key)}>
        <span style="font-size:14px">${label}${sub ? `<br><span class="gx-mu" style="font-size:11.5px">${sub}</span>` : ''}</span><span class="gx-sw"></span></div>`;
      return `<div class="gx-app">${status()}${bar({ title: 'Назад' })}
        <div class="kd-scroll" data-scroll><div style="padding:0 16px">
        <div style="font-size:24px;font-weight:600;margin:2px 0 4px">К оплате: ${num(due)} ₽</div>
        <div class="gx-mu" style="font-size:12.5px;margin-bottom:12px">${esc(t.n)} · счёт ${rub(totalOf(t))}${p.bonus ? ` · бонусами −${num(p.bonus)}` : ''}${p.tip ? ` · чаевые +${num(p.tip)}` : ''}${t.paidOnline ? ` · онлайн −${num(t.paidOnline)}` : ''}</div>
        <div class="gx-card" style="padding:12px 14px;margin-bottom:12px"><b style="display:flex;align-items:center;gap:8px;font-size:14px;margin-bottom:10px"><span class="gx-brass">${ic('wallet', 18)}</span>Бонусы гостя</b>
          ${p.guest ? `<div style="display:flex;align-items:center;gap:10px"><div style="flex:1"><b>Анна · +7 (900) 111-44-33</b><div class="gx-mu" style="font-size:12px">Серебро · ${p.guestBonus} бонусов</div></div>
            ${btn(p.bonus ? 'Не списывать' : `Списать ${Math.min(p.guestBonus, Math.floor(totalOf(t) / 2))}`, 'bonus', id, { kind: 'ghost sm' })}</div>`
            : `<div style="display:flex;gap:8px"><div class="gx-f" style="flex:1;height:42px"${a('findGuest', id)}><span class="gx-ph" style="display:inline">Телефон гостя</span></div>${btn('Найти', 'findGuest', id, { kind: 'ghost sm' })}</div>`}</div>
        <div style="display:flex;align-items:center;gap:6px;color:${p.tip ? 'var(--br)' : 'var(--mu)'};font-size:13px;margin:0 0 14px"${a('tip', id)}>${ic(p.tip ? 'check' : 'plus', 15)} ${p.tip ? `Чаевые ${num(p.tip)} ₽ — убрать` : 'Добавить чаевые'}</div>
        ${row('Наличными:', 'cash')}${row('Банковской картой:', 'card')}${row('Оплата с терминала:', 'term')}${row('За счёт заведения:', 'house')}
        <div class="gx-mu" style="font-size:11.5px;margin:-2px 0 6px">Нажмите на поле — вся сумма перейдёт в этот способ.</div>
        <div class="gx-sep" style="margin:6px 0 4px"></div>
        ${sw('Закрыть без оплаты', 'noPay', 'чек не пробивается, в отчёте — отдельной строкой')}${sw('Распечатать чек', 'print', 'фискальный чек через вашу онлайн-кассу')}
        <div style="height:100px"></div></div></div>
        <div class="gx-bottom">${btn(p.noPay ? 'Закрыть без оплаты' : 'Оплатить', 'doPay', id)}</div></div>`;
    },
    queue() {
      return `<div class="gx-app">${status()}${bar({ title: 'Очередь заказов', sub: 'из приложения гостей' })}
        <div class="kd-scroll" data-scroll style="top:86px;padding:0 14px">${queue.length ? queue.slice().reverse().map((q) => `<div class="gx-card" style="padding:12px 14px;margin-bottom:10px;${q.done ? 'opacity:.55' : ''}">
          <div style="display:flex;align-items:center;gap:8px"><span class="gx-brass">${ic(q.kind === 'call' ? 'bell' : 'tray', 18)}</span><b style="flex:1">${esc(q.table)} · ${q.kind === 'call' ? 'Позвать официанта' : 'Заказ'}</b><span class="gx-mu gx-small">${q.time}</span></div>
          ${q.kind === 'order' ? `<div class="gx-mu" style="font-size:13px;margin:6px 0 0">${q.items.map(([iid, n]) => `${esc(ITEM.get(iid).n)} × ${n}`).join(', ')}</div>` : ''}
          ${q.done ? `<div class="gx-mu" style="font-size:12px;margin-top:8px">${q.kind === 'call' ? 'Выполнено' : 'Принято в чек'}</div>`
            : `<div style="display:flex;gap:8px;margin-top:10px">${q.kind === 'order' ? btn('Принять в чек', 'accept', q.id, { kind: 'sm' }) : btn('Выполнено', 'done', q.id, { kind: 'sm' })}</div>`}</div>`).join('')
          : `<div style="text-align:center;padding:90px 20px" class="gx-mu">${ic('tray', 30)}<div style="margin-top:10px;font-size:14px">Пока пусто. Нажмите «Дозаказать» или «Позвать официанта» в телефоне гостя справа.</div></div>`}</div></div>`;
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
        <div style="padding:0 14px"><div class="gx-card">${line('Выручка', rub(shift.revenue), true)}${line('Наличными', rub(shift.cash))}${line('Картой', rub(shift.card))}${line('Терминал и СБП', rub(shift.term))}${line('За счёт заведения', rub(shift.house))}${line('Чеков', num(shift.checks))}${line('Средний чек', rub(avg))}</div>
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
  const resetPay = (t) => {
    payState = { rows: { cash: 0, card: 0, term: 0, house: 0 }, bonus: 0, tip: 0, guest: false, guestBonus: 240, noPay: false, print: true };
    payState.rows.cash = payDue(t);
  };
  const putAll = (t, key) => { const due = payDue(t); payState.rows = { cash: 0, card: 0, term: 0, house: 0 }; payState.rows[key] = due; };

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
    t.discount = 0; t.ready = true; t.paidOnline = 0; t.call = false;
    ev(`${t.n}: новый сеанс${who ? ` · ${who}` : ''}`);
  };
  const closeTable = (t) => {
    t.open = false; t.items = new Map(); t.sent = new Map(); t.notes = new Map(); t.call = false; t.paidOnline = 0; t.discount = 0; t.who = ''; t.extra = 0; t.ready = true;
    if (t.id === 't3') guestChanged();
  };
  const sendKitchen = (t) => {
    const n = unsent(t);
    if (!n) return;
    const k = [...t.items.entries()].filter(([iid, q]) => q > (t.sent.get(iid) || 0) && ITEM.get(iid).kitchen).length;
    t.sent = new Map(t.items); t.ready = false;
    toast('Бегунок ушёл на кухню и в бар');
    ev(`${t.n}: ${n} поз. → ${k ? 'кухня и бар' : 'бар'}`);
  };
  const doPay = (id) => {
    const t = tables.get(id);
    const p = payState;
    const total = totalOf(t);
    const paidHere = Object.values(p.rows).reduce((s, v) => s + v, 0);
    const how = p.noPay ? 'Без оплаты' : t.paidOnline && !paidHere ? 'Оплачено онлайн (СБП)'
      : Object.entries(p.rows).filter(([, v]) => v > 0).map(([k]) => ({ cash: 'Наличными', card: 'Картой', term: 'Терминал', house: 'За счёт заведения' })[k]).join(' + ') || 'Наличными';
    const rec = { no: ++shift.no, table: t.n, time: timeNow(), total: Math.max(0, total - p.bonus), how, tip: p.tip, bonus: p.bonus,
      discount: sumOf(t) - total, lines: [...t.items.entries()].map(([iid, q]) => [ITEM.get(iid).n, q, ITEM.get(iid).p]) };
    if (!p.noPay) {
      shift.revenue += rec.total; shift.checks += 1;
      shift.cash += p.rows.cash; shift.card += p.rows.card; shift.term += p.rows.term + t.paidOnline; shift.house += p.rows.house;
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
        <div class="gx-dr-head"><div class="gx-ava">А</div><div><b>Анна</b><span>ОФИЦИАНТ</span></div></div>
        <div style="padding-top:6px">${item('timer', 'Моя смена идёт', 'С 17:40 · нажмите, когда уходите', 'toast', 'Смена отмечается временем сервера — так считается зарплата.')}</div>
        <div class="gx-di-sep"></div>
        ${item('table', 'Зал', '', 'go', 'hall')}
        ${item('tray', 'Очередь заказов', 'Заказы и вызовы из приложения', 'go', 'queue', q ? String(q) : '')}
        ${item('fork', 'Кухня и бар', 'Что готовить по всем столам', 'go', 'kitchen')}
        ${item('cal', 'Брони', 'Подтверждение и посадка гостей', 'go', 'bookings')}
        <div class="gx-di-sep"></div>
        ${item('receipt', 'X-отчёт (текущая смена)', 'Продажи и оплаты без закрытия', 'go', 'xreport')}
        ${item('hist', 'История чеков', 'Закрытые чеки этой смены', 'go', 'history')}</div>`);
    },
    go(name) { over = null; stack.length = 1; if (name !== 'hall') stack.push({ name }); draw(name === 'hall' ? 'back' : 'push'); },
    push(name) { push(name === 'all' ? 'items' : name, name === 'all' ? { cat: 'all' } : {}); },
    toast(text) { toast(text); },
    list() {
      openOver('sheet', () => sheet(`<div class="gx-sheet-h"><b>Столы · ${tables.size}</b><span${a('closeOver')}>${ic('close', 20)}</span></div>
        <div class="gx-tables kd-tables">${[...tables.values()].map((t) => {
          const st = stOf(t);
          const cls = { res: 'res', alert: 'alert', warn: 'warn', busy: 'busy', free: 'free' }[st];
          return `<div class="gx-t ${cls}"${a('table', t.id)}><div class="gx-t-top"><span class="dot"></span>${esc(t.n)}${t.call ? `<span style="margin-left:auto;color:var(--bad)">${ic('bell', 18)}</span>` : ''}</div>
            <div class="gx-t-mid"><span style="display:flex;align-items:center;gap:5px">${ic('seat', 16)} ${t.s}</span>${t.open ? `<b>${rub(totalOf(t))}</b>` : ''}</div>
            <div class="gx-t-low">${st === 'free' ? '<span>Свободен</span>' : st === 'res' ? `<span>Бронь ${t.booking.time}</span>` : `<span>${esc(t.who)}</span><span data-left="${t.id}">${clock(leftMs(t))}</span>`}</div></div>`;
        }).join('')}</div>`));
    },
    table(id) {
      over = null;
      const t = tables.get(id);
      stack.length = 1;
      stack.push(t.open ? { name: 'check', id } : { name: 'free', id });
      draw('push');
    },
    startAsk(id) {
      openOver('dialog', () => dialog('Кто за столом?', `<label class="gx-f focus kd-input"><span class="gx-f-l">Имя гостя (необязательно)</span><input id="kd-who" maxlength="40" placeholder="Например, Константин"></label>`,
        `${btn('Отмена', 'closeOver', '', { kind: 'text' })}${btn('Начать сеанс', 'start', id, { kind: 'sm' })}`));
    },
    start(id) {
      const who = (screen.querySelector('#kd-who')?.value || '').trim();
      startSession(id, who);
      over = null;
      stack[stack.length - 1] = { name: 'check', id };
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
      const c = root.querySelector('.kd-catchip.on'), row = c?.parentElement;
      if (row) row.scrollLeft = Math.max(0, c.offsetLeft - (row.clientWidth - c.offsetWidth) / 2);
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
      Object.assign(t, { open: true, who: f.who, since: f.since, extra: f.extra, items: f.items, sent: f.sent, notes: f.notes, discount: f.discount, ready: f.ready, call: false, paidOnline: f.paidOnline });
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
      resetPay(t);
      push('pay', { id });
    },
    payTo(key) { putAll(tables.get(curTable()), key); refresh(); },
    findGuest() { payState.guest = true; refresh(); toast('Гость найден по номеру'); },
    bonus(id) {
      const t = tables.get(id);
      payState.bonus = payState.bonus ? 0 : Math.min(payState.guestBonus, Math.floor(totalOf(t) / 2));
      putAll(t, Object.entries(payState.rows).find(([, v]) => v > 0)?.[0] || 'cash');
      refresh();
    },
    tip(id) {
      const t = tables.get(id);
      payState.tip = payState.tip ? 0 : Math.round(totalOf(t) * 0.1 / 10) * 10;
      putAll(t, Object.entries(payState.rows).find(([, v]) => v > 0)?.[0] || 'card');
      refresh();
    },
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
    ready(id) { const t = tables.get(id); t.ready = true; ev(`Кухня: ${t.n} — всё готово`, 'ok'); refresh(); toast(`Официант видит: ${t.n} готов`); },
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
    screen.querySelectorAll('[data-left]').forEach((el) => { const t = tables.get(el.dataset.left); if (t) el.textContent = clock(leftMs(t)); });
    const st = [...tables.values()].map(stOf).join();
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
