"use strict";

/**
 * Собственный сервер данных ZalPOS вместо Cloud Firestore: те же документы и
 * коллекции, те же правила доступа (saas/firestore.rules через
 * rules-engine.js), мгновенная синхронизация между устройствами. Лимитов
 * Firebase больше нет — данные на сервере в РФ.
 *
 * - Хранилище: local-db.js в памяти + SQLite (node:sqlite) на диске —
 *   каждый изменённый документ отдельной строкой, запись пачками через 50 мс,
 *   журнал WAL. Перезапуск сервиса — данные на месте.
 * - Безопасный слой (createSecureDb): каждое чтение, запрос и запись
 *   проверяются правилами от имени пользователя (токен Firebase Auth).
 *   Пачка записей атомарна: либо все разрешены и применены, либо ни одна.
 *   Транзакции — оптимистичные: клиент присылает версии прочитанных
 *   документов, сервер отклоняет запись, если они изменились (клиент
 *   повторяет, как Firestore).
 * - HTTP API (handle): /db/session, /db/get, /db/query, /db/commit,
 *   /db/listen (SSE — поток изменений по подпискам). SSE идёт через тот же
 *   nginx без настройки: заголовок X-Accel-Buffering: no отключает
 *   буферизацию, раз в 20 с — пустое сообщение, чтобы прокси не рвал поток.
 *
 * Формат значений по сети: метка времени — { __ts: мс }; служебные
 * значения записи — { __op: "serverTimestamp" | "increment" | "arrayUnion" |
 * "arrayRemove" | "delete", value }.
 */

const crypto = require("crypto");
const fs = require("fs");
const path = require("path");
const zlib = require("zlib");
const { createLocalDb } = require("./local-db");
const { bookingClash } = require("./booking-clash");
const { compile } = require("./rules-engine");

// ------------------------------------------------------------ SQLite

function createSqlitePersist(file) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  // node:sqlite — встроен в Node 22; предупреждение «experimental» не мешает.
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(file);
  db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=5000;");
  db.exec("CREATE TABLE IF NOT EXISTS docs (path TEXT PRIMARY KEY, data TEXT NOT NULL, ver INTEGER NOT NULL)");
  try { fs.chmodSync(file, 0o600); } catch (_) { /* права — как получится */ }
  const upsert = db.prepare("INSERT INTO docs (path, data, ver) VALUES (?, ?, ?) ON CONFLICT(path) DO UPDATE SET data = excluded.data, ver = excluded.ver");
  const del = db.prepare("DELETE FROM docs WHERE path = ?");
  return {
    load() {
      return db.prepare("SELECT path, data, ver FROM docs").all().map((r) => [r.path, r.data, r.ver]);
    },
    save(changes) {
      db.exec("BEGIN");
      try {
        for (const c of changes) {
          if (c.json === null) del.run(c.path);
          else upsert.run(c.path, c.json, c.ver);
        }
        db.exec("COMMIT");
      } catch (e) {
        // Место кончилось — SQLite откатил сам, и второй откат закрыл бы
        // настоящую причину своей ошибкой.
        try { db.exec("ROLLBACK"); } catch (_) { /* уже откатилось */ }
        throw e;
      }
    },
    /** Копия базы (для резервных копий) — согласованная, через VACUUM INTO. */
    backupTo(target) {
      db.exec(`VACUUM INTO '${String(target).replace(/'/g, "''")}'`);
    },
    close() { db.close(); },
  };
}

function createDataStore({ admin, file = null, now }) {
  const persist = file ? createSqlitePersist(file) : null;
  const store = createLocalDb({ admin, persist, now, flushMs: 50 });
  store.backupTo = persist ? (t) => { store.flushSync(); persist.backupTo(t); } : null;
  store.close = () => { store.flushSync(); if (persist) persist.close(); };
  return store;
}

// ------------------------------------------------------------ значения по сети

/** Значение из сети → значение хранилища (метки времени, служебные). */
/**
 * Вложенность глубже max уровней (без рекурсии — сама проверка не падает).
 * Firestore допускает 20 уровней; глубже — не документ, а попытка уронить
 * разбор (JSON.stringify, правила, преобразования рекурсивны).
 */
const MAX_DEPTH = 32;
function tooDeep(v, max = MAX_DEPTH) {
  const stack = [[v, 0]];
  let seen = 0;
  while (stack.length) {
    const [x, d] = stack.pop();
    if (!x || typeof x !== "object") continue;
    if (d > max) return true;
    if (++seen > 200000) return true;
    for (const k in x) if (Object.prototype.hasOwnProperty.call(x, k)) stack.push([x[k], d + 1]);
  }
  return false;
}

/** «1e999» в JSON — это бесконечность: в цене или остатке она портит все
 *  суммы, а на диск ложится пустотой. */
function finite(n) {
  if (!Number.isFinite(n)) throw new DataError("invalid-argument", "Недопустимое число", 400);
  return n;
}

function fromWire(v, admin) {
  if (typeof v === "number") return finite(v);
  if (v === null || typeof v !== "object") return v;
  if (Array.isArray(v)) return v.map((x) => fromWire(x, admin));
  const keys = Object.keys(v);
  if (keys.length === 1 && keys[0] === "__ts" && typeof v.__ts === "number") {
    try {
      return admin.firestore.Timestamp.fromMillis(finite(v.__ts));
    } catch (_) {
      throw new DataError("invalid-argument", "Недопустимая дата", 400);
    }
  }
  if (typeof v.__op === "string") {
    switch (v.__op) {
      case "serverTimestamp": return { __serverTs: true };
      case "increment": return { __inc: finite(Number(v.value) || 0) };
      case "arrayUnion": return { __union: (Array.isArray(v.value) ? v.value : []).map((x) => fromWire(x, admin)) };
      case "arrayRemove": return { __remove: (Array.isArray(v.value) ? v.value : []).map((x) => fromWire(x, admin)) };
      case "delete": return { __del: true };
      default: throw new DataError("invalid-argument", `Неизвестная операция ${v.__op}`, 400);
    }
  }
  const out = {};
  for (const [k, x] of Object.entries(v)) {
    if (k === "__proto__") throw new DataError("invalid-argument", "Недопустимое имя поля", 400);
    out[k] = fromWire(x, admin);
  }
  return out;
}

/** Значение хранилища → сеть. */
function toWire(v) {
  if (v === null || v === undefined || typeof v !== "object") return v;
  if (typeof v.toMillis === "function") return { __ts: v.toMillis() };
  if (v instanceof Date) return { __ts: v.getTime() };
  if (Array.isArray(v)) return v.map(toWire);
  const out = {};
  for (const [k, x] of Object.entries(v)) if (x !== undefined && typeof x !== "function") out[k] = toWire(x);
  return out;
}

const PATH_RE = /^[^/]+(\/[^/]+)*$/;
// Как в Firestore: без «.», «..» и служебных __имён__.
const BAD_SEGMENT = /(^|\/)(\.|\.\.|__.*__)(\/|$)/;
const okPath = (p) => typeof p === "string" && p.length <= 1500 && PATH_RE.test(p) && !BAD_SEGMENT.test(p);
const isDocPath = (p) => okPath(p) && p.split("/").length % 2 === 0;
const isColPath = (p) => okPath(p) && p.split("/").length % 2 === 1;
const MAX_DOC_BYTES = 1048576; // предел документа Firestore — 1 МиБ
// Документ после дозаписи (merge, update, списки): растёт понемногу, поэтому
// предел — на итог, а не только на присланный кусок.
const MAX_GROWN_BYTES = 2 * MAX_DOC_BYTES;

/** Поля, нужные только для проверки правилами: в базу не пишутся. Секрет
 *  стола с наклейки гость предъявляет, а запись о занятом счёте потом
 *  читают другие гости. */
const CHECK_ONLY = [[/^tenants\/[^/]+\/sessionClaims\/[^/]+$/, ["key"]]];
function withoutCheckOnly(p, data) {
  const hit = data && CHECK_ONLY.find(([re]) => re.test(p));
  if (!hit) return data;
  const out = { ...data };
  for (const f of hit[1]) delete out[f];
  return out;
}
const MAX_SUBS_PER_SESSION = 500;
const MAX_SESSIONS = 20000;
// Ключи пачек кассы — дольше, чем касса может работать без связи (14 дней,
// offline_lease.dart): ответ потерялся перед обрывом — повтор после него не
// спишет склад второй раз.
const COMMIT_KEY_TTL_MS = 15 * 24 * 3600 * 1000;

/** Условия запроса, которые понимает хранилище (как в Firestore). */
const OPS = new Set(["==", "!=", "<", "<=", ">", ">=", "in", "not-in", "array-contains", "array-contains-any"]);

class DataError extends Error {
  constructor(code, message, status) {
    super(message);
    this.code = code;
    this.status = status;
  }
}
const denied = (what) => new DataError("permission-denied", `Нет доступа: ${what}`, 403);

// ------------------------------------------------------------ безопасный слой

function createSecureDb({ store, rulesSource, admin, now = () => Date.now() }) {
  const rules = compile(rulesSource);

  const ctxBase = (auth) => ({
    auth,
    now: now(),
    get: (p) => store.raw(p) ?? null,
  });

  function canRead(auth, method, p, data) {
    return rules.allowed(method, p, { ...ctxBase(auth), resource: data ?? null, request: null, getAfter: (x) => store.raw(x) ?? null });
  }

  /** Документ: { path, exists, data, ver } или ошибка доступа. */
  function get(auth, p) {
    if (!isDocPath(p)) throw new DataError("invalid-argument", "Неверный путь документа", 400);
    const data = store.raw(p);
    if (!canRead(auth, "get", p, data)) throw denied(p);
    // «Документа нет» — на такой-то момент: иначе касса, у которой он ещё в
    // памяти, сочла бы ответ старым и показывала удалённое.
    if (data === undefined) return { path: p, exists: false, data: null, ver: store.clock() };
    return { path: p, exists: true, data: toWire(data), ver: store.versionOf(p) };
  }

  /** Описание запроса из сети → описание хранилища. */
  function specFrom(q) {
    if (!q || typeof q !== "object") throw new DataError("invalid-argument", "Нет запроса", 400);
    const group = q.group === true;
    if (group ? !/^[^/]+$/.test(q.col || "") : !isColPath(q.col)) throw new DataError("invalid-argument", "Неверная коллекция", 400);
    const list = (x, what) => {
      const a = Array.isArray(x) ? x : [];
      if (a.some((y) => !Array.isArray(y))) throw new DataError("invalid-argument", `Неверное условие запроса: ${what}`, 400);
      return a;
    };
    const filters = list(q.where, "where").slice(0, 30).map(([f, op, v]) => {
      if (!OPS.has(String(op))) throw new DataError("invalid-argument", "Неизвестное условие запроса", 400);
      return [String(f), String(op), fromWire(v === undefined ? null : v, admin)];
    });
    const orders = list(q.orderBy, "orderBy").slice(0, 10).map(([f, d]) => [String(f), d === "desc" ? "desc" : "asc"]);
    const cur = (c) => (c && Array.isArray(c.values) ? { values: c.values.map((v) => fromWire(v, admin)), inclusive: !!c.inclusive } : undefined);
    const limit = Number.isFinite(Number(q.limit)) && Number(q.limit) > 0 ? Math.min(Number(q.limit), 10000) : undefined;
    return { col: q.col, group, filters, orders, limit, limitToLast: q.limitToLast === true, offset: Number(q.offset) || 0, start: cur(q.start), end: cur(q.end) };
  }

  /** Запрос: документы, каждый — по правилу list (как «правила не фильтр» в Firestore: чужой документ — отказ всему запросу). */
  function queryDocs(auth, spec) {
    const paths = store.runSpec(spec);
    for (const p of paths) if (!canRead(auth, "list", p, store.raw(p))) throw denied(spec.col);
    return paths.map((p) => ({ path: p, exists: true, data: toWire(store.raw(p)), ver: store.versionOf(p) }));
  }

  /** Запрос по всем заведениям сразу («группа») приложениям не нужен — только
   *  супер-админу платформы: перебор всей базы дорогой даже для отказа. */
  function specFor(auth, q) {
    const spec = specFrom(q);
    if (spec.group && !(auth && auth.uid && store.raw(`superAdmins/${auth.uid}`))) throw denied(spec.col);
    return spec;
  }

  function query(auth, q) {
    return queryDocs(auth, specFor(auth, q));
  }

  /**
   * Пачка записей атомарно. writes: [{ op: "set"|"update"|"delete", path,
   * data, merge, exists (предусловие), ver (предусловие транзакции), opt }];
   * op "check" — только сверка ver прочитанного в транзакции документа.
   * opt у "update" — документа уже нет: пропустить эту запись, а не всю
   * пачку (чек закрывается, даже если продукт только что удалили со склада).
   */
  /** Пачка с ключом уже применялась (повтор после потерянного ответа) — где
   *  лежит её ответ. Коллекция служебная: правилами она закрыта для всех. */
  const keyPath = (auth, key) => {
    if (typeof key !== "string" || !/^[A-Za-z0-9._-]{8,80}$/.test(key)) return null;
    const uid = (auth && (auth.uid || auth.sub)) || "anon";
    return `_commitKeys/${crypto.createHash("sha256").update(`${uid}:${key}`).digest("hex").slice(0, 40)}`;
  };

  function commit(auth, writes, { key, maxDoc = MAX_GROWN_BYTES } = {}) {
    if (!Array.isArray(writes) || !writes.length) throw new DataError("invalid-argument", "Нет записей", 400);
    if (writes.length > 500) throw new DataError("invalid-argument", "Не больше 500 записей за раз", 400);
    const kp = keyPath(auth, key);
    if (kp) {
      const done = store.raw(kp);
      if (done && Array.isArray(done.results)) return done.results;
    }
    const overlay = new Map(); // path → данные после (undefined — удалён)
    const cur = (p) => (overlay.has(p) ? overlay.get(p) : store.raw(p));
    const plan = [];
    const t = now();
    for (const w of writes) {
      const p = w && w.path;
      if (!isDocPath(p)) throw new DataError("invalid-argument", "Неверный путь документа", 400);
      const before = cur(p);
      if (w.ver !== undefined && w.ver !== null && store.versionOf(p) !== Number(w.ver) && !(Number(w.ver) === 0 && store.raw(p) === undefined)) {
        throw new DataError("aborted", "Данные изменились на другом устройстве — повторите", 409);
      }
      // Транзакция: прочитанный, но не изменённый документ — только сверка версии.
      if (w.op === "check") continue;
      const opt = w.opt === true && w.op === "update";
      if (w.exists === true && before === undefined && !opt) throw new DataError("not-found", `Нет документа ${p}`, 404);
      if (w.exists === false && before !== undefined) throw new DataError("already-exists", `Документ уже есть: ${p}`, 409);
      let after;
      let method;
      if (w.op === "delete") {
        after = undefined;
        method = "delete";
      } else if (w.op === "set" || w.op === "update") {
        if (!w.data || typeof w.data !== "object" || Array.isArray(w.data)) throw new DataError("invalid-argument", "Данные документа — объект", 400);
        if (tooDeep(w.data)) throw new DataError("invalid-argument", "Слишком глубокая вложенность данных", 400);
        if (JSON.stringify(w.data).length > MAX_DOC_BYTES) throw new DataError("invalid-argument", "Документ больше 1 МБ", 400);
        if (w.op === "update" && Object.keys(w.data).some((k) => k.split(".").includes("__proto__"))) {
          throw new DataError("invalid-argument", "Недопустимое имя поля", 400);
        }
        const data = fromWire(w.data, admin);
        if (w.op === "update" && before === undefined) {
          // Как Firestore: сначала правила (не выдаём, есть ли документ), потом «нет документа».
          after = resolveServerTs(store.computeNext({}, data, { update: true }), t, admin);
          method = "update";
          plan.push({ w, p, before, after, method, data, missing: true, opt });
          if (!opt) overlay.set(p, after);
          continue;
        }
        after = resolveServerTs(store.computeNext(before, data, { merge: w.op === "set" && !!w.merge, update: w.op === "update" }), t, admin);
        method = before === undefined ? "create" : "update";
        if (before !== undefined && (w.merge || w.op === "update") && JSON.stringify(after).length > maxDoc) {
          throw new DataError("invalid-argument", "Документ стал слишком большим", 400);
        }
      } else throw new DataError("invalid-argument", `Неизвестная запись ${w.op}`, 400);
      plan.push({ w, p, before, after, method, data: w.op === "delete" ? null : fromWire(w.data, admin) });
      overlay.set(p, after);
    }
    for (const x of plan) {
      const ok = rules.allowed(x.method, x.p, {
        auth, now: t, resource: x.before ?? null, request: x.after ?? null,
        get: (q) => store.raw(q) ?? null,
        getAfter: (q) => (overlay.has(q) ? overlay.get(q) ?? null : store.raw(q) ?? null),
      });
      if (!ok) throw denied(x.p);
    }
    if (plan.some((x) => bookingClash(store, auth, x.p, x.before, x.after))) {
      throw new DataError("table-busy", "Этот стол только что заняли — выберите другой", 409);
    }
    const missing = plan.find((x) => x.missing && !x.opt);
    if (missing) throw new DataError("not-found", `Нет документа для обновления: ${missing.p}`, 404);
    // Все разрешены — применяем подряд (синхронно: никто не вклинится).
    for (const x of plan) {
      if (x.missing) continue;
      if (x.method === "delete") store.remove(x.p);
      else store.write(x.p, withoutCheckOnly(x.p, x.data), { merge: x.w.op === "set" && !!x.w.merge, update: x.w.op === "update" });
    }
    const results = plan.map((x) => ({ path: x.p, ver: store.versionOf(x.p), ...(x.missing ? { gone: true } : {}) }));
    // В том же синхронном шаге, что и сами записи: повтор их уже не применит.
    if (kp) store.write(kp, { results, at: t }, {});
    return results;
  }

  return { get, query, queryDocs, specFrom, specFor, commit, canRead, rules };
}

/** serverTimestamp в вычисленном «после» — сейчас (для проверки правил). */
function resolveServerTs(v, t, admin) {
  if (v === null || typeof v !== "object") return v;
  if (v.__serverTs === true) return admin.firestore.Timestamp.fromMillis(t);
  if (Array.isArray(v)) return v.map((x) => resolveServerTs(x, t, admin));
  if (typeof v.toMillis === "function") return v;
  const out = {};
  for (const [k, x] of Object.entries(v)) out[k] = resolveServerTs(x, t, admin);
  return out;
}

// ------------------------------------------------------------ HTTP и SSE

// Щит сервера (shield.js): учёт прочитанного и лимит новых подключений с
// адреса. По умолчанию — ничего не ограничивает.
const NO_GUARD = {
  onRead: () => false, readThrottled: () => false, newSession: () => false,
  costly: () => false, onCost: () => {}, // процессор: учёт и потолок (usage-limits.js)
  maxDoc: () => undefined, maxSubs: () => MAX_SUBS_PER_SESSION, maxSessions: () => 0, oneSeat: () => false, // 0 — без предела на человека
};
// Клиент открыл поток и не читает его — изменения копятся в памяти сервера.
// Больше этого — поток закрываем: живой клиент подключится заново.
const MAX_STREAM_BACKLOG = 16 * 1048576;

function createDataApi({ store, secure, verifyAuth, parseJsonBody, sendJson, HttpError, now = () => Date.now(), guard = NO_GUARD }) {
  const sessions = new Map(); // sid → { auth, subs: Map(id → sub), res, expiresAt, queue }
  const g = { ...NO_GUARD, ...guard };
  const uidOfAuth = (a) => (a ? a.uid : "");
  const throttled = (res, auth, req) => {
    if (!g.readThrottled(uidOfAuth(auth)) && !g.costly(req, uidOfAuth(auth))) return false;
    sendJson(res, 429, { error: "Слишком много данных подряд — подождите несколько минут", code: "resource-exhausted" });
    return true;
  };

  // Без входа (экран входа, витрина) — как в Firestore: request.auth == null.
  async function authOf(req) {
    if (!String(req.headers["authorization"] || "").replace(/^Bearer\s*/i, "").trim()) return null;
    const decoded = await verifyAuth(req);
    return { uid: decoded.uid, token: decoded, expiresAt: (Number(decoded.exp) || 0) * 1000 };
  }

  const uidOf = (a) => (a ? a.uid : "");
  /** Сколько процессора занял запрос — в счёт того, кто спросил. */
  const timed = (req, auth) => {
    const t0 = performance.now();
    return () => g.onCost(req, uidOfAuth(auth), performance.now() - t0);
  };

  const fail = (res, e) => {
    if (e instanceof DataError) return sendJson(res, e.status, { error: e.message, code: e.code });
    throw e;
  };

  async function handleGet(req, res) {
    const auth = await authOf(req);
    const body = await parseJsonBody(req);
    const paths = Array.isArray(body.paths) ? body.paths.slice(0, 500) : [];
    if (throttled(res, auth, req)) return;
    const done = timed(req, auth);
    try {
      const docs = paths.map((p) => secure.get(auth, p));
      g.onRead(uidOfAuth(auth), docs.filter((d) => d.exists).length);
      sendJson(res, 200, { docs });
    } catch (e) { fail(res, e); } finally { done(); }
  }

  async function handleQuery(req, res) {
    const auth = await authOf(req);
    const body = await parseJsonBody(req);
    if (throttled(res, auth, req)) return;
    const done = timed(req, auth);
    try {
      const docs = secure.query(auth, body.query);
      g.onRead(uidOfAuth(auth), docs.length);
      sendJson(res, 200, { docs });
    } catch (e) { fail(res, e); } finally { done(); }
  }

  async function handleCommit(req, res) {
    const auth = await authOf(req);
    const body = await parseJsonBody(req);
    if (!Array.isArray(body.writes)) return sendJson(res, 400, { error: "Нет списка записей", code: "invalid-argument" });
    // Слишком глубокая вложенность — отказ сразу (и без карантина: это не чек).
    if (tooDeep(body.writes, MAX_DEPTH + 4)) return sendJson(res, 400, { error: "Слишком глубокая вложенность данных", code: "invalid-argument" });
    // Заведение не оплачено или устройство сверх тарифа — записи не
    // принимаются (касса показывает это и сама, но старую версию или
    // изменённый клиент держит только сервер).
    const deny = g.canWrite ? await g.canWrite(auth, body.writes, req) : null;
    if (deny) return sendJson(res, deny.status || 402, { error: deny.error, code: deny.code || "subscription-blocked" });
    try {
      const results = secure.commit(auth, body.writes, { key: body.key, maxDoc: g.maxDoc(auth, body.writes) });
      // Касса по этому ответу убирает чек из своей очереди — поэтому сначала
      // на диск. Диск не принял (кончилось место) — касса повторит с тем же
      // ключом пачки, второй раз записи не применятся.
      if (store.persistent) {
        try { store.flushSync(); } catch (e) {
          console.error(`data-server: запись на диск: ${e.message || e}`);
          return sendJson(res, 503, { error: "Сервер не смог записать данные на диск — касса повторит сама", code: "unavailable" });
        }
      }
      sendJson(res, 200, { results });
    } catch (e) {
      // Касса такую пачку больше не повторит (кроме конфликта транзакции —
      // её она переделает сама): сохраняем, чтобы не потерять чеки.
      const code = e && e.code;
      if (g.onRejected && code !== "aborted" && code !== "unauthenticated") {
        try { g.onRejected(auth, body.writes, e, body.key); } catch (_) { /* карантин — не повод ронять ответ */ }
      }
      fail(res, e);
    }
  }

  // ---- подписки: POST /db/session — сессия; GET /db/listen?sid= — поток; POST /db/listen — добавить/убрать.

  /** Сеансов у одного гостя не больше отведённого: лишний — самый старый
   *  (сначала без потока) — закрывается, новый открывается. */
  function makeRoom(auth) {
    const max = auth ? Number(g.maxSessions(auth)) || 0 : 0;
    if (!max) return;
    const mine = [...sessions.values()].filter((x) => uidOf(x.auth) === auth.uid)
      .sort((a, b) => (a.res ? 1 : 0) - (b.res ? 1 : 0) || a.lastSeen - b.lastSeen);
    for (const old of mine.slice(0, Math.max(0, mine.length - max + 1))) {
      sessions.delete(old.sid);
      if (old.res) { try { old.res.end(); } catch (_) { /* уже закрыт */ } }
    }
  }

  /** Веб-касса: один вход — один телефон. Открыли на втором — прежний
   *  узнаёт об этом и больше сам не подключается. */
  function takeSeat(auth) {
    if (!auth || !g.oneSeat(auth)) return;
    for (const old of [...sessions.values()].filter((x) => uidOf(x.auth) === auth.uid)) {
      sessions.delete(old.sid);
      if (old.res) { send(old, { replaced: true }); try { old.res.end(); } catch (_) { /* уже закрыт */ } }
    }
  }

  async function handleSession(req, res) {
    const auth = await authOf(req);
    const body = await parseJsonBody(req);
    let sid = typeof body.sid === "string" ? body.sid : "";
    let s = sid && sessions.get(sid);
    if (s && uidOf(s.auth) !== uidOf(auth)) s = null;
    if (!s) {
      if (sessions.size >= MAX_SESSIONS) return sendJson(res, 503, { error: "Сервер перегружен — попробуйте через минуту", code: "resource-exhausted" });
      if (g.newSession(req)) return sendJson(res, 429, { error: "Слишком много подключений с этого адреса — подождите несколько минут", code: "resource-exhausted" });
      takeSeat(auth);
      makeRoom(auth);
      sid = crypto.randomBytes(18).toString("hex");
      s = { sid, auth, subs: new Map(), res: null, lastSeen: now() };
      sessions.set(sid, s);
    } else s.auth = auth; // свежий токен — продление
    sendJson(res, 200, { sid, expiresAt: auth ? auth.expiresAt : null });
  }

  function send(s, event) {
    if (!s.res) {
      // Потока нет — изменение не дошло: при подключении подписку пересчитаем.
      const sub = event && s.subs.get(String(event.sub));
      if (sub) sub.missed = true;
      return;
    }
    try {
      s.res.write(`data: ${JSON.stringify(event)}\n\n`);
      if (s.res.backlog() > MAX_STREAM_BACKLOG) { const slow = s.res; s.res = null; slow.end(); slow.kill(); }
    } catch (_) { s.res = null; }
  }

  /** Проверить подписку и отправить изменения с прошлого раза (out —
   *  собрать события в ответ запроса вместо потока). */
  function pump(s, sub, initial = false, out = null) {
    const emit = (ev) => (out ? out.push(ev) : send(s, ev));
    let docsNow;
    try {
      if (s.auth && s.auth.expiresAt && s.auth.expiresAt < now()) throw new DataError("unauthenticated", "Сеанс истёк — обновите вход", 401);
      if (sub.doc) docsNow = [secure.get(s.auth, sub.doc)];
      else docsNow = secure.queryDocs(s.auth, sub.spec);
    } catch (e) {
      if (!(e instanceof DataError)) console.error(`data-server: подписка: ${e && e.stack ? e.stack : e}`);
      emit({ sub: sub.id, error: e.message || String(e), code: e.code || "internal" });
      s.subs.delete(sub.id);
      return;
    }
    const adds = [];
    const seen = new Map();
    for (const d of docsNow) {
      seen.set(d.path, d.ver);
      if (!d.exists) continue;
      if (sub.seen.get(d.path) !== d.ver) adds.push(d);
    }
    const removes = [...sub.seen.keys()].filter((p) => !seen.has(p) || (sub.doc && !docsNow[0].exists && sub.seen.get(p) !== undefined));
    const order = sub.doc ? null : docsNow.map((d) => d.path);
    const orderChanged = order && order.join("\n") !== (sub.order || []).join("\n");
    const existsNow = sub.doc ? docsNow[0].exists : null;
    sub.seen = new Map([...seen].filter(([p]) => !sub.doc || docsNow[0].exists || p !== sub.doc));
    if (!initial && !adds.length && !removes.length && !orderChanged && existsNow === sub.exists) return;
    sub.order = order;
    sub.exists = existsNow;
    if (initial) g.onRead(uidOfAuth(s.auth), adds.length);
    emit({ sub: sub.id, docs: adds, removes, order: orderChanged || initial ? order : undefined, exists: existsNow, initial: initial || undefined });
  }

  /** Простой запрос (без сортировки, лимита, курсоров, не по группе): выдачу
   *  можно обновить по изменённым документам, не перебирая всю коллекцию. */
  const canDelta = (sub) => !sub.doc && Array.isArray(sub.order) && !sub.spec.group && !(sub.spec.orders || []).length
    && !sub.spec.limit && !sub.spec.offset && !sub.spec.start && !sub.spec.end
    && !(sub.spec.filters || []).some(([, op]) => ["<", "<=", ">", ">=", "!=", "not-in"].includes(op));

  /** Обновить выдачу подписки по изменённым документам — то же, что pump, но
   *  без полного перебора. Права проверяются для каждого входящего документа. */
  function pumpDelta(s, sub, changed) {
    if (s.auth && s.auth.expiresAt && s.auth.expiresAt < now()) return pump(s, sub);
    const adds = [];
    const removes = [];
    let order = sub.order;
    let orderChanged = false;
    for (const p of changed) {
      const was = sub.seen.has(p);
      if (store.matchesSpec(p, sub.spec)) {
        const data = store.raw(p);
        // Нет права — полный пересчёт: он ответит ошибкой, как запрос целиком.
        if (!secure.canRead(s.auth, "list", p, data)) return pump(s, sub);
        const ver = store.versionOf(p);
        if (sub.seen.get(p) !== ver) adds.push({ path: p, exists: true, data: toWire(data), ver });
        if (!was) { order = [...order, p]; orderChanged = true; }
        sub.seen.set(p, ver);
      } else if (was) {
        removes.push(p);
        sub.seen.delete(p);
        order = order.filter((x) => x !== p);
        orderChanged = true;
      }
    }
    if (!adds.length && !removes.length) return;
    sub.order = order;
    send(s, { sub: sub.id, docs: adds, removes, order: orderChanged ? order : undefined, exists: null });
  }

  async function handleListenOps(req, res) {
    const auth = await authOf(req);
    const body = await parseJsonBody(req);
    const s = sessions.get(String(body.sid || ""));
    if (!s || uidOf(s.auth) !== uidOf(auth)) return sendJson(res, 404, { error: "Сессия не найдена", code: "not-found" });
    s.auth = auth;
    if (throttled(res, auth, req)) return;
    const done = timed(req, auth);
    for (const id of Array.isArray(body.remove) ? body.remove : []) s.subs.delete(String(id));
    const errors = [];
    // inline — первая выдача подписок сразу в ответе, а не через поток:
    // страница не ждёт, пока откроется поток (через VPN это лишний путь
    // туда-обратно), и данные доходят, даже если поток кто-то придерживает.
    const inline = body.inline === true;
    const maxSubs = Number(g.maxSubs(auth)) || MAX_SUBS_PER_SESSION;
    const events = [];
    for (const a of (Array.isArray(body.add) ? body.add : []).filter((x) => x && typeof x === "object").slice(0, 200)) {
      try {
        if (s.subs.size >= maxSubs && !s.subs.has(String(a.id))) throw new DataError("resource-exhausted", "Слишком много подписок", 429);
        const sub = { id: String(a.id), seen: new Map(), order: null, exists: undefined };
        if (a.doc) {
          if (!isDocPath(a.doc)) throw new DataError("invalid-argument", "Неверный путь документа", 400);
          sub.doc = a.doc;
        } else sub.spec = secure.specFor(auth, a.query);
        s.subs.set(sub.id, sub);
        // Выдано в ответе, пока потока нет, — при подключении потока не повторять.
        if (inline) sub.inline = !s.res;
        pump(s, sub, true, inline ? events : null);
      } catch (e) {
        if (!(e instanceof DataError)) throw e;
        errors.push({ id: a.id, error: e.message, code: e.code });
      }
    }
    done();
    sendJson(res, 200, inline ? { ok: true, errors, events } : { ok: true, errors });
  }

  async function handleListen(req, res) {
    const q = new URL(`http://x${req.url}`).searchParams;
    const s = sessions.get(String(q.get("sid") || ""));
    if (!s) {
      res.writeHead(404, { "Content-Type": "application/json; charset=utf-8", "Access-Control-Allow-Origin": "*" });
      return res.end(JSON.stringify({ error: "Сессия не найдена", code: "not-found" }));
    }
    if (s.res) { try { s.res.end(); } catch (_) {} }
    // Поток сжимаем: первая выдача подписок — это всё меню и заказы, через
    // VPN и мобильную сеть несжатые сотни килобайт идут секундами. Каждое
    // событие выталкивается сразу (Z_SYNC_FLUSH), задержки не добавляется.
    const gz = /\bgzip\b/.test(String(req.headers["accept-encoding"] || "")) ? zlib.createGzip({ level: 5 }) : null;
    res.writeHead(200, {
      "Content-Type": "text/event-stream; charset=utf-8",
      "Cache-Control": "no-cache, no-transform",
      Connection: "keep-alive",
      "X-Accel-Buffering": "no",
      "Access-Control-Allow-Origin": "*",
      ...(gz ? { "Content-Encoding": "gzip", Vary: "Accept-Encoding" } : {}),
    });
    if (gz) { gz.on("error", () => {}); gz.pipe(res); }
    const out = {
      write: gz ? (t) => { gz.write(t); gz.flush(zlib.constants.Z_SYNC_FLUSH); } : (t) => res.write(t),
      end: () => (gz || res).end(),
      backlog: () => (gz ? gz.writableLength + gz.readableLength : 0) + res.writableLength,
      kill: () => { try { res.destroy(); } catch (_) { /* уже закрыт */ } },
    };
    out.write(`: ok\n\n`);
    s.res = out;
    s.lastSeen = now();
    // Переподключение: подписки на месте — отправим всё заново (клиент сверит).
    // Выданное в ответе подписки и не менявшееся с тех пор не повторяем.
    for (const sub of s.subs.values()) {
      const fresh = sub.inline && !sub.missed;
      sub.inline = false;
      sub.missed = false;
      if (fresh) continue;
      sub.seen = new Map(); sub.order = null; sub.exists = undefined; pump(s, sub, true);
    }
    const ping = setInterval(() => { try { out.write(`: ping\n\n`); } catch (_) {} }, 20000);
    req.on("close", () => {
      clearInterval(ping);
      if (gz) gz.destroy();
      if (s.res === out) { s.res = null; s.lastSeen = now(); }
    });
  }

  // Изменения хранилища → затронутые подписки всех сессий.
  store.onChange((paths) => {
    const cols = new Set(paths.map((p) => p.slice(0, p.lastIndexOf("/"))));
    const groups = new Set([...cols].map((c) => c.slice(c.lastIndexOf("/") + 1)));
    const pathSet = new Set(paths);
    // Права человека зависят от его записи участника (<заведение>_<вход>) —
    // её правка пересчитывает все его подписки: могли что-то открыть или
    // закрыть. Чужие записи участников правил для него не меняют.
    const members = paths.filter((p) => /^(tenantMembers|chainMembers|superAdmins)\//.test(p));
    const rulesFor = (uid) => !!uid && members.some((p) => p.endsWith(`_${uid}`) || p.endsWith(`/${uid}`));
    // Подходит ли изменённый документ запросу — один раз на запрос, а не на каждую кассу.
    const fits = new Map();
    const touches = (sub) => {
      const key = sub.specKey || (sub.specKey = JSON.stringify(sub.spec));
      let r = fits.get(key);
      if (r === undefined) { r = paths.some((p) => store.matchesSpec(p, sub.spec)); fits.set(key, r); }
      return r;
    };
    for (const s of sessions.values()) {
      if (!s.res) continue;
      const mine = members.length > 0 && rulesFor(uidOf(s.auth));
      for (const sub of [...s.subs.values()]) {
        if (mine) { pump(s, sub); continue; }
        if (sub.doc) { if (pathSet.has(sub.doc)) pump(s, sub); continue; }
        const colHit = sub.spec.group ? groups.has(sub.spec.col) : cols.has(sub.spec.col);
        if (!colHit) continue;
        // Документ был в выдаче (мог измениться или уйти) или подходит под
        // условия (может войти) — пересчитываем; иначе выдача та же.
        if (!(paths.some((p) => sub.seen && sub.seen.has(p)) || touches(sub))) continue;
        if (canDelta(sub)) pumpDelta(s, sub, paths);
        else pump(s, sub);
      }
    }
  });

  // Брошенные сессии (касса выключена) — через 10 минут без потока.
  // Старые ключи пачек — раз в час.
  let lastKeySweep = 0;
  const sweep = setInterval(() => {
    for (const [sid, s] of sessions) if (!s.res && now() - s.lastSeen > 10 * 60 * 1000) sessions.delete(sid);
    if (now() - lastKeySweep > 60 * 60 * 1000) {
      lastKeySweep = now();
      const old = now() - COMMIT_KEY_TTL_MS;
      for (const p of store.runSpec({ col: "_commitKeys", filters: [] })) {
        const d = store.raw(p);
        if (!d || !(Number(d.at) > old)) store.remove(p);
      }
    }
  }, 60 * 1000);
  if (sweep.unref) sweep.unref();

  return {
    routes: {
      "/db/get": handleGet,
      "/db/query": handleQuery,
      "/db/commit": handleCommit,
      "/db/session": handleSession,
      "/db/listen": handleListenOps,
    },
    handleListen,
    sessions,
    /** Остановка сервера: закрыть потоки (SSE) — иначе они держат его до таймаута. */
    closeStreams() {
      for (const s of sessions.values()) {
        if (!s.res) continue;
        try { s.res.end(); } catch (_) { /* уже закрыт */ }
        s.res = null;
      }
    },
  };
}

module.exports = { createDataStore, createSqlitePersist, createSecureDb, createDataApi, fromWire, toWire, DataError };
