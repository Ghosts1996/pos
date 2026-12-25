"use strict";
// Кабинет против вредных данных: чужой код в названиях блюд, столов, продуктов,
// сотрудников, гостей, отзывах, накладных и настройках — все разделы на
// компьютере и телефоне. NODE_PATH=… node e2e-cabinet-xss.js
const assert = require("assert/strict");
const st = require("./e2e-cabinet-stand");

const X = (t) => `"><img src=x onerror="window.__pwn='${t}'"><script>window.__pwn='${t}s'</script><svg onload="window.__pwn='${t}v'">'\``;

async function main() {
  const a = await st.venue("evil", X("venue"));
  const T = st.T, now = Date.now(), DAY = 86400000;
  const put = async (col, id, d) => st.ref(`tenants/evil/${col}/${id}`).set(d);
  await put("menuCategories", "c1", { name: X("cat"), order: 1, kind: "kitchen" });
  await put("menuItems", "m1", { name: X("item"), description: X("desc"), price: 100, available: true, categoryId: "c1", imageUrl: 'x" onerror="window.__pwn=1', components: [{ inventoryItemId: "i1", weight: 100, weightUnit: "g" }], recipePortions: 1 });
  await put("inventoryItems", "i1", { name: X("stock"), category: X("scat"), unit: "kg", quantity: 1, minQuantity: 5, costPrice: 100, supplier: X("sup"), active: true });
  await put("inventoryMovements", "mv1", { itemId: "i1", itemName: X("mv"), type: "receipt", delta: 5, unit: "kg", unitCost: 90, supplier: X("sup"), note: X("note"), by: X("by"), createdAt: T(now - DAY) });
  await put("tables", "t1", { name: X("table"), zone: X("zone"), seats: 4, x: 10, y: 10, status: "free" });
  await put("employees", "e1", { name: X("emp"), role: "waiter", active: true, position: X("pos") });
  await put("devices", "d1", { deviceName: X("dev"), status: "active", createdAt: T(now), appBuild: 5, usage: X("use") });
  await put("clients", "g1", { name: X("guest"), phone: "79000000000", visits: 3, totalSpent: 5000, lastVisitAt: T(now - 5 * DAY), debtBalance: 100, debtSince: T(now - 30 * DAY) });
  await put("reviews", "r1", { rating: 1, comment: X("rev"), tableName: X("rt"), waiterName: X("rw"), createdAt: T(now - DAY) });
  await put("auditLog", "a1", { action: "refund", actorName: X("actor"), details: { reason: X("why"), amount: 500 }, createdAt: T(now - 3600000) });
  await put("stories", "s1", { title: X("st"), text: X("stt"), published: true, order: 0 });
  await put("discountCards", "dc1", { holder: X("card"), percent: 5 });
  await put("reservations", "b1", { clientName: X("bk"), tableName: X("bt"), startTime: T(now + DAY), status: "new", guests: 2 });
  await put("shifts", "sh1", { openedAt: T(now - DAY), closedAt: T(now - DAY / 2), openedBy: X("sho"), cashDiff: -500 });
  await put("sessions", "s1", { tableName: X("tbl"), employeeName: X("wa"), status: "closed", startTime: T(now - DAY), closedAt: T(now - DAY / 2), orderItems: [{ menuItemId: "m1", name: X("line"), price: 100, qty: 2 }], paymentCash: 200 });
  await put("meta", "venueProfile", { name: X("vn"), address: X("addr"), phone: X("ph"), deliveryEnabled: true, sellerName: X("sel"), reviewLinks: { yandex: "javascript:window.__pwn=2" } });
  await put("branding", "config", { appName: X("app"), primaryColor: 'red;}</style><img src=x onerror="window.__pwn=3">', logoUrl: 'x" onerror="window.__pwn=4' });
  await put("settings", "general", { timezone: X("tz") });
  await st.ref("supportTickets/x1").set({ tenantId: "evil", subject: X("tick"), text: X("tickt"), status: "open", no: 1, createdBy: a.uid, createdAt: T(now) });
  await st.ref("broadcasts/b1").set({ title: X("bc"), text: `${X("bct")} javascript:alert(1) https://a.ru/"onmouseover="window.__pwn=5`, createdAt: T(now), active: true });
  await st.ref(`users/${a.uid}`).set({ displayName: X("usr"), email: a.email });

  let sections = 0;
  const sides = []; // прокрутка вбок от длинного текста без пробелов
  for (const [width, height] of [[1280, 900], [375, 780]]) {
    const page = await st.open(a, { width, height });
    const dialogs = [];
    page.on("dialog", (d) => { dialogs.push(d.message()); d.dismiss(); });
    await page.waitForSelector("[data-tab]", { state: "attached" });
    const tabs = await page.$$eval("[data-tab]", (els) => [...new Set(els.map((e) => e.dataset.tab))]);
    assert.ok(tabs.length > 12, `разделов: ${tabs.length}`);
    for (const t of tabs) {
      await page.evaluate((x) => { const b = [...document.querySelectorAll(`[data-tab="${x}"]`)][0]; if (b) b.click(); }, t);
      await page.waitForTimeout(700);
      // Раскрыть всё, что раскрывается, и навести на ссылки: обработчики в атрибутах.
      await page.evaluate(() => {
        document.querySelectorAll("details").forEach((d) => { d.open = true; });
        document.querySelectorAll("main a, main button, main img").forEach((e) => e.dispatchEvent(new MouseEvent("mouseover", { bubbles: true })));
      });
      await page.waitForTimeout(150);
      const bad = await page.evaluate(() => ({
        pwn: window.__pwn || "",
        js: [...document.querySelectorAll('a[href^="javascript"], iframe[src^="javascript"]')].length,
        broken: /Этот раздел сейчас не открылся/.test(document.body.innerText),
        side: document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1 ? "" : [...document.querySelectorAll("body *")].filter((e) => e.getBoundingClientRect().right > innerWidth + 1 && !e.children.length).slice(0, 4).map((e) => `${e.tagName}.${e.className}#${e.id}: ${e.textContent.trim().slice(0, 40)}`).join(" | ") || "да",
      }));
      if (bad.side) sides.push(`${t} ${width}: ${bad.side}`);
      assert.deepEqual({ ...bad, side: "" }, { pwn: "", js: 0, broken: false, side: "" }, `${t} ${width}`);
      sections += 1;
    }
    assert.deepEqual(dialogs, []);
  }
  assert.deepEqual(st.errors, []);
  assert.deepEqual(sides, []);
  await st.close();
  st.say(`e2e-cabinet-xss: чужой код не выполнился, разделов ${sections}`);
}
main().then(() => process.exit(0), (e) => { st.say(e.stack || e, st.errors.slice(0, 5), st.serverLog.slice(-3)); process.exit(1); });
