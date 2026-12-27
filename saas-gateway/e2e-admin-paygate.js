"use strict";
// Панель платформы: карточка «Работа без оплаты» — числа, список, включение и
// выключение строгого режима. NODE_PATH=… node e2e-admin-paygate.js [--shots папка]
const assert = require("assert/strict");
const path = require("path");
const st = require("./e2e-cabinet-stand");

async function main() {
  await st.venue("okv", "Оплаченное");
  await st.venue("nost", "Без отметки", { status: null });
  await st.ref("tenants/orph").set({ name: "Без сети", status: "active", chainId: "nope", ownerUserId: "x" });
  await st.ref("tenants/lost").set({ name: "Потерянное", ownerUserId: "x" });
  await st.ref("tenants/off").set({ name: "Не оплатило", status: "past_due", ownerUserId: "x" });
  const boss = await st.user("boss@test.ru");
  await st.ref(`superAdmins/${boss.uid}`).set({ role: "owner", createdAt: st.T(Date.now()) });
  const page = await st.open(boss, { hash: "#/admin" });
  await page.locator("[data-tab='tenants'], [data-atab='tenants']").first().click();
  await page.waitForSelector("#f-paygate-btn");
  const box = page.locator("#f-adm-paygate");
  const t = (await box.innerText()).replace(/\s+/g, " ");
  assert.match(t, /Живых заведений: 5, работают: 4/);
  assert.match(t, /2 — без отметки об оплате \(у 1 её возьмём из подписки\)/);
  assert.match(t, /Без оплаты останутся: 2 \(7 дней отсрочки\)/);
  if (st.shots) await box.screenshot({ path: path.join(st.shots, "paygate.png") });
  await page.click("#f-paygate-btn");
  await page.click(".zd-overlay .zd-ok");
  await box.getByText("строгий режим включён").waitFor();
  assert.equal((await st.ref("tenants/nost").get()).data().status, "active");
  const on = (await box.innerText()).replace(/\s+/g, " ");
  assert.match(on, /Скоро попросит оплату: 2/);
  await box.locator("summary").click();
  assert.match(await box.innerText(), /закроется \d\d\.\d\d\.\d{4}/);
  if (st.shots) await box.screenshot({ path: path.join(st.shots, "paygate-on.png") });
  await page.click("#f-paygate-btn");
  await box.getByText("только записываем").waitFor();
  assert.deepEqual(st.errors, []);
  await st.close();
  st.say("e2e-admin-paygate: ок");
}
main().then(() => process.exit(0), (e) => { st.say(e.stack || e, st.errors, st.serverLog.slice(-5)); process.exit(1); });
