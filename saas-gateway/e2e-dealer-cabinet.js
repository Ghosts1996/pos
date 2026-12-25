"use strict";
/**
 * Кабинет дилера: сначала реквизиты, потом договор и «Начать работу»; дилер с
 * прежней редакцией подтверждает новую.
 *   NODE_PATH=/opt/node22/lib/node_modules node e2e-dealer-cabinet.js [--shots <папка>]
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");
const st = require("./e2e-cabinet-stand");

const legal = {
  "f-dl-name": "Петров Пётр Петрович", "f-dl-inn": "500100732259", "f-dl-ogrn": "304500116000157", "f-dl-address": "г. Казань, ул. Мира, 1",
  "f-dl-account": "40802810000000000001", "f-dl-bank": "Банк", "f-dl-bik": "044525225",
};
const has = (page, text) => page.waitForFunction((t) => document.body.innerText.toLowerCase().includes(t), text.toLowerCase());

(async () => {
  const u = await st.user("dealer@test.ru");
  const ref = st.server.partnersStore().doc("partners/PD1");
  await ref.set({ uid: u.uid, email: u.email, name: "Пётр", code: "PETR1", kind: "dealer", discountPct: 30, percent: 0, status: "active", createdAt: st.T(Date.now()) });
  const shot = async (p, name) => { if (st.shots) await p.screenshot({ path: path.join(st.shots, `${name}.png`), fullPage: true }); };
  const p = await st.open(u, { width: 390, height: 844, hash: "#/partner" });
  await p.waitForSelector("#f-dl-legal-save");
  assert.ok((await p.innerText(".pt-terms")).includes("Ваши реквизиты"));
  assert.strictEqual(await p.$("#f-dl-accept"), null, "до реквизитов договор не принять");
  await shot(p, "1-реквизиты");
  for (const [id, v] of Object.entries(legal)) if (id !== "f-dl-bank") await p.fill(`#${id}`, v);
  await p.click("#f-dl-legal-save");
  await has(p, "Осталось указать: банк");
  await p.fill("#f-dl-bank", legal["f-dl-bank"]);
  await p.click("#f-dl-legal-save");
  await p.waitForSelector("#f-dl-accept");
  assert.match(await p.innerText(".pt-terms"), /ИНН\s500100732259/);
  await shot(p, "2-договор");
  // Вернуться исправить и снова дальше.
  await p.click("#f-dl-legal-edit");
  await p.waitForSelector("#f-dl-legal-save");
  await p.click("#f-dl-legal-save");
  await p.waitForSelector("#f-dl-accept");
  const dl = p.waitForEvent("download");
  await p.click("#f-dl-contract");
  assert.ok(fs.statSync(await (await dl).path()).size > 3000);
  await p.check("#f-dl-terms");
  await p.click("#f-dl-accept");
  await p.waitForFunction(() => !document.getElementById("f-dl-accept"));
  await has(p, "баланс");
  assert.ok((await ref.get()).data().dealerTermsAcceptedAt);
  assert.ok(await p.evaluate(() => document.documentElement.scrollWidth <= innerWidth), "прокрутка вбок");
  await p.context().close();

  await ref.set({ dealerTermsEdition: "Редакция № 1 от 11 декабря 2026 г." }, { merge: true });
  const q = await st.open(u, { hash: "#/partner" });
  await q.waitForSelector("#f-dl-reaccept");
  await shot(q, "3-новая редакция");
  await q.click("#f-dl-reaccept");
  await q.waitForFunction(() => !document.getElementById("f-dl-reaccept"));
  assert.match((await ref.get()).data().dealerTermsEdition, /№ 2/);
  assert.deepStrictEqual(st.errors, []);
  st.say("dealer: ok");
  await st.close();
  process.exit(0);
})().catch(async (e) => { st.say(e); await st.close(); process.exit(1); });
