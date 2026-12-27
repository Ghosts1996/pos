"use strict";
// Раздача кассы для айфона: сжатые файлы, отпечатки, строгая политика, новая
// сборка подхватывается сама, битая — нет, чужих файлов не отдаёт.
const assert = require("assert/strict");
const { execFileSync } = require("child_process");
const crypto = require("crypto");
const fs = require("fs");
const http = require("http");
const os = require("os");
const path = require("path");
const zlib = require("zlib");
const { createKassaWeb } = require("./kassa-web");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "kassa-web-"));
const sum = (b) => crypto.createHash("sha256").update(b).digest("hex").slice(0, 16);
function bundle(file, build, { broken = false } = {}) {
  const src = fs.mkdtempSync(path.join(dir, "src-"));
  const info = { build, version: `${build}-${sum(String(build)).slice(0, 8)}`, files: {} };
  for (const [n, text, gz] of [["index.html", `<html>${build}</html>`, true], ["main.dart.js", "код ".repeat(400) + build, true], ["icons/a.png", "png", false], ["sw.js", `// ${build}`, true]]) {
    const body = Buffer.from(text), packed = gz ? zlib.gzipSync(body) : body;
    fs.mkdirSync(path.dirname(path.join(src, n)), { recursive: true });
    fs.writeFileSync(path.join(src, gz ? `${n}.gz` : n), broken && n === "main.dart.js" ? packed.subarray(0, 20) : packed);
    info.files[n] = { sum: sum(body), size: body.length, ...(gz ? { gz: packed.length } : {}) };
  }
  fs.writeFileSync(path.join(src, "kassa.json"), JSON.stringify(info));
  execFileSync("tar", ["-czf", `${file}.t`, "-C", src, "."]);
  fs.renameSync(`${file}.t`, file);
  return info;
}

(async () => {
  const a = path.join(dir, "a.tgz"), b = path.join(dir, "b.tgz");
  const web = createKassaWeb({ bundles: [a, b], dir: path.join(dir, "live"), log: () => {} });
  const srv = http.createServer((req, res) => { let rel = req.url.slice("/kassa/".length); try { rel = decodeURIComponent(rel); } catch (_) { /* как есть */ } web.serve(req, res, rel); });
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const get = (p, headers = {}, method = "GET") => new Promise((ok, no) => {
    const q = http.request({ port: srv.address().port, path: p, method, headers }, (res) => {
      const parts = [];
      res.on("data", (c) => parts.push(c));
      res.on("end", () => { const raw = Buffer.concat(parts); ok({ status: res.statusCode, h: res.headers, body: (res.headers["content-encoding"] === "gzip" && raw.length ? zlib.gunzipSync(raw) : raw).toString() }); });
    });
    q.on("error", no);
    q.end();
  });
  const gz = { "accept-encoding": "gzip" };

  assert.ok((await get("/kassa/", gz)).status >= 400, "сборки ещё нет — ошибка, а не пустая страница");
  bundle(a, 10);
  let r = await get("/kassa/", gz);
  assert.deepEqual([r.status, r.body], [200, "<html>10</html>"]);
  assert.match(r.h["content-security-policy"], /default-src/);
  assert.ok(!/https?:\/\/(?!pii\.zalpos\.ru)[a-z]/.test(r.h["content-security-policy"]), "чужие адреса не разрешены");
  assert.match(r.h["permissions-policy"], /camera=\(self\)/);
  assert.equal(r.h["x-content-type-options"], "nosniff");
  r = await get("/kassa/main.dart.js", gz);
  assert.ok(r.h["x-zal-sum"] && r.body.endsWith("10"));
  assert.equal((await get("/kassa/main.dart.js", { ...gz, "if-none-match": r.h.etag })).status, 304);
  assert.equal((await get("/kassa/main.dart.js")).status, 406, "без сжатия не отдаём");
  for (const p of ["kassa.json", "kassa.json.gz", "index.html.gz", "../server.js", "../../server.js", "..%2f..%2fserver.js", "%2e%2e/%2e%2e/server.js", "__proto__", "constructor", "icons", "%zz"]) {
    assert.equal((await get(`/kassa/${p}`, gz)).status, 404, p);
  }
  r = await get("/kassa/icons/a.png", gz, "HEAD");
  assert.deepEqual([r.status, r.body], [200, ""]);

  bundle(b, 12); // пришла от сборщика — новее
  assert.equal((await get("/kassa/", gz)).body, "<html>12</html>");
  bundle(b, 14, { broken: true }); // недокачалась — работает прежняя годная
  r = await get("/kassa/", gz);
  assert.equal(r.status, 200);
  assert.ok(["<html>10</html>", "<html>12</html>"].includes(r.body), r.body);
  bundle(a, 15);
  assert.equal((await get("/kassa/", gz)).body, "<html>15</html>");

  srv.close();
  fs.rmSync(dir, { recursive: true, force: true });
  console.log("test.kassa-web: ok");
  process.exit(0);
})().catch((e) => { process.stderr.write(`${e.stack}\n`); process.exit(1); });
