// Перенос данных «всей базой»: выгрузка прежней кассы целиком — архив,
// JSON или XML из её API, SQL-дамп, файлы DBF, база SQLite, — а не по одной
// таблице Excel. Здесь только чтение и связывание: из любой выгрузки
// получаются листы «строки × столбцы», дальше их разбирает import-core.js
// (меню, склад, техкарты, сотрудники, карты). Без внешних библиотек, работает
// в браузере и в Node (тесты).
//
// Связывание: в базах техкарта ссылается на продукт номером (product_id,
// productId, uuid), а не названием. Номера заменяем названиями из таблицы,
// где у этого номера есть название, — так техкарты и склад сходятся с меню.
//
// Законность: выгрузку делает сам владелец (или прежний поставщик по его
// просьбе) — это данные его заведения. К чужим серверам и программам мы не
// подключаемся: файл читается в браузере владельца.

import { readTable, decodeText, unzip, parseUnit, findHeader, guessKind, guessMapping } from './import-core.js';

export const MAX_TABLE_ROWS = 20000;
const MAX_TABLES = 300;
const MAX_COLS = 60;

// ---------------------------------------------------------------- заголовки

/** «assembledProductId», «product_name», «[Name]» → «assembled product id», «product name», «name». */
export function humanHeader(h) {
  return String(h ?? '')
    .replace(/^[\[`"']+|[\]`"']+$/g, '')
    .replace(/([a-zа-яё0-9])([A-ZА-ЯЁ])/g, '$1 $2')
    .replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2')
    .replace(/[_.\-/]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .toLowerCase();
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const NAME_HEADERS = ['name', 'title', 'наименование', 'название', 'product name', 'ingredient name', 'dish name', 'item name', 'good name', 'category name', 'group name', 'fio', 'фио', 'имя'];
const ID_HEADERS = new Set(['id', 'uuid', 'guid', 'ид', 'код', 'ident', 'rowid', 'sifr', 'код номенклатуры']);

const tableStem = (name) => humanHeader(name).split(' ').pop()
  .replace(/ies$/, 'y').replace(/(ses|xes)$/, (m) => m.slice(0, 2)).replace(/s$/, '');

/** Таблица из объектов → лист: столбцы — ключи в порядке появления. */
function sheetOf(name, objects) {
  const cols = [];
  const seen = new Set();
  for (const o of objects) for (const k of Object.keys(o)) if (!seen.has(k) && cols.length < MAX_COLS) { seen.add(k); cols.push(k); }
  const rows = [cols, ...objects.slice(0, MAX_TABLE_ROWS).map((o) => cols.map((c) => (o[c] == null ? '' : String(o[c]))))];
  return { name, rows };
}

// ---------------------------------------------------------------- JSON / XML

const isObj = (v) => v != null && typeof v === 'object' && !Array.isArray(v);
const PRICE_KEY = /price|цена|spot/i;
// Вложенные списки, которые не номенклатура и не состав: добавки, размеры, налоги, фото.
const SKIP_CHILD = /modif|addon|добав|option|size|tax|barcode|image|photo|picture|tag|label/i;
const COMPOSITION_KEY = /ingred|item|component|composition|structure|состав|ингред|recipe|techcard|техкарт|chart|line/i;
const GROUP_PATH = /group|categor|folder|раздел|групп|категор|папк|section/i;

/** Цена из вложенного объекта: {currentPrice: 250}, [{price: {currentPrice}}],
 *  или карта цен по точкам {"1": "25000"} — в такой карте цены в копейках. */
function priceFrom(v, key = '', depth = 0) {
  if (depth > 4 || v == null) return null;
  if (typeof v === 'number') return Number.isFinite(v) ? v : null;
  if (typeof v === 'string') {
    const n = Number(v.replace(',', '.').replace(/\s/g, ''));
    return v.trim() && Number.isFinite(n) ? n : null;
  }
  if (Array.isArray(v)) {
    for (const x of v) {
      const p = priceFrom(x, key, depth + 1);
      if (p != null) return /spot/i.test(key) && p >= 1000 ? p / 100 : p;
    }
    return null;
  }
  const keys = Object.keys(v);
  if (keys.length && keys.every((k) => /^\d+$/.test(k))) {
    // Карта цен по точкам — в копейках (от 10 ₽ это уже ≥ 1000).
    for (const k of keys) { const p = priceFrom(v[k], '', depth + 1); if (p != null) return p >= 1000 ? p / 100 : p; }
    return null;
  }
  for (const k of ['currentPrice', 'current_price', 'price', 'value', 'amount', 'sum']) {
    if (k in v) { const p = priceFrom(v[k], k, depth + 1); if (p != null) return p; }
  }
  return null;
}

/** Плоские поля объекта: вложенные объекты — «родитель поле», массивы
 *  простых значений — через запятую, массивы объектов — отдельные таблицы. */
function flatten(obj, prefix = '', out = {}, depth = 0) {
  for (const [k, v] of Object.entries(obj)) {
    const key = prefix ? `${prefix} ${k}` : k;
    if (v == null || typeof v !== 'object') out[key] = v == null ? '' : v;
    else if (PRICE_KEY.test(k) && (isObj(v) || (Array.isArray(v) && v.some(isObj)))) {
      const p = priceFrom(v, k);
      if (p != null) out[prefix ? `${prefix} price` : 'price'] = p;
    } else if (Array.isArray(v)) {
      if (!v.some(isObj) && v.length) out[key] = v.join(', ');
    } else if (depth < 2) flatten(v, key, out, depth + 1);
  }
  return out;
}

const NAME_KEYS = ['name', 'title', 'product_name', 'productName', 'dish_name', 'ingredient_name', 'category_name', 'group_name', 'наименование', 'название'];
function labelOf(o) {
  for (const k of NAME_KEYS) if (o[k] != null && typeof o[k] !== 'object' && String(o[k]).trim()) return String(o[k]).trim();
  // Без названия — номер, лучше «чей» (assembledProductId), чем свой (id).
  const ids = Object.keys(o).filter((k) => /id$|^id|uuid|guid/i.test(k) && o[k] != null && typeof o[k] !== 'object');
  const best = ids.find((k) => /product|dish|item|good|блюд|товар/i.test(k)) || ids.find((k) => /^(id|uuid|guid)$/i.test(k)) || ids[0];
  return best ? String(o[best]) : '';
}

/** Любой JSON → таблицы. Массив объектов — таблица; вложенный массив
 *  объектов — дочерняя таблица со столбцом родителя: состав у блюда
 *  («Блюдо»), товары в группе («Категория»), иначе «Родитель». */
export function tablesFromJson(root, base = 'data') {
  const tables = new Map();
  const add = (name, row) => {
    let t = tables.get(name);
    if (!t) { if (tables.size >= MAX_TABLES) return; t = []; tables.set(name, t); }
    if (t.length < MAX_TABLE_ROWS) t.push(row);
  };
  const walk = (node, path, parent, depth) => {
    if (depth > 12 || node == null || typeof node !== 'object') return;
    if (Array.isArray(node)) {
      const objs = node.filter(isObj);
      if (!objs.length) return;
      const key = path.split('/').pop();
      for (const o of objs) {
        const row = {};
        if (parent) {
          const col = GROUP_PATH.test(parent.path) && !COMPOSITION_KEY.test(parent.path.split('/').pop()) ? 'Категория'
            : COMPOSITION_KEY.test(key) ? 'Блюдо' : 'Родитель';
          row[col] = parent.label;
        }
        Object.assign(row, flatten(o));
        add(path, row);
        const me = { label: labelOf(o), path };
        for (const [k, v] of Object.entries(o)) {
          if (SKIP_CHILD.test(k)) continue;
          if (Array.isArray(v) && v.some(isObj) && !(PRICE_KEY.test(k) && !COMPOSITION_KEY.test(k))) walk(v, `${path}/${k}`, me, depth + 1);
          else if (isObj(v)) for (const [k2, v2] of Object.entries(v)) if (Array.isArray(v2) && v2.some(isObj)) walk(v2, `${path}/${k}/${k2}`, me, depth + 1);
        }
      }
      return;
    }
    const entries = Object.entries(node);
    // Карта «номер → объект» ({"12": {...}, "13": {...}}) — тоже таблица.
    if (entries.length > 1 && entries.every(([k, v]) => /^[\w-]+$/.test(k) && isObj(v)) && entries.every(([k]) => /^\d+$|^[0-9a-f-]{36}$/i.test(k))) {
      walk(entries.map(([k, v]) => ({ id: k, ...v })), path, parent, depth);
      return;
    }
    for (const [k, v] of entries) walk(v, path ? `${path}/${k}` : k, parent, depth + 1);
  };
  walk(root, base, null, 0);
  return [...tables].filter(([, rows]) => rows.length).map(([name, rows]) => sheetOf(name, rows));
}

/** Простой разбор XML в дерево: {name, attrs, children, text}. */
export function parseXml(text) {
  const root = { name: '#root', attrs: {}, children: [], text: '' };
  const stack = [root];
  const ent = (s) => s.replace(/&(#x?[0-9a-f]+|amp|lt|gt|quot|apos);/gi, (m, e) => {
    if (e[0] === '#') return String.fromCodePoint(e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
    return { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" }[e.toLowerCase()];
  });
  const re = /<!\[CDATA\[([\s\S]*?)\]\]>|<!--[\s\S]*?-->|<\?[\s\S]*?\?>|<!DOCTYPE[^>]*>|<\/\s*([^\s>]+)\s*>|<([^\s/>!?]+)((?:\s+[^\s=]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>|([^<]+)/gi;
  let m;
  let guard = 0;
  while ((m = re.exec(text)) && guard++ < 5_000_000) {
    const top = stack[stack.length - 1];
    if (m[1] != null) top.text += m[1];
    else if (m[2]) { if (stack.length > 1) stack.pop(); }
    else if (m[3]) {
      const attrs = {};
      for (const a of m[4].matchAll(/([^\s=]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) attrs[a[1].replace(/^.*:/, '')] = ent(a[2] ?? a[3]);
      const node = { name: m[3].replace(/^.*:/, ''), attrs, children: [], text: '' };
      top.children.push(node);
      if (!m[5]) stack.push(node);
    } else if (m[6] != null && m[6].trim()) top.text += ent(m[6]);
  }
  return root;
}

/** Дерево XML → объект как JSON: повторяющиеся элементы — массив. */
function xmlToJs(node) {
  const kids = node.children;
  if (!kids.length) {
    const t = node.text.trim();
    return Object.keys(node.attrs).length ? { ...node.attrs, ...(t ? { value: t } : {}) } : t;
  }
  const names = new Set(kids.map((k) => k.name));
  // Список однотипных записей: <products><product>…</product>…</products>.
  if (names.size === 1 && (kids.length > 1 || kids[0].children.length)) {
    const list = kids.map(xmlToJs);
    return Object.keys(node.attrs).length ? { ...node.attrs, [kids[0].name]: list } : list;
  }
  const o = { ...node.attrs };
  const count = {};
  for (const k of kids) count[k.name] = (count[k.name] || 0) + 1;
  for (const k of kids) {
    const v = xmlToJs(k);
    if (count[k.name] > 1) (o[k.name] = Array.isArray(o[k.name]) ? o[k.name] : []).push(v);
    else o[k.name] = v;
  }
  return o;
}

export function tablesFromXml(text, base = 'xml') {
  const root = parseXml(text);
  const top = root.children.length === 1 ? root.children[0] : root;
  return tablesFromJson({ [top.name === '#root' ? base : top.name]: xmlToJs(top) }, base);
}

// ---------------------------------------------------------------- SQL-дамп

const unq = (s) => String(s).trim().replace(/^[\[`"]|[\]`"]$/g, '');
const tableName = (s) => unq(String(s).trim().split('.').pop());

/** Значения в скобках после VALUES: строки в '…' (с '' и \'), N'…', числа, NULL. */
function readTuples(text, i) {
  const tuples = [];
  const n = text.length;
  while (i < n) {
    while (i < n && /[\s,]/.test(text[i])) i++;
    if (text[i] !== '(') break;
    i++;
    const vals = [];
    let cur = '';
    let quoted = false;
    let any = false;
    for (; i < n; i++) {
      const ch = text[i];
      if (ch === "'") {
        if (!quoted && !cur.trim()) cur = '';
        quoted = true;
        any = true;
        i++;
        for (; i < n; i++) {
          if (text[i] === '\\' && i + 1 < n) { const e = text[++i]; cur += e === 'n' ? '\n' : e === 't' ? '\t' : e === 'r' ? '' : e === '0' ? '' : e; continue; }
          if (text[i] === "'") { if (text[i + 1] === "'") { cur += "'"; i++; continue; } break; }
          cur += text[i];
        }
        continue;
      }
      if (ch === ',' || ch === ')') {
        const raw = quoted ? cur : cur.trim();
        vals.push(!quoted && /^null$/i.test(raw) ? '' : raw);
        cur = '';
        quoted = false;
        any = false;
        if (ch === ')') { i++; break; }
        continue;
      }
      if (ch === '(' && !any) { // функция: CAST(…), N'…' уже выше
        let depth = 1;
        cur += ch;
        for (i++; i < n && depth; i++) { cur += text[i]; if (text[i] === '(') depth++; else if (text[i] === ')') depth--; }
        i--;
        continue;
      }
      if (!quoted && ch === 'N' && text[i + 1] === "'" && !cur.trim()) continue;
      cur += ch;
    }
    tuples.push(vals);
    if (tuples.length >= MAX_TABLE_ROWS) break;
  }
  return { tuples, end: i };
}

/** Столбцы из CREATE TABLE: имена, без ограничений (PRIMARY KEY, CONSTRAINT…). */
export function createColumns(sql) {
  const open = sql.indexOf('(');
  if (open < 0) return [];
  let depth = 0;
  let cur = '';
  const parts = [];
  for (let i = open + 1; i < sql.length; i++) {
    const ch = sql[i];
    if (ch === '(') depth++;
    if (ch === ')') { if (depth === 0) { parts.push(cur); break; } depth--; }
    if (ch === ',' && depth === 0) { parts.push(cur); cur = ''; continue; }
    cur += ch;
  }
  return parts.map((p) => p.trim()).filter((p) => p && !/^(primary|key|unique|constraint|index|foreign|check|fulltext|spatial|exclude)\b/i.test(p))
    .map((p) => {
      const m = p.match(/^(\[[^\]]+\]|`[^`]+`|"[^"]+"|\S+)/);
      return { name: unq(m ? m[1] : p), rowidAlias: /^\S+\s+integer\s+primary\s+key/i.test(p) };
    });
}

/** SQL-дамп (MySQL, PostgreSQL, MS SQL, SQLite) → таблицы из INSERT и COPY. */
export function tablesFromSql(text) {
  const cols = new Map();
  const data = new Map();
  for (const m of text.matchAll(/create\s+table\s+(?:if\s+not\s+exists\s+)?((?:[\[`"]?[\w$ ]+[\]`"]?\.)*[\[`"]?[^\s(\]`"]+[\]`"]?)\s*\(/gi)) {
    const end = text.indexOf(';', m.index);
    const goEnd = text.slice(m.index, end < 0 ? undefined : end).search(/\n\s*go\s*\n/i);
    const body = text.slice(m.index, goEnd > 0 ? m.index + goEnd : end < 0 ? undefined : end + 1);
    cols.set(tableName(m[1]).toLowerCase(), createColumns(body.slice(body.indexOf('(') - 0)).map((c) => c.name));
  }
  const push = (t, header, rows) => {
    const key = tableName(t).toLowerCase();
    let d = data.get(key);
    if (!d) { if (data.size >= MAX_TABLES) return; d = { name: tableName(t), header, rows: [] }; data.set(key, d); }
    if (!d.header.length && header.length) d.header = header;
    for (const r of rows) if (d.rows.length < MAX_TABLE_ROWS) d.rows.push(r);
  };
  const ins = /insert\s+(?:ignore\s+)?(?:into\s+)?((?:[\[`"]?[\w$ ]+[\]`"]?\.)*[\[`"]?[^\s(\]`"]+[\]`"]?)\s*(\(([^)]*)\))?\s*values\s*/gi;
  let m;
  while ((m = ins.exec(text))) {
    const header = m[3] ? m[3].split(',').map(unq) : [];
    const { tuples, end } = readTuples(text, ins.lastIndex);
    ins.lastIndex = Math.max(end, ins.lastIndex);
    push(m[1], header, tuples);
  }
  // PostgreSQL pg_dump: COPY t (a, b) FROM stdin; … \.
  for (const c of text.matchAll(/copy\s+((?:[\w"]+\.)?[\w"]+)\s*\(([^)]*)\)\s+from\s+stdin;?\r?\n([\s\S]*?)\r?\n\\\./gi)) {
    const rows = c[3].split(/\r?\n/).map((l) => l.split('\t').map((v) => (v === '\\N' ? '' : v.replace(/\\t/g, '\t').replace(/\\n/g, '\n').replace(/\\\\/g, '\\'))));
    push(c[1], c[2].split(',').map(unq), rows);
  }
  return [...data.values()].map((d) => {
    const header = d.header.length ? d.header : (cols.get(d.name.toLowerCase()) || d.rows[0]?.map((_, i) => `Столбец ${i + 1}`) || []);
    return { name: d.name, rows: [header, ...d.rows] };
  }).filter((s) => s.rows.length > 1);
}

// ---------------------------------------------------------------- DBF

/** Кодировка DBF: по байту языка, иначе по тексту (DOS 866 или Windows-1251). */
function dbfDecoder(u8, lang, start, end) {
  if ([0x65, 0x26, 0x66, 0x64].includes(lang)) return new TextDecoder('ibm866');
  if ([0xc9, 0x57].includes(lang)) return new TextDecoder('windows-1251');
  let dos = 0;
  let win = 0;
  for (let i = start; i < Math.min(end, start + 200000); i++) {
    const b = u8[i];
    if (b >= 0xa0 && b <= 0xaf) dos++;
    else if (b >= 0xf2) win++;
  }
  return new TextDecoder(dos > win ? 'ibm866' : 'windows-1251');
}

export function readDbf(bytes, name = 'DBF') {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  const count = dv.getUint32(4, true);
  const headerLen = dv.getUint16(8, true);
  const recLen = dv.getUint16(10, true);
  if (!recLen || headerLen < 33 || headerLen > u8.length) throw new Error('файл DBF повреждён');
  const fields = [];
  for (let p = 32; p + 32 <= headerLen && u8[p] !== 0x0d; p += 32) {
    let n = '';
    for (let i = 0; i < 11 && u8[p + i]; i++) n += String.fromCharCode(u8[p + i]);
    fields.push({ name: n, type: String.fromCharCode(u8[p + 11]), len: u8[p + 16], dec: u8[p + 17] });
  }
  const td = dbfDecoder(u8, u8[29], headerLen, u8.length);
  const rows = [fields.map((f) => f.name)];
  for (let r = 0; r < Math.min(count, MAX_TABLE_ROWS); r++) {
    const off = headerLen + r * recLen;
    if (off + recLen > u8.length) break;
    if (u8[off] === 0x2a) continue; // удалена
    let p = off + 1;
    const row = [];
    for (const f of fields) {
      const raw = u8.subarray(p, p + f.len);
      p += f.len;
      if (f.type === 'I') row.push(String(new DataView(raw.buffer, raw.byteOffset, 4).getInt32(0, true)));
      else if (f.type === 'B' && f.len === 8) row.push(String(new DataView(raw.buffer, raw.byteOffset, 8).getFloat64(0, true)));
      else if (f.type === 'D') { const s = td.decode(raw).trim(); row.push(s.length === 8 ? `${s.slice(6, 8)}.${s.slice(4, 6)}.${s.slice(0, 4)}` : s); }
      else if (f.type === 'L') row.push(/[TtYy]/.test(String.fromCharCode(raw[0])) ? 'да' : 'нет');
      else if (f.type === 'M') row.push('');
      else row.push(td.decode(raw).replace(/\0/g, '').trim());
    }
    rows.push(row);
  }
  return { name, rows };
}

// ---------------------------------------------------------------- SQLite

/** База SQLite (.db, .sqlite) → таблицы. Только чтение страниц файла. */
export function readSqlite(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const dv = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  let pageSize = dv.getUint16(16);
  if (pageSize === 1) pageSize = 65536;
  const usable = pageSize - u8[20];
  const enc = dv.getUint32(56);
  const td = new TextDecoder(enc === 2 ? 'utf-16le' : enc === 3 ? 'utf-16be' : 'utf-8');
  const pageOff = (n) => (n - 1) * pageSize;
  const varint = (p) => {
    let v = 0n;
    for (let i = 0; i < 9; i++) {
      const b = u8[p + i];
      if (i === 8) return [(v << 8n) | BigInt(b), p + 9];
      v = (v << 7n) | BigInt(b & 0x7f);
      if (!(b & 0x80)) return [v, p + i + 1];
    }
    return [v, p + 9];
  };
  const payloadOf = (p, size) => {
    const X = usable - 35;
    if (size <= X) return u8.subarray(p, p + size);
    const M = Math.floor(((usable - 12) * 32) / 255) - 23;
    const K = M + ((size - M) % (usable - 4));
    const local = K <= X ? K : M;
    const out = new Uint8Array(size);
    out.set(u8.subarray(p, p + local));
    let got = local;
    let next = dv.getUint32(p + local);
    let guard = 0;
    while (got < size && next && guard++ < 100000) {
      const o = pageOff(next);
      const take = Math.min(usable - 4, size - got);
      out.set(u8.subarray(o + 4, o + 4 + take), got);
      got += take;
      next = dv.getUint32(o);
    }
    return out;
  };
  const record = (pl) => {
    const pdv = new DataView(pl.buffer, pl.byteOffset, pl.byteLength);
    let hl;
    let p;
    const vi = (q) => {
      let v = 0;
      for (let i = 0; i < 9; i++) { const b = pl[q + i]; if (i === 8) return [v * 256 + b, q + 9]; v = v * 128 + (b & 0x7f); if (!(b & 0x80)) return [v, q + i + 1]; }
      return [v, q + 9];
    };
    [hl, p] = vi(0);
    const types = [];
    while (p < hl) { const [t, np] = vi(p); types.push(t); p = np; }
    let d = hl;
    const out = [];
    for (const t of types) {
      if (t === 0) out.push(null);
      else if (t >= 1 && t <= 6) {
        const len = [0, 1, 2, 3, 4, 6, 8][t];
        let v = 0n;
        for (let i = 0; i < len; i++) v = (v << 8n) | BigInt(pl[d + i]);
        if (pl[d] & 0x80) v -= 1n << BigInt(len * 8);
        out.push(String(v));
        d += len;
      } else if (t === 7) { out.push(String(pdv.getFloat64(d))); d += 8; }
      else if (t === 8) out.push('0');
      else if (t === 9) out.push('1');
      else if (t >= 12 && t % 2 === 0) { d += (t - 12) / 2; out.push(''); }
      else if (t >= 13) { const len = (t - 13) / 2; out.push(td.decode(pl.subarray(d, d + len))); d += len; }
      else out.push(null);
    }
    return out;
  };
  const rowsOf = (root, limit) => {
    const out = [];
    const stack = [root];
    let guard = 0;
    while (stack.length && out.length < limit && guard++ < 200000) {
      const n = stack.pop();
      const base = pageOff(n);
      const h = n === 1 ? base + 100 : base;
      const type = u8[h];
      const cells = dv.getUint16(h + 3);
      if (type === 0x05) {
        const kids = [];
        for (let i = 0; i < cells; i++) kids.push(dv.getUint32(base + dv.getUint16(h + 12 + i * 2)));
        kids.push(dv.getUint32(h + 8));
        for (let i = kids.length - 1; i >= 0; i--) stack.push(kids[i]);
      } else if (type === 0x0d) {
        for (let i = 0; i < cells && out.length < limit; i++) {
          let p = base + dv.getUint16(h + 8 + i * 2);
          let size;
          let rowid;
          [size, p] = varint(p);
          [rowid, p] = varint(p);
          out.push({ rowid: String(rowid), vals: record(payloadOf(p, Number(size))) });
        }
      }
    }
    return out;
  };
  const master = rowsOf(1, 5000).map((r) => r.vals);
  const sheets = [];
  for (const [type, name, , root, sql] of master) {
    if (type !== 'table' || !root || /^sqlite_/.test(name) || /without\s+rowid/i.test(sql || '') || /^create\s+virtual/i.test(sql || '')) continue;
    const cols = createColumns(sql || '');
    const rows = rowsOf(Number(root), MAX_TABLE_ROWS);
    const header = cols.length ? cols.map((c) => c.name) : (rows[0]?.vals || []).map((_, i) => `Столбец ${i + 1}`);
    const body = rows.map((r) => header.map((_, i) => (cols[i]?.rowidAlias ? r.rowid : r.vals[i] ?? '')));
    if (body.length) sheets.push({ name, rows: [header, ...body] });
    if (sheets.length >= MAX_TABLES) break;
  }
  return sheets;
}

// ---------------------------------------------------------------- связывание

const nameCol = (head) => {
  for (const n of NAME_HEADERS) { const i = head.indexOf(n); if (i >= 0) return i; }
  return head.findIndex((h) => / name$|наименование|название/.test(h));
};
const idCol = (head, table) => {
  const stem = tableStem(table);
  const i = head.findIndex((h) => ID_HEADERS.has(h) || h === `${stem} id` || h === `${stem}id`);
  return i;
};
const REF_HEADER = /(^| )(id|uuid|guid|ид|код|ref|sifr)$|^(parent|group|category|categ|родител|групп|категор|блюдо|категория|родитель)/;
// Номер в ссылке: uuid или целое; у целых — только в столбцах-ссылках.
const looksId = (v) => UUID_RE.test(v) || /^\d{1,19}$/.test(v) || /^[0-9a-f]{24,32}$/i.test(v);

/**
 * Номера → названия по всей выгрузке. В каждом листе заголовки — человечьи
 * («product id»); столбец-ссылка, где ≥80 % значений нашлись в какой-то
 * таблице как номера, получает названия, а заголовок — без «id»
 * («product id» → «product»). Если у продукта в его таблице есть единица,
 * а в листе её нет, — добавляем («Единица»).
 */
export function resolveRefs(sheets) {
  const out = sheets.map((s) => ({ ...s, rows: [s.rows[0].map(humanHeader), ...s.rows.slice(1)] }));
  const dicts = [];
  for (const s of out) {
    const head = s.rows[0];
    const ic = idCol(head, s.name);
    const nc = nameCol(head);
    if (ic < 0 || nc < 0 || ic === nc) continue;
    const uc = head.findIndex((h) => /^(unit|main unit|measure unit|ед|ед изм|единица|единица измерения)$/.test(h));
    const map = new Map();
    for (const r of s.rows.slice(1)) {
      const id = String(r[ic] ?? '').trim();
      const nm = String(r[nc] ?? '').trim();
      if (id && nm) map.set(id, { name: nm, unit: uc >= 0 ? parseUnit(r[uc]) : null });
    }
    const priced = head.some((h) => /(^| )price$|^цена/.test(h));
    if (map.size) dicts.push({ table: s.name, stem: tableStem(s.name), map, priced });
  }
  if (!dicts.length) return out;
  for (const s of out) {
    const head = s.rows[0];
    const own = idCol(head, s.name);
    const body = s.rows.slice(1);
    const resolved = [];
    head.forEach((h, ci) => {
      if (ci === own) return;
      const vals = body.map((r) => String(r[ci] ?? '').trim()).filter(Boolean);
      if (!vals.length || !vals.every(looksId)) return;
      const refHeader = REF_HEADER.test(h) || / id$/.test(h);
      if (!refHeader && !vals.every((v) => UUID_RE.test(v))) return;
      const stem = h.replace(/\s*(id|uuid|guid|ид|код|ref)$/, '').trim();
      let best = null;
      for (const d of dicts) {
        if (d.table === s.name && !/parent|родител/.test(h)) continue;
        const hit = vals.filter((v) => d.map.has(v)).length / vals.length;
        const like = stem && (stem.split(' ').pop() === d.stem || d.stem.includes(stem.split(' ').pop())) ? 0.01 : 0;
        if (hit >= 0.8 && (!best || hit + like > best.score)) best = { d, score: hit + like };
      }
      if (!best) return;
      const units = [];
      for (const r of body) {
        const v = String(r[ci] ?? '').trim();
        const hit = best.d.map.get(v);
        units.push(hit?.unit || '');
        if (hit) r[ci] = hit.name;
      }
      head[ci] = stem || h;
      resolved.push({ ci, d: best.d, units });
      (s.refCols = s.refCols || new Set()).add(ci);
    });
    // Строка состава: две ссылки — на блюдо и на продукт. Та, что ведёт в
    // таблицу с ценами продажи (или не «ингредиент/компонент»), — «Блюдо».
    if (resolved.length >= 2 && !head.some((x) => /^(блюдо|dish)$/.test(x))) {
      const part = /ingredient|component|item|child|material|ингредиент|компонент|сырь/;
      const dish = resolved.find((r) => r.d.priced && !part.test(head[r.ci])) || resolved.find((r) => !part.test(head[r.ci]) && resolved.some((x) => x !== r && part.test(head[x.ci])));
      if (dish) head[dish.ci] = 'блюдо';
    }
    // Единица продукта строки из его таблицы, если в листе своей нет.
    const ing = resolved.find((r) => head[r.ci] !== 'блюдо' && /product|ingredient|item|good|component|material|продукт|ингредиент|товар|сырь/.test(head[r.ci]) && r.units.some(Boolean));
    if (ing && !head.some((x) => /^(unit|ед|единица|measure unit|main unit|structure unit|ед изм|единица измерения)$/.test(x))) {
      head.push('Единица');
      body.forEach((r, i) => { r.push({ kg: 'кг', g: 'г', l: 'л', ml: 'мл', pcs: 'шт' }[ing.units[i]] || ''); });
    }
  }
  return out;
}

/** Таблица номенклатуры с видом (блюдо / товар / заготовка) → отдельно
 *  блюда (в меню) и продукты (на склад). Товар с ценой продажи — и туда, и туда. */
export function splitByType(sheets) {
  const out = [];
  for (const s of sheets) {
    const head = s.rows[0].map(humanHeader);
    const tc = head.findIndex((h) => /^(type|product type|item type|тип|вид|тип номенклатуры|вид номенклатуры)$/.test(h));
    if (tc < 0) { out.push(s); continue; }
    const body = s.rows.slice(1);
    const kind = (v) => {
      const t = String(v ?? '').toLowerCase();
      if (/dish|блюд|modifier/.test(t)) return 'dish';
      if (/good|товар|prepared|заготов|полуфабрикат|ingredient|ингредиент|semi|сырь|продукт/.test(t)) return 'good';
      return '';
    };
    const dishes = body.filter((r) => kind(r[tc]) === 'dish');
    const goods = body.filter((r) => kind(r[tc]) === 'good');
    if (!dishes.length || !goods.length) { out.push(s); continue; }
    const pc = head.findIndex((h) => /(^| )price$|^цена/.test(h));
    const sold = pc >= 0 ? goods.filter((r) => Number(String(r[pc]).replace(',', '.')) > 0) : [];
    out.push({ ...s, name: `${s.name} — блюда`, rows: [s.rows[0], ...dishes, ...sold], kindHint: 'menu' });
    out.push({ ...s, name: `${s.name} — продукты`, rows: [s.rows[0], ...goods], kindHint: 'stock' });
  }
  return out;
}

// ---------------------------------------------------------------- что где

const STAFF_TABLE = /staff|employee|personnel|user|waiter|cashier|сотрудн|персонал|работник|официант|кассир/i;
const CARD_TABLE = /card|discount|карт|скидк|дисконт/i;

/**
 * Что в листе выгрузки — с осторожностью, которой не нужно файлам Excel:
 * в базе много служебных таблиц «номер + название» (группы, единицы, цеха),
 * они не сотрудники и не склад.
 */
export function classify(sheet) {
  const hi = findHeader(sheet.rows);
  const head = sheet.rows[hi] || [];
  let kind = guessKind(head);
  if (sheet.kindHint) {
    const map = guessMapping(sheet.kindHint, head);
    const need = sheet.kindHint === 'menu' ? ['name', 'price'] : ['name'];
    if (need.every((k) => map[k] != null)) kind = sheet.kindHint;
  }
  if (!kind) return '';
  const map = guessMapping(kind, head);
  const refs = sheet.refCols || new Set();
  // Название — ссылка на другую таблицу: это строка состава или заголовок
  // техкарты, а не продукт и не блюдо.
  if ((kind === 'menu' || kind === 'stock') && refs.has(map.name)) return '';
  if (kind === 'staff' && map.role == null && !STAFF_TABLE.test(sheet.name)) return '';
  if (kind === 'cards' && !CARD_TABLE.test(sheet.name) && !/карт|card/.test(String(head[map.number] ?? ''))) return '';
  return kind;
}

// ---------------------------------------------------------------- вход

const BACKUP_HINT = 'это резервная копия сервера базы данных — её открывает только сервер той же программы. Попросите прежнего поставщика выгрузить данные в Excel, CSV, JSON или SQL-скрипт (текст письма — ниже на этой странице)';

/** Один файл (или вставленный текст) → листы. Архив — все файлы внутри. */
export async function readAny(bytes, filename = '', depth = 0) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const name = String(filename).toLowerCase();
  const head = String.fromCharCode(...u8.subarray(0, 16));
  if (/\.(bak|mdf|ldf|fdb|gdb|ib|trn)$/.test(name) || head.startsWith('TAPE')) throw new Error(BACKUP_HINT);
  if (head.startsWith('SQLite format 3')) return readSqlite(u8);
  if (u8[0] === 0x50 && u8[1] === 0x4b) {
    const probe = await unzip(u8, () => true).catch(() => null);
    const isBook = probe && (probe.has('[Content_Types].xml') || probe.has('mimetype')) && [...probe.keys()].some((k) => /^(xl\/|content\.xml)/.test(k));
    if (isBook || !probe) return readTable(u8, filename);
    if (depth > 1) return [];
    const sheets = [];
    const errors = [];
    for (const [inner, data] of probe) {
      if (/\/$|(^|\/)(__MACOSX|\.)/.test(inner) || !data.length) continue;
      try {
        const got = await readAny(data, inner, depth + 1);
        const base = inner.split('/').pop().replace(/\.[^.]+$/, '');
        for (const sh of got) sheets.push({ ...sh, name: got.length > 1 || !sh.name || sh.name === inner ? `${base}: ${sh.name}` : sh.name });
      } catch (e) {
        errors.push(`${inner}: ${e?.message || e}`);
      }
      if (sheets.length >= MAX_TABLES) break;
    }
    if (!sheets.length) throw new Error(errors[0] || 'в архиве нет таблиц, которые мы умеем читать');
    return sheets;
  }
  if (/\.dbf$/.test(name) || ([0x03, 0x30, 0x31, 0x83, 0x8b, 0xf5].includes(u8[0]) && u8.length > 64 && u8[8] + u8[9] * 256 > 32 && u8[10] + u8[11] * 256 > 0 && !/\.(csv|txt|json|xml|sql)$/.test(name))) {
    try { return [readDbf(u8, filename.replace(/\.[^.]+$/, '') || 'DBF')]; } catch (e) { if (/\.dbf$/.test(name)) throw e; }
  }
  if (u8[0] === 0xd0 && u8[1] === 0xcf) return readTable(u8, filename);
  const text = decodeText(u8);
  const t = text.replace(/^\uFEFF/, '').trimStart();
  if (/^[[{]/.test(t)) {
    try {
      const json = JSON.parse(t);
      const tables = tablesFromJson(json, filename.replace(/\.[^.]+$/, '') || 'data');
      if (tables.length) return tables;
    } catch (_) {
      // JSON Lines: по объекту на строке.
      const lines = t.split(/\r?\n/).filter((l) => l.trim().startsWith('{'));
      if (lines.length > 1) {
        try { return tablesFromJson(lines.map((l) => JSON.parse(l)), filename.replace(/\.[^.]+$/, '') || 'data'); } catch (_) { /* дальше */ }
      }
    }
  }
  const start = t.slice(0, 4000).toLowerCase();
  if (/^<\?xml|^</.test(t) && !/urn:schemas-microsoft-com:office:spreadsheet/.test(start) && !/<(table|html)\b/.test(start)) {
    const tables = tablesFromXml(t, filename.replace(/\.[^.]+$/, '') || 'xml');
    if (tables.length) return tables;
  }
  if (/\b(insert\s+into|create\s+table|copy\s+\S+\s*\([^)]*\)\s+from\s+stdin)/i.test(t.slice(0, 2_000_000))) {
    const tables = tablesFromSql(t);
    if (tables.length) return tables;
  }
  return readTable(u8, filename);
}

/**
 * Вся выгрузка сразу: файлы (или вставленный текст) → листы, связанные
 * между собой. files: [{name, bytes}]. Возвращает {sheets, errors}.
 */
export async function readBundle(files) {
  const sheets = [];
  const errors = [];
  for (const f of files) {
    try {
      const got = await readAny(f.bytes, f.name);
      for (const sh of got) sheets.push({ ...sh, file: f.name });
    } catch (e) {
      errors.push(`${f.name}: ${e?.message || e}`);
    }
  }
  const usable = sheets.filter((s) => s.rows.length > 1 && s.rows[0].length);
  // Таблицы из баз (JSON, XML, SQL, DBF, SQLite) связываем; листы Excel —
  // тоже: в выгрузке Excel бывают «Код продукта» в техкартах.
  return { sheets: splitByType(resolveRefs(usable)), errors };
}
