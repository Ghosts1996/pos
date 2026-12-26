"use strict";
// Обмен с 1С по сети (стандартный интерфейс OData) — продажи за день прямо
// в базу 1С заведения, без файлов.
//
// Кабинет · «Бухгалтерия» → «Для бухгалтера» → «1С по сети»: адрес опубликованной
// базы (https), логин и пароль пользователя 1С (пароль шифруется ключом
// сервера), «Проверить связь» → сервер читает $metadata базы, находит
// документ «Отчёт о розничных продажах», справочники организаций, складов и
// номенклатуры, и показывает организации и склады для выбора.
//
// За каждый день с продажами — один документ Document_ОтчетОРозничныхПродажах
// (Организация, Склад, Товары: номенклатура, количество, цена, сумма, ставка
// НДС; услуги — в «Услуги», если такая таблица есть в базе). Номенклатура
// ищется по наименованию; новые позиции (по настройке) создаются в папке
// «Из ZalPOS». Документ не проводится — бухгалтер проверяет счета учёта и
// проводит сам; по настройке сервер просит 1С провести документ сразу.
// Повторная отправка того же дня обновляет тот же документ (если его ещё не
// провели в 1С), дублей нет. Сам — раз в час после 7:00 по времени
// заведения за вчера, по настройке «Отправлять сам».
//
// Поля конфигураций 1С отличаются — отправляем только те, что есть в
// $metadata этой базы. Учебные, «без оплаты» и возвращённые чеки не входят,
// персональных данных гостей нет (те же цифры, что листы «1С» для бухгалтера).
// Сеть: только внешний адрес https, соединение на проверенный IP (как у вебхуков).

const { checkUrl } = require("./webhooks");
const { safeRequest } = require("./net-guard");
const { accountingJson, venueTz, localParts } = require("./accounting-mail");
const { midnightIn } = require("./open-api");

const DAY = 86400000;
const CATCH_UP_DAYS = 7; // за сколько прошлых дней досылаем пропущенное
const TIMEOUT_MS = 30000;
const MAX_BODY = 40 * 1024 * 1024; // $metadata большой базы — до десятков МБ
const DOC = "Document_ОтчетОРозничныхПродажах";
const FOLDER = "Из ZalPOS";
const VAT_ENUM = { "22%": "НДС22", "20%": "НДС20", "10%": "НДС10", "7%": "НДС7", "5%": "НДС5", "0%": "НДС0", "Без НДС": "БезНДС" };
const VAT_RATE = { "22%": 22, "20%": 20, "10%": 10, "7%": 7, "5%": 5 };
const GUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const r2 = (x) => Math.round((Number(x) || 0) * 100) / 100;
const addDays = (ymd, n) => {
  const [y, m, d] = ymd.split("-").map(Number);
  return new Date(Date.UTC(y, m - 1, d + n)).toISOString().slice(0, 10);
};

/** Адрес публикации → корень OData: …/odata/standard.odata */
function odataRoot(raw, { allowHttp = false } = {}) {
  const u = checkUrl(raw, { allowHttp });
  if (typeof u === "string") return u;
  let p = u.pathname.replace(/\/+$/, "");
  const i = p.toLowerCase().indexOf("/odata/standard.odata");
  p = i >= 0 ? p.slice(0, i) : p.replace(/\/(ru_RU|en_US)$/i, "");
  u.pathname = `${p}/odata/standard.odata`;
  u.search = "";
  u.hash = "";
  return u;
}

const q = (s) => `'${String(s).replace(/'/g, "''")}'`;
const enc = (s) => encodeURIComponent(s).replace(/'/g, "%27");

/**
 * Что есть в базе: по тексту $metadata — свойства документа, его таблиц и
 * справочника номенклатуры. Разбор грубый (регулярками), но только по
 * нужным EntityType, большой файл не держим в объектах.
 */
function readSchema(xml) {
  const typeProps = (name) => {
    const re = new RegExp(`<EntityType\\s+Name="${name}"[^>]*>([\\s\\S]*?)</EntityType>`);
    const m = re.exec(xml);
    if (!m) return null;
    const out = {};
    for (const p of m[1].matchAll(/<Property\s+Name="([^"]+)"\s+Type="([^"]+)"/g)) out[p[1]] = p[2];
    return out;
  };
  const doc = typeProps(DOC);
  const rows = typeProps(`${DOC}_Товары`);
  const services = typeProps(`${DOC}_Услуги`);
  const nom = typeProps("Catalog_Номенклатура");
  const has = (n) => new RegExp(`<EntitySet\\s+Name="${n}"`).test(xml);
  return {
    doc: !!doc && !!rows,
    docFields: doc ? Object.keys(doc) : [],
    rowFields: rows ? Object.keys(rows) : [],
    serviceFields: services ? Object.keys(services) : [],
    vat: rows ? (rows["СтавкаНДС"] === "Edm.String" ? "enum" : rows["СтавкаНДС_Key"] ? "ref" : "") : "",
    nomFields: nom ? Object.keys(nom) : [],
    orgs: has("Catalog_Организации"),
    stores: has("Catalog_Склады"),
    nomenclature: !!nom,
  };
}

/** Строки документа за день: товары и услуги, только поля, что есть в базе. */
function docRows(lines, refs, schema) {
  const make = (fields, list) => list.map((l, i) => {
    const row = { LineNumber: String(i + 1), Номенклатура_Key: refs[l.name], Количество: r2(l.qty), Цена: r2(l.price), Сумма: r2(l.sum) };
    if (schema.vat === "enum" && VAT_ENUM[l.vat]) row["СтавкаНДС"] = VAT_ENUM[l.vat];
    if (VAT_RATE[l.vat] && fields.includes("СуммаНДС")) row["СуммаНДС"] = r2((l.sum * VAT_RATE[l.vat]) / (100 + VAT_RATE[l.vat]));
    if (VAT_ENUM[l.vat] === "БезНДС" && fields.includes("СуммаНДС")) row["СуммаНДС"] = 0;
    for (const k of Object.keys(row)) if (k !== "LineNumber" && !fields.includes(k)) delete row[k];
    return row;
  });
  const withRef = lines.filter((l) => refs[l.name]);
  const svcTable = schema.serviceFields.length > 0;
  const goods = withRef.filter((l) => !(svcTable && l.kind === "service"));
  const services = svcTable ? withRef.filter((l) => l.kind === "service") : [];
  const out = { Товары: make(schema.rowFields, goods) };
  if (services.length) out["Услуги"] = make(schema.serviceFields, services);
  return out;
}

function createOnec(deps) {
  const {
    db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, encrypt, decrypt,
    now = () => Date.now(), allowHttp = process.env.ONEC_ALLOW_HTTP === "1", allowPrivate = process.env.ONEC_ALLOW_PRIVATE === "1",
  } = deps;
  const settingsRef = (tid) => db().collection("onec").doc(tid);
  const stateRef = (tid) => db().collection("onecState").doc(tid);

  async function config(tid) {
    const d = (await settingsRef(tid).get()).data();
    if (!d || !d.url) return null;
    let password = "";
    try { password = d.passwordEnc ? decrypt(d.passwordEnc) : ""; } catch (_) { password = ""; }
    return { ...d, password };
  }

  /** Запрос к 1С: только внешний адрес, соединение на проверенный IP. */
  async function call(cfg, method, path, body) {
    const root = odataRoot(cfg.url, { allowHttp });
    if (typeof root === "string") throw new HttpError(400, root);
    const auth = Buffer.from(`${cfg.login || ""}:${cfg.password || ""}`, "utf8").toString("base64");
    let r;
    try {
      r = await safeRequest(`${root.href}/${path}`, {
        method, allowPrivate, timeoutMs: TIMEOUT_MS, maxBody: MAX_BODY,
        body: body === undefined ? null : JSON.stringify(body),
        headers: {
          Authorization: `Basic ${auth}`, Accept: "application/json", "User-Agent": "ZalPOS-1C/1",
          ...(body === undefined ? {} : { "Content-Type": "application/json; charset=utf-8" }),
        },
      });
    } catch (e) {
      if (e.tooBig) throw new HttpError(502, "1С прислала слишком большой ответ");
      if (e.timeout) throw new HttpError(502, "1С не ответила за 30 секунд");
      if (/внутреннюю сеть|не найден|ENOTFOUND|EAI_AGAIN/.test(e.message)) throw new HttpError(400, `Адрес базы 1С не подходит: ${e.message}`);
      throw new HttpError(502, "Нет связи с базой 1С — проверьте адрес и что база опубликована");
    }
    const text = r.body.toString("utf8");
    if (r.status === 401) throw new HttpError(400, "1С не приняла логин или пароль — проверьте пользователя 1С");
    if (r.status === 403) throw new HttpError(400, "У пользователя 1С нет прав или объект не включён в «Состав стандартного интерфейса OData»");
    if (r.status === 404) throw new HttpError(400, "По этому адресу нет OData 1С — проверьте адрес публикации базы");
    if (r.status >= 400) {
      let msg = "";
      try { const j = JSON.parse(text); msg = (j["odata.error"] && j["odata.error"].message && j["odata.error"].message.value) || ""; } catch (_) { msg = text.replace(/<[^<>]+>/g, " ").trim(); }
      throw new HttpError(502, `1С ответила ошибкой ${r.status}${msg ? `: ${String(msg).slice(0, 200)}` : ""}`);
    }
    return text;
  }
  const json = async (cfg, method, path, body) => {
    const t = await call(cfg, method, path, body);
    try { return t ? JSON.parse(t) : {}; } catch (_) { throw new HttpError(502, "1С ответила не в формате OData — проверьте адрес"); }
  };
  const list = async (cfg, set, filter = "DeletionMark eq false") =>
    ((await json(cfg, "GET", `${set}?$format=json&$select=Ref_Key,Description&$filter=${enc(filter)}&$top=200`)).value || [])
      .map((x) => ({ id: String(x.Ref_Key || ""), name: String(x.Description || "").slice(0, 120) })).filter((x) => GUID_RE.test(x.id));

  /** Проверка связи: схема базы, организации и склады. */
  async function probe(cfg) {
    const xml = await call(cfg, "GET", "$metadata");
    if (!/<edmx:Edmx|<Edmx/.test(xml)) throw new HttpError(400, "По этому адресу нет OData 1С — проверьте адрес публикации базы");
    const schema = readSchema(xml);
    if (!schema.doc) throw new HttpError(400, "В базе не включён документ «Отчёт о розничных продажах» в стандартный интерфейс OData — попросите программиста 1С включить его, справочники «Номенклатура», «Организации» и «Склады»");
    if (!schema.nomenclature) throw new HttpError(400, "В стандартный интерфейс OData не включён справочник «Номенклатура»");
    const [orgs, stores] = await Promise.all([schema.orgs ? list(cfg, "Catalog_Организации") : [], schema.stores ? list(cfg, "Catalog_Склады", "DeletionMark eq false and IsFolder eq false") : []]);
    return { schema, orgs, stores };
  }

  /** Ссылки номенклатуры по наименованиям: из памяти, поиском, по настройке — создаём. */
  async function nomenclatureRefs(tid, cfg, lines, schema, st) {
    const known = { ...(st.items || {}) };
    const want = [...new Set(lines.map((l) => l.name))].filter((n) => !known[n]);
    for (let i = 0; i < want.length; i += 15) {
      const part = want.slice(i, i + 15);
      const filter = `DeletionMark eq false and (${part.map((n) => `Description eq ${q(n)}`).join(" or ")})`;
      const found = (await json(cfg, "GET", `Catalog_Номенклатура?$format=json&$select=Ref_Key,Description,IsFolder&$filter=${enc(filter)}`)).value || [];
      for (const x of found) if (!x.IsFolder && GUID_RE.test(String(x.Ref_Key)) && !known[x.Description]) known[x.Description] = String(x.Ref_Key);
    }
    const missing = want.filter((n) => !known[n]);
    if (missing.length && cfg.createItems !== false) {
      let parent = st.folder || "";
      if (!parent && schema.nomFields.includes("IsFolder")) {
        const f = (await json(cfg, "GET", `Catalog_Номенклатура?$format=json&$select=Ref_Key&$filter=${enc(`IsFolder eq true and DeletionMark eq false and Description eq ${q(FOLDER)}`)}`)).value || [];
        parent = f[0] ? String(f[0].Ref_Key) : String((await json(cfg, "POST", "Catalog_Номенклатура?$format=json", { Description: FOLDER, IsFolder: true })).Ref_Key || "");
        if (!GUID_RE.test(parent)) parent = "";
      }
      for (const name of missing.slice(0, 200)) {
        const line = lines.find((l) => l.name === name) || {};
        const body = { Description: name.slice(0, 100) };
        if (schema.nomFields.includes("НаименованиеПолное")) body["НаименованиеПолное"] = name;
        if (schema.nomFields.includes("Услуга")) body["Услуга"] = line.kind === "service";
        if (parent && schema.nomFields.includes("Parent_Key")) body.Parent_Key = parent;
        const made = await json(cfg, "POST", "Catalog_Номенклатура?$format=json", body);
        if (GUID_RE.test(String(made.Ref_Key))) known[name] = String(made.Ref_Key);
      }
      st.folder = parent;
    }
    const keep = Object.entries(known).slice(-5000);
    st.items = Object.fromEntries(keep);
    return known;
  }

  /** Отправить один день («ГГГГ-ММ-ДД» по поясу заведения). */
  async function sendDay(tid, day, { manual = false } = {}) {
    const cfg = await config(tid);
    if (!cfg) throw new HttpError(400, "1С не подключена");
    if (!cfg.orgId) throw new HttpError(400, "Выберите организацию 1С и сохраните настройки");
    const tz = await venueTz(db, tid);
    const from = midnightIn(tz, day);
    const to = midnightIn(tz, addDays(day, 1));
    if (!Number.isFinite(from) || !Number.isFinite(to)) throw new HttpError(400, "Нет такого дня");
    // Основа учёта: «fiscal» — в 1С только чеки, пробитые на кассе (как в ОФД).
    const data = await accountingJson(db, admin, tid, from, to, tz, cfg.basis === "fiscal" ? "fiscal" : "all");
    const lines = data.retail;
    const ref = stateRef(tid);
    const st = (await ref.get()).data() || {};
    const days = st.days && typeof st.days === "object" ? st.days : {};
    if (!lines.length) {
      if (!manual) { days[day] = { empty: true, at: now() }; await ref.set({ days: trimDays(days) }, { merge: true }); }
      return { day, empty: true };
    }
    const schema = cfg.schema || (await probe(cfg)).schema;
    const refs = await nomenclatureRefs(tid, cfg, lines, schema, st);
    const skipped = [...new Set(lines.filter((l) => !refs[l.name]).map((l) => l.name))];
    const total = r2(lines.reduce((s, l) => s + l.sum, 0));
    const body = {
      Date: `${day}T23:59:00`,
      Организация_Key: cfg.orgId,
      ...(cfg.storeId ? { Склад_Key: cfg.storeId } : {}),
      Комментарий: `ZalPOS: продажи за ${day.split("-").reverse().join(".")}, ${lines.length} поз., ${total} ₽${skipped.length ? `; без номенклатуры: ${skipped.slice(0, 5).join(", ")}` : ""}`.slice(0, 1000),
      ...docRows(lines, refs, schema),
    };
    for (const k of Object.keys(body)) if (!["Товары", "Услуги"].includes(k) && !schema.docFields.includes(k)) delete body[k];
    const prev = days[day] && GUID_RE.test(String(days[day].ref || "")) ? String(days[day].ref) : "";
    let docRef = prev;
    if (prev) {
      const cur = await json(cfg, "GET", `${DOC}(guid'${prev}')?$format=json&$select=Ref_Key,Posted,DeletionMark`).catch((e) => (/404|нет OData/.test(e.message) ? null : Promise.reject(e)));
      if (cur && cur.Posted === true) {
        throw new HttpError(409, `Документ за ${day.split("-").reverse().join(".")} уже проведён в 1С — изменения не отправлены. Чтобы обновить, отмените проведение в 1С и отправьте снова.`);
      }
      if (cur && cur.DeletionMark !== true) {
        await call(cfg, "PATCH", `${DOC}(guid'${prev}')?$format=json`, body);
      } else {
        docRef = "";
      }
    }
    if (!docRef) {
      const made = await json(cfg, "POST", `${DOC}?$format=json`, body);
      docRef = String(made.Ref_Key || "");
      if (!GUID_RE.test(docRef)) throw new HttpError(502, "1С не вернула ссылку на документ");
    }
    let posted = false;
    let postError = "";
    if (cfg.post === true) {
      try { await call(cfg, "POST", `${DOC}(guid'${docRef}')/Post()`); posted = true; } catch (e) { postError = e.message; }
    }
    days[day] = { ref: docRef, at: now(), total, lines: lines.length, skipped: skipped.length, posted, ...(postError ? { postError: postError.slice(0, 200) } : {}) };
    await ref.set({ days: trimDays(days), items: st.items || {}, folder: st.folder || "", lastAt: now(), lastError: "" }, { merge: true });
    return { day, ref: docRef, total, lines: lines.length, skipped, posted, postError, updated: !!prev && docRef === prev };
  }

  function trimDays(days) {
    return Object.fromEntries(Object.entries(days).sort((a, b) => b[0].localeCompare(a[0])).slice(0, 60));
  }

  /**
   * Раз в час после 7:00 по поясу заведения: вчерашний день — один раз — и
   * пропущенные за неделю (база 1С была недоступна). Дни до первой отправки не
   * трогаем: их бухгалтер мог внести сам.
   */
  async function runAll() {
    const snap = await db().collection("onec").where("auto", "==", true).get();
    let n = 0;
    for (const d of snap.docs) {
      const tid = d.id;
      let failDay = "";
      let firstDay = ""; // отправок ещё не было: запоминаем, с какого дня досылать
      try {
        const t = (await db().collection("tenants").doc(tid).get()).data() || {};
        if (!["active", "trial"].includes(t.status)) continue;
        const tz = await venueTz(db, tid, t);
        const p = localParts(now(), tz);
        if (p.hour < 7) continue;
        const st = (await stateRef(tid).get()).data() || {};
        const known = Object.keys(st.days || {}).sort()[0] || "";
        const since = st.since || known;
        // Сбой был недавно — база, скорее всего, ещё лежит: не стучим каждый час.
        if (st.failAt && now() - st.failAt < 6 * 3600e3) continue;
        // Сначала вчерашний, потом пропущенные: один «трудный» старый день не держит новые.
        for (let back = 1; back <= CATCH_UP_DAYS; back++) {
          const day = addDays(p.ymd, -back);
          if (back > 1 && !(since && day > since)) continue;
          const done = (st.days || {})[day];
          if (done && (done.ref || done.empty)) continue;
          failDay = day;
          if (!since) firstDay = addDays(day, -1);
          await sendDay(tid, day);
          n++;
        }
        if (st.failAt) await stateRef(tid).set({ failAt: 0, failDay: "", lastError: "" }, { merge: true });
      } catch (e) {
        await stateRef(tid).set({ lastError: String(e.message || e).slice(0, 300), failAt: now(), failDay: failDay || "", ...(firstDay ? { since: firstDay } : {}) }, { merge: true }).catch(() => {});
        console.error(`1С ${tid}:`, e.message || e);
      }
    }
    return n;
  }

  async function statusOf(tid) {
    const d = (await settingsRef(tid).get()).data() || null;
    const st = (await stateRef(tid).get()).data() || {};
    const days = Object.entries(st.days || {}).sort((a, b) => b[0].localeCompare(a[0])).slice(0, 10)
      .map(([day, x]) => ({ day, empty: !!x.empty, total: x.total || 0, lines: x.lines || 0, skipped: x.skipped || 0, posted: !!x.posted, postError: x.postError || "", at: x.at || 0 }));
    if (!d || !d.url) return { connected: false, days };
    return {
      connected: true, url: d.url, login: d.login || "", orgId: d.orgId || "", orgName: d.orgName || "", storeId: d.storeId || "", storeName: d.storeName || "",
      orgs: d.orgs || [], stores: d.stores || [], auto: d.auto === true, post: d.post === true, createItems: d.createItems !== false,
      basis: d.basis === "fiscal" ? "fiscal" : "all",
      vat: (d.schema && d.schema.vat) || "", services: !!(d.schema && d.schema.serviceFields && d.schema.serviceFields.length),
      lastError: st.lastError || "", lastAt: st.lastAt || 0, days,
    };
  }

  /** POST /onec {tenantId, action: status|connect|settings|send|disconnect, …} — владелец и администратор. */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "accountant"]);
    const action = String(body.action || "status");
    if (action === "connect") {
      const root = odataRoot(body.url, { allowHttp });
      if (typeof root === "string") throw new HttpError(400, root);
      const login = String(body.login || "").trim().slice(0, 100);
      if (!login) throw new HttpError(400, "Впишите пользователя 1С");
      const old = await config(tid);
      const password = typeof body.password === "string" && body.password ? body.password.slice(0, 200) : old && old.url === root.href ? old.password : "";
      const cfg = { url: root.href, login, password };
      const { schema, orgs, stores } = await probe(cfg);
      const pick = (listOf, id) => listOf.find((x) => x.id === id) || (listOf.length === 1 ? listOf[0] : null);
      const org = pick(orgs, old && old.orgId);
      const store = pick(stores, old && old.storeId);
      await settingsRef(tid).set({
        url: root.href, login, passwordEnc: password ? encrypt(password) : "", schema, orgs: orgs.slice(0, 100), stores: stores.slice(0, 100),
        orgId: org ? org.id : "", orgName: org ? org.name : "", storeId: store ? store.id : "", storeName: store ? store.name : "",
        auto: old ? old.auto === true : false, post: old ? old.post === true : false, createItems: old ? old.createItems !== false : true,
        basis: old && old.basis === "fiscal" ? "fiscal" : "all",
        connectedAt: now(), connectedBy: decoded.uid,
      });
    } else if (action === "settings") {
      const cur = (await settingsRef(tid).get()).data();
      if (!cur || !cur.url) throw new HttpError(400, "Сначала подключите 1С");
      const s = body.settings || {};
      const org = (cur.orgs || []).find((x) => x.id === s.orgId);
      const store = (cur.stores || []).find((x) => x.id === s.storeId);
      if (s.orgId && !org) throw new HttpError(400, "Такой организации нет в базе 1С — нажмите «Проверить связь»");
      await settingsRef(tid).set({
        orgId: org ? org.id : "", orgName: org ? org.name : "", storeId: store ? store.id : "", storeName: store ? store.name : "",
        auto: s.auto === true, post: s.post === true, createItems: s.createItems !== false,
        basis: s.basis === "fiscal" ? "fiscal" : "all",
      }, { merge: true });
    } else if (action === "send") {
      const day = String(body.day || "");
      if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) throw new HttpError(400, "Выберите день");
      const tz = await venueTz(db, tid);
      const today = localParts(now(), tz).ymd;
      if (day > today) throw new HttpError(400, "Этот день ещё не наступил");
      if (Date.parse(day) < Date.parse(today) - 62 * DAY) throw new HttpError(400, "Можно отправить за последние 2 месяца");
      const r = await sendDay(tid, day, { manual: true });
      sendJson(res, 200, { ok: true, result: r, ...(await statusOf(tid)) });
      return;
    } else if (action === "disconnect") {
      await settingsRef(tid).delete();
    } else if (action !== "status") {
      throw new HttpError(400, "Неизвестное действие");
    }
    sendJson(res, 200, { ok: true, ...(await statusOf(tid)) });
  }

  return { handle, sendDay, runAll, probe, statusOf };
}

module.exports = { createOnec, odataRoot, readSchema, docRows, VAT_ENUM };
