"use strict";
// Распознавание текста на снимках БЕЗ ИИ — для заведений, которые не
// подключали ключ ИИ: накладные, меню, банки табака, план зала. Читает
// Tesseract на нашем сервере в России (русский + английский), снимок никуда
// не уходит и ничего не стоит. Пакеты ставит update-server.sh
// (tesseract-ocr, tesseract-ocr-rus, imagemagick); нет программы — запасной
// движок tesseract.js из пакетов шлюза (support-ocr.js).
//
// Снимок с телефона читается плохо «как есть»: тень, наклон, мелкий шрифт.
// Поэтому его готовим несколькими способами (серый, выровненный, увеличенный,
// с разным порогом яркости) и отдаём разборщику каждый вариант — он сам
// выбирает лучший и добирает строки из остальных.

const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFile } = require("child_process");
const supportOcr = require("./support-ocr");

// Tesseract и ImageMagick — в один поток: на занятом сервере их потоки ждут
// друг друга впустую, и снимок на полсекунды читался больше минуты.
const ONE_THREAD = { ...process.env, OMP_THREAD_LIMIT: "1", MAGICK_THREAD_LIMIT: "1" };
const run = (cmd, args, ms, input) => new Promise((resolve, reject) => {
  const child = execFile(cmd, args, { timeout: ms, maxBuffer: 16 * 1024 * 1024, env: ONE_THREAD }, (err, stdout) => (err ? reject(err) : resolve(String(stdout || ""))));
  if (input && child.stdin) child.stdin.end(input);
});

let availability = null;
let checkedAt = 0;
/** Есть ли Tesseract с русским языком; ImageMagick — для подготовки снимка. */
async function available() {
  if (process.env.ZAL_OCR === "0") return { ok: false }; // тесты и стенд без распознавания
  // Не нашли — спросим снова через 10 минут (пакет могли доставить).
  if (availability && !(availability.ok === false && Date.now() - checkedAt > 600000)) return availability;
  checkedAt = Date.now();
  availability = (async () => {
    let magick = false;
    try { await run("convert", ["-version"], 10000); magick = true; } catch (_) { /* без подготовки снимка */ }
    try {
      const langs = await run("tesseract", ["--list-langs"], 10000);
      if (/\brus\b/.test(langs)) return { ok: true, magick, engine: "cli" };
    } catch (_) { /* программы нет — ниже запасной движок */ }
    // Запасной движок — tesseract.js из пакетов шлюза (тот же, что читает
    // скриншоты в поддержке): медленнее, но работает и без системных пакетов.
    if (supportOcr.available()) return { ok: true, magick, engine: "js" };
    return { ok: false };
  })();
  return availability;
}

// Сервер с одним ядром: распознаём по одному снимку за раз, остальные ждут.
let queue = Promise.resolve();
const serial = (fn) => { const p = queue.then(fn, fn); queue = p.catch(() => {}); return p; };

// Подготовка снимка: как есть; серый + выравнивание наклона + ×2 + порог.
const PREP = {
  raw: null,
  t60: ["-auto-orient", "-colorspace", "Gray", "-deskew", "40%", "-resize", "200%", "-threshold", "60%", "+repage"],
  t50: ["-auto-orient", "-colorspace", "Gray", "-deskew", "40%", "-resize", "200%", "-threshold", "50%", "+repage"],
  t70: ["-auto-orient", "-colorspace", "Gray", "-deskew", "40%", "-resize", "200%", "-threshold", "70%", "+repage"],
  // Тёмный снимок (полка в баре): растянуть яркость, без порога.
  soft: ["-auto-orient", "-colorspace", "Gray", "-auto-level", "-sharpen", "0x1", "-resize", "200%", "+repage"],
  // Надписи разного цвета на одной банке (тёмные на жёлтой ленте, белые на
  // чёрной банке): контуры букв и местный порог — читаются и те, и другие.
  edge: ["-auto-orient", "-colorspace", "Gray", "-resize", "200%", "-morphology", "edge", "diamond", "-negate", "+repage"],
  latn: ["-auto-orient", "-colorspace", "Gray", "-resize", "200%", "-negate", "-lat", "60x60-5%", "+repage"],
  // План зала: рамки столов и стены мешают читать номера — убираем длинные
  // прямые линии (горизонтальные и вертикальные), остаются цифры и подписи.
  nolines: (src) => ["(", src, "-auto-orient", "-colorspace", "Gray", "-threshold", "60%", "-negate", ")",
    "(", "+clone", "-morphology", "Open", "rectangle:41x1", ")", "-compose", "Difference", "-composite",
    "(", src, "-auto-orient", "-colorspace", "Gray", "-threshold", "60%", "-negate", "-morphology", "Open", "rectangle:1x41", ")",
    "-compose", "Difference", "-composite", "-negate", "-resize", "200%", "+repage"],
};

async function prepare(dir, src, name, magick, ms) {
  const args = PREP[name];
  if (!args) return src;
  if (!magick) return null;
  const file = path.join(dir, `${name}.png`);
  const full = typeof args === "function" ? [...args(src), file] : [src, ...args, file];
  try { await run("convert", full, ms); } catch (_) { return null; }
  return file;
}

/**
 * Снимок (Buffer) → тексты по вариантам подготовки: [{prep, text}].
 * psm 4 — колонки (таблица накладной, меню), 11 — разрозненные надписи (банки).
 */
async function readTexts(buf, { preps = ["raw", "t60", "t50", "t70"], psm = 4, timeoutMs = 60000 } = {}) {
  const st = await available();
  if (!st.ok) return null;
  return serial(async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-ocr-"));
    try {
      const src = path.join(dir, "src.img");
      fs.writeFileSync(src, buf);
      const out = [];
      for (const prep of preps) {
        const file = await prepare(dir, src, prep, st.magick, timeoutMs);
        if (!file) continue;
        try {
          const text = st.engine === "cli"
            ? await run("tesseract", [file, "-", "-l", "rus+eng", "--psm", String(psm)], timeoutMs)
            : ((await supportOcr.recognizeRaw(fs.readFileSync(file), { psm, timeoutMs })) || {}).text;
          out.push({ prep, text: String(text || "") });
        } catch (_) { /* следующий вариант */ }
      }
      return out;
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
}

/**
 * Снимок для второго чтения: повёрнут прямо (deg — по часовой) и разрезан на
 * крупные части внахлёст — мелкие надписи читаются увереннее. parts — сколько
 * частей (1, 2 или 4). null — ImageMagick нет или снимок не открылся.
 */
async function turnAndCut(buf, { deg = 0, parts = 1, maxSide = 1600, timeoutMs = 30000 } = {}) {
  const st = await available();
  if (!st.magick) return null;
  return serial(async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-cut-"));
    try {
      const src = path.join(dir, "src.img");
      fs.writeFileSync(src, buf);
      const flat = path.join(dir, "flat.png");
      await run("convert", [src, "-auto-orient", "-rotate", String(Number(deg) || 0), "+repage", flat], timeoutMs);
      const { width, height } = imageSize(fs.readFileSync(flat));
      if (!width || !height) return null;
      const wide = width >= height;
      const cols = parts === 4 ? 2 : parts === 2 && wide ? 2 : 1;
      const rows = parts === 4 ? 2 : parts === 2 && !wide ? 2 : 1;
      const w = Math.min(width, Math.ceil((width / cols) * (cols > 1 ? 1.14 : 1)));
      const h = Math.min(height, Math.ceil((height / rows) * (rows > 1 ? 1.14 : 1)));
      const out = [];
      for (let r = 0; r < rows; r++) {
        for (let c = 0; c < cols; c++) {
          const x = cols > 1 ? Math.round(((width - w) * c) / (cols - 1)) : 0;
          const y = rows > 1 ? Math.round(((height - h) * r) / (rows - 1)) : 0;
          const file = path.join(dir, `p${r}${c}.jpg`);
          await run("convert", [flat, "-crop", `${w}x${h}+${x}+${y}`, "+repage", "-resize", `${maxSide}x${maxSide}`, "-sharpen", "0x0.8", "-quality", "82", file], timeoutMs);
          out.push(fs.readFileSync(file));
        }
      }
      return out;
    } catch (_) {
      return null;
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
}

/**
 * Слова с местом на снимке (для плана зала): [{text, conf, x, y, w, h}] и
 * размер картинки — в точках подготовленного снимка.
 */
async function readWords(buf, { prep = "t60", psm = 11, timeoutMs = 60000 } = {}) {
  const st = await available();
  if (!st.ok) return null;
  return serial(async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-ocr-"));
    try {
      const src = path.join(dir, "src.img");
      fs.writeFileSync(src, buf);
      const file = (await prepare(dir, src, prep, st.magick, timeoutMs)) || src;
      if (st.engine !== "cli") {
        const img = fs.readFileSync(file);
        const size = imageSize(img);
        const res = await supportOcr.recognizeRaw(img, { psm, words: true, timeoutMs });
        return { words: ((res && res.words) || []).filter((w) => w.text), width: size.width, height: size.height };
      }
      const tsv = await run("tesseract", [file, "-", "-l", "rus+eng", "--psm", String(psm), "tsv"], timeoutMs);
      const words = [];
      let width = 0, height = 0;
      for (const line of tsv.split("\n").slice(1)) {
        const c = line.split("\t");
        if (c.length < 12) continue;
        const [level, , , , , , x, y, w, h, conf, text] = c;
        if (level === "1") { width = Number(w); height = Number(h); continue; }
        if (level !== "5" || !String(text).trim()) continue;
        words.push({ text: String(text).trim(), conf: Number(conf), x: Number(x), y: Number(y), w: Number(w), h: Number(h) });
      }
      return { words, width, height };
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });
}

/** Размер PNG или JPEG по заголовку файла (для запасного движка). */
function imageSize(buf) {
  if (buf.length > 24 && buf.readUInt32BE(0) === 0x89504e47) return { width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
  if (buf[0] === 0xff && buf[1] === 0xd8) {
    let i = 2;
    while (i + 9 < buf.length) {
      if (buf[i] !== 0xff) { i++; continue; }
      const m = buf[i + 1];
      const len = buf.readUInt16BE(i + 2);
      if ((m >= 0xc0 && m <= 0xc3) || (m >= 0xc5 && m <= 0xc7) || (m >= 0xc9 && m <= 0xcb) || (m >= 0xcd && m <= 0xcf)) {
        return { width: buf.readUInt16BE(i + 7), height: buf.readUInt16BE(i + 5) };
      }
      i += 2 + len;
    }
  }
  return { width: 0, height: 0 };
}

/** Ошибочные латинские буквы в русских словах («Mолоко» → «Молоко»). */
const LOOK = { a: "а", c: "с", e: "е", o: "о", p: "р", x: "х", y: "у", k: "к", A: "А", B: "В", C: "С", E: "Е", H: "Н", K: "К", M: "М", O: "О", P: "Р", T: "Т", X: "Х" };
// Слово целиком латиницей среди русских («Macno», «Monoxo»): так распознавание
// читает русские буквы похожего начертания — л как n, к как x, и как u, т как m.
const LOOK_WORD = { ...LOOK, n: "л", u: "и", m: "т", r: "г", b: "ь", x: "к", N: "Л", U: "И", R: "Г" };
function fixWord(w) {
  if (/[а-яё]/i.test(w) && /[a-z]/i.test(w)) return w.replace(/[a-zA-Z]/g, (ch) => LOOK[ch] || ch);
  return w;
}
/** Строка: смешанные слова и латинские слова среди русских — русскими буквами. */
function fixLine(line) {
  const words = String(line || "").split(" ");
  const ru = words.filter((w) => /[а-яё]{2}/i.test(w)).length;
  return words.map((w) => {
    if (/[а-яё]/i.test(w)) return fixWord(w);
    // Латинское слово: переводим, только если вокруг русские слова и все его буквы — двойники.
    // («Coca» без таких букв остаётся: настоящие латинские названия не трогаем.)
    if (ru >= 1 && /^[a-zA-Z]{3,}$/.test(w) && [...w].every((ch) => LOOK_WORD[ch]) && /[nurxb]/.test(w)) {
      return [...w].map((ch) => LOOK_WORD[ch]).join("");
    }
    return w;
  }).join(" ");
}

module.exports = { turnAndCut, available, readTexts, readWords, fixWord, fixLine, serial, imageSize };
