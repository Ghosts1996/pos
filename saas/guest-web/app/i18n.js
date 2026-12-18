// Перевод интерфейса веб-версии гостя на лету.
//
// Экраны app.js собираются строками на русском. Здесь — один «переводчик»
// поверх страницы: следит за изменениями (MutationObserver) и заменяет
// русский текст и подписи (placeholder, aria-label, title, alt) по словарю
// i18n/<язык>.json. Словарь собирается из tool/i18n/guest-strings.json тем же
// скриптом, что и для Android-приложения. «{}» в ключе — подставляемая часть
// (число, сумма, имя): «Заказ №{}» переводит и «Заказ №17».
//
// Не переводим: поля ввода, то, что внутри [data-notr] (названия блюд меню
// переводит ИИ заведения отдельно), юридические тексты (их в словаре нет —
// закон требует русский текст согласия и оферты).

export const LANGS = [
  { id: 'ru', name: 'Русский', ru: 'Русский' },
  { id: 'en', name: 'English', ru: 'Английский' },
  { id: 'zh', name: '中文', ru: 'Китайский' },
  { id: 'es', name: 'Español', ru: 'Испанский' },
  { id: 'de', name: 'Deutsch', ru: 'Немецкий' },
  { id: 'tr', name: 'Türkçe', ru: 'Турецкий' },
  { id: 'ar', name: 'العربية', ru: 'Арабский' },
  { id: 'os', name: 'Ирон æвзаг', ru: 'Осетинский' },
  { id: 'kk', name: 'Қазақ тілі', ru: 'Казахский' },
  { id: 'uz', name: 'Oʻzbekcha', ru: 'Узбекский' },
];
const IDS = LANGS.map((l) => l.id);
const KEY = 'zg_lang';

let lang = 'ru';
let exact = null; // Map: ключ → перевод
let tpls = []; // [{ re, out, need }]
let observer = null;
const origText = new WeakMap(); // текстовый узел → { src, out }
const origAttr = new WeakMap(); // элемент → { attr: { src, out } }
const ATTRS = ['placeholder', 'aria-label', 'title', 'alt'];
const CYR = /[А-Яа-яЁё]/;
const listeners = new Set();
const cache = {};

export const currentLang = () => lang;
export const langInfo = (id = lang) => LANGS.find((l) => l.id === id) || LANGS[0];
export function onLangChange(fn) { listeners.add(fn); return () => listeners.delete(fn); }

/** Язык, сохранённый на этом телефоне (старый ключ меню — тоже). */
export function savedLang() {
  try {
    const v = localStorage.getItem(KEY) || localStorage.getItem('zg_menu_lang');
    return IDS.includes(v) ? v : 'ru';
  } catch (_) { return 'ru'; }
}

const norm = (s) => String(s).replace(/\s+/g, ' ').trim();
const escRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function compile(map) {
  exact = new Map();
  const list = [];
  for (const [src, out] of Object.entries(map)) {
    if (!/\{\d?\}/.test(src)) { exact.set(src, out); continue; }
    const parts = src.split(/\{\d?\}/);
    const literal = parts.join('');
    if (!CYR.test(literal)) continue; // «{} {}» — нечего переводить
    // Самый длинный кусок — быстрый отбор до регулярного выражения.
    const need = parts.reduce((a, b) => (b.length > a.length ? b : a), '');
    list.push({
      re: new RegExp('^' + parts.map(escRe).join('(.*?)') + '$', 's'),
      out, need, len: literal.length, letters: (literal.match(/[А-Яа-яЁё]/g) || []).length,
    });
  }
  tpls = list.sort((a, b) => b.len - a.len);
}

/** Перевод одной строки (для тостов и окон). Не нашли — как есть. */
export function t(text) {
  if (lang === 'ru' || !exact || text == null) return text;
  const raw = String(text);
  const key = norm(raw);
  if (!key || !CYR.test(key)) return raw;
  const hit = exact.get(key);
  if (hit != null) return hit;
  for (const tp of tpls) {
    if (tp.need && !key.includes(tp.need)) continue;
    const m = key.match(tp.re);
    if (!m) continue;
    // Короткий шаблон («{} в {}», «{} ч») не должен «съедать» русский текст
    // заведения: русские слова в подстановке — только если шаблон длинный.
    if (tp.letters < 8 && m.slice(1).some((v) => CYR.test(v) && !exact.has(norm(v)))) continue;
    const vals = m.slice(1).map((v) => { const k = norm(v); return k && exact.has(k) ? exact.get(k) : v; });
    let i = 0;
    return tp.out.replace(/\{(\d?)\}/g, (_, n) => {
      const v = n !== '' ? vals[Number(n)] : vals[i];
      i += 1;
      return v == null ? '' : v;
    });
  }
  // «5 позиций», «3 бонуса», «· 2 гостя»: число и слово из словаря.
  const num = key.match(/^([·•\s]*[+−-]?[\d\s.,]+)\s(\S+)$/);
  if (num && exact.has(num[2])) return `${num[1]} ${exact.get(num[2])}`;
  // «Стол 4», «Стол 6 (VIP)»: слово «Стол» — из словаря, имя стола — как есть.
  const tbl = key.match(/^Стол\s+(.+)$/);
  if (tbl && exact.has('Стол')) return `${exact.get('Стол')} ${tbl[1]}`;
  return raw;
}

function skip(el) {
  if (!el) return true;
  if (el.closest('[data-notr], script, style, textarea, code')) return true;
  return el.isContentEditable === true;
}

function doText(node) {
  const v = node.nodeValue;
  if (!v || !CYR.test(v)) {
    // Наш же перевод — уже не русский, его не трогаем.
    return;
  }
  const prev = origText.get(node);
  if (prev && v === prev.out) return;
  if (skip(node.parentElement)) return;
  const out = t(v);
  if (out === v) return;
  const lead = v.match(/^\s*/)[0];
  const tail = v.match(/\s*$/)[0];
  const next = lead + out + tail;
  origText.set(node, { src: v, out: next });
  node.nodeValue = next;
}

function doAttrs(el) {
  if (!el.getAttribute || skip(el)) return;
  for (const a of ATTRS) {
    const v = el.getAttribute(a);
    if (!v || !CYR.test(v)) continue;
    const store = origAttr.get(el) || {};
    if (store[a] && store[a].out === v) continue;
    const out = t(v);
    if (out === v) continue;
    store[a] = { src: v, out };
    origAttr.set(el, store);
    el.setAttribute(a, out);
  }
  if (el.tagName === 'INPUT' && /^(button|submit)$/i.test(el.type) && CYR.test(el.value)) el.value = t(el.value);
}

function walk(root) {
  if (!root) return;
  if (root.nodeType === 3) { doText(root); return; }
  if (root.nodeType !== 1 && root.nodeType !== 11) return;
  if (root.nodeType === 1) doAttrs(root);
  const it = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
  for (let n = it.nextNode(); n; n = it.nextNode()) {
    if (n.nodeType === 3) doText(n);
    else doAttrs(n);
  }
}

/** Вернуть русский текст везде, где мы его заменили. */
function restore(root) {
  const it = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
  for (let n = it.nextNode(); n; n = it.nextNode()) {
    if (n.nodeType === 3) {
      const o = origText.get(n);
      if (o && n.nodeValue === o.out) n.nodeValue = o.src;
      origText.delete(n);
    } else {
      const o = origAttr.get(n);
      if (o) {
        for (const [a, x] of Object.entries(o)) if (n.getAttribute(a) === x.out) n.setAttribute(a, x.src);
        origAttr.delete(n);
      }
    }
  }
}

function startObserver() {
  if (observer) return;
  observer = new MutationObserver((list) => {
    if (lang === 'ru') return;
    for (const m of list) {
      if (m.type === 'childList') m.addedNodes.forEach(walk);
      else if (m.type === 'characterData') doText(m.target);
      else if (m.type === 'attributes') doAttrs(m.target);
    }
  });
  observer.observe(document.documentElement, {
    childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ATTRS,
  });
}

async function loadDict(id) {
  if (cache[id]) return cache[id];
  let saved = null;
  try { saved = JSON.parse(localStorage.getItem(`zg_i18n_${id}`) || 'null'); } catch (_) {}
  const fetchIt = fetch(new URL(`i18n/${id}.json`, import.meta.url), { cache: 'no-cache' })
    .then((r) => (r.ok ? r.json() : Promise.reject(new Error(String(r.status)))))
    .then((j) => {
      const map = j && j.map && typeof j.map === 'object' ? j.map : {};
      try { localStorage.setItem(`zg_i18n_${id}`, JSON.stringify({ map })); } catch (_) {}
      cache[id] = map;
      return map;
    });
  // Сохранённый словарь — сразу, свежий догрузится и подменит его.
  if (saved && saved.map) {
    cache[id] = saved.map;
    fetchIt.then((map) => { if (lang === id) { compile(map); walk(document.body); } }).catch(() => {});
    return saved.map;
  }
  return fetchIt;
}

function applyDir() {
  const html = document.documentElement;
  html.lang = lang === 'zh' ? 'zh-CN' : lang;
  html.dir = lang === 'ar' ? 'rtl' : 'ltr';
  html.classList.toggle('lang-rtl', lang === 'ar');
}

/** Сменить язык интерфейса. Возвращает true, если словарь загрузился. */
export async function setLang(id, { save = true } = {}) {
  if (!IDS.includes(id)) id = 'ru';
  if (save) { try { localStorage.setItem(KEY, id); } catch (_) {} }
  if (id === 'ru') {
    lang = 'ru';
    applyDir();
    restore(document.body);
    listeners.forEach((fn) => { try { fn(lang); } catch (_) {} });
    return true;
  }
  let map;
  try { map = await loadDict(id); } catch (_) { return false; }
  if (lang !== 'ru' && lang !== id) restore(document.body);
  lang = id;
  compile(map);
  applyDir();
  startObserver();
  walk(document.body);
  listeners.forEach((fn) => { try { fn(lang); } catch (_) {} });
  return true;
}

// Окна браузера (alert/confirm) — тоже на выбранном языке.
if (typeof window !== 'undefined' && !window.__zgI18nPatched) {
  window.__zgI18nPatched = true;
  const a = window.alert.bind(window);
  const c = window.confirm.bind(window);
  window.alert = (msg) => a(t(msg));
  window.confirm = (msg) => c(t(msg));
}
