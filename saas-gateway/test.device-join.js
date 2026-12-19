"use strict";
// Подключение новой кассы к заведению — так же, как это делает касса
// (SaasDeviceJoinService.joinAsDevice): анонимный вход → документ
// tenants/{t}/devices/{uid} с кодом приглашения и датой «сейчас» → членство
// employee. Верный код пускает, чужой — нет; дата подключения «из прошлого»
// не проходит (иначе касса встала бы в лимит тарифа раньше оплаченных);
// без устройства членство сотрудника не создать; удалённое владельцем
// устройство обратно кодом не входит.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "devjoin-"));
Object.assign(process.env, {
  PORT: "8086", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
});
if (!process.env.TELEGRAM_SECRET_KEY) process.env.TELEGRAM_SECRET_KEY = "k".repeat(40);
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const store = server.localDataStore();
const set = (p, d) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).set(d);
const get = async (p) => (await store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop()).get()).data();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);

function request(method, p, { token, body } = {}) {
  return new Promise((resolve, reject) => {
    const data = body !== undefined ? JSON.stringify(body) : undefined;
    const h = { "Content-Type": "application/json" };
    if (token) h.Authorization = `Bearer ${token}`;
    const req = http.request({ hostname: "127.0.0.1", port: 8086, path: p, method, headers: h }, (res) => {
      let raw = "";
      res.on("data", (c) => (raw += c));
      res.on("end", () => {
        let json = null;
        try { json = JSON.parse(raw); } catch (_) {}
        resolve({ status: res.statusCode, json, raw });
      });
    });
    req.on("error", reject);
    if (data) req.write(data);
    req.end();
  });
}

const TS = { __op: "serverTimestamp" };
const anon = async () => {
  const r = (await request("POST", "/auth/anonymous", { body: {} })).json || {};
  return { token: r.idToken, uid: r.localId || r.uid };
};
const commit = (token, p, data) => request("POST", "/db/commit", { token, body: { writes: [{ op: "set", path: p, data }] } });
const deviceDoc = (code, uid, extra = {}) => ({
  inviteCode: code, deviceName: "Планшет", deviceType: "pos", platform: "android", userId: uid,
  createdAt: TS, lastSeenAt: TS, status: "active", ...extra,
});

async function main() {
  await new Promise((r) => setTimeout(r, 300));
  const now = Date.now();
  const t = "venueJ";
  const code = "JOIN2468";
  await set(`tenants/${t}`, { name: "Кафе", slug: "kafe-j", status: "trial", ownerUserId: "owner1", planId: "start", timezone: "Europe/Moscow" });
  await set(`tenantMembers/${t}_owner1`, { tenantId: t, userId: "owner1", role: "owner", status: "active" });
  await set(`subscriptions/${t}`, { status: "trialing", trialEndsAt: T(now + 7 * 86400000), planId: "start" });
  await set(`plans/start`, { name: "Старт", maxDevices: 2, priceRub: 1790 });
  await set(`tenants/${t}/settings/deviceInvite`, { code });
  await set(`tenants/${t}/employees/e1`, { name: "Официант", role: "employee", pinHash: "x" });

  let n = 0;
  const ok = (name, cond, extra) => { assert.ok(cond, `${name}${extra ? ` — ${extra}` : ""}`); n++; };

  // Касса находит заведение по адресу.
  const res = await request("POST", "/resolveTenantBySlug", { body: { slug: "kafe-j" } });
  ok("заведение находится по коду адреса", res.status === 200 && res.json.tenantId === t, res.raw);

  // 1. Верный код — устройство и членство создаются.
  const a = await anon();
  ok("анонимный вход кассы", a.token && a.uid);
  let r = await commit(a.token, `tenants/${t}/devices/${a.uid}`, deviceDoc(code, a.uid));
  ok("устройство с верным кодом подключается", r.status === 200, r.raw);
  r = await commit(a.token, `tenantMembers/${t}_${a.uid}`, { tenantId: t, userId: a.uid, role: "employee", status: "active", createdAt: TS });
  ok("касса становится сотрудником заведения", r.status === 200, r.raw);
  const dev = await get(`tenants/${t}/devices/${a.uid}`);
  ok("дата подключения — время сервера", dev && dev.createdAt && Math.abs(dev.createdAt.toMillis() - Date.now()) < 60000);
  r = await request("POST", "/db/get", { token: a.token, body: { paths: [`tenants/${t}/employees/e1`] } });
  ok("подключённая касса читает сотрудников", r.status === 200 && r.raw.includes("Официант"), r.raw.slice(0, 200));
  r = await request("POST", "/pinPepper", { token: a.token, body: { tenantId: t } });
  ok("подключённая касса получает секрет PIN-кодов", r.status === 200 && typeof r.json.pepper === "string", r.raw.slice(0, 120));

  // 2. Чужой код — отказ, членство без устройства — отказ.
  const b = await anon();
  r = await commit(b.token, `tenants/${t}/devices/${b.uid}`, deviceDoc("WRONG000", b.uid));
  ok("чужой код приглашения не пускает", r.status === 403, String(r.status));
  r = await commit(b.token, `tenantMembers/${t}_${b.uid}`, { tenantId: t, userId: b.uid, role: "employee", status: "active", createdAt: TS });
  ok("стать сотрудником без подключённого устройства нельзя", r.status === 403, String(r.status));
  r = await request("POST", "/pinPepper", { token: b.token, body: { tenantId: t } });
  ok("секрет PIN-кодов чужому устройству не отдаётся", r.status === 403 || r.status === 401, String(r.status));

  // 3. Дата подключения «из прошлого» — отказ.
  const c = await anon();
  r = await commit(c.token, `tenants/${t}/devices/${c.uid}`, deviceDoc(code, c.uid, { createdAt: { __ts: now - 40 * 86400000 } }));
  const cdoc = await get(`tenants/${t}/devices/${c.uid}`);
  ok("дата подключения «из прошлого» не проходит", r.status === 403 || (cdoc && cdoc.createdAt && cdoc.createdAt.toMillis() > now - 60000), r.raw.slice(0, 160));

  // 4. Удалённое владельцем устройство кодом обратно не входит.
  await set(`tenants/${t}/devices/${a.uid}`, { ...dev, status: "removed" });
  r = await commit(a.token, `tenants/${t}/devices/${a.uid}`, deviceDoc(code, a.uid));
  ok("удалённое владельцем устройство само не возвращается", r.status === 403, String(r.status));

  console.log(`device-join: ${n} проверок пройдено`);
  process.exit(0);
}
main().catch((e) => { console.error(e); process.exit(1); });
