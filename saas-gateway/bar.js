"use strict";
// «Барная полка» (касса, меню персонала): бутылки на полке по фото.
//
// Касса присылает 1–4 снимка полки или стойки → ИИ заведения читает этикетки
// и возвращает список бутылок с видом напитка (kind — из списка ниже; тот же
// список в lib/services/bar/bar_ingredients.dart). Без ИИ снимок читает
// распознавание на нашем сервере (ocr.js) и отдаёт строки текста — какая это
// бутылка, касса определяет сама по своему справочнику (без токенов).
//
// Как у полки миксов (tobacco.js): разбор долгий, поэтому заданием —
// scanStart → номер, касса спрашивает scanResult раз в несколько секунд.
// Подбор коктейлей, вино к блюду и «Библия бармена» — целиком на кассе, без ИИ.

const crypto = require("crypto");

// Виды напитков и ингредиентов, которые понимает касса (bar_ingredients.dart).
const KINDS = new Set([
  "gin", "vodka", "rum_white", "rum_dark", "rum_spiced", "tequila", "mezcal", "whisky_scotch", "whisky_irish",
  "bourbon", "rye", "whisky_japan", "cognac", "brandy", "calvados", "cachaca", "pisco", "absinthe",
  "triple_sec", "blue_curacao", "amaretto", "coffee_liqueur", "irish_cream", "maraschino", "cacao_white",
  "cacao_dark", "menthe_green", "cassis", "raspberry_liqueur", "peach_schnapps", "elderflower", "melon_liqueur",
  "galliano", "benedictine", "chartreuse_green", "chartreuse_yellow", "drambuie", "hazelnut_liqueur", "limoncello",
  "sambuca", "jagermeister", "apricot_brandy", "cherry_liqueur", "banana_liqueur", "coconut_liqueur", "falernum",
  "vermouth_dry", "vermouth_sweet", "vermouth_bianco", "campari", "aperol", "lillet_blanc", "fernet", "sherry", "port",
  "angostura", "orange_bitters", "peychauds",
  "wine_red_light", "wine_red_full", "wine_white_crisp", "wine_white_rich", "wine_rose", "sparkling", "wine_sweet",
  "beer", "cider",
  "honey_syrup", "grenadine", "orgeat", "agave", "vanilla_syrup", "cinnamon_syrup", "ginger_syrup", "raspberry_syrup",
  "passion_syrup", "coconut_cream", "maple_syrup", "caramel_syrup", "lavender_syrup", "elderflower_syrup",
  "orange_juice", "grapefruit_juice", "pineapple_juice", "cranberry_juice", "tomato_juice", "apple_juice",
  "passion_puree", "strawberry_puree", "mango_puree", "peach_puree",
  "tonic", "cola", "ginger_beer", "ginger_ale", "lemonade", "energy",
  "cream", "milk", "egg_white", "espresso", "mint", "basil", "cucumber", "ginger", "worcestershire", "tabasco",
  "other",
]);

const BAR_AI_PROMPT = [
  "На фото — барная полка или стойка. Перечисли КАЖДУЮ бутылку, банку, пакет сока, сироп, пюре, видные на снимке.",
  "Для каждой: name — название с этикетки, как написано (марка и продукт: «Beefeater London Dry», «Martini Rosso», «Monin Ваниль»);",
  "brand — марка; kind — вид из списка ниже; style — стиль, сорт винограда или выдержка, если видно («Шардоне», «12 лет», «Dry», «Брют»);",
  "volumeMl — объём бутылки в мл, если видно.",
  "kind — строго одно значение из списка: " + [...KINDS].join(", ") + ".",
  "Подсказки: Cointreau/Grand Marnier/triple sec — triple_sec; Kahlua — coffee_liqueur; Baileys — irish_cream; Martini Rosso — vermouth_sweet; Martini Extra Dry/Noilly Prat — vermouth_dry; Martini Bianco — vermouth_bianco;",
  "St-Germain — elderflower; Malibu — coconut_liqueur; Frangelico — hazelnut_liqueur; Jack Daniel's, Jim Beam, Maker's Mark — bourbon; Jameson — whisky_irish; Johnnie Walker, Chivas — whisky_scotch;",
  "вино: лёгкое красное (Пино нуар, Гаме, Кьянти) — wine_red_light, плотное красное (Каберне, Мальбек, Шираз, Мерло, Санджовезе Riserva) — wine_red_full,",
  "свежее белое (Совиньон блан, Рислинг, Пино гриджо, Шабли, Грюнер) — wine_white_crisp, полнотелое белое (Шардоне с выдержкой, Вионье) — wine_white_rich, розовое — wine_rose,",
  "игристое (Prosecco, Cava, Шампанское, брют) — sparkling, десертное и сладкое — wine_sweet, портвейн — port, херес — sherry.",
  "Сиропы Monin/Barinoff/1883 — по вкусу (vanilla_syrup, grenadine, cinnamon_syrup…), непонятный вкус — other.",
  "Предупреждения на этикетке и акцизные марки — не название. Не выдумывай бутылки, которых не видно.",
  "Ответ — только JSON: {\"items\":[{\"name\":\"…\",\"brand\":\"…\",\"kind\":\"…\",\"style\":\"…\",\"volumeMl\":700}]}",
].join("\n");

const MULTI_NOTE = "Снимков несколько: это одна полка с разных сторон или разные полки. Одну и ту же бутылку указывай один раз.";

const TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

function clean(s, max) {
  return String(s == null ? "" : s).replace(/[\u0000-\u001f\u007f<>]/g, " ").replace(/\s+/g, " ").trim().slice(0, max);
}

/** Ответ ИИ → список бутылок (только известные поля и виды, без повторов). */
function itemsFromAi(parsed) {
  const list = parsed && Array.isArray(parsed.items) ? parsed.items : Array.isArray(parsed) ? parsed : [];
  const out = [];
  const seen = new Set();
  for (const x of list.slice(0, 120)) {
    if (!x || typeof x !== "object") continue;
    const name = clean(x.name, 80);
    if (name.length < 2) continue;
    const kind = KINDS.has(String(x.kind || "")) ? String(x.kind) : "";
    const key = `${name.toLowerCase()}|${kind}`;
    if (seen.has(key)) continue;
    seen.add(key);
    const vol = Math.round(Number(x.volumeMl));
    out.push({
      name,
      brand: clean(x.brand, 60),
      kind,
      style: clean(x.style, 60),
      ...(vol >= 20 && vol <= 6000 ? { volumeMl: vol } : {}),
    });
  }
  return out;
}

function createBar(deps) {
  const { verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, aiVendor, aiComplete, extractJson,
    ocr = null, limiter = new Map(), now = () => Date.now() } = deps;
  const jobs = new Map();

  function sweep() {
    const t = now();
    for (const [id, j] of jobs) if (j.at < t - 15 * 60000) jobs.delete(id);
  }

  function scanStart(tid, body) {
    sweep();
    const mine = [...jobs.values()].filter((j) => j.tid === tid && j.status === "running").length;
    if (mine >= 3) throw new HttpError(429, "Уже распознаются три снимка — дождитесь ответа");
    const id = crypto.randomBytes(12).toString("hex");
    const job = { tid, status: "running", at: now() };
    jobs.set(id, job);
    const run = scan(tid, body);
    run.then((r) => { Object.assign(job, { status: "done", items: r.items, lines: r.lines || [], via: r.via, at: now() }); },
      (e) => { Object.assign(job, { status: "failed", error: String((e && e.message) || e).slice(0, 300), at: now() }); });
    return { job: id };
  }

  function scanResult(tid, body) {
    const j = jobs.get(String(body.job || ""));
    if (!j || j.tid !== tid) throw new HttpError(404, "Снимок не найден — сфотографируйте полку ещё раз");
    if (j.status === "running") return { status: "running" };
    // Ответ мог не дойти (обрыв связи) — держим его до конца срока задания.
    if (j.status === "failed") return { status: "failed", error: j.error };
    return { status: "done", items: j.items, lines: j.lines, via: j.via || "ai" };
  }

  async function scan(tid, body) {
    const pages = (Array.isArray(body.pages) && body.pages.length ? body.pages : [body.page]).slice(0, 5);
    if (pages.length > 4) throw new HttpError(400, "Не больше 4 снимков за раз");
    let total = 0;
    for (const page of pages) {
      if (!page || !TYPES.has(page.mediaType) || typeof page.data !== "string" || !/^[A-Za-z0-9+/=]+$/.test(page.data)) {
        throw new HttpError(400, "Нужна фотография JPEG, PNG или WebP");
      }
      total += page.data.length;
    }
    if (total > 960000) throw new HttpError(413, "Фото больше 0,9 МБ — снимите полку ещё раз");
    const t = now();
    const lim = limiter.get(`bar:${tid}`);
    if (!lim || lim.resetAt <= t) limiter.set(`bar:${tid}`, { count: 1, resetAt: t + 3600000 });
    else if (lim.count + 1 > 60) throw new HttpError(429, "За час можно распознать до 60 снимков — продолжите позже");
    else lim.count += 1;

    // Без ИИ: строки текста с этикеток — бутылку по ним определит касса.
    const byOcr = async () => {
      if (!ocr) throw new HttpError(412, "Распознавание снимков на сервере сейчас недоступно — добавьте бутылки вручную");
      const lines = [];
      for (const p of pages) {
        const res = await ocr.readTexts(Buffer.from(String(p.data || ""), "base64"), { preps: ["raw", "edge", "latn"], psm: 11 });
        if (!res) throw new HttpError(412, "Распознавание снимков на сервере сейчас недоступно — добавьте бутылки вручную");
        for (const r of res) for (const l of String(r.text || "").split(/\n+/)) {
          const c = clean(ocr.fixLine ? ocr.fixLine(l) : l, 80);
          if (c.length >= 3 && !lines.includes(c)) lines.push(c);
        }
      }
      if (!lines.length) throw new HttpError(422, "Без ИИ не удалось прочитать этикетки — снимите ближе, этикетками к камере, или добавьте вручную");
      return { items: [], lines: lines.slice(0, 200), via: "ocr" };
    };

    const vendor = body.noAi === true ? null : await aiVendor(tid);
    if (!vendor) return byOcr();
    let parsed;
    try {
      const text = await aiComplete(vendor, {
        system: "Ты бармен-сомелье и внимательно читаешь этикетки бутылок. Отвечай только JSON.",
        content: [
          { type: "text", text: [BAR_AI_PROMPT, pages.length > 1 ? MULTI_NOTE : ""].filter(Boolean).join("\n\n") },
          ...pages.map((page) => ({ type: "image", mediaType: page.mediaType, data: page.data })),
        ],
        maxTokens: 4000, heavy: true,
      });
      parsed = extractJson(text);
    } catch (e) {
      try { return await byOcr(); } catch (_) { /* ниже — ошибка ИИ */ }
      throw new HttpError(502, `ИИ не распознал полку: ${String(e.message || e).slice(0, 160)}`);
    }
    const items = itemsFromAi(parsed);
    if (!items.length) {
      try { return await byOcr(); } catch (_) { /* ниже */ }
      throw new HttpError(422, "Не удалось прочитать бутылки — снимите ближе и при хорошем свете");
    }
    return { items, via: "ai" };
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req, 1048576);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    // Полку снимает бармен с кассы — устройство кассы тоже «сотрудник».
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "manager", "employee"]);
    const action = String(body.action || "scanStart");
    if (action === "scanStart") return sendJson(res, 200, scanStart(tid, body));
    if (action === "scanResult") return sendJson(res, 200, scanResult(tid, body));
    throw new HttpError(400, "Неизвестное действие");
  }

  return { handle, scan, scanStart, scanResult, jobs };
}

module.exports = { createBar, itemsFromAi, KINDS, BAR_AI_PROMPT };
