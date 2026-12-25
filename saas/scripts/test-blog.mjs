#!/usr/bin/env node
// Проверка блога: посты разбираются, расписание ровное (2 поста каждые 2
// дня), ссылки ведут на существующие посты, будущие посты не попадают на
// сайт раньше срока, текст экранируется.
//
//   node scripts/test-blog.mjs

import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { landingHtml, withProductLd, LANDING_FAQ_IDX } from './prerender-landing.mjs';
import { build, readPosts, markdown, readGuide, readFaq, guideArticles, changedUrls, readGuideMore, readLandings } from './build-blog.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SAAS = path.resolve(HERE, '..');
const TAGS = new Set(['Выбор системы', 'Сравнения', 'Законы и кассы', 'Финансы', 'Склад и меню', 'Персонал',
  'Гости и маркетинг', 'Открытие заведения', 'Работа в ZalPOS', 'Лаунж-бары', 'Сезон и праздники']);
const FIRST_DAY = '2026-10-10';

let n = 0;
const check = (name, fn) => { fn(); n++; void name; };
const quiet = { log() {}, warn() {} };

const warnings = [];
const posts = readPosts(undefined, (m) => warnings.push(m));
const slugs = new Set(posts.map((p) => p.slug));

check('все посты разобраны, без пропусков', () => {
  assert.deepEqual(warnings, []);
  assert.ok(posts.length >= 6, `постов: ${posts.length}`);
});

check('заголовки, описания и темы', () => {
  for (const p of posts) {
    assert.ok(p.title.length >= 15 && p.title.length <= 120, `${p.slug}: заголовок ${p.title.length} символов`);
    assert.ok(p.description.length >= 70 && p.description.length <= 200, `${p.slug}: описание ${p.description.length} символов`);
    assert.ok(p.tags.length >= 1, `${p.slug}: нет темы`);
    for (const t of p.tags) assert.ok(TAGS.has(t), `${p.slug}: неизвестная тема «${t}»`);
  }
});

check('расписание: сегодня пачка, дальше по 2 поста каждые 2 дня', () => {
  const byDate = new Map();
  for (const p of posts) if (!p.extra) byDate.set(p.date, (byDate.get(p.date) || 0) + 1);
  // Внеочередных (extra: yes — новость о функции) не больше одного на дату.
  const extras = posts.filter((p) => p.extra).map((p) => p.date);
  assert.equal(new Set(extras).size, extras.length, 'внеочередных постов больше одного на дату');
  for (const [d, c] of byDate) {
    assert.ok(d >= FIRST_DAY, `${d}: раньше старта блога`);
    if (d === FIRST_DAY) continue;
    assert.equal(c, 2, `${d}: постов ${c}, а нужно 2`);
    const days = Math.round((Date.parse(d) - Date.parse('2026-10-12')) / 86400000);
    assert.ok(days >= 0 && days % 2 === 0, `${d}: не через день`);
  }
});

check('каждый пост: содержание из разделов и ссылки на другие посты', () => {
  for (const p of posts) {
    const h2 = p.body.split('\n').filter((l) => l.startsWith('## ')).length;
    assert.ok(h2 >= 2, `${p.slug}: разделов ${h2}, для содержания нужно от 2`);
    const links = [...p.body.matchAll(/\]\(\/blog\/([a-z0-9-]+)\/\)/g)].map((m) => m[1]);
    assert.ok(links.length >= 1, `${p.slug}: нет ссылок на другие посты`);
    for (const s of links) assert.ok(slugs.has(s), `${p.slug}: ссылка на несуществующий пост ${s}`);
    assert.ok(!/^---$/m.test(p.body), `${p.slug}: строка «---» в тексте`);
  }
});

check('будущие посты не попадают на сайт раньше срока', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'blog-'));
  const day = '2026-12-01';
  const res = build({ today: day, out, log: quiet });
  const visible = posts.filter((p) => p.date <= day).map((p) => p.slug).sort();
  assert.deepEqual([...res.published].sort(), visible);
  const sitemap = fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8');
  for (const p of posts) {
    const page = path.join(out, 'blog', p.slug, 'index.html');
    if (p.date <= day) {
      assert.ok(fs.existsSync(page), `${p.slug}: нет страницы`);
      assert.ok(sitemap.includes(`/blog/${p.slug}/`), `${p.slug}: нет в sitemap`);
    } else {
      assert.ok(!fs.existsSync(page), `${p.slug}: вышел раньше ${p.date}`);
      assert.ok(!sitemap.includes(`/blog/${p.slug}/`), `${p.slug}: в sitemap раньше срока`);
    }
  }
  // На вышедших страницах нет ссылок на будущие посты.
  for (const slug of res.published) {
    const html = fs.readFileSync(path.join(out, 'blog', slug, 'index.html'), 'utf8');
    for (const m of html.matchAll(/href="\/blog\/([a-z0-9-]+)\/"/g)) {
      assert.ok(res.published.includes(m[1]), `${slug}: ссылка на будущий ${m[1]}`);
    }
  }
  fs.rmSync(out, { recursive: true, force: true });
});

check('страница поста: заголовок, canonical, разметка, кнопка на сайт', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'blog-'));
  build({ today: FIRST_DAY, out, log: quiet });
  const p = posts.find((x) => x.date === FIRST_DAY);
  const html = fs.readFileSync(path.join(out, 'blog', p.slug, 'index.html'), 'utf8');
  assert.ok(html.includes(`<link rel="canonical" href="https://zalpos.ru/blog/${p.slug}/">`));
  assert.ok(html.includes('"@type":"BlogPosting"'));
  assert.ok(html.includes('class="toc"'), 'нет содержания');
  assert.ok(html.includes('Подключить бесплатно'), 'нет кнопки «Подключить бесплатно»');
  assert.ok(/<a class="btn" href="\/">/.test(html), 'кнопка не ведёт на zalpos.ru');
  const index = fs.readFileSync(path.join(out, 'blog', 'index.html'), 'utf8');
  assert.ok(index.includes(`/blog/${p.slug}/`));
  const rss = fs.readFileSync(path.join(out, 'blog', 'rss.xml'), 'utf8');
  assert.ok(rss.startsWith('<?xml') && rss.includes('<rss version="2.0"'));
  fs.rmSync(out, { recursive: true, force: true });
});

check('текст экранируется, чужие ссылки открываются отдельно', () => {
  const ctx = { published: new Set(['a-post']), known: new Set(['a-post']), pending: new Set(), warn() {} };
  const { html } = markdown('Текст <script>alert(1)</script> и [пост](/blog/a-post/), [внешняя](https://example.com) и [будущий](/blog/next-post/)', ctx);
  assert.ok(!html.includes('<script>'));
  assert.ok(html.includes('&lt;script&gt;'));
  assert.ok(html.includes('<a href="/blog/a-post/">'));
  assert.ok(html.includes('rel="noopener" target="_blank"'));
  assert.ok(!html.includes('next-post'));
});

check('инструкция и частые вопросы — обычными страницами в карте сайта', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'zalpos-help-'));
  build({ out, log: {} });
  const arts = guideArticles(readGuide());
  assert.ok(arts.length >= 50, 'мало статей инструкции');
  assert.equal(new Set(arts.map((a) => a.slug)).size, arts.length, 'адреса статей повторяются');
  const page = fs.readFileSync(path.join(out, 'guide', arts[0].slug, 'index.html'), 'utf8');
  assert.ok(page.includes('<link rel="canonical" href="https://zalpos.ru/guide/'));
  assert.ok(page.includes('"@type":"HowTo"'));
  assert.ok(fs.existsSync(path.join(out, 'guide', 'index.html')));
  const faq = fs.readFileSync(path.join(out, 'faq', 'index.html'), 'utf8');
  assert.ok(faq.includes('"@type":"FAQPage"') && readFaq().length > 3);
  const map = fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8');
  assert.ok(map.includes('https://zalpos.ru/guide/</loc>') && map.includes('https://zalpos.ru/faq/</loc>'));
  assert.ok(map.includes(`https://zalpos.ru/guide/${arts[arts.length - 1].slug}/</loc>`));
  fs.rmSync(out, { recursive: true, force: true });
});

// 20.11.2026: Google не брал в поиск 107 страниц из 158 — статьи инструкции
// были по 2–3 предложения. Теперь у каждой есть дополнение (saas/blog/guide-more).
check('инструкция на сайте: у каждой статьи подробный текст', () => {
  const arts = guideArticles(readGuide());
  const more = readGuideMore();
  const slugs = new Set(arts.map((a) => a.slug));
  const orphans = Object.keys(more).filter((k) => !slugs.has(k));
  assert.deepEqual(orphans, [], `дополнения без статьи (переименовали статью?): ${orphans.join(', ')}`);
  const missing = arts.filter((a) => !more[a.slug]).map((a) => a.slug);
  assert.deepEqual(missing, [], `статьи без дополнения: ${missing.join(', ')}`);
  // Бот и сайт не хвалят себя превосходными степенями (правило владельца).
  for (const [slug, m] of Object.entries(more)) {
    const text = JSON.stringify(m);
    assert.ok(!/лучш(ий|ая|ее|ие|его|ей|их)\b|№\s?1\b/i.test(text), `превосходная степень: ${slug}`);
  }
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'zalpos-guide-'));
  build({ out, log: {} });
  const short = [];
  for (const a of arts) {
    const html = fs.readFileSync(path.join(out, 'guide', a.slug, 'index.html'), 'utf8');
    const body = html.slice(html.indexOf('<article'), html.indexOf('</article>'));
    const words = body.replace(/<[^>]+>/g, ' ').replace(/&nbsp;/g, ' ').split(/\s+/).filter((w) => /[а-яёa-z0-9]/i.test(w)).length;
    if (words < 300) short.push(`${a.slug} (${words})`);
  }
  assert.deepEqual(short, [], `короткие статьи (меньше 300 слов): ${short.join(', ')}`);
  const sample = fs.readFileSync(path.join(out, 'guide', arts[0].slug, 'index.html'), 'utf8');
  assert.ok(sample.includes('"@type":"FAQPage"'), 'нет разметки частых вопросов');
  fs.rmSync(out, { recursive: true, force: true });
});

check('страницы под вид заведения и «Переезд» — в карте сайта, подробные, без превосходных степеней', () => {
  const list = readLandings();
  assert.ok(list.length >= 6, 'мало страниц');
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'zalpos-land-'));
  fs.mkdirSync(path.join(out, 'vendor'));
  fs.writeFileSync(path.join(out, 'vendor', 'keep.txt'), 'x');
  build({ out, log: {} });
  assert.ok(fs.existsSync(path.join(out, 'vendor', 'keep.txt')), 'сборка страниц стёрла чужую папку');
  const map = fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8');
  for (const l of list) {
    assert.ok(map.includes(`https://zalpos.ru/${l.slug}/</loc>`), `нет в карте сайта: ${l.slug}`);
    const html = fs.readFileSync(path.join(out, l.slug, 'index.html'), 'utf8');
    assert.ok(html.includes(`<link rel="canonical" href="https://zalpos.ru/${l.slug}/">`));
    const body = html.slice(html.indexOf('<article'), html.indexOf('</article>'));
    const words = body.replace(/<[^>]+>/g, ' ').split(/\s+/).filter((w) => /[а-яёa-z0-9]/i.test(w)).length;
    assert.ok(words >= 300, `короткая страница ${l.slug}: ${words}`);
    assert.ok(!/лучш(ий|ая|ее|ие|его|ей|их)\b|№\s?1\b/i.test(JSON.stringify(l)), `превосходная степень: ${l.slug}`);
    assert.ok(html.includes(`href="/${list[0].slug}/"`), 'нет ссылок «Для кого» в подвале');
    if (l.cards) {
      // Страница формата: 4–6 сценариев, ровно 4 колонки «всё включено»,
      // без калькулятора и таблиц тарифов (они на главной).
      assert.ok(l.cards.length >= 4 && l.cards.length <= 6, `сценариев 4–6: ${l.slug}`);
      assert.equal(l.checklist.length, 4, `колонок «всё включено» — 4: ${l.slug}`);
      assert.equal((html.match(/class="fmt-col"/g) || []).length, 4, l.slug);
      assert.ok(!/calc-|plan-table|savings/.test(html), `калькулятор или тарифы на ${l.slug}`);
      assert.ok(!/кальян|табак/i.test(html), `«кальян/табак» на ${l.slug}`);
    }
    for (const old of l.oldSlugs || []) {
      const redirect = fs.readFileSync(path.join(out, old, 'index.html'), 'utf8');
      assert.ok(redirect.includes(`url=/${l.slug}/`) && redirect.includes(`rel="canonical" href="https://zalpos.ru/${l.slug}/"`), `нет переадресации ${old}`);
      assert.ok(!map.includes(`/${old}/</loc>`), `старый адрес в карте сайта: ${old}`);
    }
  }
  assert.ok(list.some((l) => l.slug === 'dlya/launzha' && (l.oldSlugs || []).includes('dlya/kalyannoy')), 'лаунж — /dlya/launzha/ с переадресацией со старого адреса');
  fs.rmSync(out, { recursive: true, force: true });
});

check('карта сайта: посты сами, даты справки — по содержимому, поисковикам — только новое', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'zalpos-map-'));
  build({ out, today: '2026-10-24', log: {} });
  const first = fs.readFileSync(path.join(out, '.sitemap-urls'), 'utf8');
  // Через неделю без правок: даты инструкции прежние, вышли новые посты.
  build({ out, today: '2026-10-31', log: {} });
  const second = fs.readFileSync(path.join(out, '.sitemap-urls'), 'utf8');
  const guideLine = (t) => t.split('\n').find((l) => l.startsWith('https://zalpos.ru/guide/ '));
  assert.equal(guideLine(second), guideLine(first), 'дата инструкции сменилась без правок');
  const fresh = changedUrls(second, first);
  assert.ok(fresh.some((u) => u.includes('/blog/')), 'новые посты не попали в объявление');
  assert.ok(!fresh.some((u) => u.includes('/guide/') || u.includes('/faq/')), fresh.join(', '));
  const map = fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8');
  for (const p of readPosts().filter((q) => q.date <= '2026-10-31')) assert.ok(map.includes(`/blog/${p.slug}/</loc>`), p.slug);
  assert.equal(changedUrls(second, second).length, 0);
  fs.rmSync(out, { recursive: true, force: true });
});

check('для ИИ: llms.txt, llms-full.txt, product.json и /podpiska/ — тарифы, возможности, подключения', () => {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), 'zal-llms-'));
  build({ out, log: {} });
  const short = fs.readFileSync(path.join(out, 'llms.txt'), 'utf8');
  const full = fs.readFileSync(path.join(out, 'llms-full.txt'), 'utf8');
  assert.ok(short.startsWith('# ZalPOS\n\n> '), 'llms.txt не по формату llmstxt.org');
  for (const t of ['Старт', 'Бизнес', 'Про', '₽ в месяц', 'https://zalpos.ru/llms-full.txt']) assert.ok(short.includes(t), `в llms.txt нет «${t}»`);
  for (const t of ['Честный знак', 'ЕГАИС', 'Т-Банк', 'Сбер', '1С', 'Работает без интернета']) assert.ok(full.includes(t), `в llms-full.txt нет «${t}»`);
  assert.ok(!/лучш|№\s?1/i.test(full), 'превосходные степени в llms-full.txt');
  const prod = JSON.parse(fs.readFileSync(path.join(out, 'product.json'), 'utf8'));
  assert.equal(prod.softwareLd['@type'], 'SoftwareApplication');
  assert.ok(Number(prod.softwareLd.offers.lowPrice) > 0 && prod.softwareLd.offers.offers.length >= 3);
  const page = fs.readFileSync(path.join(out, 'podpiska', 'index.html'), 'utf8');
  assert.ok(page.includes('"SoftwareApplication"') && page.includes('<table>'), 'на /podpiska/ нет разметки или таблицы тарифов');
  // Сравнение тарифов: столбец на тариф, цены из каталога; одинаковое — одной ячейкой.
  assert.match(page, /id="tarify"[\s\S]*<th scope="col">Старт<\/th><th scope="col">Бизнес<\/th><th scope="col">Про<\/th>/);
  assert.match(page, /1\s790\s₽[\s\S]*2\s790\s₽[\s\S]*3\s990\s₽/);
  assert.match(page, /Сотрудников<\/th><td colspan="3">/);
  // Контакты и документы — обычной страницей, со ссылкой из подвала.
  const contacts = fs.readFileSync(path.join(out, 'kontakty', 'index.html'), 'utf8');
  for (const t of ['151211052290', '326150000028364', 'zalpos@mail.ru', '/#/legal/offer', '/#/legal/privacy']) assert.ok(contacts.includes(t), `в контактах нет ${t}`);
  assert.ok(page.includes('href="/kontakty/"'));
  // Частые вопросы — по темам, вопросы не теряются.
  const faqPage = fs.readFileSync(path.join(out, 'faq', 'index.html'), 'utf8');
  assert.equal((faqPage.match(/<details class="qa">/g) || []).length, readFaq().length);
  assert.ok(readFaq().every((f) => f.g), 'у вопроса нет темы (g)');
  // «Коротко» и вопросы под запросы поиска — в тексте и в разметке.
  const ofd = fs.readFileSync(path.join(out, 'blog', 'ofd-dlya-kafe', 'index.html'), 'utf8');
  assert.match(ofd, /<div class="short">[\s\S]*оператор фискальных данных/);
  assert.ok(ofd.includes('"@type":"FAQPage"') && ofd.includes('/?to=calc'));
  // Главная: Organization + WebSite + SoftwareApplication (цены) + FAQPage — по тем вопросам, что видны на странице.
  const idx = fs.readFileSync(new URL('../console/index.html', import.meta.url), 'utf8');
  const withLd = withProductLd(idx, path.join(out, 'product.json'));
  const graph = JSON.parse(withLd.match(/<script type="application\/ld\+json">([^<]*)<\/script>/)[1])['@graph'];
  const types = graph.map((n) => n['@type']);
  for (const t of ['Organization', 'WebSite', 'SoftwareApplication', 'FAQPage']) assert.ok(types.includes(t), `на главной нет разметки ${t}`);
  const faqLd = graph.find((n) => n['@type'] === 'FAQPage').mainEntity;
  assert.equal(faqLd.length, LANDING_FAQ_IDX.length);
  assert.equal(faqLd[0].name, prod.faq[LANDING_FAQ_IDX[0]].q);
  // Три приложения (касса, гость, курьер) — в разметке и в тексте для ИИ.
  const soft = graph.find((n) => n['@type'] === 'SoftwareApplication');
  assert.match(soft.featureList, /Приложение курьера — Оплата у двери/, 'в featureList нет курьера');
  assert.ok(soft.provider && soft.provider['@id'], 'нет provider');
  assert.match(fs.readFileSync(path.join(out, 'llms-full.txt'), 'utf8'), /## Три приложения — одна система/);
  const cjs = fs.readFileSync(new URL('../console/console.js', import.meta.url), 'utf8');
  const preview = (cjs.match(/const LANDING_FAQ_PREVIEW = \[[^\n]*/) || [''])[0];
  assert.deepEqual([...preview.matchAll(/FAQ_ITEMS\[(\d+)\]/g)].map((m) => Number(m[1])), LANDING_FAQ_IDX, 'вопросы FAQPage на главной разошлись с LANDING_FAQ_PREVIEW');
  assert.ok(fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8').includes('https://zalpos.ru/podpiska/</loc>'));
  // Интеграции — по странице на каждую, с ответом «Да» в первой строке.
  for (const slug of ['egais', 'chestnyy-znak', 'merkuriy', 'banki-i-ekvayring', 'yandex-eda-kuper', '1c-i-edo']) {
    const html = fs.readFileSync(path.join(out, 'integracii', slug, 'index.html'), 'utf8');
    assert.ok(/<p class="lead">Да[,.]/.test(html), `/integracii/${slug}/: нет прямого ответа «Да»`);
    assert.ok(html.includes('"FAQPage"'), `/integracii/${slug}/: нет разметки FAQPage`);
  }
  assert.ok(full.includes('Есть ли в ZalPOS интеграция с ЕГАИС?'), 'в llms-full.txt нет ответов про интеграции');
  const all = fs.readFileSync(path.join(out, 'vozmozhnosti', 'index.html'), 'utf8');
  assert.ok((all.match(/<li><a href="\/guide\//g) || []).length >= 100, 'на /vozmozhnosti/ не все функции');
  const map2 = fs.readFileSync(path.join(out, 'sitemap.xml'), 'utf8');
  for (const u of ['/integracii/</loc>', '/integracii/egais/</loc>', '/vozmozhnosti/</loc>']) assert.ok(map2.includes(u), `нет в карте сайта: ${u}`);
  {
    // Каталог шаблонов коннекторов — списком на /integracii/ (поиск видит каждую систему).
    const intHtml = fs.readFileSync(path.join(out, 'integracii', 'index.html'), 'utf8');
    const m = /Каталог подключений: (\d+) систем/.exec(intHtml);
    assert.ok(m && Number(m[1]) >= 110, '/integracii/: нет каталога подключений');
    assert.ok(intHtml.includes('Albato'), '/integracii/: нет Albato');
    // Инструкции по группам коннекторов: есть, в карте сайта, не короче 300 слов.
    const podDir = path.join(out, 'integracii', 'podklyuchenie');
    const groups = fs.readdirSync(podDir);
    assert.ok(groups.length >= 10, 'мало инструкций по подключениям');
    for (const g of groups) {
      const h = fs.readFileSync(path.join(podDir, g, 'index.html'), 'utf8');
      const art = h.slice(h.indexOf('<article'), h.indexOf('</article>')).replace(/<[^>]+>/g, ' ');
      assert.ok(art.split(/\s+/).filter(Boolean).length >= 300, `/integracii/podklyuchenie/${g}/: короче 300 слов`);
      assert.ok(map2.includes(`/integracii/podklyuchenie/${g}/</loc>`), `нет в карте сайта: ${g}`);
      assert.ok(!/лучш|№\s?1/i.test(art), `/integracii/podklyuchenie/${g}/: превосходная степень`);
    }
  }
  const robots = fs.readFileSync(path.join(SAAS, 'console', 'robots.txt'), 'utf8');
  assert.ok(/User-agent: GPTBot[\s\S]*Allow: \//.test(robots) && robots.includes('ClaudeBot'), 'ИИ-боты не пущены в robots.txt');
  fs.rmSync(out, { recursive: true, force: true });
});

check('robots.txt и ключ IndexNow', () => {
  const robots = fs.readFileSync(path.join(SAAS, 'console', 'robots.txt'), 'utf8');
  assert.ok(robots.includes('Sitemap: https://zalpos.ru/sitemap.xml'));
  const key = fs.readdirSync(path.join(SAAS, 'console')).find((f) => /^[0-9a-f]{32}\.txt$/.test(f));
  assert.ok(key, 'нет файла ключа IndexNow');
  assert.equal(fs.readFileSync(path.join(SAAS, 'console', key), 'utf8').trim(), key.replace('.txt', ''));
});

check('пререндер главной: первый экран — та же разметка, что у живой страницы', () => {
  // Иначе при загрузке «прыгает» кадр: копия для поисковиков сменяется живой
  // страницей другого вида (видео владельца 21.11.2026).
  const html = landingHtml();
  for (const part of ['class="landing-nav"', 'class="landing-hero-lede"', 'class="hero-trust"', 'id="f-landing-hero-cta"', 'class="hero-stage"', 'class="theme-toggle"', '<svg class="li"'])
    assert.ok(html.includes(part), `в пререндере нет ${part} — разметка первого экрана в console.js разошлась с prerender-landing.mjs`);
  assert.ok(!html.includes('${'), 'в пререндере остались невычисленные ${…}');
  assert.ok(html.includes('Частые вопросы') && !html.includes('Что умеет ZalPOS'), 'нет текста для поисковиков (или вернулся дубль «Что умеет»)');
});

console.log(`blog: ${n} проверок, постов ${posts.length}`);
