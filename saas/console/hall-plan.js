// Схема зала в кабинете — та же, что рисует касса: мраморный пол, стены с
// латунной нитью, столы со стульями, стойка и угловой диван. Для «Переноса
// данных»: предпросмотр схемы с фото и «Скачать» картинкой (PNG, PDF).
// Мебель и пол — hall-art.js (копия файла веб-версии гостя), места столов —
// как в lib/utils/hall_layout.dart: доли x/y — от холста 1000 × 640 минус
// плитка, плитка 104.
import { FIX_TITLES, captionOf, hallDefsSvg, hallDoorLines, hallFixtureBox, hallFixtureOf, hallFixtureSvg, hallFloorId, hallFloorSvg, hallLabelRect, hallPatches, hallRim, hallRoomContours, hallShortName, hallTableSvg, hallTopRect } from './hall-art.js';

const GEO = { bw: 1000, bh: 640, cw: 2496, ch: 2080, tile: 104 };
const stoneUrl = (tile) => `/hall/${hallFloorId(tile)}-light.webp`;
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const r1 = (v) => Math.round(v * 10) / 10;

/// Светлая тема кассы: схему чаще всего печатают на белом листе.
const CSS = `.hall-plan{--ha-floor:#FAF7F2;--ha-wall:#FFFDF8;--ha-walledge:#A68C6A;--ha-poolon:0;--ha-textidle:#3A2A1A;--ha-idle:#E2C594;--ha-idlelow:#CBA76F;--ha-wood:#7A5230;--ha-woodlow:#54351B;--ha-picked:#3B2D21;--ha-pickedlow:#231910;--ha-brass:#A87A38;--ha-glow:#FFB95E;--ha-glowon:0;--ha-lamp:#fff;--ha-lampon:.4;--ha-shade:#735230;--ha-dim:.2}
.hall-plan .ha-glow,.hall-plan .ha-pool,.hall-plan .ha-ring{display:none}.hall-plan .ha-edge{fill:#AD9873}.hall-plan .ha-top{fill:url(#hpIdle)}.hall-plan .ha-rim{fill:none;stroke:#A87A38;stroke-width:1.1;opacity:.7}
.hall-plan .ha-seat{fill:#B08D62}.hall-plan .ha-shade{fill:url(#hpShade)}.hall-plan .ha-shine{fill:url(#hpShine)}.hall-plan .ha-dim{fill:#000;fill-opacity:.22}.hall-plan .ha-sofa{fill:#E6D0AC}.hall-plan .ha-back{fill:#B99A6C}
.hall-plan .ha-seam{fill:none;stroke:rgba(0,0,0,.16);stroke-width:.7}.hall-plan .ha-shelf{fill:#000;fill-opacity:.12}.hall-plan .ha-line{fill:none;stroke:#A87A38;stroke-width:1.6}
.hall-plan .hw path{fill:none;stroke-linejoin:round;stroke-linecap:round}.hall-plan .e{stroke:#A68C6A;stroke-width:13}.hall-plan .b{stroke:#FFFDF8;stroke-width:10.6}.hall-plan .n{stroke:#A87A38;stroke-width:1.7}
.hall-plan text{font-family:Onest,Arial,sans-serif;text-anchor:middle;dominant-baseline:middle;fill:#3A2A1A}.hall-plan .t{font-weight:700;letter-spacing:-.02em}.hall-plan .s{font-size:12.5px;font-weight:600;fill:#6D5A43}.hall-plan .l{font-size:17px;font-weight:600;fill:#6D5A43}`;

export function hallTileGeom(t) {
  const n = t.shape === 'long' || t.shape === 'oval' ? 2 : t.shape === 'bar' ? 3 : 1, T = GEO.tile;
  const s = t.shape === 'corner' ? { w: T * 2, h: T * 2 } : n === 1 ? { w: T, h: T } : (t.rotation % 2 ? { w: T, h: T * n } : { w: T * n, h: T });
  return { left: Math.min(Math.max(0, t.x * (GEO.bw - s.w)), GEO.cw - s.w), top: Math.min(Math.max(0, t.y * (GEO.bh - s.h)), GEO.ch - s.h), ...s };
}

const seatsWord = (n) => `${n} мест${n % 10 === 1 && n % 100 !== 11 ? 'о' : n % 10 >= 2 && n % 10 <= 4 && (n % 100 < 12 || n % 100 > 14) ? 'а' : ''}`;

/// Схема зоны: { name, tables: [{ name, seats, shape, rotation, x, y }],
/// walls: [{ points: [x, y, …], closed }], labels: [{ text, x, y }] } — у двери
/// и лестницы ещё kind, shape, angle, mirror, w, len. tile — пол заведения
/// (venueProfile.hallFloor), stone — картинка пола, если она уже внутри.
export function hallPlanSvg(z, tile = '', stone = stoneUrl(tile)) {
  const geoms = z.tables.map(hallTileGeom);
  const fixes = z.labels.map((l) => ({ ...l, fix: hallFixtureOf(l) })).filter((l) => l.fix).map((l) => ({ ...l, box: hallFixtureBox(l.fix) }));
  const texts = [...z.labels.filter((l) => !hallFixtureOf(l)), ...fixes.filter((l) => l.text !== FIX_TITLES[l.fix.kind]).map((l) => { const c = captionOf(l.fix); return { text: l.text, x: l.x + c.dx, y: l.y + c.dy, anchor: c.anchor }; })];
  const fix = (kind) => fixes.filter((l) => l.fix.kind === kind).map((l) => hallFixtureSvg(l.fix, l.x, l.y)).join('');
  const walls = z.walls.map((w) => ({ pts: Array.from({ length: Math.floor(w.points.length / 2) }, (_, i) => [w.points[i * 2], w.points[i * 2 + 1]]), closed: !!w.closed })).filter((w) => w.pts.length > 1);
  const rooms = hallRoomContours(walls, geoms, hallDoorLines(fixes)), patches = hallPatches(rooms, geoms);
  const xy = [...geoms.flatMap((g) => [[g.left, g.top], [g.left + g.w, g.top + g.h]]), ...walls.flatMap((w) => w.pts), ...rooms.flat(), ...patches.flatMap((p) => [[p.l, p.t], [p.r, p.b]]),
    ...fixes.flatMap((l) => [[l.x + l.box.l, l.y + l.box.t], [l.x + l.box.r, l.y + l.box.b]]), ...texts.flatMap((l) => [[l.x - 60, l.y - 20], [l.x + 60, l.y + 20]])];
  if (!xy.length) return '';
  const xs = xy.map((p) => p[0]), ys = xy.map((p) => p[1]), pad = 26;
  const x0 = Math.floor(Math.min(...xs) - pad), y0 = Math.floor(Math.min(...ys) - pad), w = Math.ceil(Math.max(...xs) + pad - x0), h = Math.ceil(Math.max(...ys) + pad - y0);
  const d = (pts, closed) => `M${pts.map(([x, y]) => `${r1(x)} ${r1(y)}`).join(' L')}${closed ? ' Z' : ''}`;
  const pads = patches.map((p) => { const q = 30, dx = p.r - p.l - q * 2, dy = p.b - p.t - q * 2;
    return `M${r1(p.l + q)} ${r1(p.t)}h${r1(dx)}a${q} ${q} 0 0 1 ${q} ${q}v${r1(dy)}a${q} ${q} 0 0 1 ${-q} ${q}h${r1(-dx)}a${q} ${q} 0 0 1 ${-q} ${-q}v${r1(-dy)}a${q} ${q} 0 0 1 ${q} ${-q}z`; }).join('');
  const floor = rooms.map((p) => d(p, true)).join('') + pads;
  const line = (c) => `<path class="${c}" d="${walls.map((x) => d(x.pts, x.closed)).join('')}"/>`;
  const tables = z.tables.map((t, i) => {
    const g = geoms[i], kind = t.shape === 'rect' || !t.shape ? 'square' : t.shape, rot = (t.rotation || 0) % 4;
    const box = hallLabelRect(kind, rot, hallTopRect(kind, rot, g.w, g.h)), name = hallShortName(t.name);
    const cx = r1(g.left + box.x + box.w / 2), cy = g.top + box.y + box.h / 2;
    // Название не шире столешницы, под ним — места.
    const size = Math.min(name.length <= 3 ? 25 : 18, (box.w - 6) / Math.max(1, name.length * 0.58));
    return `${hallTableSvg({ kind, rot, w: g.w, h: g.h }, t.seats).replace('<svg class="ha"', `<svg x="${r1(g.left)}" y="${r1(g.top)}" width="${g.w}" height="${g.h}" overflow="visible"`)}
      <text class="t" x="${cx}" y="${r1(cy - 8)}" font-size="${r1(size)}">${esc(name)}</text><text class="s" x="${cx}" y="${r1(cy + 13)}">${seatsWord(t.seats)}</text>`;
  }).join('');
  // Краски — под своими именами: на той же странице может стоять и тёмная схема.
  const own = (s) => s.replace(/(url\(#|id=")ha(?=[A-Z])/g, '$1hp').replace(/href="hall\/[a-z]+-[a-z]+\.webp"/, `href="${stone}"`);
  return `<svg class="hall-plan" viewBox="${x0} ${y0} ${w} ${h}" role="img" aria-label="Схема зоны «${esc(z.name)}»"><style>${CSS}</style>
    ${own(hallDefsSvg({ l: x0, t: y0, w, h }))}${floor ? own(hallFloorSvg(floor, hallRim(rooms, walls, hallDoorLines(fixes)).map((x) => d(x.pts, x.closed)).join('') + pads, tile, true)) : ''}
    ${fix('stairs')}${walls.length ? `<g class="hw">${line('e')}${line('b')}${line('n')}</g>` : ''}${fix('door')}${tables}
    ${texts.map((l) => `<text class="l"${l.anchor && l.anchor !== 'middle' ? ` style="text-anchor:${l.anchor}"` : ''} x="${r1(l.x)}" y="${r1(l.y)}">${esc(l.text)}</text>`).join('')}</svg>`;
}

const stoneData = {};
/// Картинке внешние файлы не видны — камень вшиваем внутрь.
async function stoneInline(tile) {
  const url = stoneUrl(tile);
  if (!stoneData[url]) {
    const blob = await (await fetch(url)).blob();
    stoneData[url] = await new Promise((ok, bad) => { const f = new FileReader(); f.onload = () => ok(f.result); f.onerror = bad; f.readAsDataURL(blob); });
  }
  return stoneData[url];
}

/** Схема зоны на белом листе: название заведения и зоны, схема, столов и мест. */
export async function hallPicture(z, venue, tile = '', w = 2339, h = 1654) {
  const svg = hallPlanSvg(z, tile, await stoneInline(tile).catch(() => ''));
  if (!svg) throw new Error('в этой зоне нет ни столов, ни стен');
  const [, , vw, vh] = /viewBox="([^"]+)"/.exec(svg)[1].split(' ').map(Number);
  const pad = 90, top = 210, bottom = 90;
  const k = Math.min((w - pad * 2) / vw, (h - top - bottom) / vh, 2.4);
  const iw = Math.round(vw * k), ih = Math.round(vh * k);
  const url = URL.createObjectURL(new Blob([svg.replace('<svg ', `<svg xmlns="http://www.w3.org/2000/svg" width="${iw}" height="${ih}" `)], { type: 'image/svg+xml;charset=utf-8' }));
  try {
    const img = new Image();
    await new Promise((ok, bad) => { img.onload = ok; img.onerror = () => bad(new Error('браузер не нарисовал схему')); img.src = url; });
    await img.decode?.().catch(() => {});
    const canvas = document.createElement('canvas');
    canvas.width = w; canvas.height = h;
    const g = canvas.getContext('2d');
    g.fillStyle = '#fff'; g.fillRect(0, 0, w, h);
    g.fillStyle = '#1d1a16'; g.textBaseline = 'alphabetic';
    g.font = '600 58px Onest, Arial, sans-serif';
    g.fillText(venue, pad, 110, w - pad * 2);
    g.fillStyle = '#6d655a'; g.font = '34px Onest, Arial, sans-serif';
    const seats = z.tables.reduce((n, t) => n + t.seats, 0);
    g.fillText([z.name || 'Схема зала', `столов — ${z.tables.length}`, `мест — ${seats}`].join(', '), pad, 165, w - pad * 2);
    g.drawImage(img, Math.round((w - iw) / 2), top + Math.round((h - top - bottom - ih) / 2), iw, ih);
    return canvas;
  } finally { URL.revokeObjectURL(url); }
}
