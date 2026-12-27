#!/usr/bin/env node
// Блог zalpos.ru: обычные HTML-страницы для поисковиков из saas/blog/posts.
//
// Кнопки «Блог» на сайте нет — страницы находят поисковики: по
// /sitemap.xml (он указан в /robots.txt), RSS и уведомлениям IndexNow.
// Пост выходит в свой день: в сборку попадают только посты с датой не
// позже сегодняшней (по Москве). Каждый день сервер пересобирает сайт
// (scripts/blog-publish.sh, cron из update-server.sh) — так новые посты
// публикуются сами, по расписанию в датах.
//
//   node scripts/build-blog.mjs                  — сборка на сегодня
//   node scripts/build-blog.mjs --date=2026-12-01 — как будто сегодня 1 декабря
//   node scripts/build-blog.mjs --all             — все посты (предпросмотр)
//   node scripts/build-blog.mjs --out=DIR         — собрать в другую папку
//   node scripts/build-blog.mjs --indexnow=slug1,slug2 — сообщить поисковикам
//   node scripts/build-blog.mjs --announce [--state=FILE] — сообщить о всех
//       новых и изменённых страницах карты сайта (блог, темы, инструкция)
//
// Пост — блок в saas/blog/posts/*.md (в одном файле можно несколько):
//
//   ---
//   date: 2026-10-10
//   slug: kak-vybrat-programmu-dlya-kafe
//   title: Как выбрать программу для кафе
//   description: Короткое описание для поиска, до 160 символов.
//   short: Прямой ответ на вопрос из заголовка, 1–3 предложения (по желанию).
//   faq: Вопрос? :: Ответ.   (по желанию, несколько строк)
//   tags: Выбор системы, Открытие заведения
//   ---
//   Текст в Markdown: ## и ### заголовки, абзацы, списки «- » и «1. »,
//   **жирный**, [ссылка](/blog/slug/), таблицы | a | b |, цитаты «> ».
//
// Ссылка на пост, который ещё не вышел, становится обычным текстом —
// битых ссылок на сайте не бывает. Сборка не падает из-за одного
// неудачного поста: он пропускается с предупреждением.

import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { productFacts, llmsTxt, llmsFullTxt, softwareLd, consoleArray, loadPlans, catalogPlans } from './product-facts.mjs';

const SITE = 'https://zalpos.ru';
const BRAND = 'ZalPOS';
const PER_PAGE = 12;
const INDEXNOW_KEY_FILE = /^[0-9a-f]{32}\.txt$/;

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SAAS = path.resolve(HERE, '..');
const POSTS_DIR = path.join(SAAS, 'blog', 'posts');
const ASSETS_DIR = path.join(SAAS, 'blog');
const CONSOLE = path.join(SAAS, 'console');
const GUIDE_MORE_DIR = path.join(SAAS, 'blog', 'guide-more');
const LANDINGS_FILE = path.join(SAAS, 'blog', 'landings.js');
const INTEGRATIONS_FILE = path.join(SAAS, 'blog', 'integrations.js');

// ---------- даты ----------

const MONTHS = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа',
  'сентября', 'октября', 'ноября', 'декабря'];

/** Сегодня по Москве, YYYY-MM-DD. */
export function todayMsk(now = new Date()) {
  return now.toLocaleDateString('sv-SE', { timeZone: 'Europe/Moscow' });
}

function humanDate(iso) {
  const [y, m, d] = iso.split('-').map(Number);
  return `${d} ${MONTHS[m - 1]} ${y}`;
}

// ---------- текст ----------

export function esc(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

const TRANSLIT = {
  а: 'a', б: 'b', в: 'v', г: 'g', д: 'd', е: 'e', ё: 'e', ж: 'zh', з: 'z', и: 'i', й: 'y', к: 'k',
  л: 'l', м: 'm', н: 'n', о: 'o', п: 'p', р: 'r', с: 's', т: 't', у: 'u', ф: 'f', х: 'h', ц: 'ts',
  ч: 'ch', ш: 'sh', щ: 'sch', ъ: '', ы: 'y', ь: '', э: 'e', ю: 'yu', я: 'ya',
};

export function slugify(s) {
  return String(s).toLowerCase().split('').map((c) => (c in TRANSLIT ? TRANSLIT[c] : c)).join('')
    .replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
}

/** Неразрывные пробелы: «100 ₽», «в зале», «и т. д.» не разрываются строкой. */
function typo(html) {
  return html
    .replace(/(\d) (₽|%|руб|мин|ч\b|дн|мес|тыс|млн|кг|г\b|мл|л\b)/g, '$1&nbsp;$2')
    .replace(/(^|[\s(«>])(в|во|к|ко|с|со|о|об|у|и|а|но|на|по|за|от|до|из|не|ни|для|при|без|что|как|это|или) /gi, '$1$2&nbsp;')
    .replace(/ — /g, '&nbsp;— ');
}

/** Ссылки и жирный внутри строки; всё остальное — экранированный текст. */
function inline(text, ctx) {
  const parts = [];
  let rest = text;
  const re = /\[([^\]]+)\]\(([^)\s]+)\)|\*\*([^*]+)\*\*/;
  for (;;) {
    const m = re.exec(rest);
    if (!m) { parts.push(typo(esc(rest))); break; }
    parts.push(typo(esc(rest.slice(0, m.index))));
    if (m[3] !== undefined) {
      parts.push(`<strong>${typo(esc(m[3]))}</strong>`);
    } else {
      const label = typo(esc(m[1]));
      const href = m[2];
      const blog = /^\/blog\/([a-z0-9-]+)\/?$/.exec(href);
      if (blog && !ctx.published.has(blog[1])) {
        // Пост ещё впереди: пока текст, в день выхода станет ссылкой.
        ctx.pending?.add(blog[1]);
        if (!ctx.known?.has(blog[1])) ctx.warn(`ссылка на несуществующий пост ${href}`);
        parts.push(label);
      } else if (blog) {
        parts.push(`<a href="/blog/${blog[1]}/">${label}</a>`);
      } else if (/^https?:\/\//.test(href) || href.startsWith('/') || href.startsWith('#')) {
        const ext = /^https?:\/\//.test(href) && !href.startsWith(SITE);
        parts.push(`<a href="${esc(href)}"${ext ? ' rel="noopener" target="_blank"' : ''}>${label}</a>`);
      } else {
        parts.push(label);
      }
    }
    rest = rest.slice(m.index + m[0].length);
  }
  return parts.join('');
}

/** Небольшой Markdown: заголовки, абзацы, списки, таблицы, цитаты. */
export function markdown(src, ctx) {
  const lines = src.replace(/\r/g, '').split('\n');
  const out = [];
  const headings = [];
  let i = 0;
  const isBlockStart = (l) => /^(#{2,3} |[-*] |\d+\. |> |\|)/.test(l);
  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) { i++; continue; }
    let m;
    if ((m = /^(#{2,3}) (.+)$/.exec(line))) {
      const level = m[1].length;
      const id = slugify(m[2]).slice(0, 60) || `h${headings.length + 1}`;
      headings.push({ level, id, text: m[2] });
      out.push(`<h${level} id="${id}">${inline(m[2], ctx)}</h${level}>`);
      i++;
    } else if (/^[-*] /.test(line)) {
      const items = [];
      while (i < lines.length && /^[-*] /.test(lines[i])) { items.push(lines[i].slice(2)); i++; }
      out.push(`<ul>${items.map((t) => `<li>${inline(t, ctx)}</li>`).join('')}</ul>`);
    } else if (/^\d+\. /.test(line)) {
      const items = [];
      while (i < lines.length && /^\d+\. /.test(lines[i])) { items.push(lines[i].replace(/^\d+\. /, '')); i++; }
      out.push(`<ol>${items.map((t) => `<li>${inline(t, ctx)}</li>`).join('')}</ol>`);
    } else if (/^> /.test(line)) {
      const q = [];
      while (i < lines.length && /^> ?/.test(lines[i]) && lines[i].trim()) { q.push(lines[i].replace(/^> ?/, '')); i++; }
      out.push(`<blockquote><p>${inline(q.join(' '), ctx)}</p></blockquote>`);
    } else if (/^\|/.test(line)) {
      const rows = [];
      while (i < lines.length && /^\|/.test(lines[i])) { rows.push(lines[i]); i++; }
      const cells = (r) => r.trim().replace(/^\||\|$/g, '').split('|').map((c) => c.trim());
      const head = cells(rows[0]);
      const body = rows.slice(/^\|[\s:-]+\|/.test(rows[1] || '') ? 2 : 1).map(cells);
      out.push('<div class="table-wrap"><table><thead><tr>'
        + head.map((c) => `<th>${inline(c, ctx)}</th>`).join('')
        + '</tr></thead><tbody>'
        + body.map((r) => `<tr>${r.map((c) => `<td>${inline(c, ctx)}</td>`).join('')}</tr>`).join('')
        + '</tbody></table></div>');
    } else {
      const para = [];
      while (i < lines.length && lines[i].trim() && !(para.length && isBlockStart(lines[i]))) {
        para.push(lines[i].trim()); i++;
      }
      out.push(`<p>${inline(para.join(' '), ctx)}</p>`);
    }
  }
  return { html: out.join('\n'), headings };
}

// ---------- посты ----------

/** Все посты из папки: [{date, slug, title, description, tags, body, file}]. */
export function readPosts(dir = POSTS_DIR, warn = () => {}) {
  const posts = [];
  if (!fs.existsSync(dir)) return posts;
  for (const file of fs.readdirSync(dir).filter((f) => f.endsWith('.md')).sort()) {
    const lines = fs.readFileSync(path.join(dir, file), 'utf8').replace(/\r/g, '').split('\n');
    let i = 0;
    while (i < lines.length) {
      if (lines[i].trim() !== '---') { i++; continue; }
      const meta = {};
      i++;
      while (i < lines.length && lines[i].trim() !== '---') {
        const m = /^([a-z]+):\s*(.*)$/.exec(lines[i]);
        if (m && m[1] === 'faq') (meta.faq ||= []).push(m[2].split('::').map((x) => x.trim()));
        else if (m) meta[m[1]] = m[2].trim();
        i++;
      }
      i++;
      const body = [];
      while (i < lines.length && !(lines[i].trim() === '---' && /^[a-z]+:/.test(lines[i + 1] || ''))) {
        body.push(lines[i]); i++;
      }
      const post = {
        file,
        date: meta.date || '',
        updated: meta.updated || '',
        slug: meta.slug || '',
        title: meta.title || '',
        description: meta.description || '',
        // «Коротко» — прямой ответ сразу под заголовком; faq — «Вопрос :: Ответ».
        short: meta.short || '',
        faq: (meta.faq || []).filter((x) => x.length === 2 && x[0] && x[1]),
        tags: (meta.tags || '').split(',').map((t) => t.trim()).filter(Boolean),
        // Внеочередной пост (новость о новой функции): выходит в свою дату,
        // в расписание «по 2 поста через день» не считается.
        extra: meta.extra === 'yes',
        body: body.join('\n').trim(),
      };
      const problem = !/^\d{4}-\d{2}-\d{2}$/.test(post.date) ? 'нет даты'
        : !/^[a-z0-9-]{3,90}$/.test(post.slug) ? 'неверный slug'
          : !post.title ? 'нет заголовка' : !post.body ? 'нет текста' : '';
      if (problem) { warn(`${file}: пост «${post.title || post.slug}» пропущен — ${problem}`); continue; }
      posts.push(post);
    }
  }
  const seen = new Set();
  return posts.filter((p) => {
    if (seen.has(p.slug)) { warn(`${p.file}: slug ${p.slug} повторяется — второй пропущен`); return false; }
    seen.add(p.slug);
    return true;
  });
}

// ---------- страницы ----------

const CSS_VERSION = () => {
  try { return String(fs.statSync(path.join(ASSETS_DIR, 'blog.css')).size); } catch (_) { return '1'; }
};

function layout({ title, description, canonical, body, ogType = 'website', extraHead = '', noindex = false,
  back = { href: '/blog/', wide: 'Все статьи', narrow: 'Статьи' } }) {
  return `<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>${esc(title)}</title>
<meta name="description" content="${esc(description)}">
<meta name="robots" content="${noindex ? 'noindex, follow' : 'index, follow, max-image-preview:large, max-snippet:-1, max-video-preview:-1'}">
<link rel="canonical" href="${esc(canonical)}">
<meta name="color-scheme" content="light dark">
<script>try{var t=localStorage.getItem('zalpos-theme');if(t==='light'||t==='dark')document.documentElement.setAttribute('data-theme',t)}catch(e){}</script>
<meta property="og:type" content="${ogType}">
<meta property="og:site_name" content="${BRAND}">
<meta property="og:locale" content="ru_RU">
<meta property="og:url" content="${esc(canonical)}">
<meta property="og:title" content="${esc(title)}">
<meta property="og:description" content="${esc(description)}">
<meta property="og:image" content="${SITE}/og-image.png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:image" content="${SITE}/og-image.png">
<link rel="icon" href="/favicon.ico" sizes="any">
<link rel="icon" type="image/png" sizes="48x48" href="/favicon-48.png">
<link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png">
<link rel="alternate" type="application/rss+xml" title="Блог ${BRAND}" href="${SITE}/blog/rss.xml">
<script src="/metrika.js" defer></script>
<link rel="stylesheet" href="/fonts.css">
<link rel="stylesheet" href="/blog/blog.css?v=${CSS_VERSION()}">
${extraHead}</head>
<body>
<header class="top"><div class="wrap">
  <a class="logo" href="/">${BRAND}</a>
  <nav><a href="${back.href}">← <span class="wide">${back.wide}</span><span class="narrow">${back.narrow}</span></a><a class="cta-mini" href="/">Подключить<span class="wide"> бесплатно</span></a></nav>
</div></header>
<main class="wrap">
${body}
</main>
<footer class="foot"><div class="wrap">
  <div class="foot-top">
    <a class="foot-logo" href="/"><img src="/icon-192.png" alt="" width="28" height="28" loading="lazy">Zal<span>POS</span></a>
    <a class="foot-home" href="/">← На главную</a>
  </div>
  <nav class="foot-cols" aria-label="Разделы сайта">
    <div><div class="foot-h">Продукт</div><a href="/podpiska/">Что входит в подписку</a><a href="/vozmozhnosti/">Все возможности</a><a href="/integracii/">Интеграции</a><a href="/guide/">Инструкция</a><a href="/blog/">Блог</a><a href="/faq/">Частые вопросы</a><a href="/#/status">Статус сервиса</a></div>
    ${landingLinks() ? `<div><div class="foot-h">Для кого</div>${landingLinks()}</div>` : ''}
    <div><div class="foot-h">Документы</div><a href="/#/legal/offer">Оферта</a><a href="/#/legal/payment">Оплата и возврат</a><a href="/#/legal/privacy">Конфиденциальность</a><a href="#" data-cookie-settings hidden>Настройки cookie</a></div>
    <div><div class="foot-h">Доверие</div><span>Персональные данные первично записываются на сервер в России (152-ФЗ)</span></div>
  </nav>
  <p class="muted foot-note">Материалы блога носят справочный характер. Законы и цены меняются — сверяйтесь с первоисточниками и консультируйтесь с бухгалтером или юристом.</p>
  <p class="muted foot-note">Оплата банковскими картами «Мир», Visa, Mastercard и через СБП — платёжный сервис Robokassa</p>
  <p class="muted foot-req">ИП Бикоев Константин Николаевич · ИНН 151211052290 · ОГРНИП 326150000028364</p>
  <p class="muted foot-req">Поддержка: <a href="mailto:zalpos@mail.ru">zalpos@mail.ru</a>, чат на сайте и в кабинете · <a href="/kontakty/">Контакты и документы</a></p>
</div></footer>
</body>
</html>
`;
}

function ldJson(obj) {
  return `<script type="application/ld+json">${JSON.stringify(obj).replace(/</g, '\\u003c')}</script>\n`;
}

function postCard(p) {
  return `<article class="card">
  <p class="meta"><time datetime="${p.date}">${humanDate(p.date)}</time>${p.tags[0] ? ` · <a href="/blog/tema/${slugify(p.tags[0])}/">${esc(p.tags[0])}</a>` : ''}</p>
  <h2><a href="/blog/${p.slug}/">${typo(esc(p.title))}</a></h2>
  <p>${typo(esc(p.description))}</p>
</article>`;
}

function pager(page, pages, base) {
  if (pages <= 1) return '';
  const href = (n) => (n === 1 ? base : `${base}page/${n}/`);
  const links = [];
  if (page > 1) links.push(`<a rel="prev" href="${href(page - 1)}">← Новее</a>`);
  links.push(`<span>Страница ${page} из ${pages}</span>`);
  if (page < pages) links.push(`<a rel="next" href="${href(page + 1)}">Раньше →</a>`);
  return `<nav class="pager">${links.join('')}</nav>`;
}

const CTA = `<aside class="cta">
  <p>${BRAND} — касса и управление заведением: карта зала, оплата и фискальные чеки, склад, брони, бонусы и приложение гостя. Подходит кофейне, ресторану и сети из десятков точек. Касса на Android и Windows, веб-касса для iPhone и iPad, кабинет в браузере. 7 дней бесплатно, карта не нужна.</p>
  <a class="btn" href="/">Подключить бесплатно на zalpos.ru</a>
  <a class="btn btn-ghost" href="/?to=demo">Потыкать живую кассу на сайте</a>
  <p class="cta-links"><a href="/?to=calc">Посчитать выгоду за год</a> · <a href="/podpiska/#tarify">Сравнить тарифы</a> · <a href="/guide/">Как всё устроено</a></p>
</aside>`;

/** Дней пробного периода — из тарифов. */
function trialOf(plans) {
  return Number((plans || catalogPlans()).find((p) => Number(p.trialDays) > 0)?.trialDays) || 7;
}

/** «Читайте также»: заголовок и дата, как список ссылок. */
function relatedBlock(list) {
  return `<section class="related"><p class="block-title">Читайте также</p>${list.map((p) => `
  <a class="rel" href="/blog/${p.slug}/"><span>${typo(esc(p.title))}</span><time datetime="${p.date}">${humanDate(p.date)}</time></a>`).join('')}
</section>`;
}

function readingMinutes(text) {
  return Math.max(2, Math.round(text.split(/\s+/).length / 180));
}

// ---------- инструкция и частые вопросы ----------
// В кабинете они живут за «#/guide» и «#/faq» — такие адреса поисковики не
// видят. Здесь те же тексты (saas/console/guide.js и FAQ_ITEMS в
// console.js) — обычными страницами /guide/… и /faq/ для поиска.

// Живые иллюстрации инструкции (guide-scenes.js, как в кабинете): стили
// и проигрыватель грузятся только на страницах статей со сценой.
const GUIDE_VIDEO_HEAD = `<link rel="stylesheet" href="/guide.css">
<script type="module">import('/guide-scenes.js').then((m) => document.querySelectorAll('figure.gx[data-scene]').forEach((f) => m.mountScene(f))).catch(() => {});</script>
`;

/** Инструкция из saas/console/guide.js — только данные, без браузера. */
export function readGuide(file = path.join(CONSOLE, 'guide.js')) {
  const src = fs.readFileSync(file, 'utf8').replace(/^export const GUIDE =/m, 'GUIDE =');
  const ctx = { GUIDE: null };
  vm.runInNewContext(src, ctx, { timeout: 1000 });
  return Array.isArray(ctx.GUIDE) ? ctx.GUIDE : [];
}

/** Дополнения статей инструкции для сайта: saas/blog/guide-more/*.js,
 *  в каждом файле «export const MORE = { адрес: {...} }». В кабинете
 *  инструкция остаётся короткой (её грузит каждый владелец), а на сайте
 *  у статьи есть подробности: как это работает, примеры, частые ошибки.
 *  Поля: parts — [[заголовок, [абзацы; строка с «• » — пункт списка]]],
 *  faq — [[вопрос, ответ]] (добавляются к faq статьи). */
export function readGuideMore(dir = GUIDE_MORE_DIR) {
  const more = {};
  let files = [];
  try { files = fs.readdirSync(dir).filter((f) => f.endsWith('.js')).sort(); } catch (_) { return more; }
  for (const f of files) {
    const src = fs.readFileSync(path.join(dir, f), 'utf8').replace(/^export const MORE =/m, 'MORE =');
    const ctx = { MORE: null };
    vm.runInNewContext(src, ctx, { timeout: 1000 });
    for (const [slug, v] of Object.entries(ctx.MORE || {})) {
      if (more[slug]) throw new Error(`guide-more: «${slug}» описан дважды (${f})`);
      more[slug] = v;
    }
  }
  return more;
}

/** Абзацы дополнения: подряд идущие «• …» — одним списком. */
function moreBlocks(items) {
  const out = [];
  let list = null;
  for (const raw of items || []) {
    const t = String(raw);
    if (t.startsWith('• ')) {
      if (!list) { list = []; out.push(list); }
      list.push(`<li>${uiText(t.slice(2))}</li>`);
    } else {
      list = null;
      out.push(`<p>${uiText(t)}</p>`);
    }
  }
  return out.map((x) => (Array.isArray(x) ? `<ul>${x.join('')}</ul>` : x)).join('\n');
}

/** Страницы под вид заведения и «Переезд» — saas/blog/landings.js. */
export function readLandings(file = LANDINGS_FILE) {
  let src;
  try { src = fs.readFileSync(file, 'utf8'); } catch (_) { return []; }
  const ctx = { LANDINGS: null };
  vm.runInNewContext(src.replace(/^export const LANDINGS =/m, 'LANDINGS ='), ctx, { timeout: 1000 });
  return Array.isArray(ctx.LANDINGS) ? ctx.LANDINGS.filter((l) => l && /^[a-z0-9/-]+$/.test(l.slug || '')) : [];
}

/** Страницы интеграций — saas/blog/integrations.js. */
export function readIntegrations(file = INTEGRATIONS_FILE) {
  let src;
  try { src = fs.readFileSync(file, 'utf8'); } catch (_) { return []; }
  const ctx = { INTEGRATIONS: null };
  vm.runInNewContext(src.replace(/^export const INTEGRATIONS =/m, 'INTEGRATIONS ='), ctx, { timeout: 1000 });
  return Array.isArray(ctx.INTEGRATIONS) ? ctx.INTEGRATIONS.filter((x) => x && /^[a-z0-9-]+$/.test(x.slug || '')) : [];
}

/** Ссылки «Для кого» в подвале — одни и те же на всех страницах. */
function landingLinks() {
  try { return readLandings().filter((l) => !l.unlisted).map((l) => `<a href="/${l.slug}/">${esc(l.nav)}</a>`).join(''); } catch (_) { return ''; }
}

/** Частые вопросы кабинета: массив FAQ_ITEMS в console.js — чистые литералы. */
export function readFaq(file = path.join(CONSOLE, 'console.js')) {
  const src = fs.readFileSync(file, 'utf8');
  const start = src.indexOf('const FAQ_ITEMS = [');
  if (start < 0) return [];
  const from = src.indexOf('[', start);
  const end = src.indexOf('\n];', from);
  if (end < 0) return [];
  try {
    const items = vm.runInNewContext(`(${src.slice(from, end + 2)})`, {}, { timeout: 500 });
    return Array.isArray(items) ? items.filter((i) => i && i.q && i.a) : [];
  } catch (_) {
    return [];
  }
}

/** Текст статьи: названия кнопок в «ёлочках» — жирным, как в кабинете. */
function uiText(s) {
  let out = esc(String(s || ''));
  for (let prev = ''; prev !== out;) {
    prev = out;
    out = out.replace(/«([^«»]+)»/g, '<b>$1</b>');
  }
  return typo(out);
}

/** Адреса статей инструкции: /guide/<slug>/, без повторов. */
export function guideArticles(guide) {
  const used = new Set();
  const list = [];
  for (const sec of guide) {
    for (const it of sec.items || []) {
      let slug = slugify(it.url || it.title) || `${sec.id}-${list.length + 1}`;
      if (used.has(slug)) slug = `${slug}-${sec.id}`;
      used.add(slug);
      list.push({ sec, it, slug });
    }
  }
  return list;
}

/** Дата изменения страницы справки — по её содержимому: пересобрали без
 *  правок — дата прежняя. Поисковики (Google особенно) доверяют lastmod,
 *  только когда он меняется вместе со страницей. Состояние — в
 *  out/.help-lastmod.json (файлы с точкой хостинг не отдаёт). */
function lastmodKeeper(out, today) {
  const file = path.join(out, '.help-lastmod.json');
  let prev = {};
  try { prev = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (_) {}
  const next = {};
  return {
    stamp(url, html) {
      const hash = crypto.createHash('sha1').update(html).digest('hex').slice(0, 16);
      const old = prev[url];
      const lastmod = old && old.hash === hash ? old.lastmod : today;
      next[url] = { hash, lastmod };
      return lastmod;
    },
    save() { fs.writeFileSync(file, JSON.stringify(next, null, 1)); },
  };
}

function buildHelpPages({ out, today, plans }) {
  const urls = [];
  // Опубликованные сравнения с другими системами — для страницы «Аналоги»
  // и файлов для ИИ-поисковиков (будущие посты не показываем).
  const comparisons = readPosts().filter((p) => p.date <= today && /^(zalpos-vs-|alternativa-|sravnenie-)/.test(p.slug))
    .sort((a, b) => a.slug.localeCompare(b.slug)).map((p) => ({ title: p.title, href: `/blog/${p.slug}/` }));
  const keep = lastmodKeeper(out, today);
  // Страница и её адрес в карте сайта: дата — по содержимому.
  const page = (dir, rel, url, html, priority) => {
    const f = path.join(dir, rel);
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.writeFileSync(f, html);
    urls.push({ loc: url, lastmod: keep.stamp(url, html), priority });
  };
  const guideDir = path.join(out, 'guide');
  const faqDir = path.join(out, 'faq');
  for (const d of [guideDir, faqDir]) fs.rmSync(d, { recursive: true, force: true });
  const back = { href: '/guide/', wide: 'Вся инструкция', narrow: 'Инструкция' };
  const appCta = `<aside class="cta">
  <p>Вся инструкция ${BRAND} — с живыми видео: как выглядит каждый экран и куда нажимать, на телефоне и планшете. В кабинете — ещё и поиск по ней.</p>
  <a class="btn" href="/#/guide">Открыть инструкцию с видео</a>
  <a class="btn btn-ghost" href="/">Подключить бесплатно</a>
</aside>`;

  const guide = readGuide();
  const arts = guideArticles(guide);
  const more = readGuideMore();
  if (arts.length) {
    // Главная инструкции: разделы и статьи.
    const intro = `Инструкция по ${BRAND}: как подключить заведение, поставить кассу на Android и Windows, вести зал, заказы, оплату, склад, смены и зарплату, работать с гостями и бонусами.`;
    const body = `<nav class="crumbs"><a href="/">Главная</a> / Инструкция</nav>
<header class="list-head"><h1>Инструкция ${BRAND}</h1><p>${typo(esc(intro))}</p></header>
${guide.map((sec) => `<section class="guide-sec">
  <h2>${typo(esc(sec.title))}</h2>${sec.lead ? `\n  <p class="muted">${typo(esc(sec.lead))}</p>` : ''}
  <ul class="guide-list">${arts.filter((a) => a.sec === sec).map((a) => `<li><a href="/guide/${a.slug}/">${typo(esc(a.it.title))}</a></li>`).join('')}</ul>
</section>`).join('\n')}
${appCta}`;
    page(guideDir, 'index.html', `${SITE}/guide/`, layout({
      title: `Инструкция ${BRAND}: касса, зал, склад и гости`,
      description: intro,
      canonical: `${SITE}/guide/`,
      body,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.8');

    for (const a of arts) {
      const { sec, it } = a;
      const url = `${SITE}/guide/${a.slug}/`;
      const text = [it.intro, ...(it.steps || [])].filter(Boolean).join(' ');
      const description = (text.replace(/\s+/g, ' ').slice(0, 150).replace(/\s\S*$/, '') || it.title) + '…';
      const steps = it.steps || [];
      const extra = more[a.slug] || {};
      const faqAll = [...(it.faq || []), ...(extra.faq || [])];
      const head = ldJson({
        '@context': 'https://schema.org',
        '@type': 'HowTo',
        name: it.title,
        description,
        inLanguage: 'ru-RU',
        step: steps.map((st, i) => ({ '@type': 'HowToStep', position: i + 1, text: String(st).replace(/[«»]/g, '"') })),
      }) + ldJson({
        '@context': 'https://schema.org',
        '@type': 'BreadcrumbList',
        itemListElement: [
          { '@type': 'ListItem', position: 1, name: BRAND, item: `${SITE}/` },
          { '@type': 'ListItem', position: 2, name: 'Инструкция', item: `${SITE}/guide/` },
          { '@type': 'ListItem', position: 3, name: it.title, item: url },
        ],
      }) + (faqAll.length ? ldJson({
        '@context': 'https://schema.org',
        '@type': 'FAQPage',
        mainEntity: faqAll.map(([q, ans]) => ({ '@type': 'Question', name: String(q).replace(/[«»]/g, '"'), acceptedAnswer: { '@type': 'Answer', text: String(ans).replace(/[«»]/g, '"') } })),
      }) : '');
      const near = arts.filter((x) => x.sec === sec && x !== a).slice(0, 6);
      const body = `<nav class="crumbs"><a href="/">Главная</a> / <a href="/guide/">Инструкция</a> / ${esc(sec.title)}</nav>
<article class="post">
  <h1>${typo(esc(it.title))}</h1>
${it.where ? `  <p class="meta">Где: ${uiText(it.where)}</p>\n` : ''}${it.scene ? `  <figure class="gx guide-video" data-scene="${esc(it.scene)}"><noscript>Включите JavaScript, чтобы посмотреть, куда нажимать.</noscript></figure>
  <p class="guide-video-cap">Анимация: куда нажимать — так это выглядит в кассе и кабинете.</p>\n` : ''}  <div class="content">
${it.intro ? `<p>${uiText(it.intro)}</p>\n` : ''}${steps.length ? `<ol>${steps.map((st) => `<li>${uiText(st)}</li>`).join('')}</ol>\n` : ''}${(it.tips || []).map((t) => `<blockquote><p>${uiText(t)}</p></blockquote>`).join('\n')}
${(extra.parts || []).map(([h, items]) => `<h2>${uiText(h)}</h2>\n${moreBlocks(items)}`).join('\n')}
${faqAll.length ? `<h2>Частые вопросы</h2>\n${faqAll.map(([q, ans]) => `<h3>${uiText(q)}</h3>\n<p>${uiText(ans)}</p>`).join('\n')}` : ''}
  </div>
</article>
${near.length ? `<section class="related"><p class="block-title">${esc(sec.title)}: ещё по теме</p>${near.map((x) => `
  <a class="rel" href="/guide/${x.slug}/"><span>${typo(esc(x.it.title))}</span></a>`).join('')}
</section>` : ''}
${appCta}`;
      page(guideDir, `${a.slug}/index.html`, url, layout({
        title: `${it.title} — инструкция ${BRAND}`,
        description,
        canonical: url,
        body,
        extraHead: head + (it.scene ? GUIDE_VIDEO_HEAD : ''),
        back,
      }), '0.6');
    }
  }

  const faq = readFaq().map((f) => ({ ...f, g: f.g || 'Другое' }));
  if (faq.length) {
    const order = ['Тарифы и оплата', 'Начало работы и техника', 'Чеки, налоги и маркировка', 'Склад и деньги', 'Гости и доставка', 'Данные и безопасность'];
    const groups = [...new Set([...order, ...faq.map((f) => f.g)])].filter((g) => faq.some((f) => f.g === g));
    const intro = `Ответы на частые вопросы о ${BRAND}: пробный период и оплата, устройства и установка кассы, онлайн-касса и 54-ФЗ, данные гостей, перенос из другой программы.`;
    const head = ldJson({
      '@context': 'https://schema.org',
      '@type': 'FAQPage',
      mainEntity: faq.map((f) => ({ '@type': 'Question', name: f.q, acceptedAnswer: { '@type': 'Answer', text: f.a } })),
    });
    const body = `<nav class="crumbs"><a href="/">Главная</a> / Частые вопросы</nav>
<header class="list-head"><h1>Частые вопросы о ${BRAND}</h1><p>${typo(esc(intro))}</p></header>
<nav class="topics">${groups.map((g, i) => `<a href="#t${i + 1}">${esc(g)} <span>${faq.filter((f) => f.g === g).length}</span></a>`).join('')}</nav>
<div class="content">
${groups.map((g, i) => `<h2 id="t${i + 1}">${esc(g)}</h2>
${faq.filter((f) => f.g === g).map((f) => `<details class="qa"><summary><h3>${uiText(f.q)}</h3></summary><p>${uiText(f.a)}</p></details>`).join('\n')}
${i % 2 ? `<p class="faq-cta"><a class="btn" href="/#/signup">Попробовать ${trialOf(plans)} дней бесплатно</a><span>Без карты, перенос меню и склада — бесплатно</span></p>` : ''}`).join('\n')}
</div>
${appCta.replace('эта инструкция', 'есть подробная инструкция').replace('Открыть инструкцию с видео', 'Инструкция с видео')}`;
    page(faqDir, 'index.html', `${SITE}/faq/`, layout({
      title: `Частые вопросы о ${BRAND}`,
      description: intro,
      canonical: `${SITE}/faq/`,
      body,
      extraHead: head,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.7');
  }
  // Страницы под вид заведения и «Переезд на ZalPOS».
  const landings = readLandings();
  const trialDays = trialOf(plans);
  const startPrice = Math.min(...(plans || catalogPlans()).filter((p) => !p.isChainPlan && Number(p.priceRub) > 0).map((p) => Number(p.priceRub)), Infinity);
  // Старые страницы — заново. Только свои папки: блог, инструкцию и файлы
  // кабинета в той же папке сайта не трогаем.
  const KEEP = new Set(['blog', 'guide', 'faq', 'fonts', 'vendor', 'demo-menu', 'map', 'app']);
  for (const top of new Set(landings.map((l) => l.slug.split('/')[0]))) {
    if (!KEEP.has(top)) fs.rmSync(path.join(out, top), { recursive: true, force: true });
  }
  for (const l of landings) {
    const url = `${SITE}/${l.slug}/`;
    const faqL = l.faq || [];
    const head = ldJson({
      '@context': 'https://schema.org',
      '@type': 'BreadcrumbList',
      itemListElement: [
        { '@type': 'ListItem', position: 1, name: BRAND, item: `${SITE}/` },
        { '@type': 'ListItem', position: 2, name: l.h1, item: url },
      ],
    }) + (faqL.length ? ldJson({
      '@context': 'https://schema.org',
      '@type': 'FAQPage',
      mainEntity: faqL.map(([q, ans]) => ({ '@type': 'Question', name: String(q).replace(/[«»]/g, '"'), acceptedAnswer: { '@type': 'Answer', text: String(ans).replace(/[«»]/g, '"') } })),
    }) : '');
    const cta = l.cta === 'move'
      ? `<aside class="cta">
  <p>Пришлите выгрузку или фото меню — перенесём за вас бесплатно. После регистрации откройте в кабинете «Поддержку» и напишите «Перенесите за меня».</p>
  <a class="btn" href="/#/signup">Перенесите за меня</a>
  <a class="btn btn-ghost" href="/guide/perenos-dannyh-iz-drugoy-kassy/">Перенести самому</a>
</aside>`
      : `<aside class="cta">
  <p>Подключение — за вечер, пробный период бесплатный. Попробуйте демо-кассу на своём телефоне или компьютере.</p>
  <a class="btn" href="/">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/pereezd/">Переезд с другой кассы</a>
</aside>`;
    const others = landings.filter((x) => x !== l && !x.unlisted);
    if (Array.isArray(l.cards) && Array.isArray(l.checklist)) {
      // Страница формата: первый экран, сценарии карточками, «всё включено»
      // в 4 колонки (на телефоне — раскрывающиеся списки), вопросы, призыв.
      const daysWord = trialDays % 10 === 1 && trialDays % 100 !== 11 ? 'день' : trialDays % 10 >= 2 && trialDays % 10 <= 4 && (trialDays % 100 < 10 || trialDays % 100 >= 20) ? 'дня' : 'дней';
      const trialBtn = `<a class="btn" href="/#/signup">Попробовать ${trialDays} ${daysWord} бесплатно</a>`;
      const moveBtn = '<a class="btn btn-ghost" href="/pereezd/">Переезд с другой кассы</a>';
      // Витрина первого экрана: события смены из бейджей карточек.
      const stage = l.cards.slice(0, 4).map(([badge], i) => `
        <li style="--i:${i}"><time>${['21:02', '21:09', '21:17', '21:26'][i]}</time><span>${esc(badge)}</span></li>`).join('');
      // Бенто: первая карточка широкая, последняя добирает строку до конца.
      const nCards = l.cards.length;
      const rem = (nCards - 2) % 3;
      // 6 карточек: первая — 2×2, остальные ровно заполняют сетку 3×3.
      const tall = nCards % 3 === 0;
      const span = (i) => (i === 0 ? 2 : !tall && i === nCards - 1 && nCards > 2 ? (rem === 1 ? 3 : rem === 2 ? 2 : 1) : 1);
      const facts = [
        Number.isFinite(startPrice) ? [`${startPrice.toLocaleString('ru-RU').replace(/ /g, ' ')}&nbsp;₽`, 'в месяц — все модули с первого тарифа'] : ['Всё включено', 'модули без доплат с первого тарифа'],
        [`${trialDays}&nbsp;${daysWord}`, 'бесплатно, без привязки карты'],
        ['Без сети', 'касса продаёт, очередь уходит, когда связь вернётся'],
        ['В России', 'сервер и данные гостей — по 152-ФЗ'],
      ];
      const fmtBody = `<nav class="crumbs"><a href="/">Главная</a> / ${esc(l.kicker || l.h1)}</nav>
<article class="post fmt">
  <header class="fmt-hero">
    <div class="fmt-hero-text">
      ${l.kicker ? `<p class="fmt-kicker">${esc(l.kicker)}</p>` : ''}
      <h1>${typo(esc(l.h1))}</h1>
      <p class="fmt-lead">${uiText(l.lead)}</p>
      <div class="fmt-cta">${trialBtn}${moveBtn}</div>
      <p class="fmt-note">Без привязки карты · всё включено с первого тарифа · перенос меню бесплатно</p>
    </div>
    <figure class="fmt-stage" aria-hidden="true">
      <div class="fmt-stage-top"><span><i></i>Смена идёт</span><b>Пятница</b></div>
      <ol>${stage}
      </ol>
      <div class="fmt-stage-sum"><span>Выручка смены</span><b>184&nbsp;320&nbsp;₽</b></div>
    </figure>
  </header>
  <ul class="fmt-facts">${facts.map(([b, t]) => `<li><b>${b}</b><span>${t}</span></li>`).join('')}</ul>
  <section class="fmt-sec">
    <p class="fmt-eyebrow">Сценарии</p>
    <h2>Главные фишки для вашего формата</h2>
    <div class="fmt-cards">${l.cards.map(([badge, h, t], i) => `
      <div class="fmt-card${i === 0 ? ` fmt-card-lead${tall ? ' fmt-tall' : ''}` : ''}" style="--span:${span(i)}"><div class="fmt-card-top"><span class="fmt-no">${String(i + 1).padStart(2, '0')}</span><span class="fmt-badge"><i aria-hidden="true"></i>${esc(badge)}</span></div><h3>${typo(esc(h))}</h3><p>${uiText(t)}</p></div>`).join('')}
    </div>
  </section>
  <section class="fmt-sec">
    <p class="fmt-eyebrow">Всё в одной подписке</p>
    <h2>Всё, что уже включено для ${esc(l.format || l.kicker || '')}</h2>
    <p class="fmt-sub">С первого тарифа, без доплат за модули. Включайте то, что нужно, остальное не мешает.</p>
    <div class="fmt-check">${l.checklist.map(([h, items], i) => `
      <details class="fmt-col"${i === 0 ? ' open' : ' data-open'}><summary><span>${typo(esc(h))}</span><small>${items.length}</small></summary>
        <ul>${items.map((x) => `<li>${uiText(x)}</li>`).join('')}</ul></details>`).join('')}
    </div>
    <p class="fmt-more"><a href="/vozmozhnosti/">Все возможности</a><a href="/integracii/">Интеграции</a><a href="/podpiska/">Что входит в подписку</a></p>
  </section>
${faqL.length ? `  <section class="fmt-sec fmt-faq-sec">
    <p class="fmt-eyebrow">Вопросы</p>
    <h2>Частые вопросы</h2>
    <div class="fmt-faq">
${faqL.map(([q, ans], i) => `      <details${i === 0 ? ' open' : ''}><summary><h3>${uiText(q)}</h3></summary><p>${uiText(ans)}</p></details>`).join('\n')}
    </div>
  </section>` : ''}
</article>
<aside class="fmt-final">
  <p class="fmt-final-h">Подключите за вечер — и проверьте в работе</p>
  <p>Пробный период бесплатный, касса ставится на ваши телефоны, планшеты и компьютеры. Меню, склад и гостей из прежней программы перенесём бесплатно.</p>
  <div class="fmt-cta">${trialBtn}${moveBtn}</div>
</aside>
<script>(function(){if(!window.matchMedia||!matchMedia('(min-width: 720px)').matches)return;document.querySelectorAll('.fmt-col[data-open]').forEach(function(d){d.open=true})})()</script>
<section class="fmt-rel"><p class="fmt-eyebrow">Ещё о ${BRAND}</p><div>${others.map((x) => `
  <a href="/${x.slug}/"><span>${typo(esc(x.nav || x.h1))}</span><i aria-hidden="true">→</i></a>`).join('')}
  <a href="/guide/"><span>Инструкция</span><i aria-hidden="true">→</i></a></div>
</section>`;
      page(out, `${l.slug}/index.html`, url, layout({
        title: l.title, description: l.description, canonical: url, body: fmtBody, extraHead: head,
        back: { href: '/', wide: 'На главную', narrow: 'Главная' },
      }), '0.9');
      // Прежние адреса: страница сразу уводит на новый (поисковики считают
      // мгновенный refresh постоянным переездом), в карту сайта не входит.
      for (const old of l.oldSlugs || []) {
        if (!/^[a-z0-9/-]+$/.test(old) || old === l.slug) continue;
        const f = path.join(out, old, 'index.html');
        fs.mkdirSync(path.dirname(f), { recursive: true });
        fs.writeFileSync(f, `<!DOCTYPE html>
<html lang="ru"><head><meta charset="utf-8"><title>${esc(l.h1)} — ${BRAND}</title>
<meta name="robots" content="noindex, follow">
<link rel="canonical" href="${url}">
<meta http-equiv="refresh" content="0; url=/${l.slug}/">
<script>location.replace('/${l.slug}/' + location.search + location.hash)</script>
</head><body><p>Страница переехала: <a href="/${l.slug}/">${esc(l.h1)}</a></p></body></html>
`);
      }
      continue;
    }
    const body = `<nav class="crumbs"><a href="/">Главная</a> / ${esc(l.h1)}</nav>
<article class="post">
  <h1>${typo(esc(l.h1))}</h1>
  <div class="content">
<p class="lead">${uiText(l.lead)}</p>
${(l.parts || []).map(([h, items]) => `<h2>${uiText(h)}</h2>\n${moreBlocks(items)}`).join('\n')}
${l.comparisons && comparisons.length ? `<h2>${uiText(l.comparisons)}</h2>\n<ul>${comparisons.map((c) => `<li><a href="${c.href}">${typo(esc(c.title))}</a></li>`).join('')}</ul>` : ''}
${faqL.length ? `<h2>Частые вопросы</h2>\n${faqL.map(([q, ans]) => `<h3>${uiText(q)}</h3>\n<p>${uiText(ans)}</p>`).join('\n')}` : ''}
  </div>
</article>
${cta}
<section class="related"><p class="block-title">Ещё о ${BRAND}</p>${others.map((x) => `
  <a class="rel" href="/${x.slug}/"><span>${typo(esc(x.h1))}</span></a>`).join('')}
  <a class="rel" href="/guide/"><span>Инструкция ${BRAND}</span></a>
</section>`;
    page(out, `${l.slug}/index.html`, url, layout({
      title: l.title,
      description: l.description,
      canonical: url,
      body,
      extraHead: head,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.9');
  }
  // Каталог шаблонов подключений (saas-gateway/connectors-catalog.js) — списком
  // на /integracii/, чтобы поиск и ИИ видели каждую систему по названию.
  let connectors = [];
  try { connectors = createRequire(import.meta.url)(path.join(SAAS, '..', 'saas-gateway', 'connectors-catalog.js')).CATALOG || []; } catch (_) { connectors = []; }
  const CONN_SLUG = { pms: 'oteli', skud: 'skud', budget: 'byudzhetirovanie', accounting: 'buhgalteriya', crm: 'crm', marketing: 'marketing', bi: 'bi', stock: 'sklad', loyalty: 'loyalnost', booking: 'bronirovanie', reviews: 'otzyvy', chat: 'messendzhery', hr: 'personal', platform: 'platformy', custom: 'svoy-server' };
  const connCatUrl = (catName) => { const c = connectors.find((x) => x.catName === catName); return `/integracii/podklyuchenie/${CONN_SLUG[c && c.cat] || (c && c.cat)}/`; };
  const connGroups = new Map();
  for (const c of connectors) { if (!connGroups.has(c.catName)) connGroups.set(c.catName, []); connGroups.get(c.catName).push(c.name); }
  const connHtml = connectors.length ? `<h2 id="katalog">Каталог подключений: ${connectors.length} систем</h2>
<p>Кроме встроенных интеграций выше, в кабинете есть каталог готовых шаблонов подключений: Кабинет · «Настройки» → «Коннекторы». Шаблон уже знает, какие события ${BRAND} отправляет системе (чеки, смены, брони, доставка, итоги дня) и что принимает от неё. Поля API у разных систем отличаются, поэтому при первом подключении их сверяют один раз. Ещё сотни сервисов подключаются через российские платформы интеграций Albato и ApiX-Drive, а также через открытый API и вебхуки. Всё входит в подписку.</p>
${[...connGroups].map(([cat, names]) => `<h3>${esc(cat)}</h3>\n<p>${names.map(esc).join(', ')}. <a href="${connCatUrl(cat)}">Как подключить →</a></p>`).join('\n')}` : '';
  // Интеграции — по странице на каждую, с прямым ответом «Да, есть»: так
  // ИИ-помощники и поиск находят ответ на «есть ли у ZalPOS ЕГАИС».
  const integrations = readIntegrations();
  const artByTitle = new Map(arts.map((a) => [a.it.title, a]));
  const intDir = path.join(out, 'integracii');
  fs.rmSync(intDir, { recursive: true, force: true });
  const intQ = (x) => `Есть ли в ${BRAND} интеграция с ${x.name}?`;
  const intFaq = (list) => ldJson({
    '@context': 'https://schema.org',
    '@type': 'FAQPage',
    mainEntity: list.map((x) => ({ '@type': 'Question', name: intQ(x).replace(/[«»]/g, '"'), acceptedAnswer: { '@type': 'Answer', text: x.answer.replace(/[«»]/g, '"') } })),
  });
  if (integrations.length) {
    const url = `${SITE}/integracii/`;
    const body = `<nav class="crumbs"><a href="/">Главная</a> / Интеграции</nav>
<article class="post">
  <h1>Интеграции ${BRAND}</h1>
  <div class="content">
<p class="lead">${connectors.length ? `Более 150 готовых подключений: встроенные интеграции и каталог из ${connectors.length} шаблонов. ` : ''}С чем работает касса ${BRAND}: ЕГАИС, «Честный знак» и ТС ПИоТ, «Меркурий», онлайн-кассы АТОЛ и OrangeData, банки и СБП, Яндекс Еда и Купер, своя доставка, 1С, Диадок и СБИС, Telegram и MAX, телефония, оборудование, открытый API. Всё входит в подписку, подключает заведение само.</p>
${integrations.map((x) => `<h2><a href="/integracii/${x.slug}/">${esc(x.name)}</a></h2>\n<p>${uiText(x.answer)}</p>`).join('\n')}
${connHtml}
  </div>
</article>
<aside class="cta">
  <p>Пробный период — бесплатно, карта не нужна.</p>
  <a class="btn" href="/">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/podpiska/">Что входит в подписку</a>
</aside>`;
    page(out, 'integracii/index.html', url, layout({
      title: `Интеграции ${BRAND}: ЕГАИС, Честный знак, банки, 1С, Яндекс Еда`,
      description: `${BRAND} работает с ЕГАИС, «Честным знаком», «Меркурием», АТОЛ и OrangeData, банками и СБП, Яндекс Едой и Купером, 1С, Диадоком и СБИС, Telegram и MAX.`,
      canonical: url,
      body,
      extraHead: intFaq(integrations),
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.9');
  }
  for (const x of integrations) {
    const url = `${SITE}/integracii/${x.slug}/`;
    const guideArts = (x.guide || []).map((t) => artByTitle.get(t)).filter(Boolean);
    const video = guideArts.find((a) => a.it.scene);
    const body = `<nav class="crumbs"><a href="/">Главная</a> / <a href="/integracii/">Интеграции</a> / ${esc(x.name)}</nav>
<article class="post">
  <h1>${typo(esc(x.h1))}</h1>
  <div class="content">
<p class="lead">${uiText(x.answer)}</p>
<h2>Что умеет</h2>
<ul>${(x.points || []).map((t) => `<li>${uiText(t)}</li>`).join('')}</ul>
${video ? `<figure class="gx guide-video" data-scene="${esc(video.it.scene)}"></figure>\n<p class="guide-video-cap">Анимация: как это выглядит в ${BRAND}.</p>` : ''}
${guideArts.map((a) => `<h2>${uiText(a.it.title)}</h2>
${a.it.where ? `<p class="meta">Где: ${uiText(a.it.where)}</p>` : ''}
${a.it.intro ? `<p>${uiText(a.it.intro)}</p>` : ''}
${(a.it.steps || []).length ? `<ol>${a.it.steps.map((st) => `<li>${uiText(st)}</li>`).join('')}</ol>` : ''}
<p><a href="/guide/${a.slug}/">Подробная инструкция: ${esc(a.it.title)}</a></p>`).join('\n')}
<h2>Частый вопрос</h2>
<h3>${esc(intQ(x))}</h3>
<p>${uiText(x.answer)}</p>
  </div>
</article>
<section class="related"><p class="block-title">Другие интеграции</p>${integrations.filter((y) => y !== x).map((y) => `
  <a class="rel" href="/integracii/${y.slug}/"><span>${esc(y.name)}</span></a>`).join('')}
</section>
<aside class="cta">
  <p>Интеграция входит в подписку ${BRAND}, без доплаты за модуль. Пробный период — бесплатно.</p>
  <a class="btn" href="/">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/podpiska/">Что входит в подписку</a>
</aside>`;
    page(out, `integracii/${x.slug}/index.html`, url, layout({
      title: `${x.h1} — ${BRAND}`.replace(/ — ZalPOS$/, '').slice(0, 110),
      description: x.answer.slice(0, 158).replace(/\s\S*$/, '') + '…',
      canonical: url,
      body,
      extraHead: intFaq([x]) + ldJson({
        '@context': 'https://schema.org',
        '@type': 'BreadcrumbList',
        itemListElement: [
          { '@type': 'ListItem', position: 1, name: BRAND, item: `${SITE}/` },
          { '@type': 'ListItem', position: 2, name: 'Интеграции', item: `${SITE}/integracii/` },
          { '@type': 'ListItem', position: 3, name: x.name, item: url },
        ],
      }) + (video ? GUIDE_VIDEO_HEAD : ''),
      back: { href: '/integracii/', wide: 'Все интеграции', narrow: 'Интеграции' },
    }), '0.8');
  }

  // Инструкции по подключению каталога коннекторов — по странице на группу
  // систем (/integracii/podklyuchenie/<группа>/): что уходит и что приходит у
  // каждой системы, шаги в кабинете, безопасность. Поля API самих систем не
  // выдумываем — их сверяют по документации системы при подключении.
  if (connectors.length) {
    const CAT_SLUG = CONN_SLUG;
    const EV = { 'order.closed': 'закрытые чеки', 'order.refunded': 'возвраты', 'shift.closed': 'закрытые смены (Z-отчёт)', 'reservation.created': 'новые брони', 'reservation.updated': 'изменения броней', 'delivery.status': 'статусы доставки', 'stoplist.changed': 'стоп-лист', 'stock.low': 'низкий остаток на складе', 'review.created': 'оценки гостей', 'finance.daily': 'итоги дня', 'ledger.month': 'итоги месяца по счетам' };
    const ACC = { skud: 'проходы по картам и кодам', pms: 'заезды и выезды номеров', expense: 'расходы', entry: 'бухгалтерские проводки' };
    const AUTH = { bearer: 'ключ API (заголовок Authorization: Bearer)', header: 'ключ в своём заголовке (например, X-Api-Key)', basic: 'логин и пароль', none: 'без ключа', sign: 'секретный адрес приёма или подпись' };
    const MODE = { out: 'ZalPOS отправляет', in: 'система присылает в ZalPOS', both: 'обмен в обе стороны', api: 'система сама читает открытый API ZalPOS' };
    const cats = [...new Set(connectors.map((c) => c.cat))];
    const pageOf = (cat) => `/integracii/podklyuchenie/${CAT_SLUG[cat] || cat}/`;
    const STEPS = {
      out: ['В кабинете системы найдите раздел API, вебхуков или интеграций и скопируйте адрес для входящих данных и ключ (токен).', 'Кабинет ZalPOS → «Настройки» → «Коннекторы» → найдите систему по названию и нажмите на неё.', 'Вставьте адрес в поле «Куда отправлять (адрес из кабинета системы)», выберите «Авторизацию» и вставьте «Ключ / токен системы».', 'Отметьте «События»: что ZalPOS будет отправлять. Нажмите «Подключить».', 'Нажмите «Проверить» — ZalPOS отправит тестовое событие. Убедитесь в кабинете системы, что оно дошло.'],
      in: ['Кабинет ZalPOS → «Настройки» → «Коннекторы» → найдите систему по названию и нажмите «Подключить».', 'ZalPOS покажет «Адрес приёма» и «Секрет приёма» — один раз. Скопируйте оба и нажмите «Я сохранил».', 'В настройках системы найдите HTTP-уведомления (вебхуки, «вызов URL») и вставьте адрес приёма. Секрет укажите в заголовке Authorization: Bearer … или используйте подпись X-ZalPOS-Signature.', 'Сделайте тестовое действие в системе и проверьте, что данные появились в ZalPOS.', 'Если адрес попал в чужие руки — «Новый адрес приёма»: старый перестаёт работать сразу.'],
      api: ['Кабинет ZalPOS → «Настройки» → «Открытый API» → создайте ключ. Он показывается один раз — сохраните его.', 'В системе отчётов добавьте источник данных по HTTP (REST/JSON) с адресом https://pii.zalpos.ru/saas/api/v1/… и ключом в заголовке.', 'Доступны продажи, смены, меню, стоп-лист, остатки, бухгалтерия и выгрузка для 1С — только чтение, без персональных данных гостей.', 'Запросы — по периодам до 31 дня, постранично по 500 строк; ограничение — 120 запросов в минуту на ключ.', 'Отозвать ключ можно в любой момент — доступ закроется сразу.'],
    };
    STEPS.both = [STEPS.out[0], STEPS.out[1], STEPS.out[2] + ' Если данные нужны только в одну сторону — адрес можно оставить пустым.', STEPS.out[3], 'После подключения ZalPOS покажет «Адрес приёма» и «Секрет приёма» — один раз. Впишите их в настройках системы, чтобы она присылала данные в ZalPOS.', STEPS.out[4]];
    const EXTRA = {
      pms: ['Назовите стол гостя отеля «Номер 214» — в закрытом чеке появится поле room, и отель добавит начисление на номер.', 'Отель может сам забрать начисления: GET адрес_приёма/charges?room=214 с секретом в заголовке Authorization.', 'Заезды и выезды из отеля видны в коннекторе на вкладке «Номера». Имена гостей ZalPOS от отеля не принимает.'],
      skud: ['Дешёвым контроллерам хватает одного адреса: он секретный и сам служит паролем.', 'Новые карты появятся в «Проходы и карты» → «Новые карты» — выберите, чей это сотрудник. Прошлые проходы этой карты тоже подпишутся.', 'Хранится только отпечаток кода карты и четыре последние цифры; фото и биометрию ZalPOS не принимает. Проходы старше 180 дней удаляются.'],
      budget: ['Итоги дня уходят каждое утро после 7:00 по времени заведения, итоги месяца по счетам — 3-го числа.', 'Расходы и проводки из системы приходят с её номером: повторная отправка ничего не задваивает.'],
      accounting: ['Для 1С есть отдельная встроенная интеграция «1С по сети» (OData) и выгрузка Excel для бухгалтера — их удобнее, чем коннектор.', 'Проводки из бухгалтерии приходят с номером системы — повтор не задваивает.'],
      reviews: ['Сама оценка гостя после визита встроена в ZalPOS: оценка 1–3 сразу приходит владельцу в бот, при 4–5 гостю предлагается оставить отзыв на Яндекс Картах или в 2ГИС.', 'Сводка оценок за 7, 30 и 90 дней — Кабинет · «Гости» → «Отзывы»; коннектор нужен, чтобы собрать отзывы всех точек в одном сервисе репутации.'],
      hr: ['Плановые и фактические смены сотрудников видны в Кабинет · «Команда» → «График смен»; опоздания и неявки ZalPOS отмечает сам.', 'Если проходы идут через СКУД, подключите и его — проходы по картам привяжутся к сотрудникам.', 'Официальные оклады, НДФЛ и взносы считаются в «Бухгалтерия» → «Налоги и календарь»; коннектор передаёт кадровой системе смены и итоги дня.'],
      chat: ['Уведомления заведения по-прежнему можно получать в боте заведения в Telegram или MAX — коннектор нужен, если команда работает в корпоративном мессенджере.', 'Сообщения приходят без персональных данных гостей: закрытая смена, низкий остаток, стоп-лист, оценки гостей.'],
      booking: ['Брони из сервиса бронирования удобно сверять с залом кассы: в событии есть дата, время, стол и число гостей.', 'Брони с сайта и карт ZalPOS принимает и сам — ссылка «Бронь стола» в Кабинет · «Настройки» → «Заказы и брони».'],
      loyalty: ['Бонусы, уровни, депозиты и подарки гостям уже встроены в ZalPOS; внешняя программа лояльности получает закрытые чеки для начисления и аналитики.', 'Чтобы не начислять бонусы дважды, выберите одну программу как основную.'],
      crm: ['В событиях нет имён и телефонов гостей — CRM получает суммы, позиции, брони и оценки, чтобы ставить задачи менеджерам и вести сделки.', 'Для банкетов и корпоративных заказов удобно создавать сделку по событию новой брони.'],
      marketing: ['События без персональных данных подходят для сквозной аналитики выручки по каналам и для отчётов об эффективности рекламы.', 'Источник заказа с сайта и соцсетей (сайт, карты, ВКонтакте, мессенджер, QR) передаётся в событиях доставки.'],
      stock: ['Накладные поставщиков удобнее загружать в ZalPOS напрямую: из Диадока и СБИС, файлом УПД или по фото.', 'Складская система получает закрытые чеки (что продано) и сигнал о низком остатке.'],
      bi: ['Данные отдаются в JSON по периодам по поясу заведения; деньги — в рублях с копейками.', 'Для бухгалтерских отчётов есть отдельные выгрузки: GET /api/v1/accounting (листы для 1С) и /api/v1/ledger (проводки).'],
      platform: ['В платформе создайте сценарий с входящим вебхуком, скопируйте его адрес и вставьте в коннектор ZalPOS.', 'Дальше платформа пересылает события куда нужно: в таблицы, CRM, мессенджеры, почту.'],
      custom: ['Каждое событие — JSON с подписью X-ZalPOS-Signature: t=…, v1=HMAC-SHA256(секрет, «t.тело»). Проверяйте подпись и время (±5 минут).', 'Тело запроса можно задать шаблоном с метками {{data.paid}}, {{data.room}} и т. п.'],
    };
    for (const cat of cats) {
      const list = connectors.filter((c) => c.cat === cat);
      const catName = list[0].catName || cat;
      const modes = [...new Set(list.map((c) => c.mode))];
      const url = SITE + pageOf(cat);
      const names = list.map((c) => c.name);
      const h1 = `Как подключить ${BRAND}: ${catName.replace(/\s*\(.*\)$/, '')}`;
      const sysHtml = list.map((c) => {
        const parts = [MODE[c.mode]];
        if ((c.events || []).length) parts.push(`ZalPOS отправляет: ${c.events.map((e) => EV[e] || e).join(', ')}`);
        if ((c.accepts || []).length) parts.push(`ZalPOS принимает: ${c.accepts.map((a) => ACC[a] || a).join(', ')}`);
        if (c.mode !== 'api') parts.push(`вход: ${AUTH[c.auth] || c.auth}`);
        return `<h3 id="${esc(c.id)}">${esc(c.name)}</h3>\n<p>${typo(esc(parts.join('. ')))}.</p>`;
      }).join('\n');
      const stepsHtml = modes.map((m) => `${modes.length > 1 ? `<h3>${esc(MODE[m][0].toUpperCase() + MODE[m].slice(1))}</h3>\n` : ''}<ol>${STEPS[m].map((t) => `<li>${uiText(t)}</li>`).join('')}</ol>`).join('\n');
      const faq = [
        [`Сколько стоит подключение ${BRAND} к системам «${catName}»?`, `Коннекторы входят в подписку ${BRAND} с первого тарифа, без доплаты за модуль. Тариф самой системы оплачивается у неё.`],
        ['Что делать, если формат API системы отличается?', 'Поля API у систем разные: при первом подключении их сверяют по документации системы один раз. В коннекторе можно задать свой формат тела запроса шаблоном.'],
        ['Передаются ли данные гостей?', 'Нет. Имена и телефоны гостей коннекторы не отправляют; данные хранятся на сервере в России.'],
      ];
      const body = `<nav class="crumbs"><a href="/">Главная</a> / <a href="/integracii/">Интеграции</a> / ${esc(catName)}</nav>
<article class="post">
  <h1>${typo(esc(h1))}</h1>
  <div class="content">
<p class="lead">${typo(esc(`${BRAND} подключается к системам: ${names.map((n, i) => (i && /^(Любой|Любая|Любое|Свой|Своя|Своё)\b/.test(n) ? n[0].toLowerCase() + n.slice(1) : n)).join(', ')}. ${(list[0].tip || '')}`))}</p>
<p class="meta">Где: Кабинет · Настройки · Коннекторы. Входит в подписку.</p>
<h2>Как настроить</h2>
${stepsHtml}
${EXTRA[cat] ? `<h2>Особенности</h2>\n<ul>${EXTRA[cat].map((t) => `<li>${uiText(t)}</li>`).join('')}</ul>` : ''}
<h2>Системы и что передаётся</h2>
${sysHtml}
<h2>Безопасность</h2>
<ul><li>Ключ системы хранится на сервере в зашифрованном виде, на экране — только последние четыре знака.</li><li>Каждое событие ${BRAND} подписано HMAC-SHA256 (заголовок X-ZalPOS-Signature) — система может проверить, что запрос пришёл от ${BRAND}.</li><li>Отправка — только на внешние адреса по https. После 20 неудачных попыток подряд коннектор выключается и владелец получает уведомление; неудачные отправки повторяются через 1, 5 и 30 минут.</li><li>Имена и телефоны гостей не передаются.</li></ul>
<h2>Частые вопросы</h2>
${faq.map(([q, a]) => `<h3>${esc(q)}</h3>\n<p>${uiText(a)}</p>`).join('\n')}
<p><a href="/guide/konnektory-oteli-skud-byudzhetirovanie/">Общая инструкция по коннекторам</a> · <a href="/integracii/#katalog">Весь каталог подключений</a></p>
  </div>
</article>
<section class="related"><p class="block-title">Другие подключения</p>${cats.filter((c) => c !== cat).map((c) => `
  <a class="rel" href="${pageOf(c)}"><span>${esc(connectors.find((x) => x.cat === c).catName)}</span></a>`).join('')}
</section>
<aside class="cta">
  <p>Коннекторы входят в подписку ${BRAND}. Пробный период — бесплатно.</p>
  <a class="btn" href="/">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/integracii/">Все интеграции</a>
</aside>`;
      page(out, `integracii/podklyuchenie/${CAT_SLUG[cat] || cat}/index.html`, url, layout({
        title: `${h1} — настройка коннектора`.slice(0, 110),
        description: `Как подключить ${BRAND} к ${names.slice(0, 4).join(', ')}${names.length > 4 ? ' и другим' : ''}: пошаговая настройка, что передаётся, безопасность.`.slice(0, 158),
        canonical: url,
        body,
        extraHead: ldJson({ '@context': 'https://schema.org', '@type': 'FAQPage', mainEntity: faq.map(([q, a]) => ({ '@type': 'Question', name: q.replace(/[«»]/g, '"'), acceptedAnswer: { '@type': 'Answer', text: a } })) }),
        back: { href: '/integracii/', wide: 'Все интеграции', narrow: 'Интеграции' },
      }), '0.7');
    }
  }

  // Все возможности одним списком: каждая статья инструкции — строка с
  // сутью и ссылкой. По этой странице видно весь функционал сразу.
  {
    const url = `${SITE}/vozmozhnosti/`;
    fs.rmSync(path.join(out, 'vozmozhnosti'), { recursive: true, force: true });
    const gist = (it) => {
      const t = String(it.intro || (it.steps || [])[0] || '').replace(/\s+/g, ' ').trim();
      const m = /^(.{40,260}?[.!?])(\s|$)/.exec(t);
      return m ? m[1] : t.slice(0, 220);
    };
    const body = `<nav class="crumbs"><a href="/">Главная</a> / Все возможности</nav>
<article class="post">
  <h1>Все возможности ${BRAND}</h1>
  <div class="content">
<p class="lead">Полный список функций кассы, кабинета, приложения гостя и приложения курьера ${BRAND} — по разделам. Всё входит в подписку; у каждой строки есть подробная инструкция с анимацией.</p>
${guide.map((sec) => `<h2>${esc(sec.title)}</h2>
<ul>${arts.filter((a) => a.sec === sec).map((a) => `<li><a href="/guide/${a.slug}/"><b>${uiText(a.it.title)}</b></a>${gist(a.it) ? ` — ${uiText(gist(a.it))}` : ''}</li>`).join('')}</ul>`).join('\n')}
<h2>Интеграции</h2>
<ul>${integrations.map((x) => `<li><a href="/integracii/${x.slug}/"><b>${esc(x.name)}</b></a> — есть</li>`).join('')}</ul>
  </div>
</article>
<aside class="cta">
  <p>Пробный период — бесплатно, перенос меню и склада — тоже.</p>
  <a class="btn" href="/">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/podpiska/">Тарифы и что входит</a>
</aside>`;
    page(out, 'vozmozhnosti/index.html', url, layout({
      title: `Все возможности ${BRAND}: касса, зал, склад, доставка, гости, интеграции`,
      description: `Полный список функций ${BRAND} по разделам: зал и заказы, оплата и чеки 54-ФЗ, склад и ЕГАИС, доставка, лояльность, зарплата, отчёты, ИИ и интеграции.`,
      canonical: url,
      body,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.9');
  }

  // Что входит в подписку: страница, файлы для ИИ-помощников (llms.txt) и
  // product.json (из него главная берёт разметку SoftwareApplication).
  const facts = productFacts({
    plans: plans || catalogPlans(),
    features: consoleArray('LANDING_FEATURES'),
    integrations: consoleArray('LANDING_INTEGRATIONS'),
    apps: consoleArray('LANDING_APPS'),
    guide,
    faq,
    today,
    integrationPages: integrations,
    comparisons,
  });
  fs.writeFileSync(path.join(out, 'llms.txt'), llmsTxt(facts));
  fs.writeFileSync(path.join(out, 'llms-full.txt'), llmsFullTxt(facts));
  fs.writeFileSync(path.join(out, 'product.json'), JSON.stringify({ ...facts, softwareLd: softwareLd(facts) }, null, 1));
  {
    const url = `${SITE}/podpiska/`;
    const ld = softwareLd(facts);
    const head = ldJson({ '@context': 'https://schema.org', ...ld })
      + ldJson({
        '@context': 'https://schema.org',
        '@type': 'BreadcrumbList',
        itemListElement: [
          { '@type': 'ListItem', position: 1, name: BRAND, item: `${SITE}/` },
          { '@type': 'ListItem', position: 2, name: 'Что входит в подписку', item: url },
        ],
      });
    // «Тема: подробности» — темой наружу, подробности по нажатию (текст в странице есть всегда).
    const factHtml = (x) => {
      const m = /^([^:.]{3,70}): (.+)$/s.exec(x);
      const text = uiText(m ? m[2][0].toUpperCase() + m[2].slice(1) : x).replace(/https:\/\/zalpos\.ru(\/[a-z0-9/-]*)/g, '<a href="$1">открыть страницу</a>');
      return m ? `<details class="qa"><summary><h3>${uiText(m[1])}</h3></summary><p>${text}</p></details>` : `<p>${text}</p>`;
    };
    // Сравнение: тарифы — столбцами, строки — только то, чем они отличаются,
    // и одной строкой то, что есть везде.
    const money = (n) => (Number(n) > 0 ? `${Math.round(Number(n)).toLocaleString('ru-RU')} ₽` : '—');
    const upTo = (n) => (Number(n) > 0 ? String(n) : 'без лимита');
    const planTable = (list) => {
      if (!list.length) return '';
      const chain = list[0].isChainPlan;
      // Одинаковое во всех тарифах — одной ячейкой: видно, что разницы нет.
      const row = (name, f) => {
        const v = list.map(f);
        return `<tr><th scope="row">${name}</th>${new Set(v).size === 1 ? `<td colspan="${v.length}">${v[0]}</td>` : v.map((x) => `<td>${x}</td>`).join('')}</tr>`;
      };
      return `<div class="table-wrap plans-table"><table>
<thead><tr><th></th>${list.map((p) => `<th scope="col">${esc(p.name || p.id)}</th>`).join('')}</tr></thead>
<tbody>${[
    row(chain ? 'Первая точка, в месяц' : 'В месяц', (p) => `<b>${money(p.priceRub)}</b>`),
    chain ? row('Каждая следующая точка', (p) => money(p.priceRubAdditional)) : '',
    row('За 6 месяцев', (p) => money(p.priceRubSemiannual)),
    row('За год', (p) => money(p.priceRubYearly)),
    row(`Устройств с кассой${chain ? ' на точке' : ''}`, (p) => upTo(p.maxDevices)),
    row(`Курьеров${chain ? ' на точке' : ''}`, (p) => (Number(p.maxCouriers) === 0 ? '—' : upTo(p.maxCouriers))),
    row('Сотрудников', () => 'без ограничений'),
    row('ИИ-помощники', (p) => (p.aiEnabled ? 'входят' : '—')),
    row('Все функции', () => 'касса, склад, бухгалтерия, доставка, приложение гостя — без доплат'),
    row('Приоритетная поддержка', (p) => (p.prioritySupport ? 'есть' : '—')),
  ].join('')}</tbody>
</table></div>`;
    };
    const rawPlans = facts.plans.raw || [];
    const body = `<nav class="crumbs"><a href="/">Главная</a> / Что входит в подписку</nav>
<article class="post">
  <h1>Что входит в подписку ${BRAND}</h1>
  <div class="content">
<p class="lead">${uiText(facts.summary)}</p>
<h2 id="tarify">Тарифы для одного заведения</h2>
<p>Модулей за отдельные деньги нет: функции во всех тарифах одинаковые. Выбирайте по числу устройств с кассой и курьеров. Две точки и больше — смотрите тарифы для сети: гости, бонусы и кабинет общие, вторая и следующие точки дешевле первой.</p>
${planTable(rawPlans.filter((p) => !p.isChainPlan))}
${facts.plans.chain.length ? `<h2 id="set">Тарифы для сети</h2>
${planTable(rawPlans.filter((p) => p.isChainPlan))}` : ''}
<p>Скидка при оплате за 6 месяцев — ${esc(facts.plans.halfDiscount || 'нет')}, за год — ${esc(facts.plans.yearDiscount || 'нет')}. Актуальные цены всегда в разделе «Тарифы» на главной.</p>
<h2>Главное — по темам</h2>
${facts.facts.filter((x) => !x.startsWith('Тарифы отличаются')).map(factHtml).join('\n')}
<h2>Возможности — в каждом тарифе</h2>
${facts.features.map((x) => `<h3>${esc(x.title)}</h3>
<p>${uiText(x.desc)}</p>`).join('\n')}
<h2>Подключения</h2>
<ul>${facts.integrations.map((x) => `<li><b>${esc(x.group)}:</b> ${esc(x.items.join(', '))}</li>`).join('')}</ul>
<h2>Все функции по разделам</h2>
${facts.sections.map((sec) => `<h3>${esc(sec.title)}</h3>
<p>${esc(sec.items.join(' · '))}</p>`).join('\n')}
  </div>
</article>
<aside class="cta">
  <p>Пробный период — бесплатно, карта не нужна. Перенос меню и склада из прежней кассы — тоже бесплатно.</p>
  <a class="btn" href="/#/signup">Подключить бесплатно</a>
  <a class="btn btn-ghost" href="/?to=calc">Посчитать выгоду за год</a>
</aside>`;
    page(out, 'podpiska/index.html', url, layout({
      title: `Тарифы ${BRAND}: сравнение и что входит в подписку`,
      description: `Тарифы ${BRAND} с ценами, что входит в каждый: касса, зал, склад, доставка, приложение гостя и курьера, Честный знак, ЕГАИС, банки и 1С. Без процента с продаж.`,
      canonical: url,
      body,
      extraHead: head,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.9');
  }
  // Кто мы и где документы: обычной страницей — главная живёт на скриптах.
  {
    const url = `${SITE}/kontakty/`;
    const doc = (href, name, what) => `<li><a href="${href}">${name}</a> — ${what}</li>`;
    page(out, 'kontakty/index.html', url, layout({
      title: `Контакты, реквизиты и документы ${BRAND}`,
      description: `Кто стоит за ${BRAND}, как связаться с поддержкой, реквизиты для договора и счёта, оферта, политика данных, оплата и возврат.`,
      canonical: url,
      extraHead: ldJson({
        '@context': 'https://schema.org', '@type': 'Organization', '@id': `${SITE}/#org`, name: BRAND, url: `${SITE}/`, logo: `${SITE}/favicon.png`,
        legalName: 'ИП Бикоев Константин Николаевич', taxID: '151211052290', email: 'zalpos@mail.ru',
        contactPoint: { '@type': 'ContactPoint', contactType: 'customer support', email: 'zalpos@mail.ru', availableLanguage: 'Russian' },
      }),
      body: `<nav class="crumbs"><a href="/">Главная</a> / Контакты и документы</nav>
<article class="post">
  <h1>Контакты и документы ${BRAND}</h1>
  <div class="content">
<p class="lead">${BRAND} разрабатывает и поддерживает ИП Бикоев Константин Николаевич. Программа, база и резервные копии — на серверах в России.</p>
<h2>Как связаться</h2>
<ul><li>Чат поддержки — на <a href="/">главной странице</a> (значок в углу) и в кабинете, раздел «Поддержка».</li><li>Почта — <a href="mailto:zalpos@mail.ru">zalpos@mail.ru</a>.</li><li>Работает ли сервис сейчас — <a href="/#/status">статус сервиса</a>.</li></ul>
<h2>Реквизиты</h2>
<ul><li>ИП Бикоев Константин Николаевич</li><li>ИНН 151211052290</li><li>ОГРНИП 326150000028364</li><li>В реестре операторов персональных данных Роскомнадзора — № 15-26-005190</li></ul>
<h2>Документы</h2>
<ul>${[
    doc('/#/legal/offer', 'Оферта', 'условия подписки: что вы получаете, оплата, сроки, ответственность'),
    doc('/#/legal/payment', 'Оплата и возврат', 'способы оплаты, автопродление, возврат за неиспользованные дни'),
    doc('/#/legal/privacy', 'Политика конфиденциальности', 'какие данные храним, где, сколько и зачем'),
    doc('/#/legal/consent', 'Согласие на обработку данных', 'то, что вы подтверждаете при регистрации'),
    doc('/#/demo-photos', 'Авторы фотографий', 'снимки блюд в демо и лицензии'),
  ].join('')}</ul>
<h2>Коротко об условиях</h2>
<ul><li>Пробный период — ${trialOf(plans)} дней, карта не нужна.</li><li>Перенос меню, склада и гостей из прежней программы — бесплатно.</li><li>Процент с продаж, доставки и онлайн-оплаты ${BRAND} не берёт.</li><li>Данные после окончания подписки хранятся 14 дней, выгрузить их можно в любой момент.</li></ul>
  </div>
</article>
${CTA}`,
      back: { href: '/', wide: 'На главную', narrow: 'Главная' },
    }), '0.5');
  }
  keep.save();
  return { urls, guide: arts.length, faq: faq.length, landings: landings.length };
}

// ---------- сборка ----------

/**
 * Собирает блог в out (по умолчанию saas/console). Возвращает
 * { published, skippedFuture, warnings } — slug'и вышедших постов.
 */
export function build({ today = todayMsk(), all = false, out = CONSOLE, postsDir = POSTS_DIR, log = console, plans = null } = {}) {
  const warnings = [];
  const warn = (m) => { warnings.push(m); log.warn?.(`блог: ${m}`); };
  const posts = readPosts(postsDir, warn)
    .filter((p) => all || p.date <= today)
    .sort((a, b) => (a.date === b.date ? a.slug.localeCompare(b.slug) : b.date.localeCompare(a.date)));
  const known = new Set(readPosts(postsDir).map((p) => p.slug));
  const future = known.size - posts.length;
  const published = new Set(posts.map((p) => p.slug));
  const pending = new Set();

  const blogDir = path.join(out, 'blog');
  fs.rmSync(blogDir, { recursive: true, force: true });
  fs.mkdirSync(blogDir, { recursive: true });
  fs.copyFileSync(path.join(ASSETS_DIR, 'blog.css'), path.join(blogDir, 'blog.css'));
  const write = (rel, html) => {
    const f = path.join(blogDir, rel);
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.writeFileSync(f, html);
  };

  const tags = new Map(); // slug → { name, posts }
  for (const p of posts) {
    for (const t of p.tags) {
      const s = slugify(t);
      if (!tags.has(s)) tags.set(s, { name: t, posts: [] });
      tags.get(s).posts.push(p);
    }
  }

  // Посты.
  for (const p of posts) {
    const ctx = { published, known, pending, warn: (m) => warn(`${p.slug}: ${m}`) };
    let rendered;
    try {
      rendered = markdown(p.body, ctx);
    } catch (e) {
      warn(`${p.slug}: не собрался (${e.message}) — пропущен`);
      continue;
    }
    const related = posts
      .filter((q) => q.slug !== p.slug && q.tags.some((t) => p.tags.includes(t)))
      .sort((a, b) => Math.abs(Date.parse(a.date) - Date.parse(p.date)) - Math.abs(Date.parse(b.date) - Date.parse(p.date)))
      .slice(0, 4);
    const url = `${SITE}/blog/${p.slug}/`;
    const toc = rendered.headings.filter((h) => h.level === 2);
    const head = ldJson({
      '@context': 'https://schema.org',
      '@type': 'BlogPosting',
      headline: p.title,
      description: p.description,
      datePublished: p.date,
      dateModified: p.updated || p.date,
      inLanguage: 'ru-RU',
      mainEntityOfPage: url,
      url,
      image: `${SITE}/og-image.png`,
      keywords: p.tags.join(', '),
      author: { '@type': 'Organization', name: BRAND, url: `${SITE}/` },
      publisher: { '@type': 'Organization', name: BRAND, url: `${SITE}/`, logo: { '@type': 'ImageObject', url: `${SITE}/favicon.png` } },
    }) + ldJson({
      '@context': 'https://schema.org',
      '@type': 'BreadcrumbList',
      itemListElement: [
        { '@type': 'ListItem', position: 1, name: BRAND, item: `${SITE}/` },
        { '@type': 'ListItem', position: 2, name: 'Блог', item: `${SITE}/blog/` },
        { '@type': 'ListItem', position: 3, name: p.title, item: url },
      ],
    }) + (p.faq.length ? ldJson({
      '@context': 'https://schema.org',
      '@type': 'FAQPage',
      mainEntity: p.faq.map(([q, a]) => ({ '@type': 'Question', name: q, acceptedAnswer: { '@type': 'Answer', text: a } })),
    }) : '') + `<meta property="article:published_time" content="${p.date}">\n`
      + (p.updated ? `<meta property="article:modified_time" content="${p.updated}">\n` : '')
      + p.tags.map((t) => `<meta property="article:tag" content="${esc(t)}">\n`).join('');
    const body = `<nav class="crumbs"><a href="/">Главная</a> / <a href="/blog/">Блог</a>${p.tags[0] ? ` / <a href="/blog/tema/${slugify(p.tags[0])}/">${esc(p.tags[0])}</a>` : ''}</nav>
<article class="post">
  <h1>${typo(esc(p.title))}</h1>
  <p class="meta">Опубликовано <time datetime="${p.date}">${humanDate(p.date)}</time> · ${readingMinutes(p.body)} мин чтения${p.updated ? ` · обновлено ${humanDate(p.updated)}` : ''}</p>
${p.short ? `  <div class="short"><p class="block-title">Коротко</p><p>${typo(esc(p.short))}</p></div>\n` : ''}${toc.length >= 2 ? `  <nav class="toc" aria-label="Содержание"><p class="block-title">Содержание</p><ol>${toc.map((h) => `<li><a href="#${h.id}">${typo(esc(h.text))}</a></li>`).join('')}</ol></nav>\n` : ''}  <div class="content">
${rendered.html}${p.faq.length ? `\n<h2 id="voprosy">Вопросы и ответы</h2>\n${p.faq.map(([q, a]) => `<h3>${typo(esc(q))}</h3>\n<p>${typo(esc(a))}</p>`).join('\n')}` : ''}
  </div>
${p.tags.length ? `  <p class="tags">${p.tags.map((t) => `<a href="/blog/tema/${slugify(t)}/">${esc(t)}</a>`).join('')}</p>\n` : ''}</article>
${related.length ? relatedBlock(related) : ''}
${CTA}`;
    write(`${p.slug}/index.html`, layout({
      title: p.title.length > 55 ? p.title : `${p.title} — блог ${BRAND}`,
      description: p.description,
      canonical: url,
      body,
      ogType: 'article',
      extraHead: head,
    }));
  }

  // Списки: главная блога с листанием и темы.
  const listPages = (list, base, heading, intro, metaTitle) => {
    const pages = Math.max(1, Math.ceil(list.length / PER_PAGE));
    for (let n = 1; n <= pages; n++) {
      const slice = list.slice((n - 1) * PER_PAGE, n * PER_PAGE);
      const canonical = `${SITE}${n === 1 ? base : `${base}page/${n}/`}`;
      const tagNav = base === '/blog/' && n === 1 && tags.size
        ? `<nav class="topics">${[...tags.entries()].sort((a, b) => b[1].posts.length - a[1].posts.length)
          .map(([s, t]) => `<a href="/blog/tema/${s}/">${esc(t.name)} <span>${t.posts.length}</span></a>`).join('')}</nav>` : '';
      const body = `${base === '/blog/' ? '' : `<nav class="crumbs"><a href="/">${BRAND}</a> / <a href="/blog/">Блог</a></nav>`}
<header class="list-head"><h1>${esc(heading)}${n > 1 ? ` — страница ${n}` : ''}</h1><p>${typo(esc(intro))}</p></header>
${tagNav}
<div class="cards">${slice.map(postCard).join('\n') || '<p>Скоро здесь появятся статьи.</p>'}</div>
${pager(n, pages, base)}`;
      write(`${base.replace(/^\/blog\//, '')}${n === 1 ? '' : `page/${n}/`}index.html`, layout({
        title: n > 1 ? `${metaTitle} — страница ${n}` : metaTitle,
        description: n > 1 ? `Страница ${n} из ${pages}. ${intro}` : intro,
        canonical,
        body,
      }));
    }
    return pages;
  };
  const blogIntro = 'Владельцам кафе, ресторанов, баров и лаунжей: как выбрать кассу, считать фудкост, вести склад, работать с ЕГАИС и 54-ФЗ, возвращать гостей.';
  const blogPages = listPages(posts, '/blog/', 'Блог ZalPOS', blogIntro, `Блог ${BRAND}: автоматизация кафе и ресторанов`);
  const tagPages = new Map();
  for (const [s, t] of tags) {
    tagPages.set(s, listPages(t.posts, `/blog/tema/${s}/`, t.name,
      `Статьи блога ${BRAND} на тему «${t.name}»: практические советы для кафе, ресторанов, баров и лаунжей.`,
      `${t.name} — блог ${BRAND}`));
  }

  // RSS — последние 50.
  const rss = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
<channel>
<title>Блог ${BRAND}</title>
<link>${SITE}/blog/</link>
<description>${esc(blogIntro)}</description>
<language>ru</language>
<atom:link href="${SITE}/blog/rss.xml" rel="self" type="application/rss+xml"/>
${posts.slice(0, 50).map((p) => `<item>
<title>${esc(p.title)}</title>
<link>${SITE}/blog/${p.slug}/</link>
<guid isPermaLink="true">${SITE}/blog/${p.slug}/</guid>
<pubDate>${new Date(`${p.date}T07:00:00+03:00`).toUTCString()}</pubDate>
<description>${esc(p.description)}</description>
${p.tags.map((t) => `<category>${esc(t)}</category>`).join('')}
</item>`).join('\n')}
</channel>
</rss>
`;
  write('rss.xml', rss);

  // Карта сайта: главная, блог, посты, темы.
  const latest = posts[0]?.date || today;
  const urls = [{ loc: `${SITE}/`, lastmod: latest, priority: '1.0' }, { loc: `${SITE}/blog/`, lastmod: latest, priority: '0.8' }];
  for (let n = 2; n <= blogPages; n++) urls.push({ loc: `${SITE}/blog/page/${n}/`, lastmod: latest, priority: '0.3' });
  for (const p of posts) urls.push({ loc: `${SITE}/blog/${p.slug}/`, lastmod: p.updated || p.date, priority: '0.7' });
  for (const [s, t] of tags) urls.push({ loc: `${SITE}/blog/tema/${s}/`, lastmod: t.posts[0].date, priority: '0.5' });
  // Инструкция и частые вопросы — обычными страницами. Не собрались — блог
  // и карта сайта всё равно выходят.
  try {
    const help = buildHelpPages({ out, today, plans });
    urls.push(...help.urls);
    log.log?.(`справка: инструкция ${help.guide} статей, частых вопросов ${help.faq}`);
  } catch (e) {
    warn(`инструкция и частые вопросы не собрались: ${e.message}`);
  }
  const sitemap = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
${urls.map((u) => `<url><loc>${esc(u.loc)}</loc><lastmod>${u.lastmod}</lastmod><priority>${u.priority}</priority></url>`).join('\n')}
</urlset>
`;
  fs.writeFileSync(path.join(out, 'sitemap.xml'), sitemap);
  // Все адреса карты с датами — по ним --announce сообщает поисковикам о
  // новых и изменённых страницах (файл с точкой хостинг не отдаёт).
  fs.writeFileSync(path.join(out, '.sitemap-urls'), urls.map((u) => `${u.loc} ${u.lastmod}`).join('\n') + '\n');

  // Для автопубликации: какие посты вышли (файл с точкой хостинг не отдаёт).
  fs.writeFileSync(path.join(blogDir, '.published'), [...published].sort().join('\n') + '\n');
  log.log?.(`блог: ${posts.length} постов на ${all ? 'все даты' : today}, впереди ${future}; тем ${tags.size}`
    + (pending.size ? `; ссылок на будущие посты (пока текстом): ${pending.size}` : ''));
  return { published: [...published], future, warnings, tags: [...tagPages.keys()] };
}

/** Сообщает Яндексу и IndexNow-поисковикам о новых страницах. */
export async function pingIndexNow(slugs, { consoleDir = CONSOLE } = {}) {
  return pingUrls([`${SITE}/blog/`, ...slugs.map((s) => `${SITE}/blog/${s}/`)], { consoleDir });
}

/** Адреса из карты сайта, которых нет в [announced] или у которых
 *  сменилась дата: «url дата» построчно. */
export function changedUrls(current, announced) {
  const parse = (text) => new Map(String(text || '').split('\n').map((l) => l.trim().split(' ')).filter((p) => p[0]).map(([u, d]) => [u, d || '']));
  const before = parse(announced);
  return [...parse(current)].filter(([u, d]) => before.get(u) !== d).map(([u]) => u);
}

/** Сообщить поисковикам о новых и изменённых страницах всей карты сайта
 *  (блог, темы, инструкция, частые вопросы). [state] — файл с тем, о чём
 *  уже сообщали. Яндекс, Bing и другие участники IndexNow узнают сразу;
 *  Google IndexNow не поддерживает — он берёт даты из sitemap.xml. */
export async function announce({ state, consoleDir = CONSOLE } = {}) {
  const current = fs.readFileSync(path.join(consoleDir, '.sitemap-urls'), 'utf8');
  let told = '';
  try { told = fs.readFileSync(state, 'utf8'); } catch (_) {}
  const urls = changedUrls(current, told);
  if (!urls.length) {
    console.log('IndexNow: новых и изменённых страниц нет');
    return 0;
  }
  // IndexNow принимает до 10 000 адресов за раз.
  for (let i = 0; i < urls.length; i += 10000) {
    const ok = await pingUrls(urls.slice(i, i + 10000), { consoleDir });
    if (!ok) return -1; // не записываем — сообщим в следующий раз
  }
  fs.mkdirSync(path.dirname(state), { recursive: true });
  fs.writeFileSync(state, current);
  console.log(`IndexNow: сообщили о ${urls.length} страницах`);
  return urls.length;
}

async function pingUrls(urlList, { consoleDir = CONSOLE } = {}) {
  const keyFile = fs.readdirSync(consoleDir).find((f) => INDEXNOW_KEY_FILE.test(f));
  if (!keyFile) throw new Error('нет файла ключа IndexNow в saas/console');
  const key = keyFile.replace(/\.txt$/, '');
  const body = JSON.stringify({ host: 'zalpos.ru', key, keyLocation: `${SITE}/${keyFile}`, urlList });
  let ok = false;
  for (const endpoint of ['https://yandex.com/indexnow', 'https://api.indexnow.org/indexnow']) {
    try {
      const r = await fetch(endpoint, { method: 'POST', headers: { 'Content-Type': 'application/json; charset=utf-8' }, body });
      console.log(`IndexNow ${endpoint}: ${r.status}`);
      // 200 — принято, 202 — принято, ключ проверят позже.
      if (r.status === 200 || r.status === 202) ok = true;
    } catch (e) {
      console.log(`IndexNow ${endpoint}: ${e.message}`);
    }
  }
  return ok;
}


// ---------- командная строка ----------

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const arg = (name) => process.argv.find((a) => a.startsWith(`--${name}=`))?.split('=').slice(1).join('=');
  const ping = arg('indexnow');
  if (process.argv.includes('--announce')) {
    const state = arg('state') || '/var/lib/zalpos-blog/sitemap-announced';
    const n = await announce({ state }).catch((e) => { console.error(`IndexNow: ${e.message}`); return -1; });
    if (n < 0) process.exitCode = 1;
  } else if (ping !== undefined) {
    await pingIndexNow(ping.split(',').map((s) => s.trim()).filter(Boolean));
  } else {
    try {
      // Тарифы — с сервера рядом (те же, что на сайте), иначе каталог из кода.
      const { plans, source } = await loadPlans();
      console.log(`тарифы для llms.txt и /podpiska/: ${source === 'server' ? 'с сервера' : 'каталог из кода'}, ${plans.length}`);
      build({ today: arg('date') || todayMsk(), all: process.argv.includes('--all'), out: arg('out') ? path.resolve(arg('out')) : CONSOLE, plans });
    } catch (e) {
      // Блог не должен останавливать выкладку сайта.
      console.error(`блог: сборка не удалась — ${e.stack || e}`);
    }
  }
}
