// Зал в демо-кассе и анимациях инструкции: те же столы, стулья, диван и
// стойка, что рисует касса (hall-art.js — копия файла веб-версии гостя,
// сверяет saas-gateway/test.guide-scenes.mjs), на том же мраморном полу
// (hall/demo-hall.webp). Цвета и состояния — в guide.css (.gx-ha, .gx-ht).
import { hallDefsSvg, hallLabelRect, hallShortName, hallTableSvg, hallTopRect } from './hall-art.js';

// Расстановка демо-зала на поле 640 × 640: плитка стола — 104, как в кассе.
const GEO = {
  'Диван 8': { x: 28, y: 28, w: 208, h: 208, kind: 'corner', rot: 1 },
  'Стол 1': { x: 262, y: 40, w: 104, h: 104, kind: 'circle', rot: 0 },
  'Стол 2': { x: 376, y: 40, w: 104, h: 104, kind: 'circle', rot: 0 },
  'Бар': { x: 512, y: 128, w: 104, h: 312, kind: 'bar', rot: 1 },
  'Стол 3': { x: 306, y: 232, w: 104, h: 104, kind: 'square', rot: 0 },
  'Стол 4': { x: 80, y: 290, w: 104, h: 104, kind: 'square', rot: 0 },
  'Стол 5': { x: 290, y: 474, w: 208, h: 104, kind: 'long', rot: 0 },
  'Стол 9': { x: 430, y: 372, w: 104, h: 104, kind: 'square', rot: 0 },
  'Стол 6': { x: 34, y: 474, w: 208, h: 104, kind: 'long', rot: 0 },
};

/// Краски столов — один раз на страницу.
let ready = false;
function defs() {
  if (ready || typeof document === 'undefined' || !document.body) return;
  ready = true;
  const box = document.createElement('div');
  box.className = 'gx-ha gx-ha-defs';
  box.setAttribute('aria-hidden', 'true');
  const glow = (id, c) => `<radialGradient id="${id}"><stop offset=".2" stop-color="${c}" stop-opacity=".55"/><stop offset=".6" stop-color="${c}" stop-opacity=".18"/><stop offset="1" stop-color="${c}" stop-opacity="0"/></radialGradient>`;
  const all = hallDefsSvg({ l: 0, t: 0, w: 640, h: 640 });
  const from = all.indexOf('<pattern'), to = all.indexOf('</pattern>') + 10; // камень пола уже в картинке
  box.innerHTML = `<svg width="0" height="0">${(all.slice(0, from) + all.slice(to))
    .replace('</defs>', `${glow('gxAmber', '#F2A32B')}${glow('gxCall', '#F0553A')}${glow('gxRes', '#9C87DC')}${glow('gxReady', '#4CC48D')}${glow('gxOrder', '#5BB2EA')}</defs>`)}</svg>`;
  document.body.appendChild(box);
}

/// Стол на схеме. t — { n, s, st, lines: [строка, строка], left: 0…1 };
/// st: free, busy, warn (скоро уходят), alert (зовут или время вышло), ready
/// (блюдо готово), order (заказ гостя ждёт), res, sel.
export function hallTile(t, attr = '', wrap = '', at = null) {
  const g = GEO[t.n];
  if (!g) return '';
  const { x, y } = at || g;
  const top = hallLabelRect(g.kind, g.rot, hallTopRect(g.kind, g.rot, g.w, g.h));
  const left = Math.round(100 * Math.max(0.02, Math.min(1, t.left ?? 1)));
  const svg = hallTableSvg(g, t.s).replace('class="ha-ring"', `class="ha-ring" pathLength="100" style="--left:${left}"`);
  const short = hallShortName(t.n);
  return `<div class="gx-ht ${t.st}" style="left:${x}px;top:${y}px;width:${g.w}px;height:${g.h}px"${wrap}>${svg}
    <span class="gx-ht-l" style="left:${top.x}px;top:${top.y}px;width:${top.w}px;height:${top.h}px"${attr}><b${short.length > 3 ? ' class="long"' : ''}>${short}</b>${(t.lines || []).map((l) => `<small>${l}</small>`).join('')}</span></div>`;
}

/// Схема зала. attr(t) — атрибуты нажатия стола.
export function hallField(tables, attr = () => '', more = '') {
  defs();
  return `<div class="gx-field gx-ha"><span class="gx-field-t" style="left:518px;top:14px">Вход</span>${tables.map((t) => hallTile(t, attr(t))).join('')}${more}</div>`;
}

/// Стол в строке списка: сам стол со стульями, крупно.
export function hallFace(t) {
  defs();
  const g = GEO[t.n];
  const k = Math.min(94 / g.w, 88 / g.h);
  return `<span class="gx-face gx-ha"><span style="width:${g.w}px;height:${g.h}px;transform:translate(-50%,-50%) scale(${k.toFixed(3)})">${hallTile({ ...t, lines: (t.lines || []).slice(0, 1) }, '', '', { x: 0, y: 0 })}</span></span>`;
}
