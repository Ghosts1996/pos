"use strict";
// Устойчивость: ни один адрес сервера не роняет процесс и не «зависает» —
// с пустым, битым и неожиданным запросом, любым методом. Адреса берутся из
// кода server.js: новый попадает в проверку сам.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const crypto = require("crypto");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "robust-"));
const PORT = 8094;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", REJECTED_DIR: path.join(dir, "rejected"),
  SUPER_ADMINS_CACHE: path.join(dir, "sa.json"), TOBACCO_STATE_DIR: dir, GITHUB_PAT: "",
});
if (!process.env.TELEGRAM_SECRET_KEY) process.env.TELEGRAM_SECRET_KEY = crypto.randomBytes(24).toString("hex");

const short = (e) => String((e && e.stack) || e).split("\n").slice(0, 3).join(" | ");
const fatal = [];
process.on("uncaughtException", (e) => fatal.push(short(e)));
process.on("unhandledRejection", (e) => fatal.push(`promise: ${short(e)}`));
const realError = console.error;
const errors = [];
console.error = (...a) => { errors.push(a.map(String).join(" ").slice(0, 300)); };
console.warn = () => {};
require("./server.js");

function send(method, p, raw) {
  return new Promise((resolve) => {
    const req = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method, headers: { "Content-Type": "application/json" } }, (res) => {
      // Поток данных (SSE) не кончается — хватает заголовков.
      if (String(res.headers["content-type"]).includes("event-stream")) { req.destroy(); return resolve(res.statusCode); }
      res.on("data", () => {});
      res.on("end", () => resolve(res.statusCode));
    });
    req.setTimeout(8000, () => { req.destroy(); resolve(-1); });
    req.on("error", () => resolve(0));
    if (raw !== undefined) req.write(raw);
    req.end();
  });
}

const INTERNAL = ["TypeError", "RangeError", "URIError", "ReferenceError", "SyntaxError"];

async function main() {
  await new Promise((r) => setTimeout(r, 400));
  const src = fs.readFileSync(path.join(__dirname, "server.js"), "utf8");
  const routing = src.slice(src.indexOf("function routeRequest("));
  const table = src.slice(src.indexOf("const ROUTES = {"), src.indexOf("function routeRequest("));
  const exact = new Set([...routing.matchAll(/urlPath === "(\/[^"]+)"/g)].map((m) => m[1]));
  const prefix = new Set([...routing.matchAll(/urlPath\.startsWith\("(\/[^"]+)"\)/g)].map((m) => m[1]));
  const posts = [...table.matchAll(/^\s+"(\/[A-Za-z0-9_/]+)":/gm)].map((m) => m[1]);
  if (exact.size < 25 || prefix.size < 8 || posts.length < 200) {
    realError(`robust: адреса не найдены (${exact.size}, ${prefix.size}, ${posts.length})`);
    process.exit(1);
  }

  const tails = ["", "?", "?x=%", "?tenantId=%E0%A4%A&t=%&id=%00&sid=%", "?tenantId=../..&t=__proto__&origin=javascript:1&size=1e999&lat=NaN&lng=1e999&km=-1"];
  const names = ["", "%", "%E0%A4%A", "..%2f..%2fetc", "constructor", "__proto__", "x".repeat(3000), "a/b/c/d"];
  const bodies = [undefined, "", "null", "[]", "5", "\"x\"", "{", "{\"tenantId\":{},\"action\":[],\"items\":5,\"email\":{}}"];
  const jobs = [];
  for (const p of exact) for (const t of tails) for (const m of ["GET", "HEAD", "POST"]) jobs.push([m, p + t, m === "POST" ? "{}" : undefined]);
  for (const p of prefix) for (const n of names) for (const m of ["GET", "HEAD", "POST", "DELETE"]) jobs.push([m, p + n, m === "POST" ? "{}" : undefined]);
  for (const p of posts) for (const b of bodies) jobs.push(["POST", p, b]);
  for (const m of ["PUT", "PATCH", "DELETE", "TRACE"]) jobs.push([m, "/health"], [m, "/db/get"]);
  jobs.push(["GET", "//"], ["GET", "//x"], ["GET", "/"], ["GET", "/%"], ["POST", "/%"]);

  const bad = [];
  let i = 0;
  const worker = async () => {
    for (;;) {
      const k = i++;
      if (k >= jobs.length) return;
      const [m, p, raw] = jobs[k];
      const st = await send(m, p, raw);
      // 502/503 — внешняя служба не настроена на стенде: понятный ответ, а не сбой.
      if (st <= 0 || (st >= 500 && st !== 502 && st !== 503)) {
        bad.push(`${m} ${p.slice(0, 80)} ${raw === undefined ? "" : raw.slice(0, 40)} → ${st === -1 ? "нет ответа за 8 с" : st}`);
      }
    }
  };
  await Promise.all(Array.from({ length: 12 }, worker));
  const alive = await send("GET", "/health");
  console.error = realError;
  const inner = [...new Set(errors.filter((e) => INTERNAL.some((k) => e.includes(k))))];
  if (fatal.length || bad.length || inner.length || alive !== 200) {
    realError(`robust: ошибок ${bad.length}, падений ${fatal.length}, внутренних ${inner.length}, сервер ${alive}`);
    for (const x of [...new Set(fatal)].slice(0, 20)) realError(`  падение: ${x}`);
    for (const x of bad.slice(0, 40)) realError(`  ${x}`);
    for (const x of inner.slice(0, 20)) realError(`  журнал: ${x}`);
    process.exit(1);
  }
  console.log(`robust: ${jobs.length} запросов, сервер жив, внутренних ошибок нет`);
  process.exit(0);
}
main().catch((e) => { realError(e); process.exit(1); });
