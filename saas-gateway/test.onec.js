"use strict";
// 1С по сети (onec.js) против подставной базы 1С с OData: адрес публикации,
// проверка связи по $metadata, организации и склады, номенклатура по
// наименованию (новая — в папке «Из ZalPOS»), документ «Отчёт о розничных
// продажах» за день (товары и услуги, ставка НДС, сумма НДС), повтор того же
// дня — тот же документ, проведённый не трогаем, проведение по настройке,
// неверный пароль, внутренние адреса, права, автоотправка за вчера.
const assert = require("assert/strict");
const http = require("http");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const O = require("./onec");

const TID = "t1";
const store = createLocalDb({ admin });
const t = store.collection("tenants").doc(TID);
const ts = (ms) => admin.firestore.Timestamp.fromMillis(ms);

// ---------------- подставная 1С
let n = 0;
const guid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;
const base = {
  orgs: [{ Ref_Key: guid(), Description: "ИП Тестов" }, { Ref_Key: guid(), Description: "ООО Ромашка" }],
  stores: [{ Ref_Key: guid(), Description: "Зал" }],
  nom: [{ Ref_Key: guid(), Description: "Паста", IsFolder: false, DeletionMark: false }],
  docs: new Map(),
  calls: [],
};
const META = `<?xml version="1.0" encoding="UTF-8"?><edmx:Edmx Version="1.0"><edmx:DataServices><Schema>
<EntityType Name="Document_ОтчетОРозничныхПродажах"><Property Name="Ref_Key" Type="Edm.Guid"/><Property Name="Date" Type="Edm.DateTime"/><Property Name="Posted" Type="Edm.Boolean"/><Property Name="Организация_Key" Type="Edm.Guid"/><Property Name="Склад_Key" Type="Edm.Guid"/><Property Name="Комментарий" Type="Edm.String"/></EntityType>
<EntityType Name="Document_ОтчетОРозничныхПродажах_Товары"><Property Name="LineNumber" Type="Edm.Int64"/><Property Name="Номенклатура_Key" Type="Edm.Guid"/><Property Name="Количество" Type="Edm.Double"/><Property Name="Цена" Type="Edm.Double"/><Property Name="Сумма" Type="Edm.Double"/><Property Name="СтавкаНДС" Type="Edm.String"/><Property Name="СуммаНДС" Type="Edm.Double"/></EntityType>
<EntityType Name="Document_ОтчетОРозничныхПродажах_Услуги"><Property Name="LineNumber" Type="Edm.Int64"/><Property Name="Номенклатура_Key" Type="Edm.Guid"/><Property Name="Количество" Type="Edm.Double"/><Property Name="Цена" Type="Edm.Double"/><Property Name="Сумма" Type="Edm.Double"/><Property Name="СтавкаНДС" Type="Edm.String"/></EntityType>
<EntityType Name="Catalog_Номенклатура"><Property Name="Ref_Key" Type="Edm.Guid"/><Property Name="Description" Type="Edm.String"/><Property Name="IsFolder" Type="Edm.Boolean"/><Property Name="Parent_Key" Type="Edm.Guid"/><Property Name="НаименованиеПолное" Type="Edm.String"/><Property Name="Услуга" Type="Edm.Boolean"/></EntityType>
<EntityContainer><EntitySet Name="Document_ОтчетОРозничныхПродажах"/><EntitySet Name="Catalog_Номенклатура"/><EntitySet Name="Catalog_Организации"/><EntitySet Name="Catalog_Склады"/></EntityContainer>
</Schema></edmx:DataServices></edmx:Edmx>`;
const AUTH = `Basic ${Buffer.from("Бухгалтер:secret", "utf8").toString("base64")}`;
const srv = http.createServer((req, res) => {
  let b = "";
  req.on("data", (c) => { b += c; });
  req.on("end", () => {
    const u = new URL(req.url, "http://x");
    const path = decodeURIComponent(u.pathname);
    base.calls.push(`${req.method} ${path.replace(/^\/base\/odata\/standard\.odata\//, "")}`);
    const send = (code, obj, type = "application/json") => { res.writeHead(code, { "Content-Type": type }); res.end(typeof obj === "string" ? obj : JSON.stringify(obj)); };
    if (req.headers.authorization !== AUTH) return send(401, "нет");
    if (!path.startsWith("/base/odata/standard.odata/")) return send(404, "нет");
    const p = path.slice("/base/odata/standard.odata/".length);
    const filter = u.searchParams.get("$filter") || "";
    if (p === "$metadata") return send(200, META, "application/xml");
    if (p === "Catalog_Организации") return send(200, { value: base.orgs });
    if (p === "Catalog_Склады") return send(200, { value: base.stores });
    if (p === "Catalog_Номенклатура" && req.method === "GET") {
      const names = [...filter.matchAll(/Description eq '((?:[^']|'')*)'/g)].map((m) => m[1].replace(/''/g, "'"));
      const folder = /IsFolder eq true/.test(filter);
      return send(200, { value: base.nom.filter((x) => names.includes(x.Description) && !!x.IsFolder === folder) });
    }
    if (p === "Catalog_Номенклатура" && req.method === "POST") {
      const x = { ...JSON.parse(b), Ref_Key: guid(), DeletionMark: false };
      base.nom.push(x);
      return send(201, x);
    }
    if (p === "Document_ОтчетОРозничныхПродажах" && req.method === "POST") {
      const x = { ...JSON.parse(b), Ref_Key: guid(), Posted: false, DeletionMark: false };
      base.docs.set(x.Ref_Key, x);
      return send(201, x);
    }
    const m = /^Document_ОтчетОРозничныхПродажах\(guid'([^']+)'\)(\/Post\(\))?$/.exec(p);
    if (m) {
      const d = base.docs.get(m[1]);
      if (!d) return send(404, { "odata.error": { message: { value: "нет такого" } } });
      if (m[2]) { d.Posted = true; return send(200, {}); }
      if (req.method === "PATCH") { Object.assign(d, JSON.parse(b)); return send(200, d); }
      return send(200, d);
    }
    send(404, "нет");
  });
});

const roles = { [`${TID}_owner`]: "owner", [`${TID}_mgr`]: "manager" };
let clock = Date.UTC(2026, 11, 4, 9); // 4 декабря, 12:00 по Москве
const onec = O.createOnec({
  db: () => store, admin, HttpError, now: () => clock, allowHttp: true, allowPrivate: true,
  verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
  sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
  requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  encrypt: (v) => `enc:${Buffer.from(v).toString("base64")}`, decrypt: (v) => Buffer.from(String(v).slice(4), "base64").toString(),
});
const call = async (uid, body) => {
  const res = {};
  try { await onec.handle({ uid, body: { tenantId: TID, ...body } }, res); } catch (e) { res.code = e.status; res.body = { error: e.message }; }
  return res;
};

(async () => {
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${srv.address().port}/base`;

  // Адрес публикации → корень OData.
  assert.equal(O.odataRoot("https://1c.example.ru/base").href, "https://1c.example.ru/base/odata/standard.odata");
  assert.equal(O.odataRoot("https://1c.example.ru/base/odata/standard.odata/Catalog_Склады?$format=json").href, "https://1c.example.ru/base/odata/standard.odata");
  assert.equal(O.odataRoot("https://1c.example.ru/base/ru_RU/").href, "https://1c.example.ru/base/odata/standard.odata");
  assert.match(O.odataRoot("http://1c.example.ru/base"), /https/, "без https пароль шёл бы открытым");
  assert.match(O.odataRoot("https://localhost/base"), /внешний/);

  // Права.
  assert.equal((await call("mgr", { action: "status" })).code, 403);
  assert.equal((await call("owner", { action: "status" })).body.connected, false);

  // Неверный пароль — понятная ошибка, ничего не сохранено.
  let r = await call("owner", { action: "connect", url, login: "Бухгалтер", password: "нет" });
  assert.equal(r.code, 400);
  assert.match(r.body.error, /логин или пароль/);
  assert.equal((await call("owner", { action: "status" })).body.connected, false);

  // Подключение: схема, организации, склад (один — выбран сам).
  r = await call("owner", { action: "connect", url, login: "Бухгалтер", password: "secret" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.connected, true);
  assert.deepEqual(r.body.orgs.map((x) => x.name), ["ИП Тестов", "ООО Ромашка"]);
  assert.equal(r.body.orgId, "", "организаций две — выбирает владелец");
  assert.equal(r.body.storeName, "Зал");
  assert.equal(r.body.vat, "enum");
  assert.equal(r.body.services, true);
  const saved = (await store.collection("onec").doc(TID).get()).data();
  assert.ok(!JSON.stringify(saved).includes("secret"), "пароль хранится только зашифрованным");

  // Без организации — не отправляем.
  assert.match((await call("owner", { action: "send", day: "2026-12-03" })).body.error, /организацию/);
  assert.match((await call("owner", { action: "settings", settings: { orgId: "чужая" } })).body.error, /нет в базе/);
  r = await call("owner", { action: "settings", settings: { orgId: base.orgs[1].Ref_Key, storeId: base.stores[0].Ref_Key, auto: true } });
  assert.equal(r.body.orgName, "ООО Ромашка");
  assert.equal(r.body.auto, true);
  assert.equal(r.body.basis, "all", "по умолчанию — все чеки");
  r = await call("owner", { action: "settings", settings: { orgId: base.orgs[1].Ref_Key, storeId: base.stores[0].Ref_Key, auto: true, basis: "fiscal" } });
  assert.equal(r.body.basis, "fiscal");
  r = await call("owner", { action: "settings", settings: { orgId: base.orgs[1].Ref_Key, storeId: base.stores[0].Ref_Key, auto: true } });
  assert.equal(r.body.basis, "all");

  // Продажи 3 декабря (по Москве).
  await t.set({ name: "Колибри", status: "active" });
  await t.collection("settings").doc("general").set({ timezone: "Europe/Moscow" });
  await t.collection("menuItems").doc("pasta").set({ name: "Паста", price: 450, vat: "vat22" });
  await t.collection("menuItems").doc("tea").set({ name: "Чай «Сбор»", price: 150, vat: "none" });
  await t.collection("menuItems").doc("dl").set({ name: "Доставка", price: 200, vat: "vat22", fiscalSubject: "service" });
  const at = Date.UTC(2026, 11, 3, 15); // 18:00 МСК
  await t.collection("sessions").doc("s1").set({ status: "closed", closedAt: ts(at), paymentCard: 1250,
    orderItems: [{ menuItemId: "pasta", name: "Паста", price: 450, qty: 2 }, { menuItemId: "tea", name: "Чай «Сбор»", price: 150, qty: 1 }, { menuItemId: "dl", name: "Доставка", price: 200, qty: 1 }] });
  await t.collection("sessions").doc("s2").set({ status: "closed", closedAt: ts(at), training: true, orderItems: [{ menuItemId: "pasta", name: "Паста", price: 450, qty: 5 }] });
  await t.collection("sessions").doc("s3").set({ status: "closed", closedAt: ts(Date.UTC(2026, 11, 3, 22)), orderItems: [{ menuItemId: "pasta", name: "Паста", price: 450, qty: 9 }] }); // 4 декабря 01:00 МСК — другой день

  r = await call("owner", { action: "send", day: "2026-12-03" });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  const res1 = r.body.result;
  assert.equal(res1.total, 1250);
  assert.deepEqual(res1.skipped, []);
  const doc = base.docs.get(res1.ref);
  assert.equal(doc.Date, "2026-12-03T23:59:00");
  assert.equal(doc["Организация_Key"], base.orgs[1].Ref_Key);
  assert.equal(doc["Склад_Key"], base.stores[0].Ref_Key);
  assert.equal(doc.Posted, false, "по умолчанию не проводим — бухгалтер проверит");
  const pasta = doc["Товары"].find((x) => x["Номенклатура_Key"] === base.nom[0].Ref_Key);
  assert.deepEqual([pasta["Количество"], pasta["Цена"], pasta["Сумма"], pasta["СтавкаНДС"], pasta["СуммаНДС"]], [2, 450, 900, "НДС22", 162.3]);
  const tea = doc["Товары"].find((x) => x["СтавкаНДС"] === "БезНДС");
  assert.equal(tea["СуммаНДС"], 0);
  assert.equal(doc["Услуги"].length, 1, "доставка — услугой");
  assert.equal(doc["Услуги"][0]["СтавкаНДС"], "НДС22");
  assert.ok(!("СуммаНДС" in doc["Услуги"][0]), "в «Услугах» этой базы нет поля СуммаНДС — не шлём");
  // Новая номенклатура — в папке «Из ZalPOS», услуга помечена.
  const folder = base.nom.find((x) => x.IsFolder && x.Description === "Из ZalPOS");
  assert.ok(folder);
  const teaNom = base.nom.find((x) => x.Description === "Чай «Сбор»");
  assert.equal(teaNom.Parent_Key, folder.Ref_Key);
  assert.equal(base.nom.find((x) => x.Description === "Доставка")["Услуга"], true);
  const nomCount = base.nom.length;

  // Повтор того же дня — тот же документ (PATCH), новой номенклатуры нет.
  base.calls.length = 0;
  r = await call("owner", { action: "send", day: "2026-12-03" });
  assert.equal(r.body.result.ref, res1.ref);
  assert.equal(r.body.result.updated, true);
  assert.equal(base.docs.size, 1);
  assert.equal(base.nom.length, nomCount);
  assert.ok(base.calls.some((c) => c.startsWith("PATCH")));
  assert.ok(!base.calls.some((c) => c.startsWith("GET Catalog_Номенклатура")), "номенклатура — из памяти");

  // Документ провели в 1С — не трогаем.
  base.docs.get(res1.ref).Posted = true;
  r = await call("owner", { action: "send", day: "2026-12-03" });
  assert.equal(r.code, 409);
  assert.match(r.body.error, /уже проведён/);

  // День без продаж — ничего не создаём.
  r = await call("owner", { action: "send", day: "2026-12-01" });
  assert.equal(r.body.result.empty, true);
  assert.equal(base.docs.size, 1);
  assert.equal((await call("owner", { action: "send", day: "2026-12-05" })).code, 400, "будущий день");

  // Проведение по настройке.
  await call("owner", { action: "settings", settings: { orgId: base.orgs[1].Ref_Key, storeId: base.stores[0].Ref_Key, auto: true, post: true } });
  r = await call("owner", { action: "send", day: "2026-12-04" });
  assert.equal(r.body.result.posted, true);
  assert.equal(base.docs.get(r.body.result.ref).Posted, true);
  assert.equal(r.body.result.total, 4050);

  // Сам за вчера: 5 декабря, 8:00 МСК → отправит 4 декабря (уже есть — пропустит), 6 декабря → 5 декабря (пусто).
  clock = Date.UTC(2026, 11, 5, 3); // 6:00 МСК — рано
  assert.equal(await onec.runAll(), 0);
  clock = Date.UTC(2026, 11, 5, 5); // 8:00 МСК — 4 декабря уже отправлено
  assert.equal(await onec.runAll(), 0);
  clock = Date.UTC(2026, 11, 6, 5);
  assert.equal(await onec.runAll(), 1);
  assert.equal(await onec.runAll(), 0, "день отмечен — один раз");
  const st = await call("owner", { action: "status" });
  assert.equal(st.body.days[0].day, "2026-12-05");
  assert.equal(st.body.days[0].empty, true);

  // 1С лежала двое суток: оба дня досланы, как только база ответила.
  const chk = (id, ms) => store.doc(`tenants/${TID}/sessions/${id}`).set({ status: "closed", closedAt: admin.firestore.Timestamp.fromMillis(ms), paymentCash: 100, orderItems: [{ menuItemId: "zz", name: "Вода", price: 100, qty: 1 }] });
  await chk("late1", Date.UTC(2026, 11, 6, 12));
  await chk("late2", Date.UTC(2026, 11, 7, 12));
  await store.doc(`onecState/${TID}`).set({ failAt: Date.UTC(2026, 11, 8, 4), failDay: "2026-12-06", lastError: "не ответила" }, { merge: true });
  clock = Date.UTC(2026, 11, 8, 5);
  assert.equal(await onec.runAll(), 0, "сбой час назад — ещё не стучим");
  clock = Date.UTC(2026, 11, 8, 11);
  assert.equal(await onec.runAll(), 2, "вчерашний и пропущенный");
  assert.deepEqual((await call("owner", { action: "status" })).body.days.slice(0, 2).map((d) => [d.day, d.total]), [["2026-12-07", 100], ["2026-12-06", 100]]);
  assert.equal(await onec.runAll(), 0);

  // Отключение — настройки стёрты.
  await call("owner", { action: "disconnect" });
  assert.equal((await call("owner", { action: "status" })).body.connected, false);

  // Внутренний адрес без разрешения — нельзя.
  const strict = O.createOnec({ db: () => store, admin, HttpError, verifyAuth: async () => ({ uid: "owner" }), parseJsonBody: async (q) => q.body,
    sendJson: (res, c, o) => { res.code = c; res.body = o; }, requireTenantRole: async () => {}, encrypt: (v) => v, decrypt: (v) => v });
  const sres = {};
  try { await strict.handle({ body: { tenantId: TID, action: "connect", url: "https://127.0.0.1:8443/base", login: "a", password: "b" } }, sres); } catch (e) { sres.code = e.status; sres.msg = e.message; }
  assert.equal(sres.code, 400);
  assert.match(sres.msg, /внутреннюю сеть/);

  srv.close();
  console.log("ok: 1С по OData — подключение, номенклатура, документ за день, без дублей, проведение, автоотправка");
})().catch((e) => { console.error(e); srv.close(); process.exit(1); });
