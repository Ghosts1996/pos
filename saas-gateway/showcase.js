"use strict";
// «Нам доверяют» на сайте ZalPOS (оферта п. 7.13). Владелец заведения или сети
// сам разрешает показывать название и логотип: галочка в кабинете
// («Брендинг»), по умолчанию выключена. Включается один раз — выключить в
// кабинете нельзя: отзыв только заявлением в поддержку, платформа убирает
// заведение в течение 30 дней (панель → «Нам доверяют» → «Убрать»).
// На сайте заведение видно, пока подписка действует, и ещё graceDays после её
// окончания (столько же хранятся данные), потом пропадает само. Пропадает и
// раньше: удалено, демо, название с запрещёнными на сайте словами или похожее
// на ФИО индивидуального предпринимателя (персональные данные не показываем).
//
// Хранение — коллекция `showcase/{t_<заведение>|c_<сеть>}`, клиентам закрыта
// (правил нет): { billingId, isChain, on, acceptedAt, acceptedUid, acceptedIp,
// acceptedUa, edition, removedAt, removedReason, removedBy }.

const DAY = 86400000;
const CACHE_MS = 10 * 60 * 1000;
const MAX_PUBLIC = 60;
// Названия, которые на сайте не показываем (38-ФЗ и правило сайта; ФИО ИП).
const BANNED_NAME = /кальян|табак|hookah|shisha|шиш[аы]|vape|вейп|никотин/i;
const PERSON_NAME = /^\s*(ип|и\.\s?п\.|индивидуальный предприниматель|ооо|оао|зао|пао|ао)(?=[\s.«"]|$)/i;
const OLD_APP_NAMES = ["Колибри", "Kolibri"];
// Отзыв заведения о ZalPOS (до 300 знаков) — это реклама (38-ФЗ): публикуется
// только после проверки администратором платформы.
// Что нельзя писать в отзыве и почему — одним списком: по нему проверяет и
// сервер, и кабинет (пока владелец пишет, кабинет показывает причину).
const REVIEW_RULES = [
  { re: /(наи)?лучш\S*|самы[йеха]\S*\s+(лучш|хорош|удобн|быстр|надёжн|надежн|дешёв|дешев)\S*|№\s*1\b|номер\s+один|перв\S*\s+мест\S*|не\s+имеет\s+аналог\S*|безупречн\S*|идеальн\S*/i,
    why: "превосходная степень («лучший», «самый», «№1», «идеальный») — в рекламе нельзя без подтверждения (ст. 5 закона о рекламе)" },
  { re: /iiko|айко|r[_\s-]?keeper|р[_\s-]?кипер|\bposter\b|постер(?![а-яёa-z])|эвотор|evotor|quick\s*resto|квик\s*ресто|саби(?![а-яёa-z])|saby|контур\S*\s*маркет|1с[:\s-]*рестор\S*|tillypad|тилипад|frontpad|фронтпад/i,
    why: "название другой кассовой системы — сравнивать с конкурентами в отзыве нельзя (ст. 5 закона о рекламе)" },
  { re: /https?:\/\/[^\s,;)»]+|www\.[^\s,;)»]+|[\wа-яё-]+\.(ru|рф|com|net|org|su|io|app|me)(?![а-яёa-z])|[\w.+-]+@[\wа-яё-]+(\.[\wа-яё-]+)+|\+?\d[\d\s()-]{8,}\d|t\.me\/[^\s,;)»]*|телеграм\S*|whats\s?app|ватсап\S*|инстаграм\S*/i,
    why: "ссылки, почта, телефоны и мессенджеры — на сайте ZalPOS их не публикуем" },
  { re: /кальян\S*|табак\S*|hookah|шиш[аы]|никотин\S*|вейп\S*|vape|электронн\S*\s+сигарет\S*|алкогол\S*|водк\S*|пив[аоуе](?![а-яёa-z])|вин[оау](?![а-яёa-z])|коньяк\S*|виски|настойк\S*/i,
    why: "позиции 18+ (никотинсодержащая продукция, алкоголь) — их нельзя упоминать в рекламе" },
  { re: /гарантир\S*\s+(прибыл|доход|рост)\S*|окуп\S*\s+за\s+\d|в\s+\d+\s+раз\S*\s+(больш|выше)\S*/i,
    why: "обещания результата («гарантированный доход», «окупится за неделю») без подтверждения" },
];
const REVIEW_MAX = 300;

/** Отзыв после чистки или ошибка — с найденным словом и причиной. */
function cleanReview(text) {
  const t = String(text || "").replace(/[\u0000-\u001f\u007f<>]/g, " ").replace(/\s+/g, " ").trim();
  if (!t) return { text: "" };
  if (t.length < 20) return { error: "Отзыв слишком короткий — хотя бы одно-два предложения" };
  if (t.length > REVIEW_MAX) return { error: `Не длиннее ${REVIEW_MAX} знаков` };
  for (const r of REVIEW_RULES) {
    const m = r.re.exec(t);
    if (m) return { error: `Уберите «${m[0].trim().slice(0, 40)}»: ${r.why}`, word: m[0].trim() };
  }
  return { text: t };
}

const msOf = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : Number(t) || 0);

/** Подписка позволяет показывать заведение: действует или кончилась меньше graceDays назад. */
/** «Город и район» для сайта: только населённый пункт и район — без улицы и дома. */
function cleanPlace(text) {
  const t = String(text || "").replace(/\s+/g, " ").trim();
  if (!t) return { text: "" };
  if (t.length > 60) return { error: "Не длиннее 60 знаков" };
  if (/\d/.test(t)) return { error: "Без номеров домов и индексов — только город и район" };
  if (/(^|[\s,])(ул|улица|пр-т|проспект|пер|переулок|д|дом|корп|стр|кв|офис|наб|шоссе|бульвар|б-р)\.?(?=[\s,]|$)/i.test(t)) {
    return { error: "Без улицы и дома — только город и район, например «Санкт-Петербург, Шушары»" };
  }
  if (!/^[A-Za-zА-Яа-яЁё][A-Za-zА-Яа-яЁё .,()«»'-]*$/.test(t)) return { error: "Только буквы, пробел, запятая и дефис" };
  return { text: t };
}

/** Формат заведения — из списка (свободный текст на сайт не пускаем). */
const KINDS = ["Ресторан", "Кафе", "Кофейня", "Бар", "Лаунж-бар", "Пекарня", "Кондитерская", "Столовая",
  "Пиццерия", "Суши-бар", "Бургерная", "Пивной бар", "Антикафе", "Фуд-корт", "Доставка", "Банкетный зал"];
const cleanKind = (k) => (KINDS.includes(String(k || "")) ? String(k) : "");

function subscriptionShows(sub, now, graceDays) {
  const s = sub || {};
  if (s.status === "trial") return !msOf(s.trialEndsAt) || msOf(s.trialEndsAt) + graceDays * DAY > now;
  if (s.status === "active") return true;
  if (s.status === "past_due") {
    const since = msOf(s.pastDueSince) || msOf(s.currentPeriodEnd);
    return !!since && since + graceDays * DAY > now;
  }
  return false;
}

/** Название для сайта или "" — если его нельзя показывать. */
function publicName(name) {
  const n = String(name || "").replace(/\s+/g, " ").trim().slice(0, 60);
  if (n.length < 2 || BANNED_NAME.test(n) || PERSON_NAME.test(n)) return "";
  return n;
}

/** Правила для кабинета (проверка на лету). */
const reviewRulesForClient = () => REVIEW_RULES.map((r) => ({ src: r.re.source, flags: r.re.flags, why: r.why }));

function createShowcase(deps) {
  const { db, admin, HttpError, verifyAuth, parseJsonBody, sendJson, requireTenantRole, requireChainRole,
    requireSuperAdmin, writeAuditLog, clientIp, graceDays = 14,
    publicUrl = "https://pii.zalpos.ru/saas", now = () => Date.now() } = deps;

  const col = () => db().collection("showcase");
  const keyOf = (isChain, id) => `${isChain ? "c" : "t"}_${id}`;
  let cache = null;

  async function ownerOf(decoded, body) {
    const tenantId = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!tenantId) throw new HttpError(400, "Не указано заведение");
    const tenant = (await db().collection("tenants").doc(tenantId).get()).data();
    if (!tenant || tenant.status === "deleted") throw new HttpError(404, "Заведение не найдено");
    const isChain = !!tenant.chainId;
    const billingId = isChain ? tenant.chainId : tenantId;
    if (isChain) await requireChainRole(billingId, decoded.uid, ["owner"]);
    else await requireTenantRole(tenantId, decoded.uid, ["owner"]);
    const owner = (await db().collection(isChain ? "chains" : "tenants").doc(billingId).get()).data() || {};
    const demo = tenant.demo === true || tenant.isDemo === true || owner.demo === true || owner.isDemo === true;
    return { tenantId, isChain, billingId, owner, demo };
  }

  /** Город из адреса заведения: «г. Санкт-Петербург, Невский пр., 28» → «Санкт-Петербург».
   *  Улица и дом на сайт не попадают. */
  function cityFromAddress(address) {
    const first = String(address || "").split(",")[0].replace(/^\s*(г\.|город)\s*/i, "").replace(/\s+/g, " ").trim();
    if (!first || first.length > 40 || /\d/.test(first)) return "";
    if (/^(ул|улица|пр|просп|проспект|пер|переулок|наб|набережная|ш|шоссе|д|дом|пл|площадь|б-р|бульвар)(?![а-яё])/i.test(first)) return "";
    return /^[А-Яа-яЁёA-Za-z][А-Яа-яЁёA-Za-z\s.-]*$/.test(first) ? first : "";
  }

  /** Название и логотип так, как их увидит сайт. */
  async function brandOf(isChain, billingId, owner) {
    const b = (await db().collection(isChain ? "chains" : "tenants").doc(billingId)
      .collection("branding").doc("config").get()).data() || {};
    const appName = String(b.appName || "").trim();
    const raw = appName && !OLD_APP_NAMES.includes(appName) ? appName : owner.name;
    const logoUrl = String(b.logoUrl || "");
    let logo = "";
    // Логотип, загруженный в кабинете, — через сервер (/brandingLogoFile отдаёт
    // его с CORS и правильными заголовками): прямая ссылка /branding/… с
    // zalpos.ru могла не открыться, и сайт показывал значок ZalPOS.
    const own = /^(?:https:\/\/[^/?#]+)?\/(?:saas\/)?branding\/([A-Za-z0-9_-]{1,64})\/logo\.(?:png|jpg|webp)(?:\?[\w=.&-]*)?$/.exec(logoUrl);
    if (own) logo = `${publicUrl}/brandingLogoFile?tenantId=${own[1]}`;
    else if (/^https:\/\/[^\s"'<>]+$/.test(logoUrl)) logo = logoUrl;
    let city = String(owner.city || "").replace(/\s+/g, " ").trim().slice(0, 40);
    if (!city && !isChain) {
      try {
        const vp = (await db().collection("tenants").doc(billingId).collection("meta").doc("venueProfile").get()).data() || {};
        city = cityFromAddress(vp.address || owner.address);
      } catch (_) {}
    }
    return { rawName: String(raw || "").trim(), name: publicName(raw), logo, city };
  }

  /** Кабинет · «Брендинг» → «Нам доверяют»: get — состояние; enable — включить (один раз). */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const action = String(body.action || "get");
    if (!["get", "enable", "review", "place"].includes(action)) throw new HttpError(400, "Неизвестное действие");
    const o = await ownerOf(decoded, body);
    const ref = col().doc(keyOf(o.isChain, o.billingId));
    const brand = await brandOf(o.isChain, o.billingId, o.owner);
    if (action === "enable") {
      if (o.demo) throw new HttpError(409, "Демо-заведение на сайте не показывается");
      if (body.consent !== true) throw new HttpError(400, "Поставьте галочку согласия");
      await db().runTransaction(async (tx) => {
        const cur = (await tx.get(ref)).data() || {};
        if (cur.on === true) return; // уже включено — первое согласие остаётся доказательством
        tx.set(ref, {
          billingId: o.billingId, isChain: o.isChain, on: true,
          acceptedAt: admin.firestore.FieldValue.serverTimestamp(), acceptedUid: decoded.uid,
          acceptedIp: String(clientIp(req) || "").slice(0, 64),
          acceptedUa: String(req.headers["user-agent"] || "").slice(0, 200),
          edition: String(body.edition || "").replace(/[^\wА-Яа-яЁё№ .,-]/g, "").slice(0, 80),
          removedAt: null, removedReason: null, removedBy: null,
        }, { merge: true });
      });
      cache = null;
      try {
        await writeAuditLog({ tenantId: o.isChain ? null : o.tenantId, actorId: decoded.uid, action: "showcaseEnabled",
          metadata: { billingId: o.billingId, isChain: o.isChain } });
      } catch (_) {}
    }
    if (action === "review") {
      const cur = (await ref.get()).data() || {};
      if (cur.on !== true) throw new HttpError(409, "Сначала включите показ на сайте");
      const r = cleanReview(body.text);
      if (r.error) throw new HttpError(400, r.error);
      await ref.set({ review: r.text ? { text: r.text, at: admin.firestore.FieldValue.serverTimestamp(), by: decoded.uid,
        status: "pending", reason: null } : null }, { merge: true });
      cache = null;
    }
    if (action === "place") {
      const cur = (await ref.get()).data() || {};
      if (cur.on !== true) throw new HttpError(409, "Сначала включите показ на сайте");
      const r = cleanPlace(body.text);
      if (r.error) throw new HttpError(400, r.error);
      const patch = { place: r.text || null };
      if (body.kind !== undefined) patch.kind = cleanKind(body.kind) || null;
      await ref.set(patch, { merge: true });
      cache = null;
    }
    const d = (await ref.get()).data() || {};
    sendJson(res, 200, {
      place: d.place || "",
      kind: d.kind || "",
      kinds: KINDS,
      review: d.review && d.review.text ? { text: d.review.text, status: d.review.status || "pending", reason: d.review.reason || "" } : null,
      reviewRules: reviewRulesForClient(), reviewMax: REVIEW_MAX,
      on: d.on === true,
      acceptedAt: msOf(d.acceptedAt) || null,
      removed: !!d.removedAt,
      demo: o.demo,
      name: brand.name,
      nameHidden: !brand.name,
      logo: brand.logo,
      graceDays,
    });
  }

  /** Список для сайта: только с согласием, не убранные, не демо, подписка действует (+graceDays). */
  async function list() {
    const t = now();
    if (cache && t - cache.at < CACHE_MS) return cache.venues;
    const snap = await col().where("on", "==", true).get();
    const venues = [];
    const docs = snap.docs.map((x) => x.data() || {}).filter((d) => !d.removedAt && d.billingId)
      .sort((a, b) => msOf(a.acceptedAt) - msOf(b.acceptedAt));
    for (const d of docs) {
      if (venues.length >= MAX_PUBLIC) break;
      const owner = (await db().collection(d.isChain ? "chains" : "tenants").doc(d.billingId).get()).data();
      if (!owner || owner.status === "deleted" || owner.deletedAt) continue;
      if (owner.demo === true || owner.isDemo === true) continue;
      const sub = (await db().collection("subscriptions").doc(d.billingId).get()).data();
      if (!subscriptionShows(sub, t, graceDays)) continue;
      const brand = await brandOf(!!d.isChain, d.billingId, owner);
      if (!brand.name) continue;
      const review = d.review && d.review.status === "approved" && d.review.text ? d.review.text : null;
      // Факты для доверия: формат (выбрало заведение), с какого месяца на ZalPOS,
      // у сети — число действующих точек. Никаких данных о людях.
      const since = msOf(owner.createdAt) || msOf(d.acceptedAt) || null;
      let points = null;
      if (d.isChain) {
        try {
          const ps = await db().collection("tenants").where("chainId", "==", d.billingId).get();
          points = ps.docs.filter((x) => { const t = x.data() || {}; return t.status !== "deleted" && !t.deletedAt; }).length || null;
        } catch (_) {}
      }
      venues.push({ name: brand.name, logo: brand.logo || null, city: d.place || brand.city || null,
        kind: cleanKind(d.kind) || null, since, points, review });
    }
    cache = { at: t, venues };
    return venues;
  }

  async function handlePublic(req, res) {
    res.setHeader("Cache-Control", "public, max-age=600");
    sendJson(res, 200, { ok: true, venues: await list() });
  }

  /** Панель платформы: list — все согласия; remove — убрать по заявлению; restore — вернуть. */
  async function handleAdmin(req, res) {
    const decoded = await verifyAuth(req);
    await requireSuperAdmin(decoded);
    const body = await parseJsonBody(req);
    const action = String(body.action || "list");
    if (action === "list") {
      const snap = await col().get();
      const rows = [];
      for (const x of snap.docs) {
        const d = x.data() || {};
        if (!d.billingId) continue;
        const owner = (await db().collection(d.isChain ? "chains" : "tenants").doc(d.billingId).get()).data() || {};
        const sub = (await db().collection("subscriptions").doc(d.billingId).get()).data();
        const brand = await brandOf(!!d.isChain, d.billingId, owner);
        rows.push({
          id: x.id, isChain: !!d.isChain, billingId: d.billingId, name: brand.rawName || owner.name || d.billingId,
          publicName: brand.name, acceptedAt: msOf(d.acceptedAt) || null, edition: d.edition || "",
          removedAt: msOf(d.removedAt) || null, removedReason: d.removedReason || "",
          review: d.review && d.review.text ? { text: d.review.text, status: d.review.status || "pending", at: msOf(d.review.at) || null } : null,
          shown: !d.removedAt && !!brand.name && owner.status !== "deleted" && !(owner.demo === true || owner.isDemo === true)
            && subscriptionShows(sub, now(), graceDays),
        });
      }
      rows.sort((a, b) => (b.acceptedAt || 0) - (a.acceptedAt || 0));
      return sendJson(res, 200, { rows });
    }
    if (!["remove", "restore", "approveReview", "rejectReview"].includes(action)) throw new HttpError(400, "Неизвестное действие");
    const id = String(body.id || "");
    if (!/^[ct]_[A-Za-z0-9_-]{1,128}$/.test(id)) throw new HttpError(400, "Неверная запись");
    const ref = col().doc(id);
    const cur = (await ref.get()).data();
    if (!cur) throw new HttpError(404, "Запись не найдена");
    if (action === "approveReview" || action === "rejectReview") {
      if (!cur.review || !cur.review.text) throw new HttpError(404, "Отзыва нет");
      await ref.set({ review: { ...cur.review, status: action === "approveReview" ? "approved" : "rejected",
        reason: action === "rejectReview" ? String(body.reason || "Не подходит для публикации").slice(0, 200) : null,
        checkedBy: decoded.uid } }, { merge: true });
      cache = null;
      return sendJson(res, 200, { ok: true });
    }
    if (action === "remove") {
      await ref.set({ removedAt: admin.firestore.FieldValue.serverTimestamp(), removedBy: decoded.uid,
        removedReason: String(body.reason || "Заявление владельца").slice(0, 200) }, { merge: true });
    } else {
      await ref.set({ removedAt: null, removedBy: null, removedReason: null }, { merge: true });
    }
    cache = null;
    try {
      await writeAuditLog({ tenantId: cur.isChain ? null : cur.billingId, actorId: decoded.uid,
        action: action === "remove" ? "showcaseRemoved" : "showcaseRestored", metadata: { id } });
    } catch (_) {}
    sendJson(res, 200, { ok: true });
  }

  return { handle, handlePublic, handleAdmin, list, resetCache: () => { cache = null; } };
}

module.exports = { createShowcase, subscriptionShows, publicName, cleanReview, cleanPlace, KINDS, REVIEW_RULES };
