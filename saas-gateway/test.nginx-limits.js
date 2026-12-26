// Пределы nginx (nginx-limits.sh) на настоящем nginx: обычный посетитель их не
// замечает, перегрузка получает 429, «капающий» запрос закрывается, а при
// любой беде настройки возвращаются как были. Нет nginx — проверка пропущена.
const assert = require("assert");
const fs = require("fs");
const http = require("http");
const net = require("net");
const os = require("os");
const path = require("path");
const { execFileSync, spawnSync, spawn } = require("child_process");

const has = (c) => spawnSync("sh", ["-c", `command -v ${c}`]).status === 0;
if (!has("nginx") || !has("curl") || process.getuid() !== 0) {
  console.log("nginx-limits: nginx не установлен — проверка пропущена");
  process.exit(0);
}

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "zal-nginx-"));
fs.chmodSync(dir, 0o755);
const etc = `${dir}/etc`;
fs.mkdirSync(`${etc}/conf.d`, { recursive: true });
const script = path.join(__dirname, "nginx-limits.sh");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const freePort = () => new Promise((r) => { const s = net.createServer().listen(0, "127.0.0.1", () => { const { port } = s.address(); s.close(() => r(port)); }); });

let ngx = null, api = null;
const finish = (code) => { try { ngx && ngx.kill("SIGTERM"); } catch (_) { /* уже закрыт */ } try { api && api.close(); } catch (_) { /* уже закрыт */ } process.exitCode = code; setTimeout(() => process.exit(code), 500); };

async function main() {
  const [web, up] = [await freePort(), await freePort()];
  api = http.createServer((req, res) => {
    if (req.url === "/listen") { res.writeHead(200, { "X-Accel-Buffering": "no" }); const beat = setInterval(() => res.write("data: 1\n\n"), 5000); res.on("close", () => clearInterval(beat)); res.write("data: 1\n\n"); return; }
    let n = 0;
    req.on("data", (c) => (n += c.length));
    req.on("end", () => res.end(`ok ${n}`));
  }).listen(up, "127.0.0.1");

  // Как на сервере: nginx.conf из Ubuntu, отдельный файл API в conf.d.
  // Адрес посетителя подменяется заголовком — чтобы в проверке их было много.
  const mainConf = `user root;
worker_processes 1;
pid ${dir}/nginx.pid;
error_log ${dir}/error.log warn;
events {
	worker_connections 768;
}
http {
	access_log off;
	keepalive_timeout 65;
	include ${etc}/conf.d/*.conf;
}
`;
  const apiConf = `server {
    listen 127.0.0.1:${web};
    server_name pii.example.ru;
    set_real_ip_from 127.0.0.1;
    real_ip_header X-Test-Ip;
    location /saas/ {
        proxy_pass http://127.0.0.1:${up}/;
        proxy_set_header X-Real-IP $remote_addr;
    }
}
`;
  fs.writeFileSync(`${etc}/nginx.conf`, mainConf);
  fs.writeFileSync(`${etc}/conf.d/pii-gateway.conf`, apiConf);
  ngx = spawn("nginx", ["-c", `${etc}/nginx.conf`, "-g", "daemon off;"], { stdio: "ignore" });
  await sleep(700);

  const env = { ...process.env, NGINX_DIR: etc, BACKUP_DIR: `${dir}/backup`, CHECK_URLS: `http://127.0.0.1:${web}/saas/health`, RELOAD_CMD: `nginx -c ${etc}/nginx.conf -s reload` };
  // Не spawnSync: подставной шлюз живёт в этом же процессе и должен отвечать.
  const run = (args = [], more = {}) => new Promise((ok) => {
    const c = spawn("bash", [script, ...args], { env: { ...env, ...more } });
    let out = "";
    c.stdout.on("data", (d) => (out += d));
    c.stderr.on("data", (d) => (out += d));
    c.on("close", (code) => ok({ code, out }));
  });
  const files = () => fs.readdirSync(`${etc}/conf.d`).sort().join();
  const ask = (ip, url = "/saas/x", body = null) => new Promise((r) => {
    const q = http.request({ host: "127.0.0.1", port: web, path: url, method: body ? "POST" : "GET", agent: false, headers: { "X-Test-Ip": ip } }, (a) => { let s = ""; a.on("data", (c) => (s += c)); a.on("end", () => r({ code: a.statusCode, body: s })); });
    q.on("error", (e) => r({ code: 0, body: e.message }));
    q.end(body);
  });
  const many = async (n, ip) => { const o = {}; const list = await Promise.all(Array.from({ length: n }, (_, i) => ask(typeof ip === "function" ? ip(i) : ip))); for (const a of list) o[a.code] = (o[a.code] || 0) + 1; return o; };

  // 1. Включили: свой файл рядом, чужой не тронут, соединений больше.
  let r = await run();
  assert.strictEqual(r.code, 0, r.out);
  assert.strictEqual(files(), "00-zalpos-limits.conf,pii-gateway.conf");
  assert.strictEqual(fs.readFileSync(`${etc}/conf.d/pii-gateway.conf`, "utf8"), apiConf, "настройки API не меняются");
  const edited = fs.readFileSync(`${etc}/nginx.conf`, "utf8");
  assert.ok(/worker_connections 4096;/.test(edited) && /worker_processes 1;\nworker_rlimit_nofile 16384;/.test(edited), edited);
  // Второй запуск ничего не портит.
  r = await run();
  assert.strictEqual(r.code, 0, r.out);
  assert.strictEqual(fs.readFileSync(`${etc}/nginx.conf`, "utf8"), edited, "повторный запуск — те же настройки");

  // 2. Обычная работа: полный зал за одним адресом (300 запросов разом), большое тело.
  assert.deepStrictEqual(await many(300, "203.0.113.5"), { 200: 300 });
  assert.strictEqual((await ask("203.0.113.5", "/saas/x", "я".repeat(200000))).body, "ok 400000");

  // 3. Поток данных касс живёт дольше пауз; 401-е соединение с одного адреса — 429.
  const held = [];
  const hold = (ip) => new Promise((ok) => { const q = http.get({ host: "127.0.0.1", port: web, path: "/saas/listen", agent: false, headers: { "X-Test-Ip": ip } }, (a) => { a.on("data", () => ok(a.statusCode)); a.on("error", () => {}); if (a.statusCode !== 200) ok(a.statusCode); }); q.on("error", () => ok(0)); held.push(q); });
  const first = await Promise.all(Array.from({ length: 400 }, () => hold("203.0.113.9")));
  assert.ok(first.every((c) => c === 200), "400 потоков с одного адреса открываются");
  assert.strictEqual((await ask("203.0.113.9")).code, 429, "сверх 400 соединений — отказ");
  assert.strictEqual((await ask("203.0.113.10")).code, 200, "сосед не страдает");
  // IPv6: адреса одной сети /64 — один посетитель, соседняя сеть — другой.
  held.splice(0).forEach((q) => q.destroy());
  await sleep(300);
  await Promise.all(Array.from({ length: 400 }, (_, i) => hold(`2001:db8:1:2:${(i + 1).toString(16)}::1`)));
  assert.strictEqual((await ask("2001:db8:1:2:ffff::1")).code, 429, "та же сеть /64");
  assert.strictEqual((await ask("2001:db8:1:3::1")).code, 200, "другая сеть");
  held.splice(0).forEach((q) => q.destroy());

  // 4. Перегрузка одним адресом: лишнее — 429, сервер и остальные живы.
  const flood = { 200: 0, 429: 0 };
  await Promise.all(Array.from({ length: 60 }, async () => { for (let i = 0; i < 60; i++) { const a = await ask("198.51.100.7"); flood[a.code] = (flood[a.code] || 0) + 1; } }));
  assert.ok(flood[429] > 500 && flood[200] >= 1000 && Object.keys(flood).length === 2, JSON.stringify(flood));
  assert.strictEqual((await ask("198.51.100.8")).code, 200);
  // Свой адрес сервера — без предела.
  const own = {};
  await Promise.all(Array.from({ length: 50 }, async () => { for (let i = 0; i < 40; i++) { const a = await ask("127.0.0.1"); own[a.code] = (own[a.code] || 0) + 1; } }));
  assert.deepStrictEqual(own, { 200: 2000 });

  // 5. (LONG=1, около минуты) Недослали заголовки — соединение закрывается само (предел 20 с), поток живёт.
  if (process.env.LONG) {
    const t0 = Date.now();
    const alive = hold("203.0.113.20");
    await alive;
    await new Promise((ok) => { const s = net.connect(web, "127.0.0.1", () => s.write("GET /saas/x HTTP/1.1\r\nHost: a\r\n")); const drip = setInterval(() => s.write("X-A: 1\r\n"), 3000); s.on("error", () => {}); s.on("close", () => { clearInterval(drip); ok(); }); s.resume(); });
    const sec = (Date.now() - t0) / 1000;
    assert.ok(sec > 15 && sec < 30, `капающий запрос закрыт за ${sec} с`);
    await sleep(45000);
    assert.ok(!held[0].destroyed, "поток касс не оборвался за минуту");
  }
  held.splice(0).forEach((q) => q.destroy());

  // 6. Беда: nginx не принял настройку (такая уже есть) — всё как было.
  await run(["--off"]);
  assert.strictEqual(files(), "pii-gateway.conf", "--off убирает пределы");
  fs.writeFileSync(`${etc}/conf.d/zz.conf`, "client_body_timeout 60s;\n");
  fs.writeFileSync(`${etc}/nginx.conf`, mainConf);
  r = await run();
  assert.ok(r.code !== 0 && /как было/.test(r.out), r.out);
  assert.strictEqual(files(), "pii-gateway.conf,zz.conf");
  assert.strictEqual(fs.readFileSync(`${etc}/nginx.conf`, "utf8"), mainConf, "nginx.conf вернулся");
  fs.unlinkSync(`${etc}/conf.d/zz.conf`);
  // Сайт до правки не отвечает — не начинаем.
  r = await run([], { CHECK_URLS: "http://127.0.0.1:1/" });
  assert.ok(r.code !== 0 && /ничего не менял/.test(r.out), r.out);
  assert.strictEqual(files(), "pii-gateway.conf");
  // Настройки не перечитались; после правки сайт замолчал — откат в обоих случаях.
  const once = `${dir}/once.sh`;
  fs.writeFileSync(once, `if [ ! -e ${dir}/did ]; then touch ${dir}/did; nginx -c ${etc}/nginx.conf -s stop; else exit 0; fi\n`);
  for (const [cmd, why] of [["false", /не перечитал/], [`sh ${once}`, /стали другими/]]) {
    r = await run([], { RELOAD_CMD: cmd });
    assert.ok(r.code !== 0 && why.test(r.out) && /как было/.test(r.out), r.out);
    assert.strictEqual(files(), "pii-gateway.conf");
    assert.strictEqual(fs.readFileSync(`${etc}/nginx.conf`, "utf8"), mainConf);
  }
  ngx = spawn("nginx", ["-c", `${etc}/nginx.conf`, "-g", "daemon off;"], { stdio: "ignore" });
  await sleep(700);
  assert.strictEqual((await ask("203.0.113.5")).code, 200, "после всех бед сайт отвечает");
  console.log(`nginx-limits: ок (перегрузка: ${flood[200]} пропущено, ${flood[429]} отклонено)`);
}
main().then(() => finish(0), (e) => { console.error(e); try { console.error(execFileSync("tail", ["-5", `${dir}/error.log`], { encoding: "utf8" })); } catch (_) { /* журнала нет */ } finish(1); });
