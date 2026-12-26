// Журналы для проверки (кабинет · «Команда» → «Журналы для проверки»): бланки
// за месяц по отметкам кассы (tenants/{t}/journalDays). Графы — по приложениям
// 1–5 к СанПиН 2.3/2.4.4282-26 (действует с 01.09.2026). Чистые функции —
// в тесте saas-gateway/test.journals.js; рисует и печатает bindJournals.

export const JOURNALS = [
  ['health', 'Гигиенический', 'Гигиенический журнал (сотрудники)'],
  ['cold', 'Холодильники', 'Журнал учёта температурного режима холодильного оборудования'],
  ['store', 'Склад', 'Журнал учёта температуры и влажности в складских помещениях'],
  ['fryer', 'Фритюр', 'Журнал контроля фритюрного жира'],
  ['dishes', 'Готовые блюда', 'Журнал бракеража готовой пищевой продукции'],
  ['incoming', 'Скоропортящиеся', 'Журнал бракеража скоропортящейся пищевой продукции'],
  ['checks', 'Чек-листы', 'Чек-листы открытия и закрытия смены'],
];
const MONTHS = ['январь', 'февраль', 'март', 'апрель', 'май', 'июнь', 'июль', 'август', 'сентябрь', 'октябрь', 'ноябрь', 'декабрь'];
const two = (n) => String(n).padStart(2, '0');
const num = (v) => (typeof v === 'number' && Number.isFinite(v) ? v : null);
const obj = (v) => (v && typeof v === 'object' && !Array.isArray(v) ? v : {});

export const monthTitle = (m) => `${MONTHS[+m.slice(5) - 1]} ${m.slice(0, 4)}`;
export function shiftMonth(m, by) {
  const d = new Date(Date.UTC(+m.slice(0, 4), +m.slice(5) - 1 + by, 1));
  return `${d.getUTCFullYear()}-${two(d.getUTCMonth() + 1)}`;
}
const daysIn = (m) => new Date(Date.UTC(+m.slice(0, 4), +m.slice(5), 0)).getUTCDate();
const ru = (day) => `${day.slice(8)}.${day.slice(5, 7)}.${day.slice(0, 4)}`;
/** «+4», «−18,5». */
export const degrees = (t) => (num(t) === null ? '' : `${t > 0 ? '+' : t < 0 ? '−' : ''}${String(Math.round(Math.abs(t) * 10) / 10).replace('.', ',')}`);
const plain = (v) => String(Math.round(v * 1000) / 1000).replace('.', ',');
const UNITS = { pcs: 'шт', g: 'г', kg: 'кг', ml: 'мл', l: 'л' };

/**
 * Бланк: { title, note, head: [...], rows: [[...]], wide }.
 * ctx: { month, days: {'ГГГГ-ММ-ДД': документ}, setup, receipts, nameOf(id), postOf(id), tz }.
 */
export function buildJournal(kind, ctx) {
  const { month, days, setup = {}, receipts = [], nameOf, postOf = () => '', tz = 'Europe/Moscow' } = ctx;
  const title = (JOURNALS.find((j) => j[0] === kind) || [])[2] || '';
  const keys = Object.keys(days).filter((k) => k.startsWith(month)).sort();
  const clock = (ms) => (num(ms) ? new Intl.DateTimeFormat('ru-RU', { timeZone: tz, hour: '2-digit', minute: '2-digit' }).format(new Date(ms)) : '');
  const stamp = (ms) => (num(ms) ? new Intl.DateTimeFormat('ru-RU', { timeZone: tz, day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' }).format(new Date(ms)) : '');
  const sign = (m) => [nameOf(m.by) || '', clock(m.at)].filter(Boolean).join(', ');
  const units = (want) => {
    const list = (Array.isArray(setup.units) ? setup.units : []).filter((u) => (u.kind || 'cold') === want).map((u) => [u.id, u.name]);
    // Оборудование убрали из настроек — его записи за месяц остаются в бланке.
    const known = new Set((Array.isArray(setup.units) ? setup.units : []).map((u) => u.id));
    for (const k of keys) {
      for (const [id, m] of Object.entries(obj(days[k][want === 'fryer' ? 'fryer' : 'temps']))) {
        if (known.has(id) || (m && m.k && m.k !== want)) continue;
        known.add(id);
        list.push([id, (m && m.n) || 'Прежнее оборудование']);
      }
    }
    return list;
  };

  if (kind === 'health') {
    const rows = [];
    for (const k of keys) {
      const marks = Object.entries(obj(days[k].health)).map(([id, m]) => [nameOf(id) || 'Сотрудник удалён', id, obj(m)])
        .sort((a, b) => a[0].localeCompare(b[0], 'ru'));
      for (const [name, id, m] of marks) {
        const ok = m.ok === true;
        rows.push([rows.length + 1, ru(k), name, postOf(id) || '', ok ? 'нет' : '', ok ? 'нет' : '', ok ? 'допущен' : 'отстранён', sign(m)]);
      }
    }
    return { title, rows, wide: true, head: ['№', 'Дата', 'Ф. И. О. работника', 'Должность',
      'Признаки инфекционных заболеваний у работника и членов семьи', 'Заболевания верхних дыхательных путей и гнойничковые заболевания кожи',
      'Результат осмотра', 'Ответственный'] };
  }
  if (kind === 'cold' || kind === 'store') {
    const n = daysIn(month);
    const rows = units(kind).map(([id, name], i) => [i + 1, name, ...Array.from({ length: n }, (_, d) => {
      const m = obj(obj((days[`${month}-${two(d + 1)}`] || {}).temps)[id]);
      const t = degrees(m.t);
      return kind === 'store' && t && num(m.h) !== null ? `${t} / ${plain(m.h)}` : t;
    })]);
    return { title, rows, wide: true, dense: true,
      note: kind === 'store' ? 'Температура, °C / влажность, %' : 'Температура, °C',
      head: ['№', kind === 'store' ? 'Помещение' : 'Оборудование', ...Array.from({ length: n }, (_, d) => String(d + 1))] };
  }
  if (kind === 'fryer') {
    const names = new Map(units('fryer'));
    const rows = [];
    for (const k of keys) for (const [id, m] of Object.entries(obj(days[k].fryer))) {
      rows.push([ru(k), names.get(id) || 'Фритюрница', clock(m.at), m.s === 'changed' ? 'жир заменён' : 'годен', nameOf(m.by) || '']);
    }
    return { title, rows, head: ['Дата', 'Оборудование', 'Время', 'Результат', 'Ответственный'], note: 'Записи хранят не менее трёх месяцев.' };
  }
  if (kind === 'dishes') {
    const rows = keys.flatMap((k) => Object.values(obj(days[k].dishes))).sort((a, b) => (a.at || 0) - (b.at || 0))
      .map((m) => [stamp(m.made), clock(m.at), String(m.name || ''), String(m.note || ''), m.ok === false ? 'не допущено' : 'разрешено', nameOf(m.by) || '', '', '']);
    return { title, rows, wide: true, head: ['Дата и час изготовления', 'Время снятия бракеража', 'Наименование блюда',
      'Органолептическая оценка', 'Разрешение к реализации', 'Подписи комиссии', 'Результаты взвешивания порций', 'Примечание'] };
  }
  if (kind === 'incoming') {
    const rows = receipts.filter((m) => m.type === 'receipt' && m.expiresAt && !m.cancelled && !m.cancelOf && m.delta > 0)
      .sort((a, b) => a.at - b.at)
      .map((m) => [stamp(m.at), String(m.itemName || ''), '', '', '', String(m.supplier || ''), `${plain(m.delta)} ${UNITS[m.unit] || ''}`.trim(),
        (String(m.reason || '').match(/№\s*([^\s,]+)/) || [])[1] || '', '', `до ${ru(String(m.expiresAt))}`, '', '', '']);
    return { title, rows, wide: true, dense: true, note: 'Собран из приходов, где указан срок годности. Пустые графы впишите от руки.',
      head: ['Дата и час поступления', 'Наименование', 'Фасовка', 'Дата выработки', 'Изготовитель', 'Поставщик', 'Количество', 'Номер документа',
        'Органолептическая оценка', 'Срок реализации', 'Дата фактической реализации', 'Подпись', 'Примечание'] };
  }
  const rows = [];
  for (const k of keys) for (const [list, label] of [['open', 'Открытие'], ['close', 'Закрытие']]) {
    const tasks = Array.isArray(setup[list]) ? setup[list] : [];
    const marks = obj(days[k][list]);
    if (!tasks.length || !Object.keys(marks).length) continue;
    const missed = tasks.filter((t) => !marks[t.id]);
    const last = Object.values(marks).reduce((a, m) => ((m.at || 0) > (a.at || 0) ? m : a), {});
    rows.push([ru(k), label, `${tasks.length - missed.length} из ${tasks.length}`, missed.map((t) => t.text).join('; ') || '—', sign(last)]);
  }
  return { title, rows, head: ['Дата', 'Чек-лист', 'Сделано', 'Не отмечено', 'Последняя отметка'] };
}

let view = { month: '', kind: 'health' };

/** Карточка в «Команде». d — помощники кабинета: esc, toast, load, buildXlsx, saveBlob, nameOf, postOf, venue, tz. */
export async function bindJournals(box, d) {
  if (!box) return;
  const nowMonth = new Intl.DateTimeFormat('en-CA', { timeZone: d.tz, year: 'numeric', month: '2-digit' }).format(new Date()).slice(0, 7);
  if (!view.month) view.month = nowMonth;
  const month = view.month;
  let data;
  try {
    data = await d.load(month);
  } catch (e) {
    box.innerHTML = `<div class="small" style="color:var(--danger)">Журналы не загрузились: ${d.esc(e?.message || e)}</div>`;
    return;
  }
  if (!box.isConnected || view.month !== month) return;
  const make = (kind) => buildJournal(kind, { month, ...data, nameOf: d.nameOf, postOf: d.postOf, tz: d.tz });
  const filled = Object.keys(data.days).length;
  const paint = () => {
    const j = make(view.kind);
    box.innerHTML = `
      <div class="sched-head">
        <button class="btn btn-ghost" id="f-jr-prev" style="width:auto" aria-label="Прошлый месяц">←</button>
        <b>${d.esc(monthTitle(month))}</b>
        <button class="btn btn-ghost" id="f-jr-next" style="width:auto" aria-label="Следующий месяц" ${month >= nowMonth ? 'disabled' : ''}>→</button>
        <span class="small muted">${filled ? `Дней с отметками: ${filled}` : 'Отметок пока нет'}</span>
      </div>
      <div class="jr-tabs" role="tablist">${JOURNALS.map(([id, label]) => `<button role="tab" class="jr-tab" data-jr="${id}" aria-selected="${id === view.kind}">${d.esc(label)}</button>`).join('')}</div>
      ${j.rows.length ? `<div class="sched-scroll jr-scroll">${tableHtml(j, d.esc)}</div>` : '<p class="small muted jr-empty">За этот месяц записей нет. Отмечают на кассе: меню сотрудника → «Журналы и чек-листы».</p>'}
      ${j.note ? `<p class="small muted">${d.esc(j.note)}</p>` : ''}
      <div class="jr-actions">
        <button class="btn btn-primary" id="f-jr-print" style="width:auto">Напечатать</button>
        <button class="btn btn-ghost" id="f-jr-xlsx" style="width:auto">Скачать все в Excel</button>
      </div>`;
    box.querySelectorAll('[data-jr]').forEach((b) => { b.onclick = () => { view.kind = b.dataset.jr; paint(); }; });
    const go = (by) => () => { view.month = shiftMonth(month, by); bindJournals(box, d); };
    box.querySelector('#f-jr-prev').onclick = go(-1);
    box.querySelector('#f-jr-next').onclick = go(1);
    box.querySelector('#f-jr-print').onclick = () => printJournal(make(view.kind), monthTitle(month), d);
    box.querySelector('#f-jr-xlsx').onclick = () => {
      const sheets = JOURNALS.map(([id, label]) => { const x = make(id); return { name: label, rows: [[x.title], [`${d.venue}, ${monthTitle(month)}`], [], x.head, ...x.rows] }; });
      d.saveBlob(new Blob([d.buildXlsx(sheets)], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }), `Журналы ${monthTitle(month)}.xlsx`);
    };
  };
  paint();
}

const tableHtml = (j, esc) => `<table class="jr-table${j.dense ? ' dense' : ''}"><thead><tr>${j.head.map((h) => `<th>${esc(h)}</th>`).join('')}</tr></thead>
  <tbody>${j.rows.map((r) => `<tr>${r.map((c) => `<td>${esc(String(c))}</td>`).join('')}</tr>`).join('')}</tbody></table>`;

/** Печать: лист поверх кабинета, остальное на бумагу не идёт (console.css). */
function printJournal(j, month, d) {
  // Пустой бланк — тоже бланк: заполнят от руки.
  const rows = j.rows.length ? j : { ...j, rows: Array.from({ length: 15 }, () => j.head.map(() => '')) };
  printSheet(`<h1>${d.esc(j.title)}</h1><p>${d.esc(d.venue)} · ${d.esc(month)}${j.note ? ` · ${d.esc(j.note)}` : ''}</p>${tableHtml(rows, d.esc)}
    <p class="jr-sign">Ответственный ______________________ / ______________________ /</p>`, j.wide);
}

export function printSheet(html, wide = false) {
  const sheet = document.createElement('div');
  sheet.className = 'jr-print';
  sheet.innerHTML = html;
  const page = document.createElement('style');
  page.textContent = `@page { size: A4 ${wide ? 'landscape' : 'portrait'}; margin: 10mm; }`;
  document.head.append(page);
  document.body.append(sheet);
  document.body.classList.add('jr-printing');
  const done = () => { sheet.remove(); page.remove(); document.body.classList.remove('jr-printing'); window.removeEventListener('afterprint', done); };
  window.addEventListener('afterprint', done);
  window.print();
}
