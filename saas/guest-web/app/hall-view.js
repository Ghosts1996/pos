/// Карта зала, которую двигают и приближают: пальцем, щипком, колесом и
/// кнопками, как на кассе (lib/widgets/hall_plan_view.dart). Планшет и
/// компьютер — сразу весь зал; телефон — удобный для пальца масштаб.
/// Замок закрепляет вид: схема не сдвинется, столы нажимаются.

const WHOLE_FROM = 600, MAX_WHOLE = 2, MIN_FIT = 0.5;
const LOCK_KEY = 'zalHallLock';
const readLock = () => { try { return JSON.parse(localStorage.getItem(LOCK_KEY)) || { on: false, views: {} }; } catch (_) { return { on: false, views: {} }; } };
const saveLock = (v) => { try { localStorage.setItem(LOCK_KEY, JSON.stringify(v)); } catch (_) { /* нет памяти */ } };

/// box — окно схемы; внутри него слой .hall-field размером area (точки
/// холста). Возвращает { setArea(area, scene) }.
export function mountHallView(box, { icons, label, onLock }) {
  box.innerHTML = `<div class="hall-field"></div>
    <button type="button" class="hall-btn hall-lock"></button>
    <div class="hall-zoom">
      <button type="button" class="hall-btn" data-z="in" aria-label="${label('Приблизить')}">${icons.plus}</button>
      <button type="button" class="hall-btn" data-z="out" aria-label="${label('Отдалить')}">${icons.minus}</button>
      <button type="button" class="hall-btn" data-z="fit" aria-label="${label('Весь зал')}">${icons.fit}</button>
    </div>`;
  const field = box.querySelector('.hall-field');
  const lockBtn = box.querySelector('.hall-lock');
  let area = null, scene = '', low = 1, high = 6, start = 1, home = { x: 0, y: 0, s: 1 }, moved = false;
  const v = { x: 0, y: 0, s: 1 };
  let lock = readLock();

  const put = () => { field.style.transform = `translate(${v.x}px, ${v.y}px) scale(${v.s})`; };
  /// Не уходить за край: меньше окна — по центру, больше — в пределах поля.
  const clamp = () => {
    const W = box.clientWidth, H = box.clientHeight;
    const fit = (p, size, view) => (size * v.s <= view ? (view - size * v.s) / 2 : Math.min(8, Math.max(view - size * v.s - 8, p)));
    v.x = fit(v.x, area.w, W); v.y = fit(v.y, area.h, H);
  };
  const place = () => {
    const W = box.clientWidth, H = box.clientHeight;
    if (!area || !W || !H) return;
    const pad = 8, byW = (W - pad * 2) / area.w, byH = (H - pad * 2) / area.h;
    let whole = Math.min(byW, byH);
    start = Math.min(1.25, Math.max(MIN_FIT, whole));
    // Планшет и компьютер: весь зал сразу, справа — место под кнопки.
    if (W >= WHOLE_FROM) start = whole = Math.max(0.05, Math.min(MAX_WHOLE, (W - pad * 2 - 62) / area.w, byH));
    low = Math.min(start, whole); high = Math.max(6, start * 4);
    home = { x: area.w * start <= W ? (W - area.w * start) / 2 : pad, y: area.h * start <= H ? (H - area.h * start) / 2 : pad, s: start };
    const kept = lock.on && lock.views[scene];
    if (kept) {
      v.s = Math.min(high, Math.max(0.05, kept[2] * Math.min(W / kept[3], H / kept[4])));
      v.x = W / 2 - (kept[0] - area.l) * v.s; v.y = H / 2 - (kept[1] - area.t) * v.s;
    } else if (!moved) Object.assign(v, home);
    if (!kept) clamp();
    put();
  };
  const zoom = (k, cx = box.clientWidth / 2, cy = box.clientHeight / 2) => {
    const next = Math.min(high, Math.max(low, v.s * k));
    v.x = cx - (cx - v.x) / v.s * next; v.y = cy - (cy - v.y) / v.s * next; v.s = next;
    moved = true; clamp(); put();
  };
  const paintLock = () => {
    lockBtn.innerHTML = lock.on ? icons.lock : icons.unlock;
    lockBtn.setAttribute('aria-label', label(lock.on ? 'Открепить схему' : 'Закрепить схему'));
    lockBtn.classList.toggle('on', lock.on);
    box.classList.toggle('locked', lock.on);
  };
  lockBtn.onclick = () => {
    lock = readLock();
    lock.on = !lock.on;
    if (lock.on) lock.views = { ...lock.views, [scene]: [(box.clientWidth / 2 - v.x) / v.s + area.l, (box.clientHeight / 2 - v.y) / v.s + area.t, v.s, box.clientWidth, box.clientHeight] };
    saveLock(lock); paintLock();
    if (!lock.on) { moved = true; if (v.s < low) Object.assign(v, home); clamp(); put(); }
    onLock(lock.on);
  };
  box.querySelector('.hall-zoom').onclick = (e) => {
    const b = e.target.closest('[data-z]');
    if (!b) return;
    if (b.dataset.z === 'fit') { moved = false; Object.assign(v, home); clamp(); put(); } else zoom(b.dataset.z === 'in' ? 1.5 : 1 / 1.5);
  };

  // Палец двигает, два пальца приближают. Сдвинули — это не нажатие на стол.
  const fingers = new Map();
  let dragged = false;
  const mid = () => { const p = [...fingers.values()], r = box.getBoundingClientRect(); return { x: p.reduce((a, q) => a + q.x, 0) / p.length - r.left, y: p.reduce((a, q) => a + q.y, 0) / p.length - r.top, d: p.length > 1 ? Math.hypot(p[0].x - p[1].x, p[0].y - p[1].y) : 0 }; };
  box.addEventListener('pointerdown', (e) => {
    if (lock.on || e.target.closest('.hall-btn')) return;
    if (!fingers.size) dragged = false;
    fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  });
  box.addEventListener('pointermove', (e) => {
    if (!fingers.has(e.pointerId)) return;
    const was = mid(), at = fingers.get(e.pointerId);
    if (!dragged && fingers.size === 1 && Math.hypot(e.clientX - at.x, e.clientY - at.y) < 6) return;
    if (!dragged) { dragged = true; for (const id of fingers.keys()) { try { box.setPointerCapture(id); } catch (_) { /* палец уже снят */ } } }
    fingers.set(e.pointerId, { x: e.clientX, y: e.clientY });
    const now = mid();
    v.x += now.x - was.x; v.y += now.y - was.y; moved = true;
    if (was.d > 8 && now.d > 8) zoom(now.d / was.d, now.x, now.y); else { clamp(); put(); }
  });
  const up = (e) => { fingers.delete(e.pointerId); };
  box.addEventListener('pointerup', up); box.addEventListener('pointercancel', up);
  box.addEventListener('click', (e) => { if (dragged) { e.stopPropagation(); e.preventDefault(); dragged = false; } }, true);
  box.addEventListener('wheel', (e) => {
    if (lock.on) return;
    e.preventDefault();
    const r = box.getBoundingClientRect();
    zoom(Math.exp(-e.deltaY / 320), e.clientX - r.left, e.clientY - r.top);
  }, { passive: false });
  const watch = new ResizeObserver(() => { if (area) { if (moved && !lock.on) { clamp(); put(); } else place(); } });
  watch.observe(box);
  paintLock();

  return {
    field,
    setArea(a, name) {
      const same = area && scene === name && moved;
      const old = area;
      area = a;
      field.style.width = `${a.w}px`; field.style.height = `${a.h}px`;
      if (scene !== name) { scene = name; moved = false; }
      // Обновился стол — вид гостя на месте: сдвигаем поле, а не схему.
      if (same && old) { v.x += (a.l - old.l) * v.s; v.y += (a.t - old.t) * v.s; clamp(); put(); } else place();
    },
    stop: () => watch.disconnect(),
  };
}
