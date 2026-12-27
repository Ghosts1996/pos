/* Веб-касса без сети: программа целиком лежит в телефоне и открывается
 * оттуда. Новая версия скачивается в фоне и включается, когда её попросят.
 * Запросы к серверу (заказы, вход) сюда не попадают никогда.
 *
 * Список файлов и версию вписывает сборка (tool/web/pack.mjs).
 */
"use strict";
const VERSION = "/*VERSION*/";
const FILES = {/*FILES*/}; // имя → [отпечаток содержимого, размер]
const NAME = "zal-kassa-" + VERSION;
const ROOT = new URL("./", self.location).href;

async function save(cache, name) {
  const url = ROOT + name;
  // Файл не изменился с прошлой версии — берём из телефона.
  for (const k of await caches.keys()) {
    if (!k.startsWith("zal-kassa-") || k === NAME) continue;
    const old = await (await caches.open(k)).match(url);
    if (old && old.headers.get("X-Zal-Sum") === FILES[name][0]) return cache.put(url, old);
  }
  const res = await fetch(url, { cache: "no-cache" });
  // Сервер обновился посреди загрузки — файлы двух версий не смешиваем.
  if (!res.ok || res.headers.get("X-Zal-Sum") !== FILES[name][0]) throw new Error(name + ": " + res.status);
  return cache.put(url, res);
}

async function progress(part) {
  for (const c of await self.clients.matchAll({ includeUncontrolled: true })) c.postMessage({ part });
}

self.addEventListener("install", (e) => {
  e.waitUntil((async () => {
    const cache = await caches.open(NAME);
    const have = new Set((await cache.keys()).map((r) => r.url)); // прошлый раз оборвалась связь
    const todo = Object.keys(FILES).filter((n) => !have.has(ROOT + n));
    // Большие — первыми: полоска загрузки идёт ровно.
    todo.sort((a, b) => FILES[b][1] - FILES[a][1]);
    const total = todo.reduce((n, f) => n + FILES[f][1], 0) || 1;
    let done = 0;
    await Promise.all(Array.from({ length: 6 }, async () => {
      for (let n; (n = todo.shift());) {
        await save(cache, n);
        done += FILES[n][1];
        await progress(done / total);
      }
    }));
  })());
});

self.addEventListener("activate", (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) if (k.startsWith("zal-kassa-") && k !== NAME) await caches.delete(k);
    await self.clients.claim();
  })());
});

self.addEventListener("message", (e) => { if (e.data === "take") self.skipWaiting(); });

self.addEventListener("fetch", (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== "GET" || !url.href.startsWith(ROOT)) return;
  let name = url.href.slice(ROOT.length).split(/[?#]/)[0];
  if (e.request.mode === "navigate") name = "index.html";
  if (name === "manifest.json" && url.search) return; // у заведения свой
  if (!Object.prototype.hasOwnProperty.call(FILES, name)) return;
  e.respondWith(caches.open(NAME).then((c) => c.match(ROOT + name)).then((hit) => hit || fetch(e.request)));
});
