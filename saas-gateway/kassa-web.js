"use strict";
/**
 * Веб-касса для айфона и айпада — /kassa/… (снаружи —
 * https://pii.zalpos.ru/saas/kassa/): отдаёт сам шлюз, nginx не трогаем.
 *
 * Сборка приходит одним файлом (tool/web/pack.mjs): с репозиторием
 * (kassa-web.tgz рядом) или от сборщика (publicdemo/kassaweb.tgz) — берём ту,
 * чей номер больше. Распаковывается один раз в свою папку; работающая версия
 * меняется только когда новая распакована целиком.
 */
const { execFileSync } = require("child_process");
const fs = require("fs");
const path = require("path");

const TYPES = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8", ".wasm": "application/wasm", ".png": "image/png", ".webp": "image/webp",
  ".svg": "image/svg+xml", ".ttf": "font/ttf", ".otf": "font/otf", ".woff2": "font/woff2", ".txt": "text/plain; charset=utf-8",
};
// Скрипты и запросы — только свои: ни Google, ни других чужих серверов.
const CSP = [
  "default-src 'none'",
  "script-src 'self' 'wasm-unsafe-eval'",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data: blob: https://*.zalpos.ru",
  "font-src 'self' data:",
  "media-src 'self' data: blob:",
  "connect-src 'self' data: blob: https://*.zalpos.ru",
  "manifest-src 'self'",
  "worker-src 'self'",
  "base-uri 'self'",
  "form-action 'none'",
  "frame-ancestors 'none'",
].join("; ");

function createKassaWeb({ bundles, dir, log = console.log }) {
  let live = null; // {root, info}
  let tried = "";

  function readInfo(root) {
    const info = JSON.parse(fs.readFileSync(path.join(root, "kassa.json"), "utf8"));
    if (!Number.isInteger(info.build) || !/^[0-9a-z-]{3,40}$/.test(info.version) || !info.files || !info.files["index.html"]) throw new Error("kassa.json не похож на сборку");
    return info;
  }

  /** Самая новая сборка из пришедших; файлы те же — ничего не делаем. */
  function refresh() {
    const found = bundles.map((f) => { try { const s = fs.statSync(f); return { f, key: `${f}:${s.mtimeMs}:${s.size}` }; } catch (_) { return null; } }).filter(Boolean);
    const key = found.map((x) => x.key).join("|");
    if (key === tried) return live;
    tried = key;
    let best = null;
    for (const { f } of found) {
      const tmp = path.join(dir, `new-${process.pid}-${Date.now()}`);
      try {
        const build = JSON.parse(execFileSync("tar", ["-xzOf", f, "./kassa.json"], { maxBuffer: 1 << 24, stdio: ["ignore", "pipe", "ignore"] }).toString("utf8"));
        if (best && best.info.build >= build.build) continue;
        const root = path.join(dir, String(build.version).replace(/[^0-9a-z-]/g, ""));
        if (!fs.existsSync(path.join(root, "kassa.json"))) {
          fs.mkdirSync(tmp, { recursive: true });
          execFileSync("tar", ["-xzf", f, "-C", tmp, "--no-same-owner"], { stdio: "ignore" });
          const info = readInfo(tmp);
          for (const [n, x] of Object.entries(info.files)) if (fs.statSync(path.join(tmp, x.gz ? `${n}.gz` : n)).size !== (x.gz || x.size)) throw new Error(`${n}: файл неполный`);
          fs.rmSync(root, { recursive: true, force: true });
          fs.renameSync(tmp, root);
        }
        best = { root, info: readInfo(root) };
      } catch (e) {
        log(`веб-касса: сборка ${path.basename(f)} не подходит: ${e.message}`);
        try { fs.rmSync(tmp, { recursive: true, force: true }); } catch (_) { /* нечего убирать */ }
      }
    }
    // Новая не распаковалась — работает прежняя.
    if (best) {
      if (!live || live.info.version !== best.info.version) log(`веб-касса: версия ${best.info.version}`);
      live = best;
      for (const n of safeList(dir)) if (n !== path.basename(best.root)) try { fs.rmSync(path.join(dir, n), { recursive: true, force: true }); } catch (_) { /* уберём в другой раз */ }
    }
    return live;
  }
  const safeList = (d) => { try { return fs.readdirSync(d); } catch (_) { return []; } };

  /** rel — путь после /kassa/ ("" — главная). */
  function serve(req, res, rel) {
    const plain = (code, text) => { res.writeHead(code, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" }); res.end(text); };
    let now = null;
    try { now = refresh(); } catch (e) { log(`веб-касса: ${e.message}`); }
    if (!now) return plain(503, "Веб-касса обновляется, откройте через минуту");
    const name = rel === "" ? "index.html" : rel;
    const f = Object.prototype.hasOwnProperty.call(now.info.files, name) ? now.info.files[name] : null;
    if (!f) return plain(404, "Не найдено");
    const headers = {
      "Content-Type": TYPES[path.extname(name)] || "application/octet-stream",
      "Cache-Control": "no-cache",
      ETag: `"${f.sum}"`,
      "X-Zal-Sum": f.sum,
      "Content-Security-Policy": CSP,
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      "Permissions-Policy": "camera=(self), microphone=(), geolocation=()",
      "X-Robots-Tag": "noindex",
      Vary: "Accept-Encoding",
    };
    if (String(req.headers["if-none-match"] || "").includes(f.sum)) { res.writeHead(304, headers); return res.end(); }
    // Сжатое — как есть: распаковывать на сервере ради древнего браузера не будем.
    const zipped = f.gz && /\bgzip\b/.test(String(req.headers["accept-encoding"] || ""));
    if (f.gz && !zipped) return plain(406, "Обновите браузер");
    if (zipped) headers["Content-Encoding"] = "gzip";
    headers["Content-Length"] = f.gz || f.size;
    res.writeHead(200, headers);
    if (req.method === "HEAD") return res.end();
    const s = fs.createReadStream(path.join(now.root, f.gz ? `${name}.gz` : name));
    s.on("error", () => res.destroy());
    res.on("close", () => s.destroy());
    s.pipe(res);
  }

  return { serve, info: () => { try { const n = refresh(); return n ? { build: n.info.build, version: n.info.version } : null; } catch (_) { return null; } } };
}

module.exports = { createKassaWeb, CSP };
