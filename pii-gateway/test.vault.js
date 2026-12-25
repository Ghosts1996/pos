"use strict";

// Справочник в РФ (vault.js) на настоящем Postgres: схема накатывается
// поверх старой (как на сервере при обновлении), права — как у сервиса.
// Firestore и проверка токена — подделки. Нужен Postgres:
//   PII_TEST_PG=postgres://postgres@127.0.0.1:5499/postgres npm run test:vault
// Без PII_TEST_PG тест пропускается (в CI базы нет).

const assert = require("assert/strict");
const { execFileSync } = require("child_process");
const fs = require("fs");
const path = require("path");
const { Pool } = require("pg");
const { createVault } = require("./vault");

const ADMIN_URL = process.env.PII_TEST_PG;
if (!ADMIN_URL) {
  console.log("vault: пропущено — нет PII_TEST_PG");
  process.exit(0);
}

const DB = `pii_vault_test_${process.pid}`;
const u = new URL(ADMIN_URL);
const psql = (db, args, input) =>
  execFileSync("psql", ["-h", u.hostname, "-p", u.port || "5432", "-U", u.username || "postgres", "-v", "ON_ERROR_STOP=1", "-q", "-d", db, ...args], { input, stdio: ["pipe", "pipe", "pipe"] }).toString();

function fakeFirestore(docs) {
  return () => ({
    doc: (p) => ({
      get: async () => ({ exists: p in docs, data: () => docs[p] }),
      set: async (v, opts) => {
        docs[p] = opts && opts.merge ? { ...(docs[p] || {}), ...v } : { ...v };
      },
    }),
  });
}

const OLD_SCHEMA = `
CREATE TABLE guest_profiles (tenant_id TEXT NOT NULL DEFAULT '', uid TEXT NOT NULL, name TEXT NOT NULL DEFAULT '', phone TEXT NOT NULL DEFAULT '',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id, uid));
CREATE TABLE contact_records (tenant_id TEXT NOT NULL, kind TEXT NOT NULL, record_id TEXT NOT NULL, name TEXT NOT NULL DEFAULT '',
  phone TEXT NOT NULL DEFAULT '', address TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '',
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(), updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id, kind, record_id));
INSERT INTO guest_profiles (tenant_id, uid, name, phone) VALUES ('t1', 'g-old', 'Старый гость', '79001112233');
INSERT INTO contact_records (tenant_id, kind, record_id, name, phone, created_by) VALUES ('t1', 'reservation', 'r-old', 'Бронь', '79005556677', 'g-old');
`;

let n = 0;
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

(async () => {
  psql("postgres", ["-c", `CREATE DATABASE ${DB}`]);
  try {
    psql("postgres", ["-c", "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'pii_gateway') THEN CREATE ROLE pii_gateway LOGIN; END IF; END $$;"]);
  } catch (_) { /* роль уже есть */ }
  psql(DB, [], OLD_SCHEMA);
  // Новая схема поверх старой — дважды: на сервере она применяется при каждом обновлении.
  const schema = fs.readFileSync(path.join(__dirname, "schema.sql"), "utf8");
  psql(DB, [], schema);
  psql(DB, [], schema);

  const pool = new Pool({ host: u.hostname, port: Number(u.port || 5432), user: "pii_gateway", database: DB });
  const docs = {
    "tenants/t1": { chainId: "" },
    "tenants/t2": { chainId: "c1" },
    "tenants/t3": { chainId: "c1" },
    "tenantMembers/t1_staff1": { status: "active", role: "employee" },
    "tenantMembers/t1_gone": { status: "removed", role: "admin" },
    "tenantMembers/t1_books": { status: "active", role: "accountant" },
    "tenantMembers/t2_staff2": { status: "active", role: "admin" },
    "tenants/t1/meta/tipsTeam": { members: { e1: { position: "waiter" } } },
    "tenants/t1/sessions/s-kassa": { clientUid: "g1" },
    "tenants/t1/clients/g-mark": { name: "" },
    "chains/c1/clients/g-chain": { name: "" },
  };
  const vault = createVault({
    query: (sql, params) => pool.query(sql, params),
    firestore: fakeFirestore(docs),
    verifyToken: async (t) => {
      if (!t.startsWith("tok:")) throw new Error("bad");
      return { uid: t.slice(4) };
    },
    internalToken: "s3cret-internal-token",
    cacheMs: 0,
  });
  const as = (uid) => (body) => vault.handle({ token: `tok:${uid}`, internal: "" }, body);
  const staff = as("staff1");
  const guest = as("g1");
  const other = as("g2");
  const internal = (body) => vault.handle({ token: "", internal: "s3cret-internal-token" }, body);

  test("старые записи после обновления схемы на месте, extra пустой", async () => {
    const r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g-old" }, { k: "reservation", id: "r-old" }] });
    assert.equal(r.status, 200);
    assert.equal(r.json.guests[0].name, "Старый гость");
    assert.deepEqual(r.json.contacts[0].extra, {});
  });

  test("без токена, с чужим токеном и с бывшим сотрудником — отказ", async () => {
    assert.equal((await vault.handle({ token: "", internal: "" }, { tenantId: "t1", kind: "pii_sync" })).status, 401);
    assert.equal((await vault.handle({ token: "", internal: "wrong" }, { tenantId: "t1", kind: "pii_sync" })).status, 401);
    assert.equal((await as("gone")({ tenantId: "t1", kind: "pii_sync" })).status, 403);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_sync" })).status, 403);
    assert.equal((await staff({ tenantId: "t1/x", kind: "pii_sync" })).status, 400);
    assert.equal((await staff({ tenantId: "nope", kind: "pii_sync" })).status, 404);
  });

  test("сотрудник: запись, правка частично (null — не трогать), синхронизация", async () => {
    let r = await staff({ tenantId: "t1", kind: "pii_put", k: "staff", id: "e1", fields: { name: "Анна", phone: "8 (900) 123-45-67" } });
    assert.equal(r.status, 200, JSON.stringify(r.json));
    r = await staff({ tenantId: "t1", kind: "pii_put", k: "staff", id: "e1", fields: { name: "Анна К." } });
    assert.equal(r.status, 200);
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "staff", id: "e1" }] });
    assert.deepEqual([r.json.staff[0].name, r.json.staff[0].phone], ["Анна К.", "79001234567"]);
  });

  test("бухгалтер: имена сотрудников — да, телефоны и гости — нет, писать нельзя", async () => {
    const books = as("books");
    const r = await books({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "staff", id: "e1" }, { k: "guest", id: "g-old" }] });
    assert.deepEqual([r.json.staff[0].name, r.json.staff[0].phone, r.json.guests.length], ["Анна К.", "", 0]);
    assert.equal((await books({ tenantId: "t1", kind: "pii_put", k: "staff", id: "e1", fields: { name: "Х" } })).status, 403);
    assert.equal((await books({ tenantId: "t1", kind: "pii_sync" })).status, 403);
  });

  test("гость: свой профиль — да, чужой — нет; телефон нормализуется", async () => {
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g1", fields: { name: "Иван", phone: "+7 911 222-33-44" } })).status, 200);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g2", fields: { name: "Чужой" } })).status, 403);
    const own = await guest({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g1" }, { k: "guest", id: "g-old" }] });
    assert.deepEqual(own.json.guests.map((x) => x.id), ["g1"]);
    assert.equal(own.json.guests[0].phone, "79112223344");
  });

  test("гость не берёт чужой номер и не меняет свой — имя при этом сохраняется", async () => {
    let r = await other({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g2", fields: { name: "Вор", phone: "+7 911 222-33-44" } });
    assert.equal(r.status, 200);
    r = await staff({ tenantId: "t1", kind: "pii_phone", phone: "79112223344" });
    assert.deepEqual(r.json.uids, ["g1"]);
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g2" }] });
    assert.deepEqual([r.json.guests[0].name, r.json.guests[0].phone], ["Вор", ""]);
    await guest({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g1", fields: { phone: "79990000000" } });
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g1" }] });
    assert.equal(r.json.guests[0].phone, "79112223344");
    // Персонал номер менять может.
    await staff({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g1", fields: { phone: "79990000000" } });
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g1" }] });
    assert.equal(r.json.guests[0].phone, "79990000000");
    await staff({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g1", fields: { phone: "79112223344" } });
  });

  test("гость видит имена только тех сотрудников, кто на смене, и без телефона", async () => {
    await staff({ tenantId: "t1", kind: "pii_put", k: "staff", id: "e2", fields: { name: "Борис" } });
    const r = await guest({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "staff", id: "e1" }, { k: "staff", id: "e2" }] });
    assert.deepEqual(r.json.staff.map((x) => [x.id, x.name, x.phone]), [["e1", "Анна К.", ""]]);
  });

  test("контакты: гость пишет свой, чужой не перезаписать; персонал правит любой", async () => {
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r1", fields: { name: "Иван", phone: "79112223344" } })).status, 200);
    assert.equal((await other({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r1", fields: { name: "Взлом" } })).status, 403);
    assert.equal((await staff({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r1", fields: { name: "Иван Петров" } })).status, 200);
    const mine = await guest({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "reservation", id: "r1" }, { k: "reservation", id: "r-old" }] });
    assert.deepEqual(mine.json.contacts.map((x) => [x.id, x.name]), [["r1", "Иван Петров"]]);
  });

  test("доставка: доп. поля сливаются, null удаляет ключ; гость не ставит курьера", async () => {
    let r = await staff({ tenantId: "t1", kind: "pii_put", k: "delivery", id: "s-kassa", fields: { name: "Иван", address: "Ленина, 1", extra: { comment: "домофон 5", courierName: "Пётр", courierPhone: "79990001122" } } });
    assert.equal(r.status, 200, JSON.stringify(r.json));
    r = await staff({ tenantId: "t1", kind: "pii_put", k: "delivery", id: "s-kassa", fields: { extra: { courierPhone: null } } });
    assert.equal(r.status, 200);
    // Заказ записал кассир, но он гостя g1 (sessions.clientUid) — гость его видит.
    r = await guest({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "delivery", id: "s-kassa" }] });
    assert.deepEqual(r.json.contacts[0].extra, { comment: "домофон 5", courierName: "Пётр" });
    assert.equal((await other({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "delivery", id: "s-kassa" }] })).json.contacts.length, 0);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "delivery", id: "s-g", fields: { extra: { courierName: "x" } } })).status, 400);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "delivery", id: "s-g", fields: { address: "Мира, 2", extra: { comment: "к 19:00" } } })).status, 200);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "card", id: "c1", fields: { name: "x" } })).status, 403);
    assert.equal((await staff({ tenantId: "t1", kind: "pii_put", k: "card", id: "c1", fields: { name: "Постоянный", extra: { notes: "скидка" } } })).status, 200);
  });

  test("входящий звонок (call): сервер пишет номер, касса читает, гость — нет", async () => {
    let r = await internal({ tenantId: "t1", kind: "pii_put", items: [{ k: "call", id: "call-1", fields: { phone: "8 900 111-22-33" } }] });
    assert.equal(r.status, 200, JSON.stringify(r.json));
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "call", id: "call-1" }] });
    assert.equal(r.json.contacts[0].phone, "79001112233");
    assert.equal((await guest({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "call", id: "call-1" }] })).json.contacts.length, 0);
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "call", id: "call-2", fields: { phone: "79000000000" } })).status, 403);
    assert.equal((await internal({ tenantId: "t1", kind: "pii_erase", k: "call", id: "call-1" })).status, 200);
    r = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "call", id: "call-1" }] });
    assert.equal(r.json.contacts[0].phone, "");
  });

  test("доставка: точка на карте (geo) — числами, одной записью с адресом; гость сам её не ставит", async () => {
    // Сервер пишет заказ гостя пачкой (демо, заказ из приложения): точка не должна ронять запись.
    let r = await internal({ tenantId: "t1", kind: "pii_put", items: [
      { k: "delivery", id: "s-geo", fields: { name: "Анна", phone: "+7 900 000-00-05", address: "Малая Садовая, 3", extra: { guestContact: "79000000005", comment: "у двери", geo: { lat: 59.9347123456, lng: 30.3373, acc: 12.4 } } } },
      { k: "staff", id: "e-geo", fields: { name: "Курьер" } },
    ] });
    assert.equal(r.status, 200, JSON.stringify(r.json));
    r = await internal({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "delivery", id: "s-geo" }] });
    const c = r.json.contacts[0];
    assert.deepEqual([c.name, c.phone, c.address], ["Анна", "79000000005", "Малая Садовая, 3"]);
    assert.deepEqual(c.extra.geo, { lat: 59.934712, lng: 30.3373, acc: 12 });
    assert.equal(c.extra.comment, "у двери");
    // Курьер — дописывается, точка остаётся.
    await internal({ tenantId: "t1", kind: "pii_put", items: [{ k: "delivery", id: "s-geo", fields: { extra: { courierName: "Пётр" } } }] });
    r = await internal({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "delivery", id: "s-geo" }] });
    assert.deepEqual(r.json.contacts[0].extra.geo, { lat: 59.934712, lng: 30.3373, acc: 12 });
    for (const geo of [{ lat: "x", lng: 1 }, { lat: 91, lng: 0 }, { lat: 0, lng: 0 }, "59,30"]) {
      assert.equal((await internal({ tenantId: "t1", kind: "pii_put", items: [{ k: "delivery", id: "s-geo2", fields: { extra: { geo } } }] })).status, 400, JSON.stringify(geo));
    }
    assert.equal((await guest({ tenantId: "t1", kind: "pii_put", k: "delivery", id: "s-g", fields: { extra: { geo: { lat: 59.9, lng: 30.3 } } } })).status, 400, "гость точку напрямую не пишет — только через сервер заказов");
  });

  test("синхронизация страницами без потерь и повторов по курсору", async () => {
    const items = [];
    for (let i = 0; i < 1500; i++) items.push({ k: "session", id: `bulk${String(i).padStart(4, "0")}`, fields: { extra: { guestTag: `Стол ${i}` } } });
    for (let i = 0; i < items.length; i += 200) {
      const r = await internal({ tenantId: "t1", kind: "pii_put", items: items.slice(i, i + 200) });
      assert.equal(r.status, 200, JSON.stringify(r.json));
    }
    const seen = new Map();
    let since = {};
    for (let page = 0; page < 10; page++) {
      const r = await staff({ tenantId: "t1", kind: "pii_sync", since });
      assert.equal(r.status, 200, JSON.stringify(r.json));
      for (const c of r.json.contacts) seen.set(`${c.k}:${c.id}`, (seen.get(`${c.k}:${c.id}`) || 0) + 1);
      since = r.json.cursor;
      if (!r.json.more) break;
    }
    const bulk = [...seen.keys()].filter((k) => k.startsWith("session:bulk"));
    assert.equal(bulk.length, 1500);
    assert.ok([...seen.values()].every((v) => v === 1), "без повторов");
    // Ничего нового — пустой ответ, курсор на месте.
    const again = await staff({ tenantId: "t1", kind: "pii_sync", since });
    assert.equal(again.json.contacts.length + again.json.staff.length + again.json.guests.length, 0);
    assert.deepEqual(again.json.cursor, since);
    // Правка — приходит при следующей синхронизации.
    await staff({ tenantId: "t1", kind: "pii_put", k: "staff", id: "e2", fields: { name: "Борис Н." } });
    const delta = await staff({ tenantId: "t1", kind: "pii_sync", since });
    assert.deepEqual(delta.json.staff.map((x) => x.name), ["Борис Н."]);
  });

  test("стирание: значения пустые, строка приходит в синхронизации", async () => {
    const before = (await staff({ tenantId: "t1", kind: "pii_sync", since: {} })).json;
    let since = before.cursor;
    while ((await staff({ tenantId: "t1", kind: "pii_sync", since })).json.more) {
      since = (await staff({ tenantId: "t1", kind: "pii_sync", since })).json.cursor;
    }
    const tail = await staff({ tenantId: "t1", kind: "pii_sync", since });
    since = tail.json.cursor;
    assert.equal((await staff({ tenantId: "t1", kind: "pii_erase", k: "delivery", id: "s-kassa" })).status, 200);
    const r = await staff({ tenantId: "t1", kind: "pii_sync", since });
    const row = r.json.contacts.find((c) => c.id === "s-kassa");
    assert.deepEqual([row.name, row.address, row.extra], ["", "", {}]);
  });

  test("сеть: профиль гостя общий на все точки, персонал другой точки его видит", async () => {
    const g = as("g7");
    assert.equal((await g({ tenantId: "t2", kind: "pii_put", k: "guest", id: "g7", fields: { name: "Мария", phone: "79005554433" } })).status, 200);
    // Сотрудник точки t2 ищет по телефону и по имени.
    const s2 = as("staff2");
    let r = await s2({ tenantId: "t2", kind: "pii_search", q: "554433" });
    assert.deepEqual(r.json.guests.map((x) => x.id), ["g7"]);
    r = await s2({ tenantId: "t2", kind: "pii_search", q: "мари" });
    assert.deepEqual(r.json.guests.map((x) => x.id), ["g7"]);
    // Поиск не выходит за сеть.
    r = await staff({ tenantId: "t1", kind: "pii_search", q: "Мария" });
    assert.equal(r.json.guests.length, 0);
    // Спецсимволы в поиске — как текст.
    r = await s2({ tenantId: "t2", kind: "pii_search", q: "%%" });
    assert.equal(r.json.guests.length, 0);
  });

  test("поиск по последним цифрам: номер, который на них кончается, — первым", async () => {
    // У «g8» 4433 в середине номера и он новее, у «g9» номер кончается на 4433.
    assert.equal((await as("g9")({ tenantId: "t2", kind: "pii_put", k: "guest", id: "g9", fields: { name: "Олег", phone: "79001114433" } })).status, 200);
    assert.equal((await as("g8")({ tenantId: "t2", kind: "pii_put", k: "guest", id: "g8", fields: { name: "Ира", phone: "79443312345" } })).status, 200);
    const r = await as("staff2")({ tenantId: "t2", kind: "pii_search", q: "4433" });
    const ids = r.json.guests.map((x) => x.id);
    assert.ok(ids.includes("g8"), "совпадение в середине тоже в списке");
    assert.ok(ids.indexOf("g8") > ids.indexOf("g9") && ids.indexOf("g8") > ids.indexOf("g7"), JSON.stringify(ids));
  });

  test("чей номер: персоналу uid, гостю — только занят ли другим", async () => {
    const s2 = as("staff2");
    assert.equal((await s2({ tenantId: "t2", kind: "pii_phone", phone: "8 900 555-44-33" })).json.uid, "g7");
    // Сотрудник точки t2 — не персонал соседней точки t3 той же сети.
    assert.equal((await s2({ tenantId: "t3", kind: "pii_phone", phone: "79005554433" })).json.taken, true);
    assert.deepEqual((await as("g7")({ tenantId: "t2", kind: "pii_phone", phone: "79005554433" })).json, { taken: false, mine: true });
    assert.deepEqual((await as("g8")({ tenantId: "t2", kind: "pii_phone", phone: "79005554433" })).json, { taken: true, mine: false });
    assert.equal((await staff({ tenantId: "t1", kind: "pii_phone", phone: "12" })).status, 400);
  });

  test("сервер пишет от имени гостя: гость потом видит и правит свою запись", async () => {
    let r = await internal({ tenantId: "t1", kind: "pii_put", asUid: "g5", k: "reservation", id: "r-app", fields: { name: "Олег", phone: "79001110000" } });
    assert.equal(r.status, 200, JSON.stringify(r.json));
    r = await as("g5")({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "reservation", id: "r-app" }] });
    assert.deepEqual(r.json.contacts.map((x) => x.name), ["Олег"]);
    assert.equal((await as("g5")({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r-app", fields: { name: "Олег П." } })).status, 200);
    assert.equal((await other({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r-app", fields: { name: "x" } })).status, 403);
    // Без asUid — запись сервера, гостю не видна.
    await internal({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r-srv", fields: { name: "Сервер" } });
    r = await as("g5")({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "reservation", id: "r-srv" }] });
    assert.equal(r.json.contacts.length, 0);
  });

  test("номер гостя в РФ — отметка phoneOnFile в профиле Firestore (без самого номера)", async () => {
    let r = await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "guest", id: "g-mark", fields: { phone: "8 900 111-22-33" } }] });
    assert.equal(r.status, 200);
    assert.deepEqual(docs["tenants/t1/clients/g-mark"], { name: "", phoneOnFile: true });
    // Имя без номера отметку не трогает.
    await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "guest", id: "g-mark", fields: { name: "Ира" } }] });
    assert.equal(docs["tenants/t1/clients/g-mark"].phoneOnFile, true);
    await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "guest", id: "g-mark", fields: { phone: "12" } }] });
    assert.equal(docs["tenants/t1/clients/g-mark"].phoneOnFile, false);
    await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "guest", id: "g-mark", fields: { phone: "79001234567" } }] });
    r = await staff({ tenantId: "t1", kind: "pii_erase", k: "guest", id: "g-mark" });
    assert.equal(r.status, 200);
    assert.equal(docs["tenants/t1/clients/g-mark"].phoneOnFile, false);
    // Профиля в Firestore нет — не заводим.
    await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "guest", id: "g-nofs", fields: { phone: "79001234567" } }] });
    assert.ok(!("tenants/t1/clients/g-nofs" in docs));
    // Сеть: профиль общий — отметка там же.
    r = await as("staff2")({ tenantId: "t2", kind: "pii_put", items: [{ k: "guest", id: "g-chain", fields: { phone: "79001234567" } }] });
    assert.equal(r.status, 200);
    assert.equal(docs["chains/c1/clients/g-chain"].phoneOnFile, true);
  });

  test("почта для чеков: гость пишет только свою, видит персонал, чужому гостю не видна, ошибка — отказ, стирание убирает", async () => {
    docs["tenants/t1/clients/g-mail"] = { name: "" };
    const anna = as("g-mail");
    const put = (who, fields) => who({ tenantId: "t1", kind: "pii_put", k: "guest", id: "g-mail", fields });
    const see = async (who) => (await who({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "guest", id: "g-mail" }] })).json.guests;
    assert.equal((await put(anna, { name: "Анна", email: " Anna@Mail.RU " })).status, 200);
    assert.equal(docs["tenants/t1/clients/g-mail"].emailOnFile, true);
    assert.equal((await see(staff))[0].email, "anna@mail.ru");
    assert.equal((await see(anna))[0].email, "anna@mail.ru");
    assert.deepEqual(await see(guest), []);
    assert.equal((await put(guest, { email: "x@y.ru" })).status, 403);
    for (const bad of ["anna", "a@b", "a b@c.ru", "a@b.ru,c@d.ru", "a@b.ru\nBcc: x@y.ru"]) assert.equal((await put(anna, { email: bad })).status, 400, bad);
    await put(anna, { name: "Анна П." });
    assert.equal((await see(staff))[0].email, "anna@mail.ru", "имя меняют — почта на месте");
    await put(anna, { email: "" });
    assert.equal((await see(staff))[0].email, undefined);
    assert.equal(docs["tenants/t1/clients/g-mail"].emailOnFile, false);
  });

  test("перенос из Firestore: только сервер и только дописывает пустое", async () => {
    let r = await staff({ tenantId: "t1", kind: "pii_seed", items: [{ k: "staff", id: "e-seed", fields: { name: "Х" } }] });
    assert.equal(r.status, 403);
    // Уже записанное в РФ — главнее копии из Firestore.
    await staff({ tenantId: "t1", kind: "pii_put", items: [{ k: "staff", id: "e-seed", fields: { name: "Новое имя" } }] });
    r = await internal({ tenantId: "t1", kind: "pii_seed", items: [
      { k: "staff", id: "e-seed", fields: { name: "Старое имя", phone: "8 900 000-00-01" } },
      { k: "guest", id: "g-seed", fields: { name: "Гость", phone: "79000000002" } },
      { k: "reservation", id: "r-seed", fields: { name: "Бронь", phone: "79000000003" }, by: "g-seed" },
      { k: "delivery", id: "d-seed", fields: { name: "Заказ", address: "Ленина, 1", extra: { courierName: "Курьер", comment: "" } } },
    ] });
    assert.equal(r.status, 200);
    assert.equal(r.json.filled, 4);
    const look = await staff({ tenantId: "t1", kind: "pii_lookup", refs: [
      { k: "staff", id: "e-seed" }, { k: "guest", id: "g-seed" }, { k: "reservation", id: "r-seed" }, { k: "delivery", id: "d-seed" }] });
    assert.equal(look.json.staff[0].name, "Новое имя");
    assert.equal(look.json.staff[0].phone, "79000000001");
    assert.equal(look.json.guests[0].phone, "79000000002");
    const d = look.json.contacts.find((c) => c.k === "delivery");
    assert.deepEqual(d.extra, { courierName: "Курьер" });
    // Повтор ничего не меняет; бронь гость видит как свою.
    r = await internal({ tenantId: "t1", kind: "pii_seed", items: [{ k: "staff", id: "e-seed", fields: { name: "Старое имя" } }] });
    assert.equal(r.json.filled, 0);
    const mine = await as("g-seed")({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "reservation", id: "r-seed" }] });
    assert.equal(mine.json.contacts.length, 1);
    // Дописывается только новый ключ extra, имеющийся не трогается.
    r = await internal({ tenantId: "t1", kind: "pii_seed", items: [{ k: "delivery", id: "d-seed", fields: { extra: { courierName: "Другой", courierPhone: "79000000004" } } }] });
    assert.equal(r.json.filled, 1);
    const d2 = (await staff({ tenantId: "t1", kind: "pii_lookup", refs: [{ k: "delivery", id: "d-seed" }] })).json.contacts[0];
    assert.deepEqual(d2.extra, { courierName: "Курьер", courierPhone: "79000000004" });
  });

  test("ограничения: лишние поля, плохие id, слишком много записей", async () => {
    assert.equal((await staff({ tenantId: "t1", kind: "pii_put", k: "reservation", id: "r9", fields: { extra: { comment: "x" } } })).status, 400);
    assert.equal((await staff({ tenantId: "t1", kind: "pii_put", k: "staff", id: "../x", fields: { name: "x" } })).status, 400);
    assert.equal((await staff({ tenantId: "t1", kind: "pii_put", k: "evil", id: "x", fields: {} })).status, 400);
    const refs = Array.from({ length: 41 }, (_, i) => ({ k: "guest", id: `x${i}` }));
    assert.equal((await guest({ tenantId: "t1", kind: "pii_lookup", refs })).status, 400);
    assert.equal((await staff({ tenantId: "t1", kind: "pii_lookup", refs })).status, 200);
  });

  test("перевод в сеть и обратно: имена и телефоны гостей переезжают, удалённые не воскресают", async () => {
    docs["tenants/mv"] = { chainId: "" };
    docs["tenantMembers/mv_boss"] = { status: "active", role: "owner" };
    const boss = as("boss");
    const put = (body) => boss({ tenantId: "mv", kind: "pii_put", items: [{ k: "guest", ...body }] });
    await put({ id: "m1", fields: { name: "Анна", phone: "+7 900 000-00-01" } });
    await put({ id: "m2", fields: { name: "Борис", phone: "+7 900 000-00-02" } });
    await put({ id: "m3", fields: { name: "Удалён", phone: "+7 900 000-00-03" } });
    await pool.query("INSERT INTO guest_consents (tenant_id, uid, edition, ip) VALUES ('mv', 'm1', '9', '203.0.113.1')");
    const look = async (ids) => Object.fromEntries((await boss({ tenantId: "mv", kind: "pii_lookup", refs: ids.map((id) => ({ k: "guest", id })) })).json.guests.map((g) => [g.id, `${g.name}|${g.phone}`]));
    // Перевели в сеть: без переезда гостей не видно.
    docs["tenants/mv"] = { chainId: "cmv" };
    assert.deepEqual(await look(["m1", "m2"]), {});
    // После перевода Борис сменил имя, а телефон остался под старым ключом.
    await put({ id: "m2", fields: { name: "Борис Новый" } });
    assert.equal((await boss({ tenantId: "mv", kind: "pii_rekey", chainId: "cmv", to: "chain" })).status, 403, "только сервер");
    for (const bad of [{ chainId: "../x", to: "chain" }, { chainId: "cmv", to: "up" }]) {
      assert.equal((await internal({ tenantId: "mv", kind: "pii_rekey", ...bad })).status, 400);
    }
    // Лечение прошлых переводов: копия, прежние строки на месте; m3 просил удалить данные.
    await internal({ tenantId: "mv", kind: "pii_rekey", chainId: "cmv", to: "chain", erased: ["m3"], move: false });
    let r = await internal({ tenantId: "mv", kind: "pii_rekey", chainId: "cmv", to: "chain", keep: true });
    assert.deepEqual([r.status, r.json.moved], [200, 3]);
    assert.deepEqual(await look(["m1", "m2", "m3"]), { m1: "Анна|79000000001", m2: "Борис Новый|79000000002", m3: "|" });
    const left = async (key) => Number((await pool.query("SELECT count(*) FROM guest_profiles WHERE tenant_id = $1", [key])).rows[0].count);
    assert.equal(await left("mv"), 3, "ничего не удалено");
    // Повтор ничего не портит; удаление гостя стирает его под обоими ключами.
    await internal({ tenantId: "mv", kind: "pii_rekey", chainId: "cmv", to: "chain", keep: true });
    assert.equal((await look(["m2"])).m2, "Борис Новый|79000000002");
    await boss({ tenantId: "mv", kind: "pii_erase", k: "guest", id: "m1" });
    assert.equal((await pool.query("SELECT count(*) FROM guest_profiles WHERE uid = 'm1' AND name <> ''")).rows[0].count, "0");
    // Касса узнаёт о переехавших при обычной синхронизации.
    const sync = await boss({ tenantId: "mv", kind: "pii_sync", since: {} });
    assert.ok(sync.json.guests.some((g) => g.id === "m2" && g.phone === "79000000002"));
    // Обратно — в одно заведение: строки переезжают, под ключом сети пусто.
    docs["tenants/mv"] = { chainId: "" };
    r = await internal({ tenantId: "mv", kind: "pii_rekey", chainId: "cmv", to: "tenant" });
    assert.equal(r.status, 200);
    assert.deepEqual(await look(["m1", "m2", "m3"]), { m1: "|", m2: "Борис Новый|79000000002", m3: "|" });
    assert.equal(await left("chain:cmv"), 0);
    assert.equal((await pool.query("SELECT ip FROM guest_consents WHERE tenant_id = 'mv' AND uid = 'm1'")).rows[0].ip, "203.0.113.1", "согласие на месте");
    // Соседнее заведение не тронуто.
    assert.equal(await left("t1") > 0, true);
  });

  test("сброс демо: стирает только сервер, общих гостей сети — вместе с последней точкой", async () => {
    let r = await internal({ tenantId: "t2", kind: "pii_put", items: [
      { k: "staff", id: "e-demo", fields: { name: "Демо-сотрудник" } },
      { k: "reservation", id: "r-demo", fields: { name: "Демо-гость", phone: "79001234567" } },
      { k: "guest", id: "g-demo", fields: { name: "Гость сети" } },
    ] });
    assert.equal(r.status, 200);
    assert.equal((await as("staff2")({ tenantId: "t2", kind: "pii_purge" })).status, 403);
    r = await internal({ tenantId: "t2", kind: "pii_purge" });
    assert.equal(r.status, 200);
    assert.ok(r.json.removed >= 2);
    const refs = [{ k: "staff", id: "e-demo" }, { k: "reservation", id: "r-demo" }, { k: "guest", id: "g-demo" }];
    const left = (await internal({ tenantId: "t2", kind: "pii_lookup", refs })).json;
    assert.equal(left.staff.length, 0);
    assert.equal(left.contacts.length, 0);
    // Другие точки сети ещё работают — общий профиль гостя на месте.
    assert.equal(left.guests.length, 1);
    r = await internal({ tenantId: "t3", kind: "pii_purge", chain: true });
    assert.equal(r.status, 200);
    assert.equal((await internal({ tenantId: "t3", kind: "pii_lookup", refs })).json.guests.length, 0);
  });

  for (const [name, fn] of tests) {
    try {
      await fn();
      n++;
    } catch (e) {
      console.error("FAIL", name, e);
      process.exitCode = 1;
    }
  }
  await pool.end();
  psql("postgres", ["-c", `DROP DATABASE ${DB}`]);
  console.log(`vault: ${n} из ${tests.length} проверок`);
})().catch((e) => {
  console.error(e);
  try { psql("postgres", ["-c", `DROP DATABASE IF EXISTS ${DB}`]); } catch (_) {}
  process.exit(1);
});
