"use strict";
/**
 * Стенд веб-кассы: та самая сборка, что уйдёт на сервер (адрес
 * https://pii.zalpos.ru/saas/kassa/), настоящий server.js и браузер в роли
 * айфона. Адрес подменяется внутри браузера, наружу ничего не идёт.
 *
 *   KASSA_WEB_BUNDLE=<файл.tgz> node e2e-kassa-web.js
 */
const { execFileSync } = require("child_process");
const fs = require("fs");
const http = require("http");
const https = require("https");
const os = require("os");
const path = require("path");
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "kassa-stand-"));
process.env.KASSA_WEB_DIR = path.join(tmp, "live");
const st = require("./e2e-cabinet-stand");
const { chromium, devices } = require("playwright");

execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=pii.zalpos.ru", "-keyout", path.join(tmp, "k.pem"), "-out", path.join(tmp, "c.pem")], { stdio: "ignore" });
const TLS = st.PORT + 3;
let down = false; // «пропал интернет»
const sockets = new Set();
const proxy = https.createServer({ key: fs.readFileSync(path.join(tmp, "k.pem")), cert: fs.readFileSync(path.join(tmp, "c.pem")) }, (req, res) => {
  if (down) return req.socket.destroy();
  const saas = req.url.startsWith("/saas/");
  const up = http.request({ host: "127.0.0.1", port: saas ? st.PORT : st.PORT + 2, method: req.method, path: saas ? req.url.slice(5) : req.url, headers: req.headers }, (r) => {
    res.writeHead(r.statusCode, r.headers);
    r.pipe(res);
    r.on("error", () => res.destroy());
  });
  up.on("error", () => res.destroy());
  res.on("close", () => up.destroy());
  req.pipe(up);
  return undefined;
});
proxy.on("connection", (s) => { sockets.add(s); s.on("close", () => sockets.delete(s)); });
proxy.listen(TLS, "127.0.0.1");
const net = (on) => { down = !on; if (!on) for (const s of sockets) s.destroy(); };

const URL_ = "https://pii.zalpos.ru/saas/kassa/";
let browser = null;
const outside = new Set(); // куда касса попыталась пойти мимо своего сервера
const errors = [];
async function phone({ model = "iPhone 13", installed = true, state, scale = 1, dark } = {}) {
  browser = browser || await chromium.launch({
    // Мимо стенда — никуда: чужой адрес упрётся в закрытый порт.
    proxy: { server: "http://127.0.0.1:9", bypass: "pii.zalpos.ru" }, env: { ...process.env, HTTPS_PROXY: "", https_proxy: "", HTTP_PROXY: "", http_proxy: "" },
    args: [`--host-resolver-rules=MAP pii.zalpos.ru:443 127.0.0.1:${TLS}`, "--ignore-certificate-errors", "--use-gl=swiftshader", "--enable-unsafe-swiftshader"],
  });
  const d = { ...devices[model] };
  delete d.defaultBrowserType;
  const ctx = await browser.newContext({ ...d, deviceScaleFactor: scale, ignoreHTTPSErrors: true, locale: "ru-RU", storageState: state, colorScheme: dark === false ? "light" : "dark" });
  await ctx.addInitScript((on) => { Object.defineProperty(Navigator.prototype, "standalone", { get: () => on, configurable: true }); }, installed);
  const page = await ctx.newPage();
  page.setDefaultTimeout(30000);
  page.on("request", (r) => { const u = new URL(r.url()); if (/^http/.test(u.protocol) && u.host !== "pii.zalpos.ru") outside.add(u.host); });
  page.on("response", (r) => { if (r.status() === 404) errors.push(`404 ${r.url().split("/kassa/").pop()}`); });
  page.on("pageerror", (e) => errors.push(`${e} ${e.stack || ""}`.slice(0, 900)));
  page.on("console", (m) => { if (m.type() === "error") errors.push(m.text().slice(0, 400)); });
  return { ctx, page };
}

/** Экран кассы рисуется на холсте; кнопки и надписи видны через дерево для
 *  диктора — его включает сама Flutter. */
async function ready(page) {
  await page.waitForSelector("flt-semantics-placeholder", { state: "attached", timeout: 90000 });
  await page.evaluate(() => document.querySelector("flt-semantics-placeholder").click());
  await page.waitForSelector("flt-semantics", { state: "attached" });
}
const texts = (page) => page.evaluate(() => {
  const out = [];
  for (const e of document.querySelectorAll("flt-semantics, flt-semantics input, flt-semantics textarea")) {
    const t = e.getAttribute("aria-label") || (e.children.length ? "" : e.textContent);
    if (t && t.trim()) out.push(t.trim().replace(/\n/g, " / "));
  }
  return out;
});
const find = (page, re) => page.evaluateHandle((src) => {
  const r = new RegExp(src, "i");
  const all = [...document.querySelectorAll("flt-semantics, flt-semantics input, flt-semantics textarea")].filter((e) => r.test(e.getAttribute("aria-label") || (e.querySelector("flt-semantics") ? "" : e.textContent) || ""));
  return all.find((e) => e.getAttribute("role") === "button" || e.hasAttribute("flt-tappable") || /INPUT|TEXTAREA/.test(e.tagName)) || all[0] || null;
}, re.source);
async function wait(page, re, ms = 12000) {
  const end = Date.now() + ms;
  for (;;) {
    const h = await find(page, re);
    if (h.asElement()) return h.asElement();
    if (Date.now() > end) throw new Error(`нет «${re.source}»; на экране: ${(await texts(page)).join(" | ").slice(0, 900)}`);
    await page.waitForTimeout(150);
  }
}
/** Нажатие пальцем туда, где элемент нарисован. */
async function tap(page, re, ms) {
  let b = null;
  const { width, height } = page.viewportSize();
  for (let i = 0; i < 12; i++) {
    const el = await wait(page, re, ms);
    await page.waitForTimeout(120);
    b = await el.boundingBox();
    if (!b) throw new Error(`«${re.source}» не на экране`);
    const y = b.y + b.height / 2;
    if (y > 60 && y < height - 24) break;
    await page.mouse.move(width / 2, height / 2);
    await page.mouse.wheel(0, y < 60 ? -240 : 240); // прокрутить до кнопки
    await page.waitForTimeout(200);
  }
  await page.touchscreen.tap(b.x + b.width / 2, b.y + b.height / 2);
  await page.waitForTimeout(250);
}
const close = async () => { if (browser) await browser.close(); await st.close(); proxy.close(); fs.rmSync(tmp, { recursive: true, force: true }); };

module.exports = { ...st, phone, ready, texts, wait, tap, net, close, outside, kassaErrors: errors, URL: URL_, TLS };
