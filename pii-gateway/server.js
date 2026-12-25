"use strict";

const crypto = require("crypto");
const http = require("http");
const { Pool } = require("pg");
const admin = require("firebase-admin");
const { createVault, VaultError, phoneOk, phoneDigits } = require("./vault");
const { createPlatform } = require("./platform");
const { createLimits } = require("./limits");

/**
 * Первичная запись персональных данных в базу в РФ (ч. 5 ст. 18 152-ФЗ):
 * профили гостей, контакты броней и листа ожидания, владельцы кабинета,
 * реквизиты плательщиков. Сначала пишем в PostgreSQL на этом сервере,
 * копию в Firestore делаем только после успешного COMMIT.
 *
 * Окружение (см. README.md):
 *   PORT — по умолчанию 8080, слушаем только 127.0.0.1, снаружи nginx;
 *   PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD — локальный Postgres;
 *   FIREBASE_SERVICE_ACCOUNT_B64 — ключ проекта hoocah-pos (одно заведение);
 *   PII_INTERNAL_TOKEN — общий секрет с saas-gateway (ставит update-server.sh);
 *     с ним вход и данные платформы — через saas-gateway (platform.js);
 *   SAAS_INTERNAL_URL — адрес saas-gateway, по умолчанию http://127.0.0.1:8081.
 *
 * Справочник заведения (сотрудники, гости, контакты) — в vault.js. Все
 * заведения платформы хранят имена и телефоны только здесь: в Firestore —
 * одни идентификаторы, трансграничной передачи нет (см. piiMode).
 */

let pool;
function getPool() {
  if (pool) return pool;
  pool = new Pool({
    host: process.env.PGHOST || "127.0.0.1",
    port: Number(process.env.PGPORT || 5432),
    database: process.env.PGDATABASE,
    user: process.env.PGUSER,
    password: process.env.PGPASSWORD,
    ssl: false, // тот же сервер, трафик не выходит за localhost
    max: 5,
    // База перезапускается или занята — отвечаем ошибкой, а не копим
    // ожидающие запросы: касса и приложение повторят сами.
    connectionTimeoutMillis: 5000,
    statement_timeout: 15000,
    query_timeout: 20000,
    keepAlive: true,
  });
  // PostgreSQL перезапустили — свободное соединение сообщает об этом
  // событием; без обработчика упал бы весь процесс.
  pool.on("error", (e) => console.error(`база в РФ: соединение оборвалось: ${e?.code || ""} ${e?.message || e}`));
  return pool;
}

let firebaseApp;
function getFirebaseApp() {
  if (firebaseApp) return firebaseApp;
  const raw = Buffer.from(process.env.FIREBASE_SERVICE_ACCOUNT_B64, "base64").toString("utf8");
  firebaseApp = admin.initializeApp({ credential: admin.credential.cert(JSON.parse(raw)) });
  return firebaseApp;
}

// Firebase платформы (Google, США) не используется: вход и данные гостей
// SaaS-заведений — только через saas-gateway этого сервера в РФ
// (трансграничной передачи нет, уведомление РКН от 14.11.2026). Запасного
// пути в Google нет — сервер платформы не ответил, значит 503.
function getSaasApp() {
  return null;
}

// Вход и данные платформы — через saas-gateway этого сервера (platform.js):
// он знает, где они сейчас (свой сервер в РФ или Firebase).
const platform = createPlatform({
  url: process.env.SAAS_INTERNAL_URL || "http://127.0.0.1:8081",
  token: process.env.PII_INTERNAL_TOKEN || "",
  admin,
  firebaseApp: getSaasApp,
});

/**
 * Режим хранения: 'rf' — имена и телефоны в Firestore не копируем. Так у
 * всех заведений платформы, независимо от отметки meta/venueProfile.piiMode
 * (по ней saas-gateway только ведёт перенос старых записей, pii-migrate.js).
 * 'mirror' — лишь у сборки одного заведения (tenantId пуст): там свой
 * проект Firebase и свои документы.
 */
function piiMode(tenantId) {
  return tenantId ? "rf" : "mirror";
}

function sendJson(res, statusCode, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(statusCode, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Pii-Internal",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    // Ответы с персональными данными — не в кэш, тип не угадывать, не встраивать.
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
  });
  res.end(body);
}

class BodyTooLarge extends Error {}

function readBody(req) {
  return new Promise((resolve, reject) => {
    // Буферы, а не строка: кириллица в UTF-8 может разрезаться между чанками.
    const chunks = [];
    let size = 0;
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size <= 65536) {
        chunks.push(chunk);
        return;
      }
      // Отвечаем 413 сразу, остаток дочитываем вхолостую; совсем большие рвём.
      reject(new BodyTooLarge());
      if (size > 1048576) req.destroy();
    });
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", reject);
  });
}

// Потолок обращений гостя в час (limits.js); персонал не ограничен.
const limits = createLimits();
const TOO_MANY = { error: "Слишком много запросов подряд — попробуйте позже", code: "too-many-requests" };

const str = (v, max) => (typeof v === "string" ? v.trim().slice(0, max) : "");
const bearer = (req) => (req.headers["authorization"] || "").replace(/^Bearer\s+/i, "").trim();

/** ID-токен пользователя проекта платформы или готовый ответ с ошибкой. */
async function verifySaasUser(req, res) {
  const idToken = bearer(req);
  if (!idToken) {
    sendJson(res, 401, { error: "нет токена авторизации" });
    return null;
  }
  if (!platform.available()) {
    sendJson(res, 503, { error: "pii-gateway не подключён к проекту платформы" });
    return null;
  }
  try {
    return { decoded: await platform.verifyIdToken(idToken) };
  } catch (_) {
    sendJson(res, 401, { error: "невалидный токен" });
    return null;
  }
}

async function handleRegisterGuestProfile(req, res, body) {
  const { tenantId, uid } = body;
  // null считаем «не передано»: иначе в базу уйдёт строка "null".
  const name = body.name == null ? undefined : str(String(body.name), 200);
  const phone = body.phone == null ? undefined : str(String(body.phone), 40);
  if (!uid || typeof uid !== "string") {
    return sendJson(res, 400, { error: "uid обязателен" });
  }
  if (name === undefined && phone === undefined) {
    return sendJson(res, 400, { error: "нужно передать хотя бы name или phone" });
  }

  // Запись идёт мимо Firestore Rules, поэтому «гость пишет только себя»
  // проверяем сами.
  const idToken = bearer(req);
  if (!idToken) {
    return sendJson(res, 401, { error: "нет токена авторизации" });
  }

  // Непустой tenantId — гость SaaS-заведения, пустой — сборка одного заведения.
  // Формат проверяем: из него собирается путь записи с правами админа, и
  // «T/clients/<uid>» увёл бы запись в чужой документ.
  const tenant = typeof tenantId === "string" ? tenantId : "";
  if (tenant && !/^[A-Za-z0-9_-]{1,64}$/.test(tenant)) {
    return sendJson(res, 400, { error: "некорректный tenantId" });
  }
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(uid)) {
    return sendJson(res, 400, { error: "некорректный uid" });
  }
  let fbApp;
  if (tenant) {
    fbApp = platform.available() ? platform : null;
    if (!fbApp) {
      return sendJson(res, 503, {
        error: "pii-gateway не подключён к серверу платформы: нужен PII_INTERNAL_TOKEN (его ставит update-server.sh)",
      });
    }
  }

  let decoded;
  try {
    decoded = await (fbApp ? platform.verifyIdToken(idToken) : getFirebaseApp().auth().verifyIdToken(idToken));
  } catch (e) {
    return sendJson(res, 401, { error: "невалидный токен: " + e.message });
  }
  if (decoded.uid !== uid) {
    return sendJson(res, 403, { error: "нельзя писать чужой профиль" });
  }
  if (tenant && limits.over(phone ? "phone" : "write", uid, clientIp(req))) return sendJson(res, 429, TOO_MANY);

  // У сети один профиль гостя на все точки. Сеть берём из заведения,
  // а не из запроса.
  let chainId = "";
  if (tenant) {
    let tenantSnap;
    try {
      tenantSnap = await platform.firestore().doc(`tenants/${tenant}`).get();
    } catch (e) {
      return sendJson(res, 502, { error: "не удалось прочитать заведение: " + e.message });
    }
    if (!tenantSnap.exists) {
      return sendJson(res, 404, { error: "заведение не найдено" });
    }
    chainId = String(tenantSnap.data().chainId || "");
  }
  const storeKey = chainId ? `chain:${chainId}` : tenant;

  let nextPhone = "";
  let phoneRefused = "";
  const pgClient = await getPool().connect();
  try {
    await pgClient.query("BEGIN");
    const existing = await pgClient.query(
      "SELECT name, phone FROM guest_profiles WHERE tenant_id = $1 AND uid = $2 FOR UPDATE",
      [storeKey, uid]
    );
    // Номер привязывает бонусы и историю: гость задаёт его один раз, сменить
    // может только персонал заведения (pii_put). И чужой номер себе не
    // записать — иначе касса по нему нашла бы не того гостя. Приложения
    // проверяют то же самое до отправки; здесь — на случай прямого запроса
    // или профиля, который ещё не успел загрузиться. Номер тогда просто не
    // меняем, а имя сохраняем: бронь, идущая следом, не должна сорваться.
    const prevPhone = existing.rows[0]?.phone || "";
    if (phone !== undefined && prevPhone && phoneDigits(phone) !== phoneDigits(prevPhone)) {
      phoneRefused = "phone_locked";
    } else if (phone && phoneDigits(phone) !== phoneDigits(prevPhone)) {
      const taken = await pgClient.query(
        "SELECT 1 FROM guest_profiles WHERE tenant_id = $1 AND phone = $2 AND uid <> $3 LIMIT 1",
        [storeKey, phoneDigits(phone), uid]
      );
      if (taken.rowCount) phoneRefused = "phone_taken";
    }
    const nextName = name ?? existing.rows[0]?.name ?? "";
    nextPhone = phoneRefused ? prevPhone : phone ?? prevPhone;
    await pgClient.query(
      `INSERT INTO guest_profiles (tenant_id, uid, name, phone, updated_at)
       VALUES ($1, $2, $3, $4, now())
       ON CONFLICT (tenant_id, uid)
       DO UPDATE SET name = EXCLUDED.name, phone = EXCLUDED.phone, updated_at = now()`,
      [storeKey, uid, nextName, nextPhone]
    );
    await pgClient.query("COMMIT");
  } catch (e) {
    await pgClient.query("ROLLBACK").catch(() => {});
    return sendJson(res, 500, { error: "не удалось сохранить в первичной базе: " + e.message });
  } finally {
    pgClient.release();
  }

  try {
    const db = (fbApp ? platform.firestore() : admin.firestore(getFirebaseApp()));
    const path = chainId
      ? `chains/${chainId}/clients/${uid}`
      : tenant ? `tenants/${tenant}/clients/${uid}` : `clients/${uid}`;
    // Заведение платформы: имя и телефон в Firestore не копируем; профиль
    // (бонусы, визиты) заводим пустым.
    const rfOnly = piiMode(tenant) === "rf";
    const patch = {};
    if (!rfOnly && name !== undefined) patch.name = name;
    if (!rfOnly && phone !== undefined && !phoneRefused) patch.phone = phone;
    if (rfOnly && !(await db.doc(path).get()).exists) patch.createdAt = admin.firestore.FieldValue.serverTimestamp();
    // «Номер записан в РФ»: по этой отметке правила базы пускают гостя за
    // стол, когда самого номера в профиле нет (режим rf). Гостю её писать
    // правила не дают — ставит только этот сервер.
    if (tenant && phone !== undefined) patch.phoneOnFile = phoneOk(nextPhone);
    if (Object.keys(patch).length) await db.doc(path).set(patch, { merge: true });
  } catch (e) {
    // В РФ уже записано, копия догонит при следующем изменении профиля.
    return sendJson(res, 200, { ok: true, firestoreMirrorFailed: String(e.message || e), ...(phoneRefused ? { phoneRefused } : {}) });
  }

  return sendJson(res, 200, { ok: true, ...(phoneRefused ? { phoneRefused } : {}) });
}

function clientIp(req) {
  return String(req.headers["x-real-ip"] || req.socket?.remoteAddress || "").slice(0, 64);
}

// Регистрация владельца идёт без входа, поэтому ограничиваем частоту по IP.
const OWNER_LIMIT_PER_HOUR = 20;
const ownerHits = new Map(); // ip -> [ms]
function ownerRateLimited(ip) {
  const now = Date.now();
  const list = (ownerHits.get(ip) || []).filter((t) => now - t < 3600000);
  list.push(now);
  ownerHits.set(ip, list);
  if (ownerHits.size > 10000) ownerHits.clear();
  return list.length > OWNER_LIMIT_PER_HOUR;
}

/**
 * Владелец кабинета: консоль вызывает это до регистрации в Firebase Auth,
 * так что email и отметки о согласиях сначала попадают в базу в РФ.
 */
async function handleRegisterOwner(req, res, body) {
  const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
  if (!email || email.length > 254 || !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) {
    return sendJson(res, 400, { error: "некорректный email" });
  }
  if (body.offer !== true || body.pdConsent !== true) {
    return sendJson(res, 400, { error: "нужны принятие оферты и согласие на обработку персональных данных" });
  }
  const ip = clientIp(req);
  if (ownerRateLimited(ip)) return sendJson(res, 429, { error: "слишком много попыток — попробуйте через час" });
  const edition = typeof body.edition === "string" ? body.edition.slice(0, 80) : "";
  const ua = String(req.headers["user-agent"] || "").slice(0, 300);
  try {
    await getPool().query(
      `INSERT INTO owner_registrations (email, offer_accepted_at, pd_consent_at, pd_consent_edition, ip, user_agent)
       VALUES ($1, now(), now(), $2, $3, $4)
       ON CONFLICT (email) DO UPDATE SET
         offer_accepted_at = now(), pd_consent_at = now(), pd_consent_edition = EXCLUDED.pd_consent_edition,
         ip = EXCLUDED.ip, user_agent = EXCLUDED.user_agent, updated_at = now()`,
      [email, edition, ip, ua]
    );
  } catch (e) {
    return sendJson(res, 500, { error: "не удалось сохранить: " + (e?.message || e) });
  }
  sendJson(res, 200, { ok: true });
}

/** После первого входа привязываем запись владельца к uid. */
async function handleLinkOwner(req, res) {
  const auth = await verifySaasUser(req, res);
  if (!auth) return;
  const email = String(auth.decoded.email || "").toLowerCase();
  if (!email) return sendJson(res, 400, { error: "в аккаунте нет email" });
  try {
    await getPool().query(
      `INSERT INTO owner_registrations (email, firebase_uid) VALUES ($1, $2)
       ON CONFLICT (email) DO UPDATE SET firebase_uid = EXCLUDED.firebase_uid, updated_at = now()`,
      [email, auth.decoded.uid]
    );
  } catch (e) {
    return sendJson(res, 500, { error: "не удалось сохранить: " + (e?.message || e) });
  }
  sendJson(res, 200, { ok: true });
}

/** Активный владелец или администратор заведения либо сети. */
async function isBillingManager(db, billingId, uid) {
  for (const col of ["tenantMembers", "chainMembers"]) {
    const snap = await db.collection(col).doc(`${billingId}_${uid}`).get();
    const m = snap.exists ? snap.data() : null;
    if (m && m.status === "active" && (m.role === "owner" || m.role === "admin")) return true;
  }
  return false;
}

/**
 * Реквизиты плательщика по счёту: ФИО и ИНН ИП — персональные данные.
 * saas-gateway вызывает это токеном владельца и заводит счёт в Firestore
 * только после ответа 200.
 */
async function handleRecordPayer(req, res, body) {
  const invoiceId = str(body.invoiceId, 12);
  const billingId = str(body.billingId, 64);
  const payerType = body.payerType === "org" ? "org" : body.payerType === "ip" ? "ip" : "";
  const inn = str(body.inn, 12);
  if (!/^\d{1,9}$/.test(invoiceId) || !/^[A-Za-z0-9_-]{1,64}$/.test(billingId) || !payerType || !/^(\d{10}|\d{12})$/.test(inn)) {
    return sendJson(res, 400, { error: "некорректные реквизиты плательщика" });
  }
  const auth = await verifySaasUser(req, res);
  if (!auth) return;
  // Без этой проверки любой пользователь платформы мог бы занять номер
  // будущего счёта своими реквизитами (ниже ON CONFLICT DO NOTHING).
  try {
    if (!(await isBillingManager(platform.firestore(), billingId, auth.decoded.uid))) {
      return sendJson(res, 403, { error: "нет прав на оплату этого заведения" });
    }
  } catch (_) {
    return sendJson(res, 502, { error: "не удалось проверить права" });
  }
  try {
    const r = await getPool().query(
      `INSERT INTO payer_requisites (invoice_id, billing_id, payer_type, name, inn, kpp, created_by)
       VALUES ($1, $2, $3, $4, $5, $6, $7)
       ON CONFLICT (invoice_id) DO NOTHING
       RETURNING invoice_id`,
      [invoiceId, billingId, payerType, str(body.name, 200), inn, str(body.kpp, 9), auth.decoded.uid]
    );
    if (!r.rowCount) {
      // Номер уже записан. Повтор того же запроса — успех; чужая запись
      // (номер заняли заранее) — 409, saas-gateway возьмёт следующий.
      const cur = await getPool().query(
        "SELECT billing_id, created_by FROM payer_requisites WHERE invoice_id = $1", [invoiceId]);
      const row = cur.rows[0];
      if (!row || row.billing_id !== billingId || row.created_by !== auth.decoded.uid) {
        return sendJson(res, 409, { error: "номер счёта уже занят", code: "invoice_taken" });
      }
    }
  } catch (_) {
    return sendJson(res, 500, { error: "не удалось сохранить в первичной базе" });
  }
  return sendJson(res, 200, { ok: true });
}

/**
 * Контакт брони или листа ожидания. Документ в Firestore клиент создаёт
 * сам, но только после ответа 200. Писать может любой вошедший
 * пользователь платформы: и сотрудник на кассе, и гость в приложении.
 * Переписать уже записанный контакт может только тот, кто его создал
 * (повтор после обрыва связи), — чужую бронь по id не перезаписать.
 *
 * Если номер похож на настоящий, кладём в Firestore квитанцию
 * contactReceipts/{kind}_{id} — только uid, без номера. В режиме rf
 * телефона в документе брони нет, и правила базы вместо него проверяют,
 * что номер этой брони записан в РФ этим же гостем.
 */
async function handleRecordContact(req, res, body) {
  const { tenantId, kind, id, name, phone, address } = body;
  const idOk = (v) => typeof v === "string" && /^[A-Za-z0-9_-]{1,64}$/.test(v);
  if (!idOk(tenantId) || !idOk(id) || !["reservation", "waitlist", "delivery"].includes(kind)) {
    return sendJson(res, 400, { error: "некорректные tenantId/kind/id" });
  }
  const auth = await verifySaasUser(req, res);
  if (!auth) return;
  const db = platform.firestore();
  if (limits.over("write", auth.decoded.uid, clientIp(req))) {
    // Кассы записывают контакты этим же адресом — им потолок не нужен.
    const staff = await vault.isStaff(tenantId, auth.decoded.uid).catch(() => false);
    if (!staff) return sendJson(res, 429, TOO_MANY);
  }
  try {
    const t = await db.doc(`tenants/${tenantId}`).get();
    if (!t.exists) return sendJson(res, 404, { error: "заведение не найдено" });
  } catch (_) {
    return sendJson(res, 502, { error: "не удалось прочитать заведение" });
  }
  let mine = false;
  try {
    const r = await getPool().query(
      `INSERT INTO contact_records (tenant_id, kind, record_id, name, phone, address, created_by, updated_by, updated_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $7, now())
       ON CONFLICT (tenant_id, kind, record_id)
       DO UPDATE SET name = EXCLUDED.name, phone = EXCLUDED.phone, address = EXCLUDED.address,
         updated_by = EXCLUDED.updated_by, updated_at = now()
       WHERE contact_records.created_by = EXCLUDED.created_by
       RETURNING record_id`,
      [tenantId, kind, id, str(name, 200), str(phone, 40), str(address, 300), auth.decoded.uid]
    );
    mine = r.rows.length > 0;
  } catch (_) {
    return sendJson(res, 500, { error: "не удалось сохранить в первичной базе" });
  }
  if (mine && kind !== "delivery" && phoneOk(phone)) {
    try {
      await db.doc(`tenants/${tenantId}/contactReceipts/${kind}_${id}`).set({
        uid: auth.decoded.uid,
        at: admin.firestore.FieldValue.serverTimestamp(),
      });
    } catch (e) {
      // Контакт в РФ записан. Без квитанции бронь без номера (режим rf)
      // правила не пропустят — клиент покажет ошибку и повторит.
      return sendJson(res, 200, { ok: true, receiptFailed: String(e.message || e) });
    }
  }
  return sendJson(res, 200, { ok: true });
}

/**
 * Согласие гостя на обработку персональных данных перед первой отправкой
 * имени или телефона. Без отметки гость дальше не проходит (приложение не
 * даёт нажать кнопку), здесь — проверка на случай старой или подделанной
 * версии. Трансграничной передачи нет — второго согласия не спрашиваем;
 * старые версии приложения ещё присылают crossBorder, его просто
 * записываем как есть. Пишем в РФ; в Firestore — только номер редакции,
 * чтобы приложение на другом устройстве не спрашивало заново.
 */
async function handleGuestConsent(req, res, body) {
  const tenant = typeof body.tenantId === "string" ? body.tenantId : "";
  const edition = str(body.edition, 40);
  if (tenant && !/^[A-Za-z0-9_-]{1,64}$/.test(tenant)) {
    return sendJson(res, 400, { error: "некорректный tenantId" });
  }
  if (!/^[A-Za-z0-9._-]{1,40}$/.test(edition)) {
    return sendJson(res, 400, { error: "некорректная редакция согласия" });
  }
  if (body.pd !== true) {
    return sendJson(res, 400, { error: "нужно согласие на обработку персональных данных" });
  }
  const crossBorder = body.crossBorder === true;
  const idToken = bearer(req);
  if (!idToken) return sendJson(res, 401, { error: "нет токена авторизации" });
  let fbApp;
  if (tenant) {
    fbApp = platform.available() ? platform : null;
    if (!fbApp) return sendJson(res, 503, { error: "pii-gateway не подключён к проекту платформы" });
  }
  let decoded;
  try {
    decoded = await (fbApp ? platform.verifyIdToken(idToken) : getFirebaseApp().auth().verifyIdToken(idToken));
  } catch (_) {
    return sendJson(res, 401, { error: "невалидный токен" });
  }
  if (tenant && limits.over("write", decoded.uid, clientIp(req))) return sendJson(res, 429, TOO_MANY);
  const db = (fbApp ? platform.firestore() : admin.firestore(getFirebaseApp()));
  let chainId = "";
  if (tenant) {
    try {
      const t = await db.doc(`tenants/${tenant}`).get();
      if (!t.exists) return sendJson(res, 404, { error: "заведение не найдено" });
      chainId = String(t.data().chainId || "");
    } catch (_) {
      return sendJson(res, 502, { error: "не удалось прочитать заведение" });
    }
  }
  const storeKey = chainId ? `chain:${chainId}` : tenant;
  try {
    await getPool().query(
      `INSERT INTO guest_consents (tenant_id, uid, edition, pd_consent_at, xborder_consent_at, ip, user_agent)
       VALUES ($1, $2, $3, now(), CASE WHEN $6 THEN now() END, $4, $5)
       ON CONFLICT (tenant_id, uid, edition) DO UPDATE SET
         pd_consent_at = now(), xborder_consent_at = EXCLUDED.xborder_consent_at, withdrawn_at = NULL,
         ip = EXCLUDED.ip, user_agent = EXCLUDED.user_agent`,
      [storeKey, decoded.uid, edition, clientIp(req), String(req.headers["user-agent"] || "").slice(0, 300), crossBorder]
    );
  } catch (_) {
    return sendJson(res, 500, { error: "не удалось сохранить согласие в первичной базе" });
  }
  // Профиль ещё может не существовать (заказ без регистрации) — тогда
  // отметку помнит само устройство, а в Firestore пустой профиль не заводим.
  try {
    const path = chainId ? `chains/${chainId}/clients/${decoded.uid}` : tenant ? `tenants/${tenant}/clients/${decoded.uid}` : `clients/${decoded.uid}`;
    const ref = db.doc(path);
    if ((await ref.get()).exists) await ref.set({ consentEdition: edition }, { merge: true });
  } catch (_) {
    // Согласие уже записано в РФ — копия отметки не обязательна.
  }
  return sendJson(res, 200, { ok: true });
}

/**
 * «Удалить мои данные» в профиле гостя: стираем профиль и контакты его
 * броней и листа ожидания во всех точках заведения или сети. Брони,
 * заведённые персоналом, находим по clientUid. Firestore приложение потом
 * обезличивает через saas-gateway (/deleteGuestData).
 */
/**
 * Стирает гостя в базе в РФ: профиль (у сети — общий), контакты его броней,
 * очереди, заказов из приложения и чеков, где ему начисляли кешбэк, во всех
 * точках заведения или сети. Брони, заведённые персоналом, и чеки находим
 * по clientUid/loyaltyClientUid в Firestore. Значения затираем, а строки
 * оставляем: кассы держат копию справочника и узнают об удалении при
 * следующей синхронизации (pii_sync) — строка без имени и телефона
 * приходит к ним как «стёрто». Ошибка — { status, error }.
 */
async function forgetGuest(fdb, tenantId, uid) {
  let tenantIds;
  let storeKey;
  const recordIds = { reservation: [], waitlist: [], session: [] };
  try {
    const t = await fdb.doc(`tenants/${tenantId}`).get();
    if (!t.exists) return { status: 404, error: "заведение не найдено" };
    const chainId = String(t.data().chainId || "");
    storeKey = chainId ? `chain:${chainId}` : tenantId;
    tenantIds = chainId
      ? (await fdb.collection("tenants").where("chainId", "==", chainId).get()).docs.map((d) => d.id)
      : [tenantId];
    for (const tid of tenantIds) {
      for (const [kind, col] of [["reservation", "reservations"], ["waitlist", "waitlist"]]) {
        const snap = await fdb.collection(`tenants/${tid}/${col}`).where("clientUid", "==", uid).get();
        recordIds[kind].push(...snap.docs.map((d) => d.id));
      }
      // Чеки с кешбэком гостю (подпись и контакт для электронного чека) и
      // его заказы, которые завёл кассир.
      for (const field of ["loyaltyClientUid", "clientUid"]) {
        const snap = await fdb.collection(`tenants/${tid}/sessions`).where(field, "==", uid).get();
        recordIds.session.push(...snap.docs.map((d) => d.id));
      }
    }
  } catch (_) {
    return { status: 502, error: "не удалось прочитать данные заведения" };
  }
  const where = `tenant_id = ANY($1) AND (created_by = $2
      OR (kind = 'reservation' AND record_id = ANY($3))
      OR (kind = 'waitlist' AND record_id = ANY($4))
      OR (kind IN ('session', 'delivery') AND record_id = ANY($5)))`;
  const args = [tenantIds, uid, recordIds.reservation, recordIds.waitlist, [...new Set(recordIds.session)]];
  const db = getPool();
  const erase = (table, cond, params, blank) => db.query(`UPDATE ${table} SET ${blank}, updated_at = now() WHERE ${cond}`, params);
  try {
    // Все ключи гостя: общий у сети и прежние — у самих точек (до перевода в сеть).
    const keys = [...new Set([storeKey, ...tenantIds])];
    await erase("guest_profiles", "tenant_id = ANY($1) AND uid = $2", [keys, uid], "name = '', phone = '', email = ''");
    // Заказы доставки из приложения записаны токеном гостя (created_by) —
    // вместе с ними уходят адрес, пожелания и подпись чека.
    await erase("contact_records", where, args, "name = '', phone = '', address = '', extra = '{}'::jsonb");
    // Отзыв согласия: сама отметка остаётся доказательством того, что
    // данные до удаления обрабатывались законно, но без IP и браузера.
    await db
      .query(
        `UPDATE guest_consents SET withdrawn_at = now(), ip = '', user_agent = ''
         WHERE tenant_id = ANY($1) AND uid = $2 AND withdrawn_at IS NULL`,
        [keys, uid]
      )
      .catch((e) => console.error(`guest_consent_withdraw ${tenantId}/${uid}: ${e?.code || ""}`));
  } catch (e) {
    console.error(`guest_delete ${tenantId}/${uid}: ${e?.code || ""} ${e?.message || e}`);
    return { status: 500, error: `не удалось удалить данные в первичной базе (${e?.code || "нет связи с базой"})` };
  }
  return null;
}

/**
 * Почему данные пока нельзя стереть: открыт счёт за столом, есть долг
 * заведению или деньги на депозите (договор ещё исполняется — п. 5 ч. 1
 * ст. 6 152-ФЗ). То же проверяет saas-gateway (/deleteGuestData), но
 * приложение стирает сначала здесь. "" — можно.
 */
async function guestStillOwes(fdb, tenantId, uid) {
  try {
    const t = await fdb.doc(`tenants/${tenantId}`).get();
    if (!t.exists) return "";
    const chainId = String(t.data().chainId || "");
    const c = (await fdb.doc(chainId ? `chains/${chainId}/clients/${uid}` : `tenants/${tenantId}/clients/${uid}`).get()).data() || {};
    const rub = (v) => `${Math.round(v * 100) / 100} ₽`.replace(".", ",");
    if (Number(c.debtBalance) > 0) return `За вами числится долг заведению ${rub(Number(c.debtBalance))} — погасите его, и данные можно будет удалить`;
    if (Number(c.depositBalance) > 0) return `У вас на депозите ${rub(Number(c.depositBalance))} — потратьте или попросите вернуть деньги, и данные можно будет удалить`;
    const sid = String(c.activeSessionId || "");
    const point = chainId ? String(c.activeTenantId || tenantId) : tenantId;
    if (/^[A-Za-z0-9_-]{1,128}$/.test(sid) && /^[A-Za-z0-9_-]{1,64}$/.test(point)) {
      const ses = await fdb.doc(`tenants/${point}/sessions/${sid}`).get();
      if (ses.exists && ses.data().status === "active") return "У вас открыт счёт за столом — удалить данные можно после его закрытия";
    }
  } catch (_) {
    return "Не удалось проверить ваш счёт — попробуйте ещё раз через минуту";
  }
  return "";
}

/** «Удалить мои данные» — гость своим токеном. */
async function handleDeleteGuest(req, res, body) {
  const { tenantId } = body;
  if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) {
    return sendJson(res, 400, { error: "некорректный tenantId" });
  }
  const auth = await verifySaasUser(req, res);
  if (!auth) return;
  const keep = await guestStillOwes(platform.firestore(), tenantId, auth.decoded.uid);
  if (keep) return sendJson(res, 409, { error: keep });
  const failed = await forgetGuest(platform.firestore(), tenantId, auth.decoded.uid);
  if (failed) return sendJson(res, failed.status, { error: failed.error });
  return sendJson(res, 200, { ok: true });
}

/** Запрос от saas-gateway на этом же сервере (заголовок X-Pii-Internal). */
function isInternal(req) {
  const want = process.env.PII_INTERNAL_TOKEN || "";
  const got = String(req.headers["x-pii-internal"] || "");
  if (!want || got.length !== want.length) return false;
  return crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want));
}

/**
 * Супер-админ обезличивает гостя по запросу (письмо, звонок): saas-gateway
 * стирает его и здесь — в первичной базе, а не только в Firestore.
 */
async function handleForgetGuest(req, res, body) {
  if (!isInternal(req)) return sendJson(res, 403, { error: "только для сервера платформы" });
  const { tenantId, uid } = body;
  if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId) || typeof uid !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(uid)) {
    return sendJson(res, 400, { error: "некорректные tenantId/uid" });
  }
  if (!platform.available()) return sendJson(res, 503, { error: "pii-gateway не подключён к проекту платформы" });
  const failed = await forgetGuest(platform.firestore(), tenantId, uid);
  if (failed) return sendJson(res, failed.status, { error: failed.error });
  return sendJson(res, 200, { ok: true });
}

/**
 * Чей номер — во всех заведениях и сетях (супер-админ ищет гостя по
 * запросу, пришедшему письмом или звонком). Только для saas-gateway.
 */
async function handleFindGuestPhone(req, res, body) {
  if (!isInternal(req)) return sendJson(res, 403, { error: "только для сервера платформы" });
  const phone = phoneDigits(body.phone);
  if (phone.length < 10 || phone.length > 15) return sendJson(res, 400, { error: "некорректный номер" });
  try {
    const r = await getPool().query(
      `SELECT tenant_id, uid, name FROM guest_profiles WHERE phone = $1 ORDER BY updated_at DESC LIMIT 50`,
      [phone]
    );
    return sendJson(res, 200, { matches: r.rows.map((x) => ({ store: x.tenant_id, uid: x.uid, name: x.name })) });
  } catch (_) {
    return sendJson(res, 500, { error: "ошибка хранилища в РФ" });
  }
}

const HANDLERS_EXTRA = {};
const vault = createVault({
  query: (sql, params) => getPool().query(sql, params),
  firestore: () => {
    if (!platform.available()) throw new VaultError(503, "pii-gateway не подключён к проекту платформы");
    return platform.firestore();
  },
  verifyToken: (token) => {
    if (!platform.available()) throw new VaultError(503, "pii-gateway не подключён к проекту платформы");
    return platform.verifyIdToken(token);
  },
  internalToken: process.env.PII_INTERNAL_TOKEN || "",
  guestOver: (op, uid, ip) => limits.over({ pii_phone: "phone", pii_put: "write" }[op] || "read", uid, ip),
});

async function handleVault(req, res, body) {
  const out = await vault.handle({ token: bearer(req), internal: String(req.headers["x-pii-internal"] || ""), ip: clientIp(req) }, body);
  sendJson(res, out.status, out.json);
}
for (const op of vault.ops) HANDLERS_EXTRA[op] = handleVault;

const HANDLERS = {
  owner: handleRegisterOwner,
  owner_link: handleLinkOwner,
  guest_delete: handleDeleteGuest,
  guest_forget: handleForgetGuest,
  guest_find_phone: handleFindGuestPhone,
  guest_consent: handleGuestConsent,
  payer: handleRecordPayer,
  ...HANDLERS_EXTRA,
};

const server = http.createServer((req, res) => {
  if (req.method === "OPTIONS") return sendJson(res, 200, { ok: true });
  if (req.method === "GET" && req.url === "/health") return sendJson(res, 200, { ok: true });
  if (req.method !== "POST") return sendJson(res, 405, { error: "метод не поддерживается" });

  readBody(req)
    .then((raw) => {
      let body;
      try {
        body = JSON.parse(raw || "{}");
      } catch (_) {
        return sendJson(res, 400, { error: "тело запроса — не JSON" });
      }
      if (!body || typeof body !== "object" || Array.isArray(body)) {
        return sendJson(res, 400, { error: "ожидается JSON-объект" });
      }
      // Один адрес на всё (не трогаем nginx), различаем по kind.
      const known = typeof body.kind === "string" && Object.prototype.hasOwnProperty.call(HANDLERS, body.kind);
      const handler = known ? HANDLERS[body.kind] : body.kind ? handleRecordContact : handleRegisterGuestProfile;
      return handler(req, res, body);
    })
    .catch((e) => {
      if (res.headersSent) return;
      if (e instanceof BodyTooLarge) return sendJson(res, 413, { error: "слишком большое тело запроса" });
      sendJson(res, 500, { error: "внутренняя ошибка: " + (e?.message || e) });
    });
});

const port = Number(process.env.PORT || 8080);
server.listen(port, "127.0.0.1", () => {
  console.log(`pii-gateway listening on 127.0.0.1:${port}`);
});

module.exports = server;
