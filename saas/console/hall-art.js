/// Мебель зала для гостя: те же столы со стульями, стойка с табуретами и
/// угловой диван, что на кассе (lib/widgets/hall_table_art.dart — правите
/// одно, правьте другое; сверяет test/hall_art_parity_test.dart). Цвета — из
/// брендинга заведения: их задают переменные --ha-* в app.css.

const MARGIN = 15;
const r1 = (v) => Math.round(v * 10) / 10;

/// Где на плитке столешница: { x, y, w, h }.
export function hallTopRect(kind, rot, w, h) {
  if (kind === 'bar') {
    const deep = 56, edge = 9;
    if (rot === 1) return { x: w - edge - deep, y: edge, w: deep, h: h - edge * 2 };
    if (rot === 2) return { x: edge, y: h - edge - deep, w: w - edge * 2, h: deep };
    if (rot === 3) return { x: edge, y: edge, w: deep, h: h - edge * 2 };
    return { x: edge, y: edge, w: w - edge * 2, h: deep };
  }
  if (kind === 'corner') {
    const back = 42, side = 78;
    const left = rot === 0 || rot === 1, up = rot === 1 || rot === 2;
    return { x: left ? back : w - back - side, y: up ? back : h - back - side, w: side, h: side };
  }
  return { x: MARGIN, y: MARGIN, w: w - MARGIN * 2, h: h - MARGIN * 2 };
}

/// Сколько стульев у каждой стороны: верх, низ, лево, право.
export function hallSeatSides(seats, w, h, round = false) {
  const n = Math.max(0, seats);
  const long = Math.max(w, h), short = Math.min(w, h);
  if (long < short * 1.3) {
    const c = [0, 0, 0, 0];
    for (let i = 0; i < Math.min(n, 12); i++) c[i % 4]++;
    return c;
  }
  const cap = Math.max(1, Math.floor((round ? long - short * 0.7 : long) / 27));
  let ends = n > cap * 2 ? Math.min(2, n - cap * 2) : n % 2;
  if (n === 1) ends = 0;
  const rest = Math.min(cap * 2, n - ends);
  const a = Math.ceil(rest / 2), b = rest - a, e1 = ends > 0 ? 1 : 0, e2 = ends > 1 ? 1 : 0;
  return w >= h ? [a, b, e2, e1] : [e2, e1, a, b];
}

/// Места: { x, y, a — куда смотрит спинка (0 — вверх), l — ширина, stool }.
export function hallSeats(kind, rot, seats, w, h) {
  const top = hallTopRect(kind, rot, w, h);
  const out = [];
  const n0 = Math.max(0, seats);
  if (kind === 'corner') return out;
  const right = top.x + top.w, bottom = top.y + top.h, cx = top.x + top.w / 2, cy = top.y + top.h / 2;
  if (kind === 'bar') {
    const wide = rot % 2 === 0;
    const len = (wide ? top.w : top.h) - 14;
    const n = Math.min(Math.max(1, n0), Math.max(1, Math.floor(len / 26)));
    const across = [bottom + 17, top.x - 17, top.y - 17, right + 17][rot];
    for (let i = 0; i < n; i++) {
      const along = (wide ? top.x : top.y) + 7 + len * (i + 0.5) / n;
      out.push({ x: wide ? along : across, y: wide ? across : along, a: 0, l: 18, stool: true });
    }
    return out;
  }
  if (kind === 'circle') {
    const n = Math.min(n0, 12), r = top.w / 2;
    for (let i = 0; i < n; i++) {
      const a = Math.PI * 2 * i / n;
      out.push({ x: cx + Math.sin(a) * r, y: cy - Math.cos(a) * r, a, l: n > 8 ? 17 : n > 6 ? 21 : 27 });
    }
    return out;
  }
  const oval = kind === 'oval';
  const sides = hallSeatSides(n0, top.w, top.h, oval);
  const line = (count, a, across, from, to) => {
    const horizontal = a === 0 || a === Math.PI;
    const trim = oval && horizontal === (top.w >= top.h) ? Math.min(top.w, top.h) * 0.32 : 4;
    const len = to - from - trim * 2;
    for (let i = 0; i < count; i++) {
      const p = from + trim + len * (i + 0.5) / count;
      out.push({ x: horizontal ? p : across, y: horizontal ? across : p, a, l: Math.min(29, len / count - 5) });
    }
  };
  line(sides[0], 0, top.y, top.x, right);
  line(sides[1], Math.PI, bottom, top.x, right);
  line(sides[2], -Math.PI / 2, top.x, top.y, bottom);
  line(sides[3], Math.PI / 2, right, top.y, bottom);
  return out;
}

const rect = (cls, x, y, w, h, rx) => `<rect class="${cls}" x="${r1(x)}" y="${r1(y)}" width="${r1(w)}" height="${r1(h)}" rx="${rx}"/>`;

/// Мягкий стул: сиденье уходит под стол, спинка снаружи.
const chairSvg = (s) => `<g transform="translate(${r1(s.x)} ${r1(s.y)})${s.a ? ` rotate(${r1(s.a * 180 / Math.PI)})` : ''}">
  ${rect('ha-seat', -s.l / 2 + 1.5, -10.5, s.l - 3, 22.5, 6.5)}${rect('ha-shade', -s.l / 2 + 1.5, -10.5, s.l - 3, 22.5, 6.5)}
  ${rect('ha-seat', -s.l / 2, -14, s.l, 6.5, 3.4)}${rect('ha-dim', -s.l / 2, -14, s.l, 6.5, 3.4)}</g>`;
const stoolSvg = (s) => `<circle class="ha-seat" cx="${r1(s.x)}" cy="${r1(s.y)}" r="10"/><circle class="ha-dim" cx="${r1(s.x)}" cy="${r1(s.y)}" r="10"/>
  <circle class="ha-seat" cx="${r1(s.x)}" cy="${r1(s.y)}" r="7.8"/><circle class="ha-shine" cx="${r1(s.x)}" cy="${r1(s.y)}" r="7.8"/>`;

/// Стойка: со стороны бармена рабочая полка пониже, отделена латунью.
const SHELF = 14;
function counterSvg(rot, t) {
  const r = t.x + t.w, b = t.y + t.h, x = [0, r - SHELF, 0, t.x + SHELF][rot], y = [t.y + SHELF, 0, b - SHELF, 0][rot];
  const shelf = [`M${t.x + 16} ${t.y + 1.4}H${r - 16}Q${r - 4} ${t.y + 2} ${r - 2} ${y}H${t.x + 2}Q${t.x + 4} ${t.y + 2} ${t.x + 16} ${t.y + 1.4}`,
    `M${r - 1.4} ${t.y + 16}V${b - 16}Q${r - 2} ${b - 4} ${x} ${b - 2}V${t.y + 2}Q${r - 2} ${t.y + 4} ${r - 1.4} ${t.y + 16}`,
    `M${t.x + 16} ${b - 1.4}H${r - 16}Q${r - 4} ${b - 2} ${r - 2} ${y}H${t.x + 2}Q${t.x + 4} ${b - 2} ${t.x + 16} ${b - 1.4}`,
    `M${t.x + 1.4} ${t.y + 16}V${b - 16}Q${t.x + 2} ${b - 4} ${x} ${b - 2}V${t.y + 2}Q${t.x + 2} ${t.y + 4} ${t.x + 1.4} ${t.y + 16}`][rot];
  return `<path class="ha-shelf" d="${shelf}z"/><path class="ha-line" d="${rot % 2 ? `M${x} ${t.y + 5}V${b - 5}` : `M${t.x + 5} ${y}H${r - 5}`}"/>`;
}

/// Угловой диван: спинка по внешнему краю и пухлые подушки. Рисуем сгибом
/// влево-вверх, остальные повороты — отражением.
function sofaSvg(rot, w, h) {
  const left = rot === 0 || rot === 1, up = rot === 1 || rot === 2;
  const inset = 4, arm = 122, deep = 32, b = inset + 9.5, d = deep - 11.5, span = (arm - deep - 6) / 2;
  const q = [[b, b, d, d]];
  for (let i = 0; i < 2; i++) q.push([inset + deep + 1 + span * i, b, span - 2.2, d], [b, inset + deep + 1 + span * i, d, span - 2.2]);
  return `<g transform="translate(${left ? 0 : w} ${up ? 0 : h}) scale(${left ? 1 : -1} ${up ? 1 : -1})">
    ${rect('ha-back', inset, inset, deep, arm, 13)}${rect('ha-back', inset, inset, arm, deep, 13)}
    ${q.map((c) => rect('ha-dim', c[0], c[1] + 1.2, c[2], c[3], 7.5) + rect('ha-sofa', ...c, 7.5) + rect('ha-shine', ...c, 7.5)
      + rect('ha-seam', c[0] + 2.6, c[1] + 2.6, c[2] - 5.2, c[3] - 5.2, 5)).join('')}</g>`;
}

/// Стол целиком (svg в размер плитки): состояние — классом у обёртки.
export function hallTableSvg({ kind, rot, w, h }, seats) {
  const top = hallTopRect(kind, rot, w, h);
  const short = Math.min(top.w, top.h);
  const rx = kind === 'circle' || kind === 'oval' ? short / 2 : kind === 'bar' ? 20 : 24;
  const cx = top.x + top.w / 2, cy = top.y + top.h / 2, corner = kind === 'corner';
  const gx = corner ? cx + (w / 2 - cx) * 0.35 : cx, gy = corner ? cy + (h / 2 - cy) * 0.35 : cy;
  const gr = corner ? 124 : Math.max(short * 0.5 + 46, 84), far = corner ? gr : Math.max(gr, Math.max(top.w, top.h) * 0.5 + 58);
  return `<svg class="ha" viewBox="0 0 ${w} ${h}" aria-hidden="true">
    <ellipse class="ha-glow" cx="${r1(gx)}" cy="${r1(gy)}" rx="${r1(top.w > top.h ? far : gr)}" ry="${r1(top.h > top.w ? far : gr)}"/>
    <g class="ha-low">${corner ? sofaSvg(rot, w, h) : ''}${hallSeats(kind, rot, seats, w, h).map((s) => (s.stool ? stoolSvg(s) : chairSvg(s))).join('')}</g>
    <g class="ha-low">${rect('ha-edge', top.x, top.y, top.w, top.h, rx)}${rect('ha-top', top.x + 1.4, top.y + 0.6, top.w - 2.8, top.h - 2.8, rx - 1.4)}</g>
    ${kind === 'bar' ? counterSvg(rot, top) : ''}
    ${rect('ha-rim', top.x + 4.2, top.y + 4.2, top.w - 8.4, top.h - 8.4, Math.max(0, rx - 4.2))}
    ${rect('ha-ring', top.x + 3.5, top.y + 3.5, top.w - 7, top.h - 7, Math.max(0, rx - 3.5))}
  </svg>`;
}

/// Куда встают подписи: у стойки — мимо полки бармена.
export function hallLabelRect(kind, rot, top) {
  const m = kind === 'bar' ? [[7, 16, 7, 4], [3, 7, 16, 7], [7, 4, 7, 16], [16, 7, 3, 7]][rot] : kind === 'circle' ? [12, 12, 12, 12] : [5, 7, 5, 7];
  return { x: top.x + m[0], y: top.y + m[1], w: top.w - m[0] - m[2], h: top.h - m[1] - m[3] };
}

/// Общие краски карты: камень пола, блики, свет. Один раз на схему. box —
/// рамка пола; картинки — те же, что у кассы (assets/hall/).
export function hallDefsSvg(box) {
  const stone = (getComputedStyle(document.documentElement).getPropertyValue('--ha-stone') || '').trim() === 'light' ? 'light' : 'dark';
  const stops = (id, name) => `<linearGradient id="${id}" x1="0" y1="0" x2="0" y2="1"><stop offset="0" style="stop-color:var(--ha-${name})"/><stop offset="1" style="stop-color:var(--ha-${name}low)"/></linearGradient>`;
  return `<defs>${stops('haWood', 'wood')}${stops('haIdle', 'idle')}${stops('haPicked', 'picked')}
    <pattern id="haStone" x="${box.l}" y="${box.t}" width="1180" height="1180" patternUnits="userSpaceOnUse"><image href="hall/stone-${stone}.webp" width="1180" height="1180"/></pattern>
    <linearGradient id="haShade" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".10"/><stop offset="1" stop-color="#000" stop-opacity=".18"/></linearGradient>
    <radialGradient id="haShine" cx=".4" cy=".35" r=".75"><stop offset="0" stop-color="#fff" stop-opacity=".18"/><stop offset="1" stop-color="#000" stop-opacity=".14"/></radialGradient>
    <radialGradient id="haGlow"><stop offset=".25" style="stop-color:var(--ha-glow);stop-opacity:var(--ha-glowon)"/><stop offset=".6" style="stop-color:var(--ha-glow);stop-opacity:.16"/><stop offset="1" style="stop-color:var(--ha-glow);stop-opacity:0"/></radialGradient>
    <radialGradient id="haLamp" gradientUnits="userSpaceOnUse" cx="${box.l + box.w * 0.46}" cy="${box.t + box.h * 0.36}" r="${Math.max(box.w, box.h) * 0.62}"><stop offset="0" style="stop-color:var(--ha-lamp);stop-opacity:var(--ha-lampon)"/><stop offset="1" style="stop-color:var(--ha-lamp);stop-opacity:0"/></radialGradient>
    <filter id="haSoft" x="-10%" y="-10%" width="120%" height="120%"><feGaussianBlur stdDeviation="13"/></filter></defs>`;
}

/// Пол по контуру d: камень, свет из середины, тень вдоль стен.
export const hallFloorSvg = (d, rim = '') => `${rim && `<path fill="none" stroke="var(--ha-brass)" stroke-opacity=".55" stroke-width="5" stroke-linejoin="round" d="${rim}"/>`}<path fill="var(--ha-floor)" d="${d}"/><path fill="url(#haStone)" d="${d}"/><path fill="url(#haLamp)" d="${d}"/>
  <clipPath id="haRoom"><path d="${d}"/></clipPath><g clip-path="url(#haRoom)"><path d="${d}" fill="none" stroke="var(--ha-shade)" stroke-opacity="var(--ha-dim)" stroke-width="46" filter="url(#haSoft)"/></g>`;

/// Где пол: контуры помещений внутри стен — см. lib/utils/hall_room.dart.
/// walls — [{ pts: [[x, y]…], closed }], tables — [{ left, top, w, h }].
let lastKey = '', lastRooms = [];
export function hallRoomContours(walls, tables = []) {
  const key = JSON.stringify([walls.map((w) => [w.pts, w.closed]), tables.map((t) => [t.left, t.top, t.w, t.h])]);
  if (key !== lastKey) { lastRooms = findRooms(walls, tables); lastKey = key; }
  return lastRooms;
}
function findRooms(walls, tables) {
  const shown = walls.filter((w) => w.pts.length >= 2);
  if (!shown.length) return [];
  let best = [], most = -1;
  for (const toWalls of [false, true]) {
    const c = trace(shown, gaps(shown, false).concat(toWalls ? gaps(shown, true) : []));
    if (!c.length) continue;
    const n = tables.filter((t) => inside(c, t)).length;
    if (n > most) { most = n; best = c; }
    if (most === tables.length) return best;
  }
  if (!tables.length) {
    if (best.length) return best;
    const hug = outline(shown, []);
    return hug.length && area(hug[0]) > boxArea(hug[0]) * 0.5 ? hug : best;
  }
  // Конец стены вдали от найденного пола — здание не дорисовано.
  const loose = ([x, y]) => ![[12, 0], [-12, 0], [0, 12], [0, -12], [9, 9], [-9, 9], [9, -9], [-9, -9]].some(([dx, dy]) => inside(best, { left: x + dx, top: y + dy, w: 0, h: 0 }));
  if (!freeEnds(shown).some(([e]) => loose(e))) return best;
  const whole = outline(shown, tables);
  return whole.length ? whole : best;
}
const area = (p) => Math.abs(p.reduce((s, a, i) => { const b = p[(i + 1) % p.length]; return s + a[0] * b[1] - b[0] * a[1]; }, 0)) / 2;
const boxArea = (p) => { const x = p.map((o) => o[0]), y = p.map((o) => o[1]); return (Math.max(...x) - Math.min(...x)) * (Math.max(...y) - Math.min(...y)); };
const inside = (loops, t) => {
  const x = t.left + t.w / 2, y = t.top + t.h / 2;
  let odd = false;
  for (const p of loops) for (let i = 0, j = p.length - 1; i < p.length; j = i++) {
    if ((p[i][1] > y) !== (p[j][1] > y) && x < (p[j][0] - p[i][0]) * (y - p[i][1]) / (p[j][1] - p[i][1]) + p[i][0]) odd = !odd;
  }
  return odd;
};

/// Площадки под столами вне стен (веранда): соседние — одной. Стен нет вовсе —
/// общий пол под столами рядом, у дальней группы — свой. { l, t, r, b }.
export function hallPatches(rooms, tables) {
  const pad = rooms.length ? 30 : 32, reach = rooms.length ? 26 : 220;
  const out = tables.filter((t) => !inside(rooms, t)).map((t) => ({ l: t.left - pad, t: t.top - pad, r: t.left + t.w + pad, b: t.top + t.h + pad }));
  for (let i = 0; i < out.length; i++) for (let j = i + 1; j < out.length; j++) {
    const a = out[i], c = out[j];
    if (a.l - reach >= c.r || c.l >= a.r + reach || a.t - reach >= c.b || c.t >= a.b + reach) continue;
    out[i] = { l: Math.min(a.l, c.l), t: Math.min(a.t, c.t), r: Math.max(a.r, c.r), b: Math.max(a.b, c.b) };
    out.splice(j, 1); i = -1; break;
  }
  return out;
}
/// Где у пола латунная кромка (hallFloorRim): открытые стороны шире проёма.
/// Ломаные [{ pts, closed }]; площадки обводятся целиком.
export function hallRim(rooms, walls) {
  const all = walls.flatMap(segs), out = [];
  for (const loop of rooms) {
    const pts = loop.flatMap((a, i) => {
      const b = loop[(i + 1) % loop.length], n = Math.max(1, Math.ceil(dist(a, b) / C));
      return Array.from({ length: n }, (_, k) => [a[0] + (b[0] - a[0]) * k / n, a[1] + (b[1] - a[1]) * k / n]);
    });
    const open = pts.map((p) => !all.some((s) => dist(near(p, s), p) <= 14)), from = open.indexOf(false);
    if (from < 0) { out.push({ pts: loop, closed: true }); continue; }
    let run = [];
    for (let i = 1; i <= pts.length; i++) {
      const k = (from + i) % pts.length;
      if (open[k]) { run.push(pts[k]); continue; }
      if (run.length * C > 208) out.push({ pts: run, closed: false });
      run = [];
    }
  }
  return out;
}
const segs = (w) => { const s = []; for (let i = 0; i + 1 < w.pts.length; i++) s.push([w.pts[i], w.pts[i + 1]]); if (w.closed) s.push([w.pts[w.pts.length - 1], w.pts[0]]); return s; };
const dist = (p, q) => Math.hypot(p[0] - q[0], p[1] - q[1]);
const near = (p, [a, b]) => {
  const dx = b[0] - a[0], dy = b[1] - a[1], len2 = dx * dx + dy * dy;
  const t = len2 ? Math.max(0, Math.min(1, ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / len2)) : 0;
  return [a[0] + dx * t, a[1] + dy * t];
};
const freeEnds = (walls) => walls.filter((w) => !w.closed).flatMap((w) => [w.pts[0], w.pts[w.pts.length - 1]]
  .filter((e) => !walls.some((o) => o !== w && segs(o).some((s) => dist(near(e, s), e) <= 10))).map((e) => [e, w]));
function gaps(walls, toWalls) {
  const free = freeEnds(walls), reach = 312;
  const out = [];
  free.forEach(([e, w], i) => {
    let best = null, d = reach + 0.01;
    const take = (p) => { const x = dist(p, e); if (x > 0.5 && x < d) { d = x; best = p; } };
    if (toWalls) walls.forEach((o) => { if (o !== w) segs(o).forEach((s) => take(near(e, s))); });
    else free.forEach((f, j) => { if (j !== i) take(f[0]); });
    if (best) out.push([e, best]);
  });
  return out;
}
const C = 6;
/// Сетка клеток: 0 — не знаем, 1 — стена, 2 — улица, 3 — пол.
function makeGrid(pts) {
  const xs = pts.map((p) => p[0]), ys = pts.map((p) => p[1]);
  const ox = Math.floor(Math.min(...xs) / C) - 2, oy = Math.floor(Math.min(...ys) / C) - 2;
  const w = Math.floor(Math.max(...xs) / C) + 3 - ox, h = Math.floor(Math.max(...ys) / C) + 3 - oy, g = new Uint8Array(w * h);
  const X = (v) => Math.floor(v / C) - ox, Y = (v) => Math.floor(v / C) - oy;
  return { ox, oy, w, h, g,
    line([p, q], v) { const n = Math.max(1, Math.ceil(dist(p, q) / 2)); for (let i = 0; i <= n; i++) g[Y(p[1] + (q[1] - p[1]) * i / n) * w + X(p[0] + (q[0] - p[0]) * i / n)] = v; },
    box([l, t, r, b], v) { for (let j = Y(t); j <= Y(b); j++) for (let i = X(l); i <= X(r); i++) g[j * w + i] = v; } };
}

/// Зал, нарисованный не до конца: пол — всё, что между стенами и столами по
/// горизонтали и по вертикали (hall_room.dart, _outline).
function outline(walls, tables) {
  const pts = walls.flatMap((w) => w.pts), xs = pts.map((p) => p[0]), ys = pts.map((p) => p[1]);
  const L = Math.min(...xs), T = Math.min(...ys), R = Math.max(...xs), B = Math.max(...ys);
  const spots = tables.map((t) => {
    const r = t.left + t.w, b = t.top + t.h, cx = t.left + t.w / 2, cy = t.top + t.h / 2, m = 16;
    return cx >= L && cx < R && cy >= T && cy < B
      ? [Math.max(L, t.left - m), Math.max(T, t.top - m), Math.min(R, r + m), Math.min(B, b + m)] : [t.left - m, t.top - m, r + m, b + m];
  });
  const grid = makeGrid(pts.concat(spots.flatMap(([l, t, r, b]) => [[l, t], [r, b]]))), { g, w, h } = grid;
  const all = walls.flatMap(segs);
  all.forEach((s) => grid.line(s, 3)); spots.forEach((s) => grid.box(s, 3));
  const lone = (e, me) => !all.some((s) => s !== me && dist(near(e, s), e) <= 10);
  all.forEach((p, i) => all.slice(i + 1).forEach((q) => {
    for (const [a, a2] of [p, [p[1], p[0]]]) for (const [c, c2] of [q, [q[1], q[0]]]) {
      if (dist(a, c) > 10) continue;
      const x = [a[0], a2[0], c[0], c2[0]], y = [a[1], a2[1], c[1], c2[1]];
      const box = [Math.min(...x), Math.min(...y), Math.max(...x), Math.max(...y)];
      if (Math.max(box[2] - box[0], box[3] - box[1]) <= 416 && lone(a2, p) && lone(c2, q)) grid.box(box, 3);
    }
  }));
  const span = (from, step, n) => {
    let a = -1, z = -1, changed = false;
    for (let k = 0; k < n; k++) if (g[from + step * k] === 3) { if (a < 0) a = k; z = k; }
    for (let k = a + 1; a >= 0 && k < z; k++) if (g[from + step * k] !== 3) { g[from + step * k] = 3; changed = true; }
    return changed;
  };
  for (let more = true; more;) {
    more = false;
    for (let y = 0; y < h; y++) if (span(y * w, 1, w)) more = true;
    for (let x = 0; x < w; x++) if (span(x, w, h)) more = true;
  }
  // Стены кончаются почти вровень — край пола ровный, без ступенек.
  const level = (lines, n, at) => {
    let a = n, z = -1;
    const edges = [];
    for (let i = 0; i < lines; i++) {
      let p = -1, q = -1;
      for (let k = 0; k < n; k++) if (g[at(i, k)] === 3) { if (p < 0) p = k; q = k; }
      if (p >= 0) { edges.push([i, p, q]); a = Math.min(a, p); z = Math.max(z, q); }
    }
    for (const [i, p, q] of edges) {
      if (p - a <= 5) for (let k = a; k < p; k++) g[at(i, k)] = 3;
      if (z - q <= 5) for (let k = q + 1; k <= z; k++) g[at(i, k)] = 3;
    }
  };
  level(w, h, (x, y) => y * w + x);
  level(h, w, (y, x) => y * w + x);
  fillCorners(grid, all);
  const out = contours(grid);
  return out.length === 1 ? out : [];
}

/// Пустой угол, который стеной не отгорожен, — пол есть и там
/// (hall_room.dart, _fillCorners).
function fillCorners({ g, w, h, ox, oy }, all) {
  let l = w, t = h, r = -1, b = -1;
  g.forEach((v, i) => { if (v === 3) { const x = i % w, y = (i - x) / w; l = Math.min(l, x); r = Math.max(r, x); t = Math.min(t, y); b = Math.max(b, y); } });
  if (r < 0) return;
  const walled = (x, y) => { const p = [(x + ox + 0.5) * C, (y + oy + 0.5) * C]; return all.some((s) => dist(near(p, s), p) <= C * 2); };
  const seen = new Uint8Array(w * h);
  for (let y0 = t; y0 <= b; y0++) for (let x0 = l; x0 <= r; x0++) {
    const from = y0 * w + x0;
    if (g[from] === 3 || seen[from]) continue;
    const part = [from]; seen[from] = 1;
    let edge = 0, held = 0;
    for (let k = 0; k < part.length; k++) {
      const x = part[k] % w, y = (part[k] - x) / w;
      for (const [nx, ny] of [[x + 1, y], [x - 1, y], [x, y + 1], [x, y - 1]]) {
        if (nx < l || ny < t || nx > r || ny > b) continue;
        const n = ny * w + nx;
        if (g[n] === 3) { edge++; if (walled(nx, ny)) held++; } else if (!seen[n]) { seen[n] = 1; part.push(n); }
      }
    }
    if (held * 2 >= edge || part.length > (r - l + 1) * (b - t + 1) * 0.4) continue;
    for (const n of part) g[n] = 3;
  }
}

function trace(walls, extra) {
  const c = C, grid = makeGrid(walls.flatMap((w) => w.pts)), { g, w, h } = grid;
  walls.flatMap(segs).concat(extra).forEach((s) => grid.line(s, 1));
  const stack = [0]; g[0] = 2;
  while (stack.length) {
    const i = stack.pop(), x = i % w, y = (i - x) / w;
    for (const [nx, ny] of [[x + 1, y], [x - 1, y], [x, y + 1], [x, y - 1]]) {
      if (nx < 0 || ny < 0 || nx >= w || ny >= h || g[ny * w + nx]) continue;
      g[ny * w + nx] = 2; stack.push(ny * w + nx);
    }
  }
  // Замкнутые места по одному: меньше клетки стола — колонна или щель.
  let any = false;
  for (let i = 0; i < g.length; i++) {
    if (g[i]) continue;
    const part = [i]; g[i] = 3;
    for (let k = 0; k < part.length; k++) for (const n of [part[k] + 1, part[k] - 1, part[k] + w, part[k] - w]) if (!g[n]) { g[n] = 3; part.push(n); }
    if (part.length * c * c < 104 * 104) part.forEach((n) => { g[n] = 4; }); else any = true;
  }
  return any ? contours(grid) : [];
}

function contours({ g, w, h, ox, oy }) {
  const c = C;
  const floor = (x, y) => {
    if (x < 0 || y < 0 || x >= w || y >= h) return false;
    if (g[y * w + x] !== 1) return g[y * w + x] === 3;
    for (let dy = -1; dy <= 1; dy++) for (let dx = -1; dx <= 1; dx++) {
      const nx = x + dx, ny = y + dy;
      if (nx >= 0 && ny >= 0 && nx < w && ny < h && g[ny * w + nx] === 3) return true;
    }
    return false;
  };
  const vw = w + 1, next = new Map();
  const edge = (x0, y0, x1, y1) => { const k = y0 * vw + x0; if (!next.has(k)) next.set(k, []); next.get(k).push(y1 * vw + x1); };
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    if (!floor(x, y)) continue;
    if (!floor(x, y - 1)) edge(x, y, x + 1, y);
    if (!floor(x + 1, y)) edge(x + 1, y, x + 1, y + 1);
    if (!floor(x, y + 1)) edge(x + 1, y + 1, x, y + 1);
    if (!floor(x - 1, y)) edge(x, y + 1, x, y);
  }
  const out = [];
  while (next.size) {
    const start = next.keys().next().value, loop = [];
    let at = start;
    do { loop.push(at); const to = next.get(at), n = to.pop(); if (!to.length) next.delete(at); at = n; } while (at !== start);
    const X = (v) => v % vw, Y = (v) => Math.floor(v / vw), pts = [];
    loop.forEach((q, i) => {
      const p = loop[(i - 1 + loop.length) % loop.length], n = loop[(i + 1) % loop.length];
      if ((X(q) - X(p)) * (Y(n) - Y(q)) !== (Y(q) - Y(p)) * (X(n) - X(q))) pts.push([(X(q) + ox) * c, (Y(q) + oy) * c]);
    });
    if (pts.length >= 3) out.push(pts);
  }
  return out;
}

/// «Стол 4» → «4»: на схеме номер крупно. Свои названия — как есть.
export function hallShortName(name) {
  const m = /^\s*стол\s*№?\s*(\S{1,4})\s*$/i.exec(String(name || ''));
  return m ? m[1] : String(name || '').trim();
}
