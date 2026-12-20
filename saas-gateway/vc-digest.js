"use strict";
// Пост для VC.ru раз в месяц (20.12.2026, просьба владельца).
//
// 2-го числа (после 10:00 по Москве) сервер берёт самый свежий вышедший пост
// блога zalpos.ru, который ещё не отдавали для VC, и присылает администраторам
// платформы в бот техподдержки ссылку на страницу: заголовок, подзаголовок и
// текст — каждый со своей кнопкой «Скопировать», плюс обложка 1600×840 в
// стиле ZalPOS (рисуется в браузере, кнопка «Скачать обложку»).
// Публикует владелец сам: у VC нет официального API для постов, а
// автопостинг от имени «живых людей» — скрытая реклама и повод для бана.
//
// Посты блога update-server.sh кладёт в /opt/saas-gateway/kb/blog-posts,
// шрифты — в kb/fonts. Ссылка подписана ключом сервера и живёт 60 дней.
// В боте: /vc — подготовить следующий пост сейчас.

const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");

const SITE = "https://zalpos.ru";
const LINK_TTL_MS = 60 * 24 * 3600 * 1000;
const FONTS = { "onest.ttf": "Onest-SemiBold.ttf", "cormorant.ttf": "CormorantGaramond-SemiBold.ttf" };

const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

/** Дата и час по Москве. */
function msk(now) {
  const d = new Date(now + 3 * 3600 * 1000);
  const iso = d.toISOString();
  return { date: iso.slice(0, 10), month: iso.slice(0, 7), day: d.getUTCDate(), hour: d.getUTCHours() };
}

/** Посты блога: тот же формат, что у saas/scripts/build-blog.mjs (readPosts). */
function readPosts(dir) {
  const posts = [];
  let files = [];
  try { files = fs.readdirSync(dir).filter((f) => f.endsWith(".md")).sort(); } catch (_) { return posts; }
  for (const file of files) {
    let text = "";
    try { text = fs.readFileSync(path.join(dir, file), "utf8"); } catch (_) { continue; }
    const lines = text.replace(/\r/g, "").split("\n");
    let i = 0;
    while (i < lines.length) {
      if (lines[i].trim() !== "---") { i++; continue; }
      const meta = {};
      i++;
      while (i < lines.length && lines[i].trim() !== "---") {
        const m = /^([a-z]+):\s*(.*)$/.exec(lines[i]);
        if (m) meta[m[1]] = m[2].trim();
        i++;
      }
      i++;
      const body = [];
      while (i < lines.length && !(lines[i].trim() === "---" && /^[a-z]+:/.test(lines[i + 1] || ""))) { body.push(lines[i]); i++; }
      const p = { date: meta.date || "", slug: meta.slug || "", title: meta.title || "", description: meta.description || "", body: body.join("\n").trim() };
      if (/^\d{4}-\d{2}-\d{2}$/.test(p.date) && /^[a-z0-9-]{3,90}$/.test(p.slug) && p.title && p.body) posts.push(p);
    }
  }
  const seen = new Set();
  return posts.filter((p) => !seen.has(p.slug) && seen.add(p.slug));
}

/** Ссылки и жирный; ссылки сайта — абсолютные, на ещё не вышедший пост — текстом. */
function inline(text, published) {
  const out = [];
  let rest = text;
  const re = /\[([^\]]+)\]\(([^)\s]+)\)|\*\*([^*]+)\*\*/;
  for (;;) {
    const m = re.exec(rest);
    if (!m) { out.push(esc(rest)); break; }
    out.push(esc(rest.slice(0, m.index)));
    if (m[3] !== undefined) out.push(`<b>${esc(m[3])}</b>`);
    else {
      const href = m[2];
      const blog = /^\/blog\/([a-z0-9-]+)\/?$/.exec(href);
      let url = "";
      if (blog) url = published.has(blog[1]) ? `${SITE}/blog/${blog[1]}/` : "";
      else if (/^https:\/\//.test(href)) url = href;
      else if (href.startsWith("/")) url = SITE + href;
      out.push(url ? `<a href="${esc(url)}">${esc(m[1])}</a>` : esc(m[1]));
    }
    rest = rest.slice(m.index + m[0].length);
  }
  return out.join("");
}

/** Markdown блога → HTML для вставки в редактор VC. */
function markdown(src, published) {
  const lines = src.replace(/\r/g, "").split("\n");
  const out = [];
  const isStart = (l) => /^(#{2,3} |[-*] |\d+\. |> |\|)/.test(l);
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) { i++; continue; }
    let m;
    if ((m = /^(#{2,3}) (.+)$/.exec(line))) { out.push(`<h${m[1].length}>${inline(m[2], published)}</h${m[1].length}>`); i++; }
    else if (/^[-*] /.test(line)) {
      const items = [];
      while (i < lines.length && /^[-*] /.test(lines[i])) items.push(lines[i++].slice(2));
      out.push(`<ul>${items.map((t) => `<li>${inline(t, published)}</li>`).join("")}</ul>`);
    } else if (/^\d+\. /.test(line)) {
      const items = [];
      while (i < lines.length && /^\d+\. /.test(lines[i])) items.push(lines[i++].replace(/^\d+\. /, ""));
      out.push(`<ol>${items.map((t) => `<li>${inline(t, published)}</li>`).join("")}</ol>`);
    } else if (/^> /.test(line)) {
      const q = [];
      while (i < lines.length && /^> ?/.test(lines[i]) && lines[i].trim()) q.push(lines[i++].replace(/^> ?/, ""));
      out.push(`<blockquote>${inline(q.join(" "), published)}</blockquote>`);
    } else if (/^\|/.test(line)) {
      const rows = [];
      while (i < lines.length && /^\|/.test(lines[i])) rows.push(lines[i++]);
      const cells = (r) => r.trim().replace(/^\||\|$/g, "").split("|").map((c) => c.trim());
      const head = cells(rows[0]);
      const body = rows.slice(/^\|[\s:-]+\|/.test(rows[1] || "") ? 2 : 1).map(cells);
      out.push(`<table><thead><tr>${head.map((c) => `<th>${inline(c, published)}</th>`).join("")}</tr></thead><tbody>`
        + body.map((r) => `<tr>${r.map((c) => `<td>${inline(c, published)}</td>`).join("")}</tr>`).join("") + "</tbody></table>");
    } else {
      const para = [];
      while (i < lines.length && lines[i].trim() && !(para.length && isStart(lines[i]))) para.push(lines[i++].trim());
      out.push(`<p>${inline(para.join(" "), published)}</p>`);
    }
  }
  return out.join("\n");
}

const PAGE_CSS = `:root{color-scheme:light dark;--bg:#F6F1E8;--card:#FFFDF8;--ink:#2A211B;--mute:#6E5F50;--line:#E4D9C8;--acc:#8A5A2B;--ok:#2F6B4A}
@media(prefers-color-scheme:dark){:root{--bg:#17120F;--card:#221B16;--ink:#F3E9DA;--mute:#B9A892;--line:#3A2E25;--acc:#D9AE6E;--ok:#5FB487}}
*{box-sizing:border-box;min-width:0}body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;overflow-x:hidden}
header{background:#231A15;color:#F3E9DA;padding:28px 16px 22px}header .in,main{max-width:860px;margin:0 auto}
header b{color:#D9AE6E;letter-spacing:.2em;font-size:12px}header h1{margin:6px 0 4px;font-size:24px;font-weight:600}header p{margin:0;color:#B9A892;font-size:14px}
main{padding:18px 16px 60px;display:grid;gap:16px}section{background:var(--card);border:1px solid var(--line);border-radius:14px;overflow:hidden}
.top{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:12px 16px;border-bottom:1px solid var(--line)}.top span{display:block;color:var(--mute);font-size:13px}
button{font:600 16px system-ui,sans-serif;min-height:48px;padding:0 20px;border-radius:999px;border:0;background:var(--acc);color:#fff;cursor:pointer;flex:none}
@media(prefers-color-scheme:dark){button{color:#231A15}}button.ok{background:var(--ok);color:#fff}
.txt{padding:14px 16px}.one{font-size:20px;font-weight:700;line-height:1.3}
.art h2{font-size:21px;margin:1.3em 0 .4em}.art h3{font-size:18px;margin:1.1em 0 .3em}.art h2:first-child{margin-top:0}.art a{color:var(--acc)}
.art blockquote{margin:1em 0;padding:.2em 0 .2em 14px;border-left:3px solid var(--acc);color:var(--mute)}
.wrap{overflow-x:auto}table{border-collapse:collapse;width:100%;font-size:15px}th,td{border:1px solid var(--line);padding:7px 9px;text-align:left;vertical-align:top}
canvas{display:block;width:100%;height:auto}.tip{color:var(--mute);font-size:14px;margin:0}
@media(max-width:600px){.top{flex-wrap:wrap}.top button{width:100%}table{font-size:13px}}`;

const PAGE_JS = `(()=>{const done=b=>{const t=b.textContent;b.textContent='Скопировано ✓';b.classList.add('ok');setTimeout(()=>{b.textContent=t;b.classList.remove('ok')},2200)};
const fail=b=>{b.textContent='Выделите текст и скопируйте'};
for(const b of document.querySelectorAll('button[data-t]'))b.addEventListener('click',async()=>{const el=document.getElementById(b.dataset.t);const plain=el.innerText.trim();
try{if(b.dataset.rich&&window.ClipboardItem){await navigator.clipboard.write([new ClipboardItem({'text/html':new Blob([el.innerHTML],{type:'text/html'}),'text/plain':new Blob([plain],{type:'text/plain'})})])}else await navigator.clipboard.writeText(plain);done(b)}
catch(e){try{const r=document.createRange();r.selectNodeContents(el);const s=getSelection();s.removeAllRanges();s.addRange(r);const ok=document.execCommand('copy');s.removeAllRanges();ok?done(b):fail(b)}catch(_){fail(b)}}});
for(const t of document.querySelectorAll('.art table')){const w=document.createElement('div');w.className='wrap';t.replaceWith(w);w.append(t)}
const cv=document.getElementById('cover');const title=cv.dataset.title;const W=1600,H=840;
const draw=()=>{const c=cv.getContext('2d');const g=c.createRadialGradient(W/2,H*.42,40,W/2,H*.42,W*.62);g.addColorStop(0,'#3A2A20');g.addColorStop(.55,'#231A15');g.addColorStop(1,'#17120F');c.fillStyle=g;c.fillRect(0,0,W,H);
c.strokeStyle='rgba(201,154,91,.16)';c.lineWidth=2;const rr=(x,y,w,h)=>{c.beginPath();c.roundRect?c.roundRect(x,y,w,h,14):c.rect(x,y,w,h);c.stroke()};const ci=(x,y,r)=>{c.beginPath();c.arc(x,y,r,0,7);c.stroke()};
rr(70,110,110,74);ci(250,150,42);rr(110,280,84,84);ci(250,360,38);rr(80,520,140,74);ci(260,640,46);rr(W-180,110,110,74);ci(W-250,150,42);rr(W-194,280,84,84);ci(W-250,360,38);rr(W-220,520,140,74);ci(W-260,640,46);
c.setLineDash([6,10]);c.strokeStyle='rgba(201,154,91,.12)';c.beginPath();c.moveTo(20,70);c.lineTo(W-20,70);c.moveTo(20,H-70);c.lineTo(W-20,H-70);c.stroke();c.setLineDash([]);
c.textAlign='center';c.fillStyle='#C99A5B';c.font='600 24px Onest, system-ui, sans-serif';c.fillText('Z A L P O S   ·   Б Л О Г',W/2,170);
const gr=c.createLinearGradient(W/2-50,0,W/2+50,0);gr.addColorStop(0,'rgba(201,154,91,0)');gr.addColorStop(.5,'#C99A5B');gr.addColorStop(1,'rgba(201,154,91,0)');c.fillStyle=gr;c.fillRect(W/2-50,198,100,2);
let size=92,lines=[];for(;size>=56;size-=4){c.font='600 '+size+'px Cormorant, Georgia, serif';lines=[];let cur='';for(const w of title.split(/\\s+/)){const t=cur?cur+' '+w:w;if(c.measureText(t).width>W-640&&cur){lines.push(cur);cur=w}else cur=t}if(cur)lines.push(cur);if(lines.length<=3)break}
if(lines.length>3){lines=lines.slice(0,3);lines[2]=lines[2].replace(/\\s+\\S*$/,'')+'…'}
c.fillStyle='#F3E9DA';const lh=size*1.12;let y=H/2+20-(lines.length-1)*lh/2;for(const l of lines){c.fillText(l,W/2,y);y+=lh}
c.fillStyle='#D9AE6E';c.font='600 28px Onest, system-ui, sans-serif';c.fillText('zalpos.ru',W/2,H-120)};
Promise.all([new FontFace('Onest','url(vcPost/font/onest.ttf)').load(),new FontFace('Cormorant','url(vcPost/font/cormorant.ttf)').load()]).then(fs=>{fs.forEach(f=>document.fonts.add(f));draw()}).catch(draw);draw();
document.getElementById('dl').addEventListener('click',()=>{cv.toBlob(b=>{const a=document.createElement('a');a.href=URL.createObjectURL(b);a.download='zalpos-vc-cover.png';a.click();setTimeout(()=>URL.revokeObjectURL(a.href),4000)},'image/png')});})()`;

function pageHtml(post, published, nonce) {
  const body = markdown(post.body, published)
    + `\n<p>Статья впервые опубликована в блоге ZalPOS: <a href="${SITE}/blog/${esc(post.slug)}/">zalpos.ru/blog/${esc(post.slug)}/</a></p>`;
  const sec = (n, title, hint, content, cls, rich) => `<section><div class="top"><div><b>${n}. ${title}</b><span>${hint}</span></div>`
    + `<button type="button" data-t="t${n}"${rich ? ' data-rich="1"' : ""}>Скопировать</button></div><div class="txt ${cls}" id="t${n}">${content}</div></section>`;
  return `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex">
<title>Пост для VC: ${esc(post.title)}</title><style>${PAGE_CSS}</style></head><body>
<header><div class="in"><b>ZALPOS · ПОСТ ДЛЯ VC.RU</b><h1>${esc(post.title)}</h1><p>Из блога от ${esc(post.date)}. Нажимайте «Скопировать» у каждой части и вставляйте в своё поле редактора VC.</p></div></header>
<main>
<section><div class="top"><div><b>Обложка</b><span>1600×840 — первой картинкой статьи («+» → «Изображение»)</span></div><button type="button" id="dl">Скачать обложку</button></div><canvas id="cover" width="1600" height="840" data-title="${esc(post.title)}"></canvas></section>
${sec(1, "Заголовок", "в поле «Заголовок»", esc(post.title), "one")}
${sec(2, "Подзаголовок", "первый абзац под заголовком — его видно в ленте", esc(post.description || ""), "")}
${sec(3, "Весь остальной текст", "ниже подзаголовка; разделы, списки, жирный и ссылки сохранятся", body, "art", true)}
<p class="tip">Таблица вставилась криво — вставьте её скриншотом. Подсайт: «Бизнес» или «Офлайн-бизнес»; теги: касса, общепит, автоматизация ресторана.</p>
</main><script nonce="${nonce}">${PAGE_JS}</script></body></html>`;
}

function createVcDigest({ postsDir, fontsDir, stateFile, publicUrl, secretKey, notifyAdmins = () => {}, now = () => Date.now(), log = console }) {
  const loadState = () => { try { return JSON.parse(fs.readFileSync(stateFile, "utf8")) || {}; } catch (_) { return {}; } };
  const saveState = (s) => {
    try { fs.mkdirSync(path.dirname(stateFile), { recursive: true }); fs.writeFileSync(stateFile, JSON.stringify(s)); } catch (e) { log.warn && log.warn("vc-digest:", e.message); }
  };
  const sig = (slug, exp) => crypto.createHmac("sha256", String((typeof secretKey === "function" ? secretKey() : secretKey) || "")).update(`vc:${slug}:${exp}`).digest("hex").slice(0, 32);
  const linkFor = (slug) => { const e = now() + LINK_TTL_MS; return `${publicUrl}/vcPost?s=${slug}&e=${e}&k=${sig(slug, e)}`; };
  const published = () => { const today = msk(now()).date; return readPosts(postsDir).filter((p) => p.date <= today); };

  /** Подготовить следующий пост и прислать ссылку администраторам. */
  function prepare() {
    const st = loadState();
    const used = new Set(st.used || []);
    const list = published().filter((p) => !used.has(p.slug)).sort((a, b) => (a.date < b.date ? 1 : a.date > b.date ? -1 : 0));
    const post = list[0];
    if (!post) {
      notifyAdmins("📝 <b>Пост для VC</b>\nНовых вышедших постов блога, которые ещё не отдавали для VC, нет. Добавьте пост в блог — в следующий раз он придёт сюда.");
      return null;
    }
    st.used = [...used, post.slug].slice(-500);
    st.months = { ...(st.months || {}), [msk(now()).month]: { slug: post.slug, at: now() } };
    saveState(st);
    notifyAdmins(`📝 <b>Готов пост для VC.ru</b>\n«${esc(post.title)}»\n\nОткройте страницу: обложка, заголовок, подзаголовок и текст — у каждой части кнопка «Скопировать».\n${linkFor(post.slug)}\n\nСледующий — 2-го числа. Подготовить ещё один сейчас: /vc`);
    return post;
  }

  /** Раз в час: 2-го числа после 10:00 по Москве — один раз за месяц. */
  function tick() {
    const t = msk(now());
    if (t.day !== 2 || t.hour < 10) return null;
    if ((loadState().months || {})[t.month]) return null;
    const post = prepare();
    // Отметка ставится и когда постов нет — чтобы не писать каждый час.
    if (!post) { const st = loadState(); saveState({ ...st, months: { ...(st.months || {}), [t.month]: { slug: "", at: now() } } }); }
    return post;
  }

  function handlePage(req, res, url) {
    const s = url.searchParams.get("s") || "";
    const e = Number(url.searchParams.get("e") || 0);
    const k = url.searchParams.get("k") || "";
    const ok = /^[a-z0-9-]{3,90}$/.test(s) && e > now() && k.length === 32
      && crypto.timingSafeEqual(Buffer.from(k), Buffer.from(sig(s, e)));
    const posts = ok ? published() : [];
    const post = posts.find((p) => p.slug === s);
    if (!post) {
      res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
      return res.end("Ссылка устарела или пост не найден. Напишите /vc в боте поддержки.");
    }
    const nonce = crypto.randomBytes(12).toString("base64");
    res.writeHead(200, {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      "X-Robots-Tag": "noindex",
      "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'unsafe-inline'; font-src 'self'; connect-src 'self'; img-src 'self' blob: data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`,
    });
    res.end(pageHtml(post, new Set(posts.map((p) => p.slug)), nonce));
  }

  function handleFont(req, res, name) {
    const file = FONTS[name];
    let data = null;
    try { if (file) data = fs.readFileSync(path.join(fontsDir, file)); } catch (_) { data = null; }
    if (!data) { res.writeHead(404); return res.end(); }
    res.writeHead(200, { "Content-Type": "font/ttf", "Cache-Control": "public, max-age=604800", "X-Content-Type-Options": "nosniff" });
    res.end(data);
  }

  return { prepare, tick, handlePage, handleFont, linkFor, _sig: sig };
}

module.exports = { createVcDigest, readPosts, markdown, msk };
