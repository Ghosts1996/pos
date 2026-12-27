// Приход по накладной: УПД (универсальный передаточный документ) в XML —
// так его выгружают системы ЭДО (Диадок, СБИС, Контур и другие) и присылают
// поставщики. Здесь — только разбор и расчёты, без браузера и базы: файл →
// поставщик, номер, дата и строки товаров; сопоставление строк с позициями
// склада; перевод количества в единицы склада; средняя цена закупки.

/** Текст XML из байтов файла: кодировка из пролога (у ЭДО — windows-1251). */
export function decodeXml(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const head = new TextDecoder('latin1').decode(u8.slice(0, 200));
  const enc = (/encoding\s*=\s*["']([^"']+)["']/i.exec(head) || [])[1] || 'utf-8';
  try {
    return new TextDecoder(enc.toLowerCase()).decode(u8);
  } catch (_) {
    return new TextDecoder('utf-8').decode(u8);
  }
}

const ENT = { quot: '"', amp: '&', lt: '<', gt: '>', apos: "'" };
const unescapeXml = (s) => String(s || '').replace(/&(#x[0-9a-f]+|#\d+|quot|amp|lt|gt|apos);/gi, (_, e) => {
  if (e[0] === '#') return String.fromCodePoint(e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
  return ENT[e.toLowerCase()] || '';
});

/** Атрибуты тега: <Тег А="1" Б="2"> → { А: '1', Б: '2' }. */
function attrs(tag) {
  const out = {};
  for (const m of tag.matchAll(/([\p{L}\p{N}_.:-]+)\s*=\s*("([^"]*)"|'([^']*)')/gu)) out[m[1]] = unescapeXml(m[3] ?? m[4] ?? '');
  return out;
}
const firstTag = (xml, name) => {
  const m = new RegExp(`<${name}(\\s[^>]*)?\\/?>`, 'u').exec(xml);
  return m ? attrs(m[0]) : null;
};
const num = (v) => {
  const n = Number(String(v ?? '').replace(/\s/g, '').replace(',', '.'));
  return Number.isFinite(n) ? n : 0;
};

// Коды ОКЕИ и подписи единиц → единицы склада кассы (g, kg, ml, l, pcs).
const OKEI = { '163': 'g', '166': 'kg', '111': 'ml', '112': 'l', '796': 'pcs', '778': 'pcs', '736': 'pcs', '839': 'pcs', '715': 'pcs', '868': 'pcs', '870': 'pcs' };
export function unitFrom(okei, label) {
  if (OKEI[String(okei || '').trim()]) return OKEI[String(okei).trim()];
  const l = String(label || '').toLowerCase().replace(/[.\s]/g, '');
  if (/^(кг|килограмм)/.test(l)) return 'kg';
  if (/^(г|гр|грамм)$/.test(l)) return 'g';
  if (/^(л|литр|дм3)/.test(l)) return 'l';
  if (/^(мл|миллилитр|см3)/.test(l)) return 'ml';
  if (/^(шт|штук|бут|бутыл|уп|упак|пач|пачк|бан|банк|кор|коробк|рул|компл|набор|пар)/.test(l)) return 'pcs';
  return '';
}

/**
 * Разбор УПД (формат ФНС 5.01–5.03): номер и дата, поставщик, строки.
 * Цена строки — за единицу накладной с НДС (себестоимость заведения).
 * → { number, date, supplier: { name, inn }, lines: [{ n, name, qty, unit, unitLabel, price, sum, vat }], total }
 */
export function parseUpd(xml) {
  const text = String(xml || '');
  if (!/<Файл[\s>]/u.test(text) || !/<СведТов[\s>]/u.test(text)) {
    throw new Error('Это не УПД: в файле нет строк товаров. Выгрузите из ЭДО именно XML-файл УПД (не PDF и не картинку).');
  }
  const head = firstTag(text, 'СвСчФакт') || firstTag(text, 'СвДокПТПрКорр') || {};
  const number = head.НомерСчФ || head.НомерДок || head.НомСчФ || '';
  const date = head.ДатаСчФ || head.ДатаДок || '';
  // Поставщик — первый блок СвПрод: организация или ИП.
  const prodBlock = (/<СвПрод[\s>][\s\S]*?<\/СвПрод>/u.exec(text) || [''])[0];
  let supplier = { name: '', inn: '' };
  const ul = firstTag(prodBlock, 'СвЮЛУч');
  const ip = firstTag(prodBlock, 'СвИП');
  if (ul) supplier = { name: ul.НаимОрг || '', inn: ul.ИННЮЛ || '' };
  else if (ip) {
    const fio = firstTag(prodBlock, 'ФИО') || {};
    supplier = { name: ['ИП', fio.Фамилия, fio.Имя, fio.Отчество].filter(Boolean).join(' '), inn: ip.ИННФЛ || '' };
  }
  const lines = [];
  for (const m of text.matchAll(/<СведТов(\s[^>]*)?\/?>/gu)) {
    const a = attrs(m[0]);
    // Коды товара лежат внутри строки: до её закрывающего тега.
    const end = m[0].endsWith('/>') ? -1 : text.indexOf('</СведТов>', m.index);
    const inner = end > 0 ? text.slice(m.index + m[0].length, end) : '';
    const qty = num(a.КолТов);
    const name = String(a.НаимТов || '').replace(/\s+/g, ' ').trim();
    if (!name || !(qty > 0)) continue;
    const withVat = num(a.СтТовУчНал);
    const noVat = num(a.СтТовБезНДС);
    const rate = (/(\d+)/.exec(String(a.НалСт || '')) || [])[1];
    const sum = withVat > 0 ? withVat : noVat > 0 ? noVat * (1 + (rate ? Number(rate) / 100 : 0)) : num(a.ЦенаТов) * qty;
    lines.push({
      n: Number(a.НомСтр) || lines.length + 1,
      name, qty,
      unit: unitFrom(a.ОКЕИ_Тов, a.НаимЕдИзм),
      unitLabel: a.НаимЕдИзм || '',
      price: Math.round((sum / qty) * 100) / 100,
      sum: Math.round(sum * 100) / 100,
      vat: a.НалСт || '',
      codes: lineCodes(inner),
    });
  }
  if (!lines.length) throw new Error('В накладной нет строк с количеством — проверьте файл.');
  return { number, date, supplier, lines, total: Math.round(lines.reduce((s, l) => s + l.sum, 0) * 100) / 100 };
}

// ------------------------------------------------------------ коды товара

const checkOk = (s) => {
  let sum = 0;
  for (let i = s.length - 2, w = 3; i >= 0; i--, w = 4 - w) sum += Number(s[i]) * w;
  return (10 - (sum % 10)) % 10 === Number(s[s.length - 1]);
};
/** Штрихкод, как его хранит касса (14 цифр с нулями); '' — это не штрихкод, а артикул. */
const barcodeKey = (v) => {
  const s = String(v || '').trim();
  return [8, 12, 13, 14].includes(s.length) && /^\d+$/.test(s) && !/^0+$/.test(s) && checkOk(s) ? s.padStart(14, '0') : '';
};
/**
 * Штрихкоды строки накладной: из кодов «Честного знака» (КИЗ), поля ГТИН, кода
 * товара и дополнительных сведений («Штрихкод», EAN). Код короба не берём:
 * сколько в нём штук, в накладной не сказано.
 */
function lineCodes(inner) {
  const out = new Set();
  const add = (v) => { const k = barcodeKey(v); if (k && k[0] === '0') out.add(k); };
  for (const m of inner.matchAll(/<КИЗ>\s*([^<]+?)\s*<\/КИЗ>/gu)) {
    const g = /^\(?01\)?(\d{14})\(?21/.exec(m[1]) || /^(\d{14})[^\d]/.exec(m[1]) || /^(\d{14})\S{7}\S{0,8}$/.exec(m[1]);
    if (g) add(g[1]);
  }
  for (const m of inner.matchAll(/<ДопСведТов(\s[^>]*)?\/?>/gu)) { const a = attrs(m[0]); add(a.ГТИН); add(a.GTIN); add(a.КодТов); }
  for (const m of inner.matchAll(/<ИнфПолФХЖ2(\s[^>]*)?\/?>/gu)) {
    const a = attrs(m[0]);
    if (/штрих|gtin|гтин|ean|barcode/iu.test(a.Идентиф || '')) add(a.Значен);
  }
  return [...out].slice(0, 20);
}

/** Все коды продукта склада в том же виде. */
export const itemCodes = (it) => [...new Set([it?.gtin, ...(Array.isArray(it?.codes) ? it.codes : [])]
  .filter((c) => typeof c === 'string' && c.trim()).map((c) => (/^\d{8,14}$/.test(c.trim()) ? c.trim().padStart(14, '0') : c.trim())))];

// ------------------------------------------------------------ единицы

/// Цена закупки до копейки: ровно полкопейки — всегда вверх, как costKop в
/// кассе и r2 на сервере (stock.js).
export const costKop = (v) => Math.round(v * (100 + 1e-10)) / 100;
const BASE = { g: ['mass', 1], kg: ['mass', 1000], ml: ['vol', 1], l: ['vol', 1000], pcs: ['pcs', 1] };
/** Количество из единиц накладной в единицы склада; null — несовместимы (кг и штуки). */
export function convertQty(qty, from, to) {
  const a = BASE[from];
  const b = BASE[to];
  if (!a || !b || a[0] !== b[0]) return null;
  return (qty * a[1]) / b[1];
}
/** Единица цены склада: за кг, литр или штуку (как InventoryUnit.priceUnit в кассе). */
export const priceUnit = (u) => (u === 'g' ? 'kg' : u === 'ml' ? 'l' : u);

/** Цена закупки за единицу цены склада (₽/кг, ₽/л, ₽/шт) из цены строки за её единицу. */
export function costPerPriceUnit(line, itemUnit) {
  const pu = priceUnit(itemUnit);
  const perOne = convertQty(1, line.unit || itemUnit, pu);
  if (!perOne) return 0;
  return costKop(eachOf(line) / perOne);
}

/** Сумма строки с бумаги; количество или цену в предпросмотре поправили — по ним. */
export function lineTotalOf(l) {
  const own = l.qty * l.price, sum = Number(l.sum) || 0;
  return Math.round((sum > 0 && Math.abs(sum - own) <= l.qty * 0.005 + 0.011 ? sum : own + 1e-9) * 100) / 100;
}

/** Цена единицы — от суммы строки: у округлённой копейки расходятся. */
const eachOf = (l) => (Number(l.sum) > 0 && l.qty > 0 ? lineTotalOf(l) / l.qty : l.price);

/** Объём или вес одной штуки из названия: «Виски 0,7 л» → [0.7, 'l']; «6×0,5 л» — не угадываем. */
function packFromName(name) {
  const s = String(name || '').toLowerCase();
  if (/\d\s*[xх×*]\s*\d/u.test(s)) return null;
  const all = [...s.matchAll(/(\d+(?:[.,]\d+)?)\s*(мл|л|кг|гр|г)(?![а-яёa-z])/gu)];
  if (all.length !== 1) return null;
  const v = Number(all[0][1].replace(',', '.'));
  return v > 0 ? [v, { мл: 'ml', л: 'l', кг: 'kg', гр: 'g', г: 'g' }[all[0][2]]] : null;
}

/**
 * Сколько продукта склада в одной единице строки накладной. Поставщик пишет
 * «6 шт», а виски ведут в литрах: берём, сколько касса запомнила для этого
 * кода, иначе объём из названия. null — перевести нельзя.
 */
export function perLineUnit(line, item) {
  const direct = convertQty(1, line.unit || item.unit, item.unit);
  if (direct !== null) return direct;
  if (line.unit !== 'pcs') return null;
  const known = (line.codes || []).map((c) => Number(item.codeQty?.[c])).find((v) => v > 0);
  if (known) return known;
  const pack = packFromName(line.name) || packFromName(item.name);
  return pack ? convertQty(pack[0], pack[1], item.unit) : null;
}
const r6 = (v) => Math.round(v * 1e6) / 1e6;
/** Количество строки в единицах продукта; null — несовместимы. */
export function lineQtyFor(line, item) {
  const per = perLineUnit(line, item);
  return per === null ? null : r6(line.qty * per);
}
/** Цена закупки продукта (₽ за кг, литр, штуку) по этой строке. */
export function lineCostFor(line, item) {
  const per = perLineUnit(line, item);
  const inPrice = per ? convertQty(per, item.unit, priceUnit(item.unit)) : 0;
  return inPrice > 0 ? costKop(eachOf(line) / inPrice) : 0;
}

/** Средняя цена закупки после прихода (средневзвешенная, как в учёте). */
export function averageCost(oldQty, oldCost, addQty, addCost) {
  if (!(addCost > 0)) return oldCost || 0;
  if (!(oldQty > 0) || !(oldCost > 0)) return costKop(addCost);
  return costKop((oldQty * oldCost + addQty * addCost) / (oldQty + addQty));
}

// ------------------------------------------------------------ сопоставление

const STOP = new Set(['и', 'в', 'с', 'для', 'по', 'на', 'гост', 'ту', 'шт', 'кг', 'г', 'л', 'мл', 'упак', 'уп', 'бут']);
const words = (s) => String(s || '').toLowerCase().replace(/ё/g, 'е').replace(/["«»'(),.;:%/\\+-]/g, ' ')
  .split(/\s+/).filter((w) => w.length > 1 && !STOP.has(w) && !/^\d+([.,]\d+)?(г|гр|кг|л|мл|шт)?$/.test(w));
// Основа слова — первые пять букв: «стаканы» и «стакан», «бумажные» и «бумажный» совпадут.
const stem = (w) => w.slice(0, 5);

/** Похожесть названий 0…1: общие слова (по основе) к числу слов короче из двух. */
export function similarity(a, b) {
  return simPair(a, b)[0];
}
// [похожесть, полнота]: полнота — общие слова к числу слов длиннее из двух;
// при равной похожести «Молоко Зорька» точнее, чем просто «Молоко».
function simPair(a, b) {
  const A = new Set(words(a).map(stem));
  const B = new Set(words(b).map(stem));
  if (!A.size || !B.size) return [0, 0];
  let common = 0;
  for (const w of A) if (B.has(w)) common++;
  return [common / Math.min(A.size, B.size), common / Math.max(A.size, B.size)];
}

/**
 * Позиция склада для строки. Код точнее любого названия — он первый. Нет кода
 * — похожее имя; при равной похожести выигрывает та же единица измерения.
 */
export function matchItem(line, items, threshold = 0.6) {
  const live = (items || []).filter((it) => it && it.active !== false && perLineUnit(line, it) !== null);
  const codes = new Set(line.codes || []);
  const hit = codes.size ? live.find((it) => itemCodes(it).some((c) => codes.has(c))) : null;
  if (hit) return { id: hit.id, score: 1, full: 1, byCode: true };
  let best = null;
  for (const it of live) {
    const [s, full] = simPair(line.name, it.name);
    const same = !line.unit || convertQty(1, line.unit, it.unit) !== null ? 1 : 0;
    if (s < threshold) continue;
    if (!best || same > best.same || (same === best.same && (s > best.score || (s === best.score && full > best.full)))) best = { id: it.id, score: s, full, same };
  }
  return best;
}

/**
 * Коды строки, которые запомнить за продуктом [id]: без тех, что уже у него
 * или у другого действующего продукта.
 */
export function newCodes(line, id, items) {
  const taken = new Set((items || []).filter((it) => it.id === id || it.active !== false).flatMap(itemCodes));
  return (line.codes || []).filter((c) => !taken.has(c));
}
