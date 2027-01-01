// Кабинет · «Склад» → «Журнал поступлений»: что, когда и от кого пришло.
// Накладные свежие сверху, поиск по поставщику, продукту и номеру; внутри —
// поставщик, количество, цена, срок годности, отмена строки или всей накладной.
// Остатки и цену закупки пересчитывает сервер (/stock: receipts, move,
// docSupplier, docAdd, cancel, cancelDoc).
import { newOp, UNIT, PRICE_UNIT, num, inPrice, parseNum, fmt, rub, fieldNum, plural, searchWords, searchHay, ICON, field, stopText, keepLock, mountSheet } from './stock-ui.js';

const PAGE = 30;
const live = (d) => d.lines.filter((l) => !l.cancelled);
/** Отменённую строку, вместо которой вернули такую же, не показываем. */
export const shownLines = (d) => { const back = new Set(d.lines.map((l) => l.restores).filter(Boolean)); return d.lines.filter((l) => !back.has(l.id)); };
/** Сумма строки: с бумаги, пока её подтверждают количество и цена (lineMoney в кассе). */
export const lineSum = (l) => {
  const q = inPrice(num(l.delta), l.unit), own = q * num(l.unitCost), total = num(l.lineTotal);
  return Math.round((total > 0 && Math.abs(total - own) <= Math.abs(q) * 0.005 + 0.011 ? total : own + 1e-9) * 100) / 100;
};
export const docSum = (d) => Math.round(live(d).reduce((s, l) => s + lineSum(l), 0) * 100) / 100;
/** «Накладная № 15 от 20.12.2026, ООО «Вода»» → без поставщика: он и так в заголовке. */
export const docNote = (d) => {
  let s = String(d.reason || '').trim();
  if (d.supplier) s = s.replace(`, ${d.supplier}`, '').replace(d.supplier, '').trim();
  return /^(приход|поступление)?[\s:,—-]*$/i.test(s) ? '' : s;
};
export function filterDocs(docs, q) {
  const words = searchWords(q);
  if (!words.length) return docs;
  return docs.filter((d) => {
    const hay = searchHay(d.supplier, d.reason, ...d.lines.map((l) => l.name));
    return words.every((w) => hay.includes(w));
  });
}
const p2 = (n) => String(n).padStart(2, '0');
const when = (ms) => { const d = new Date(ms); return `${p2(d.getDate())}.${p2(d.getMonth() + 1)}.${d.getFullYear()} ${p2(d.getHours())}:${p2(d.getMinutes())}`; };

export function createReceiptsJournal(deps) {
  const { esc, toast, call } = deps;
  const confirm = keepLock(deps.confirm);
  let docs = null;
  let more = false;
  let next = 0;
  let busy = false;
  let error = '';
  let q = '';
  let shown = PAGE;
  let sheet = null; // открытая накладная: перечитали журнал — обновляется и она

  async function load(older = false) {
    if (busy) return;
    busy = true;
    error = '';
    if (older) deps.redraw();
    try {
      const r = await call({ action: 'receipts', ...(older && next ? { before: next } : {}) });
      const known = new Set(older ? (docs || []).map((d) => d.id) : []);
      docs = [...(older ? docs || [] : []), ...r.docs.filter((d) => !known.has(d.id))];
      more = r.more;
      next = r.next;
    } catch (err) { error = err.message || 'Не получилось загрузить журнал'; }
    busy = false;
    deps.redraw();
    if (sheet) sheet();
  }

  const row = (d) => {
    const n = live(d).length;
    const note = docNote(d);
    return `<button type="button" class="rcj-row ${n ? '' : 'off'}" data-rcj="${esc(d.id)}">
      <span class="rcj-who"><b>${d.supplier ? esc(d.supplier) : 'Поставщик не указан'}</b>
        <small>${esc(live(d).slice(0, 3).map((l) => l.name).join(', '))}${n > 3 ? ` и ещё ${n - 3}` : ''}${n ? '' : 'приход отменён'}</small></span>
      <span class="rcj-when">${when(d.at)}${note ? `<small>${esc(note)}</small>` : ''}</span>
      <span class="rcj-sum">${n ? rub(docSum(d)) : '—'}<small>${n ? `${n} ${plural(n, 'позиция', 'позиции', 'позиций')}` : ''}</small></span>
    </button>`;
  };

  function html() {
    const list = docs ? filterDocs(docs, q) : [];
    const total = Math.round(list.reduce((s, d) => s + docSum(d), 0) * 100) / 100;
    return `<div class="card stk rcj">
      <div class="stk-head"><div><b>Журнал поступлений</b>
        <p class="small muted" style="margin:2px 0 0">Всё, что пришло на склад: из накладных, со сканера и вручную. Нажмите на поступление, чтобы посмотреть его или исправить ошибку.</p></div></div>
      ${error ? `<p class="small bad" role="alert">${esc(error)}</p><button type="button" class="btn btn-ghost" id="f-rcj-retry" style="width:auto">Повторить</button>`
    : docs === null ? '<div class="spinner"></div>'
      : !docs.length ? '<p class="small muted" style="margin-bottom:0">Поступлений пока не было. Проведите первую накладную выше или на кассе: «Склад» → «Приход».</p>'
        : `<div class="stk-filter"><input type="search" id="f-rcj-q" value="${esc(q)}" placeholder="Поставщик, продукт или номер накладной" aria-label="Поиск по журналу поступлений" autocomplete="off">
          ${q && list.length ? `<span class="small muted">${list.length} ${plural(list.length, 'поступление', 'поступления', 'поступлений')} на ${rub(total)}</span>` : ''}</div>
        ${list.length ? `<div class="rcj-list">${list.slice(0, shown).map(row).join('')}</div>` : `<p class="small muted">Ничего не нашлось${more ? ' среди загруженных. Нажмите «Показать раньше», чтобы искать дальше' : ''}.</p>`}
        ${list.length > shown || more ? `<button type="button" class="btn btn-ghost stk-more" id="f-rcj-more" style="width:auto" ${busy ? 'disabled aria-busy="true"' : ''}>${list.length > shown ? 'Показать ещё' : 'Показать раньше'}</button>` : ''}`}
    </div>`;
  }

  function bind(root) {
    if (!root) return;
    if (docs === null && !busy && !error) load();
    const $ = (id) => root.querySelector(`#${id}`);
    const input = $('f-rcj-q');
    if (input) input.oninput = () => { q = input.value; shown = PAGE; deps.redraw(); };
    if ($('f-rcj-retry')) $('f-rcj-retry').onclick = () => { error = ''; docs = null; load(); deps.redraw(); };
    if ($('f-rcj-more')) $('f-rcj-more').onclick = () => { if (filterDocs(docs, q).length > shown) { shown += PAGE; deps.redraw(); } else { shown += PAGE; load(true); } };
    root.querySelectorAll('[data-rcj]').forEach((b) => { b.onclick = () => open(b.dataset.rcj); });
  }

  function open(id) {
    // По строке, а не только по номеру: приход вручную получает номер, когда в
    // него дописывают второй товар.
    const lineId = ((docs || []).find((d) => d.id === id) || { lines: [{}] }).lines[0].id;
    const find = () => (docs || []).find((d) => d.id === id || d.lines.some((l) => l.id === lineId));
    if (!find()) return;
    const canEdit = deps.canEdit();
    const w = mountSheet({ label: 'Поступление', cls: 'rcj-sheet', onClose: () => { sheet = null; } });
    let edit = '';
    let adding = false; // открыта форма «Добавить товар»
    let op = ''; // номер операции: повтор после обрыва связи не задвоит
    let saving = false;
    const el = (c) => w.card.querySelector(c);
    const dirty = () => !!el('.rcj-edit') || (el('#rcj-sup') && el('#rcj-sup').value.trim() !== (find() || {}).supplier);
    w.guard(async () => !dirty() || confirm('Закрыть без сохранения?', { ok: 'Закрыть' }));

    const lineHtml = (l) => {
      const u = UNIT[l.unit];
      if (edit === l.id) {
        return `<form class="rcj-line rcj-edit" data-id="${esc(l.id)}" novalidate><b>${esc(l.name)}</b><div class="stk-grid">
          ${field('Пришло', `<div class="stk-in"><input name="qty" inputmode="decimal" value="${fieldNum(l.delta)}"><i>${u}</i></div>`)}
          ${field('Цена закупки', `<div class="stk-in"><input name="price" inputmode="decimal" value="${l.unitCost > 0 ? fieldNum(l.unitCost) : ''}" placeholder="0"><i>₽/${PRICE_UNIT[l.unit]}</i></div>`)}
          ${field('Годен до', `<input name="expiresAt" type="date" value="${esc(l.expiresAt)}">`)}
          ${field('Сумма', '<output class="rcj-out"></output>')}</div>
          <p class="small bad rcj-err" role="alert" hidden></p>
          <div class="stk-foot"><button type="submit" class="btn btn-primary stk-ok">Сохранить</button><button type="button" class="btn btn-ghost" data-back>Не менять</button><button type="button" class="btn-link bad" data-drop>Убрать строку</button></div></form>`;
      }
      const was = l.wasQty !== null && l.wasQty !== undefined && l.wasQty !== l.delta ? `, было ${fmt(l.wasQty)} ${u}` : '';
      return `<div class="rcj-line ${l.cancelled ? 'off' : ''}"><span class="rcj-name"><b>${esc(l.name)}</b>
        <small>${fmt(l.delta)} ${u}${l.unitCost > 0 ? ` × ${rub(l.unitCost)}/${PRICE_UNIT[l.unit]}` : ', цена не указана'}${was}${l.expiresAt ? `, до ${l.expiresAt.split('-').reverse().join('.')}` : ''}</small></span>
        <span class="rcj-sum">${l.cancelled ? 'отменено' : l.unitCost > 0 ? rub(lineSum(l)) : '—'}</span>
        ${canEdit && l.canFix ? `<button type="button" class="stk-x" data-fix="${esc(l.id)}" aria-label="Исправить: ${esc(l.name)}">${ICON.pen}</button>` : canEdit && l.cancelled ? `<button type="button" class="btn-link" data-restore="${esc(l.id)}">Вернуть</button>` : '<span></span>'}</div>`;
    };

    const addHtml = () => `<form class="rcj-line rcj-edit rcj-add" novalidate><div class="stk-grid">
        ${field('Товар', `<input name="product" list="rcj-items" placeholder="Начните писать название" autocomplete="off">
          <datalist id="rcj-items">${deps.items().filter((x) => x.active !== false).map((x) => `<option value="${esc(x.name)}"></option>`).join('')}</datalist>`)}
        ${field('Пришло', '<div class="stk-in"><input name="qty" inputmode="decimal"><i class="rcj-u"></i></div>')}
        ${field('Цена закупки', '<div class="stk-in"><input name="price" inputmode="decimal" placeholder="0"><i class="rcj-pu">₽</i></div>')}
        ${field('Годен до', '<input name="expiresAt" type="date">')}</div>
        <p class="small bad rcj-err" role="alert" hidden></p>
        <div class="stk-foot"><button type="submit" class="btn btn-primary stk-ok">Добавить в накладную</button><button type="button" class="btn btn-ghost" data-back>Отмена</button></div></form>`;

    function render() {
      const d = find();
      if (!d) { w.close(); return; }
      const n = live(d).length;
      const note = docNote(d);
      const who = deps.who(d);
      const typed = el('#rcj-sup') ? el('#rcj-sup').value : d.supplier;
      const top = w.card.scrollTop;
      w.card.innerHTML = `<div class="stk-top"><div class="stk-title"><h2>${d.supplier ? esc(d.supplier) : 'Поступление'}</h2><small>${when(d.at)}${who ? `, ${esc(who)}` : ''}</small></div>
          <button type="button" class="stk-x" data-close aria-label="Закрыть">${ICON.close}</button></div>
        <div class="stk-body">
          ${note ? `<p class="small muted" style="margin:0 0 10px">${esc(note)}</p>` : ''}
          ${canEdit && n ? `<div class="rcj-sup">${field('Поставщик', `<input id="rcj-sup" maxlength="120" list="rcj-sups" value="${esc(typed)}" placeholder="Например, ООО «Вода»" autocomplete="off">`)}
            <button type="button" class="btn btn-primary" id="rcj-sup-ok" hidden>Сохранить</button>
            <datalist id="rcj-sups">${[...new Set((docs || []).map((x) => x.supplier).filter(Boolean))].slice(0, 100).map((s) => `<option value="${esc(s)}"></option>`).join('')}</datalist></div>` : ''}
          ${canEdit ? (adding ? addHtml() : `<div class="rcj-acts"><button type="button" class="btn btn-ghost" id="rcj-add">Добавить товар</button>${n ? '' : '<button type="button" class="btn btn-primary" id="rcj-back">Вернуть накладную</button>'}</div>`) : ''}
          <div class="rcj-lines">${shownLines(d).map(lineHtml).join('')}</div>
          <div class="rcj-total"><span>${n ? `${n} ${plural(n, 'позиция', 'позиции', 'позиций')}` : 'Приход отменён'}</span><b>${n ? rub(docSum(d)) : ''}</b></div>
          ${canEdit && n ? '<button type="button" class="btn btn-ghost bad" id="rcj-drop" style="width:auto">Отменить весь приход</button>' : ''}
          <p class="small muted" style="margin-bottom:0">${canEdit ? 'Исправление меняет остаток и цену закупки так, как если бы приход сразу провели правильно. Каждая правка остаётся в журнале действий.' : 'Исправлять поступления могут владелец и администратор.'}</p>
        </div>`;
      w.card.scrollTop = top;
      wire(d);
    }

    /** Действие с сервером; остаток уйдёт в минус — спрашиваем и повторяем. */
    async function send(body, ok) {
      if (saving) return '';
      saving = true;
      w.card.setAttribute('aria-busy', 'true');
      try {
        let r;
        try { r = await call(body); } catch (err) {
          if (!/уйдёт в минус/.test(err.message || '')) throw err;
          if (!await confirm(`${err.message}. Всё равно исправить?`, { ok: 'Исправить' })) return 'no';
          r = await call({ ...body, force: true });
        }
        edit = '';
        adding = false;
        const field0 = el('#rcj-sup');
        if (field0 && body.action === 'docSupplier') field0.value = body.supplier;
        toast(`${ok(r)}${stopText(r.stop)}`);
        deps.onStock();
        await load();
        return '';
      } catch (err) { return err.message || 'Не получилось. Проверьте связь и попробуйте ещё раз'; } finally { saving = false; w.card.removeAttribute('aria-busy'); }
    }

    function wire(d) {
      el('[data-close]').onclick = w.tryClose;
      w.card.querySelectorAll('[data-fix]').forEach((b) => { b.onclick = () => { edit = b.dataset.fix; adding = false; render(); const f = el('.rcj-edit input'); if (f) { f.focus(); f.select(); } }; });
      const sup = el('#rcj-sup');
      if (sup) {
        const ok = el('#rcj-sup-ok');
        const show = () => { ok.hidden = sup.value.trim() === d.supplier; };
        sup.oninput = show;
        show();
        ok.onclick = async () => {
          const e = await send({ action: 'docSupplier', moveIds: live(d).filter((l) => l.canFix).map((l) => l.id), supplier: sup.value.trim() }, () => 'Поставщик исправлен');
          if (e && e !== 'no') toast(e);
        };
        sup.onkeydown = (e) => { if (e.key === 'Enter' && !ok.hidden) { e.preventDefault(); ok.click(); } };
      }
      const drop = el('#rcj-drop');
      if (drop) drop.onclick = async () => {
        if (!await confirm(`Отменить приход целиком? Со склада уйдёт ${live(d).length} ${plural(live(d).length, 'позиция', 'позиции', 'позиций')} на ${rub(docSum(d))}.`, { ok: 'Отменить приход', danger: true })) return;
        const e = await send({ action: 'cancelDoc', moveIds: live(d).map((l) => l.id) }, () => 'Приход отменён, остатки вернулись');
        if (e && e !== 'no') toast(e);
      };
      const restore = (l) => send({
        action: 'docAdd', moveId: l.id, itemId: l.itemId, qty: l.delta, unit: l.unit, price: l.unitCost || '', expiresAt: l.expiresAt, restores: l.id, opId: newOp(),
      }, () => `«${l.name}» снова в накладной`);
      w.card.querySelectorAll('[data-restore]').forEach((b) => {
        b.onclick = async () => { const e = await restore(d.lines.find((x) => x.id === b.dataset.restore)); if (e && e !== 'no') toast(e); };
      });
      if (el('#rcj-back')) el('#rcj-back').onclick = async () => {
        for (const l of shownLines(d).filter((x) => x.cancelled)) { const e = await restore(l); if (e) { if (e !== 'no') toast(e); return; } }
      };
      if (el('#rcj-add')) el('#rcj-add').onclick = () => { adding = true; edit = ''; op = newOp(); render(); el('.rcj-add input').focus(); };
      const A = el('.rcj-add');
      if (A) {
        const V = A.elements;
        const say = (m, f) => { const p = A.querySelector('.rcj-err'); p.textContent = m; p.hidden = !m; if (f) f.focus(); };
        const clean = (s) => String(s || '').trim().toLowerCase().replace(/ё/g, 'е');
        const chosen = () => deps.items().find((x) => x.active !== false && clean(x.name) === clean(V.product.value));
        V.product.oninput = () => {
          const it = chosen();
          A.querySelector('.rcj-u').textContent = it ? UNIT[it.unit] || '' : '';
          A.querySelector('.rcj-pu').textContent = it ? `₽/${PRICE_UNIT[it.unit]}` : '₽';
          if (it && !V.price.value && num(it.costPrice) > 0) V.price.value = fieldNum(it.costPrice);
        };
        A.querySelector('[data-back]').onclick = () => { adding = false; render(); };
        A.onsubmit = async (ev) => {
          ev.preventDefault();
          say('');
          const it = chosen();
          const qty = parseNum(V.qty.value);
          const price = V.price.value.trim() === '' ? '' : parseNum(V.price.value);
          if (!it) { say('Выберите продукт из списка. Нового ещё нет на складе? Сначала заведите его в «Остатках»', V.product); return; }
          if (!(qty > 0)) { say('Количество: число больше нуля', V.qty); return; }
          if (price !== '' && !(price > 0)) { say('Цена: число больше нуля', V.price); return; }
          const e = await send({ action: 'docAdd', moveId: d.lines[0].id, itemId: it.id, qty, price, expiresAt: V.expiresAt.value, opId: op },
            (r) => `«${it.name}» добавлен в накладную, на складе ${fmt(r.quantity)} ${UNIT[it.unit]}`);
          if (e && e !== 'no') say(e);
        };
      }
      const F = el('.rcj-edit:not(.rcj-add)');
      if (!F) return;
      const l = d.lines.find((x) => x.id === edit);
      const E = F.elements;
      const err = F.querySelector('.rcj-err');
      const calc = () => {
        const qty = parseNum(E.qty.value);
        const price = parseNum(E.price.value);
        F.querySelector('.rcj-out').textContent = qty > 0 && price > 0 ? rub(Math.round(inPrice(qty, l.unit) * price * 100) / 100) : '—';
      };
      E.qty.oninput = calc; E.price.oninput = calc; calc();
      F.querySelector('[data-back]').onclick = () => { edit = ''; render(); };
      F.querySelector('[data-drop]').onclick = async () => {
        if (!await confirm(`Убрать «${l.name}» из прихода? Остаток уменьшится на ${fmt(l.delta)} ${UNIT[l.unit]}.`, { ok: 'Убрать', danger: true })) return;
        const e = await send({ action: 'cancel', moveId: l.id }, () => `«${l.name}» убрали из прихода`);
        if (e && e !== 'no') { err.textContent = e; err.hidden = false; }
      };
      F.onsubmit = async (ev) => {
        ev.preventDefault();
        const say = (m) => { err.textContent = m; err.hidden = false; };
        err.hidden = true;
        const qty = parseNum(E.qty.value);
        if (!(qty > 0)) { say('Количество — число больше нуля. Чтобы убрать позицию, нажмите «Убрать строку»'); E.qty.focus(); return; }
        const price = E.price.value.trim() === '' ? null : parseNum(E.price.value);
        if (E.price.value.trim() !== '' && !(price > 0)) { say('Цена — число больше нуля'); E.price.focus(); return; }
        if (qty === l.delta && (price === null || price === l.unitCost) && E.expiresAt.value === l.expiresAt) { edit = ''; render(); return; }
        const e = await send({
          action: 'move', moveId: l.id, qty, refit: true, ...(price === null || price === l.unitCost ? {} : { price }), ...(E.expiresAt.value === l.expiresAt ? {} : { expiresAt: E.expiresAt.value }),
        }, (r) => `«${l.name}» исправлен${r.quantity === undefined ? '' : `, на складе ${fmt(r.quantity)} ${UNIT[deps.unitOf(l.itemId)] || UNIT[l.unit]}`}${r.priceKept ? '. Средняя цена не изменилась: после этого прихода её уже меняли' : ''}`);
        if (e && e !== 'no') say(e);
      };
    }
    // Идёт правка строки — не перерисовываем под руками.
    sheet = () => { if (!el('.rcj-edit') || (!edit && !adding)) render(); };
    render();
  }

  return {
    html, bind, open,
    /** Провели приход или исправили его в карточке продукта — перечитать. */
    reload: () => { if (docs !== null || error) load(); },
  };
}
