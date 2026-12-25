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
  const inset = 4, arm = 146, deep = 37, b = inset + 9.5, d = deep - 11.5, span = (arm - deep - 6) / 2;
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
  const gr = Math.max(Math.max(top.w, top.h) * 0.5 + 46, corner ? 128 : 84);
  return `<svg class="ha" viewBox="0 0 ${w} ${h}" aria-hidden="true">
    <circle class="ha-glow" cx="${r1(gx)}" cy="${r1(gy)}" r="${r1(gr)}"/>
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
export const hallFloorSvg = (d) => `<path fill="var(--ha-floor)" d="${d}"/><path fill="url(#haStone)" d="${d}"/><path fill="url(#haLamp)" d="${d}"/>
  <clipPath id="haRoom"><path d="${d}"/></clipPath><g clip-path="url(#haRoom)"><path d="${d}" fill="none" stroke="var(--ha-shade)" stroke-opacity="var(--ha-dim)" stroke-width="46" filter="url(#haSoft)"/></g>`;

/// Где пол: контуры помещений внутри стен — см. lib/utils/hall_room.dart
/// (проёмы закрываем мысленно, снаружи заливаем; побеждает вариант, где под
/// полом больше столов). walls — [{ pts: [[x, y]…], closed }], tables —
/// [{ left, top, w, h }].
export function hallRoomContours(walls, tables = []) {
  const shown = walls.filter((w) => w.pts.length >= 2);
  if (!shown.length) return [];
  let best = [], most = -1;
  for (const reach of [3, 6, 10]) {
    for (const toWalls of [false, true]) {
      const c = trace(shown, gaps(shown, reach * 104, false).concat(toWalls ? gaps(shown, reach * 104, true) : []));
      if (!c.length) continue;
      const n = tables.filter((t) => inside(c, t)).length;
      if (n > most) { most = n; best = c; }
      if (most === tables.length) return best;
    }
    if (!tables.length) return best;
  }
  return best;
}
const inside = (loops, t) => {
  const x = t.left + t.w / 2, y = t.top + t.h / 2;
  let odd = false;
  for (const p of loops) for (let i = 0, j = p.length - 1; i < p.length; j = i++) {
    if ((p[i][1] > y) !== (p[j][1] > y) && x < (p[j][0] - p[i][0]) * (y - p[i][1]) / (p[j][1] - p[i][1]) + p[i][0]) odd = !odd;
  }
  return odd;
};

/// Площадки под столами вне стен (веранда): соседние — одной. { l, t, r, b }.
export function hallPatches(rooms, tables) {
  const out = tables.filter((t) => !inside(rooms, t)).map((t) => ({ l: t.left - 30, t: t.top - 30, r: t.left + t.w + 30, b: t.top + t.h + 30 }));
  for (let i = 0; i < out.length; i++) for (let j = i + 1; j < out.length; j++) {
    const a = out[i], c = out[j];
    if (a.l - 26 >= c.r || c.l >= a.r + 26 || a.t - 26 >= c.b || c.t >= a.b + 26) continue;
    out[i] = { l: Math.min(a.l, c.l), t: Math.min(a.t, c.t), r: Math.max(a.r, c.r), b: Math.max(a.b, c.b) };
    out.splice(j, 1); i = -1; break;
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
function gaps(walls, reach, toWalls) {
  const free = [];
  for (const w of walls) if (!w.closed) for (const e of [w.pts[0], w.pts[w.pts.length - 1]]) {
    if (!walls.some((o) => o !== w && segs(o).some((s) => dist(near(e, s), e) <= 10))) free.push([e, w]);
  }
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
function trace(walls, extra) {
  const c = 6, all = walls.flatMap((w) => w.pts);
  const xs = all.map((p) => p[0]), ys = all.map((p) => p[1]);
  const ox = Math.floor(Math.min(...xs) / c) - 2, oy = Math.floor(Math.min(...ys) / c) - 2;
  const w = Math.floor(Math.max(...xs) / c) + 3 - ox, h = Math.floor(Math.max(...ys) / c) + 3 - oy;
  const g = new Uint8Array(w * h);
  for (const [p, q] of walls.flatMap(segs).concat(extra)) {
    const n = Math.max(1, Math.ceil(dist(p, q) / 2));
    for (let i = 0; i <= n; i++) g[(Math.floor((p[1] + (q[1] - p[1]) * i / n) / c) - oy) * w + Math.floor((p[0] + (q[0] - p[0]) * i / n) / c) - ox] = 1;
  }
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
  if (!any) return [];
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
