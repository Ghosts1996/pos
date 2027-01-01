/**
 * Кабинет · «Склад» → «ЕГАИС»: остатки склада и торгового зала,
 * справки А и Б, сверка со складом кассы — на экране и в Excel. Запрашивает
 * остатки касса через УТМ заведения (`tenants/{t}/egaisStock`), здесь только
 * показ. Сверка — те же правила, что в кассе (EgaisMatch в egais_stock.dart):
 * правите одно — правьте другое. Тест — saas/test/egais-stock.test.mjs,
 * в браузере — saas-gateway/e2e-export-cabinet.js.
 */
import { exportFileName, stampOf } from './export-core.js';

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const text = (v) => String(v ?? '').trim();
const round = (v) => Math.round(num(v) * 1000) / 1000;
const fmt = (v) => String(round(v)).replace('.', ',');
const byName = (a, b) => a.name.localeCompare(b.name, 'ru', { numeric: true });
const TABS = [['wh', 'Склад'], ['shop', 'Торговый зал'], ['match', 'Сверка с кассой']];
const EG_PAGE = 20;

const keyOf = (c) => { const s = text(c); return /^\d{8,14}$/.test(s) ? s.padStart(14, '0') : s; };
const codesOf = (i) => [text(i.gtin) ? keyOf(i.gtin) : '', ...(Array.isArray(i.codes) ? i.codes : [])].filter((c) => typeof c === 'string' && c);

function rowOf(r) {
  const p = (r && r.product) || {};
  const maker = p.producer || {};
  return {
    name: text(p.fullName) || text(p.shortName) || 'Без названия', code: text(p.alcCode), capacity: text(p.capacity), abv: text(p.alcVolume), kind: text(p.productVCode),
    maker: text(maker.ShortName) || text(maker.FullName), packed: text(p.unitType) ? text(p.unitType).toLowerCase() === 'packed' : !!text(p.capacity),
    qty: num(r && r.qty), f1: text(r && r.f1), f2: text(r && r.f2),
  };
}

/** Сколько бутылок (у разливного — литров) на складе кассы; null — не посчитать. */
function inKassa(i, r) {
  const q = num(i.quantity);
  const liters = i.unit === 'l' ? q : i.unit === 'ml' ? q / 1000 : null;
  if (!r.packed) return liters;
  if (!['l', 'ml', 'g', 'kg'].includes(i.unit)) return q;
  const cap = num(r.capacity.replace(',', '.'));
  return liters === null || cap <= 0 ? null : liters / cap;
}

// Сначала то, чего на складе кассы нет, потом расхождения — порядок как в кассе.
const RANK = { none: 0, less: 1, more: 1, unknown: 1, same: 2 };

function matchOf(wh, shop, stock) {
  const byCode = new Map();
  for (const i of stock || []) for (const c of codesOf(i)) if (i.active !== false || !byCode.has(c)) byCode.set(c, i);
  const groups = new Map();
  for (const [list, side] of [[wh, 'wh'], [shop, 'shop']]) {
    for (const r of list) {
      const g = groups.get(r.code) || { ...r, wh: 0, shop: 0 };
      g[side] += r.qty * (g.packed ? 1 : 10); // разливное в ЕГАИС — в декалитрах
      groups.set(r.code, g);
    }
  }
  return [...groups.values()].map((g) => {
    const item = byCode.get(keyOf(g.code));
    const kassa = item ? inKassa(item, g) : null;
    const egais = round(g.wh + g.shop);
    // Начатая бутылка в ЕГАИС уже списана, а в кассе ещё не допита.
    const state = !item ? 'none' : kassa === null ? 'unknown' : Math.abs(kassa - egais) < 1 ? 'same' : kassa < egais ? 'less' : 'more';
    return { ...g, wh: round(g.wh), shop: round(g.shop), egais, item: item ? text(item.name) : '', kassa: kassa === null ? null : round(kassa), state };
  }).sort((a, b) => RANK[a.state] - RANK[b.state] || byName(a, b));
}

/** Серия и номер марки — как markTitle в кассе (egais_bottles.dart). */
export function markTitle(raw) {
  const m = text(raw);
  if (m.length === 150 && /^\d{14}/.test(m)) return `Серия ${m.slice(3, 6)}, № ${m.slice(6, 14)}`;
  return m.length <= 16 ? m : `${m.slice(0, 8)}…${m.slice(-6)}`;
}

/** Где бутылка сейчас — как placeOf в кассе. */
export function placeOf(b, acts = {}) {
  const day = (v) => { const ms = num(v && v.toMillis ? v.toMillis() : v); return ms ? ` ${stampOf(new Date(ms)).slice(0, 5)}` : ''; };
  if (b.rejected) return { text: `списание не прошло: ${text(b.rejected)}`, order: 0, bad: true };
  if (b.status === 'writtenOff') return { text: `${b.writeOffType ? 'списана' : 'вскрыта'}${day(b.writtenOffAt)}${b.proved === true ? '' : ', ждём ответ ЕГАИС'}`, order: 3 };
  const act = acts[b.regId] || {};
  if (act.kind === 'rejected') return { text: 'от накладной отказались', order: 4 };
  return b.inShop === true || act.shopAt ? { text: 'в торговом зале', order: 1 } : { text: 'на складе', order: 2 };
}

/** Бутылки egaisBottles → строки: марка, где она, какой партии. */
export function marksOf(bottles, acts = {}) {
  return (bottles || []).filter((b) => text(b.amc)).map((b) => ({
    mark: text(b.amc), title: markTitle(b.amc), name: text(b.name), code: text(b.alcCode), f2: text(b.f2RegId), waybill: text(b.waybillNo), place: placeOf(b, acts),
  })).sort((a, b) => byName(a, b) || a.place.order - b.place.order || a.title.localeCompare(b.title));
}

/** Документы egaisStock → то, что видит человек. null — остатки ни разу не пришли. */
export function egaisView(docs, stock = []) {
  const by = new Map((docs || []).map((d) => [d.id, d]));
  const rows = (k) => {
    const out = [];
    for (let i = 0; i < Math.min(Math.max(num((by.get(k) || {}).parts), 1), 20); i++) out.push(...(((by.get(i ? `${k}_${i}` : k) || {}).rows) || []).map(rowOf));
    return out.sort(byName);
  };
  const at = (k) => num((by.get(k) || {}).at);
  if (!at('wh') && !at('shop')) return null;
  const wh = rows('wh');
  const shop = rows('shop');
  const forms = {};
  for (const [id, f] of Object.entries(by.get('forms') || {})) if (f && typeof f === 'object' && !Array.isArray(f)) forms[id] = Object.entries(f).map(([k, v]) => [text(k), text(v)]).filter(([, v]) => v);
  return { wh, shop, match: matchOf(wh, shop, stock), forms, whAt: at('wh'), shopAt: at('shop') };
}

const RESULT = { same: 'сходится', less: 'в кассе меньше', more: 'в кассе больше', none: 'нет на складе кассы', unknown: 'не посчитать: другая единица' };

/** Листы Excel: склад со справками, торговый зал, сверка, содержание справок и марки. */
export function egaisSheets(v, marks = []) {
  const about = (r) => [r.name, r.code, r.capacity ? num(r.capacity.replace(',', '.')) : '', r.abv ? num(r.abv.replace(',', '.')) : '', r.kind, r.maker, round(r.qty), r.packed ? 'бут.' : 'дал'];
  const head = (at) => ['Продукция', 'Алкокод', 'Объём, л', 'Крепость, %', 'Код вида', 'Производитель или импортёр', at ? `Количество на ${stampOf(new Date(at))}` : 'Количество', 'Единица'];
  const used = new Map();
  for (const r of v.wh) for (const [id, kind] of [[r.f1, 'А'], [r.f2, 'Б']]) if (id && v.forms[id] && !used.has(id)) used.set(id, { kind, name: r.name });
  const fields = [...new Set([...used.keys()].flatMap((id) => v.forms[id].map(([k]) => k)))];
  const sheets = [
    { name: 'Склад ЕГАИС', rows: [[...head(v.whAt), 'Справка А', 'Справка Б'], ...v.wh.map((r) => [...about(r), r.f1, r.f2])] },
    { name: 'Торговый зал ЕГАИС', rows: [head(v.shopAt), ...v.shop.map(about)] },
    { name: 'Сверка с кассой', rows: [
      ['Продукция', 'Алкокод', 'Склад ЕГАИС', 'Торговый зал', 'Всего в ЕГАИС', 'В кассе', 'Разница', 'Единица', 'Продукт кассы', 'Итог'],
      ...v.match.map((m) => [m.name, m.code, m.wh, m.shop, m.egais, m.kassa === null ? '' : m.kassa, m.kassa === null ? '' : round(m.kassa - m.egais), m.packed ? 'бут.' : 'л', m.item, RESULT[m.state]]),
    ] },
  ];
  if (used.size) sheets.push({ name: 'Справки А и Б', rows: [['Справка', 'Вид', 'Продукция', ...fields], ...[...used].map(([id, u]) => [id, u.kind, u.name, ...fields.map((f) => (v.forms[id].find(([k]) => k === f) || [])[1] || '')])] });
  if (marks.length) {
    sheets.push({ name: 'Марки', rows: [['Продукция', 'Алкокод', 'Серия и номер', 'Где бутылка', 'Справка Б', 'Накладная', 'Код марки'],
      ...marks.map((m) => [m.name, m.code, m.title, m.place.text, m.f2, m.waybill, m.mark])] });
  }
  return sheets;
}

const PATH = 'на кассе Админ → «Склад» → «Ещё» → «Остатки ЕГАИС»';

/** Карточка раздела «Склад». ui: {tab, q, shown, open: Set строк, marks: Map «партия или алкокод → марки», allMarks: Set, busy}. */
export function egaisCardHtml(v, ui, esc) {
  const title = '<b>Остатки ЕГАИС, справки и марки</b>';
  if (!v) {
    return `<div class="card stk eg-card"><div class="stk-head">${title}</div><p class="small muted" style="margin:6px 0 0">Появятся здесь после первого запроса: ${PATH} → «Запросить остатки». ЕГАИС отвечает за несколько минут через УТМ на компьютере заведения.</p></div>`;
  }
  const tab = TABS.some(([id]) => id === ui.tab) ? ui.tab : 'wh';
  const all = v[tab];
  const clean = (s) => s.toLowerCase().replace(/ё/g, 'е');
  const words = clean(text(ui.q)).split(/\s+/).filter(Boolean);
  const list = all.filter((r) => { const s = clean([r.name, r.code, r.f1, r.f2, r.item].join(' ')); return words.every((w) => s.includes(w)); });
  const at = tab === 'shop' ? v.shopAt : v.whAt;
  const form = (letter, id) => {
    if (!id) return '';
    const f = v.forms[id];
    return `<div class="eg-form"><b>Справка ${letter}</b> <span class="eg-id">${esc(id)}</span>${f && f.length
      ? `<dl>${f.map(([k, val]) => `<dt>${esc(k)}</dt><dd>${esc(val)}</dd>`).join('')}</dl>`
      : `<p class="small muted">Содержание придёт после запроса: ${PATH} → «Запросить справки А и Б».</p>`}</div>`;
  };
  const marks = (r, key) => {
    if (!r.packed) return '';
    const list = ui.marks.get(tab === 'shop' ? `a|${r.code}` : `f|${r.f2}`);
    if (!list) return '<div class="eg-form"><b>Марки бутылок</b><p class="small muted">Загружаю…</p></div>';
    if (typeof list === 'string') return `<div class="eg-form"><b>Марки бутылок</b><p class="small bad">${esc(list)}</p></div>`;
    const all = ui.allMarks.has(key) || list.length <= 10;
    return `<div class="eg-form"><b>Марки бутылок${list.length ? `: ${list.length}` : ''}</b>${list.length
      ? `<ul class="eg-marks">${(all ? list : list.slice(0, 10)).map((m) => `<li><span>${esc(m.title)}<small class="${m.place.bad ? 'bad' : ''}">${esc(m.place.text)}</small></span><button type="button" class="btn-link f-eg-copy" data-mark="${esc(m.mark)}" aria-label="Скопировать код марки ${esc(m.title)}">Скопировать</button></li>`).join('')}</ul>${
        all ? '' : `<button type="button" class="btn-link f-eg-marks" data-key="${esc(key)}">Показать все</button>`}`
      : `<p class="small muted">Касса их пока не знает. ${PATH} → эта строка → «Запросить марки».</p>`}</div>`;
  };
  const row = (r) => {
    const key = `${tab}|${r.code}|${r.f2}`;
    if (tab === 'match') {
      const u = r.packed ? 'бут.' : 'л';
      return `<div class="eg-row"><span class="grow"><b>${esc(r.name)}</b><small>склад ${fmt(r.wh)}, зал ${fmt(r.shop)}${r.item ? `, в кассе: ${esc(r.item)}` : ''}</small></span>
        <span class="eg-q">${fmt(r.egais)} ${u}<small class="${r.state === 'same' ? '' : 'bad'}">${r.state === 'same' ? 'сходится' : r.kassa === null ? RESULT[r.state] : `в кассе ${fmt(r.kassa)}`}</small></span></div>`;
    }
    const line = `<span class="grow"><b>${esc(r.name)}</b><small>${[r.capacity && `${fmt(r.capacity.replace(',', '.'))} л`, r.abv && `${fmt(r.abv.replace(',', '.'))} %`, r.maker && esc(r.maker)].filter(Boolean).join(', ')}</small>${
      r.f1 || r.f2 ? `<small class="eg-ids">${[r.f1 && `А: ${esc(r.f1)}`, r.f2 && `Б: ${esc(r.f2)}`].filter(Boolean).join('<br>')}</small>` : ''}</span>
      <span class="eg-q" data-what="${r.f1 || r.f2 ? (r.packed ? 'Справки и марки' : 'Справки') : 'Марки'}">${fmt(r.qty)} ${r.packed ? 'бут.' : 'дал'}</span>`;
    return r.f1 || r.f2 || r.packed
      ? `<details class="eg-lot" data-key="${esc(key)}" ${ui.open.has(key) ? 'open' : ''}><summary class="eg-row">${line}</summary><div class="eg-forms"><p class="small muted">Алкокод ${esc(r.code)}</p>${form('А', r.f1)}${form('Б', r.f2)}${ui.open.has(key) ? marks(r, key) : ''}</div></details>`
      : `<div class="eg-row">${line}</div>`;
  };
  return `<div class="card stk eg-card"><div class="stk-head">${title}</div>
    <p class="small muted" style="margin:2px 0 12px">Ответ ЕГАИС от ${at ? stampOf(new Date(at)) : '—'}. Обновить: ${PATH} → «Запросить остатки».</p>
    <div class="hp-zones">${TABS.map(([id, label]) => `<button type="button" class="hp-zone-tab f-eg-tab${id === tab ? ' on' : ''}" data-id="${id}">${label}, ${v[id].length}</button>`).join('')}</div>
    ${all.length > 8 ? `<input type="search" id="f-eg-q" value="${esc(ui.q || '')}" placeholder="Название, алкокод или номер справки" aria-label="Поиск в остатках ЕГАИС">` : ''}
    <div class="eg-list">${list.length ? list.slice(0, ui.shown || EG_PAGE).map(row).join('') : `<p class="small muted">${all.length ? 'Ничего не нашлось' : 'Здесь пусто'}</p>`}</div>
    ${list.length > (ui.shown || EG_PAGE) ? `<button type="button" class="btn btn-ghost" id="f-eg-more" style="width:auto;margin-top:4px">Показать ещё: ${list.length - (ui.shown || EG_PAGE)}</button>` : ''}
    <div class="row" style="gap:12px;align-items:center;flex-wrap:wrap;margin-top:12px">
      <button class="btn btn-primary" id="f-eg-xlsx" style="width:auto" ${ui.busy ? 'disabled aria-busy="true"' : ''}>Скачать остатки ЕГАИС</button>
      <span class="small muted">Excel: склад, торговый зал, сверка, справки, марки</span>
    </div></div>`;
}

/**
 * Раздел целиком: сам загружает, помнит вкладку, поиск и раскрытые справки.
 * deps: esc, redraw, items() — склад кассы, load() — документы egaisStock,
 * bottles(поле, значение) — бутылки egaisBottles (без условия — все), acts(),
 * save(листы, имя файла), venue(), toast.
 */
export function createEgaisBox(deps) {
  const { esc } = deps;
  const ui = { tab: 'wh', q: '', shown: EG_PAGE, open: new Set(), marks: new Map(), allMarks: new Set(), busy: false };
  let docs = null;
  let at = 0;
  let error = '';

  async function load() {
    ui.busy = true;
    try { docs = await deps.load(); error = ''; } catch (e) { error = (e && e.message) || 'Остатки ЕГАИС не загрузились'; }
    at = Date.now();
    ui.busy = false;
    deps.redraw();
  }
  const view = () => egaisView(docs, deps.items());

  /** Марки — только раскрытой строки: бутылок у бара бывают тысячи. */
  async function loadMarks(key) {
    const [tab, code, f2] = key.split('|');
    const id = tab === 'shop' ? `a|${code}` : `f|${f2}`;
    try {
      const [list, acts] = await Promise.all([tab === 'shop' ? deps.bottles('alcCode', code) : f2 ? deps.bottles('f2RegId', f2) : [], deps.acts()]);
      ui.marks.set(id, marksOf(list, acts));
    } catch (e) { ui.marks.set(id, (e && e.message) || 'Марки не загрузились'); }
    deps.redraw();
  }

  function html() {
    if (!docs) {
      return `<div class="card stk eg-card">${error ? `<p class="small bad" role="alert" style="margin-top:0">${esc(error)}</p><button type="button" class="btn btn-ghost" id="f-eg-retry" style="width:auto">Повторить</button>` : '<div class="spinner"></div>'}</div>`;
    }
    return egaisCardHtml(view(), ui, esc);
  }

  function bind(root) {
    if (!root) return;
    // Остатки запросили на кассе, пока страница открыта, — перечитаем сами.
    if (!ui.busy && Date.now() - at > 60000) load();
    const $ = (id) => root.querySelector(`#${id}`);
    const on = (id, fn) => { if ($(id)) $(id).onclick = fn; };
    on('f-eg-retry', () => { error = ''; load(); deps.redraw(); });
    on('f-eg-more', () => { ui.shown += 100; deps.redraw(); });
    on('f-eg-xlsx', async () => {
      await load();
      let marks = [];
      try { marks = marksOf(...await Promise.all([deps.bottles(), deps.acts()])); } catch (_) { deps.toast('Марки в файл не попали: нет связи'); }
      if (!error && view()) deps.save(egaisSheets(view(), marks), exportFileName(`${deps.venue()} — остатки ЕГАИС`, 'xlsx'));
      else if (error) deps.toast(error);
    });
    root.querySelectorAll('.f-eg-tab').forEach((b) => { b.onclick = () => { ui.tab = b.dataset.id; ui.shown = EG_PAGE; deps.redraw(); }; });
    root.querySelectorAll('.eg-lot').forEach((d) => {
      d.ontoggle = () => {
        const key = d.dataset.key;
        if (d.open === ui.open.has(key)) return;
        ui.open[d.open ? 'add' : 'delete'](key);
        if (d.open) { deps.redraw(); loadMarks(key); }
      };
    });
    root.querySelectorAll('.f-eg-marks').forEach((b) => { b.onclick = () => { ui.allMarks.add(b.dataset.key); deps.redraw(); }; });
    root.querySelectorAll('.f-eg-copy').forEach((b) => {
      b.onclick = () => navigator.clipboard.writeText(b.dataset.mark).then(() => deps.toast('Код марки скопирован'), () => deps.toast('Браузер не дал скопировать'));
    });
    const q = $('f-eg-q');
    if (q) q.oninput = () => { ui.q = q.value; ui.shown = EG_PAGE; deps.redraw(); };
  }

  return { html, bind };
}
