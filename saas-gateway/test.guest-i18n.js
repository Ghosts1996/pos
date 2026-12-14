// Перевод приложения гостя: словари собраны из tool/i18n/guest-strings.json
// (веб и Android одинаковые), у переводов столько же «{}», сколько в русском,
// и переводчик веб-версии правильно подставляет числа и не трогает русский
// текст заведения.
"use strict";
const assert = require("assert");
const path = require("path");
const fs = require("fs");
const { execFileSync } = require("child_process");

const ROOT = path.join(__dirname, "..");
execFileSync(process.execPath, [path.join(ROOT, "tool/i18n/build-guest-i18n.js"), "--check"], { stdio: "inherit" });

const LANGS = ["en", "zh", "es", "de", "tr", "ar", "os", "kk", "uz"];
for (const l of LANGS) {
  const web = fs.readFileSync(path.join(ROOT, `saas/guest-web/app/i18n/${l}.json`), "utf8");
  const app = fs.readFileSync(path.join(ROOT, `assets/i18n/${l}.json`), "utf8");
  assert.strictEqual(web, app, `${l}: словари веба и Android различаются`);
  const { map } = JSON.parse(web);
  assert.ok(Object.keys(map).length > 800, `${l}: мало строк`);
  for (const [ru, out] of Object.entries(map)) {
    const h = (s) => (s.match(/\{\d?\}/g) || []).length;
    assert.strictEqual(h(out), h(ru), `${l}: «${ru}»`);
    if (l !== "os" && l !== "kk") assert.ok(!/[А-Яа-яЁё]/.test(out), `${l}: кириллица в переводе «${out}»`);
    assert.ok(!/<script|javascript:/i.test(out), `${l}: подозрительный текст «${out}»`);
  }
}

(async () => {
  // Переводчик веб-версии без браузера: подставляем словарь вручную.
  global.localStorage = { getItem: () => null, setItem() {} };
  const enMap = JSON.parse(fs.readFileSync(path.join(ROOT, "saas/guest-web/app/i18n/en.json"), "utf8")).map;
  global.fetch = async () => ({ ok: true, json: async () => ({ map: enMap }) });
  global.document = { documentElement: { classList: { toggle() {} } }, body: null, createTreeWalker: () => ({ nextNode: () => null }) };
  global.MutationObserver = class { observe() {} };
  const i18n = await import(path.join(ROOT, "saas/guest-web/app/i18n.js"));
  assert.strictEqual(i18n.t("Меню"), "Меню", "до выбора языка — русский");
  // setLang ходит в document.body — подменяем walk-цели пустыми.
  global.document.body = {};
  const ok = await i18n.setLang("en", { save: false });
  assert.ok(ok);
  assert.strictEqual(i18n.t("Меню"), "Menu");
  assert.strictEqual(i18n.t("  Мой стол "), "My table");
  assert.strictEqual(i18n.t("До уровня «Серебро» осталось 10 000 ₽ — кешбэк вырастет до 5%"),
    "10 000 ₽ left until level “Silver” — cashback will grow to 5%");
  assert.strictEqual(i18n.t("5 позиций"), "5 items");
  assert.strictEqual(i18n.t("Облепиха согреет в любую погоду"), "Облепиха согреет в любую погоду");
  assert.strictEqual(i18n.t("Hello"), "Hello");
  assert.deepStrictEqual(i18n.LANGS.map((l) => l.id), ["ru", "en", "zh", "es", "de", "tr", "ar", "os", "kk", "uz"]);
  console.log("guest-i18n: все проверки прошли");
})().catch((e) => { console.error(e); process.exit(1); });
