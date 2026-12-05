#!/usr/bin/env node
// Текст лендинга прямо в index.html: посетитель видит страницу сразу, ещё
// до загрузки кабинета (console.js — сотни килобайт), а поисковики —
// заголовок, возможности и ответы на вопросы без выполнения скриптов.
// Когда кабинет загрузится, он заменит этот текст живой страницей.
//
//   node saas/scripts/prerender-landing.mjs путь/к/index.html
//
// Запускает build-site.sh на копии сайта (не в репозитории). Данные — те же
// массивы, что рисует кабинет: LANDING_FEATURES и FAQ_ITEMS в console.js.
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';
import { readFaq, esc } from './build-blog.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CONSOLE = path.join(HERE, '..', 'console');

/** Литерал массива из console.js по имени (данные без браузера). */
export function readArray(name, file = path.join(CONSOLE, 'console.js')) {
  const src = fs.readFileSync(file, 'utf8');
  const start = src.indexOf(`const ${name} = [`);
  if (start < 0) return [];
  const from = src.indexOf('[', start);
  const end = src.indexOf('\n];', from);
  if (end < 0) return [];
  try {
    const v = vm.runInNewContext(`(${src.slice(from, end + 2)})`, {}, { timeout: 500 });
    return Array.isArray(v) ? v : [];
  } catch (_) {
    return [];
  }
}

const plain = (s) => esc(String(s || '').replace(/<[^>]*>/g, '').replace(/&nbsp;/g, ' '));

/** Значение const-выражения из console.js (const NAME = …;) — без браузера. */
function readExpr(src, head, endMark, ctx = {}, keep = endMark.length) {
  const at = src.indexOf(head);
  if (at < 0) return null;
  const from = at + head.length;
  const end = src.indexOf(endMark, from);
  if (end < 0) return null;
  try { return vm.runInNewContext(`(${src.slice(from, end + keep)})`, ctx, { timeout: 500 }); } catch (_) { return null; }
}

/** Кусок шаблона лендинга из console.js между метками — тем же HTML, что
 *  рисует кабинет, с подставленными значками. null — разметка разошлась. */
function heroFromConsole(file = path.join(CONSOLE, 'console.js')) {
  const src = fs.readFileSync(file, 'utf8');
  const LI = readExpr(src, 'const LI = ', '\n})();', {}, 5);
  const THEME_ICONS = readExpr(src, 'const THEME_ICONS = ', '`;\n', {}, 1);
  if (!LI || !THEME_ICONS) return null;
  const a = src.indexOf('    <nav class="landing-nav">');
  const b = src.indexOf('    <section class="l-proof"');
  if (a < 0 || b < a) return null;
  const tpl = src.slice(a, b);
  const ctx = {
    LI,
    themeToggleHtml: () => `<button type="button" class="theme-toggle" aria-label="Сменить тему">${THEME_ICONS}</button>`,
    xborderConsentHtml: () => '',
  };
  try { return vm.runInNewContext('`' + tpl + '`', ctx, { timeout: 500 }); } catch (_) { return null; }
}

// Первый экран — точная копия живой страницы (те же классы и стили
// console.css), поэтому, когда кабинет загрузится и заменит её, на экране
// ничего не дёрнется. Ниже — возможности и вопросы для поисковиков.
export function landingHtml({ features = readArray('LANDING_FEATURES'), faq = readFaq(), hero = heroFromConsole(), integrations = readArray('LANDING_INTEGRATIONS'), apps = readArray('LANDING_APPS') } = {}) {
  const top = hero || `<h1>Касса, в которой персонал разберётся за вечер</h1>`;
  return `<div id="prerender" class="pre">
${top}
  <section class="landing-section pre-seo" id="pre-features">
    <div class="landing-inner">
      <h2 class="landing-h2">Что умеет ZalPOS</h2>
      <div class="feature-grid">
${features.filter((f) => f && f.title).map((f, i) => `        <div class="feature-card"><div class="feature-no">${String(i + 1).padStart(2, '0')}</div><h3 class="feature-title">${plain(f.title)}</h3><p class="feature-desc">${plain(f.desc)}</p></div>`).join('\n')}
      </div>
${apps.length ? `      <h2 class="landing-h2">Три приложения — одна система</h2>
${apps.filter((a) => a && a.title && Array.isArray(a.spec)).map((a) => `      <article><h3>${plain(a.kicker)}: ${plain(a.title)}</h3><p>${plain(a.lead)}</p>
        <dl>${a.spec.map(([k, v]) => `<dt>${plain(k)}</dt><dd>${plain(v)}</dd>`).join('')}</dl></article>`).join('\n')}
` : ''}${integrations.length ? `      <h2 class="landing-h2">Подключения</h2>
${integrations.filter((r) => Array.isArray(r) && Array.isArray(r[1])).map(([g, list]) => `      <p><b>${plain(g)}:</b> ${list.map(plain).join(', ')}</p>`).join('\n')}
` : ''}    </div>
  </section>
  <section class="landing-section pre-seo">
    <div class="landing-inner">
      <h2 class="landing-h2">Частые вопросы</h2>
${[...LANDING_FAQ_IDX.map((n) => faq[n]), ...faq.filter((_, n) => !LANDING_FAQ_IDX.includes(n))].filter(Boolean).map((i) => `      <h3>${plain(i.q)}</h3>\n      <p>${plain(i.a)}</p>`).join('\n')}
      <p class="pre-links"><a href="/blog/">Статьи для владельцев заведений</a> · <a href="/guide/">Инструкция по кассе</a> · <a href="/faq/">Все вопросы</a></p>
    </div>
  </section>
</div>`;
}

// Пока кабинет грузится — показываем текст только там, где он к месту:
// главная без входа. Вошедшему (или на других адресах) — привычная крутилка.
// Пока текст на экране, #screen получает класс landing — как у живой страницы.
const HEAD = `<style id="prerender-css">
.pre-seo h3{margin:18px 0 4px;font-size:17px}
.pre-seo p{margin:0 0 8px}
.pre-seo dt{font-weight:600}
.pre-seo dd{margin:0 0 6px}
.pre-links{margin-top:28px}
html.no-pre .pre{display:none}
html:not(.no-pre) .pre-spin{display:none}
</style>
<script>
(function () {
  var auth = null;
  try { auth = localStorage.getItem('zalAuth:v1'); } catch (e) {}
  var h = location.hash || '';
  if (auth || (h && h !== '#/' && h !== '#') || location.search.indexOf('tgapp') >= 0) document.documentElement.classList.add('no-pre');
})();
</script>`;

const SCREEN_MARK = `<script>if(!document.documentElement.classList.contains('no-pre'))document.getElementById('screen').classList.add('landing')</script>`;

/** Вписать текст лендинга в index.html (между метками; повторно — заменить). */
/** Разметка SoftwareApplication главной — полная, с тарифами и возможностями
 *  из product.json (его пишет build-blog.mjs). Нет файла — как было. */
// Вопросы, которые видны на главной (LANDING_FAQ_PREVIEW в console.js:
// FAQ_ITEMS[11]…[14], [0], [4], [8]) — FAQPage только по ним: разметка должна
// совпадать с текстом страницы.
export const LANDING_FAQ_IDX = [11, 19, 16, 17, 18, 12, 13, 14, 15, 0, 4, 8];

export function withProductLd(html, productFile) {
  let ld;
  let faq = [];
  try {
    const product = JSON.parse(fs.readFileSync(productFile, 'utf8'));
    ld = product.softwareLd;
    faq = LANDING_FAQ_IDX.map((i) => (product.faq || [])[i]).filter((f) => f && f.q && f.a);
  } catch (_) { return html; }
  if (!ld || !ld.name) return html;
  return html.replace(/(<script type="application\/ld\+json">)([^<]*)(<\/script>)/, (m, a, json, b) => {
    try {
      const data = JSON.parse(json);
      const graph = Array.isArray(data['@graph']) ? data['@graph'] : null;
      if (!graph) return m;
      const i = graph.findIndex((n) => n && n['@type'] === 'SoftwareApplication');
      const node = { ...ld, publisher: { '@id': 'https://zalpos.ru/#org' } };
      if (i >= 0) graph[i] = node; else graph.push(node);
      if (faq.length && !graph.some((n) => n && n['@type'] === 'FAQPage')) {
        graph.push({
          '@type': 'FAQPage', '@id': 'https://zalpos.ru/#faq', inLanguage: 'ru-RU',
          mainEntity: faq.map((f) => ({ '@type': 'Question', name: f.q, acceptedAnswer: { '@type': 'Answer', text: f.a } })),
        });
      }
      return a + JSON.stringify(data).replace(/</g, '\\u003c') + b;
    } catch (_) { return m; }
  });
}

export function prerender(file) {
  let html = fs.readFileSync(file, 'utf8');
  html = html.replace(/<style id="prerender-css">[\s\S]*?<\/script>\n?/, '');
  html = html.replace(/<script>if\(!document\.documentElement[^\n]*<\/script>\n/, '');
  html = html.replace(/<div id="prerender"[\s\S]*?<\/div>\n<!--\/prerender-->\n?/, '');
  html = html.replace('</head>', `${HEAD}\n</head>`);
  html = html.replace(/<div class="wrap" id="screen">\s*<div class="spinner(?: pre-spin)?"><\/div>/,
    `<div class="wrap" id="screen">\n${SCREEN_MARK}\n${landingHtml()}\n<!--/prerender-->\n  <div class="spinner pre-spin"></div>`);
  if (!html.includes('id="prerender"')) throw new Error('в index.html нет <div class="wrap" id="screen"> со спиннером — текст лендинга не вписан');
  html = withProductLd(html, path.join(path.dirname(file), 'product.json'));
  fs.writeFileSync(file, html);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  const file = process.argv[2];
  if (!file) { console.error('укажите путь к index.html'); process.exit(2); }
  prerender(file);
  console.log(`ok: текст лендинга вписан в ${file}`);
}
