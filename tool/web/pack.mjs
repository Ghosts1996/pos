/* Упаковать собранную веб-кассу (flutter build web) в один файл для сервера.
 *
 *   node tool/web/pack.mjs build/web <номер сборки> kassa-web.tgz
 *
 * Внутри: сжатые заранее файлы (сервер отдаёт готовое, не нагружая
 * процессор) и kassa.json — номер, версия и отпечатки. Раздаёт
 * saas-gateway/kassa-web.js, на телефоне хранит web/sw.js.
 */
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { constants, gzipSync } from "node:zlib";

const [src, buildArg, out] = process.argv.slice(2);
const build = Number(buildArg);
if (!src || !out || !Number.isInteger(build) || build <= 0) {
  console.error("node tool/web/pack.mjs <папка сборки> <номер сборки> <файл.tgz>");
  process.exit(1);
}

// Не нужно на айфоне: отладка, другие движки, словари и значки приложения гостя.
const SKIP = [
  /\.symbols$/, /\.map$/, /^\.last_build_id$/, /^flutter\.js$/, /^flutter_service_worker\.js$/, /^version\.json$/, /^favicon\.png$/,
  /^canvaskit\/(chromium|webparagraph)\//, /^canvaskit\/(skwasm|wimp)/,
  /^assets\/assets\/i18n\//, /^assets\/assets\/icon\/(guest_|kolibri|app_icon|icon_)/,
];
const files = [];
const walk = (dir, pre) => {
  for (const e of readdirSync(join(src, dir), { withFileTypes: true })) {
    const name = pre + e.name;
    if (e.isDirectory()) walk(join(dir, e.name), `${name}/`);
    else if (!SKIP.some((r) => r.test(name))) files.push(name);
  }
};
walk("", "");
files.sort();
for (const must of ["index.html", "boot.js", "sw.js", "flutter_bootstrap.js", "main.dart.js", "canvaskit/canvaskit.js", "canvaskit/canvaskit.wasm", "assets/FontManifest.json"]) {
  if (!files.includes(must)) throw new Error(`в сборке нет ${must}`);
}

const sum = (b) => createHash("sha256").update(b).digest("hex").slice(0, 16);
const bodies = new Map(files.map((n) => [n, readFileSync(join(src, n))]));
const listed = {};
for (const n of files) if (n !== "sw.js" && n !== "assets/NOTICES") listed[n] = [sum(bodies.get(n)), bodies.get(n).length];
const version = `${build}-${sum(JSON.stringify(listed)).slice(0, 8)}`;
const sw = bodies.get("sw.js").toString("utf8");
const filled = sw.replace("/*VERSION*/", version).replace("{/*FILES*/}", JSON.stringify(listed));
if (filled === sw || filled.includes("/*FILES*/") || filled.includes("/*VERSION*/")) throw new Error("sw.js: некуда вписать версию");
bodies.set("sw.js", Buffer.from(filled));

const tmp = mkdtempSync(join(tmpdir(), "kassa-web-"));
const info = { build, version, files: {} };
for (const [n, body] of bodies) {
  const gz = /\.(js|json|css|html|wasm|ttf|otf|bin|frag|svg)$|NOTICES$/.test(n) ? gzipSync(body, { level: constants.Z_BEST_COMPRESSION }) : null;
  const packed = gz && gz.length < body.length * 0.95;
  const file = join(tmp, packed ? `${n}.gz` : n);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, packed ? gz : body);
  info.files[n] = { sum: sum(body), size: body.length, ...(packed ? { gz: gz.length } : {}) };
}
writeFileSync(join(tmp, "kassa.json"), JSON.stringify(info));
const target = resolve(out);
if (existsSync(target)) rmSync(target);
execFileSync("tar", ["-czf", target, "--owner=0", "--group=0", "--sort=name", "--mtime=2026-01-01", "-C", tmp, "."]);
rmSync(tmp, { recursive: true, force: true });
// Значок без шрифта — пустой квадрат на экране, а чужие серверы касса не зовёт.
const program = readFileSync(join(src, "main.dart.js"), "utf8");
const missing = [...new Set(program.match(/(?:notocoloremoji|notosanssymbols2?|notosansmath|notosans|roboto)\/v\d+\/[\w.-]+\.(?:woff2|ttf)/g) || [])].filter((n) => !info.files[`fallback/${n}`]);
if (missing.length) { console.error(`нет запасных шрифтов (web/fallback):\n${missing.join("\n")}`); process.exit(1); }
const wire = Object.values(info.files).reduce((n, f) => n + (f.gz || f.size), 0);
console.log(`касса ${version}: файлов ${files.length}, качать ${(wire / 1048576).toFixed(1)} МБ`);
