// Плавность кассы на айфоне (web/boot.js): телефону не хватает сил — рисуем
// менее подробно; хватает, экономит заряд или открыта клавиатура — не трогаем.
"use strict";
const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const code = fs.readFileSync(path.join(__dirname, "..", "web", "boot.js"), "utf8");
const part = code.slice(code.indexOf('const KEY = "zal_soft_screen"'), code.indexOf("let stuck = 0;"));
assert.ok(part.includes("function watchSmooth") && part.includes("watchSmooth();"), "кусок про плавность на месте");

/** Телефон: [busy] — сколько мс длится кадр под пальцем, [idle] — в покое. */
function phone({ busy, idle = 16.7, dpr = 3, saved = null, field = null, voice = 0 }) {
  let now = 1000, frame = null, touch = null, resized = 0;
  const store = { zal_soft_screen: saved };
  const w = { devicePixelRatio: dpr, visualViewport: { dispatchEvent: () => { resized++; } } };
  const ctx = {
    window: w, Date: { now: () => 1e12 }, Number, Math, Object, String,
    performance: { now: () => now }, document: { activeElement: field, querySelector: () => ({ childElementCount: voice }) }, Event: class {},
    localStorage: { getItem: (k) => store[k], setItem: (k, v) => { store[k] = v; } },
    requestAnimationFrame: (f) => { frame = f; },
    addEventListener: (n, f) => { touch = f; }, removeEventListener: () => { touch = null; },
  };
  vm.runInNewContext(part, ctx);
  const step = (ms) => { now += ms; const f = frame; frame = null; if (f) f(now); };
  const scroll = (frames) => { for (let i = 0; i < frames; i++) { if (touch) touch(); step(typeof busy === "function" ? busy(i) : busy); } };
  const rest = () => { for (let i = 0; i < 200 && frame; i++) step(idle); };
  return { w, store, scroll, rest, resized: () => resized, sleeping: () => !frame };
}

let p = phone({ busy: 50 });
p.scroll(30); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "мало движений — рано судить");
p.scroll(100);
assert.equal(p.w.devicePixelRatio, 3, "во время движения экран не дёргаем");
p.rest();
assert.equal(p.w.devicePixelRatio, 2, "кадры рвутся — рисуем менее подробно");
assert.equal(p.resized(), 1, "движок узнал о смене");
assert.ok(p.store.zal_soft_screen, "запомнили");

p = phone({ busy: 16.7 });
p.scroll(300); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "телефон успевает — резкость полная");
assert.ok(p.sleeping(), "в покое ничего не считаем");

p = phone({ busy: (i) => (i % 10 ? 16.7 : 60) });
p.scroll(300); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "редкая заминка — не повод");

p = phone({ busy: 33.4, idle: 33.4 });
p.scroll(300); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "режим экономии заряда — 30 кадров, это не рывки");

p = phone({ busy: 50, field: { tagName: "INPUT" } });
p.scroll(200); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "открыта клавиатура — размер не трогаем");
p = phone({ busy: 50, voice: 3 });
p.scroll(200); p.rest();
assert.equal(p.w.devicePixelRatio, 3, "экран читает диктор — рамки слов уехали бы от кнопок");

p = phone({ busy: 16.7, saved: String(1e12 - 864e5) });
assert.equal(p.w.devicePixelRatio, 2, "на этой неделе уже не успевал — сразу вдвое");
p = phone({ busy: 16.7, saved: String(1e12 - 8 * 864e5) });
assert.equal(p.w.devicePixelRatio, 3, "через неделю пробуем снова");
p = phone({ busy: 90, dpr: 2 });
p.scroll(200); p.rest();
assert.equal(p.resized(), 0, "экран и так обычный");

// В браузере сдвиг считается в 32 битах: «1 << 62» там — ноль, и касса на
// айфоне из-за этого ждала 10 секунд перед каждой транзакцией.
const lib = path.join(__dirname, "..", "lib");
for (const f of fs.readdirSync(lib, { recursive: true }).filter((x) => x.endsWith(".dart"))) {
  const bad = fs.readFileSync(path.join(lib, f), "utf8").split("\n").filter((l) => !/^\s*\/\//.test(l) && /<<\s*(3[1-9]|[4-9]\d)\b/.test(l));
  assert.deepEqual(bad, [], `${f}: сдвиг больше 30 бит — в браузере получится другое число`);
}
console.log("плавность кассы на айфоне: всё прошло");
