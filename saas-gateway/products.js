"use strict";
// Что это за товар: подсказка названия по коду с упаковки, когда на складе
// такого кода ещё нет (касса и кабинет, приёмка сканером).
//
//   POST /productHint {tenantId, codes: ["04607001234567", …]} →
//     { items: { "<код>": { name, unit, category, pack, from } } }
//
// Откуда берём, по порядку:
//   chain — такой продукт уже есть на складе другой точки этой же сети;
//   venues — под одним и тем же названием его ведут хотя бы два разных
//            заведения: отдаём только название, единицу и раздел — ни цен,
//            ни остатков, ни того, чьё это;
//   base  — открытая база Open Food Facts (файл goods-base.tsv.gz в
//           поставке, наружу ничего не спрашиваем; лицензия ODbL).
// Подсказка ничего не записывает: название подтверждает человек.
const fs = require("fs");
const path = require("path");
const zlib = require("zlib");

const MAX_CODES = 60;
const COMMON_TTL = 6 * 3600 * 1000;
const num = (v) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };

/** Контрольная цифра GS1. */
function checkDigitOk(s) {
  let sum = 0;
  for (let i = s.length - 2, w = 3; i >= 0; i--, w = 4 - w) sum += (s.charCodeAt(i) - 48) * w;
  return (10 - (sum % 10)) % 10 === s.charCodeAt(s.length - 1) - 48;
}

/** Код, как его хранит касса: штрихкод — 14 цифр с нулями, алкокод — 19. */
const keyOf = (v) => {
  const s = String(v || "").trim();
  return /^\d{8,14}$/.test(s) ? s.padStart(14, "0") : /^\d{4,24}$/.test(s) ? s : "";
};

const CATEGORIES = [
  ["Мороженое", /морожен|пломбир|эскимо/, /ice-cream/],
  ["Пиво", /(^|\s)пив[оа]|сидр|(^|\s)эль(\s|$)|лагер|стаут/, /beers|ciders/],
  ["Алкоголь", /вино(\s|$)|игрист|шампанск|водка|виски|коньяк|ликер|ликёр|джин(\s|$)|(^|\s)ром(\s|$)|текила|вермут|настойк|бренди/, /alcoholic|wines|spirits/],
  ["Напитки", /вода|(^|\s)сок(\s|$)|нектар|морс|квас|кола(\s|$)|coca|pepsi|лимонад|энергет|тоник|газиров|напиток|компот|холодный чай|ice ?tea|смузи/, /en:(beverages|waters|juices|sodas|carbonated-drinks|fruit-juices)[a-z-]*(,|$)/],
  ["Чай и кофе", /(^|\s)чай|кофе|какао|цикорий/, /teas|coffees/],
  ["Соусы", /^(соус|кетчуп|майонез|горчиц|аджик|хрен|уксус)|томатная паста|соус(\s|$)/, /sauces|condiments|ketchup|mayonnaise/],
  ["Сладости", /шоколад|конфет|печень|вафл|торт|пирож|зефир|мармелад|карамел|пряник|халва|батончик|кекс|рулет|варень|джем|мед(\s|$)|мёд(\s|$)|сгущ/, /sweet|confectioner|chocolate|biscuit|desserts|candies|jams/],
  ["Молочное", /молок|кефир|сливк|сметан|творог|творож|йогурт|(^|\s)сыр|ряженк|масло слив|моцарел|пармезан|айран|тан(\s|$)|простокваш/, /dairies|milks|cheeses|yogurts/],
  ["Снеки", /чипс|сухар|орех|орешк|арахис|фисташк|миндал|кешью|семечк|попкорн|снек|крекер|соломк/, /salty-snacks|crisps|nuts|seeds/],
  ["Мясо", /колбас|сосиск|сардель|ветчин|бекон|мяс|говядин|свинин|курин|куриц|индейк|паштет|пельмен|котлет|фарш|тушен|тушён|карбонад/, /meats|sausages|hams/],
  ["Рыба", /рыб|лосос|семг|сёмг|форел|тунец|тунц|кревет|кальмар|икра|сельд|скумбри|шпрот|мидии|краб/, /seafood|fishes/],
  ["Хлеб", /хлеб|батон|лаваш|булочк|багет|тортиль|лепешк|лепёшк/, /breads/],
  ["Овощи и фрукты", /огурц|томат|помидор|картоф|капуст|морков|лук(\s|$)|яблок|банан|фасоль|горошек|кукуруз|оливк|маслин|грибы|шампиньон/, /vegetables|fruits/],
  ["Бакалея", /круп|(^|\s)рис(\s|$)|греч|макарон|спагетти|паста(\s|$)|мука|сахар|(^|\s)соль(\s|$)|хлопья|масло|овсян|каша|мюсли|дрожж|специи|приправ|перец/, /cereals|pastas|groceries|oils|flours/],
];

/** Раздел склада по названию, иначе по меткам базы; не угадали — "". */
function categoryOf(name, tags = "") {
  const s = String(name || "").toLowerCase();
  const byName = CATEGORIES.find(([, re]) => re.test(s));
  if (byName) return byName[0];
  const t = String(tags || "").toLowerCase();
  const byTag = t ? CATEGORIES.find(([, , re]) => re.test(t)) : null;
  return byTag ? byTag[0] : "";
}

function createProducts(deps) {
  const { db, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, scrubText = (s) => s, now = () => Date.now(),
    baseFile = path.join(__dirname, "goods-base.tsv.gz") } = deps;
  const items = (tid) => db().collection("tenants").doc(tid).collection("inventoryItems");

  // База — одной строкой в памяти (≈2,5 МБ) с поиском по отсортированным
  // строкам: словарь на 30 тысяч записей занял бы вчетверо больше. Читается
  // при первом вопросе; час никто не спрашивал — память отдаём.
  let base = null, baseTimer = null;
  function lookupBase(key) {
    if (!/^0\d{13}$/.test(key)) return null;
    if (base === null) {
      try { base = "\n" + zlib.gunzipSync(fs.readFileSync(baseFile)).toString("utf8") + "\n"; } catch (_) { base = ""; }
    }
    clearTimeout(baseTimer);
    baseTimer = setTimeout(() => { base = null; }, 3600 * 1000);
    if (baseTimer.unref) baseTimer.unref();
    const at = base.indexOf(`\n${key.slice(1)}\t`);
    if (at < 0) return null;
    const [, name, category] = base.slice(at + 1, base.indexOf("\n", at + 1)).split("\t");
    return { name, category: category || "", unit: "pcs", from: "base" };
  }

  const codesOf = (d) => [...new Set([keyOf(d.gtin), ...(Array.isArray(d.codes) ? d.codes.map(keyOf) : [])])].filter(Boolean);
  const card = (d, key, from) => {
    const pack = d.codeQty && num(d.codeQty[key]);
    return { name: String(d.name || "").trim().slice(0, 120), category: String(d.category || "").trim().slice(0, 60), unit: String(d.unit || "pcs"), ...(pack > 0 ? { pack } : {}), from };
  };

  // Названия, под которыми товар ведут разные заведения: код → карточка.
  // Собираем раз в 6 часов; одно заведение — не повод показывать всем.
  let common = null;
  async function commonNames() {
    if (common && now() - common.at < COMMON_TTL) return common.map;
    const tenants = await db().collection("tenants").get();
    const found = new Map(); // код → { root → карточка }
    for (const t of tenants.docs) {
      const v = t.data() || {};
      if (v.demo === true || v.isDemo === true || v.deleted || v.status === "deleted") continue;
      const root = v.chainId ? `c_${v.chainId}` : `t_${t.id}`;
      for (const d of (await items(t.id).get()).docs) {
        const data = d.data() || {};
        if (!data.name || data.active === false) continue;
        for (const key of codesOf(data)) {
          if (!/^0\d{13}$/.test(key) || !checkDigitOk(key)) continue; // свои коды и весы у каждого свои
          if (!found.has(key)) found.set(key, new Map());
          if (!found.get(key).has(root)) found.get(key).set(root, card(data, key, "venues"));
        }
      }
    }
    const map = new Map();
    for (const [key, byRoot] of found) {
      if (byRoot.size < 2) continue;
      const votes = new Map();
      for (const c of byRoot.values()) {
        const k = c.name.toLowerCase().replace(/ё/g, "е").replace(/[^a-zа-я0-9]+/g, " ").trim();
        votes.set(k, (votes.get(k) || 0) + 1);
        c.k = k;
      }
      // Показываем то название, которое повторилось; у всех разные — ничьё.
      const best = [...byRoot.values()].filter((c) => votes.get(c.k) >= 2).sort((a, b) => votes.get(b.k) - votes.get(a.k))[0];
      if (!best) continue;
      const { k, pack, ...rest } = best;
      map.set(key, { ...rest, name: scrubText(rest.name) });
    }
    common = { at: now(), map };
    return map;
  }

  async function chainNames(tid, keys) {
    const me = (await db().collection("tenants").doc(tid).get()).data() || {};
    const out = new Map();
    if (!me.chainId) return out;
    const points = (await db().collection("tenants").where("chainId", "==", me.chainId).get()).docs
      .filter((d) => d.id !== tid && !d.data().deleted && d.data().status !== "deleted").slice(0, 50);
    for (const p of points) {
      if (out.size === keys.length) break;
      for (const d of (await items(p.id).get()).docs) {
        const data = d.data() || {};
        if (!data.name || data.active === false) continue;
        for (const key of codesOf(data)) if (keys.includes(key) && !out.has(key)) out.set(key, card(data, key, "chain"));
      }
    }
    return out;
  }

  /** Подсказки по кодам: { код: { name, unit, category, pack?, from } }. */
  async function hints(tid, raw) {
    const keys = [...new Set((Array.isArray(raw) ? raw : []).slice(0, MAX_CODES).map(keyOf).filter(Boolean))];
    if (!keys.length) return {};
    const chain = await chainNames(tid, keys);
    const rest = keys.filter((k) => !chain.has(k));
    const venues = rest.length ? await commonNames() : new Map();
    const out = {};
    for (const k of keys) {
      const hit = chain.get(k) || venues.get(k) || lookupBase(k) || boxHint(k);
      if (hit && hit.name) out[k] = hit;
    }
    return out;
  }

  /** Короб («1460…»): название — по штуке с теми же цифрами. */
  function boxHint(key) {
    if (!/^[1-8]\d{13}$/.test(key)) return null;
    for (let i = 0; i < 10; i++) {
      const one = `0${key.slice(1, 13)}${i}`;
      if (checkDigitOk(one)) { const h = lookupBase(one); return h ? { ...h, box: true } : null; }
    }
    return null;
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
    sendJson(res, 200, { items: await hints(tid, body.codes) });
  }

  return { handle, hints, commonNames };
}

module.exports = { createProducts, checkDigitOk, keyOf, categoryOf, CATEGORIES };
