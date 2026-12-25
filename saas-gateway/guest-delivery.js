"use strict";
/**
 * Заказ доставки или с собой из приложения гостя.
 *
 * Гость собирает корзину и жмёт «Оформить» → шлюз проверяет всё сам:
 * заведение принимает такие заказы и сейчас работает, позиции есть в меню
 * и их можно продавать навынос (табак, кальяны и алкоголь — нельзя:
 * ст. 19 закона № 15-ФЗ и ст. 16 закона № 171-ФЗ запрещают дистанционную
 * продажу), цены — из меню, а не с телефона. Имя, телефон и адрес сначала
 * записываются в базу в РФ (pii-gateway, ч. 5 ст. 18 закона № 152-ФЗ) и
 * только потом — заказ в Firestore.
 *
 * Заказ появляется на кассе в «С собой и доставка» со статусом «Новый»:
 * сотрудник звонит гостю, подтверждает — и тогда позиции встают в чек
 * (accept на кассе). Оплата онлайн — после подтверждения (guest-pay.js),
 * поэтому за отклонённый заказ деньги не списываются.
 *
 * Доставка: позиции, которые заведение не доставляет (deliveryOff у позиции
 * или категории), не пропускаем; цена — по настройкам точки
 * (delivery-pricing.js, docs/delivery.md). Строка «Доставка» встаёт в чек,
 * когда заведение подтвердило заказ (startFeeWatcher): до этого касса и
 * приложение гостя показывают позиции заявки, а не одну доставку.
 */
/** Каналы заказа из ссылки «?from=…» (кабинет → «Заказ с сайта и соцсетей»). */
const ORDER_CHANNELS = ["site", "maps", "vk", "tg", "qr"];
const flow = require("./delivery-flow");
const { createOnce, fingerprint } = require("./once");
const { serveOf, servedAt, serveLabel } = require("./menu-hours");
const pricing = require("./delivery-pricing");
const { sellerReady } = require("./guest-pay");

const TAKEAWAY_TABLE = "takeaway";
const TOBACCO = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар|чаш[аи]|забивк/i;
const ALCOHOL = /(^|[^а-яё])(пив[оа]|пивн|вин[оа]($|[^а-яё])|винн|игрист|шампанск|просекко|виски|коньяк|водк|ром($|[^а-яё])|джин($|[^а-яё])|текил|ликёр|ликер|настойк|наливк|сидр|абсент|бренди|вермут|мартини|портвейн|херес|саке|бурбон|кальвадос|граппа|самбук|аперол|медовух|алко)/i;
const MAX_LINES = 40;
const MAX_QTY = 30;
const MAX_OPEN_ORDERS = 2;
const MAX_ORDERS_PER_HOUR = 5;

const round2 = (v) => Math.round(v * 100) / 100;
const clean = (v, max) => String(v == null ? "" : v).replace(/[\u0000-\u001f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, max);

/** Российский номер к виду 7XXXXXXXXXX; не похоже на номер — "". */
function normalizePhone(raw) {
  const d = String(raw || "").replace(/\D/g, "");
  let n = d;
  if (d.length === 11 && (d[0] === "8" || d[0] === "7")) n = `7${d.slice(1)}`;
  else if (d.length === 10 && /^[3489]/.test(d)) n = `7${d}`;
  return /^7\d{10}$/.test(n) ? n : "";
}

/** Нельзя продавать навынос и с доставкой: табак и кальяны, алкоголь (подакцизное).
 *  category — название категории или сама категория { name, kind }: всё из
 *  категории кальянного цеха (kind "hookah") — кальяны, как бы ни назывались
 *  позиции («Двойное яблоко» в «Миксах»). */
function remoteSaleBanned(item, category = "") {
  const name = String(item.name || "");
  const cat = category && typeof category === "object" ? category : { name: category };
  const categoryName = String(cat.name || "");
  if (cat.kind === "hookah" || item.kind === "hookah") return true;
  if (item.tobacco === true || TOBACCO.test(name) || TOBACCO.test(categoryName)) return true;
  // Сладкие напитки в банках тоже подакцизные (exciseKind "soft"), но доставлять их можно.
  if ((item.fiscalSubject === "excise" && item.exciseKind !== "soft") || item.alcohol === true) return true;
  if (/безалк/i.test(name)) return false;
  return ALCOHOL.test(name) || ALCOHOL.test(categoryName);
}

/** Окно работы «14:00-06:00» на день недели (1 — понедельник). */
function windowOf(hours, weekday) {
  const raw = String((hours || {})[String(weekday)] || "").trim();
  const m = /(\d{1,2})[:.](\d{2})\s*[-–—]\s*(\d{1,2})[:.](\d{2})/.exec(raw);
  if (!m) return null;
  const open = +m[1] * 60 + +m[2];
  let close = +m[3] * 60 + +m[4];
  if (close <= open) close += 24 * 60;
  return { open, close, raw: `${m[1].padStart(2, "0")}:${m[2]}–${m[3].padStart(2, "0")}:${m[4]}` };
}

/**
 * Работает ли заведение сейчас по местному времени. Часы не заданы вовсе —
 * считаем открытым (владелец их не заполнял). Ночная смена относится к
 * предыдущему дню: 01:30 во вторник — это ещё понедельник 14:00–06:00.
 * → { open, today } — today — часы сегодня для подсказки гостю.
 */
function openNow(hours, local) {
  const any = Object.values(hours || {}).some((v) => String(v || "").trim());
  if (!any) return { open: true, today: "" };
  const minutes = local.h * 60 + local.min;
  const wd = local.wd; // 1..7
  const today = windowOf(hours, wd);
  if (today && minutes >= today.open && minutes < today.close) return { open: true, today: today.raw };
  const prev = windowOf(hours, wd === 1 ? 7 : wd - 1);
  if (prev && prev.close > 24 * 60 && minutes < prev.close - 24 * 60) return { open: true, today: prev.raw };
  return { open: false, today: today ? today.raw : "" };
}

function localNow(date, tz) {
  const f = new Intl.DateTimeFormat("en-GB", {
    timeZone: tz || "Europe/Moscow", weekday: "short", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
  });
  const p = Object.fromEntries(f.formatToParts(date).map((x) => [x.type, x.value]));
  const wd = { Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6, Sun: 7 }[p.weekday] || 1;
  return { wd, h: +p.hour, min: +p.minute };
}

/** Позиции корзины по меню: цена с модификаторами, проверка выбора. */
/** markup — { pct } для заказа в доставку по ценам доставки, иначе null (цены зала). */
/** local — {wd, h, min} по поясу заведения: раздел «Завтраки» вечером не заказать (null — не проверять). */
function priceItems(lines, menu, categoryNames, markup = null, local = null) {
  const out = [];
  const banned = [];
  for (const line of lines) {
    const m = menu[line.menuItemId];
    if (!m || m.available === false || m.archived === true) throw new Error(`Позиции «${clean(line.name || "", 60) || "из корзины"}» больше нет в меню — обновите корзину`);
    // Весовая: цена за 1 кг, вес знает только касса с весами — «штукой» её не продаём.
    if (m.byWeight === true) throw new Error(`«${clean(m.name || "", 60)}» продаётся на вес — закажите её в заведении`);
    const cat = categoryNames[m.categoryId] || "";
    if (remoteSaleBanned(m, cat)) {
      banned.push(m.name);
      continue;
    }
    const serve = local ? serveOf(m.categoryId, categoryNames) : null;
    if (serve && !servedAt(serve, local)) throw new Error(`«${clean(m.name || "", 60)}» подают ${serveLabel(serve)} — уберите из корзины`);
    const groups = Array.isArray(m.modifierGroups) ? m.modifierGroups : [];
    const chosen = [...new Set((Array.isArray(line.mods) ? line.mods : []).map((x) => clean(x, 60)).filter(Boolean))];
    const options = [];
    for (const g of groups) {
      const opts = (Array.isArray(g.options) ? g.options : []).filter((o) => chosen.includes(String(o.name || "").trim()));
      const min = Number(g.min) || 0;
      const max = Number(g.max ?? 1);
      if (opts.length < min) throw new Error(`«${m.name}»: выберите ${String(g.name || "добавку").toLowerCase()}`);
      if (max > 0 && opts.length > max) throw new Error(`«${m.name}»: в «${g.name}» не больше ${max}`);
      options.push(...opts);
    }
    const known = new Set(options.map((o) => String(o.name).trim()));
    const mods = chosen.filter((x) => known.has(x));
    const modsSum = options.reduce((a, o) => a + (Number(o.price) || 0), 0);
    const price = markup
      ? pricing.deliveryUnit(Number(m.price) || 0, modsSum, m.deliveryPrice, markup.pct)
      : round2((Number(m.price) || 0) + modsSum);
    const qty = Math.floor(Number(line.qty));
    if (!(qty >= 1 && qty <= MAX_QTY)) throw new Error(`«${m.name}»: количество от 1 до ${MAX_QTY}`);
    out.push({ menuItemId: line.menuItemId, name: String(m.name || ""), price, qty, ...(mods.length ? { mods } : {}) });
  }
  return { items: out, banned };
}

/**
 * Цены, которые гость видел при заказе (наценка и своя цена доставки,
 * наценка агрегатора), — в чек: касса, подтверждая заказ, считает по меню
 * зала и без этого списка теряла бы наценку. Чек гость не пишет.
 */
const pricedLines = (items) => items.map((i) => ({ id: i.menuItemId, name: i.name, qty: i.qty, price: i.price, mods: i.mods || [] }));

function createGuestDelivery({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, recordContact, onlinePayReady, pii, now = () => new Date(), roadDistance = null }) {
  const tenantRef = (t) => db().collection("tenants").doc(t);

  /**
   * Сколько ехать от заведения до точки гости, метров: по дорогам своей карты
   * (roadDistance), а где карты нет — по прямой с поправкой 1,3.
   * → {m, s|null, exact} или null (нет координат заведения или гостя).
   */
  async function distanceTo(settings, geo) {
    const v = settings && settings.venuePos;
    if (!geo || !v || !Number.isFinite(Number(v.lat)) || !Number.isFinite(Number(v.lng))) return null;
    if (roadDistance) {
      try {
        const r = await roadDistance({ lat: Number(v.lat), lng: Number(v.lng) }, { lat: geo.lat, lng: geo.lng });
        if (r && Number.isFinite(r.m)) return { m: Math.round(r.m), s: Number.isFinite(r.s) ? Math.round(r.s) : null, exact: true };
      } catch (_) { /* карты нет — по прямой */ }
    }
    const rad = Math.PI / 180;
    const dLat = (geo.lat - v.lat) * rad, dLng = (geo.lng - v.lng) * rad;
    const a = Math.sin(dLat / 2) ** 2 + Math.cos(v.lat * rad) * Math.cos(geo.lat * rad) * Math.sin(dLng / 2) ** 2;
    return { m: Math.round(2 * 6371008.8 * Math.asin(Math.min(1, Math.sqrt(a))) * 1.3), s: null, exact: false };
  }

  function checkTenantId(tenantId) {
    if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
  }

  async function guestOf(tenantId, uid) {
    const tenant = (await tenantRef(tenantId).get()).data();
    if (!tenant || ["deleted", "disabled", "blocked", "suspended"].includes(tenant.status)) {
      throw new HttpError(404, "Заведение сейчас не принимает заказы");
    }
    // Приложение гостя не входит в тариф заведения — как guestAppOn в правилах базы.
    if (tenant.guestAppOff === true) throw new HttpError(403, "Заказ из приложения в этом заведении недоступен");
    const own = await tenantRef(tenantId).collection("clients").doc(uid).get();
    let client = own.exists ? own.data() : null;
    if (!client && tenant.chainId) {
      const chain = await db().collection("chains").doc(tenant.chainId).collection("clients").doc(uid).get();
      client = chain.exists ? chain.data() : null;
    }
    if (!client) throw new HttpError(403, "Сначала откройте профиль в приложении заведения");
    return { tenant, client };
  }

  const once = createOnce();

  /** Ответ не дошёл до телефона и гость нажал «Оформить» ещё раз — тот же
   *  заказ с тем же номером, а не второй. Отменил и заказал снова — новый. */
  async function handleCreate(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    checkTenantId(body.tenantId);
    const alive = async (r) => ((await tenantRef(body.tenantId).collection("sessions").doc(r.sessionId).get()).data() || {}).status === "active";
    sendJson(res, 200, await once(fingerprint(decoded.uid, body), () => create(req, decoded, body), alive));
  }

  async function create(req, decoded, body) {
    const { tenantId } = body;
    const t = tenantRef(tenantId);
    const { tenant } = await guestOf(tenantId, decoded.uid);

    const venue = (await t.collection("meta").doc("venueProfile").get()).data() || {};
    if (venue.deliveryEnabled !== true) throw new HttpError(409, "Заведение сейчас не принимает заказы с собой и доставку");
    // Дистанционная продажа: гость должен видеть, у кого покупает (ст. 26.1
    // закона «О защите прав потребителей»).
    if (!sellerReady(venue)) throw new HttpError(409, "Заведение ещё не указало реквизиты продавца — заказ из приложения пока недоступен");
    const local = localNow(now(), tenant.timezone);
    const hours = openNow(venue.workingHours, local);
    if (!hours.open) {
      throw new HttpError(409, hours.today
        ? `Заведение сейчас закрыто — заказы принимаются с ${hours.today.split("–")[0]} (сегодня ${hours.today})`
        : "Сегодня заведение не работает — заказ можно оформить в рабочий день");
    }

    const orderType = body.orderType === "delivery" ? "delivery" : body.orderType === "takeaway" ? "takeaway" : "";
    if (!orderType) throw new HttpError(400, "Выберите: доставка или заберу сам");
    const name = clean(body.name, 60);
    if (name.length < 2) throw new HttpError(400, "Как к вам обращаться? Укажите имя");
    const phone = normalizePhone(body.phone);
    if (!phone) throw new HttpError(400, "Проверьте телефон: нужен российский номер, +7 и 10 цифр");
    const addr = body.address && typeof body.address === "object" ? body.address : {};
    const street = clean(addr.street, 160);
    const parts = [
      street,
      clean(addr.flat, 20) && `кв./офис ${clean(addr.flat, 20)}`,
      clean(addr.entrance, 10) && `подъезд ${clean(addr.entrance, 10)}`,
      clean(addr.floor, 10) && `этаж ${clean(addr.floor, 10)}`,
      clean(addr.intercom, 20) && `домофон ${clean(addr.intercom, 20)}`,
    ].filter(Boolean);
    const address = orderType === "delivery" ? parts.join(", ").slice(0, 300) : "";
    if (orderType === "delivery" && street.length < 5) throw new HttpError(400, "Укажите адрес: улицу и дом");
    const comment = clean(body.comment, 300);
    // Точка «📍 Где я» из приложения гостя: курьер едет точно к ней (адрес
    // текстом всё равно обязателен — подъезд, квартира).
    const g = orderType === "delivery" && body.geo && typeof body.geo === "object" ? body.geo : null;
    const geo = g && Number.isFinite(Number(g.lat)) && Number.isFinite(Number(g.lng))
      && Math.abs(Number(g.lat)) <= 90 && Math.abs(Number(g.lng)) <= 180 && !(Number(g.lat) === 0 && Number(g.lng) === 0)
      && (g.acc === undefined || (Number(g.acc) >= 0 && Number(g.acc) <= 3000))
      ? { lat: Math.round(Number(g.lat) * 1e6) / 1e6, lng: Math.round(Number(g.lng) * 1e6) / 1e6, ...(Number(g.acc) > 0 ? { acc: Math.round(Number(g.acc)) } : {}) }
      : null;
    const payMethod = body.payMethod === "online" ? "online" : "on_receipt";
    // Откуда пришёл гость: кнопка на сайте заведения, карты, соцсети, QR (ссылка ?from=…).
    const channel = ORDER_CHANNELS.includes(body.from) ? body.from : "";
    if (payMethod === "online" && !(await onlinePayReady(tenantId))) {
      throw new HttpError(409, "Онлайн-оплата в заведении сейчас не подключена — выберите оплату при получении");
    }

    const lines = Array.isArray(body.items) ? body.items : [];
    if (!lines.length) throw new HttpError(400, "Корзина пуста");
    if (lines.length > MAX_LINES) throw new HttpError(400, `В одном заказе не больше ${MAX_LINES} позиций`);
    for (const l of lines) {
      if (!l || typeof l.menuItemId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(l.menuItemId)) throw new HttpError(400, "В корзине неизвестная позиция");
    }
    const ids = [...new Set(lines.map((l) => l.menuItemId))];
    const docs = await Promise.all(ids.map((id) => t.collection("menuItems").doc(id).get()));
    const menu = Object.fromEntries(docs.filter((d) => d.exists).map((d) => [d.id, d.data()]));
    const catIds = [...new Set(Object.values(menu).map((m) => m.categoryId).filter(Boolean))];
    const cats = await Promise.all(catIds.map((id) => t.collection("menuCategories").doc(String(id)).get()));
    const categoryNames = Object.fromEntries(cats.map((c) => [c.id, String((c.data() || {}).name || "")]));
    const categories = Object.fromEntries(cats.map((c) => [c.id, c.data() || {}]));
    // Часы подачи у подкатегории — от раздела: он тоже нужен.
    const parents = [...new Set(Object.values(categories).map((c) => c.parentId).filter((id) => id && !categories[id]))];
    for (const d of await Promise.all(parents.map((id) => t.collection("menuCategories").doc(String(id)).get()))) categories[d.id] = d.data() || {};
    // Доставка — по ценам доставки (наценка и свои цены позиций), если
    // приложение гостя их знает и показало: оно присылает delivery {…}.
    // Старые версии их не показывают — для них цены зала, без сюрпризов.
    const settings = orderType === "delivery" ? (await t.collection("settings").doc("delivery").get()).data() || {} : {};
    const asked = orderType === "delivery" && body.delivery && typeof body.delivery === "object" ? body.delivery : null;
    const markupPct = pricing.normalizeSettings(settings).markupPct;
    if (asked && asked.markupPct !== undefined && pricing.markupOf(asked.markupPct) !== markupPct) {
      throw new HttpError(409, `Цены доставки изменились: наценка теперь ${markupPct ? `${String(markupPct).replace(".", ",")} %` : "не действует"} — проверьте заказ и оформите ещё раз`);
    }
    let priced;
    try {
      priced = priceItems(lines, menu, categories, asked ? { pct: markupPct } : null, localNow(now(), tenant.timezone));
    } catch (e) {
      throw new HttpError(409, e.message);
    }
    if (!priced.items.length) {
      throw new HttpError(409, "Табак, кальяны и алкоголь не продаются с собой и с доставкой — добавьте другие позиции");
    }
    const total = round2(priced.items.reduce((a, i) => a + i.price * i.qty, 0));
    if (asked && asked.itemsTotal !== undefined && asked.itemsTotal !== null && Math.abs(Number(asked.itemsTotal) - total) > 0.009) {
      throw new HttpError(409, `Цены изменились: сумма заказа теперь ${pricing.fmtRub(total)} — проверьте корзину и оформите ещё раз`);
    }

    // Доставка: что заведение не возит — отказ с названиями (самовывоз можно);
    // цена — по настройкам точки. Клиент, который знает про цену доставки,
    // присылает delivery {zoneId, fee} — то, что гость видел; старые версии
    // не присылают — для них базовая цена, её называют при звонке.
    let delivery = null;
    if (orderType === "delivery") {
      const off = priced.items.filter((i) => {
        const m = menu[i.menuItemId] || {};
        return pricing.deliveryBlock(m, categories[m.categoryId], false) === "venue";
      });
      if (off.length) {
        const names = [...new Set(off.map((i) => `«${i.name}»`))].join(", ");
        throw new HttpError(409, `${off.length > 1 ? "Эти позиции" : "Эту позицию"} заведение не доставляет: ${names} — уберите из корзины или выберите самовывоз`);
      }
      // Цена по расстоянию — когда гость отметил точку (считает сервер, не телефон).
      // Телефон прислал km — значит гость видел цену по расстоянию; иначе — район или базовая.
      const way = asked && asked.km !== undefined && asked.km !== null && pricing.normalizeSettings(settings).byKm.on ? await distanceTo(settings, geo) : null;
      const q = pricing.quote(settings, total, asked ? asked.zoneId : "", { legacy: !asked, distM: way ? way.m : null, point: geo });
      if (!q.ok) throw new HttpError(409, q.error);
      if (asked && asked.fee !== undefined && asked.fee !== null && Math.round(Number(asked.fee)) !== q.fee) {
        throw new HttpError(409, `Цена доставки изменилась: теперь ${q.fee ? pricing.fmtRub(q.fee) : "бесплатно"} — проверьте заказ и оформите ещё раз`);
      }
      delivery = {
        fee: q.fee,
        subtotal: total,
        etaMin: q.etaMin,
        ...(q.zone ? { zoneId: q.zone.id, zoneName: q.zone.name } : {}),
        ...(q.km !== undefined ? { km: q.km, zoneName: `${String(q.km).replace(".", ",")} км` } : {}),
        ...(asked && markupPct ? { markupPct } : {}),
        // Гость цену не видел (старое приложение) — касса и бот напомнят назвать её при звонке.
        ...(!asked && q.fee > 0 ? { feeUnseen: true } : {}),
      };
    }
    const fee = delivery ? delivery.fee : 0;

    // Не больше двух незавершённых заказов и пяти в час с одного профиля —
    // защита от розыгрышей с чужими адресами.
    const mine = (await t.collection("sessions").where("clientUid", "==", decoded.uid).get()).docs
      .map((d) => d.data()).filter((s) => s.source === "app");
    if (mine.filter((s) => s.status === "active").length >= MAX_OPEN_ORDERS) {
      throw new HttpError(429, "У вас уже есть заказы в работе — дождитесь их или позвоните в заведение");
    }
    const hourAgo = Date.now() - 3600 * 1000;
    if (mine.filter((s) => (s.startTime?.toMillis?.() || 0) > hourAgo).length >= MAX_ORDERS_PER_HOUR) {
      throw new HttpError(429, "Слишком много заказов за час — попробуйте позже или позвоните в заведение");
    }

    const sessionRef = t.collection("sessions").doc();
    const sessionId = sessionRef.id;
    // Сначала — в базу в РФ. Не записалось — заказ не создаём.
    await recordContact(req, { tenantId, kind: "delivery", id: sessionId, name, phone, address });
    // Заведение переведено на хранение в РФ: имени, телефона, адреса и
    // комментария в Firestore нет — комментарий и контакт для чека тоже в
    // справочник, от имени гостя (он видит свой заказ).
    const rf = !!pii && (await pii.mode(tenantId)) === "rf";
    if (rf) {
      try {
        await pii.put(tenantId, [{ k: "delivery", id: sessionId, fields: { extra: { ...(comment ? { comment } : {}), ...(geo ? { geo } : {}), guestContact: phone } } }], decoded.uid);
      } catch (_) {
        throw new HttpError(503, "Сервер заказов недоступен — попробуйте через минуту");
      }
    }

    const ts = admin.firestore.Timestamp;
    const nowTs = ts.now();
    const label = orderType === "delivery" ? "Доставка" : "С собой";
    const tableRef = t.collection("tables").doc(TAKEAWAY_TABLE);
    // Порядковый номер заказа: один счётчик на заведение — с кассой
    // (FirestoreService.openSession), чтобы №12 не повторился.
    const counterRef = t.collection("settings").doc("orderCounter");
    let orderNo = 0;
    await db().runTransaction(async (tx) => {
      const table = (await tx.get(tableRef)).data();
      const counter = (await tx.get(counterRef)).data();
      orderNo = (Math.trunc(Number(counter?.last)) || 0) + 1;
      tx.set(counterRef, { last: orderNo }, { merge: true });
      const active = Array.isArray(table?.activeSessionIds) ? table.activeSessionIds.map(String) : [];
      tx.set(sessionRef, {
        tableId: TAKEAWAY_TABLE,
        tableName: label,
        employeeName: "Приложение гостя",
        employeeId: "",
        guestTag: "",
        orderType,
        orderNo,
        ...(rf ? {} : { customerName: name, customerPhone: phone }),
        ...(!rf && address ? { deliveryAddress: address } : {}),
        ...(!rf && comment ? { deliveryComment: comment } : {}),
        ...(!rf && geo ? { deliveryGeo: geo } : {}),
        deliveryStatus: "new",
        // Оплатили раньше, чем отдали, — заказ остаётся в «С собой и доставка».
        deliveryOpen: true,
        source: "app",
        ...(channel ? { channel } : {}),
        clientUid: decoded.uid,
        payMethod,
        appTotal: round2(total + fee),
        pricedLines: pricedLines(priced.items),
        ...(delivery ? { delivery } : {}),
        // Строку «Доставка» сервер добавит в чек после подтверждения (startFeeWatcher).
        ...(fee > 0 ? { deliveryFeePending: true } : {}),
        startTime: nowTs,
        plannedEnd: ts.fromMillis(nowTs.toMillis() + 3 * 3600 * 1000),
        refillCount: 0,
        refillHistory: [],
        discountCardId: "",
        discountPercent: 0,
        orderItems: [],
        status: "active",
        closedAt: null,
        paymentCash: 0,
        paymentCard: 0,
        paymentTerminal: 0,
        paymentComp: 0,
        ...(rf ? {} : { guestContact: phone }),
        closedWithoutPayment: false,
        receiptPrinted: false,
        fiscalReceiptPrinted: false,
        tipsCash: 0,
        tipsCard: 0,
        refunded: false,
        refundedAt: null,
      });
      if (table) {
        tx.update(tableRef, { activeSessionIds: [...active, sessionId], status: "occupied" });
      } else {
        tx.set(tableRef, {
          name: "С собой и доставка", x: 0, y: 0, seats: 0, maxOpenSessions: 200,
          activeSessionIds: [sessionId], status: "occupied",
        });
      }
      // Чек «за» гостем: по нему он видит статус и платит онлайн.
      tx.set(t.collection("sessionClaims").doc(sessionId), { uid: decoded.uid, tableId: TAKEAWAY_TABLE, claimedAt: nowTs, source: "app" });
      tx.set(t.collection("guestOrders").doc(), {
        sessionId,
        tableId: TAKEAWAY_TABLE,
        tableName: rf ? label : `${label} · ${name}`,
        clientUid: decoded.uid,
        guestName: rf ? "" : name,
        items: priced.items,
        comment,
        targetPosition: "",
        orderType,
        status: "new",
        createdAt: nowTs,
      });
    });
    return {
      sessionId,
      orderNo: String(orderNo),
      total: round2(total + fee),
      itemsTotal: total,
      deliveryFee: fee,
      ...(delivery ? { etaMin: delivery.etaMin } : {}),
      skipped: priced.banned,
    };
  }

  /** Гость отменяет свой заказ, пока его не подтвердили и не оплатили. */
  async function handleCancel(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, sessionId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    if (typeof sessionId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(sessionId)) throw new HttpError(400, "Не указан заказ");
    const t = tenantRef(tenantId);
    const ref = t.collection("sessions").doc(sessionId);
    const orders = await t.collection("guestOrders").where("sessionId", "==", sessionId).get();
    let problem = null;
    await db().runTransaction(async (tx) => {
      const s = (await tx.get(ref)).data();
      if (!s || s.clientUid !== decoded.uid || s.source !== "app") { problem = [404, "Заказ не найден"]; return; }
      if (s.status !== "active") { problem = [409, "Заказ уже закрыт"]; return; }
      if ((Number(s.guestPaidTotal) || 0) > 0) { problem = [409, "Заказ уже оплачен — для отмены позвоните в заведение"]; return; }
      if (flow.normalize(s.orderType, s.deliveryStatus) !== "new") {
        problem = [409, "Заказ уже готовят — для отмены позвоните в заведение"];
        return;
      }
      const tableRef = t.collection("tables").doc(TAKEAWAY_TABLE);
      const table = (await tx.get(tableRef)).data();
      const nowTs = admin.firestore.Timestamp.now();
      tx.update(ref, {
        status: "cancelled", deliveryStatus: "cancelled", deliveryOpen: false, cancelReason: "Отменён гостем",
        cancelledBy: "guest", cancelledAt: nowTs, closedAt: nowTs,
      });
      if (table) {
        const ids = (table.activeSessionIds || []).map(String).filter((id) => id !== sessionId);
        tx.update(tableRef, { activeSessionIds: ids, status: ids.length ? "occupied" : "free" });
      }
      for (const d of orders.docs) {
        if (d.data().status === "new") tx.update(d.ref, { status: "rejected", rejectReason: "Отменён гостем", handledAt: nowTs, handledBy: "Гость" });
      }
    });
    if (problem) throw new HttpError(problem[0], problem[1]);
    sendJson(res, 200, { ok: true });
  }

  // ------------------------------------------------------------ строка «Доставка»

  /**
   * Заказ подтверждён — строка «Доставка» встаёт в чек (один раз). Пока
   * заказ «Новый», её нет: касса и приложение гостя показывают позиции
   * заявки, пока чек пуст. Отменён — строка не нужна. → true, если добавили.
   */
  async function ensureFee(tenantId, sessionId) {
    const ref = tenantRef(tenantId).collection("sessions").doc(sessionId);
    let added = false;
    await db().runTransaction(async (tx) => {
      const s = (await tx.get(ref)).data();
      if (!s || s.deliveryFeePending !== true) return;
      const st = flow.normalize("delivery", s.deliveryStatus);
      if (st === "new") return;
      const patch = { deliveryFeePending: admin.firestore.FieldValue.delete() };
      const items = Array.isArray(s.orderItems) ? s.orderItems.slice() : [];
      const line = st === "cancelled" ? null : pricing.feeLine(s.delivery && s.delivery.fee, s.delivery && s.delivery.zoneName);
      if (line && !items.some(pricing.isFeeLine)) {
        items.push(line);
        patch.orderItems = items;
        added = true;
      }
      tx.update(ref, patch);
    });
    return added;
  }

  /**
   * Следим за заказами со строкой доставки «в ожидании»: касса подтвердила
   * (статус ушёл с «Новый») — добавляем строку. Подписка на общий запрос по
   * всем заведениям; плюс проверка раз в минуту — на случай пропущенного
   * события (перезапуск шлюза ровно в момент подтверждения).
   */
  function startFeeWatcher() {
    const busy = new Set();
    const handle = (docs) => {
      for (const d of docs) {
        const data = d.data() || {};
        if (flow.normalize("delivery", data.deliveryStatus) === "new") continue;
        const tenantId = d.ref.parent && d.ref.parent.parent ? d.ref.parent.parent.id : "";
        if (!tenantId) continue;
        const key = `${tenantId}/${d.id}`;
        if (busy.has(key)) continue;
        busy.add(key);
        ensureFee(tenantId, d.id)
          .catch((e) => console.error(`delivery fee (${key}): ${e.message}`))
          .finally(() => busy.delete(key));
      }
    };
    const q = () => db().collectionGroup("sessions").where("deliveryFeePending", "==", true);
    let unsub = null;
    try {
      unsub = q().onSnapshot((snap) => handle(snap.docs), (e) => console.error(`delivery fee watch: ${e.message}`));
    } catch (e) {
      console.error(`delivery fee watch: ${e.message}`);
    }
    const timer = setInterval(() => {
      q().get().then((snap) => handle(snap.docs)).catch(() => {});
    }, 60 * 1000);
    if (timer.unref) timer.unref();
    return () => { clearInterval(timer); if (unsub) unsub(); };
  }

  // ------------------------------------------------------------ гостю до заказа

  /**
   * Условия доставки для оформления: цены, районы, время, способы оплаты
   * при получении и id позиций, которые заведение не доставляет. Цена
   * считается на телефоне той же формулой (delivery-pricing.quote), а при
   * заказе — заново на сервере.
   */
  async function handleInfo(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId } = await parseJsonBody(req);
    checkTenantId(tenantId);
    await guestOf(tenantId, decoded.uid);
    const t = tenantRef(tenantId);
    const [settingsDoc, cats, items] = await Promise.all([
      t.collection("settings").doc("delivery").get(),
      t.collection("menuCategories").get(),
      t.collection("menuItems").get(),
    ]);
    const s = pricing.normalizeSettings(settingsDoc.data());
    const catById = Object.fromEntries(cats.docs.map((c) => [c.id, c.data() || {}]));
    const off = items.docs
      .filter((d) => {
        const m = d.data() || {};
        const cat = catById[m.categoryId] || {};
        return pricing.deliveryBlock(m, cat, remoteSaleBanned(m, cat)) !== "";
      })
      .map((d) => d.id);
    // Свои цены позиций в доставке — гость видит их до заказа.
    const prices = {};
    for (const d of items.docs) {
      const own = Number((d.data() || {}).deliveryPrice);
      if (Number.isFinite(own) && own > 0) prices[d.id] = own;
    }
    sendJson(res, 200, {
      fee: s.fee, freeFrom: s.freeFrom, minOrder: s.minOrder, etaMin: s.etaMin,
      zones: pricing.zonesForGuest(s.zones),
      payAtDoor: s.payAtDoor,
      off,
      markupPct: s.markupPct,
      prices,
      byKm: s.byKm,
    });
  }

  /**
   * Цена доставки до точки гостя — сразу, до заказа: гость отметил, где он,
   * и видит цену и расстояние. → {ok, fee, km, etaMin, toFree, short, error}.
   */
  async function handleQuote(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    checkTenantId(body.tenantId);
    await guestOf(body.tenantId, decoded.uid);
    const g = body.geo && typeof body.geo === "object" ? body.geo : null;
    const geo = g && Number.isFinite(Number(g.lat)) && Number.isFinite(Number(g.lng)) && Math.abs(Number(g.lat)) <= 90 && Math.abs(Number(g.lng)) <= 180
      ? { lat: Number(g.lat), lng: Number(g.lng) } : null;
    if (!geo) throw new HttpError(400, "Не указана точка на карте");
    const settings = (await tenantRef(body.tenantId).collection("settings").doc("delivery").get()).data() || {};
    const s = pricing.normalizeSettings(settings);
    const way = s.byKm.on ? await distanceTo(settings, geo) : null;
    const q = pricing.quote(settings, Math.min(1e7, Math.max(0, Number.isFinite(Number(body.itemsTotal)) ? Number(body.itemsTotal) : 0)), String(body.zoneId || ""), { distM: way ? way.m : null, point: geo });
    sendJson(res, 200, {
      ok: q.ok, fee: q.fee ?? null, km: q.km ?? null, byKm: !!way, exact: !!(way && way.exact),
      etaMin: q.etaMin ?? null, toFree: q.toFree || 0, short: q.short || 0, tooFar: q.tooFar === true,
      // Район по точке гостя (районы города по карте): приложение выбирает его само.
      ...(q.autoZone && q.zone ? { zone: q.zone } : {}),
      ...(q.outOfArea ? { outOfArea: true } : {}),
      ...(q.error ? { error: q.error } : {}),
    });
  }

  return { handleCreate, handleCancel, handleInfo, handleQuote, ensureFee, startFeeWatcher };
}

module.exports = { ORDER_CHANNELS, pricedLines, createGuestDelivery, remoteSaleBanned, priceItems, openNow, windowOf, localNow, normalizePhone };
