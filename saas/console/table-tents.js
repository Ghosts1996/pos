// Тейбл-тенты (настольные «домики») с QR стола — кабинет · «Брендинг».
//
// Лист A4 складывается пополам поперёк: верхняя половина повёрнута на 180°,
// и с обеих сторон стола видно одно и то же — логотип, название заведения,
// номер стола и QR. В QR — та же ссылка, что печатает касса
// (TableQrScreen.linkFor): https://<код>.zalpos.ru/table/<стол>?k=<секрет>.
// Без секрета стола гость не займёт чек (правило tableKeyOk), поэтому
// ссылка берётся только из tableKeys.
//
// PDF собирается здесь же, без библиотек: каждая страница — картинка JPEG
// (холст 150 dpi), вставленная на лист A4. Ничего не уходит на сервер.

export const A4_MM = { w: 210, h: 297 };
const MM_TO_PT = 72 / 25.4;

/** Ссылка стола — как у кассы (TableQrScreen.linkFor в SaaS). */
export function tableTentUrl({ slug, tenantId }, tableId, key = '') {
  const host = slug || tenantId;
  const k = key ? `?k=${encodeURIComponent(key)}` : '';
  return `https://${host}.zalpos.ru/table/${encodeURIComponent(tableId)}${k}`;
}

/**
 * Столы для печати: по имени «как люди считают» (Стол 2 < Стол 10),
 * только с секретом (без него наклейка не откроет счёт), без дублей.
 */
export function tentTables(tables, keys) {
  const seen = new Set();
  const collator = new Intl.Collator('ru', { numeric: true, sensitivity: 'base' });
  const out = [];
  const missing = [];
  for (const t of tables) {
    if (!t || !t.id || seen.has(t.id)) continue;
    seen.add(t.id);
    const name = String(t.name || '').trim() || 'Стол';
    const key = keys[t.id] || '';
    if (!key) missing.push(name);
    else out.push({ id: t.id, name, key });
  }
  out.sort((a, b) => collator.compare(a.name, b.name));
  return { tables: out, missing };
}

/** Подпись стола крупно: «5» → «Стол 5», «Стол 5»/«VIP» — как есть. */
export function tentTitle(name) {
  const s = String(name || '').trim();
  return /^\d+[a-zа-я]?$/i.test(s) ? `Стол ${s}` : s || 'Стол';
}

function bytesOf(str) {
  const out = new Uint8Array(str.length);
  for (let i = 0; i < str.length; i++) out[i] = str.charCodeAt(i) & 0xff;
  return out;
}

/** Размер JPEG (ширина/высота) из маркера SOF — для словаря картинки PDF. */
export function jpegSize(bytes) {
  let i = 2;
  while (i + 9 < bytes.length) {
    if (bytes[i] !== 0xff) { i++; continue; }
    const m = bytes[i + 1];
    const len = (bytes[i + 2] << 8) | bytes[i + 3];
    if ((m >= 0xc0 && m <= 0xc3) || (m >= 0xc5 && m <= 0xc7) || (m >= 0xc9 && m <= 0xcb) || (m >= 0xcd && m <= 0xcf)) {
      return { h: (bytes[i + 5] << 8) | bytes[i + 6], w: (bytes[i + 7] << 8) | bytes[i + 8] };
    }
    i += 2 + len;
  }
  throw new Error('Это не JPEG');
}

/**
 * PDF: каждая страница — одна JPEG-картинка на весь лист.
 * @param {Uint8Array[]} jpegs
 * @param {{w:number,h:number}} pageMm
 * @param {string} title
 */
export function buildImagePdf(jpegs, pageMm = A4_MM, title = 'ZalPOS') {
  if (!jpegs.length) throw new Error('Нет страниц');
  const W = (pageMm.w * MM_TO_PT).toFixed(2);
  const H = (pageMm.h * MM_TO_PT).toFixed(2);
  const chunks = [];
  const offsets = [];
  let pos = 0;
  const push = (part) => {
    const b = typeof part === 'string' ? bytesOf(part) : part;
    chunks.push(b);
    pos += b.length;
  };
  const obj = (n, body) => {
    offsets[n] = pos;
    push(`${n} 0 obj\n`);
    for (const p of body) push(p);
    push('\nendobj\n');
  };
  // 1 — каталог, 2 — страницы, 3 — сведения; дальше по три объекта на страницу.
  const pageIds = jpegs.map((_, i) => 4 + i * 3);
  push('%PDF-1.4\n%\xe2\xe3\xcf\xd3\n');
  obj(1, ['<< /Type /Catalog /Pages 2 0 R >>']);
  obj(2, [`<< /Type /Pages /Count ${jpegs.length} /Kids [${pageIds.map((id) => `${id} 0 R`).join(' ')}] >>`]);
  // Название — только латиница и цифры (строка PDF без перекодировки).
  const safeTitle = String(title).replace(/[^\x20-\x7e]/g, '').replace(/[()\\]/g, '') || 'ZalPOS';
  obj(3, [`<< /Title (${safeTitle}) /Producer (ZalPOS) >>`]);
  jpegs.forEach((jpg, i) => {
    const page = pageIds[i];
    const { w, h } = jpegSize(jpg);
    const content = `q ${W} 0 0 ${H} 0 0 cm /Im0 Do Q`;
    obj(page, [`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${W} ${H}] /Resources << /XObject << /Im0 ${page + 2} 0 R >> >> /Contents ${page + 1} 0 R >>`]);
    obj(page + 1, [`<< /Length ${content.length} >>\nstream\n${content}\nendstream`]);
    obj(page + 2, [`<< /Type /XObject /Subtype /Image /Width ${w} /Height ${h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpg.length} >>\nstream\n`, jpg, '\nendstream']);
  });
  const total = 4 + jpegs.length * 3;
  const xref = pos;
  let table = `xref\n0 ${total}\n0000000000 65535 f \n`;
  for (let n = 1; n < total; n++) table += `${String(offsets[n]).padStart(10, '0')} 00000 n \n`;
  push(table);
  push(`trailer\n<< /Size ${total} /Root 1 0 R /Info 3 0 R >>\nstartxref\n${xref}\n%%EOF\n`);
  const out = new Uint8Array(pos);
  let o = 0;
  for (const c of chunks) { out.set(c, o); o += c.length; }
  return out;
}

// ---------- Рисование (только в браузере) ----------

function fitText(ctx, text, maxW, size, weight, family) {
  let s = size;
  ctx.font = `${weight} ${s}px ${family}`;
  while (s > 10 && ctx.measureText(text).width > maxW) {
    s -= 2;
    ctx.font = `${weight} ${s}px ${family}`;
  }
  return s;
}

/** Цвет для текста на белом: слишком светлый фирменный цвет — тёмно-серый. */
export function inkColor(hex) {
  const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || '').trim());
  if (!m) return '#1F1F1F';
  const n = parseInt(m[1], 16);
  const lin = (v) => { const c = v / 255; return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4; };
  const L = 0.2126 * lin((n >> 16) & 255) + 0.7152 * lin((n >> 8) & 255) + 0.0722 * lin(n & 255);
  // Контраст с белым ≥ 4.5 (WCAG AA) — иначе текст на бумаге не читается.
  return 1.05 / (L + 0.05) >= 4.5 ? `#${m[1]}` : '#1F1F1F';
}

/** Фирменный цвет, разбавленный белым: доля a от цвета (0…1). */
export function tintColor(hex, a) {
  const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || '').trim());
  const n = m ? parseInt(m[1], 16) : 0xB5652C;
  const mix = (v) => Math.round(255 - (255 - v) * a);
  const r = mix((n >> 16) & 255), g = mix((n >> 8) & 255), b = mix(n & 255);
  return `#${((1 << 24) | (r << 16) | (g << 8) | b).toString(16).slice(1).toUpperCase()}`;
}

/** Яркость цвета (WCAG) и контраст двух цветов. */
function lum(hex) {
  const m = /^#?([0-9a-f]{6})$/i.exec(String(hex || '').trim());
  const n = m ? parseInt(m[1], 16) : 0;
  const lin = (v) => { const c = v / 255; return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4; };
  return 0.2126 * lin((n >> 16) & 255) + 0.7152 * lin((n >> 8) & 255) + 0.0722 * lin(n & 255);
}
export function contrast(a, b) {
  const x = lum(a), y = lum(b);
  return (Math.max(x, y) + 0.05) / (Math.min(x, y) + 0.05);
}
const hex6 = (v) => (/^#?[0-9a-f]{6}$/i.test(String(v || '').trim()) ? `#${String(v).trim().replace('#', '').toUpperCase()}` : null);
/** Смесь двух цветов: t — доля второго. */
export function mixColor(a, b, t) {
  const p = (h) => { const n = parseInt(h.slice(1), 16); return [(n >> 16) & 255, (n >> 8) & 255, n & 255]; };
  const A = p(a), B = p(b);
  return `#${A.map((v, i) => Math.round(v + (B[i] - v) * t).toString(16).padStart(2, '0')).join('').toUpperCase()}`;
}

/**
 * Цвета домика — из брендинга заведения (как приложение гостя): фон, текст,
 * акцент (кнопки/основной). Нечитаемое сочетание поправляется: текст и акцент
 * на фоне ≥ 4.5:1 (акцент светлеет/темнеет, оттенок остаётся).
 */
export function tentTheme(b = {}) {
  const bg = hex6(b.backgroundColor) || '#FFFFFF';
  const dark = lum(bg) < 0.3;
  let text = hex6(b.textColor) || (dark ? '#F5F1EA' : '#151515');
  if (contrast(text, bg) < 4.5) text = dark ? '#FFFFFF' : '#151515';
  const cands = [b.buttonColor, b.primaryColor, b.secondaryColor].map(hex6).filter(Boolean);
  const brand = cands.find((c) => contrast(c, bg) >= 3) || cands[0] || null;
  let accent = brand;
  // Название и подписи — фирменным оттенком, но читаемо (≥ 4.5:1): тёмный
  // цвет на тёмном фоне подтягиваем к белому, светлый на светлом — к чёрному.
  if (accent && contrast(accent, bg) < 4.5) {
    let ok = null;
    for (let t = 0.1; t <= 0.9 && !ok; t += 0.05) {
      const c = mixColor(brand, dark ? '#FFFFFF' : '#000000', t);
      if (contrast(c, bg) >= 4.5) ok = c;
    }
    accent = ok;
  }
  accent = accent || text;
  // Подпись на белой подложке QR — тем же оттенком, но тёмным (≥ 4.5:1 на белом).
  let plateInk = '#1F1F1F';
  if (brand) {
    for (let t = 0; t <= 0.9; t += 0.05) {
      const c = mixColor(brand, '#000000', t);
      if (contrast(c, '#FFFFFF') >= 4.5) { plateInk = c; break; }
    }
  }
  return {
    plateInk,
    bg, text, accent, dark,
    muted: mixColor(text, bg, 0.3),
    frame: mixColor(bg, brand || accent, 0.6),
    frame2: mixColor(bg, brand || accent, 0.35),
    plateLine: mixColor('#FFFFFF', accent, 0.35),
  };
}

function roundRect(ctx, x, y, w, h, r) {
  ctx.beginPath();
  ctx.moveTo(x + r, y);
  ctx.arcTo(x + w, y, x + w, y + h, r);
  ctx.arcTo(x + w, y + h, x, y + h, r);
  ctx.arcTo(x, y + h, x, y, r);
  ctx.arcTo(x, y, x + w, y, r);
  ctx.closePath();
}

/** Перенос текста по словам: строки не шире maxW. */
function wrapLines(ctx, text, maxW) {
  const out = [];
  let line = '';
  for (const word of String(text).split(/\s+/).filter(Boolean)) {
    const test = line ? `${line} ${word}` : word;
    if (ctx.measureText(test).width > maxW && line) { out.push(line); line = word; } else line = test;
  }
  if (line) out.push(line);
  return out;
}

/** Крупно в одну строку; не влезает и шрифт уже мельче minSize — переносим (до 2 строк). */
function fitOrWrap(ctx, text, maxW, size, minSize, weight, family) {
  const one = fitText(ctx, text, maxW, size, weight, family);
  if (one >= minSize) return { size: one, lines: [text] };
  ctx.font = `${weight} ${minSize}px ${family}`;
  let lines = wrapLines(ctx, text, maxW);
  let s = minSize;
  if (lines.length > 2) lines = [lines[0], lines.slice(1).join(' ')];
  // Длинное слово само не переносится — уменьшаем, пока каждая строка не влезет.
  while (s > 10 && lines.some((l) => ctx.measureText(l).width > maxW)) { s -= 2; ctx.font = `${weight} ${s}px ${family}`; }
  return { size: s, lines };
}

const TENT_FONT = '"Onest", "Inter", "Segoe UI", Roboto, Arial, sans-serif';
export const TENT_HINT = 'Меню, заказ, вызов официанта и счёт — прямо в вашем телефоне';

/**
 * Половина домика: x0,y0 — левый верх, w×h — размер (в пикселях холста).
 * qr — матрица ZQR.matrix(url), logo — загруженная картинка или null.
 * Вид: светлая карточка с тонкой фирменной рамкой (поля ≥ 9 мм — принтер не обрежет),
 * слева — логотип в круге, название капителью, «Стол N» крупно и что умеет код; справа — QR на белой подложке с подписью.
 */
function drawHalf(ctx, { x0, y0, w, h, venue, title, qr, logo, theme }) {
  const f = TENT_FONT;
  const th = theme || tentTheme({});
  const accent = th.accent;
  const ink = th.accent;
  // Карточка.
  const m = Math.round(w * 0.045);
  const cx = x0 + m, cy = y0 + m, cw = w - m * 2, ch = h - m * 2;
  const rad = Math.round(w * 0.03);
  roundRect(ctx, cx, cy, cw, ch, rad);
  ctx.fillStyle = th.bg;
  ctx.fill();
  ctx.lineWidth = Math.max(2, Math.round(w * 0.0025));
  ctx.strokeStyle = th.frame;
  ctx.stroke();
  // Вторая тонкая рамка внутри — «как у меню».
  const m2 = Math.round(w * 0.012);
  roundRect(ctx, cx + m2, cy + m2, cw - m2 * 2, ch - m2 * 2, Math.max(4, rad - m2));
  ctx.lineWidth = Math.max(1, Math.round(w * 0.001));
  ctx.strokeStyle = th.frame2;
  ctx.stroke();

  const pad = Math.round(w * 0.055);
  // QR справа на белой подложке.
  const cardQ = Math.round(Math.min(cw * 0.42, ch * 0.80));
  const qx = cx + cw - pad - cardQ;
  const capH = Math.round(ch * 0.075);
  const qBoxH = cardQ + capH;
  const qy = cy + Math.round((ch - qBoxH) / 2);
  ctx.save();
  ctx.shadowColor = 'rgba(0,0,0,0.10)';
  ctx.shadowBlur = Math.round(w * 0.012);
  ctx.shadowOffsetY = Math.round(w * 0.003);
  roundRect(ctx, qx, qy, cardQ, qBoxH, Math.round(rad * 0.8));
  ctx.fillStyle = '#FFFFFF';
  ctx.fill();
  ctx.restore();
  roundRect(ctx, qx, qy, cardQ, qBoxH, Math.round(rad * 0.8));
  ctx.lineWidth = Math.max(1, Math.round(w * 0.0015));
  ctx.strokeStyle = th.plateLine;
  ctx.stroke();
  const n = qr.length;
  const cell = Math.floor(cardQ / (n + 6));
  const size = cell * n;
  const ox = qx + Math.round((cardQ - size) / 2);
  const oy = qy + Math.round((cardQ - size) / 2);
  ctx.fillStyle = '#000000';
  for (let r = 0; r < n; r++) {
    for (let c = 0; c < n; c++) if (qr[r][c]) ctx.fillRect(ox + c * cell, oy + r * cell, cell, cell);
  }
  ctx.textBaseline = 'middle';
  ctx.textAlign = 'center';
  ctx.fillStyle = th.plateInk || inkColor(th.accent); // подпись на белой подложке
  fitText(ctx, 'Сканируйте камерой', cardQ * 0.86, Math.round(ch * 0.042), 700, f);
  ctx.fillText('Сканируйте камерой', qx + cardQ / 2, qy + cardQ + capH * 0.32);
  ctx.textAlign = 'left';

  // Слева: сначала меряем блок, потом рисуем по центру по высоте.
  const lx = cx + pad;
  const leftW = qx - lx - pad;
  const items = [];
  // Шапка: логотип в круге (квадратный) или как есть (широкий) и название капителью.
  const up = String(venue || '').toUpperCase();
  let logoW = 0, logoH = 0, round = false;
  if (logo && logo.width && logo.height) {
    const ratio = logo.width / logo.height;
    round = ratio > 0.8 && ratio < 1.25;
    logoH = Math.round(ch * (round ? 0.16 : 0.1));
    logoW = round ? logoH : Math.min(Math.round(leftW * 0.5), Math.round(ratio * logoH));
    if (!round) logoH = Math.round(logoW / ratio);
  }
  const gapL = logoW ? Math.round(ch * 0.035) : 0;
  const nameW = round ? leftW - logoW - gapL : leftW;
  ctx.letterSpacing = `${Math.round(h * 0.005)}px`;
  const vn = fitOrWrap(ctx, up, nameW, Math.round(ch * 0.05), Math.round(ch * 0.034), 700, f);
  ctx.letterSpacing = '0px';
  const vs = vn.size;
  const vlh = Math.round(vs * 1.25);
  const vH = vn.lines.length * vlh;
  const drawName = (x, yTop) => {
    ctx.fillStyle = ink;
    ctx.font = `700 ${vs}px ${f}`;
    ctx.letterSpacing = `${Math.round(h * 0.005)}px`;
    vn.lines.forEach((ln, i) => ctx.fillText(ln, x, yTop + i * vlh + vlh / 2));
    ctx.letterSpacing = '0px';
  };
  const drawLogo = (x, y) => {
    if (round) {
      const r = logoH / 2;
      ctx.save();
      ctx.beginPath();
      ctx.arc(x + r, y + r, r, 0, Math.PI * 2);
      ctx.clip();
      const k = Math.max(logoH / logo.width, logoH / logo.height);
      ctx.drawImage(logo, x + r - (logo.width * k) / 2, y + r - (logo.height * k) / 2, logo.width * k, logo.height * k);
      ctx.restore();
      ctx.beginPath();
      ctx.arc(x + r, y + r, r + Math.max(2, w * 0.003), 0, Math.PI * 2);
      ctx.lineWidth = Math.max(2, Math.round(w * 0.0025));
      ctx.strokeStyle = th.frame;
      ctx.stroke();
    } else ctx.drawImage(logo, x, y, logoW, logoH);
  };
  if (round) {
    const rowH = Math.max(logoH, vH);
    items.push({ h: rowH, gap: Math.round(ch * 0.04), draw: (y) => {
      drawLogo(lx, y + (rowH - logoH) / 2);
      drawName(lx + logoW + gapL, y + (rowH - vH) / 2);
    } });
  } else {
    if (logoW) items.push({ h: logoH, gap: Math.round(ch * 0.035), draw: (y) => drawLogo(lx, y) });
    items.push({ h: vH, gap: Math.round(ch * 0.03), draw: (y) => drawName(lx, y) });
  }
  // Короткая черта.
  const ruleH = Math.max(3, Math.round(ch * 0.006));
  items.push({ h: ruleH, gap: Math.round(ch * 0.035), draw: (y) => {
    ctx.fillStyle = accent;
    ctx.fillRect(lx, y, Math.round(leftW * 0.22), ruleH);
  } });
  // «Стол N» крупно.
  const tt = fitOrWrap(ctx, title, leftW, Math.round(ch * 0.19), Math.round(ch * 0.12), 800, f);
  const ts = tt.size;
  const tlh = Math.round(ts * 1.08);
  items.push({ h: tt.lines.length * tlh, gap: Math.round(ch * 0.045), draw: (y) => {
    ctx.fillStyle = th.text;
    ctx.font = `800 ${ts}px ${f}`;
    tt.lines.forEach((ln, i) => ctx.fillText(ln, lx, y + i * tlh + tlh / 2));
  } });
  // Подсказка.
  const hs = Math.round(ch * 0.045);
  ctx.font = `500 ${hs}px ${f}`;
  const lines = wrapLines(ctx, TENT_HINT, leftW);
  const lh = Math.round(hs * 1.3);
  items.push({ h: lines.length * lh, gap: 0, draw: (y) => {
    ctx.fillStyle = th.muted;
    ctx.font = `500 ${hs}px ${f}`;
    lines.forEach((ln, i) => ctx.fillText(ln, lx, y + i * lh + lh / 2));
  } });
  const total = items.reduce((a, it) => a + it.h + it.gap, 0);
  let y = cy + Math.max(pad, Math.round((ch - total) / 2));
  ctx.textBaseline = 'middle';
  for (const it of items) { it.draw(y); y += it.h + it.gap; }
}

/**
 * Рисует один лист A4 (домик) на холсте и отдаёт JPEG-байты.
 * @param {{venue:string, table:{name:string,url:string}, qr:boolean[][], logo:?CanvasImageSource, accent?:string, theme?:object, dpi?:number}} o
 */
export async function renderTentPage(o) {
  const dpi = o.dpi || 150;
  const W = Math.round((A4_MM.w / 25.4) * dpi);
  const H = Math.round((A4_MM.h / 25.4) * dpi);
  const canvas = document.createElement('canvas');
  canvas.width = W;
  canvas.height = H;
  const ctx = canvas.getContext('2d');
  ctx.fillStyle = '#FFFFFF';
  ctx.fillRect(0, 0, W, H);
  const half = Math.round(H / 2);
  const opts = {
    w: W, h: half, venue: o.venue, title: tentTitle(o.table.name), qr: o.qr, logo: o.logo, theme: o.theme || tentTheme({ primaryColor: o.accent }),
  };
  // Нижняя половина — как есть, верхняя — повёрнута (читается с другой стороны стола).
  drawHalf(ctx, { ...opts, x0: 0, y0: half });
  ctx.save();
  ctx.translate(W, half);
  ctx.rotate(Math.PI);
  drawHalf(ctx, { ...opts, x0: 0, y0: 0 });
  ctx.restore();
  // Линия сгиба пунктиром — светлая, чтобы не бросалась в глаза.
  ctx.strokeStyle = '#D6D6D6';
  ctx.lineWidth = Math.max(1, Math.round(dpi / 100));
  ctx.setLineDash([Math.round(dpi / 10), Math.round(dpi / 12)]);
  ctx.beginPath();
  ctx.moveTo(0, half);
  ctx.lineTo(W, half);
  ctx.stroke();
  const blob = await new Promise((res) => canvas.toBlob(res, 'image/jpeg', 0.92));
  if (!blob) throw new Error('Браузер не смог нарисовать страницу');
  return new Uint8Array(await blob.arrayBuffer());
}
