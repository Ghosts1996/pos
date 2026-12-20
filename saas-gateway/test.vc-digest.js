"use strict";
// Пост для VC.ru раз в месяц (vc-digest.js): выбор поста, 2-е число, подпись ссылки, страница.
const assert = require("node:assert");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { createVcDigest, markdown } = require("./vc-digest");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "vc-"));
const posts = path.join(dir, "posts");
fs.mkdirSync(posts);
fs.writeFileSync(path.join(posts, "a.md"), `---
date: 2027-01-10
slug: old-post
title: Старый пост
description: Описание старого
---
## Раздел
Текст со ссылкой на [новый](/blog/new-post/) и [будущий](/blog/future-post/) и **жирным**.

| a | b |
|---|---|
| 1 | <script>x</script> |
---
date: 2027-01-25
slug: new-post
title: Новый пост <b>
description: Подзаголовок нового
---
- пункт [сайт](/dlya/setey/)
---
date: 2027-03-01
slug: future-post
title: Будущий
description: ещё не вышел
---
Текст
`);
let now = Date.parse("2027-02-02T06:00:00Z"); // 09:00 по Москве
const sent = [];
const vc = createVcDigest({
  postsDir: posts, fontsDir: path.join(__dirname, "..", "assets", "fonts"), stateFile: path.join(dir, "state.json"),
  publicUrl: "https://gw.test/saas", secretKey: () => "k", notifyAdmins: (h) => sent.push(h), now: () => now,
});

// До 10:00 по Москве — ничего.
assert.strictEqual(vc.tick(), null);
assert.strictEqual(sent.length, 0);
now = Date.parse("2027-02-02T08:00:00Z"); // 11:00
const p1 = vc.tick();
assert.strictEqual(p1.slug, "new-post", "самый свежий вышедший");
assert.strictEqual(sent.length, 1);
assert.match(sent[0], /Готов пост для VC/);
assert.match(sent[0], /Новый пост &lt;b&gt;/, "заголовок экранирован");
// Второй раз в этом месяце — нет.
assert.strictEqual(vc.tick(), null);
assert.strictEqual(sent.length, 1);
// /vc — следующий, без повторов; потом «нет постов».
assert.strictEqual(vc.prepare().slug, "old-post");
assert.strictEqual(vc.prepare(), null);
assert.match(sent[2], /нет/);
// Другое число — не пишет.
now = Date.parse("2027-03-05T08:00:00Z");
assert.strictEqual(vc.tick(), null);

// Страница: подпись, экранирование, ссылки.
function call(url) {
  let status = 0, headers = {}, body = "";
  const res = { writeHead: (s, h) => { status = s; headers = h || {}; }, end: (b) => { body = String(b || ""); } };
  vc.handlePage({}, res, new URL(url));
  return { status, headers, body };
}
const link = /https:\S+/.exec(sent[0])[0];
const page = call(link);
assert.strictEqual(page.status, 200);
assert.match(page.headers["Content-Security-Policy"], /script-src 'nonce-/);
for (const n of ["t1", "t2", "t3"]) assert.ok(page.body.includes(`id="${n}"`), n);
assert.ok(page.body.includes("Подзаголовок нового"));
assert.ok(page.body.includes('href="https://zalpos.ru/dlya/setey/"'), "ссылка сайта — абсолютная");
assert.ok(page.body.includes("zalpos.ru/blog/new-post/"), "ссылка на оригинал");
assert.ok(!page.body.includes("<b>\n") && !/Новый пост <b>/.test(page.body), "заголовок экранирован на странице");
// Подделка и просрочка.
assert.strictEqual(call(link.replace(/k=\w+/, "k=" + "0".repeat(32))).status, 404);
assert.strictEqual(call(link.replace("new-post", "old-post")).status, 404);
now += 61 * 24 * 3600 * 1000;
assert.strictEqual(call(link).status, 404);

// Markdown: ещё не вышедший пост — текстом, HTML в тексте экранирован.
const html = markdown("Текст со ссылкой на [новый](/blog/new-post/) и [будущий](/blog/future-post/) и **жирным**.\n\n| a | b |\n|---|---|\n| 1 | <script>x</script> |", new Set(["new-post"]));
assert.ok(html.includes('<a href="https://zalpos.ru/blog/new-post/">новый</a>'));
assert.ok(!html.includes("future-post"));
assert.ok(html.includes("&lt;script&gt;"));
assert.ok(html.includes("<b>жирным</b>"));

// Шрифты: только из списка.
let st = 0;
vc.handleFont({}, { writeHead: (s) => { st = s; }, end: () => {} }, "onest.ttf");
assert.strictEqual(st, 200);
vc.handleFont({}, { writeHead: (s) => { st = s; }, end: () => {} }, "../../etc/passwd");
assert.strictEqual(st, 404);

fs.rmSync(dir, { recursive: true, force: true });
console.log("vc-digest: ok");
