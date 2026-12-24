// Штрихкод с фотографии (saas/console/barcode-photo.js): нарисованные коды с
// наклоном, размытием, тенью, шумом, вверх ногами и стоймя — читаются верно;
// на картинке без кода ничего не «находится».
import assert from 'node:assert/strict';
import { decodeBarcode } from '../saas/console/barcode-photo.js';

const L = ['0001101', '0011001', '0010011', '0111101', '0100011', '0110001', '0101111', '0111011', '0110111', '0001011'];
const P = ['LLLLLL', 'LLGLGG', 'LLGGLG', 'LLGGGL', 'LGLLGG', 'LGGLLG', 'LGGGLL', 'LGLGLG', 'LGLGGL', 'LGGLGL'];
const R = (d) => [...L[d]].map((b) => (b === '1' ? '0' : '1')).join('');
const G = (d) => [...R(d)].reverse().join('');
const check = (d) => { let s = 0; for (let i = d.length - 1, w = 3; i >= 0; i--, w = 4 - w) s += Number(d[i]) * w; return `${d}${(10 - (s % 10)) % 10}`; };
const bits = (code) => {
  const d = [...code].map(Number);
  if (code.length === 8) return `101${d.slice(0, 4).map((x) => L[x]).join('')}01010${d.slice(4).map(R).join('')}101`;
  return `101${d.slice(1, 7).map((x, i) => (P[d[0]][i] === 'L' ? L[x] : G(x))).join('')}01010${d.slice(7).map(R).join('')}101`;
};

let seed = 7;
const rnd = () => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed / 2147483648; };

/** Снимок: код с шириной модуля mod, повёрнут на deg, размыт, с тенью и шумом. */
function photo(code, { w = 1200, h = 900, mod = 4, deg = 0, blur = 0, noise = 0, shade = 0, contrast = 1 } = {}) {
  const b = bits(code);
  const a = (deg * Math.PI) / 180;
  const cos = Math.cos(a);
  const sin = Math.sin(a);
  const width = b.length * mod;
  const tall = width * 0.6;
  const out = new Uint8Array(w * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const dx = x - w / 2;
    const dy = y - h / 2;
    const v = -dx * sin + dy * cos;
    let light = 0;
    const n = blur ? 5 : 1;
    for (let k = 0; k < n; k++) {
      const u = dx * cos + dy * sin + (n > 1 ? (k / (n - 1) - 0.5) * blur * mod : 0) + width / 2;
      const inside = u >= 0 && u < width && Math.abs(v) < tall / 2;
      light += (inside && b[Math.floor(u / mod)] === '1' ? 1 - contrast * 0.86 : 0.92) / n;
    }
    const g = 255 * light * (1 - shade * (x / w)) + (rnd() - 0.5) * noise;
    out[y * w + x] = Math.max(0, Math.min(255, g));
  }
  return decodeBarcode(out, w, h);
}

const codes = [check('460700123456'), check('501155522233'), check('200000000001'), check('978594315012'), check('036000291452'.slice(0, 12)), check('4600012')];
let n = 0;
for (const code of codes) {
  for (const [name, o] of Object.entries({
    ровно: {}, 'мелкий': { mod: 2 }, 'крупный': { mod: 9 }, 'наклон 8°': { deg: 8 }, 'наклон −12°': { deg: -12 },
    'вверх ногами': { deg: 180 }, 'стоймя': { deg: 90 }, 'смазан': { blur: 0.9 }, 'тень': { shade: 0.6 }, 'шум': { noise: 40 },
    'бледный': { contrast: 0.45 }, 'всё сразу': { deg: 6, blur: 0.6, shade: 0.4, noise: 24, mod: 5 },
  })) {
    assert.equal(photo(code, o), code, `${code}: ${name}`);
    n++;
  }
}
// Без кода: чистый лист, шум, полосатая рубашка — пусто, а не случайные цифры.
const blank = new Uint8Array(1200 * 900).fill(200);
assert.equal(decodeBarcode(blank, 1200, 900), '');
for (let t = 0; t < 6; t++) {
  const w = 900;
  const h = 700;
  const img = new Uint8Array(w * h);
  const stripe = 3 + t * 2;
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) img[y * w + x] = t % 2 ? rnd() * 255 : (Math.floor(x / stripe) % 2 ? 30 : 220);
  assert.equal(decodeBarcode(img, w, h), '', `ложный код ${t}`);
}
console.log(`barcode-photo: ${n} снимков прочитаны, на картинках без кода — пусто`);
