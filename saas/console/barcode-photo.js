// Штрихкод с фотографии — прямо в браузере, снимок никуда не отправляется.
//
// Живую камеру странице запрещает заголовок сайта (Permissions-Policy), а
// обычный снимок камерой телефона — нет: `<input type="file" capture>`.
// Android и Mac читают код сами (BarcodeDetector: штрихкоды и «Честный
// знак»); где его нет (iPhone, Firefox) — свой разбор EAN-13, EAN-8 и UPC-A.

const L = ['0001101', '0011001', '0010011', '0111101', '0100011', '0110001', '0101111', '0111011', '0110111', '0001011'];
const PARITY = ['LLLLLL', 'LLGLGG', 'LLGGLG', 'LLGGGL', 'LGLLGG', 'LGGLLG', 'LGGGLL', 'LGLGLG', 'LGLGGL', 'LGGLGL'];
/** Ширины четырёх полос цифры (7 модулей): L — слева, G — та же наоборот, R совпадает с L по ширинам. */
const runs = (bits) => bits.match(/0+|1+/g).map((x) => x.length);
const L_RUNS = L.map(runs);
const G_RUNS = L_RUNS.map((r) => [...r].reverse());

const checkOk = (d) => {
  let sum = 0;
  for (let i = d.length - 2, w = 3; i >= 0; i--, w = 4 - w) sum += d[i] * w;
  return (10 - (sum % 10)) % 10 === d[d.length - 1];
};

/** Самая похожая цифра по ширинам четырёх полос; null — не похоже ни на одну. */
function digitOf(w, i, useG) {
  const total = w[i] + w[i + 1] + w[i + 2] + w[i + 3];
  if (!(total > 0)) return null;
  let best = null;
  for (const [table, set] of useG ? [[L_RUNS, 'L'], [G_RUNS, 'G']] : [[L_RUNS, 'L']]) {
    for (let d = 0; d < 10; d++) {
      let err = 0;
      for (let k = 0; k < 4; k++) err += Math.abs((w[i + k] * 7) / total - table[d][k]);
      if (err < 1.5 && (!best || err < best.err)) best = { d, set, err };
    }
  }
  return best && { ...best, total };
}

/** Код из полос одной строки: w — ширины, первая полоса — тёмная с номером s. */
function decodeAt(w, s, left) {
  const need = 3 + left * 4 + 5 + left * 4 + 3;
  if (s + need > w.length) return null;
  const mod = (w[s] + w[s + 1] + w[s + 2]) / 3;
  const near = (x, n = 1) => x > mod * (n - 0.6) && x < mod * (n + 0.75);
  if (!near(w[s]) || !near(w[s + 1]) || !near(w[s + 2])) return null;
  const digits = [];
  let sets = '';
  let i = s + 3;
  for (let k = 0; k < left; k++, i += 4) {
    const g = digitOf(w, i, left === 6);
    if (!g || g.total < mod * 4.6 || g.total > mod * 9.6) return null;
    digits.push(g.d);
    sets += g.set;
  }
  for (let k = 0; k < 5; k++, i++) if (!near(w[i])) return null;
  for (let k = 0; k < left; k++, i += 4) {
    const g = digitOf(w, i, false);
    if (!g || g.total < mod * 4.6 || g.total > mod * 9.6) return null;
    digits.push(g.d);
  }
  for (let k = 0; k < 3; k++, i++) if (!near(w[i])) return null;
  if (left === 6) {
    const first = PARITY.indexOf(sets);
    if (first < 0) return null;
    digits.unshift(first);
  }
  return checkOk(digits) ? digits.join('') : null;
}

/** Все коды одной строки яркостей (в обе стороны: упаковку снимают и вверх ногами). */
function decodeLine(line, out) {
  const n = line.length;
  // Порог — по соседям: тень и блик на банке не сбивают.
  const win = Math.max(12, Math.round(n / 24));
  const sum = new Float64Array(n + 1);
  for (let i = 0; i < n; i++) sum[i + 1] = sum[i] + line[i];
  const at = (i) => {
    const a = Math.max(0, i - win);
    const b = Math.min(n, i + win + 1);
    return line[i] - (sum[b] - sum[a]) / (b - a);
  };
  // Край полосы — там, где яркость пересекла порог, с точностью до доли точки.
  const edges = [];
  let prev = at(0);
  let dark = prev < 0;
  const startDark = dark;
  for (let i = 1; i < n; i++) {
    const v = at(i);
    if (v < 0 !== dark && Math.abs(v - prev) > 6) { edges.push(i - 1 + prev / (prev - v)); dark = !dark; }
    prev = v;
  }
  const w = [];
  for (let i = 1; i < edges.length; i++) w.push(edges[i] - edges[i - 1]);
  // Полоса 0 лежит между первым и вторым краем — она другого цвета, чем начало строки.
  const firstDark = startDark ? 1 : 0;
  const scan = (arr, from) => {
    for (let s = from; s < arr.length; s += 2) {
      const code = decodeAt(arr, s, 6) || decodeAt(arr, s, 4);
      if (code) out.set(code, (out.get(code) || 0) + 1);
    }
  };
  scan(w, firstDark);
  const back = [...w].reverse();
  scan(back, (w.length - 1 - firstDark) % 2);
}

/**
 * Код на сером снимке: gray — яркости построчно. Смотрим строки и столбцы:
 * код бывает и стоймя. Берём тот, что прочитался чаще всех, и не меньше двух
 * раз — одна случайная строка ещё не код.
 */
export function decodeBarcode(gray, width, height) {
  const found = new Map();
  const rows = 90;
  for (let k = 1; k < rows; k++) {
    const y = Math.floor((height * k) / rows);
    decodeLine(gray.subarray(y * width, (y + 1) * width), found);
  }
  const col = new Uint8Array(height);
  for (let k = 1; k < rows; k++) {
    const x = Math.floor((width * k) / rows);
    for (let y = 0; y < height; y++) col[y] = gray[y * width + x];
    decodeLine(col, found);
  }
  const [best, second] = [...found.entries()].sort((a, b) => b[1] - a[1]);
  // Восемь цифр короче и легче «находятся» в чужом рисунке — им веры меньше.
  if (!best || best[1] < (best[0].length === 8 ? 5 : 2) || (second && second[1] === best[1])) return '';
  return best[0];
}

/** Штрихкод с фотографии; '' — не разобрали. */
export async function readBarcodePhoto(file) {
  const bmp = await createImageBitmap(file);
  try {
    if ('BarcodeDetector' in window) {
      try {
        const want = ['ean_13', 'ean_8', 'upc_a', 'itf', 'data_matrix'];
        const can = (await window.BarcodeDetector.getSupportedFormats()).filter((f) => want.includes(f));
        if (can.length) {
          const got = await new window.BarcodeDetector({ formats: can }).detect(bmp);
          const text = got.map((g) => g.rawValue).find(Boolean);
          if (text) return text;
        }
      } catch { /* свой разбор ниже */ }
    }
    for (const side of [1200, 2000, 700]) {
      const k = Math.min(1, side / Math.max(bmp.width, bmp.height));
      const w = Math.max(1, Math.round(bmp.width * k));
      const h = Math.max(1, Math.round(bmp.height * k));
      const c = document.createElement('canvas');
      c.width = w;
      c.height = h;
      const g = c.getContext('2d', { willReadFrequently: true });
      // Коробка-фон прозрачного снимка — белая, а не чёрная.
      g.fillStyle = '#fff';
      g.fillRect(0, 0, w, h);
      g.drawImage(bmp, 0, 0, w, h);
      const px = g.getImageData(0, 0, w, h).data;
      const gray = new Uint8Array(w * h);
      for (let i = 0; i < gray.length; i++) gray[i] = (px[i * 4] * 77 + px[i * 4 + 1] * 150 + px[i * 4 + 2] * 29) >> 8;
      const code = decodeBarcode(gray, w, h);
      if (code) return code;
    }
    return '';
  } finally {
    bmp.close();
  }
}
