"use strict";
// Смысл вопроса — маленькая русская языковая модель прямо на нашем сервере:
// без интернета, без токенов, текст клиента никуда не уходит (152-ФЗ).
//
// Основа — cointegrated/rubert-tiny2 (лицензия MIT), дообучена на базе знаний
// поддержки: tools/support-train/ (как переучить — README там же). Файл
// support-sense.bin: словарь, веса в int8 и «адреса» ответов. Считает чистый
// JavaScript: один вопрос — десятки миллисекунд, в отдельном потоке, чтобы
// кассы не ждали.

const fs = require("fs");
const path = require("path");
const zlib = require("zlib");
const wt = require("worker_threads");

const FILE = process.env.SUPPORT_SENSE_FILE || path.join(__dirname, "support-sense.bin");
const MAX_TOKENS = 48;

/** [u32 длина заголовка][заголовок JSON][данные] — всё под gzip. */
function load(file = FILE) {
  const raw = zlib.gunzipSync(fs.readFileSync(file));
  const n = raw.readUInt32LE(0);
  const head = JSON.parse(raw.subarray(4, 4 + n).toString("utf8"));
  const base = 4 + n;
  const t = {};
  for (const [name, d] of Object.entries(head.tensors)) {
    const at = raw.byteOffset + base + d.at;
    if (d.int8) {
      const q = new Int8Array(raw.buffer.slice(at, at + d.rows * d.cols));
      const s = new Float32Array(raw.buffer.slice(at + d.rows * d.cols, at + d.rows * d.cols + d.rows * 4));
      // Матрицы слоёв — сразу в числа с точкой: их мало, а считать быстрее.
      // Словарь большой — строки разворачиваем по мере надобности.
      if (name === "words") t[name] = { q, s, rows: d.rows, cols: d.cols };
      else {
        const f = new Float32Array(d.rows * d.cols);
        for (let i = 0; i < d.rows; i++) for (let j = 0; j < d.cols; j++) f[i * d.cols + j] = q[i * d.cols + j] * s[i];
        t[name] = f;
      }
    } else t[name] = new Float32Array(raw.buffer.slice(at, at + d.len * 4));
  }
  return { ...head, t, vocab: new Map(head.vocab.map((w, i) => [w, i])) };
}

const PUNCT = /[!-/:-@[-`{-~\p{P}\p{S}]/u;
/** Токены BERT: слова и знаки, внутри слова — самые длинные известные куски. */
function tokenize(text, m) {
  const ids = [m.cls];
  const clean = String(text || "").toLowerCase().replace(/[\u0000-\u001f\u007f-\u009f\u200b-\u200f\ufeff\ufffd]/g, " ");
  const parts = [];
  let cur = "";
  for (const c of clean) {
    if (/\s/u.test(c)) { if (cur) parts.push(cur); cur = ""; } else if (PUNCT.test(c)) { if (cur) parts.push(cur); parts.push(c); cur = ""; } else cur += c;
  }
  if (cur) parts.push(cur);
  for (const w of parts) {
    if (ids.length >= MAX_TOKENS - 1) break;
    const got = [];
    let i = 0;
    while (i < w.length) {
      let j = w.length, hit = -1;
      for (; j > i; j--) {
        const v = m.vocab.get((i ? "##" : "") + w.slice(i, j));
        if (v !== undefined) { hit = v; break; }
      }
      if (hit < 0) break;
      got.push(hit);
      i = j;
    }
    if (i < w.length || w.length > 100) ids.push(m.unk);
    else ids.push(...got);
  }
  return [...ids.slice(0, MAX_TOKENS - 1), m.sep];
}

// Приближение erf с точностью 1e-7 — активация GELU как в обучении.
function erf(x) {
  const t = 1 / (1 + 0.3275911 * Math.abs(x));
  const y = 1 - ((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t * Math.exp(-x * x);
  return x < 0 ? -y : y;
}

/** out = x·Wᵀ + b: x — n строк по a, W — [b × a]. */
function dense(x, n, a, W, bias, b) {
  const out = new Float32Array(n * b);
  for (let i = 0; i < n; i++) {
    const xi = i * a;
    for (let r = 0; r < b; r++) {
      let s = bias[r], k = 0;
      const wr = r * a;
      for (; k + 3 < a; k += 4) s += x[xi + k] * W[wr + k] + x[xi + k + 1] * W[wr + k + 1] + x[xi + k + 2] * W[wr + k + 2] + x[xi + k + 3] * W[wr + k + 3];
      for (; k < a; k++) s += x[xi + k] * W[wr + k];
      out[i * b + r] = s;
    }
  }
  return out;
}

function norm(x, n, h, g, b, eps) {
  for (let i = 0; i < n; i++) {
    let mean = 0, v = 0;
    for (let k = 0; k < h; k++) mean += x[i * h + k];
    mean /= h;
    for (let k = 0; k < h; k++) { const d = x[i * h + k] - mean; v += d * d; }
    const s = 1 / Math.sqrt(v / h + eps);
    for (let k = 0; k < h; k++) x[i * h + k] = (x[i * h + k] - mean) * s * g[k] + b[k];
  }
  return x;
}

/** Вопрос → вектор смысла (длина 1). */
function embed(text, m) {
  const ids = tokenize(text, m), n = ids.length, h = m.hidden, { t } = m;
  let x = new Float32Array(n * h);
  for (let i = 0; i < n; i++) {
    const s = t.words.s[ids[i]], at = ids[i] * h;
    for (let k = 0; k < h; k++) x[i * h + k] = t.words.q[at + k] * s + t.pos[i * h + k] + t.type[k];
  }
  norm(x, n, h, t.embG, t.embB, m.eps);
  const heads = m.heads, d = h / heads, sc = 1 / Math.sqrt(d);
  for (let l = 0; l < m.layers; l++) {
    const p = (name) => t[`l${l}.${name}`];
    const Q = dense(x, n, h, p("q"), p("qb"), h), K = dense(x, n, h, p("k"), p("kb"), h), V = dense(x, n, h, p("v"), p("vb"), h);
    const ctx = new Float32Array(n * h), w = new Float32Array(n);
    for (let a = 0; a < heads; a++) {
      for (let i = 0; i < n; i++) {
        let max = -Infinity, sum = 0;
        for (let j = 0; j < n; j++) {
          let s = 0;
          for (let k = a * d; k < a * d + d; k++) s += Q[i * h + k] * K[j * h + k];
          w[j] = s * sc;
          if (w[j] > max) max = w[j];
        }
        for (let j = 0; j < n; j++) sum += (w[j] = Math.exp(w[j] - max));
        for (let j = 0; j < n; j++) { const c = w[j] / sum; for (let k = a * d; k < a * d + d; k++) ctx[i * h + k] += c * V[j * h + k]; }
      }
    }
    let y = dense(ctx, n, h, p("o"), p("ob"), h);
    for (let i = 0; i < y.length; i++) y[i] += x[i];
    x = norm(y, n, h, p("og"), p("on"), m.eps);
    const f = dense(x, n, h, p("f"), p("fb"), m.inner);
    for (let i = 0; i < f.length; i++) f[i] *= 0.5 * (1 + erf(f[i] / Math.SQRT2));
    y = dense(f, n, m.inner, p("g"), p("gb"), h);
    for (let i = 0; i < y.length; i++) y[i] += x[i];
    x = norm(y, n, h, p("gg"), p("gn"), m.eps);
  }
  const v = new Float32Array(h);
  let len = 0;
  for (let k = 0; k < h; k++) { for (let i = 0; i < n; i++) v[k] += x[i * h + k]; len += v[k] * v[k]; }
  len = Math.sqrt(len) || 1;
  for (let k = 0; k < h; k++) v[k] /= len;
  return v;
}

/** Насколько вопрос похож на каждый ответ: { id: вероятность }. */
function classify(text, m) {
  const v = embed(text, m), h = m.hidden, out = {};
  const s = m.names.map((_, i) => { let a = 0; for (let k = 0; k < h; k++) a += v[k] * m.t.head[i * h + k]; return a * m.scale; });
  const max = Math.max(...s), sum = s.reduce((a, b) => a + Math.exp(b - max), 0);
  m.names.forEach((id, i) => { out[id] = Math.exp(s[i] - max) / sum; });
  return out;
}

// ------------------------------------------------------------ отдельный поток

if (!wt.isMainThread && wt.workerData && wt.workerData.sense) {
  const m = load(wt.workerData.sense);
  wt.parentPort.on("message", ({ n, text }) => {
    try { wt.parentPort.postMessage({ n, r: classify(text, m) }); } catch (e) { wt.parentPort.postMessage({ n, e: e.message }); }
  });
  wt.parentPort.postMessage({ ready: true });
}

/** sense.ask(text) → { id: вероятность } или null (модели нет, не ответила). */
function createSense({ file = FILE, timeoutMs = 4000, idleMs = 15 * 60 * 1000 } = {}) {
  const on = process.env.SUPPORT_SENSE !== "off" && fs.existsSync(file);
  let worker = null, n = 0, idle = null, fails = 0;
  const wait = new Map();
  const stop = () => { const w = worker; worker = null; clearTimeout(idle); if (w) w.terminate().catch(() => {}); for (const f of wait.values()) f(null); wait.clear(); };
  function start() {
    worker = new wt.Worker(__filename, { workerData: { sense: file }, resourceLimits: { maxOldGenerationSizeMb: 128 } });
    worker.unref();
    worker.on("message", (msg) => { const f = wait.get(msg.n); if (f) { wait.delete(msg.n); f(msg.r || null); } });
    const dead = (w) => (e) => { if (w !== worker) return; if (e instanceof Error) console.error(`support-sense: ${e.message}`); fails++; stop(); };
    worker.on("error", dead(worker));
    worker.on("exit", dead(worker));
  }
  return {
    available: () => on && fails < 5,
    stop,
    ask(text) {
      if (!on || fails >= 5 || !String(text || "").trim()) return Promise.resolve(null);
      if (!worker) start();
      clearTimeout(idle);
      idle = setTimeout(stop, idleMs);
      if (idle.unref) idle.unref();
      const id = ++n;
      return new Promise((done) => {
        const timer = setTimeout(() => { wait.delete(id); done(null); }, timeoutMs);
        wait.set(id, (r) => { clearTimeout(timer); done(r); });
        worker.postMessage({ n: id, text: String(text).slice(0, 600) });
      });
    },
  };
}

module.exports = { load, tokenize, embed, classify, createSense, FILE };
