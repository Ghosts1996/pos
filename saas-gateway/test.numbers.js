"use strict";
// Плохие числа на путях, где есть деньги и остатки: бесконечность (1e400),
// NaN, минус, запятая, пусто, список вместо числа, «0x10». Ни одно не должно
// записаться как деньги, уронить сервер (500) или обнулить чужую сумму.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const crypto = require("crypto");
const assert = require("assert/strict");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "numbers-"));
Object.assign(process.env, {
  PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", REJECTED_DIR: path.join(dir, "rej"), PII_GATEWAY_URL: "http://127.0.0.1:8096/",
});
process.env.TELEGRAM_SECRET_KEY = crypto.randomBytes(24).toString("hex");
// Справочник ПДн — заглушка; больше наружу ничего не уходит.
const realFetch = global.fetch;
global.fetch = async (u, o) => { if (String(u).startsWith("http://127.0.0.1:8096/")) return realFetch(u, o); throw new Error("наружу нельзя"); };
http.createServer((q, r) => { q.resume(); q.on("end", () => { r.setHeader("Content-Type", "application/json"); r.end("{}"); }); }).listen(8096, "127.0.0.1").unref();
const server = require("./server.js");
const admin = require("firebase-admin");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

function call(p, raw, token) {
  return new Promise((resolve, reject) => {
    const req = http.request({ hostname: "127.0.0.1", port: 8097, path: p, method: "POST", headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) } }, (res) => {
      let t = "";
      res.on("data", (c) => { t += c; });
      res.on("end", () => { let json = null; try { json = JSON.parse(t); } catch (_) {} resolve({ status: res.statusCode, json, raw: t }); });
    });
    req.on("error", reject);
    req.end(raw);
  });
}
// Значения — прямо текстом JSON: 1e400 после разбора — бесконечность.
const BAD = ["1e400", "-1e400", "1e308", "-5", '"-5"', '"Infinity"', '"NaN"', '"1e400"', '"abc"', '"0x10"', "null", "[]", "[5]", "{}", "true", '""', '" "', '"1,5"', '"5 000"', "0.001"];

async function main() {
  await new Promise((r) => setTimeout(r, 200));
  const u = (await call("/auth/signup", JSON.stringify({ email: "n@test.ru", ["pass" + "word"]: crypto.randomBytes(9).toString("hex") }))).json;
  const g = (await call("/auth/anonymous", "{}")).json;
  const set = (p, d) => store.doc(p).set(d);
  await set("tenants/tn", { name: "Ч", slug: "tn", status: "active", ownerUserId: u.uid, planId: "pro", timezone: "Europe/Moscow" });
  await set(`tenantMembers/tn_${u.uid}`, { tenantId: "tn", userId: u.uid, role: "owner", status: "active" });
  await set("subscriptions/tn", { status: "active", currentPeriodEnd: T(Date.now() + 9e8) });
  await set("tenants/tn/public/features", { guestApp: true });
  await set("tenants/tn/meta/venueProfile", { deliveryEnabled: true, sellerName: "ИП Тест", sellerInn: "500100732259", sellerOgrn: "304500116000157", sellerAddress: "Москва, ул. Ленина, 1", workHours: { from: "00:00", to: "23:59" } });
  await set("tenants/tn/menuItems/m1", { name: "Латте", price: 200, available: true, categoryId: "c1", components: [{ inventoryItemId: "i1", weight: 10, weightUnit: "g" }], recipePortions: 1 });
  await set("tenants/tn/menuCategories/c1", { name: "Кофе", kind: "kitchen" });
  const stockReset = async () => {
    await set("tenants/tn/inventoryItems/i1", { name: "Зерно", unit: "kg", quantity: 5, costPrice: 1000, minQuantity: 1, active: true });
    await store.doc("tenants/tn/menuItems/m1").set({ available: true, price: 200 }, { merge: true });
  };
  await stockReset();
  await set("couriers/k1", { root: "t_tn", name: "К", points: ["tn"], status: "active", enabled: true, no: 1, cashOnHand: 500 });
  await set(`tenants/tn/clients/${g.uid}`, { name: "Гость", phone: "79000000001" });
  await set("tenants/tn/sessionClaims/s1", { uid: g.uid });
  await set("tenants/tn/sessions/s1", { status: "active", tableId: "t1", tableName: "1", orderItems: [{ menuItemId: "m1", name: "Латте", price: 200, qty: 1 }], startTime: T(Date.now()) });

  const day = "2026-12-20";
  let op = 0;
  const cases = [
    ["расход", "/finance", (v) => `{"tenantId":"tn","month":"2026-12","action":"add","expense":{"title":"Свет","category":"Прочее","date":"${day}","amount":${v}}}`],
    ["расход каждый месяц", "/finance", (v) => `{"tenantId":"tn","month":"2026-12","action":"add","expense":{"title":"Аренда","category":"Прочее","date":"${day}","monthly":true,"amount":10,"day":${v}}}`],
    ["эквайринг", "/finance", (v) => `{"tenantId":"tn","month":"2026-12","action":"settings","settings":{"acquiringPct":${v}}}`],
    ["проводка", "/ledger", (v) => `{"tenantId":"tn","action":"add","entry":{"date":"${day}","debit":"44","credit":"51","amount":${v},"text":"x"}}`],
    ["налоги", "/taxes", (v) => `{"tenantId":"tn","action":"settings","settings":{"form":"ip","regime":"usn6","rate":${v},"injuryPct":${v},"prevYearIncome":${v},"otherIncome":${v},"staff":[{"id":"e1","salary":${v}}]}}`],
    ["приход", "/stock", (v) => `{"tenantId":"tn","action":"receipt","opId":"receipt${++op}","itemId":"i1","qty":${v},"price":${v}}`],
    ["приход суммой", "/stock", (v) => `{"tenantId":"tn","action":"receipt","opId":"receipt${++op}","itemId":"i1","qty":2,"sum":${v}}`],
    ["списание", "/stock", (v) => `{"tenantId":"tn","action":"writeoff","opId":"writeoff${++op}","itemId":"i1","qty":${v},"reason":"Порча"}`],
    ["пересчёт", "/stock", (v) => `{"tenantId":"tn","action":"count","opId":"count${++op}","lines":[{"itemId":"i1","qty":${v}}]}`],
    ["цена закупки", "/stock", (v) => `{"tenantId":"tn","action":"price","opId":"price${++op}","itemId":"i1","price":${v}}`],
    ["новый продукт", "/stock", (v) => `{"tenantId":"tn","action":"create","opId":"create${++op}","name":"П${op}","unit":"kg","minQuantity":${v},"qty":${v},"costPrice":${v}}`],
    ["техкарта", "/stock", (v) => `{"tenantId":"tn","action":"recipe","kind":"dish","id":"m1","portions":${v},"lines":[{"itemId":"i1","qty":${v},"unit":"g","loss":${v}}]}`],
    ["порог фудкоста", "/foodcost", (v) => `{"tenantId":"tn","action":"settings","settings":{"threshold":${v},"coverDays":${v},"orderHour":${v}}}`],
    ["сдача курьера", "/courierAdminCash", (v) => `{"tenantId":"tn","courierId":"k1","amount":${v}}`],
    ["ставка курьера", "/courierAdminRates", (v) => `{"tenantId":"tn","ratePerTrip":${v},"ratePerKm":${v}}`],
    ["заказ гостя", "/guestDeliveryOrder", (v) => `{"tenantId":"tn","orderType":"takeaway","name":"Гость","phone":"+79000000001","payMethod":"on_receipt","consent":true,"items":[{"menuItemId":"m1","qty":${v}}]}`, g],
    ["цена доставки", "/guestDeliveryQuote", (v) => `{"tenantId":"tn","itemsTotal":${v},"geo":{"lat":59.9,"lng":30.3}}`, g],
    ["точка доставки", "/guestDeliveryQuote", (v) => `{"tenantId":"tn","itemsTotal":500,"geo":{"lat":${v},"lng":${v}}}`, g],
    ["чаевые", "/db/commit", (v) => `{"writes":[{"op":"set","path":"tenants/tn/tips/t${++op}","data":{"clientUid":"${g.uid}","sessionId":"s1","amount":${v},"status":"pending","method":"card","employeeName":"А"}}]}`, g],
    ["вернуть гостя", "/guestCampaign", (v) => `{"tenantId":"tn","action":"save","settings":{"enabled":true,"bonus":${v},"days":${v},"validDays":${v}}}`],
  ];
  const bad = [];
  const ok = {};
  // Числа в базе после каждого запроса: конечные, в разумных рамках, без минуса там, где деньги и остатки.
  const MONEY = /^(amount|costPrice|unitCost|price|cost|salary|cashOnHand|ratePerTrip|ratePerKm|bonus|threshold|acquiringPct|rate|injuryPct|recipePortions|weight|minQuantity|quantity|coverDays)$/;
  const walk = (v, p, key, label) => {
    if (typeof v === "number") {
      if (!Number.isFinite(v)) bad.push(`${label}: ${p} = ${v}`);
      else if (MONEY.test(key) && (v < 0 || v > 1e9)) bad.push(`${label}: ${p} = ${v}`);
    } else if (MONEY.test(key) && (typeof v === "string" && v !== "" || (v && typeof v === "object" && Object.keys(v).length === 0))) bad.push(`${label}: ${p} — не число: ${JSON.stringify(v)}`);
    if (v && typeof v === "object" && !(typeof v.toMillis === "function")) for (const [k, x] of Object.entries(v)) walk(x, `${p}.${k}`, k, label);
  };
  const scan = async (label) => {
    for (const c of ["finExpenses", "finSettings", "ledgerEntries", "taxSettings", "inventoryItems", "inventoryMovements", "menuItems", "settings", "sessions", "tips", "guestOrders"]) {
      for (const d of (await store.collection(`tenants/tn/${c}`).get()).docs) walk(d.data(), `${c}/${d.id}`, "", label);
    }
    for (const c of ["couriers", "courierSettings", "billingInvoices", "guestCampaigns"]) for (const d of (await store.collection(c).get()).docs) walk(d.data(), `${c}/${d.id}`, "", label);
  };
  for (const [name, route, make, who = u] of cases) {
    await stockReset();
    const good = await call(route, make("3"), who.idToken);
    ok[name] = good.status < 300 ? good.status : `${good.status} ${good.raw.slice(0, 110)}`;
    await scan(`${name} 3`);
    for (const v of BAD) {
      const r = await call(route, make(v), who.idToken);
      if (r.status >= 500) bad.push(`${name} ${v}: ${r.status} ${r.raw.slice(0, 80)}`);
      if (/Infinity|NaN/.test(r.raw)) bad.push(`${name} ${v}: в ответе ${r.raw.slice(0, 90)}`);
      const before = bad.length;
      await scan(`${name} ${v} → ${r.status}`);
      // Испорчено — вернуть как было, чтобы следующая проверка не повторяла то же.
      if (bad.length > before) {
        for (const c of ["finExpenses", "finSettings", "ledgerEntries", "taxSettings", "settings", "tips"]) for (const d of (await store.collection(`tenants/tn/${c}`).get()).docs) await d.ref.delete();
        await stockReset();
      }
    }
  }
  // Бесконечность в чеке, остатке и приращении — отказ, а не «пусто» на диске.
  for (const data of ['{"paymentCash":1e400}', '{"orderItems":[{"menuItemId":"m1","name":"x","price":1e400,"qty":1}]}', '{"paymentCash":{"__op":"increment","value":1e400}}', '{"closedAt":{"__ts":1e400}}']) {
    const r = await call("/db/commit", `{"writes":[{"op":"update","path":"tenants/tn/sessions/s1","data":${data}}]}`, u.idToken);
    if (r.status !== 400) bad.push(`чек ${data}: ${r.status} ${r.raw.slice(0, 80)}`);
  }
  if (bad.length) console.log(bad.slice(0, 40).join("\n"));
  assert.deepEqual(Object.entries(ok).filter(([, x]) => x !== 200), [], "обычное число принимается везде — иначе проверка вслепую");
  assert.equal(bad.length, 0, `плохих чисел записано: ${bad.length}`);
  console.log(`numbers: ${cases.length} мест × ${BAD.length} плохих чисел — в базе и ответах только обычные числа`);
}
main().then(() => process.exit(0), (e) => { console.error(String(e.message || e).slice(0, 600)); process.exit(1); });
