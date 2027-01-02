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
    <ellipse class="ha-pool" cx="${r1(cx)}" cy="${r1(cy)}" rx="${r1(top.w / 2 + 40)}" ry="${r1(top.h / 2 + 40)}"/>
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

/// Полы на выбор — те же номера, что kHallFloors у кассы; первый — обычный.
export const HALL_FLOORS = ['stone', 'fans', 'pattern', 'cubes', 'deco', 'petals'];
export const hallFloorId = (id) => (HALL_FLOORS.includes(id) ? id : HALL_FLOORS[0]);

/// Общие краски карты: камень пола, блики, свет. Один раз на схему. box —
/// рамка пола; картинки — те же, что у кассы (assets/hall/).
export function hallDefsSvg(box, tile = '') {
  const theme = stoneIsLight() ? 'light' : 'dark';
  const stops = (id, name) => `<linearGradient id="${id}" x1="0" y1="0" x2="0" y2="1"><stop offset="0" style="stop-color:var(--ha-${name})"/><stop offset="1" style="stop-color:var(--ha-${name}low)"/></linearGradient>`;
  return `<defs>${stops('haWood', 'busy')}${stops('haIdle', 'idle')}${stops('haPicked', 'picked')}
    <pattern id="haStone" x="${box.l}" y="${box.t}" width="1180" height="1180" patternUnits="userSpaceOnUse"><image href="hall/${hallFloorId(tile)}-${theme}.webp" width="1180" height="1180"/></pattern>
    <linearGradient id="haShade" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".10"/><stop offset="1" stop-color="#000" stop-opacity=".18"/></linearGradient>
    <radialGradient id="haShine" cx=".4" cy=".35" r=".75"><stop offset="0" stop-color="#fff" stop-opacity=".18"/><stop offset="1" stop-color="#000" stop-opacity=".14"/></radialGradient>
    <radialGradient id="haGlow"><stop offset=".25" style="stop-color:var(--ha-glow);stop-opacity:var(--ha-glowon)"/><stop offset=".6" style="stop-color:var(--ha-glow);stop-opacity:.24"/><stop offset="1" style="stop-color:var(--ha-glow);stop-opacity:0"/></radialGradient>
    <radialGradient id="haPool"><stop offset=".45" style="stop-color:var(--ha-glow);stop-opacity:var(--ha-poolon)"/><stop offset="1" style="stop-color:var(--ha-glow);stop-opacity:0"/></radialGradient>
    <radialGradient id="haLamp" gradientUnits="userSpaceOnUse" cx="${box.l + box.w * 0.46}" cy="${box.t + box.h * 0.36}" r="${Math.max(box.w, box.h) * 0.62}"><stop offset="0" style="stop-color:var(--ha-lamp);stop-opacity:var(--ha-lampon)"/><stop offset="1" style="stop-color:var(--ha-lamp);stop-opacity:0"/></radialGradient>
    <filter id="haSoft" x="-10%" y="-10%" width="120%" height="120%"><feGaussianBlur stdDeviation="13"/></filter></defs>`;
}

/// Фриз у пола с рисунком: полоса гладкого камня и две латунные нити вдоль
/// стен. Слои от стены: докуда и латунь ли — kHallFrieze в hall_floor.dart.
const HALL_FRIEZE = [[46, true], [44.4, false], [38.2, true], [37.4, false]];
const stoneIsLight = () => (getComputedStyle(document.documentElement).getPropertyValue('--ha-stone') || '').trim() === 'light';
function friezeSvg(d, light) {
  const [dim, lit, stone] = light ? ['#B08C56', '#DCC08D', '#EFE7DA'] : ['#7C5D32', '#E6C38A', '#17130F'];
  return `<linearGradient id="haFrieze" x1="0" y1="0" x2="1" y2="1">${[dim, lit, dim, dim, lit, dim].map((c, i) => `<stop offset="${i / 5}" stop-color="${c}"/>`).join('')}</linearGradient>`
    + HALL_FRIEZE.map(([w, metal]) => `<path d="${d}" fill="none" stroke="${metal ? 'url(#haFrieze)' : stone}" stroke-width="${w * 2}"/>`).join('');
}

/// Пол по контуру d: камень, фриз, свет из середины, тень вдоль стен.
export const hallFloorSvg = (d, rim = '', tile = '', light = stoneIsLight()) => `${rim && `<path fill="none" stroke="var(--ha-brass)" stroke-opacity=".55" stroke-width="5" stroke-linejoin="round" d="${rim}"/>`}<path fill="var(--ha-floor)" d="${d}"/><path fill="url(#haStone)" d="${d}"/>
  <clipPath id="haRoom"><path d="${d}"/></clipPath><g clip-path="url(#haRoom)">${hallFloorId(tile) === HALL_FLOORS[0] ? '' : friezeSvg(d, light)}<path fill="url(#haLamp)" d="${d}"/><path d="${d}" fill="none" stroke="var(--ha-shade)" stroke-opacity="var(--ha-dim)" stroke-width="46" filter="url(#haSoft)"/></g>`;

/// Где пол: контуры помещений внутри стен — см. lib/utils/hall_room.dart.
/// walls — [{ pts: [[x, y]…], closed }], tables — [{ left, top, w, h }].
let lastKey = '', lastRooms = [];
export function hallRoomContours(walls, tables = [], doors = []) {
  const key = JSON.stringify([doors, walls.map((w) => [w.pts, w.closed]), tables.map((t) => [t.left, t.top, t.w, t.h])]);
  if (key !== lastKey) { lastRooms = findRooms(walls, tables, doors); lastKey = key; }
  return lastRooms;
}
/// Двери и проёмы схемы — отрезками от края до края: [[x, y], [x, y]].
export const hallDoorLines = (fixes) => fixes.filter((l) => l.fix && l.fix.kind === 'door').map((l) => {
  const a = l.fix.angle * Math.PI / 180, h = l.fix.len / 2 + 10;
  return [[l.x - h * Math.cos(a), l.y - h * Math.sin(a)], [l.x + h * Math.cos(a), l.y + h * Math.sin(a)]];
});
function findRooms(walls, tables, doors) {
  const shown = walls.filter((w) => w.pts.length >= 2);
  if (!shown.length) return [];
  let best = [], most = -1;
  for (const toWalls of [false, true]) {
    const c = trace(shown, doors.concat(gaps(shown, false), toWalls ? gaps(shown, true) : []));
    if (!c.length) continue;
    const n = tables.filter((t) => inside(c, t)).length;
    if (n >= most) { most = n; best = c; } // поровну — где закрыто больше проёмов
  }
  if (tables.length && most === tables.length) return best;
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
export function hallRim(rooms, walls, doors = []) {
  const all = walls.flatMap(segs).concat(doors), out = [];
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
    line([p, q], v) { const n = Math.max(1, Math.ceil(dist(p, q) / 2)); for (let i = 0; i <= n; i++) { const x = X(p[0] + (q[0] - p[0]) * i / n), y = Y(p[1] + (q[1] - p[1]) * i / n); if (x > 0 && y > 0 && x < w - 1 && y < h - 1) g[y * w + x] = v; } }, // дверь бывает и вдали от стен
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
  extra.forEach((s) => grid.line(s, 5));
  walls.flatMap(segs).forEach((s) => grid.line(s, 1));
  const stack = [0]; g[0] = 2;
  while (stack.length) {
    const i = stack.pop(), x = i % w, y = (i - x) / w;
    for (const [nx, ny] of [[x + 1, y], [x - 1, y], [x, y + 1], [x, y - 1]]) {
      if (nx < 0 || ny < 0 || nx >= w || ny >= h || g[ny * w + nx]) continue;
      g[ny * w + nx] = 2; stack.push(ny * w + nx);
    }
  }
  // Замкнутые места по одному: меньше клетки стола — колонна или щель, с проёмом — ниша.
  let any = false;
  for (let i = 0; i < g.length; i++) {
    if (g[i]) continue;
    const part = [i]; let way = false; g[i] = 3;
    for (let k = 0; k < part.length; k++) for (const n of [part[k] + 1, part[k] - 1, part[k] + w, part[k] - w]) { if (g[n] === 5) way = true; if (!g[n]) { g[n] = 3; part.push(n); } }
    if (part.length * c * c < 104 * 104) part.forEach((n) => { g[n] = way ? 3 : 4; }); else any = true;
  }
  return any ? contours(grid) : [];
}

function contours({ g, w, h, ox, oy }) {
  const c = C;
  const floor = (x, y) => {
    if (x < 0 || y < 0 || x >= w || y >= h) return false;
    if (g[y * w + x] !== 1 && g[y * w + x] !== 5) return g[y * w + x] === 3;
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

// ---- Двери и лестницы (lib/models/hall_fixture.dart) ----
const FIX_SHAPES = { door: ['single', 'double', 'slide', 'arch'], stairs: ['path', 'spiral'] };
export const FIX_TITLES = { door: 'Дверь', stairs: 'Лестница' };
const FIX_PATH = [[0, 78], [0, -78]];
const fin = (x) => typeof x === 'number' && Number.isFinite(x);

/// Середина лестницы, нарисованной по линии: [x, y, x, y…] от её точки на схеме.
// Длиннее лестница не бывает (HallFixture.maxRun): сотни ступеней вешали бы страницу.
function fixLimited(path) {
  let left = 1800;
  for (let i = 0; i + 1 < path.length; i++) {
    const [a, b] = [path[i], path[i + 1]], d = Math.hypot(b[0] - a[0], b[1] - a[1]);
    if (d > left) return [...path.slice(0, i + 1), ...(left >= 4 ? [[a[0] + (b[0] - a[0]) * (left / d), a[1] + (b[1] - a[1]) * (left / d)]] : [])];
    left -= d;
  }
  return path;
}

function fixPath(raw) {
  if (!Array.isArray(raw)) return FIX_PATH;
  const out = [], lim = (v) => Math.min(2500, Math.max(-2500, v));
  for (let i = 0; i + 1 < raw.length && out.length < 40; i += 2) {
    if (!fin(raw[i]) || !fin(raw[i + 1])) return FIX_PATH;
    const p = [lim(raw[i]), lim(raw[i + 1])], q = out[out.length - 1];
    if (!q || Math.hypot(p[0] - q[0], p[1] - q[1]) >= 4) out.push(p);
  }
  return out.length < 2 ? FIX_PATH : fixLimited(out);
}

/// Поля подписи → рисунок; null — обычная надпись.
export function hallFixtureOf(v) {
  const kind = v && Object.hasOwn(FIX_SHAPES, String(v.kind)) ? v.kind : null;
  if (!kind) return null;
  const n = (x, min, max, or) => (fin(x) ? Math.min(max, Math.max(min, x)) : or);
  const door = kind === 'door', shape = FIX_SHAPES[kind].includes(v.shape) ? v.shape : FIX_SHAPES[kind][0];
  const max = door ? 312 : 624, min = door ? 52 : 78;
  const len = n(v.len, 40, max, door ? (shape === 'double' || shape === 'slide' ? 104 : 78) : 156);
  return { kind, shape, angle: ((n(v.angle, -360, 720, 0) % 360) + 360) % 360, mirror: v.mirror === true,
    w: door ? 13 : n(v.w, 52, 208, 78), len: Math.min(max, Math.max(min, len)), ...(shape === 'path' ? { path: fixPath(v.points) } : {}) };
}

/// Рисунок по частям вокруг середины: [{ role, pts, t, from, to }] — как HallFixture.parts.
export function hallFixtureParts(f) {
  const out = [], a = f.angle * Math.PI / 180, cos = Math.cos(a), sin = Math.sin(a), { len, w, shape } = f;
  const put = ([px, y]) => { const x = f.mirror ? -px : px; return [x * cos - y * sin, x * sin + y * cos]; };
  const add = (role, pts, { t = 0, from = [0, 0], to = [0, 0] } = {}) => out.push({ role, pts: pts.map(put), t, from: put(from), to: put(to) });
  const on = (q, deg) => [q * Math.cos(deg * Math.PI / 180), q * Math.sin(deg * Math.PI / 180)];
  const arc = (r, from, to, n) => Array.from({ length: n + 1 }, (_, i) => on(r, from + (to - from) * i / n));
  if (f.kind === 'door') {
    const h = len / 2;
    add('glow', [[-h, -6], [h, -6], [h + len * 0.2, -len * 0.7], [-h - len * 0.2, -len * 0.7]], { from: [0, -6], to: [0, -len * 0.7] });
    add('sill', [[-h, -8], [h, -8], [h, 8], [-h, 8]], { from: [0, -8], to: [0, 8] });
    add('inlay', [[-h, -5], [h, -5]]);
    add('inlay', [[-h, 5], [h, 5]]);
    const leaf = (dir, r) => {
      const hx = (2 - h) * dir, c = Math.cos(12 * Math.PI / 180), q = Math.sin(12 * Math.PI / 180);
      const at = (along, across) => [hx + (c * along + q * across) * dir, across * c - along * q];
      add('leaf', [at(0, -4), at(r, -4), at(r, 4), at(0, 4)], { from: at(0, -4), to: at(0, 4) });
      add('panel', [at(r * 0.10, 0), at(r * 0.40, 0)]);
      add('panel', [at(r * 0.48, 0), at(r * 0.76, 0)]);
      add('handle', [at(r * 0.82, -5.4), at(r * 0.93, -5.4)]);
      add('hinge', [at(1, 0)]);
    };
    if (shape === 'single') leaf(1, len - 4);
    if (shape === 'double') { leaf(1, h - 3); leaf(-1, h - 3); }
    if (shape === 'slide') {
      add('glass', [[-h, -6], [6, -6], [6, -0.5], [-h, -0.5]], { from: [-h, -6], to: [6, -0.5] });
      add('glass', [[-6, 0.5], [h, 0.5], [h, 6], [-6, 6]], { from: [-6, 0.5], to: [h, 6] });
      add('handle', [[-12, -7], [0, -7]]);
      add('handle', [[0, 7], [12, 7]]);
    }
    for (const x of [-h - 2, h + 2]) add('jamb', [[x - 4, -10], [x + 4, -10], [x + 4, 10], [x - 4, 10]], { from: [x, -10], to: [x, 10] });
    return out;
  }
  const rail = (raw) => { // борт лестницы — как стена зала
    const line = [];
    for (const p of raw) { const q = line[line.length - 1]; if (!q || Math.abs(p[0] - q[0]) + Math.abs(p[1] - q[1]) > 0.01) line.push(p); }
    add('rail', line);
  };
  const flight = (n, total, at, knots) => {
    for (let i = 0; i < n; i++) {
      const s0 = total * i / n, s1 = total * (i + 1) / n, t = n === 1 ? 1 : i / (n - 1), p = at(s0), q = at(s1);
      const inner = knots.filter((k) => k > s0 + 0.01 && k < s1 - 0.01).map(at);
      add('step', [p[0], p[2], ...inner.map((k) => k[2]), q[2], q[0], ...inner.map((k) => k[0]).reverse()], { t, from: p[1], to: q[1] });
      add('nose', [p[0], p[2]]);
    }
  };
  if (shape === 'spiral') {
    const r = len / 2, r0 = Math.max(7, r * 0.17), from = 105, sweep = 330, knots = [];
    for (let g = 5.5; g < sweep; g += 5.5) knots.push(g);
    add('base', [[0, 0], ...arc(r, from, from + sweep, 48)]);
    flight(15, sweep, (s) => [on(r0 * 0.7, from + s), on(r * 0.6, from + s), on(r, from + s)], knots);
    rail(arc(r, from, from + sweep, 48));
    add('pole', arc(r0, 0, 360, 24));
    return out;
  }
  const p = f.path, hw = w / 2, last = p.length - 1;
  const dist = (x, y) => Math.sqrt((x[0] - y[0]) * (x[0] - y[0]) + (x[1] - y[1]) * (x[1] - y[1]));
  const dir = (i) => { const d = Math.max(dist(p[i], p[i + 1]), 0.001); return [(p[i + 1][0] - p[i][0]) / d, (p[i + 1][1] - p[i][1]) / d]; };
  const pieces = [], knots = [];
  let cur = p[0], total = 0;
  for (let i = 0; i < last; i++) {
    const u = dir(i);
    let cut = 0, turn = 0;
    if (i + 1 < last) {
      const v = dir(i + 1);
      turn = Math.atan2(u[0] * v[1] - u[1] * v[0], u[0] * v[0] + u[1] * v[1]);
      if (Math.abs(turn) > 3) turn = turn < 0 ? -3 : 3;
      if (Math.abs(turn) > 0.03) {
        const room = Math.min(dist(p[i], p[i + 1]) * (i === 0 ? 0.95 : 0.5), dist(p[i + 1], p[i + 2]) * (i + 2 === last ? 0.95 : 0.5));
        cut = Math.min(hw * Math.tan(Math.abs(turn) / 2), room);
      }
    }
    const end = [p[i + 1][0] - u[0] * cut, p[i + 1][1] - u[1] * cut], size = dist(cur, end);
    pieces.push({ at: total, size, p: cur, u, r: 0, turn: 0 });
    total += size;
    cur = end;
    if (cut > 0) {
      const r = cut / Math.tan(Math.abs(turn) / 2), arcLen = r * Math.abs(turn), n = Math.max(1, Math.ceil(Math.abs(turn) / 0.2));
      pieces.push({ at: total, size: arcLen, p: end, u, r, turn });
      for (let k = 0; k <= n; k++) knots.push(total + arcLen * k / n);
      total += arcLen;
      const v = dir(i + 1);
      cur = [p[i + 1][0] + v[0] * cut, p[i + 1][1] + v[1] * cut];
    }
  }
  const at = (s) => {
    let q = pieces[0];
    for (const x of pieces) if (x.at <= s + 1e-9) q = x;
    const along = Math.min(s - q.at, q.size);
    let c = [q.p[0] + q.u[0] * along, q.p[1] + q.u[1] * along], u = q.u, left = hw, right = hw;
    if (q.r > 0) {
      const side = q.turn > 0 ? 1 : -1, g = along / q.r * side, o = [q.p[0] - q.u[1] * side * q.r, q.p[1] + q.u[0] * side * q.r];
      u = [q.u[0] * Math.cos(g) - q.u[1] * Math.sin(g), q.u[0] * Math.sin(g) + q.u[1] * Math.cos(g)];
      c = [o[0] + u[1] * side * q.r, o[1] - u[0] * side * q.r];
      if (side > 0) right = Math.min(hw, q.r); else left = Math.min(hw, q.r);
    }
    return [[c[0] + u[1] * left, c[1] - u[0] * left], c, [c[0] - u[1] * right, c[1] + u[0] * right]];
  };
  const edge = [at(0), ...knots.map(at), at(total)], left = edge.map((e) => e[0]), right = edge.map((e) => e[2]);
  add('base', [...left, ...[...right].reverse()]);
  flight(Math.min(110, Math.max(2, Math.round(total / 17))), total, at, knots);
  rail(left);
  rail(right);
  return out;
}

/// Рамка рисунка вокруг середины.
export function hallFixtureBox(f) {
  const pts = [[0, 0], ...hallFixtureParts(f).filter((p) => p.role !== 'glow').flatMap((p) => p.pts)], xs = pts.map((p) => p[0]), ys = pts.map((p) => p[1]);
  return { l: Math.min(...xs), t: Math.min(...ys), r: Math.max(...xs), b: Math.max(...ys) };
}

/// Где подпись рисунка: под ним, у двери в боковой стене — сбоку (captionAt).
export function captionOf(f) {
  const side = f.kind === 'door' ? Math.sin(f.angle * Math.PI / 180) : 0;
  return Math.abs(side) > 0.7 ? { dx: Math.sign(side) * 26, dy: 0, anchor: side > 0 ? 'start' : 'end' } : { dx: 0, dy: hallFixtureBox(f).b + 14, anchor: 'middle' };
}

/// Дверь или лестница картинкой, середина — в точке x, y (paintHallFixture).
let fixSeq = 0;
export function hallFixtureSvg(f, x, y) {
  const r = (v) => Math.round(v * 10) / 10, id = `haFix${(fixSeq = (fixSeq + 1) % 1e6)}`, defs = [];
  const d = (pts, close) => `M${pts.map(([a, b]) => `${r(a)} ${r(b)}`).join(' L')}${close ? 'Z' : ''}`;
  // Старые телефоны color-mix не знают: рядом, атрибутом, — цвет без оттенка.
  const plain = new Map(), base = (c) => plain.get(c) || c;
  const mix = (a, b, t) => { const c = `color-mix(in srgb, ${b} ${Math.round(t * 1000) / 10}%, ${a})`; plain.set(c, base(a)); return c; };
  const wood = 'var(--ha-wood)', low = 'var(--ha-woodlow)', brass = 'var(--ha-brass)', shine = mix(brass, '#fff', 0.55);
  const grad = (p, stops) => {
    const g = `${id}g${defs.length}`;
    defs.push(`<linearGradient id="${g}" gradientUnits="userSpaceOnUse" x1="${r(p.from[0])}" y1="${r(p.from[1])}" x2="${r(p.to[0])}" y2="${r(p.to[1])}">${stops.map(([o, c, a = 1]) => `<stop offset="${o}" stop-color="${base(c)}" stop-opacity="${a}" style="stop-color:${c}"/>`).join('')}</linearGradient>`);
    return `url(#${g})`;
  };
  const area = (p, fill, more = '') => `<path d="${d(p.pts, true)}" fill="${base(fill)}" style="fill:${fill}" ${more}/>`;
  const line = (p, w, c, more = '') => `<path d="${d(p.pts)}" fill="none" stroke="${base(c)}" style="stroke:${c}" stroke-width="${w}" stroke-linejoin="round" ${more}/>`;
  const dark = (p, w, alpha, dx, dy) => `<path d="${d(p.pts)}" fill="none" stroke="#000" stroke-opacity="${alpha}" stroke-width="${w}" stroke-linejoin="round" transform="translate(${dx} ${dy})"/>`;
  const under = (p, alpha, dx, dy) => `<path d="${d(p.pts, true)}" fill="#000" fill-opacity="${alpha}" stroke="#000" stroke-opacity="${alpha / 2}" stroke-width="4" stroke-linejoin="round" transform="translate(${dx} ${dy})"/>`;
  const knob = ([a, b], q) => `<circle cx="${r(a + 0.8)}" cy="${r(b + 1.6)}" r="${r(q)}" fill="#000" fill-opacity=".35"/><circle cx="${r(a)}" cy="${r(b)}" r="${r(q)}" fill="${base(mix(brass, '#000', 0.22))}" style="fill:${mix(brass, '#000', 0.22)}"/><circle cx="${r(a - q * 0.12)}" cy="${r(b - q * 0.14)}" r="${r(q * 0.76)}" fill="${base(brass)}" style="fill:${brass}"/><circle cx="${r(a - q * 0.3)}" cy="${r(b - q * 0.34)}" r="${r(q * 0.32)}" fill="${base(shine)}" style="fill:${shine}"/>`;
  const body = hallFixtureParts(f).map((p) => {
    switch (p.role) {
      case 'base': return under(p, 0.2, 3, 7) + under(p, 0.18, 2, 4);
      case 'step': { const c = mix(mix('var(--ha-idlelow)', 'var(--ha-floor)', 0.45), mix('var(--ha-idle)', 'var(--ha-idlelow)', 0.35), p.t); return area(p, grad(p, [[0, mix(c, '#fff', 0.06)], [0.55, c], [1, mix(c, '#000', 0.32)]])); }
      case 'nose': return line(p, 1.1, brass, 'stroke-opacity=".6"');
      case 'rail': return dark(p, 8, 0.24, 2, 4) + line(p, 9, 'var(--ha-walledge)', 'stroke-linecap="round"') + line(p, 7, 'var(--ha-wall)', 'stroke-linecap="round"') + line(p, 1.4, brass, 'stroke-linecap="round"');
      case 'pole': { const q = f.shape === 'spiral' ? Math.max(7, f.len / 2 * 0.17) : 7; return knob([0, 0], q) + `<circle r="${r(q * 0.62)}" fill="${base(mix(low, '#000', 0.2))}" style="fill:${mix(low, '#000', 0.2)}"/>` + knob([0, 0], q * 0.4); }
      case 'glow': return area(p, grad(p, [[0, 'var(--ha-glow)', 0.24], [0.45, 'var(--ha-glow)', 0.09], [1, 'var(--ha-glow)', 0]]), 'filter="url(#haSoft)"');
      case 'sill': { const c = mix('var(--ha-floor)', brass, 0.32); return area(p, 'var(--ha-floor)') + area(p, grad(p, [[0, mix(c, '#fff', 0.12)], [0.5, c], [1, mix(c, '#000', 0.22)]])); }
      case 'inlay': return line(p, 1, brass, 'stroke-opacity=".75"');
      case 'leaf': return under(p, 0.24, 3, 6) + area(p, grad(p, [[0, mix(wood, '#fff', 0.34)], [0.35, mix(wood, '#fff', 0.08)], [1, mix(low, '#000', 0.08)]])) + `<path d="${d(p.pts, true)}" fill="none" stroke="${base(mix(low, '#000', 0.35))}" style="stroke:${mix(low, '#000', 0.35)}" stroke-width=".9"/>`;
      case 'panel': return line(p, 2.4, '#000', 'stroke-opacity=".28" stroke-linecap="round"');
      case 'handle': return line(p, 3.6, mix(brass, '#000', 0.3), 'stroke-linecap="round"') + line(p, 2.4, brass, 'stroke-linecap="round"');
      case 'hinge': return knob(p.pts[0], 2.2);
      case 'glass': return under(p, 0.2, 2, 4) + area(p, grad(p, [[0, '#EAF4F6', 0.8], [0.5, '#BCD3D8', 0.4], [1, '#E4F0F2', 0.7]])) + `<path d="${d(p.pts, true)}" fill="none" stroke="${base(brass)}" style="stroke:${brass}" stroke-width="1.3"/>`;
      case 'jamb': return under(p, 0.2, 2, 4) + area(p, grad(p, [[0, mix(wood, '#fff', 0.26)], [0.5, wood], [1, low]])) + `<path d="${d(p.pts, true)}" fill="none" stroke="${base(brass)}" style="stroke:${brass}" stroke-opacity=".85" stroke-width="1.1"/>`;
      default: return '';
    }
  }).join('');
  return `<g class="hw-fix" transform="translate(${r(x)} ${r(y)})"><defs>${defs.join('')}</defs>${body}</g>`;
}
