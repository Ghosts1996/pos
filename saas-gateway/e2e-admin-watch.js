"use strict";
// Панель платформы: карточка «Сторож» на «Обзоре» и пункт в колокольчике.
// NODE_PATH=… node e2e-admin-watch.js [--shots папка]
const assert = require("assert/strict");
const path = require("path");
const st = require("./e2e-cabinet-stand");

async function main() {
  const at = Date.now();
  const bad = { bad: 5, sure: true, since: at - 40 * 60000, told: at, text: "Письма не уходят: 535 <Authentication> failed" };
  await st.ref("platformStatus/watchman").set({
    checks: { mail: bad }, at,
    journal: [
      { at: at - 3 * 3600000, kind: "fixed", title: "Сборка приложений для касс", text: "Не собралось: <b>Берег</b> — запустил сборку заново" },
      { at: at - 3600000, kind: "ok", title: "База данных", text: "Запись идёт 4 с — прошло само за 3 мин" },
    ],
  });
  await st.server.watchman.tick();
  const boss = await st.user("boss@test.ru");
  await st.ref(`superAdmins/${boss.uid}`).set({ role: "owner", createdAt: st.T(at) });
  const page = await st.open(boss, { hash: "#/admin" });
  const box = page.locator("#admin-watch");
  await box.getByText("не в порядке").waitFor();
  const text = async (l) => (await l.innerText()).replace(/\s+/g, " ");
  const t = await text(box);
  assert.match(t, /Почта сервера/);
  assert.match(t, /Письма не уходят: /);
  await box.locator("summary").click();
  assert.match(await text(box), /починил сам.*Сборка приложений для касс: Не собралось: <b>Берег<\/b>/);
  if (st.shots) await box.screenshot({ path: path.join(st.shots, "watch.png") });
  // Колокольчик виден на телефоне; на компьютере он в боковом меню.
  await page.setViewportSize({ width: 390, height: 844 });
  if (st.shots) await page.screenshot({ path: path.join(st.shots, "watch-phone.png") });
  await page.click("#f-adm-bell");
  assert.match(await text(page.locator("#f-adm-inbox")), /Сторож: .*почта сервера/);
  assert.deepEqual(st.errors, []);
  await st.close();
  st.say("e2e-admin-watch: ок");
}
main().then(() => process.exit(0), (e) => { st.say(e.stack || e, st.errors, st.serverLog.slice(-5)); process.exit(1); });
