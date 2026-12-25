// Живые сцены инструкции (saas/console/guide-scenes.js): каждое касание,
// ввод и перемена на экране находят свою кнопку или поле. Переименовали
// кнопку в общем экране — сцена, которая на неё жала, не должна замереть.
import assert from "node:assert";
import fs from "node:fs";
import { SCENES } from "../saas/console/guide-scenes.js";

const bad = [], old = [];
// Надписи прежнего вида кассы: на экранах и в подписях их больше нет.
const GONE = ["Закрыть стол", "Показать список", "Перейти к чеку", "Начать сеанс", "Банковской картой:", "Работа заведения", "гирлянд"];
let frames = 0;
for (const [id, scene] of Object.entries(SCENES)) {
  assert(scene.frames.length && scene.label, `${id}: пустая сцена`);
  scene.frames.forEach((f, i) => {
    frames++;
    const html = f.screen + (f.over ? f.over.html : "");
    const at = `${id}, шаг ${i + 1}`;
    if (/undefined|\[object|NaN/.test(html)) bad.push(`${at}: в разметке undefined`);
    if (!f.cap) bad.push(`${at}: нет подписи`);
    for (const a of f.acts || []) {
      if (a.tap && !html.includes(`data-tap="${a.tap}"`)) bad.push(`${at}: нажимать некуда — ${a.tap}`);
      if (a.type && !html.includes(`data-type="${a.type}"`)) bad.push(`${at}: нет поля — ${a.type}`);
      if (a.mark && !html.includes(`data-mark="${a.mark}"`)) bad.push(`${at}: нечему меняться — ${a.mark}`);
      if (a.drag && !html.includes(`data-tap="${a.drag}"`)) bad.push(`${at}: нечего тянуть — ${a.drag}`);
    }
    for (const w of GONE) if (html.includes(w) || f.cap.includes(w)) old.push(`${at}: «${w}»`);
  });
}
assert.deepStrictEqual(bad, [], "сцены с пустыми касаниями");
assert.deepStrictEqual(old, [], "надписи прежнего вида кассы");
// Столы демо и инструкции рисует тот же код, что у гостя, а тот — как в кассе.
const at = (f) => fs.readFileSync(new URL(`../saas/${f}/hall-art.js`, import.meta.url), "utf8");
assert(at("console") === at("guest-web/app"), "saas/console/hall-art.js отстал — скопируйте из saas/guest-web/app");
console.log(`test.guide-scenes: ${Object.keys(SCENES).length} сцен, ${frames} шагов — всё нажимается`);
