// Веб-версия приложения гостя на {slug}.zalpos.ru — для iPhone и всех, кто
// не ставит APK. Открывается по той же ссылке из QR стола и работает с той
// же базой по тем же правилам.
//
// От public/app/app.js (приложение одного заведения) отличается двумя
// вещами: все пути строятся от state.root = tenants/{id} (как AppScope во
// Flutter), а заведение и его брендинг определяются по поддомену.
//
// ИИ-помощника здесь нет: ключ провайдера в браузер не отдать.

// Вход — Firebase Authentication или свой вход платформы (zal-auth.js).
import {
  initAuth, isOwnAuth, signInAnonymously, signInWithCustomToken, onAuthStateChanged, signOut,
} from './zal-auth.js';
// Данные — Firestore или свой сервер платформы (zal-db.js решает по серверу).
import {
  dataBackend, openDb, doc, getDoc, getDocs, setDoc, updateDoc, onSnapshot,
  collection, query, where, orderBy, limit, addDoc, deleteDoc, Timestamp,
  disableNetwork, enableNetwork, writeBatch,
} from './zal-db.js';
// Перевод интерфейса (8 языков) — словари i18n/<язык>.json.
import { FIX_TITLES, captionOf, hallDefsSvg, hallDoorLines, hallFixtureBox, hallFixtureOf, hallFixtureSvg, hallFloorSvg, hallLabelRect, hallPatches, hallRim, hallRoomContours, hallTableSvg, hallTopRect, hallShortName } from './hall-art.js';
import { mountHallView } from './hall-view.js';
import { LANGS, setLang, savedLang, currentLang, langInfo, t as tr } from './i18n.js';

// Сервер платформы: поиск заведения по поддомену, конфиг Firebase, удаление данных.
const GATEWAY = 'https://pii.zalpos.ru/saas';
// Откуда пришёл гость: ссылка заведения «?from=site|maps|vk|tg|qr» (кабинет →
// «Заказ с сайта и соцсетей»). Помним до закрытия вкладки — заказ в кассе и
// в боте получит пометку «с сайта», «с карт»…
const ORDER_FROM = (() => {
  const ok = ['site', 'maps', 'vk', 'tg', 'qr'];
  try {
    const f = new URLSearchParams(location.search).get('from');
    if (ok.includes(f)) { sessionStorage.setItem('zalFrom', f); return f; }
    const saved = sessionStorage.getItem('zalFrom');
    return ok.includes(saved) ? saved : '';
  } catch (_) { return ''; }
})();
// Первичное хранилище персональных данных в РФ (pii-gateway, 152-ФЗ):
// имя и телефон гостя пишутся сюда ДО Firestore.
const PII_URL = 'https://pii.zalpos.ru/';

/** fetch с пределом ожидания: на плохой мобильной сети запрос не «висит»
 *  минутами с крутилкой — через ms приходит понятная ошибка. */
async function netFetch(url, opts = {}, ms = 30000) {
  const t = typeof AbortSignal !== 'undefined' && AbortSignal.timeout ? AbortSignal.timeout(ms) : undefined;
  try {
    return await fetch(url, t && !opts.signal ? { ...opts, signal: t } : opts);
  } catch (e) {
    if (e && (e.name === 'TimeoutError' || e.name === 'AbortError')) {
      throw Object.assign(new Error(`Сервер не ответил за ${Math.round(ms / 1000)} с — проверьте интернет и попробуйте ещё раз`), { code: 'timeout', network: true });
    }
    throw Object.assign(new Error('Нет связи с сервером — проверьте интернет'), { code: 'network', network: true });
  }
}

async function piiPost(body) {
  const token = await state.auth.currentUser.getIdToken();
  const resp = await netFetch(PII_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body: JSON.stringify(body),
  });
  const j = await resp.json().catch(() => ({}));
  // text — понятная причина от сервера (долг, открытый счёт, «слишком часто»).
  if (!resp.ok) throw Object.assign(new Error('pii ' + resp.status), { text: resp.status < 500 && j.error ? String(j.error) : '' });
  return j;
}

// ---------- ВХОД ГОСТЯ НЕ ТЕРЯЕТСЯ ----------
//
// Гость входит анонимно, профиль (имя, номер, бонусы) держится на этом
// входе. Браузер может его потерять: закрыли вкладку во встроенном браузере
// сканера QR, почистилась память, а иконка «Домой» на iPhone — вообще
// отдельное хранилище. Тогда раньше заводился новый пустой профиль, и номер
// оказывался «уже зарегистрирован». Теперь, как в Android-приложении
// (kolibri_auth_service.dart): при первом входе создаём случайный ключ,
// сервер хранит только его хеш, ключ — в памяти телефона и в ссылке, с
// которой открывается иконка «Домой». Потерян вход — предъявляем ключ и
// возвращаемся в тот же профиль.

const GUEST_KEY = 'zalposGuestKey_v1';
const KEY_RE = /[#&]g=([A-Za-z0-9]{10,128})\.([A-Za-z0-9_-]{43,128})/;

function readGuestKey() {
  try {
    const k = JSON.parse(localStorage.getItem(GUEST_KEY) || 'null');
    return k && k.uid && k.secret ? k : null;
  } catch (_) {
    return null;
  }
}

function writeGuestKey(k) {
  try { localStorage.setItem(GUEST_KEY, JSON.stringify(k)); } catch (_) {}
}

/// Ключ из ссылки иконки «Домой» (#g=uid.ключ) — читаем и убираем из адреса,
/// чтобы он не попал в ссылку, которой гость поделится.
function keyFromUrl() {
  const m = location.hash.match(KEY_RE);
  if (!m) return null;
  try { history.replaceState(null, '', `${location.pathname}${location.search}#/`); } catch (_) {}
  return { uid: m[1], secret: m[2] };
}

function randomSecret() {
  const b = new Uint8Array(36);
  (window.crypto || window.msCrypto).getRandomValues(b);
  return btoa(String.fromCharCode(...b)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

/// Вернуться в свой профиль по ключу. false — ключ не подошёл или нет связи.
async function restoreGuest(auth, k) {
  try {
    const resp = await netFetch(`${GATEWAY}/restoreGuestSession`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ uid: k.uid, secret: k.secret, auth: isOwnAuth(auth) ? 'own' : 'firebase' }),
    });
    if (!resp.ok) return false;
    const { token } = await resp.json();
    if (!token) return false;
    await signInWithCustomToken(auth, token);
    writeGuestKey({ uid: k.uid, secret: k.secret, ok: true });
    return true;
  } catch (_) {
    return false;
  }
}

/// Ключ текущего входа: создать и сообщить серверу один раз; иконка
/// «Домой» получает ссылку с ним (манифест собирается на лету).
async function rememberGuestKey(user) {
  let k = readGuestKey();
  if (!k || k.uid !== user.uid || !k.ok) {
    const secret = k && k.uid === user.uid ? k.secret : randomSecret();
    writeGuestKey({ uid: user.uid, secret, ok: false });
    try {
      const token = await user.getIdToken();
      const resp = await netFetch(`${GATEWAY}/registerGuestRecovery`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
        body: JSON.stringify({ secret }),
      });
      if (resp.ok) writeGuestKey({ uid: user.uid, secret, ok: true });
    } catch (_) {
      // Нет связи — повторим при следующем входе.
    }
    k = readGuestKey();
  }
  if (k && k.ok) homeScreenManifest(k);
}

/// Манифест для «Добавить на экран „Домой“»: та же иконка и цвета, но
/// стартовая ссылка с ключом — приложение с главного экрана откроется в
/// том же профиле, а не создаст новый.
function homeScreenManifest(k) {
  const link = document.querySelector('link[rel="manifest"]');
  if (!link) return;
  // Только iPhone и iPad: у ярлыка там своё хранилище, и вход переносится
  // ссылкой с ключом. Android делит хранилище с браузером, а манифест,
  // подменённый на data:-ссылку, Chrome не даёт «Установить приложение».
  const ios = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  if (!ios) return;
  const base = `${location.origin}/app/`;
  const hb = state.homeBrand;
  const name = (hb && hb.name) || document.title || 'Личный кабинет гостя';
  const m = {
    name, short_name: (hb && hb.short_name) || name.slice(0, 12), lang: 'ru', display: 'standalone',
    start_url: `${base}#g=${k.uid}.${k.secret}`, scope: base, id: base,
    background_color: (hb && hb.background_color) || '#0E1512',
    theme_color: (hb && hb.theme_color) || document.querySelector('meta[name="theme-color"]')?.content || '#0E1512',
    icons: (hb && hb.icons && hb.icons.length) ? hb.icons
      : [{ src: new URL('icon.png', location.href).href, sizes: '512x512', type: 'image/png', purpose: 'any maskable' }],
  };
  link.href = `data:application/manifest+json;charset=utf-8,${encodeURIComponent(JSON.stringify(m))}`;
}

const IS_IOS = () => /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);

/// Иконка и название на главном экране — заведения, а не общие ZalPOS:
/// манифест отдаёт сервер (index.html один на все заведения). Android берёт
/// манифест по ссылке, iPhone — картинку apple-touch-icon и подпись.
async function applyHomeIcon() {
  if (!state.tenantId) return;
  const url = `${GATEWAY}/guestManifest?tenantId=${encodeURIComponent(state.tenantId)}&origin=${encodeURIComponent(location.origin)}`;
  try {
    const r = await netFetch(url, {}, 15000);
    if (!r.ok) return;
    const m = await r.json();
    state.homeBrand = m;
    const big = (m.icons || []).filter((i) => i.purpose !== 'maskable').pop();
    if (big) {
      for (const rel of ['apple-touch-icon', 'icon']) {
        const l = document.querySelector(`link[rel="${rel}"]`);
        if (l) l.href = big.src;
      }
    }
    const t = document.querySelector('meta[name="apple-mobile-web-app-title"]');
    if (t && m.short_name) t.content = m.name.length <= 16 ? m.name : m.short_name;
    if (m.name) document.title = m.name;
    if (IS_IOS()) {
      const k = readGuestKey();
      if (k && k.ok) homeScreenManifest(k);
    } else {
      const link = document.querySelector('link[rel="manifest"]');
      if (link) link.href = url;
    }
  } catch (_) {
    // Нет связи — останется общая иконка, веб-версия работает и так.
  }
}

// ---------- СПРАВОЧНИК В РФ ----------
//
// Заведения платформы не держат в Firestore ни имён, ни телефонов: там
// только uid гостя и id сотрудника. Имена берём из справочника на сервере
// в РФ — гостю он отдаёт только его собственный профиль, его заказы и
// имена тех, кто сейчас на смене (для чаевых).

/// Персональные данные — только в РФ. Так у всех заведений: отметка
/// venueProfile.piiMode лишь показывает, что старые записи уже перенесены
/// (saas-gateway/pii-migrate.js), а в документах до переноса могут
/// остаться прежние имена — их показываем, если справочник молчит.
const rfMode = () => true;

/// Имена сотрудников, которых уже спрашивали: id → имя ('' — не нашли).
const staffNames = new Map();
let staffAsk = null;

/// Имя сотрудника из справочника. Пока ответа нет — пусто; когда придёт,
/// вызывается redraw (один раз на пачку).
function staffNameOf(id, redraw) {
  if (!id) return '';
  if (staffNames.has(id)) return staffNames.get(id);
  if (!state.tenantId || !state.auth || !state.auth.currentUser) return '';
  if (!staffAsk) {
    staffAsk = { ids: new Set(), redraws: new Set() };
    setTimeout(async () => {
      const ask = staffAsk;
      staffAsk = null;
      const ids = [...ask.ids].slice(0, 40);
      try {
        const res = await piiPost({ tenantId: state.tenantId, kind: 'pii_lookup', refs: ids.map((x) => ({ k: 'staff', id: x })) });
        ids.forEach((x) => staffNames.set(x, ''));
        (res.staff || []).forEach((r) => staffNames.set(String(r.id), String(r.name || '').trim()));
      } catch (_) {
        return; // нет связи — спросим при следующей отрисовке
      }
      ask.redraws.forEach((f) => { try { f(); } catch (_) {} });
    }, 120);
  }
  staffAsk.ids.add(id);
  if (redraw) staffAsk.redraws.add(redraw);
  return '';
}

/// Свой профиль из справочника: в режиме rf в Firestore имени и номера нет.
/// Один запрос на всех: кто вызвал во время загрузки, ждёт тот же ответ.
function loadOwnPd() {
  if (state.ownPd || !state.uid) return Promise.resolve();
  if (!state.ownPdLoading) {
    state.ownPdLoading = fetchOwnPd().finally(() => { state.ownPdLoading = null; });
  }
  return state.ownPdLoading;
}

async function fetchOwnPd() {
  const uid = state.uid;
  try {
    const res = await piiPost({ tenantId: state.tenantId, kind: 'pii_lookup', refs: [{ k: 'guest', id: uid }] });
    if (state.uid !== uid) return;
    const g = (res.guests || [])[0] || {};
    state.ownPd = { name: String(g.name || ''), phone: String(g.phone || ''), email: String(g.email || '') };
  } catch (_) {
    return; // попробуем при следующем обновлении профиля
  }
  if (!state.profile) return;
  state.profile = withOwnPd(state.profile);
  if (location.hash === '#/profile' && state.profileDirty) return;
  if (['#/', '#/table', '#/profile', ''].includes(location.hash)) route();
  else if (location.hash === '#/booking') fillBookingContacts();
}

/// Бронь открыли раньше, чем пришли свои имя и номер из РФ: перерисовать
/// форму с ними, пока гость ничего не вписал, — иначе его ввод не трогаем.
function fillBookingContacts() {
  const typed = ['bName', 'bPhone', 'bComment'].some((id) => ($(id)?.value || '').trim());
  if ($('bName') && !typed) route();
}

/// Перед действием, которому нужны свои имя и номер (бронь, очередь, стол):
/// дождаться справочника, если профиль хранится в РФ. Нет связи — как есть.
async function ensureOwnPd() {
  if (state.ownPd || !needOwnPd(state.profile)) return;
  await loadOwnPd();
}

/// Есть ли у гостя номер: в документе или отметка «номер записан в РФ».
const hasPhoneOnFile = (p) => !!(p && (p.phone || p.phoneOnFile === true));

/// Профиль Firestore + имя и номер из справочника. В режиме rf главный —
/// справочник (в документе могли остаться прежние значения до переноса),
/// иначе — документ, а справочник подставляет то, чего в нём нет.
function withOwnPd(p) {
  const pd = state.ownPd || {};
  if (rfMode() && state.ownPd) {
    return { ...p, name: pd.name || p.name || '', phone: pd.phone || p.phone || '', email: pd.email || '' };
  }
  return { ...p, name: p.name || pd.name || '', phone: p.phone || pd.phone || '', email: pd.email || '' };
}

/// Нужно ли спрашивать справочник о своём профиле.
function needOwnPd(p) {
  return !!p && (rfMode() || ((!p.name || !p.phone) && p.phoneOnFile === true));
}

/// Сохранённое на сервере в РФ — сразу в профиль на экране: в режиме rf
/// Firestore имени и номера не пришлёт.
function rememberOwnPd(patch) {
  const v = {};
  if (typeof patch.name === 'string') v.name = patch.name;
  if (patch.phone) v.phone = patch.phone;
  if (typeof patch.email === 'string') v.email = patch.email;
  state.ownPd = { name: '', phone: '', email: '', ...(state.ownPd || {}), ...v };
  if (state.profile) state.profile = { ...state.profile, ...v };
}

/// Курьер заказа: в режиме mirror — из документа заказа, в режиме rf — из
/// справочника (гостю он отдаёт только его собственные заказы). Пока ответа
/// нет — пусто, потом redraw.
const courierCache = new Map(); // `${id}:${статус}` → { name, phone } | null
function courierOf(s, redraw) {
  if (s.courierName || s.courierPhone) {
    return { name: String(s.courierName || ''), phone: String(s.courierPhone || '') };
  }
  if (!rfMode() || deliveryStatusOf(s) !== 'courier') return { name: '', phone: '' };
  // Курьера могли сменить — спрашиваем заново на каждом шаге заказа.
  const at = toDate(s.deliveryStatusAt);
  const key = `${s.id}:${s.deliveryStatus || ''}:${at ? at.getTime() : ''}`;
  if (courierCache.has(key)) return courierCache.get(key) || { name: '', phone: '' };
  courierCache.set(key, null);
  piiPost({ tenantId: state.tenantId, kind: 'pii_lookup', refs: [{ k: 'delivery', id: s.id }] })
    .then((res) => {
      const rec = (res.contacts || []).find((c) => c.id === s.id) || {};
      const extra = rec.extra || {};
      courierCache.set(key, { name: String(extra.courierName || ''), phone: String(extra.courierPhone || '') });
      redraw();
    })
    .catch(() => courierCache.delete(key));
  return { name: '', phone: '' };
}

// ---------- СОСТОЯНИЕ ----------

/// Служебный стол кассы для заказов с собой и доставки — гостю его не показываем.
const TAKEAWAY_ID = 'takeaway';

const state = {
  db: null,
  /// tenants/{id} — от него doc()/collection() строят все пути заведения.
  root: null,
  tenantId: '',
  /// Сеть, если поддомен принадлежит сети; у одиночного заведения пусто.
  chainId: '',
  /// Где лежит лояльность (clients, phoneIndex, referralCodes,
  /// bonusOperations): у сети — chains/{chainId}, иначе state.root.
  loyaltyRoot: null,
  auth: null,
  uid: '',
  /// Профиль из Firestore; имя и номер в режиме rf — из ownPd.
  profile: null,
  /// Своё имя и номер из справочника в РФ (см. loadOwnPd).
  ownPd: null,
  /// Идущий запрос к справочнику (см. loadOwnPd) или null.
  ownPdLoading: null,
  venue: null,
  /// Название из «Брендинга»; пусто — показываем имя заведения.
  brandAppName: '',
  /// Отписки от «живых» запросов текущего экрана. При каждом переходе
  /// снимаются все: иначе экраны копят подписки, телефон греется, а
  /// трафик уходит впустую.
  screenSubs: [],
  /// Подписки уровня аккаунта (профиль, заведение). Снимаются при смене
  /// аккаунта — иначе после входа по телефону приложение продолжало бы
  /// слушать профиль прежнего, анонимного гостя.
  accountSubs: [],
  ticker: null,
  cart: {},
  /// Экран «Мой стол» перерисовывается на каждое изменение чека. Подписки
  /// на вызовы, заказы и чаевые при этом заводятся один раз на экран (id
  /// чека здесь), а их последние данные лежат в tableCache — иначе каждая
  /// перерисовка добавляла бы ещё по подписке.
  tableWatch: null,
  tableCache: { calls: [], orders: [] },
  /// Чаевые: кто на смене, свои чаевые к чеку и выбор гостя в форме.
  tips: { sid: null, watching: false, session: null, team: [], teamDoc: null, mine: [], to: null, preset: 10, custom: '' },
};

const $ = (id) => document.getElementById(id);
const screenEl = () => $('screen');

// ---------- ИКОНКИ ----------

// Линейные иконки 24×24 одной толщины линии вместо эмодзи: эмодзи на
// каждом телефоне свои и спорят с цветами заведения, а линия берёт цвет
// текста (currentColor). Те же контуры — во вкладках index.html.
const IC = {
  zoomIn: '<path d="M12 5v14M5 12h14"/>',
  zoomOut: '<path d="M5 12h14"/>',
  fit: '<path d="M4 9V5.5A1.5 1.5 0 0 1 5.5 4H9M15 4h3.5A1.5 1.5 0 0 1 20 5.5V9M20 15v3.5a1.5 1.5 0 0 1-1.5 1.5H15M9 20H5.5A1.5 1.5 0 0 1 4 18.5V15"/><rect x="8" y="9" width="8" height="6" rx="1"/>',
  lockOpen: '<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8 10.5V7a4 4 0 0 1 7.6-1.7"/>',
  lockShut: '<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8 10.5V7a4 4 0 0 1 8 0v3.5"/>',
  user: '<circle cx="12" cy="8" r="3.8"/><path d="M4.5 20.5c1-4 4-6 7.5-6s6.5 2 7.5 6"/>',
  home: '<path d="M3.5 10.5 12 4l8.5 6.5"/><path d="M5.5 9v10.5h13V9"/><path d="M10 19.5v-5h4v5"/>',
  menu: '<path d="M7 3v8"/><path d="M4.5 3v5a2.5 2.5 0 0 0 5 0V3"/><path d="M7 11v10"/><path d="M17 21V3c-2.2 1.3-3.5 3.8-3.5 7v3H17"/>',
  calendar: '<rect x="3.5" y="5" width="17" height="15.5" rx="2"/><path d="M3.5 10h17M8 3v4M16 3v4"/>',
  scan: '<path d="M4 8V5.5A1.5 1.5 0 0 1 5.5 4H8M16 4h2.5A1.5 1.5 0 0 1 20 5.5V8M20 16v2.5a1.5 1.5 0 0 1-1.5 1.5H16M8 20H5.5A1.5 1.5 0 0 1 4 18.5V16"/><path d="M4 12h16"/>',
  plan: '<rect x="3.5" y="4" width="17" height="16" rx="1.5"/><path d="M3.5 13h7v7M13.5 4v5.5h7"/>',
  cloche: '<path d="M3 18h18"/><path d="M5 18a7 7 0 0 1 14 0"/><path d="M12 11V9M10.5 9h3"/>',
  flame: '<path d="M12 21c-3.6 0-6-2.4-6-5.6 0-3.2 2.3-5 3.4-7.4.4 1.5 1.3 2.4 2.2 2.8C12 7.6 13 5 15.2 3c-.3 3 1.2 4.8 2 6.4.7 1.3.8 2.6.8 3.8 0 4.3-2.4 7.8-6 7.8Z"/>',
  refresh: '<path d="M20 12a8 8 0 1 1-2.4-5.7"/><path d="M20 4v4.5h-4.5"/>',
  hand: '<path d="M8 13V6.5a1.5 1.5 0 0 1 3 0V12"/><path d="M11 11V4.5a1.5 1.5 0 0 1 3 0V11"/><path d="M14 11V6a1.5 1.5 0 0 1 3 0v8c0 4-2.5 7-6 7-2.6 0-4-1.3-5.4-3.3L3.8 15a1.5 1.5 0 0 1 2.5-1.7L8 15.5"/>',
  bell: '<path d="M4.5 17h15"/><path d="M6 17a6 6 0 0 1 12 0"/><path d="M12 11V9.5M10.5 9.5h3"/><path d="M3.5 20h17"/>',
  receipt: '<path d="M6 3.5h12v17l-2.5-1.5-2 1.5-1.5-1.5-1.5 1.5-2-1.5L6 20.5Z"/><path d="M9 8h6M9 11.5h6M9 15h3.5"/>',
  check: '<path d="m5 12.5 4.5 4.5L19 7.5"/>',
  lock: '<rect x="5" y="10.5" width="14" height="10" rx="2"/><path d="M8 10.5V8a4 4 0 0 1 8 0v2.5"/>',
  info: '<circle cx="12" cy="12" r="8.5"/><path d="M12 11v5.5M12 7.8v.4"/>',
  card: '<rect x="3" y="5.5" width="18" height="13" rx="2"/><circle cx="8.5" cy="11" r="2"/><path d="M5.8 15.5c.6-1.3 1.6-2 2.7-2s2.1.7 2.7 2M14 10h4M14 13.5h3"/>',
  heart: '<path d="M12 19.5s-7.5-4.4-7.5-10A4 4 0 0 1 12 7.2a4 4 0 0 1 7.5 2.3c0 5.6-7.5 10-7.5 10Z"/>',
  gift: '<rect x="4" y="9" width="16" height="11" rx="1.5"/><path d="M3 9h18M12 9v11"/><path d="M12 9c-1.5-3.5-5.5-4-5.5-1.5S10 9 12 9Zm0 0c1.5-3.5 5.5-4 5.5-1.5S14 9 12 9Z"/>',
  hourglass: '<path d="M7 3.5h10M7 20.5h10"/><path d="M8 3.5c0 4 4 5 4 8.5s-4 4.5-4 8.5M16 3.5c0 4-4 5-4 8.5s4 4.5 4 8.5"/>',
  users: '<circle cx="9" cy="8.5" r="3.2"/><path d="M3.5 19.5c.8-3.3 3-5 5.5-5s4.7 1.7 5.5 5"/><path d="M15.5 5.6a3.2 3.2 0 0 1 0 5.8M17 14.7c1.8.6 3 2.2 3.5 4.8"/>',
  back: '<path d="M19 12H5M11 6l-6 6 6 6"/>',
  out: '<path d="M7 17 17 7M9 7h8v8"/>',
  next: '<path d="M5 12h14M13 6l6 6-6 6"/>',
  chevron: '<path d="m9 6 6 6-6 6"/>',
  phone: '<path d="M6.5 3.5h3l1.5 4-2 1.3a10 10 0 0 0 5.2 5.2l1.3-2 4 1.5v3a2 2 0 0 1-2 2A16 16 0 0 1 4.5 5.5a2 2 0 0 1 2-2Z"/>',
  bag: '<path d="M5.5 8h13l-1 12.5h-11Z"/><path d="M9 8V6.5a3 3 0 0 1 6 0V8"/>',
  truck: '<path d="M3 6.5h11v9H3Z"/><path d="M14 9.5h4l3 3v3h-7"/><circle cx="7" cy="17.5" r="1.8"/><circle cx="17" cy="17.5" r="1.8"/>',
  star: '<path d="m12 3.8 2.5 5.2 5.7.8-4.1 4 1 5.6L12 16.7l-5.1 2.7 1-5.6-4.1-4 5.7-.8Z"/>',
};

function ic(name, cls = '') {
  return `<svg class="i${cls ? ' ' + cls : ''}" viewBox="0 0 24 24" aria-hidden="true">${IC[name] || ''}</svg>`;
}

// ---------- МЕЛОЧИ ----------

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));
}

// Экранирует текст и превращает ссылки внутри него в кликабельные <a>.
// Хвостовая пунктуация («...канал.», «(сайт)») в ссылку не включается.
/** Адрес картинки из данных заведения: только https, картинка data: или свой
 *  путь «/…». Остальное («javascript:», «http:», мусор) — без картинки:
 *  не полагаемся только на политику безопасности страницы. */
function imgUrl(u) {
  const v = String(u || '').trim();
  if (/^https:\/\/[^\s"'<>()]+$/i.test(v)) return v;
  if (/^\/(?!\/)[^\s"'<>()]*$/.test(v)) return v;
  if (/^data:image\/(png|jpe?g|webp|gif);base64,[a-z0-9+/=]+$/i.test(v)) return v;
  return '';
}

/** Текст со ссылками: «[слово](https://…)» — слово-ссылка (так ставит
 *  ссылку редактор ленты в кассе, как в Telegram), обычные адреса —
 *  ссылками как есть. Только http/https: «javascript:» ссылкой не станет. */
function linkify(s) {
  const named = [];
  const escaped = esc(s).replace(/\[([^\[\]\n]{1,120})\]\((https?:\/\/[^\s()<]+|www\.[^\s()<]+)\)/gi, (m, label, url) => {
    const href = /^https?:\/\//i.test(url) ? url : `https://${url}`;
    named.push(`<a href="${href}" target="_blank" rel="noopener noreferrer" onclick="event.stopPropagation()">${label}</a>`);
    return `\u0000${named.length - 1}\u0000`;
  });
  return linkifyBare(escaped).replace(/\u0000(\d+)\u0000/g, (m, i) => named[Number(i)] || '');
}

function linkifyBare(escaped) {
  return escaped.replace(/(https?:\/\/[^\s<\u0000]+|www\.[^\s<\u0000]+)/gi, (url) => {
    let trail = '';
    const trailMatch = url.match(/[.,!?;:)\]}"'”»]+$/);
    if (trailMatch) {
      trail = trailMatch[0];
      url = url.slice(0, -trail.length);
    }
    if (!url) return trail;
    const href = /^https?:\/\//i.test(url) ? url : `https://${url}`;
    return `<a href="${href}" target="_blank" rel="noopener noreferrer" onclick="event.stopPropagation()">${url}</a>${trail}`;
  });
}

// Копейки — только когда они есть: «99,50 ₽», а не «100 ₽» за порцию и
// «199 ₽» за две.
const money = (v) => {
  const n = Math.round((Number(v) || 0) * 100) / 100;
  return `${n.toLocaleString('ru-RU', { minimumFractionDigits: Number.isInteger(n) ? 0 : 2, maximumFractionDigits: 2 })} ₽`;
};
/** Сумма строки счёта до копейки; счёт со скидкой — в целых копейках, как на
 *  кассе (billAfterDiscount в lib/utils/parse.dart). */
const lineSum = (i) => Math.round((Number(i.price) || 0) * (Number(i.qty) || 0) * 100) / 100;
const sumLines = (list) => Math.round(list.reduce((n, i) => n + lineSum(i), 0) * 100) / 100;
const discountOff = (promoBase, percent) => Math.round((Math.round(promoBase * 100) * percent) / 100) / 100;
// На что скидка чека не действует — как PromoPolicy.restricted на кассе:
// обслуживание, доставка и депозит стола — никогда; позиции 18+ — если
// заведение не разрешило (settings/loyalty.excludeTobaccoFromPromo).
let NO_PROMO_18 = true;
const NO_PROMO_IDS = ['zalpos_service', 'zalpos_delivery', 'zalpos_table_deposit'];
const promoLine = (i) => !NO_PROMO_IDS.includes(i.menuItemId)
  && !(NO_PROMO_18 && (i.noPromo === true || TOBACCO_RE.test(String(i.name || ''))));

const pad = (n) => String(n).padStart(2, '0');
const hhmm = (d) => `${pad(d.getHours())}:${pad(d.getMinutes())}`;
const dmy = (d) => `${pad(d.getDate())}.${pad(d.getMonth() + 1)}`;
// С годом — для истории бонусов: операции копятся годами, и «14.09»
// без года в списке за несколько лет ничего не говорит.
const dmyy = (d) => `${dmy(d)}.${d.getFullYear()}`;

/// Firestore отдаёт время объектом Timestamp; при чтении из кэша поле
/// может быть ещё пустым — поэтому всегда через проверку.
function toDate(v) {
  if (!v) return null;
  if (typeof v.toDate === 'function') return v.toDate();
  if (v instanceof Date) return v;
  return null;
}

let toastTimer = null;
function toast(text) {
  const t = $('toast');
  t.textContent = tr(text);
  t.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove('show'), 2600);
}

function clearScreen() {
  state.screenSubs.forEach((off) => { try { off(); } catch (_) {} });
  state.screenSubs = [];
  if (state.ticker) { clearInterval(state.ticker); state.ticker = null; }
  state.tableWatch = null;
  state.tableCache = { calls: [], orders: [] };
  state.tips.watching = false;
}

function sub(off) { state.screenSubs.push(off); }

// ---------- ТИП ЗАВЕДЕНИЯ ----------
// Те же правила, что VenueTerms в приложении: кальянная, ресторан, кафе
// или бар. От типа зависят слова про персонал и кнопки вызова за столом.
// Нет поля — кальянная: так работали все заведения до настройки.
function venueType() {
  const t = (state.venue || {}).venueType;
  return ['hookah', 'restaurant', 'cafe', 'bar'].includes(t) ? t : 'hookah';
}
/// Кальяны в заведении — переключатель «Заведение с кальянами» (hookahEnabled,
/// как VenueTerms.isHookah): только с ним у гостя кнопки «Позвать
/// кальянщика», «Поменять угли» и «Перезабивка». Не задан — по типу.
function isHookah() {
  const v = (state.venue || {}).hookahEnabled;
  return typeof v === 'boolean' ? v : venueType() === 'hookah';
}
/// Кто поможет гостю — для пояснений («попросите сотрудника открыть стол»):
/// роль там не важна, а «кальянщик» в кафе только путает. Роль называет
/// roleWord — на кнопках вызова и в подсказке, кому уйдёт заказ.
function staffWord(form) {
  return ['сотрудник', 'сотрудника', 'сотруднику'][{ nom: 0, acc: 1, dat: 2 }[form] || 0];
}
/// Кто обслуживает стол: form — 'nom' («кальянщик подтвердит»), 'acc'
/// («позовите кальянщика») или 'dat' («скажите кальянщику»).
function roleWord(form) {
  const t = venueType();
  const w = t === 'hookah' && isHookah() ? ['кальянщик', 'кальянщика', 'кальянщику']
    : t === 'bar' ? ['бармен', 'бармена', 'бармену']
      : ['официант', 'официанта', 'официанту'];
  return w[{ nom: 0, acc: 1, dat: 2 }[form] || 0];
}
const cap = (w) => w.charAt(0).toUpperCase() + w.slice(1);
/// Код с русской клавиатуры: буквы-близнецы («ТЕЕАН6» и «TEEAH6») — те же.
const RU_TWINS = { А: 'A', В: 'B', Е: 'E', К: 'K', М: 'M', Н: 'H', О: 'O', Р: 'P', С: 'C', Т: 'T', У: 'Y', Х: 'X' };
const typedCode = (v) => String(v || '').toUpperCase().replace(/\s/g, '').replace(/[А-Я]/g, (c) => RU_TWINS[c] || c);
/// Кто принимает заказ — подсказка у кнопки заказа.
function orderHint() {
  const food = TARGET_NOM[orderTarget(false)];
  return isHookah()
    ? `Блюда и напитки примет ${food}, кальян — кальянщик. После подтверждения заказ появится в счёте.`
    : `Блюда и напитки — прямо к столу: ${food} подтвердит заказ, и он появится в счёте.`;
}

// ---------- ЗАПУСК ----------

/// Заведение — по поддомену {slug}.zalpos.ru: статика одна на всех. Поддомен
/// может принадлежать и сети целиком. Сначала ищем заведение — таких
/// поддоменов большинство, и лишний запрос про сеть им ни к чему.
async function resolveTenant() {
  const slug = (location.hostname.split('.')[0] || '').trim();
  if (!slug) throw new Error('Не удалось определить заведение по адресу');

  // Открыли по QR стола — серверу нужен стол: если с этим кодом несколько
  // заведений, он отдаст то, где стол. Иначе — заведение, где телефон уже
  // сидел за столом.
  const qr = location.hash.match(/^#\/t\/([^/]+)(?:\/([^/]+))?$/);
  let prefer = '';
  try { prefer = localStorage.getItem('zalTenantFor:' + slug) || ''; } catch (_) {}
  const tenantResp = await netFetch(`${GATEWAY}/resolveTenantBySlug`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      slug,
      ...(qr ? { tableId: decodeURIComponent(qr[1]), key: qr[2] ? decodeURIComponent(qr[2]) : '' } : {}),
      ...(prefer ? { prefer } : {}),
    }),
  });
  serverDown(tenantResp);
  // Защита сервера на время закрыла адрес сети (shield.js) — не «не найдено».
  if (tenantResp.status === 429) {
    const j = await tenantResp.json().catch(() => ({}));
    throw Object.assign(new Error(j.error || 'Слишком много запросов — попробуйте позже'), { blocked: true });
  }
  if (tenantResp.ok) {
    const json = await tenantResp.json();
    // Точка сети по своему адресу — тоже сеть: брендинг и бонусы общие на
    // все точки (как на кассе), а не свои у точки.
    return { type: 'tenant', tenantId: json.tenantId, chainId: json.chainId || '' };
  }

  const chainResp = await netFetch(`${GATEWAY}/resolveChainBySlug`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ slug }),
  });
  serverDown(chainResp);
  const chainJson = await chainResp.json().catch(() => ({}));
  if (!chainResp.ok) throw new Error(chainJson.error || 'Заведение не найдено');
  return {
    type: 'chain',
    chainId: chainJson.chainId,
    name: chainJson.name || '',
    locations: chainJson.locations || [],
  };
}

/// Точки сети, в которые можно зайти.
function openLocations(chain) {
  return (chain.locations || []).filter((l) => l.status !== 'suspended' && l.status !== 'deleted');
}

/// Выбор точки сети. Возвращает tenantId или null, если открытых точек нет.
function renderVenuePicker(chain) {
  return new Promise((resolve) => {
    const locations = openLocations(chain);
    if (!locations.length) {
      screenEl().innerHTML = `
        <h1>${esc(chain.name || 'Сеть заведений')}</h1>
        <p class="muted">В этой сети пока нет доступных заведений.</p>`;
      resolve(null);
      return;
    }
    screenEl().innerHTML = `
      <h1>${esc(chain.name || 'Выберите заведение')}</h1>
      <p class="muted small">В каком заведении сети вы сейчас находитесь?</p>
      ${locations.map((l) => `
        <div class="card" data-venue="${esc(l.tenantId)}" style="cursor:pointer">
          <div class="row">
            <div class="grow" style="font-weight:600">${esc(l.name || l.slug)}</div>
            <div class="muted">${ic('chevron')}</div>
          </div>
        </div>`).join('')}`;
    screenEl().querySelectorAll('[data-venue]').forEach((el) => {
      el.onclick = () => resolve(el.dataset.venue);
    });
  });
}

/// Название из «Брендинга», иначе имя заведения, иначе имя платформы.
function brandDisplayName() {
  return state.brandAppName || (state.venue && state.venue.name) || 'ZalPOS';
}

/// Цвета и название заведения поверх палитры по умолчанию. Расчёт
/// CSS-переменных — в palette.js (общий с table.html и index.html).
async function applyBranding() {
  try {
    // У сети — брендинг сети, иначе тема менялась бы при смене точки.
    const snap = await getDoc(
      state.chainId ? doc(state.db, 'chains', state.chainId, 'branding', 'config')
                    : doc(state.root, 'branding', 'config')
    );
    if (!snap.exists()) return;
    const b = snap.data();
    window.applyBrandPalette(b);
    // «Hookah POS» — прежнее название платформы, сохранённое по умолчанию,
    // а не имя заведения: тогда показываем название самого заведения.
    if (b.appName && !['Hookah POS', 'Hoocah POS', 'HookahPOS'].includes(b.appName)) state.brandAppName = b.appName;

    // Кэш: index.html применит его при следующем заходе ещё до сети, и
    // страница не мелькнёт чужими цветами.
    try {
      const slug = (location.hostname.split('.')[0] || '').trim();
      if (slug) {
        localStorage.setItem('brand:' + slug, JSON.stringify({
          primaryColor: b.primaryColor, secondaryColor: b.secondaryColor,
          buttonColor: b.buttonColor, backgroundColor: b.backgroundColor,
          textColor: b.textColor, appName: b.appName,
        }));
      }
    } catch (_) {}
  } catch (e) {
    // Гость остаётся на цветах по умолчанию, причина — в консоли браузера.
    console.error('applyBranding() не сработал:', e);
  }
}

/// Служба для установки на Android (sw.js): без неё Chrome не предлагает
/// «Установить приложение». Не вышло — веб-версия работает и так.
function registerServiceWorker() {
  if (!('serviceWorker' in navigator)) return;
  navigator.serviceWorker.register('sw.js', { scope: './' }).catch(() => {});
}

/// Адрес сети закрыт защитой сервера на время — объясняем, а не «нет связи».
/** Сервер перезапускается (5xx) — это не «заведение не найдено»: код на столе в порядке. */
function serverDown(resp) {
  if (resp.status >= 500) throw Object.assign(new Error('Сервер ненадолго недоступен — страница откроется сама через несколько секунд'), { network: true });
}

function blockedHtml(msg) {
  return `
    <h1>Доступ временно закрыт</h1>
    <p class="muted">${esc(msg)}</p>
    <p class="muted">Так бывает в общем Wi-Fi или мобильном интернете. Попробуйте переключиться на другую сеть.</p>`;
}

async function boot() {
  // Заведение и конфиг Firebase друг от друга не зависят — запрашиваем
  // параллельно.
  const tenantPromise = resolveTenant();
  // Где вход и данные (свой сервер или Firebase) — тоже параллельно.
  const statusPromise = dataBackend(GATEWAY);

  let resolved;
  try {
    resolved = await tenantPromise;
  } catch (e) {
    if (e && e.blocked) { screenEl().innerHTML = blockedHtml(e.message); return; }
    // Сервер не ответил или нет интернета — это не «заведение не найдено».
    if (e && e.network) {
      screenEl().innerHTML = `
        <h1>Нет связи с сервером</h1>
        <p class="muted">${esc(e.message)}</p>
        <button class="btn-primary" id="bootRetry">Повторить</button>`;
      const r = document.getElementById('bootRetry');
      if (r) r.onclick = () => location.reload();
      setTimeout(() => location.reload(), 15000); // вернётся — откроется само
      return;
    }
    screenEl().innerHTML = `
      <h1>Заведение не найдено</h1>
      <p class="muted">Проверьте адрес — возможно, ссылка или QR-код
      устарели.</p>`;
    return;
  }

  let tenantId;
  let chainId = '';
  if (resolved.type === 'chain') {
    chainId = resolved.chainId;
    // Выбранную точку помним: при следующем заходе не спрашиваем снова. Если
    // её с тех пор закрыли или заблокировали — спрашиваем.
    const slug = (location.hostname.split('.')[0] || '').trim();
    const cacheKey = 'chainLocation:' + slug;
    let cached = null;
    try { cached = localStorage.getItem(cacheKey); } catch (_) {}
    if (cached && openLocations(resolved).some((l) => l.tenantId === cached)) {
      tenantId = cached;
    } else {
      tenantId = await renderVenuePicker(resolved);
      if (!tenantId) return; // renderVenuePicker уже показал экран «нет точек»
      try { localStorage.setItem(cacheKey, tenantId); } catch (_) {}
    }
  } else {
    tenantId = resolved.tenantId;
    chainId = resolved.chainId || '';
  }
  state.tenantId = tenantId;
  state.chainId = chainId;
  // Выбор точки — только на адресе сети; у точки свой адрес, менять нечего.
  state.chainPicker = resolved.type === 'chain';
  state.chainPoints = resolved.type === 'chain' ? new Set(openLocations(resolved).map((l) => l.tenantId)) : new Set();
  // Код точки (поддомен) → её id: сканер приложения на адресе сети узнаёт
  // по QR, в какой точке стол.
  state.chainSlugs = new Map(resolved.type === 'chain'
    ? openLocations(resolved).filter((l) => l.slug).map((l) => [String(l.slug).toLowerCase(), l.tenantId]) : []);

  // Приложение Firebase — только если вход или данные ещё у Firebase.
  // Не zalpos.ru/__/firebase/init.json: для поддомена это чужой origin, и
  // Firebase Hosting не отдаёт на него CORS.
  // Firebase (Google, США) не используется: вход и данные — свой сервер в РФ.
  const firebaseApp = null;

  let auth;
  try {
    const status = await statusPromise;
    // Защита сервера на время закрыла адрес сети — говорим как есть.
    if (status && status.blocked) { screenEl().innerHTML = blockedHtml(status.blocked); return; }
    let authBackend = status.auth;
    try {
      if (authBackend) localStorage.setItem('zalAuthBackend', authBackend);
      else authBackend = localStorage.getItem('zalAuthBackend') || 'own';
    } catch (_) { authBackend = authBackend || 'own'; }
    auth = await initAuth({ gateway: GATEWAY, backend: authBackend, firebaseApp });
    state.db = await openDb(firebaseApp, { gateway: GATEWAY, auth, status });
  } catch (_) {
    screenEl().innerHTML = `
      <h1>Нет связи с сервером</h1>
      <p class="muted">Проверьте интернет и обновите страницу.</p>`;
    return;
  }
  watchResume();
  state.root = doc(state.db, 'tenants', tenantId);
  state.loyaltyRoot = chainId ? doc(state.db, 'chains', chainId) : state.root;

  // Меню по QR и заказ со стола — в тарифе заведения (пишет сервер,
  // читается без входа). Нет — правила гостя всё равно не пустят:
  // говорим сразу, а не ошибками на каждом экране.
  try {
    const caps = await getDoc(doc(state.root, 'public', 'features'));
    if (caps.exists() && caps.data().guestApp === false) {
      screenEl().innerHTML = `
        <h1>Меню заведения пока не работает</h1>
        <p class="muted">Заведение не подключило меню и заказ для гостей.
        Меню, заказ и бронь — у персонала заведения.</p>`;
      return;
    }
  } catch (_) {
    // Нет связи — дальше скажут экраны входа.
  }
  state.auth = auth;
  let routerReady = false;

  // Открыли с иконки «Домой» — ключ в ссылке.
  const urlKey = keyFromUrl();
  if (urlKey) writeGuestKey({ ...urlKey, ok: true });

  onAuthStateChanged(auth, async (user) => {
    // Иконка «Домой» привела в другой профиль, чем открыт сейчас, — в свой.
    if (user && urlKey && user.uid !== urlKey.uid && !state.urlKeyTried) {
      state.urlKeyTried = true;
      if (await restoreGuest(auth, urlKey)) return;
    }
    if (!user) {
      // Вход потерян — сначала свой ключ, и только потом новый профиль.
      const k = urlKey || readGuestKey();
      if (k && !state.restoreTried) {
        state.restoreTried = true;
        if (await restoreGuest(auth, k)) return;
      }
      try {
        await signInAnonymously(auth);
      } catch (e) {
        screenEl().innerHTML = `<h1>Нет связи</h1>
          <p class="muted">Не удалось подключиться к серверу. Проверьте
          интернет и обновите страницу.</p>`;
      }
      return;
    }
    if (state.uid === user.uid) return;

    // Смена аккаунта (вход по телефону или выход): снимаем всё, что
    // слушало прежнего гостя, иначе на экране смешались бы два профиля.
    state.accountSubs.forEach((off) => { try { off(); } catch (_) {} });
    state.accountSubs = [];
    clearScreen();

    state.uid = user.uid;
    rememberGuestKey(user).catch(() => {});
    state.profile = null;
    state.ownPd = null;
    staffNames.clear();
    courierCache.clear();
    state.cart = {};

    // Профиль — первым: без него правила не пускают гостя к данным заведения.
    await ensureProfile();
    await applyBranding();
    applyHomeIcon();
    // Уровни лояльности не ждём: до их прихода действуют пороги по умолчанию.
    applyLoyaltyTiers();
    loadTimeCafe();
    loadServiceCharge();
    watchHappyHours();
    loadWalletSettings();
    watchProfile();
    watchVenue();
    $('tabbar').hidden = false;
    if (!routerReady) {
      routerReady = true;
      window.addEventListener('hashchange', () => {
        // «Назад» на телефоне при открытом окне — окно не остаётся поверх другого экрана.
        document.querySelectorAll('.sheet-backdrop, .modsheet').forEach((el) => el.click());
        route();
      });
    }
    route();
  });
}

/// Короткий ID устройства — шесть знаков без 0/O и 1/I, чтобы легко
/// продиктовать. По нему касса находит гостя, сменившего телефон. Как в
/// приложении на Android.
function shortDeviceId() {
  const KEY = 'colibri_short_device_id';
  let id = '';
  try { id = localStorage.getItem(KEY) || ''; } catch (_) {}
  if (!id) {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    const rnd = new Uint32Array(6);
    (window.crypto || window.msCrypto).getRandomValues(rnd);
    id = Array.from(rnd, (n) => chars[n % chars.length]).join('');
    try { localStorage.setItem(KEY, id); } catch (_) {}
  }
  return id;
}

/// Профиль гостя заводится один раз и дальше живёт сам: уровень, бонусы и
/// историю визитов пишет касса при закрытии чека.
async function ensureProfile() {
  const ref = doc(state.loyaltyRoot, 'clients', state.uid);
  const snap = await getDoc(ref);
  if (!snap.exists()) {
    await setDoc(ref, {
      name: '', phone: '',
      bonusBalance: 0, totalSpent: 0, visits: 0,
      activeSessionId: '', activeTableId: '',
      createdAt: Timestamp.fromDate(new Date()),
    }, { merge: true });
  }
  // ID устройства пишем всегда: значение не меняется, а кассир должен
  // найти гостя по нему сразу, не дожидаясь, пока тот откроет профиль.
  try {
    await setDoc(ref, { shortDeviceId: shortDeviceId(), shortDeviceAt: Timestamp.fromDate(new Date()) }, { merge: true });
  } catch (_) {}
}

function watchProfile() {
  state.accountSubs.push(onSnapshot(doc(state.loyaltyRoot, 'clients', state.uid), (d) => {
    state.profile = d.exists() ? withOwnPd({ id: d.id, ...d.data() }) : null;
    if (needOwnPd(d.exists() ? d.data() : null)) loadOwnPd();
    if (followTablePoint(state.profile)) return;
    // Пока гость печатает имя или телефон, профиль не перерисовываем:
    // любое обновление профиля (запись ID устройства при первом запуске,
    // начисление бонусов кассой) иначе стирало введённое, и «Сохранить»
    // записывало пустые поля.
    if (location.hash === '#/profile' && state.profileDirty) return;
    // Экран «Мой стол» и «Главная» зависят от профиля — перерисуем.
    if (['#/', '#/table', '#/profile', ''].includes(location.hash)) route();
  }, () => {}));
}

/// Адрес сети: гость сидит за столом в одной точке, а в приложении выбрана
/// другая — «Мой стол» искал бы счёт не там и показывал пусто (касса при
/// этом видит гостя за столом). Переключаемся на точку стола сами. Гость сам
/// сменил точку при открытом столе — не возвращаем (zalStayPoint).
function followTablePoint(p) {
  const sid = (p && p.activeSessionId) || '';
  const tid = (p && p.activeTenantId) || '';
  if (!state.chainPicker || !sid || !tid || tid === state.tenantId) return false;
  if (!(state.chainPoints && state.chainPoints.has(tid))) return false;
  // Гость как раз садится за стол по QR — не уводим его в другую точку.
  if (location.hash.startsWith('#/t/')) return false;
  try {
    if (sessionStorage.getItem('zalStayPoint') === sid) return false;
    // Один переход на чек: если точка почему-то не откроется, не крутимся.
    if (sessionStorage.getItem('zalFollowedPoint') === sid) return false;
  } catch (_) {
    return false;
  }
  if (state.followChecking === sid) return false;
  state.followChecking = sid;
  // Переходим, только если тот счёт правда ещё открыт: старая отметка в
  // профиле (счёт давно закрыт) не должна уводить гостя из выбранной точки.
  getDoc(doc(state.db, 'tenants', tid, 'sessions', sid)).then((d) => {
    if (!d.exists() || d.data().status !== 'active') return;
    if (location.hash.startsWith('#/t/')) return;
    try { sessionStorage.setItem('zalFollowedPoint', sid); } catch (_) {}
    switchPoint(tid, '#/table');
  }).catch(() => {});
  return false;
}

/// Адрес сети: открыть другую точку (её запоминаем как выбранную) на нужном экране.
function switchPoint(tid, hash) {
  try {
    const slug = (location.hostname.split('.')[0] || '').trim();
    localStorage.setItem('chainLocation:' + slug, tid);
  } catch (_) {}
  location.hash = hash;
  location.reload();
}

/// Адрес сети: в какой ещё точке есть стол с таким номером ('' — ни в какой).
/// Нужно, когда код со стола ведёт на адрес сети, а выбрана другая точка.
async function findTablePoint(tableId) {
  if (!state.chainPicker || !state.chainPoints) return '';
  for (const tid of state.chainPoints) {
    if (tid === state.tenantId) continue;
    try {
      const t = await getDoc(doc(state.db, 'tenants', tid, 'tables', tableId));
      if (t.exists()) return tid;
    } catch (_) {}
  }
  return '';
}

function watchVenue() {
  state.accountSubs.push(onSnapshot(doc(state.root, 'meta', 'venueProfile'), (d) => {
    const had = !!state.venue;
    const prevType = venueType();
    const prevHookah = isHookah();
    state.venue = d.exists() ? d.data() : null;
    // Заведение хранит данные в РФ — своё имя и номер берём из справочника.
    if (state.profile && needOwnPd(state.profile)) {
      if (state.ownPd) state.profile = withOwnPd(state.profile);
      else loadOwnPd();
    }
    // Сменили тип заведения или кальяны — перерисовать экраны со словами и
    // кнопками.
    if (had && (prevType !== venueType() || prevHookah !== isHookah())) route();
    // Профиль заведения обычно приходит после первой отрисовки — экраны с
    // часами работы и правилами перерисовываем.
    if (!had && state.venue) {
      const h = location.hash;
      if (h === '#/booking' || h === '#/table' || h === '#/' || h === '') route();
    }
  }, () => {}));
}

// ---------- УРОВНИ ЛОЯЛЬНОСТИ ----------
// По умолчанию — пороги ClientProfile.tiers (lib/models/client_models.dart);
// applyLoyaltyTiers() подменяет их настройками заведения — касса считает
// по ним же.

let TIERS = [
  { name: 'Бронза', from: 0, cashback: 3 },
  { name: 'Серебро', from: 10000, cashback: 5 },
  { name: 'Золото', from: 25000, cashback: 7 },
  { name: 'Платина', from: 50000, cashback: 10 },
  { name: 'Алмаз', from: 100000, cashback: 15 },
];

/// Подарок ко дню рождения (settings/loyalty.birthdayBonus); 0 — выключен.
let BIRTHDAY_BONUS = 0;
/// Заведение не начисляет бонусы за визит (settings/loyalty.accrualOff).
let ACCRUAL_OFF = false;

/// settings/loyalty поверх порогов по умолчанию; битые данные пропускаем.
async function applyLoyaltyTiers() {
  try {
    const snap = await getDoc(doc(state.root, 'settings', 'loyalty'));
    if (!snap.exists()) return;
    NO_PROMO_18 = snap.data().excludeTobaccoFromPromo !== false;
    BIRTHDAY_BONUS = Math.min(10000, Math.max(0, Math.round(Number(snap.data().birthdayBonus) || 0)));
    ACCRUAL_OFF = snap.data().accrualOff === true;
    const raw = snap.data().tiers;
    if (!Array.isArray(raw) || raw.length === 0) return;
    const parsed = raw
      .map((t) => ({
        name: String(t.name || '').trim(),
        from: Number(t.from) || 0,
        cashback: Number(t.cashback) || 0,
      }))
      .filter((t) => t.name)
      .sort((a, b) => a.from - b.from);
    if (parsed.length) TIERS = parsed;
  } catch (_) {
    // Нет сети/прав/документа — работаем с дефолтными порогами.
  }
}

// ---------- ДЕПОЗИТ И ДОЛГ ----------
// Касса (SaaS, lib/services/wallet_service.dart) пишет гостю depositBalance
// и debtBalance в профиль и операции в walletOps. Долг показываем, только
// если заведение включило «Показывать гостю долг» (settings/wallet).
let WALLET_SHOW_DEBT = true;
async function loadWalletSettings() {
  try {
    const snap = await getDoc(doc(state.root, 'settings', 'wallet'));
    WALLET_SHOW_DEBT = !snap.exists() || snap.data().debtShowGuest !== false;
  } catch (_) {
    WALLET_SHOW_DEBT = true;
  }
  const el = document.getElementById('walletCard');
  if (el && state.profile) el.outerHTML = walletHtml(state.profile);
}

const WALLET_TITLES = {
  deposit_in: 'Внесён депозит', deposit_spend: 'Оплата с депозита', deposit_refund: 'Депозит возвращён',
  deposit_back: 'Возврат чека — на депозит', debt_give: 'Счёт в долг', debt_repay: 'Долг погашен', debt_manual: 'Долг записан', debt_writeoff: 'Долг списан',
  debt_cancel: 'Возврат чека — долг снят',
};

function walletHtml(p) {
  const dep = Math.max(0, Number(p && p.depositBalance) || 0);
  const debt = WALLET_SHOW_DEBT ? Math.max(0, Number(p && p.debtBalance) || 0) : 0;
  if (dep <= 0.004 && debt <= 0.004) return '<div id="walletCard"></div>';
  const since = toDate(p.debtSince);
  const cell = (label, v, note) => `<div class="wallet-cell"><div class="small muted">${label}</div>
    <div class="wallet-sum">${money(v)}</div><div class="small muted">${note}</div></div>`;
  return `<div id="walletCard" class="card wallet" role="button" tabindex="0" onclick="openWalletHistory()">
    <div class="wallet-head"><span class="overline">Ваш счёт в заведении</span><span class="small muted">История ›</span></div>
    <div class="wallet-row">
      ${dep > 0.004 ? cell('Депозит', dep, 'можно оплатить счёт') : ''}
      ${debt > 0.004 ? cell('Долг', debt, since ? `с ${dmy(since)} · погасите на кассе` : 'погасите на кассе') : ''}
    </div>
  </div>`;
}

window.openWalletHistory = function openWalletHistory() {
  const el = document.createElement('div');
  el.className = 'sheet-backdrop';
  el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="Депозит и долг">
    <div class="sheet-grip"></div>
    <div class="story-sheet-title">Депозит и долг</div>
    <p class="small muted" style="margin:0 0 12px">Внести депозит или погасить долг можно на кассе заведения.</p>
    <div id="walletOps"><div class="spinner"></div></div>
    <button class="btn-link" data-close style="width:100%;margin-top:8px">Закрыть</button>
  </div>`;
  el.addEventListener('click', (e) => { if (e.target === el || e.target.closest('[data-close]')) el.remove(); });
  document.body.appendChild(el);
  getDocs(query(collection(state.loyaltyRoot, 'walletOps'), where('clientUid', '==', state.uid), limit(100)))
    .then((snap) => {
      const box = el.querySelector('#walletOps');
      if (!box) return;
      const ops = snap.docs.map((d) => d.data())
        .filter((v) => WALLET_SHOW_DEBT || !String(v.kind || '').startsWith('debt'))
        .sort((a, b) => (toDate(b.createdAt) || 0) - (toDate(a.createdAt) || 0));
      if (!ops.length) { box.innerHTML = '<p class="muted small">Операций пока нет</p>'; return; }
      box.innerHTML = ops.map((v) => {
        const plus = v.kind === 'deposit_in' || v.kind === 'debt_give' || v.kind === 'debt_manual' || v.kind === 'deposit_back';
        const at = toDate(v.createdAt);
        return `<div class="op"><div><div>${esc(WALLET_TITLES[v.kind] || 'Операция')}</div>
          <div class="small muted">${at ? `${dmy(at)} · ${hhmm(at)}` : ''}${v.tableName ? ' · ' + esc(v.tableName) : ''}</div></div>
          <div class="op-sum">${plus ? '+' : '−'}${money(v.amount)}</div></div>`;
      }).join('');
    })
    .catch(() => { const box = el.querySelector('#walletOps'); if (box) box.innerHTML = '<p class="muted small">Не удалось загрузить историю</p>'; });
};

// ---------- ОБСЛУЖИВАНИЕ ----------
// Процент за обслуживание (settings/serviceCharge, lib/utils/service_charge.dart):
// касса сама ставит строку в счёт зала; гость узнаёт о проценте заранее —
// в меню (ст. 16 ЗоЗПП). С собой и доставка — без него.
let SERVICE_CHARGE = null;
async function loadServiceCharge() {
  try {
    const snap = await getDoc(doc(state.root, 'settings', 'serviceCharge'));
    const m = snap.exists() ? snap.data() : {};
    const pct = Number(String(m.percent ?? '').replace(',', '.'));
    const title = String(m.title || '').replace(/\s+/g, ' ').trim().slice(0, 30) || 'Обслуживание';
    SERVICE_CHARGE = m.enabled === true && pct > 0 && pct <= 30
      ? { pct: Math.round(pct * 10) / 10, title, minGuests: Math.max(0, Math.round(Number(m.minGuests) || 0)) } : null;
  } catch (_) {
    SERVICE_CHARGE = null; // нет прав или сети — заметку не показываем
  }
  const el = document.getElementById('svcNote');
  if (el) el.innerHTML = serviceNoteHtml();
}
function serviceNoteHtml() {
  const s = SERVICE_CHARGE;
  if (!s) return '';
  const pct = String(s.pct).replace('.', ',');
  const who = s.minGuests > 1 ? `, если за столом от ${s.minGuests} гостей` : '';
  return `<p class="small muted" style="margin:-4px 0 12px">В зале к счёту добавляется «${esc(s.title)}» ${pct} %${who}. С собой и доставка — без него.</p>`;
}

// ---------- СЧАСТЛИВЫЕ ЧАСЫ ----------
// Тот же расчёт, что в кассе (lib/utils/happy_price.dart). Только за столом:
// навынос и доставка — по обычным ценам. Цену в счёт ставит касса.
const TOBACCO_RE = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар/i;
let HAPPY = [];
let MENU_CATS = [];
function watchHappyHours() {
  if (!state.root) return;
  getDocs(collection(state.root, 'happyHours')).then((s) => {
    HAPPY = s.docs.map((d) => d.data() || {}).filter((h) => h.confirmed === true && h.active !== false);
  }).catch(() => { HAPPY = []; });
}
function happyNow(at = new Date()) {
  return HAPPY.filter((h) => {
    const p = Number(h.discountPercent) || 0;
    return p > 0 && p < 100 && inWindow(at, Number(h.fromMinutes) || 0, Number(h.toMinutes) || 0, h.weekdays);
  });
}
// Когда подают раздел («Завтраки»): те же правила, что в lib/models/serve_hours.dart.
function serveOf(item) {
  const own = MENU_CATS.find((c) => c.id === item.categoryId) || {};
  const ok = (s) => (s && Array.isArray(s.days) && s.days.length && Number.isInteger(s.from) && Number.isInteger(s.to) && s.from !== s.to ? s : null);
  return ok(own.serve) || ok((MENU_CATS.find((c) => c.id === own.parentId) || {}).serve);
}
function inWindow(at, from, to, days) {
  const m = at.getHours() * 60 + at.getMinutes();
  const wd = at.getDay() || 7;
  const night = to < from && m < to;
  if (from === to || !(days || []).includes(night ? (wd + 5) % 7 + 1 : wd)) return false;
  return to > from ? m >= from && m < to : m >= from || m < to;
}
const served = (item) => { const s = serveOf(item); return !s || inWindow(new Date(), s.from, s.to, s.days); };
const hmOf = (m) => `${String(Math.floor(m / 60) % 24).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
const serveText = (s) => `Подаём ${hmOf(s.from)}–${hmOf(s.to)}`;

function happyRule(item) {
  if (!HAPPY.length || !(state.profile && state.profile.activeSessionId) || item.hourly === true) return null;
  const cat = MENU_CATS.find((c) => c.id === item.categoryId) || {};
  if (item.tobacco === true || cat.kind === 'hookah' || TOBACCO_RE.test(`${item.name || ''} ${cat.name || ''}`)) return null;
  return happyNow().filter((h) => {
    const ids = h.categoryIds || [];
    return !ids.length || ids.includes(item.categoryId) || (cat.parentId && ids.includes(cat.parentId));
  }).sort((a, b) => b.discountPercent - a.discountPercent)[0] || null;
}
function happyCut(price, percent) {
  const v = price * (100 - percent) / 100;
  const r = Number.isInteger(price) && price >= 10 ? Math.round(v) : Math.round(v * 100) / 100;
  return r > 0 ? r : 0.01;
}
/** Цена с добавками для гостя за столом — с учётом акции. */
function tablePrice(item, mods) {
  const h = happyRule(item);
  return h ? happyCut(priceWith(item, mods), h.discountPercent) : priceWith(item, mods);
}
function happyPriceHtml(item) {
  const h = happyRule(item);
  return h ? `<s class="was">${money(item.price)}</s> ${money(happyCut(Number(item.price) || 0, h.discountPercent))}` : money(item.price);
}
function happyNoteHtml() {
  if (!(state.profile && state.profile.activeSessionId)) return '';
  const hm = (m) => `${String(Math.floor(m / 60)).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
  return happyNow().map((h) => `<p class="happy-note">${esc(h.title || 'Счастливые часы')} до ${hm(Number(h.toMinutes) || 0)}: −${String(h.discountPercent).replace('.', ',')} %</p>`).join('');
}

// ---------- ТАЙМ-КАФЕ ----------
// Тариф заведения (settings/timeCafe) и тот же расчёт, что на кассе
// (lib/utils/time_cafe.dart): округление вверх до шага, минимум, первый
// час по своей цене, стоп-чек за гостя. Касса пересчитывает время на
// момент оплаты — гость видит ту же сумму заранее.
let TIME_CAFE = null;
const TIME_CAFE_LINE = 'timecafe';

async function loadTimeCafe() {
  try {
    const snap = await getDoc(doc(state.root, 'settings', 'timeCafe'));
    const m = snap.exists() ? snap.data() : {};
    const num = (v) => (Number.isFinite(Number(v)) && Number(v) > 0 ? Number(v) : 0);
    const round = [1, 5, 15, 30, 60].includes(Math.round(num(m.roundMinutes))) ? Math.round(num(m.roundMinutes)) : 1;
    TIME_CAFE = m.enabled === true && num(m.pricePerHour) > 0 ? {
      price: num(m.pricePerHour),
      first: num(m.firstHourPrice),
      min: Math.min(600, Math.round(num(m.minMinutes))),
      round,
      stop: num(m.stopCheck),
    } : null;
  } catch (_) {
    TIME_CAFE = null; // нет прав или сети — время не показываем
  }
}

function timeCafeMinutes(ms) {
  const t = TIME_CAFE;
  const mins = Math.ceil(Math.max(0, ms) / 60000);
  let billed = mins <= 0 ? t.round : Math.ceil(mins / t.round) * t.round;
  if (billed < t.min) billed = t.min;
  return billed;
}

function timeCafeCost(ms) {
  const t = TIME_CAFE;
  const m = timeCafeMinutes(ms);
  const first = t.first > 0 ? t.first : t.price;
  const firstPart = Math.min(m, 60);
  let c = Math.round(first * firstPart / 60 + t.price * (m - firstPart) / 60);
  if (t.stop > 0 && c > t.stop) c = t.stop;
  return c;
}

function timeLabel(minutes) {
  const h = Math.floor(minutes / 60), m = minutes % 60;
  if (h === 0) return `${m} мин`;
  if (m === 0) return `${h} ч`;
  return `${h} ч ${String(m).padStart(2, '0')} мин`;
}

/// Строки счёта с временем на сейчас: строку тайм-кафе по тарифу касса
/// пересчитает при оплате, «вручную» — оставит как есть; если времени в
/// счёте ещё нет, показываем его отдельной строкой.
function billWithTime(s) {
  const items = (s.orderItems || []).map((i) => ({ ...i }));
  if (!TIME_CAFE || s.orderType) return { items, time: null };
  const start = toDate(s.startTime);
  if (!start) return { items, time: null };
  const ms = Date.now() - start.getTime();
  const per = timeCafeCost(ms);
  const label = timeLabel(timeCafeMinutes(ms));
  const line = items.find((i) => i.menuItemId === TIME_CAFE_LINE);
  if (line) {
    if (!String(line.name || '').endsWith(' · вручную')) {
      line.price = per;
      line.name = `Время в тайм-кафе · ${label}`;
      line.live = true;
    }
    return { items, time: { per: Number(line.price) || 0, guests: Number(line.qty) || 1, label } };
  }
  const guests = Math.max(1, Number(s.guests) || 1);
  items.push({ menuItemId: TIME_CAFE_LINE, name: `Время за столом · ${label}`, price: per, qty: guests, live: true, pending: true });
  return { items, time: { per, guests, label } };
}

function tierOf(spent) {
  let t = TIERS[0];
  for (const x of TIERS) if (spent >= x.from) t = x;
  return t;
}
function nextTier(spent) {
  return TIERS.find((x) => x.from > spent) || null;
}
/// Металл карточки бонусов под уровень: бронза, серебро, золото, платина,
/// алмаз — по названию уровня, а если заведение назвало уровни по-своему —
/// по порядку. Те же цвета, что в приложении (TierMetal, kolibri_theme.dart).
const TIER_METALS = ['bronze', 'silver', 'gold', 'platinum', 'diamond'];
function tierMetal(tier) {
  const t = String((tier && tier.name) || '').toLowerCase();
  if (/бронз|bronze/.test(t)) return 'bronze';
  if (/сереб|silver/.test(t)) return 'silver';
  if (/золот|gold/.test(t)) return 'gold';
  if (/платин|platin/.test(t)) return 'platinum';
  if (/алмаз|бриллиант|diamond/.test(t)) return 'diamond';
  const i = TIERS.indexOf(tier);
  return TIER_METALS[Math.max(0, Math.min(TIER_METALS.length - 1, i))];
}

// ---------- МАРШРУТЫ ----------

function route() {
  // Открыли ссылку для входа, когда приложение уже было открыто, — ключ
  // читается при запуске: перезапускаемся.
  if (KEY_RE.test(location.hash)) { location.reload(); return; }
  clearScreen();
  const hash = location.hash || '#/';
  // #/t/{стол} или #/t/{стол}/{секрет стола из QR}.
  const bind = hash.match(/^#\/t\/([^/]+)(?:\/([^/]+))?$/);
  const tab = bind ? 'table' : (hash.replace('#/', '') || 'home');

  // «Ещё» — подраздел профиля, отдельной вкладки у него нет: пусть в
  // нижнем меню остаётся подсвеченным «Профиль», а не гаснет всё сразу.
  const activeTab = tab === 'extras' ? 'profile'
    : tab === 'checkout' ? 'menu'
      : tab.startsWith('order/') ? 'table'
        : (tab === '' ? 'home' : tab);
  document.querySelectorAll('.tabbar a').forEach((a) => {
    a.classList.toggle('on', a.dataset.tab === activeTab);
  });
  window.scrollTo(0, 0);

  if (bind) return bindToTable(decodeURIComponent(bind[1]), bind[2] ? decodeURIComponent(bind[2]) : '');
  const hall = hash.match(/^#\/hall(\/pick)?$/);
  if (hall) return screenHall(!!hall[1]);
  // Доставка и с собой: оформление и экран заказа.
  if (hash === '#/checkout') return screenCheckout();
  const ord = hash.match(/^#\/order\/([A-Za-z0-9_-]{1,64})$/);
  if (ord) return screenOrder(ord[1]);

  switch (tab) {
    case 'scan': return screenScan();
    case 'menu': return screenMenu();
    case 'booking': return screenBooking();
    case 'table': return screenTable();
    case 'profile': return screenProfile();
    case 'extras': return screenExtras();
    default: return screenHome();
  }
}

registerServiceWorker();
if (savedLang() !== 'ru') setLang(savedLang(), { save: false });
boot();

// ---------- ГЛАВНАЯ ----------

function screenHome() {
  const p = state.profile || {};
  const spent = Number(p.totalSpent) || 0;
  const tier = tierOf(spent);
  const next = nextTier(spent);
  const name = (p.name || '').trim();
  const hour = new Date().getHours();
  const hello = hour < 5 ? 'Доброй ночи' : hour < 12 ? 'Доброе утро'
    : hour < 18 ? 'Добрый день' : 'Добрый вечер';

  screenEl().innerHTML = `
    <div class="overline">${esc(brandDisplayName())}</div>
    <h1 class="display">${esc(hello)}${name ? ',<br><em>' + esc(name) + '</em>' : ''}</h1>

    ${bonusesHidden(p) ? '' : `<div class="card tier metal-${tierMetal(tier)}">
      <div class="overline">Ваши бонусы</div>
      <div class="bonus">${bonusesText(p.bonusBalance)}</div>
      <div class="small muted">1 бонус = 1 ₽ при оплате</div>
      ${bonusTermHtml(p)}
      <div class="small muted">Уровень «${esc(tier.name)}»${ACCRUAL_OFF ? '' : ` · кешбэк ${tier.cashback}%`}</div>
      ${ACCRUAL_OFF ? '' : next ? `
        <div class="bar"><i style="width:${progressPercent(spent)}%"></i></div>
        <div class="small muted">До уровня «${esc(next.name)}» осталось
          ${money(next.from - spent)} — кешбэк вырастет до ${next.cashback}%</div>
      ` : `<div class="small muted" style="margin-top:8px">Максимальный уровень — спасибо, что вы с нами</div>`}
    </div>`}
    ${walletHtml(p)}

    ${promoHtml(p)}
    <div id="soon"></div>
    <div id="stories"></div>

    <h2>Быстрые действия</h2>
    <div class="btn-row">
      <a class="btn btn-ghost" href="#/booking">${ic('calendar')}Забронировать</a>
      <a class="btn btn-ghost" href="#/menu">${ic('menu')}Меню</a>
    </div>
    <div style="height:10px"></div>
    <a class="btn btn-primary" href="#/scan">${ic('scan')}Я за столом — сканировать QR</a>
    ${langButtonHtml('home')}
  `;

  bindLangButtons(screenEl());
  // Афиша заведения переводится вместе с меню (ИИ заведения, один раз).
  if (menuLang !== 'ru') probeMenuLang(() => { if ((location.hash || '#/') === '#/') route(); });
  renderStories();
  renderBookingSoon('soon');
  bindPromo();
}

// ---------- ПОДАРОК «ВЕРНУТЬ ГОСТЯ» ----------
// Сервер (guest-marketing.js) кладёт в профиль promo: заголовок, текст,
// бонусы, до какой даты показывать. Гость закрыл карточку — больше её не
// показываем (запоминаем id на этом устройстве).
const promoSeenKey = () => `zalpos.promoSeen.${state.chainId || state.tenantId}`;

function activePromo(p) {
  const promo = p && p.promo;
  if (!promo || !promo.id || !promo.title) return null;
  const until = toDate(promo.until);
  if (until && until < new Date()) return null;
  try { if (localStorage.getItem(promoSeenKey()) === String(promo.id)) return null; } catch (_) { /* приватный режим */ }
  return promo;
}

function promoHtml(p) {
  const promo = activePromo(p);
  if (!promo) return '';
  const bonus = Number(promo.bonus) || 0;
  return `<div class="card" id="promoCard" style="border-color:color-mix(in srgb, var(--gold) 55%, transparent)">
    <div class="overline" style="color:var(--gold)">${ic('gift', 'inline')}Подарок от заведения</div>
    <div style="font-weight:600;font-size:17px;margin:6px 0">${esc(promo.title)}</div>
    <div class="small muted" style="line-height:1.5">${esc(promo.text || '')}</div>
    ${bonus > 0 ? `<div style="margin-top:10px;font-weight:600">+${esc(String(bonus))} бонусов уже на счету</div>` : ''}
    <button class="btn-ghost" id="promoOk" style="margin-top:12px">Понятно</button>
  </div>`;
}

function bindPromo() {
  const btn = $('promoOk');
  if (!btn) return;
  btn.onclick = () => {
    const promo = activePromo(state.profile);
    try { if (promo) localStorage.setItem(promoSeenKey(), String(promo.id)); } catch (_) { /* приватный режим */ }
    const card = $('promoCard');
    if (card) card.remove();
  };
}

/** Галочка «Получать подарки и предложения» в профиле. */
function bindAdsConsent() {
  const box = $('adsOn');
  if (!box) return;
  const link = $('adsText');
  if (link) link.onclick = (e) => { e.preventDefault(); showConsentText('ads'); };
  box.onchange = async () => {
    const on = box.checked;
    box.disabled = true;
    try {
      await gatewayPost('/guestAdsConsent', { on, edition: ADS_EDITION, source: 'web' });
      if (state.profile) state.profile = { ...state.profile, adsConsent: on };
      toast(on ? 'Будем присылать подарки и предложения' : 'Больше не будем присылать предложения');
    } catch (e) {
      box.checked = !on;
      toast(e.message && !/оплаты/.test(e.message) ? e.message : 'Не получилось сохранить — проверьте интернет');
    } finally {
      box.disabled = false;
    }
  };
}

function progressPercent(spent) {
  const tier = tierOf(spent);
  const next = nextTier(spent);
  if (!next) return 100;
  const span = next.from - tier.from;
  return Math.max(0, Math.min(100, ((spent - tier.from) / span) * 100));
}

function renderStories() {
  const box = $('stories');
  if (!box) return;
  sub(onSnapshot(collection(state.root, 'stories'), (snap) => {
    const now = new Date();
    const list = snap.docs
      .map((d) => ({ id: d.id, ...d.data() }))
      .filter((s) => s.published === true)
      .filter((s) => {
        const until = toDate(s.publishUntil);
        return !until || until > now;
      })
      .sort((a, b) => (a.order || 0) - (b.order || 0));
    if (!list.length) { box.innerHTML = ''; return; }

    // Карточка афиши: фото из меню на всю карточку с вуалью, заголовок
    // антиквой, кнопка-пилюля; без фото — мягкий фон цвета заведения.
    const go = (s) => (s.action === 'menu' ? '#/menu' : s.action === 'booking' ? '#/booking' : '');
    // Нажатие на карточку — карточка целиком (весь текст, ссылки, кнопка):
    // в ленте помещается только начало текста.
    box.innerHTML = `<h2>Афиша</h2><div class="story-row${list.length === 1 ? ' one' : ''}">` + list.map((s, i) => {
      const img = imgUrl(s.imageUrl);
      const href = go(s);
      return `<div class="story${img ? ' has-img' : ''}" role="button" tabindex="0" data-story="${i}">
        ${img ? `<img src="${esc(img)}" alt="" loading="lazy" onerror="this.closest('.story').classList.remove('has-img');this.remove()">` : ''}
        <div class="story-body">
          <div class="story-title" data-notr>${esc(trMenu(s.title))}</div>
          <div class="story-text" data-notr>${linkify(trMenu(s.text))}</div>
          <span class="story-cta">${s.actionLabel && href ? `<span data-notr>${esc(trMenu(s.actionLabel))}</span>` : 'Подробнее'} ${ic('next')}</span>
        </div>
      </div>`;
    }).join('') + `</div>`;
    const open = (e) => {
      if (e.target.closest('a')) return;
      const card = e.target.closest('[data-story]');
      if (card) openStory(list[Number(card.dataset.story)], go);
    };
    box.onclick = open;
    box.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); open(e); } };
  }, () => { box.innerHTML = ''; }));
}

/** Карточка афиши целиком: фото, заголовок, весь текст с рабочими ссылками
 *  и кнопка перехода (меню/бронь). */
function openStory(s, go) {
  if (!s) return;
  const img = imgUrl(s.imageUrl);
  const href = go(s);
  const el = document.createElement('div');
  el.className = 'sheet-backdrop';
  el.innerHTML = `<div class="sheet story-sheet" role="dialog" aria-modal="true" aria-label="${esc(s.title || 'Афиша')}">
    <div class="sheet-grip"></div>
    ${img ? `<img class="story-sheet-img" src="${esc(img)}" alt="" onerror="this.remove()">` : ''}
    <div class="story-sheet-title" data-notr>${esc(trMenu(s.title))}</div>
    <div class="story-sheet-text" data-notr>${linkify(trMenu(s.text))}</div>
    ${href ? `<button class="btn-primary" data-go style="margin-top:16px">${s.actionLabel ? `<span data-notr>${esc(trMenu(s.actionLabel))}</span>` : esc(s.action === 'menu' ? 'Смотреть меню' : 'Забронировать')}</button>` : ''}
    <button class="btn-link" data-close style="width:100%;margin-top:8px">Закрыть</button>
  </div>`;
  const close = () => el.remove();
  el.addEventListener('click', (e) => {
    if (e.target.closest('[data-go]')) { close(); location.hash = href; return; }
    if (e.target === el || e.target.closest('[data-close]')) close();
  });
  document.body.appendChild(el);
}

// ---------- МЕНЮ ----------

/** Ссылка на политику обработки данных под формами с именем и телефоном
 *  (ст. 18.1 152-ФЗ): кто, зачем и где обрабатывает данные, описано в ней. */
function privacyNotice() {
  return `<p class="small" style="margin:12px 0 0;text-align:center">
    <a class="policy-link" href="https://zalpos.ru/#/legal/privacy" target="_blank" rel="noopener">Политика обработки данных</a></p>`;
}

// ---------- СОГЛАСИЕ ГОСТЯ ----------
// Оператор данных гостей — сервис ZalPOS (оферта, раздел 7); заведение
// обрабатывает их по его поручению. Перед первой отправкой имени, телефона
// или адреса — согласие на обработку (ст. 9 152-ФЗ), одна галочка: данные
// хранятся только в РФ, трансграничной передачи нет. С 1 сентября 2025 года
// согласие оформляется отдельно от других документов. Отметка пишется на
// сервер в РФ (доказательство), её редакция — в профиль и в localStorage.
// Текст — как в приложении (lib/client/services/guest_consent.dart).
const CONSENT_EDITION = '2026-12-26';
const CONSENT_EDITION_LABEL = 'Редакция от 26 декабря 2026 г.';

// Реквизиты ZalPOS — оператора (platformConfig/legal, открыты для чтения).
let platformLegal = null;
let platformLegalLoad = null;
function loadPlatformLegal() {
  if (!platformLegalLoad) {
    platformLegalLoad = getDoc(doc(state.db, 'platformConfig', 'legal'))
      .then((d) => { platformLegal = d.exists() ? d.data() : {}; })
      .catch(() => { platformLegalLoad = null; });
  }
  return platformLegalLoad;
}
const consentKey = () => `guest_consent:${state.tenantId}:${state.uid}`;

function consentGiven() {
  if ((state.profile || {}).consentEdition === CONSENT_EDITION) return true;
  try { return localStorage.getItem(consentKey()) === CONSENT_EDITION; } catch (_) { return false; }
}

/** Галочка над кнопкой отправки; согласие уже дано — ничего. */
function consentHtml() {
  if (consentGiven()) return '';
  loadPlatformLegal();
  return `<div class="consent" data-consent-box>
    <label class="consent-row"><input type="checkbox" data-consent="pd">
      <span>Даю <a href="#" data-consent-text="pd">согласие на обработку персональных данных</a>
      и принимаю <a href="https://zalpos.ru/#/legal/privacy" target="_blank" rel="noopener">политику конфиденциальности</a></span></label>
    <p class="small muted consent-hint">Отметьте пункт, чтобы продолжить</p>
  </div>`;
}

/** Подсказка, если галочка не отмечена. */
const consentToast = () => 'Отметьте согласие на обработку данных';

function consentBoxOf(btn) {
  return btn && btn.parentElement && btn.parentElement.querySelector('[data-consent-box]');
}

/** Галочка у кнопки [btn] отмечена (или согласие уже дано). */
function consentReady(btn) {
  const box = consentBoxOf(btn);
  return consentGiven() || (!!box && [...box.querySelectorAll('[data-consent]')].every((c) => c.checked));
}

/** Оживляет галочку над кнопкой [btn]: кнопка неактивна, пока она не
 *  отмечена. [extraOk] — остальные условия кнопки (корзина не пуста). */
function bindConsent(btn, extraOk = () => true) {
  const box = consentBoxOf(btn);
  const ready = () => consentReady(btn);
  const sync = () => {
    if (btn) btn.disabled = !(ready() && extraOk());
    const hint = box && box.querySelector('.consent-hint');
    if (hint) hint.style.display = ready() ? 'none' : '';
  };
  if (box) {
    box.querySelectorAll('[data-consent]').forEach((c) => c.addEventListener('change', sync));
    box.querySelectorAll('[data-consent-text]').forEach((a) => a.addEventListener('click', (e) => {
      e.preventDefault();
      showConsentText();
    }));
  }
  sync();
  return { ready, sync };
}

/** Записать согласие на сервер в РФ до отправки данных. */
async function commitConsent() {
  if (consentGiven()) return;
  try {
    await piiPost({ tenantId: state.tenantId, kind: 'guest_consent', edition: CONSENT_EDITION, pd: true });
  } catch (_) {
    throw new Error('Согласие не сохранилось — проверьте интернет и попробуйте снова');
  }
  try { localStorage.setItem(consentKey(), CONSENT_EDITION); } catch (_) {}
}

/** Оператор — правообладатель платформы ZalPOS с реквизитами. */
function consentOperator() {
  const l = platformLegal || {};
  const raw = String(l.fullName || '').trim();
  const ogrn = String(l.ogrnip || '').trim();
  const inn = String(l.inn || '').trim();
  const address = String(l.address || '').trim();
  if (!raw || !inn) {
    return 'сервис ZalPOS — индивидуальный предприниматель, правообладатель платформы ZalPOS (реквизиты — в политике конфиденциальности на zalpos.ru)';
  }
  const isOrg = !/^ИП\s|индивидуальн/i.test(raw) && ogrn.length === 13;
  let who = raw;
  if (!isOrg) {
    let name = raw.replace(/^(ИП|индивидуальный\s+предприниматель)\s+/i, '').trim();
    if (name === name.toUpperCase()) {
      name = name.toLowerCase().replace(/(^|[\s\-.])([a-zа-яё])/g, (m, p, c) => p + c.toUpperCase());
    }
    who = `индивидуальный предприниматель ${name}`;
  }
  const parts = [`ИНН ${inn}`, ogrn ? `${isOrg ? 'ОГРН' : 'ОГРНИП'} ${ogrn}` : '', address ? `адрес: ${address}` : ''].filter(Boolean);
  return `сервис ZalPOS — ${who} (${parts.join(', ')})`;
}

function consentVenue() {
  const name = String((state.venue || {}).name || '').trim();
  return name ? `заведения «${name}»` : 'заведения';
}

function consentTexts() {
  const op = consentOperator();
  return {
    title: 'Согласие на обработку персональных данных',
    body: [
      `Отмечая этот пункт, я свободно, своей волей и в своём интересе даю согласие оператору — ${op} — на обработку моих персональных данных на условиях ниже.`,
      'Какие данные: имя; номер телефона; адрес электронной почты, если я его укажу; день и месяц рождения, если я их укажу; адрес доставки, если я оформлю доставку; сведения о бронированиях, заказах, посещениях, бонусах и отзывах; идентификатор устройства.',
      'Зачем: бронирование столов и лист ожидания; приём, оплата и доставка заказов; программа лояльности (бонусы, уровни, скидки) в заведениях, работающих на ZalPOS; связь со мной по брони и заказу; отправка чеков на почту; уведомления в приложении.',
      'Что с ними делают: сбор, запись, систематизация, накопление, хранение, уточнение, извлечение, использование, передача (предоставление, доступ), блокирование, удаление и уничтожение — с использованием средств автоматизации.',
      `По поручению оператора мои данные обрабатывают работники ${consentVenue()}, в котором я бронирую или делаю заказ, — только в программе ZalPOS и только чтобы меня обслужить.`,
      'Имя, телефон, почта и адрес хранятся на сервере в России и за её пределы не передаются.',
      'Согласие действует до его отзыва, но не дольше 3 лет с последнего посещения. Отозвать согласие и удалить данные можно кнопкой «Удалить мои данные» в профиле, письмом оператору или через заведение; накопленные бонусы при этом аннулируются.',
    ],
  };
}

/** Согласия ещё нет, а действие отправит данные из профиля (лист
 *  ожидания): спрашиваем отдельным окном. true — согласие записано. */
function askConsent() {
  if (consentGiven()) return Promise.resolve(true);
  return new Promise((resolve) => {
    const el = document.createElement('div');
    el.className = 'sheet-backdrop';
    el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="Нужно ваше согласие">
      <div class="sheet-grip"></div>
      <h2 style="margin:0 0 12px">Нужно ваше согласие</h2>
      <div>${consentHtml()}<button class="btn-primary" data-ok>Продолжить</button></div>
      <button class="btn-ghost" data-cancel style="margin-top:10px">Отмена</button>
    </div>`;
    document.body.appendChild(el);
    const ok = el.querySelector('[data-ok]');
    bindConsent(ok);
    const done = (v) => { el.remove(); resolve(v); };
    el.addEventListener('click', (e) => { if (e.target === el || e.target.closest('[data-cancel]')) done(false); });
    ok.onclick = async () => {
      ok.disabled = true;
      try {
        await commitConsent();
        done(true);
      } catch (e) {
        toast(e.message);
        ok.disabled = false;
      }
    };
  });
}

// ---------- СОГЛАСИЕ НА ПРЕДЛОЖЕНИЯ (РЕКЛАМА) ----------
// Отдельная галочка в профиле, не отмечена по умолчанию: ст. 18 закона
// «О рекламе», ст. 15 152-ФЗ. Записывает сервер в РФ (saas-gateway,
// guest-marketing.js) с датой и редакцией текста; отказ — та же галочка.
const ADS_EDITION = '2026-11-09';

function adsConsentTexts() {
  return {
    title: 'Согласие на получение предложений',
    label: 'Редакция от 9 ноября 2026 г.',
    body: [
      `Отмечая этот пункт, я даю согласие получать в приложении ${consentVenue()} сообщения об акциях, подарках, бонусах и специальных предложениях заведения. По поручению заведения их направляет ${consentOperator()}.`,
      'Для этого используются сведения о моих посещениях, покупках и бонусах в заведении (ст. 15 закона № 152-ФЗ). Сообщения приходят только в приложение заведения — без SMS, звонков и писем; данные не покидают Россию.',
      'Предложения приходят не чаще одного раза в месяц. Табак, кальяны и алкоголь в них не рекламируются.',
      'Согласие добровольное: без него бонусы, бронирование и заказы работают как обычно. Отказаться можно в любой момент — снимите отметку в профиле, и сообщения прекратятся сразу.',
    ],
  };
}

/** Окно-шторка вместо системных confirm()/alert(): текст переводится на язык
 *  гостя (i18n.js переводит страницу, системные окна — нет) и выглядит как
 *  приложение. Первый абзац (до пустой строки) — заголовок. cancel: '' — только «Понятно». */
function guestAsk(text, { ok = 'Да', cancel = 'Отмена', danger = false } = {}) {
  return new Promise((done) => {
    const [title, ...rest] = String(text).split('\n\n');
    const el = document.createElement('div');
    el.className = 'sheet-backdrop';
    el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="${esc(title)}">
      <div class="sheet-grip"></div>
      <h2 style="margin:0 0 10px">${esc(title)}</h2>
      ${rest.map((p) => `<p style="margin:0 0 12px;line-height:1.5">${esc(p)}</p>`).join('')}
      <button class="btn-primary" data-ok style="margin-top:8px${danger ? ';background:var(--danger, #b42318)' : ''}">${esc(ok)}</button>
      ${cancel ? `<button class="btn-ghost" data-no style="margin-top:8px">${esc(cancel)}</button>` : ''}
    </div>`;
    const close = (v) => { el.remove(); done(v); };
    el.addEventListener('click', (e) => {
      if (e.target.closest('[data-ok]')) close(true);
      else if (e.target === el || e.target.closest('[data-no]')) close(false);
    });
    document.body.appendChild(el);
    el.querySelector('[data-ok]').focus();
  });
}

async function showConsentText(kind = 'pd') {
  await loadPlatformLegal();
  const t = kind === 'ads' ? adsConsentTexts() : consentTexts();
  const el = document.createElement('div');
  el.className = 'sheet-backdrop';
  el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="${esc(t.title)}">
    <div class="sheet-grip"></div>
    <h2 style="margin:0 0 4px">${esc(t.title)}</h2>
    <p class="small muted" style="margin:0 0 14px">${esc(t.label || CONSENT_EDITION_LABEL)}</p>
    ${t.body.map((p) => `<p style="margin:0 0 12px;line-height:1.5">${esc(p)}</p>`).join('')}
    <button class="btn-primary" data-close style="margin-top:8px">Понятно</button>
  </div>`;
  const close = () => el.remove();
  el.addEventListener('click', (e) => { if (e.target === el || e.target.closest('[data-close]')) close(); });
  document.body.appendChild(el);
}

// 15-ФЗ: табак нельзя рекламировать и продавать дистанционно, а в месте
// продажи его показывают списком без изображений. Поэтому вне заведения
// табачных позиций в меню не видно, а за столом они идут без фото.

function screenMenu() {
  screenEl().innerHTML = `<h1>Меню</h1><div id="svcNote">${serviceNoteHtml()}</div><div id="happyNote">${happyNoteHtml()}</div><div id="menu"><div class="spinner"></div></div>`;

  let cats = [];
  let items = [];
  // Как в кассе: null — плитки категорий, id — открытая категория,
  // '__tobacco' — перечень табака.
  let activeCat = null;
  // Подкатегория внутри открытого раздела; '' — «Все».
  let activeSub = '';
  let search = '';

  const draw = () => {
    const box = $('menu');
    if (!box) return;
    if (!items.length) {
      box.innerHTML = `<p class="muted">Меню пока пустое.</p>`;
      return;
    }
    const atTable = !!(state.profile && state.profile.activeSessionId);
    if ($('happyNote')) $('happyNote').innerHTML = happyNoteHtml();
    const catName = (id) => (cats.find((c) => c.id === id) || {}).name || '';
    // Категория кальянного цеха — кальяны, как бы ни называлась («Миксы»).
    const catKind = (id) => (cats.find((c) => c.id === id) || {}).kind || '';
    const tobacco = (i) => i.tobacco === true || i.kind === 'hookah' || catKind(i.categoryId) === 'hookah'
      || TOBACCO_RE.test(i.name || '') || TOBACCO_RE.test(catName(i.categoryId));
    const regular = items.filter((i) => !tobacco(i));
    // Табак — только гостю за столом: продавать его дистанционно нельзя.
    // Показываем отдельным строгим перечнем (ст. 19 закона № 15-ФЗ): чёрные
    // буквы одного размера на белом, по алфавиту, с ценой, без изображений.
    const tobaccoItems = atTable ? items.filter(tobacco) : [];
    const hidden = atTable ? 0 : items.length - regular.length;
    // Не за столом — заказ с доставкой или с собой: алкоголь и табак так
    // не продаются (законы № 171-ФЗ и № 15-ФЗ), кнопок у них нет.
    const canTakeAway = (i) => deliveryOn() && !remoteSaleBanned(i, cats.find((c) => c.id === i.categoryId) || '');

    // Категории в порядке справочника; позиции без категории — «Прочее».
    // Подкатегории («Пиво» → «Светлое») — внутри своего раздела: на плитке
    // все позиции, на странице раздела — строка подкатегорий. Подкатегория
    // без живого раздела — обычный раздел.
    const sections = [];
    const known = new Set();
    const byId = new Map(cats.map((c) => [c.id, c]));
    const isTop = (c) => !c.parentId || !byId.has(c.parentId) || byId.get(c.parentId).parentId || c.parentId === c.id;
    cats.filter(isTop).forEach((c) => {
      const kids = cats.filter((k) => k.parentId === c.id && !isTop(k));
      const family = new Set([c.id, ...kids.map((k) => k.id)]);
      family.forEach((id) => known.add(id));
      const list = regular.filter((i) => family.has(i.categoryId));
      const subs = kids.filter((k) => list.some((i) => i.categoryId === k.id)).map((k) => ({ id: k.id, name: k.name || '' }));
      if (list.length) sections.push({ id: c.id, name: c.name || '', imageUrl: c.imageUrl || '', items: list, subs });
    });
    const rest = regular.filter((i) => !known.has(i.categoryId));
    if (rest.length) sections.push({ id: '__other', name: 'Прочее', imageUrl: '', items: rest });
    if (activeCat === '__tobacco' ? !tobaccoItems.length : activeCat && !sections.some((s) => s.id === activeCat)) {
      activeCat = null;
    }

    const isHit = (i) => Number(i.popularRank) > 0 && Number(i.popularRank) <= 5;
    const qtyControls = (i) => `
              <div class="qty">
                ${cartQty(i.id) ? `
                  <button data-minus="${esc(i.id)}">−</button>
                  <span>${cartQty(i.id)}</span>` : ''}
                <button data-plus="${esc(i.id)}">+</button>
              </div>`;
    const itemCard = (i) => `
      <div class="mcard${cartQty(i.id) ? ' on' : ''}">
        <div class="mphoto">${imgUrl(i.imageUrl) ? `<img src="${esc(imgUrl(i.imageUrl))}" alt="" loading="lazy">` : ''}
          ${isHit(i) ? '<span class="hit">Хит</span>' : ''}</div>
        <div class="mbody">
          <div class="mname">${esc(trMenu(i.name))}</div>
          ${portionText(i) ? `<div class="small muted">${esc(portionText(i))}</div>` : ''}
          ${i.description ? `<div class="small muted mdesc">${esc(trMenu(i.description))}</div>` : ''}
          ${hasMods(i) ? '<div class="small muted">Можно выбрать добавки</div>' : ''}
          <div class="mfoot"><b class="mprice">${happyPriceHtml(i)}</b>${!served(i) && !cartQty(i.id) ? `<span class="small muted">${serveText(serveOf(i))}</span>` : atTable || canTakeAway(i) ? qtyControls(i)
    : deliveryOn() ? '<span class="small muted">Только в заведении</span>' : ''}</div>
        </div>
      </div>`;
    // Перечень табака (ст. 19 закона № 15-ФЗ): как строка бумажного меню —
    // название, отточие, цена; заказ словом, без иконок.
    const tobaccoControls = (i) => (state.cart[i.id]
      ? `<div class="tstep">
           <button data-minus="${esc(i.id)}" aria-label="Убрать одну">−</button>
           <span>${state.cart[i.id]}</span>
           <button data-plus="${esc(i.id)}" aria-label="Добавить ещё">+</button>
         </div>`
      : `<button class="tadd" data-plus="${esc(i.id)}" aria-label="Добавить: ${esc(i.name)}">+</button>`);
    const tobaccoBlock = (list) => `
      <div class="tobacco-list">
        <p>Табачная и никотинсодержащая продукция, кальяны. Продажа лицам младше 18 лет запрещена.</p>
        ${[...list].sort((a, b) => String(a.name).localeCompare(String(b.name), 'ru')).map((i) => `
          <div class="tobacco-row">
            <div class="tline">
              <span class="tname">${esc(i.name)}</span>
              <span class="tdots" aria-hidden="true"></span>
              <span class="tprice">${money(i.price)}</span>
            </div>
            ${tobaccoControls(i)}
          </div>`).join('')}
      </div>`;
    const backBar = (title) => `
      <div class="backbar"><button data-back aria-label="Все категории">${ic('back')}</button><h2>${esc(title)}</h2></div>`;

    const q = search.trim().toLowerCase();
    let body;
    if (q) {
      // Поиск — по всему меню сразу, как в кассе.
      const match = (i) => [i.name, i.description, trMenu(i.name), trMenu(i.description)]
        .some((v) => String(v || '').toLowerCase().includes(q));
      const found = regular.filter(match);
      const foundTobacco = tobaccoItems.filter(match);
      body = found.length || foundTobacco.length
        ? `<div class="mgrid">${found.map(itemCard).join('')}</div>${foundTobacco.length ? tobaccoBlock(foundTobacco) : ''}`
        : '<p class="muted">Ничего не найдено.</p>';
    } else if (activeCat === '__tobacco') {
      body = backBar('Табак и кальяны') + tobaccoBlock(tobaccoItems);
    } else if (activeCat) {
      const s = sections.find((x) => x.id === activeCat);
      if (activeSub && !s.subs.some((x) => x.id === activeSub)) activeSub = '';
      const shown = activeSub ? s.items.filter((i) => i.categoryId === activeSub) : s.items;
      const subBar = s.subs.length ? `<div class="msubs" role="tablist">${[{ id: '', name: 'Все' }, ...s.subs].map((x) =>
        `<button class="msub${activeSub === x.id ? ' on' : ''}" data-sub="${esc(x.id)}" role="tab" aria-selected="${activeSub === x.id}">${esc(x.id ? trMenu(x.name) : 'Все')}</button>`).join('')}</div>` : '';
      body = `${backBar(trMenu(s.name))}${subBar}<div class="mgrid">${shown.map(itemCard).join('')}</div>`;
    } else {
      const hits = regular.filter(isHit).sort((a, b) => Number(a.popularRank) - Number(b.popularRank));
      body = `
        ${hits.length ? `<h2 class="mh">Популярное</h2><div class="mstrip">${hits.map(itemCard).join('')}</div>` : ''}
        ${sections.length ? '<h2 class="mh">Категории</h2>' : ''}
        <div class="cgrid">${sections.map((s) => {
          const img = imgUrl(s.imageUrl) || imgUrl((s.items.find((i) => imgUrl(i.imageUrl)) || {}).imageUrl);
          return `<button class="ctile" data-cat="${esc(s.id)}">
            ${img ? `<img src="${esc(img)}" alt="" loading="lazy">` : `<span class="cinitial" aria-hidden="true" data-notr>${esc((trMenu(s.name) || '').trim().charAt(0))}</span>`}
            <span class="cname">${esc(trMenu(s.name))}<small>${serveOf({ categoryId: s.id }) ? serveText(serveOf({ categoryId: s.id })) : `${s.items.length} ${plural(s.items.length, 'позиция', 'позиции', 'позиций')}`}</small></span>
          </button>`;
        }).join('')}</div>
        ${tobaccoItems.length ? `<button class="tobacco-tile" data-cat="__tobacco">
          <span class="tt-text"><b>Табак и кальяны</b>
            Перечень с ценами, ${tobaccoItems.length} ${plural(tobaccoItems.length, 'позиция', 'позиции', 'позиций')}.
            Продажа лицам младше 18 лет запрещена.</span>
          <span class="tt-go" aria-hidden="true">→</span></button>` : ''}
        ${hidden ? `<p class="small muted">Часть позиций (18+) видна только в заведении,
          когда вы за столом.</p>` : ''}`;
    }

    // Арабский перевод — строки справа налево, сама вёрстка остаётся прежней.
    box.classList.toggle('mlang-rtl', menuLang === 'ar');
    box.innerHTML = `
      <input id="menuSearch" class="msearch" type="search" placeholder="Поиск по меню" value="${esc(search)}">
      ${body}
      ${atTable ? cartBlock(items, false, upsellBlock(pickUpsell(regular, state.cart, (i) => !hasMods(i) && served(i))))
    : deliveryOn() ? cartBlock(items, true, upsellBlock(pickUpsell(regular, state.cart, (i) => !hasMods(i) && served(i) && canTakeAway(i)))) : `
        <p class="small muted">Чтобы заказать из приложения, откройте свой
        стол — отсканируйте QR-код на столе камерой телефона.</p>`}
      ${langButtonHtml('menu')}
    `;

    const input = $('menuSearch');
    input.oninput = () => {
      search = input.value;
      draw();
      const again = $('menuSearch');
      again.focus();
      again.setSelectionRange(again.value.length, again.value.length);
    };
    box.querySelectorAll('[data-cat]').forEach((el) => {
      el.onclick = () => { activeCat = el.dataset.cat; activeSub = ''; draw(); window.scrollTo(0, 0); };
    });
    box.querySelectorAll('[data-sub]').forEach((el) => {
      el.onclick = () => { activeSub = el.dataset.sub; draw(); };
    });
    bindLangButtons(box, draw);
    probeMenuLang(draw);
    box.querySelectorAll('[data-back]').forEach((el) => {
      el.onclick = () => { activeCat = null; draw(); };
    });
    box.querySelectorAll('[data-plus]').forEach((el) => {
      el.onclick = () => addToCart(el.dataset.plus, items, draw);
    });
    box.querySelectorAll('[data-minus]').forEach((el) => {
      el.onclick = () => { removeFromCart(el.dataset.minus); draw(); };
    });
    const send = $('sendOrder');
    if (send) send.onclick = () => placeOrder(items, draw, tobacco);
    const go = $('goCheckout');
    if (go) go.onclick = () => { location.hash = '#/checkout'; };
  };

  sub(onSnapshot(query(collection(state.root, 'menuCategories'), orderBy('order')), (s) => {
    cats = s.docs.map((d) => ({ id: d.id, ...d.data() }));
    MENU_CATS = cats;
    draw();
  }, () => {}));

  sub(onSnapshot(collection(state.root, 'menuItems'), (s) => {
    items = s.docs.map((d) => ({ id: d.id, ...d.data() }))
      .filter((i) => i.available !== false && i.byWeight !== true)
      .sort((a, b) => String(a.name).localeCompare(String(b.name), 'ru'));
    draw();
  }, () => {}));
}

// «Отлично подойдёт к вашему заказу»: до трёх позиций из ДРУГИХ разделов меню,
// чем уже в корзине (к горячему — напиток или десерт), самые популярные первыми
// (popularRank — хиты заведения за 30 дней), по одной из раздела. allowed —
// можно ли заказать её сейчас (табак, алкоголь навынос и т. п. не предлагаем).
function pickUpsell(items, cart, allowed, limit = 3) {
  const inCart = new Set(Object.keys(cart || {}).map((k) => String(k).split('|')[0]));
  if (!inCart.size) return [];
  const cartCats = new Set(items.filter((i) => inCart.has(i.id)).map((i) => i.categoryId || ''));
  const rank = (i) => (Number(i.popularRank) > 0 ? Number(i.popularRank) : 1000);
  const pool = items
    .filter((i) => !inCart.has(i.id) && i.available !== false && Number(i.price) > 0 && !cartCats.has(i.categoryId || '') && allowed(i))
    .sort((a, b) => rank(a) - rank(b) || Number(a.price) - Number(b.price));
  const out = [];
  const usedCats = new Set();
  for (const i of pool) {
    if (usedCats.has(i.categoryId || '')) continue;
    usedCats.add(i.categoryId || '');
    out.push(i);
    if (out.length >= limit) break;
  }
  return out;
}

function upsellBlock(list) {
  if (!list.length) return '';
  return `
    <div class="upsell" aria-label="Отлично подойдёт к вашему заказу">
      <div class="upsell-title">Отлично подойдёт к вашему заказу</div>
      <div class="upsell-row">${list.map((i) => `
        <div class="upsell-card">
          ${imgUrl(i.imageUrl) ? `<img src="${esc(imgUrl(i.imageUrl))}" alt="" loading="lazy">` : ''}
          <div class="upsell-name">${esc(trMenu(i.name))}</div>
          <div class="upsell-foot"><b>${happyPriceHtml(i)}</b><button data-plus="${esc(i.id)}" aria-label="Добавить: ${esc(i.name)}">+</button></div>
        </div>`).join('')}</div>
    </div>`;
}

/** Граммовка порции, как в приложении гостя: «300 г», «0,5 л», «2 шт». */
function portionText(i) {
  const w = Number(i && i.weight) || 0;
  if (w <= 0) return '';
  const unit = String(i.weightUnit || 'g');
  const fmt = (n) => String(Math.round(n * 100) / 100).replace('.', ',');
  if (unit === 'ml') return w >= 1000 ? `${fmt(w / 1000)} л` : `${fmt(w)} мл`;
  if (unit === 'l') return `${fmt(w)} л`;
  if (unit === 'kg') return `${fmt(w)} кг`;
  if (unit === 'pcs') return `${fmt(w)} шт`;
  return w >= 1000 ? `${fmt(w / 1000)} кг` : `${fmt(w)} г`;
}

function cartBlock(items = [], delivery = false, upsell = '') {
  const ids = Object.keys(state.cart);
  if (!ids.length) {
    return delivery ? `<p class="small muted">Соберите заказ — его можно забрать самому или заказать доставку.</p>` : '';
  }
  // Итог видно из любой категории: гость ходит по плиткам и не должен
  // вспоминать, что уже выбрал.
  const count = ids.reduce((n, id) => n + state.cart[id], 0);
  const total = ids.reduce((sum, key) => {
    const { id, mods } = parseLine(key);
    const it = items.find((i) => i.id === id);
    return sum + (it ? tablePrice(it, mods) : 0) * state.cart[key];
  }, 0);
  return `${upsell}
    <div class="card">
      <div style="font-weight:600;margin-bottom:8px">Ваш заказ: ${count} ${plural(count, 'позиция', 'позиции', 'позиций')} · ${money(total)}</div>
      <div class="small muted" style="margin-bottom:12px">
        ${delivery ? 'Доставка или самовывоз: заведение позвонит и подтвердит заказ.' : orderHint()}
      </div>
      ${delivery
    ? `<button class="btn-primary" id="goCheckout">${ic('bag')}Доставка или с собой</button>`
    : '<button class="btn-primary" id="sendOrder">Отправить заказ</button>'}
    </div>`;
}

// Строка корзины: id позиции и выбранные модификаторы — как lineId в кассе.
const lineKey = (id, mods) => (mods.length ? `${id}|${mods.join('|')}` : id);
function parseLine(key) {
  const [id, ...mods] = String(key).split('|');
  return { id, mods };
}
const modGroups = (i) => (Array.isArray(i.modifierGroups) ? i.modifierGroups : [])
  .filter((g) => g && Array.isArray(g.options) && g.options.length);
const hasMods = (i) => modGroups(i).length > 0;
function priceWith(item, mods) {
  const set = new Set(mods);
  let p = Number(item.price) || 0;
  modGroups(item).forEach((g) => g.options.forEach((o) => { if (set.has(o.name)) p += Number(o.price) || 0; }));
  return p;
}
function cartQty(id) {
  return Object.keys(state.cart).reduce((n, k) => n + (parseLine(k).id === id ? state.cart[k] : 0), 0);
}

function addToCart(id, items, redraw) {
  const item = items.find((i) => i.id === id);
  if (item && !served(item)) return redraw(); // часы раздела кончились, пока меню открыто
  if (!item) return;
  if (!hasMods(item)) {
    state.cart[id] = (state.cart[id] || 0) + 1;
    state.cartOrder = [...(state.cartOrder || []).filter((k) => k !== id), id];
    return redraw();
  }
  pickModifiers(item, (mods) => {
    const key = lineKey(id, mods);
    state.cart[key] = (state.cart[key] || 0) + 1;
    state.cartOrder = [...(state.cartOrder || []).filter((k) => k !== key), key];
    redraw();
  });
}
/// «−» у позиции убирает последнюю добавленную её строку.
function removeFromCart(id) {
  const keys = (state.cartOrder || []).filter((k) => parseLine(k).id === id && state.cart[k]);
  const key = keys.length ? keys[keys.length - 1] : (state.cart[id] ? id : null);
  if (!key) return;
  state.cart[key] -= 1;
  if (state.cart[key] <= 0) {
    delete state.cart[key];
    state.cartOrder = (state.cartOrder || []).filter((k) => k !== key);
  }
}

/// Выбор модификаторов: группы с ограничениями «от … до …», как в кассе.
function pickModifiers(item, done) {
  const groups = modGroups(item);
  const chosen = groups.map(() => new Set());
  const wrap = document.createElement('div');
  wrap.className = 'modsheet';
  const check = () => {
    for (let gi = 0; gi < groups.length; gi++) {
      const g = groups[gi];
      const n = chosen[gi].size;
      const min = Number(g.min) || 0;
      const max = g.max == null ? 1 : Number(g.max);
      if (n < min) return min === 1 ? `Выберите: ${g.name}` : `${g.name}: выберите не меньше ${min}`;
      if (max > 0 && n > max) return `${g.name}: не больше ${max}`;
    }
    return '';
  };
  const paint = () => {
    const mods = groups.flatMap((g, gi) => g.options.filter((o) => chosen[gi].has(o.name)).map((o) => o.name));
    const problem = check();
    wrap.innerHTML = `
      <div class="modsheet-body" role="dialog" aria-label="${esc(item.name)}">
        <div style="font-size:20px;font-weight:700;margin-bottom:4px">${esc(item.name)}</div>
        ${groups.map((g, gi) => {
          const max = g.max == null ? 1 : Number(g.max);
          const hint = (Number(g.min) || 0) > 0 ? 'обязательно' : max === 1 ? 'по желанию, одно' : 'по желанию';
          return `<div class="small muted" style="margin:14px 0 8px">${esc(g.name)} · ${hint}</div>
            <div class="chips">${g.options.map((o) => `<button class="chip${chosen[gi].has(o.name) ? ' on' : ''}"
              data-g="${gi}" data-o="${esc(o.name)}">${esc(o.name)}${Number(o.price) ? ` +${money(o.price)}` : ''}</button>`).join('')}</div>`;
        }).join('')}
        <button class="btn-primary" id="modsOk" style="margin-top:18px" ${problem ? 'disabled' : ''}>
          ${problem ? esc(problem) : `Добавить · ${money(tablePrice(item, mods))}`}</button>
        <button class="btn-ghost" id="modsCancel" style="margin-top:10px">Отмена</button>
      </div>`;
    wrap.querySelectorAll('[data-g]').forEach((el) => {
      el.onclick = () => {
        const gi = Number(el.dataset.g);
        const set = chosen[gi];
        const max = groups[gi].max == null ? 1 : Number(groups[gi].max);
        if (set.has(el.dataset.o)) set.delete(el.dataset.o);
        else {
          if (max === 1) set.clear();
          set.add(el.dataset.o);
        }
        paint();
      };
    });
    wrap.querySelector('#modsOk').onclick = () => {
      if (check()) return;
      wrap.remove();
      done(groups.flatMap((g, gi) => g.options.filter((o) => chosen[gi].has(o.name)).map((o) => o.name)));
    };
    wrap.querySelector('#modsCancel').onclick = () => wrap.remove();
  };
  wrap.onclick = (e) => { if (e.target === wrap) wrap.remove(); };
  paint();
  document.body.appendChild(wrap);
}

/// Кому уходит часть заказа (как AppConstants.guestOrderTarget в
/// приложении): кальян — кальянщику, блюда и напитки — официанту, в баре —
/// бармену. Каждый подтверждает свою часть сам.
function orderTarget(hookahItem) {
  if (hookahItem && isHookah()) return 'hookah_master';
  return venueType() === 'bar' ? 'bartender' : 'waiter';
}
const TARGET_DAT = { hookah_master: 'кальянщику', bartender: 'бармену', waiter: 'официанту' };
const TARGET_NOM = { hookah_master: 'кальянщик', bartender: 'бармен', waiter: 'официант' };

/// Подпись после отправки: кому что ушло.
function orderSentText(targets) {
  if (targets.length > 1 && targets.includes('hookah_master')) {
    const other = targets.find((t) => t !== 'hookah_master');
    return `Заказ передан: блюда и напитки — ${TARGET_DAT[other]}, кальян — кальянщику`;
  }
  return `Заказ передан ${TARGET_DAT[targets[0] || 'waiter']} — он подтвердит его`;
}

async function placeOrder(items, redraw, isTobacco = (i) => TOBACCO_RE.test(i.name || '')) {
  const p = state.profile;
  if (!p || !p.activeSessionId) return toast('Сначала откройте свой стол');
  // Второе нажатие, пока первое отправляется, — не второй заказ.
  if (state.orderSending) return;
  const chosen = Object.entries(state.cart).map(([key, qty]) => {
    const { id, mods } = parseLine(key);
    const it = items.find((i) => i.id === id);
    return it ? { item: { menuItemId: it.id, name: it.name, price: tablePrice(it, mods), qty, ...(mods.length ? { mods } : {}) },
      target: orderTarget(isTobacco(it)) } : null;
  }).filter(Boolean);
  if (!chosen.length) return;
  // Части заказа по адресатам, в порядке позиций.
  const groups = new Map();
  chosen.forEach(({ item, target }) => {
    if (!groups.has(target)) groups.set(target, []);
    groups.get(target).push(item);
  });

  // Номера документов заказа — одни и те же, пока корзина не изменилась:
  // связь оборвалась после записи, гость нажал ещё раз — заказ не задвоится.
  const sig = JSON.stringify([p.activeSessionId, Object.entries(state.cart).sort()]);
  if (!state.orderAttempt || state.orderAttempt.sig !== sig) state.orderAttempt = { sig, ids: new Map() };
  const attempt = state.orderAttempt;
  state.orderSending = true;
  document.querySelectorAll('#sendOrder').forEach((b) => { b.disabled = true; b.textContent = 'Отправляем…'; });
  try {
    // Стол — из самого чека: гостя могли пересадить, а стол в профиле ещё
    // прежний. Без имени стола персонал видел заказ как «Стол · …» и не
    // знал, куда нести.
    let tableId = p.activeTableId || '';
    let tableName = '';
    try {
      const ses = await getDoc(doc(state.root, 'sessions', p.activeSessionId));
      if (ses.exists()) {
        tableId = ses.data().tableId || tableId;
        tableName = ses.data().tableName || '';
      }
    } catch (_) { /* не критично — заказ всё равно уйдёт с id стола */ }
    // Прошлая попытка уже дошла (ответ потерялся) — второй раз не пишем.
    const firstId = attempt.ids.get([...groups.keys()][0]);
    let delivered = false;
    if (firstId) {
      try { delivered = (await getDoc(doc(state.root, 'guestOrders', firstId))).exists(); } catch (_) { delivered = false; }
    }
    // Все части (официанту, кальянщику) — одной записью: либо уходят все, либо ни одна.
    const batch = writeBatch(state.db);
    for (const [target, list] of groups) {
      let id = attempt.ids.get(target);
      if (!id) { id = doc(collection(state.root, 'guestOrders')).id; attempt.ids.set(target, id); }
      batch.set(doc(state.root, 'guestOrders', id), {
        sessionId: p.activeSessionId,
        tableId,
        tableName,
        clientUid: state.uid,
        // Режим rf: касса узнает гостя по clientUid из справочника в РФ.
        guestName: rfMode() ? '' : (p.name || ''),
        items: list,
        comment: '',
        targetPosition: target,
        status: 'new',
        rejectReason: '',
        createdAt: Timestamp.fromDate(new Date()),
      });
    }
    if (!delivered) await batch.commit();
    state.cart = {};
    state.orderAttempt = null;
    toast(orderSentText([...groups.keys()]));
    if (state.orderFromTable) {
      state.orderFromTable = false;
      location.hash = '#/table';
    } else {
      redraw();
    }
  } catch (e) {
    toast('Не удалось отправить заказ — проверьте интернет и нажмите ещё раз');
  } finally {
    state.orderSending = false;
    document.querySelectorAll('#sendOrder').forEach((b) => { b.disabled = false; b.textContent = 'Отправить заказ'; });
  }
}

// ---------- МОЙ СТОЛ ----------

/// Привязка к столу по ссылке из QR: /app/#/t/{tableId}/{секрет стола}
///
/// Логика та же, что в приложении на Android, и та же защита: чек
/// закрепляется за первым, кто его занял (документ sessionClaims), и
/// второму телефону база просто откажет в записи. Секрет стола есть только
/// на наклейке: без него чужой чек удалённо не занять.
/** Стол, к которому гость шёл, пока не было номера (см. bindToTable). */
const BIND_AFTER_PHONE = 'zalBindAfterPhone';

async function bindToTable(tableId, tableKey = '') {
  screenEl().innerHTML = `<h1>Открываем стол…</h1><div class="spinner"></div>`;
  try {
    // Без номера за стол не пускаем, как и в приложении: по нему кассир
    // находит гостя. Профиль читаем напрямую — сразу после перехода по
    // ссылке watchProfile() ещё не получил первый снапшот.
    const own = await getDoc(doc(state.loyaltyRoot, 'clients', state.uid));
    // Режим rf: номера в документе нет, есть отметка phoneOnFile.
    // Номер только что сохранили на этом телефоне — сервер мог ещё не
    // успеть отметить его в профиле: не гоняем гостя по кругу.
    const savedHere = !!(state.ownPd && state.ownPd.phone);
    if (!savedHere && !(own.exists() && hasPhoneOnFile(own.data()))) {
      // Стол запоминаем: после сохранения номера в профиле вернём гостя
      // сюда сам, без повторного сканирования QR.
      try { sessionStorage.setItem(BIND_AFTER_PHONE, JSON.stringify({ t: tableId, k: tableKey, at: Date.now() })); } catch (_) {}
      screenEl().innerHTML = `
        <h1>Сначала укажите номер</h1>
        <p class="muted small">Чтобы сесть за стол, добавьте номер телефона в профиле —
          это нужно, чтобы кассир мог найти вас при брони и переносе бонусов.
          После сохранения вернём вас за стол сами.</p>
        <a class="btn btn-primary" href="#/profile">Указать номер</a>`;
      return;
    }
    try { sessionStorage.removeItem(BIND_AFTER_PHONE); } catch (_) {}

    const t = await getDoc(doc(state.root, 'tables', tableId));
    if (!t.exists()) {
      // Адрес сети, а стол — в другой точке (выбрана не та, или код ведёт на
      // адрес сети): открываем ту точку и садим гостя за стол там.
      const other = await findTablePoint(tableId);
      let hopped = '';
      try { hopped = sessionStorage.getItem('zalTableHop') || ''; } catch (_) {}
      if (other && hopped !== tableId + '@' + other) {
        try { sessionStorage.setItem('zalTableHop', tableId + '@' + other); } catch (_) {}
        return switchPoint(other, '#/t/' + encodeURIComponent(tableId) + (tableKey ? '/' + encodeURIComponent(tableKey) : ''));
      }
      // Спросим сервер, в каком заведении этот стол (иконка «Домой» от
      // другого адреса, у кода несколько заведений): откроем его.
      const home = await findTableVenue(tableId, tableKey);
      if (home && home.tenantId !== state.tenantId) {
        const target = '#/t/' + encodeURIComponent(tableId) + (tableKey ? '/' + encodeURIComponent(tableKey) : '');
        const mySlug = (location.hostname.split('.')[0] || '').trim();
        let hop = '';
        try { hop = sessionStorage.getItem('zalVenueHop') || ''; } catch (_) {}
        if (hop !== tableId + '@' + home.tenantId) {
          try { sessionStorage.setItem('zalVenueHop', tableId + '@' + home.tenantId); } catch (_) {}
          if (home.slug && home.slug !== mySlug) {
            const host = [home.slug, ...location.hostname.split('.').slice(1)].join('.');
            location.href = `${location.protocol}//${host}${location.port ? ':' + location.port : ''}/app/${target}`;
            return;
          }
          try { localStorage.setItem('zalTenantFor:' + mySlug, home.tenantId); } catch (_) {}
          location.hash = target;
          location.reload();
          return;
        }
      }
      return failBind('Такого стола нет. Отсканируйте код ещё раз.', tableDiag(tableId, tableKey));
    }
    const data = t.data();
    const checks = (data.openChecks || []).filter((c) => c && c.id);
    const ids = data.activeSessionIds || [];

    if (!ids.length) {
      return failBind('За этим столом сейчас нет открытого счёта — '
        + `попросите ${staffWord('acc')} открыть стол.`);
    }

    // Несколько счетов за столом — гость выбирает свой. Чужие показываем,
    // но выбрать не даём: так же, как в приложении на Android.
    if (checks.length > 1) {
      const marked = await markTakenChecks(checks);
      return chooseCheck(tableId, data.name || '', marked, tableKey);
    }

    const sessionId = checks.length === 1 ? checks[0].id : ids[ids.length - 1];
    await claimSession(tableId, sessionId, tableKey);
  } catch (e) {
    failBind('Не удалось открыть стол. Проверьте интернет и попробуйте ещё раз.');
  }
}

/// Где стол из QR (сервер сверяет секрет с наклейки). null — не нашли.
/// Ответ сервера — в state.lastTableLookup: строка для проверки на экране ошибки.
async function findTableVenue(tableId, key) {
  try {
    const slug = (location.hostname.split('.')[0] || '').trim();
    const r = await netFetch(`${GATEWAY}/findTableVenue`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ tableId, key: key || '', slug }),
    });
    if (!r.ok) { state.lastTableLookup = `поиск ${r.status}`; return null; }
    const j = await r.json();
    state.lastTableLookup = j && j.tenantId ? `найден ${String(j.tenantId).slice(0, 6)}/${j.slug || '-'}` : 'поиск пусто';
    return j && j.tenantId ? j : null;
  } catch (_) {
    state.lastTableLookup = 'поиск: нет связи';
    return null;
  }
}

/// Строка для проверки (мелко под ошибкой): какое заведение открыто, какой
/// стол из QR, что ответил сервер. По скриншоту видно причину.
function tableDiag(tableId, tableKey) {
  const hop = (() => { try { return sessionStorage.getItem('zalVenueHop') ? 'h' : ''; } catch (_) { return ''; } })();
  return [`${location.hostname.split('.')[0]}`, `${String(state.tenantId || '').slice(0, 6)}`, `стол ${String(tableId).slice(0, 8)}`,
    tableKey ? 'k+' : 'k-', state.lastTableLookup || '—', hop, state.chainId ? 'сеть' : ''].filter(Boolean).join(' · ');
}

function failBind(message, diag = '') {
  screenEl().innerHTML = `
    <h1>Мой стол</h1>
    <div class="card warn"><p class="small">${esc(message)}</p></div>
    <a class="btn btn-ghost" href="#/">На главную</a>
    ${diag ? `<p class="small muted center" style="margin-top:18px;font-size:11px;opacity:.6">${esc(diag)}</p>` : ''}`;
  // Повтор скана — с чистого листа (защита от круга переходов — на один раз).
  try { sessionStorage.removeItem('zalVenueHop'); sessionStorage.removeItem('zalTableHop'); } catch (_) {}
}

/// Кто занял чек: sessionClaims/{sessionId} → {uid}. Читать эту коллекцию
/// гостю можно, а чужие профили — нет, поэтому занятость лежит здесь.
async function markTakenChecks(checks) {
  return Promise.all(checks.map(async (c) => {
    try {
      const d = await getDoc(doc(state.root, 'sessionClaims', c.id));
      const owner = d.exists() ? (d.data().uid || '') : '';
      return { ...c, taken: !!owner && owner !== state.uid };
    } catch (_) {
      return { ...c, taken: false }; // не проверили — не мешаем сесть
    }
  }));
}

/** Заголовок стола: имя обычно уже «Стол 2» — не превращаем в «Стол Стол 2». */
function tableTitle(name) {
  const n = String(name || '').trim();
  if (!n) return 'Ваш стол';
  return /^стол/i.test(n) ? n : 'Стол ' + n;
}

function chooseCheck(tableId, tableName, checks, tableKey = '') {
  screenEl().innerHTML = `
    <h1 class="t-title">${esc(tableTitle(tableName))}</h1>
    <p class="muted small">За этим столом открыто несколько счетов.
    Выберите свой — если ошибётесь, можно будет отвязаться.</p>
    ${checks.map((c, i) => {
      const opened = toDate(c.openedAt);
      return `
        <div class="card" ${c.taken ? '' : `data-check="${esc(c.id)}"`}
             style="${c.taken ? 'opacity:.5' : 'cursor:pointer'}">
          <div class="row">
            <div class="grow">
              <div style="font-weight:600">${esc(c.label || 'Счёт ' + (i + 1))}</div>
              <div class="small muted">${c.taken
                ? 'Уже открыт у другого гостя'
                : (opened ? 'Открыт в ' + hhmm(opened) : 'Время открытия неизвестно')}</div>
            </div>
            <div class="muted">${ic(c.taken ? 'lock' : 'chevron')}</div>
          </div>
        </div>`;
    }).join('')}`;

  screenEl().querySelectorAll('[data-check]').forEach((el) => {
    el.onclick = () => claimSession(tableId, el.dataset.check, tableKey);
  });
}

async function claimSession(tableId, sessionId, tableKey = '') {
  try {
    // Документ создаётся, только если его ещё нет: правила базы не дадут
    // переписать чужой. Поэтому при одновременном сканировании с двух
    // телефонов выигрывает ровно один. Стол и его секрет сверяют правила.
    await setDoc(doc(state.root, 'sessionClaims', sessionId),
      { uid: state.uid, tableId, ...(tableKey ? { key: tableKey } : {}) });
  } catch (e) {
    // Отказ правил: счёт уже чужой или код со стола устарел. Любая другая
    // ошибка это просто нет связи, и говорить гостю «стол занят» неправда:
    // он пойдёт разбираться к кальянщику вместо того, чтобы повторить попытку.
    if (e && e.code === 'permission-denied') {
      const [taken] = await markTakenChecks([{ id: sessionId }]);
      if (!taken.taken) {
        return failBind('Код на этом столе устарел — отсканируйте QR прямо на столе ещё раз. '
          + `Если не выходит, попросите ${staffWord('acc')} открыть вам счёт.`);
      }
      return failBind('Этот счёт уже открыт у другого гостя. '
        + `Если это ваш стол — попросите ${staffWord('acc')} открыть вам свой счёт.`);
    }
    return failBind('Не удалось открыть стол. Проверьте интернет и попробуйте ещё раз.');
  }
  try {
    await setDoc(doc(state.loyaltyRoot, 'clients', state.uid), {
      activeSessionId: sessionId,
      activeTableId: tableId,
      // Профиль сети общий, а чек — в конкретной точке: по activeTenantId
      // правила проверяют sessionClaims этой точки.
      ...(state.chainId ? { activeTenantId: state.tenantId } : {}),
      lastVisitAt: Timestamp.fromDate(new Date()),
    }, { merge: true });
  } catch (e) {
    return failBind('Не удалось закрепить стол за вами. Попробуйте ещё раз.');
  }

  // Подписываем чек именем гостя, если подписи ещё нет, — кассир видит на
  // плитке зала, кто сел. Не вышло — не страшно.
  try {
    const own = await getDoc(doc(state.loyaltyRoot, 'clients', state.uid));
    const name = (own.exists() ? (own.data().name || '') : '').trim();
    if (name) {
      const sessionRef = doc(state.root, 'sessions', sessionId);
      const s = await getDoc(sessionRef);
      if (s.exists() && !(s.data().guestTag || '')) {
        await updateDoc(sessionRef, { guestTag: name });
      }
    }
  } catch (_) {}

  try { localStorage.setItem('zalTenantFor:' + (location.hostname.split('.')[0] || '').trim(), state.tenantId); } catch (_) {}
  location.hash = '#/table';
  toast('Готово! Ваш счёт открыт');
}

function screenTable() {
  const p = state.profile;
  const sessionId = (p && p.activeSessionId) || '';
  if (!sessionId && $('reviewDone')) return; // просим отзыв на картах — не стираем
  if (!sessionId) return tableAfterVisit(p);

  screenEl().innerHTML = `<div class="spinner"></div>`;

  sub(onSnapshot(doc(state.root, 'sessions', sessionId), (d) => {
    if (!d.exists()) return tableEmpty();
    const s = { id: d.id, ...d.data() };
    if (s.status !== 'active') return tableFinished(s);
    drawTable(s);
  }, () => tableEmpty()));
}

/// Стола уже нет: касса отвязывает его сразу при оплате. Визит свежий и не
/// оценён — «Спасибо за визит» по записи визита, как в приложении.
async function tableAfterVisit(p) {
  const id = (p && p.lastVisitId) || '';
  if (!id || id === p.ratedVisitId) return tableEmpty();
  if (reviewDraft.id !== id) screenEl().innerHTML = '<div class="spinner"></div>';
  let v = null;
  try {
    const d = await getDoc(doc(state.loyaltyRoot, 'clients', state.uid, 'visits', id));
    if (d.exists()) v = d.data();
  } catch (_) { /* без связи — обычный экран стола */ }
  if (location.hash !== '#/table' || (state.profile || {}).activeSessionId) return;
  const at = v && toDate(v.date);
  if (!at || Date.now() - at > 12 * 3600000) return tableEmpty();
  tableFinished({ id, tableName: v.tableName }, Number(v.paid) > 0 ? Number(v.paid) : Number(v.total) || 0, Number(v.bonusEarned) || 0);
}

function tableEmpty() {
  clearScreen();
  const rules = ((state.venue && state.venue.rules) || '')
    .split('\n').map((l) => l.trim().replace(/^[-•*]\s*/, '')).filter(Boolean);

  screenEl().innerHTML = `
    <div id="myOrders"></div>
    <h1>Мой стол</h1>
    <p class="muted">Отсканируйте QR-код на своём столе — откроется ваш счёт и кнопки вызова персонала.</p>
    <a class="btn btn-primary" href="#/scan">${ic('scan')}Сканировать QR стола</a>
    <div style="height:10px"></div>
    <a class="btn btn-ghost" href="#/hall">${ic('plan')}Карта зала</a>
    <div style="height:14px"></div>
    <p class="small muted">Стол открывается только по коду с самого стола —
    так вы наверняка попадёте на свой счёт, а не на соседний. Если код не
    сканируется, попросите ${staffWord('acc')} — он откроет стол сам.</p>
    ${rules.length ? `
      <div class="card" style="margin-top:22px">
        <div class="row" style="font-weight:600;margin-bottom:12px">${ic('info', 'gold')}Правила заведения</div>
        ${rules.map((r) => `<div class="rule"><i></i><div class="small muted" data-notr>${esc(trMenu(r))}</div></div>`).join('')}
      </div>` : ''}`;
  renderMyOrders('myOrders');
}

function drawTable(s) {
  const { items, time } = billWithTime(s);
  const total = sumLines(items);
  const discount = Math.min(100, Math.max(0, Number(s.discountPercent) || 0));
  // Скидка — только на то, что можно удешевлять: кальяны и табак без
  // скидок (как PromoPolicy на кассе).
  const promoBase = sumLines(items.filter(promoLine));
  const discountSum = discountOff(promoBase, discount);
  const bonus = Number((state.profile || {}).bonusBalance) || 0;
  const hookah = isHookah();
  const plannedEnd = toDate(s.plannedEnd);
  // Таймер — только кальянной и только если время сеанса ограничено:
  // у стола «без ограничений» конец через десять лет.
  const showTimer = hookah && plannedEnd && plannedEnd - new Date() < 365 * 24 * 3600 * 1000;
  const tipsOn = (state.venue || {}).tipsEnabled !== false;
  const sbpOn = onlinePayReady();
  const guestPaid = Number(s.guestPaidTotal) || 0;

  screenEl().innerHTML = `
    <div class="row">
      <h1 class="t-title grow ellipsis">${esc(tableTitle(s.tableName))}</h1>
      <button class="btn-link" id="unbind">Это не мой стол</button>
    </div>

    ${showTimer ? `<div class="card timer" id="timer"><div class="value">—</div></div>` : ''}
    ${time ? `<div class="card" id="timeCafe">
      <div class="muted small">Время за столом · ${time.label}</div>
      <div class="row" style="justify-content:space-between;margin-top:4px">
        <b>${money(time.per)} за гостя${time.guests > 1 ? ` × ${time.guests}` : ''}</b>
        <b>${money(time.per * time.guests)}</b>
      </div>
      <div class="small muted" style="margin-top:6px">Время считается до оплаты — итог в счёте обновляется сам.${
  sbpOn && !(s.orderItems || []).some((i) => i.menuItemId === TIME_CAFE_LINE)
    ? ` Хотите оплатить онлайн — сначала попросите ${staffWord('acc')} добавить время в счёт.` : ''}</div>
    </div>` : ''}

    <button class="btn-primary" id="orderFromTable">${ic('cloche')}Сделать заказ</button>
    <p class="small muted" style="margin:8px 0 0">${orderHint()}</p>

    <h2>Позвать</h2>
    ${(() => {
      // Плитки: значок сверху, подпись под ним — на две строки переносится
      // ровно, и все плитки одной высоты.
      const tile = (call, icon, label, wide = false) =>
        `<button class="btn-ghost call-tile${wide ? ' wide' : ''}" data-call="${call}"><span class="call-ic">${ic(icon)}</span><span class="call-label">${label}</span></button>`;
      return hookah ? `
    <div class="call-grid">
      ${tile('coal', 'flame', 'Поменять угли')}
      ${tile('refill', 'refresh', 'Перезабивка')}
      ${tile('waiter', 'hand', 'Позвать кальянщика')}
      ${tile('bill', 'receipt', 'Счёт, пожалуйста')}
      ${tile('callWaiter', 'bell', 'Позвать официанта', true)}
    </div>` : `
    <div class="call-grid">
      ${tile('callWaiter', 'bell', 'Позвать официанта')}
      ${tile('bill', 'receipt', 'Счёт, пожалуйста')}
    </div>`;
    })()}
    <div id="calls"></div>

    <h2>Ваш счёт</h2>
    <div class="card">
      ${items.length ? items.map((i) => `
        <div class="bill-line">
          <span class="grow">${esc(i.name)} ×${Number(i.qty) || 0}${i.pending ? '<br><span class="small muted">добавится при оплате</span>' : ''}</span>
          <span class="muted">${money(lineSum(i))}</span>
        </div>`).join('') + `
        ${discount > 0 && discountSum > 0 ? `<div class="bill-line" style="color:var(--gold)">
          <span class="grow">Скидка ${String(Math.round(discount * 100) / 100).replace('.', ',')}%</span>
          <span>−${money(discountSum)}</span></div>` : ''}
        <div class="bill-total"><span>Итого${time ? ' на сейчас' : ''}</span><span>${money(total - discountSum)}</span></div>
        ${guestPaid > 0 ? `<div class="bill-line" style="color:var(--gold)">
          <span class="grow">Оплачено онлайн</span><span>−${money(guestPaid)}</span></div>` : ''}
        ${bonus >= 1 ? `<div class="small" style="color:var(--gold);margin-top:10px">
          Доступно бонусов: ${money(bonus)} — скажите ${staffWord('dat')}, чтобы списать при оплате</div>` : ''}
      ` : `<p class="muted small" style="margin:0">Пока пусто — нажмите «Сделать заказ»</p>`}
      ${!mailReceipts() ? '' : `<button type="button" class="bill-mail" id="billMail">${ic('receipt')}<span class="grow"><b>Чек на почту</b>
        <span class="small muted"${(state.profile || {}).email ? ' data-notr' : ''}>${esc((state.profile || {}).email || 'Укажите адрес, и чек придёт после оплаты')}</span></span></button>`}
    </div>

    ${tipsOn ? `<h2>Чаевые</h2><div class="card"><div id="tipsPanel"></div></div>` : ''}

    ${sbpOn && items.length ? `<h2>Оплата</h2><div class="card"><div id="sbpPanel"></div></div>` : ''}

    <div id="orders"></div>
  `;

  if (state.ticker) { clearInterval(state.ticker); state.ticker = null; }
  if (showTimer) {
    const tick = () => {
      const box = $('timer');
      if (!box) return;
      const left = plannedEnd - new Date();
      const over = left < 0;
      const abs = Math.abs(left);
      const mins = Math.floor(abs / 60000);
      const secs = Math.floor((abs % 60000) / 1000);
      box.className = 'card timer ' + (over ? 'over' : mins <= 15 ? 'soon' : 'ok');
      box.innerHTML = `
        <div class="muted small">${over ? 'Сеанс завершён' : 'До конца сеанса'}</div>
        <div class="value">${mins}:${pad(secs)}</div>
        ${Number(s.refillCount) > 0 ? `<div class="small muted">Перезабивок: ${s.refillCount}</div>` : ''}`;
    };
    tick();
    state.ticker = setInterval(tick, 1000);
  }

  // Время идёт — раз в минуту перерисовываем счёт с новой суммой. Поле
  // ввода чаевых при этом не трогаем: если гость его заполняет, ждём.
  if (state.timeTicker) { clearInterval(state.timeTicker); state.timeTicker = null; }
  if (time) {
    state.timeTicker = setInterval(() => {
      if (!$('timeCafe')) { clearInterval(state.timeTicker); state.timeTicker = null; return; }
      const a = document.activeElement;
      if (a && (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA')) return;
      drawTable(s);
    }, 60000);
  }

  $('unbind').onclick = unbind;
  // Заказ со стола — меню с корзиной; после отправки гость вернётся к
  // столу и увидит статус заказа.
  $('orderFromTable').onclick = () => { state.orderFromTable = true; location.hash = '#/menu'; };
  if ($('billMail')) $('billMail').onclick = askEmail;
  screenEl().querySelectorAll('[data-call]').forEach((el) => {
    el.onclick = () => callStaff(el.dataset.call, s, el);
  });

  state.tips.session = s;
  if (state.tableWatch !== s.id) {
    state.tableWatch = s.id;
    watchCalls();
    watchOrders(s.id);
    if (tipsOn) watchTips(s.id);
  } else {
    paintCalls();
    paintOrders(s.id);
  }
  paintTips();
  if (sbpOn) paintSbp(s);
}

// ---------- ВОЗВРАТ НА ЭКРАН ----------
// iOS усыпляет вкладку и PWA «на экране Домой»: соединение с базой
// замирает, и после возврата бонусы и статусы приходили с задержкой в
// десятки секунд. Вернулись после паузы — сразу переподключаемся, подписки
// получают свежие данные за доли секунды. Держать соединение открытым в
// фоне iOS не даёт никому — ни сайту, ни Service Worker'у.
function watchResume() {
  let hiddenAt = 0;
  let busy = false;
  const resume = async () => {
    if (!state.db || busy || !hiddenAt || Date.now() - hiddenAt < 5000) { hiddenAt = 0; return; }
    hiddenAt = 0;
    busy = true;
    try {
      await disableNetwork(state.db);
      await enableNetwork(state.db);
    } catch (_) { /* SDK переподключится сам */ } finally { busy = false; }
  };
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') hiddenAt = Date.now();
    else resume();
  });
  // Страница вернулась из кэша «назад/вперёд» (bfcache) — то же самое.
  window.addEventListener('pageshow', (e) => { if (e.persisted) { hiddenAt = hiddenAt || Date.now() - 6000; resume(); } });
  window.addEventListener('online', () => { hiddenAt = hiddenAt || Date.now() - 6000; resume(); });
}

// ---------- ОПЛАТА ПО СБП СО СТОЛА ----------
// Сумму считает сервер по счёту; гость только подтверждает в своём банке.

/// Онлайн-оплата из приложения — счёт за столом или заказ доставки
/// (takeaway). Банк заведения — в venueProfile.onlinePay; реквизиты на
/// сервере, платёж заводит шлюз (guest-pay.js).
function paintSbp(s, boxId = 'sbpPanel', takeaway = false) {
  const box = $(boxId);
  if (!box) return;
  const sbpOnly = SBP_ONLY.includes((state.venue || {}).onlinePay);
  const p = state.sbp && state.sbp.sid === s.id ? state.sbp : null;
  if (p && p.status === 'paid') {
    box.innerHTML = `<p style="margin:0">${ic('check')} Оплата прошла — спасибо! ${takeaway ? 'Чек — от заведения.' : `${cap(staffWord('nom'))} уже знает.`}</p>`;
    return;
  }
  if (p && p.link) {
    box.innerHTML = `
      <p class="small muted" style="margin:0 0 10px">К оплате ${money(p.amount)}. ${sbpOnly
    ? 'Выберите свой банк и подтвердите перевод'
    : 'Оплатите на странице банка — СБП или картой'} — мы сами увидим оплату.</p>
      <a class="btn btn-primary" href="${esc(p.link)}" target="_blank" rel="noopener">${sbpOnly ? 'Открыть приложение банка' : 'Открыть страницу оплаты'}</a>
      <p class="small muted" style="margin:10px 0 0">${p.status === 'failed' ? 'Платёж не прошёл — попробуйте ещё раз.' : 'Ждём подтверждения банка…'}</p>
      ${p.status === 'failed' ? '<button class="btn-ghost" id="sbpPay" style="margin-top:10px">Оплатить заново</button>' : ''}`;
  } else {
    box.innerHTML = `
      <p class="small muted" style="margin:0 0 10px">${takeaway
    ? `Оплатите заказ сейчас — ${sbpOnly ? 'через СБП' : 'СБП или картой'}. Чек — от заведения.`
    : `Оплатите счёт сами ${sbpOnly ? 'через СБП' : 'онлайн — СБП или картой'}, без ожидания официанта и терминала.
        Чаевые, добавленные к счёту, войдут в сумму.`}</p>
      <button class="btn-primary" id="sbpPay">${sbpOnly ? 'Оплатить по СБП' : 'Оплатить онлайн'}</button>`;
  }
  box.insertAdjacentHTML('beforeend', sellerHtml());
  const btn = $('sbpPay');
  if (btn) btn.onclick = () => startSbp(s, btn, boxId, takeaway);
}

// ---- Автоперевод меню (RU / EN / 中文 / TR / DE / AR / Ирон): перевод делает ИИ заведения на сервере
// и хранит его там же (/guestMenuTranslate); табачный перечень и надписи
// приложения остаются на русском (закон о защите прав потребителей и № 15-ФЗ).
// Язык меню = язык интерфейса (кнопка «Язык», i18n.js); меню переводит ИИ заведения.
let menuLang = savedLang();
const menuDict = {};
let menuLangAvail = null; // null — ещё не спрашивали; true/false — ответ сервера
let menuLangBusy = false;
let menuLangError = '';

function trMenu(text) {
  if (menuLang === 'ru' || !text) return text;
  const m = menuDict[menuLang];
  return (m && m[String(text).trim()]) || text;
}

// Сохранённый перевод меню — сразу, без ожидания сервера (свежий подменит его).
function savedMenuDict(lang) {
  try {
    const raw = JSON.parse(localStorage.getItem(`zg_menu_map:${state.tenantId}:${lang}`) || 'null');
    return raw && raw.map && typeof raw.map === 'object' ? raw.map : null;
  } catch (_) { return null; }
}

async function probeMenuLang(redraw) {
  if (menuLangAvail !== null || !state.auth || !state.auth.currentUser) return;
  menuLangAvail = false;
  try {
    menuLangAvail = (await gatewayPost('/guestMenuTranslate', { lang: 'en', probe: true })).available === true;
  } catch (_) { menuLangAvail = false; }
  if (menuLangAvail && menuLang !== 'ru') await setMenuLang(menuLang, redraw, true);
  else redraw();
}

async function setMenuLang(lang, redraw, silent = false) {
  menuLangError = '';
  menuLang = lang;
  if (lang === 'ru' || menuDict[lang]) { redraw(); return; }
  const saved = savedMenuDict(lang);
  if (saved) menuDict[lang] = saved; // показываем сразу, свежий — следом
  menuLangBusy = !saved;
  if (!silent || saved) redraw();
  try {
    const r = await gatewayPost('/guestMenuTranslate', { lang });
    if (r.available === false) {
      if (!saved) { menuLangAvail = false; menuLangError = 'Перевод меню в этом заведении недоступен'; }
    } else {
      menuDict[lang] = r.map || {};
      try { localStorage.setItem(`zg_menu_map:${state.tenantId}:${lang}`, JSON.stringify({ map: menuDict[lang] })); } catch (_) {}
    }
  } catch (e) {
    if (!saved) menuLangError = `Не удалось перевести меню: ${e.message || e}`;
  } finally {
    menuLangBusy = false;
    if (menuLang === lang) redraw();
  }
}

// ---- Кнопка «Язык» и список языков (шторка снизу) ----
const GLOBE = '<svg class="i" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.4 2.3 3.6 5.1 3.6 8.5s-1.2 6.2-3.6 8.5c-2.4-2.3-3.6-5.1-3.6-8.5s1.2-6.2 3.6-8.5Z"/></svg>';

function langButtonHtml(where = '') {
  const cur = langInfo();
  return `<div class="lang-foot${where ? ' lang-' + where : ''}">
    <button type="button" class="lang-btn" data-lang-open aria-haspopup="dialog">
      ${GLOBE}<span class="lang-btn-label" data-notr>${esc(cur.name)}</span>${ic('chevron', 'lang-chev')}
    </button>
    ${where === 'menu' && menuLangBusy ? '<span class="mlang-note">Переводим меню…</span>'
    : where === 'menu' && menuLang !== 'ru' && menuLangAvail ? '<span class="mlang-note">Меню переведено автоматически</span>' : ''}
    ${where === 'menu' && menuLangError ? `<span class="mlang-note">${esc(menuLangError)}</span>` : ''}
  </div>`;
}

function bindLangButtons(root, redraw) {
  root.querySelectorAll('[data-lang-open]').forEach((b) => { b.onclick = () => openLangSheet(redraw); });
}

function openLangSheet(redraw) {
  const cur = currentLang();
  const el = document.createElement('div');
  el.className = 'sheet-backdrop lang-backdrop';
  el.innerHTML = `<div class="sheet lang-sheet" role="dialog" aria-modal="true" aria-labelledby="langSheetT">
    <div class="sheet-grip"></div>
    <div class="lang-sheet-head">${GLOBE}<h2 id="langSheetT">Язык</h2></div>
    <div class="lang-list" role="listbox" aria-label="Язык">
      ${LANGS.map((l) => `<button type="button" role="option" class="lang-row${l.id === cur ? ' on' : ''}" aria-selected="${l.id === cur}" data-lang="${l.id}">
        <span class="lang-row-text"><b data-notr${l.id === 'ar' ? ' dir="rtl"' : ''}>${esc(l.name)}</b>${l.id === 'ru' ? '' : `<small data-notr>${esc(l.ru)}</small>`}</span>
        <span class="lang-tick" aria-hidden="true">${ic('check')}</span>
      </button>`).join('')}
    </div>
    <p class="small muted lang-note">Меню переводит заведение автоматически. Перечень позиций 18+ и юридические тексты — на русском, как требует закон.</p>
  </div>`;
  const close = () => { el.classList.remove('open'); setTimeout(() => el.remove(), 220); };
  el.addEventListener('click', async (e) => {
    const row = e.target.closest('[data-lang]');
    if (row) {
      const id = row.dataset.lang;
      el.querySelectorAll('.lang-row').forEach((r) => { r.classList.toggle('on', r === row); r.setAttribute('aria-selected', String(r === row)); });
      row.classList.add('busy');
      const ok = await setLang(id);
      row.classList.remove('busy');
      if (!ok) { toast('Не удалось загрузить язык — проверьте интернет'); return; }
      close();
      if (menuLangAvail && id !== menuLang) setMenuLang(id, redraw || (() => route()));
      else { menuLang = id; if (redraw) redraw(); else route(); }
      return;
    }
    if (e.target === el) close();
  });
  document.addEventListener('keydown', function onKey(ev) { if (ev.key === 'Escape') { close(); document.removeEventListener('keydown', onKey); } });
  document.body.appendChild(el);
  requestAnimationFrame(() => el.classList.add('open'));
  setTimeout(() => (el.querySelector('.lang-row.on') || el.querySelector('.lang-row')).focus({ preventScroll: true }), 60);
}

async function gatewayPost(path, body) {
  const token = await state.auth.currentUser.getIdToken();
  const res = await netFetch(`${GATEWAY}${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body: JSON.stringify({ tenantId: state.tenantId, ...body }),
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(json.error || 'Сервис оплаты недоступен');
  return json;
}

async function startSbp(s, btn, boxId = 'sbpPanel', takeaway = false) {
  btn.disabled = true;
  try {
    const r = await gatewayPost('/guestPayStart', { sessionId: s.id });
    const link = r.url || r.payload;
    state.sbp = { sid: s.id, paymentId: r.paymentId, link, amount: r.amount, status: 'pending', boxId, takeaway };
    paintSbp(s, boxId, takeaway);
    if (link) window.open(link, '_blank', 'noopener');
    pollSbp(s);
  } catch (e) {
    toast(e.message || 'Не удалось начать оплату');
    btn.disabled = false;
  }
}

function pollSbp(s) {
  const p = state.sbp;
  if (!p || p.polling) return;
  p.polling = true;
  const started = Date.now();
  const tick = async () => {
    if (state.sbp !== p || p.status !== 'pending' || Date.now() - started > 16 * 60 * 1000) {
      p.polling = false;
      return;
    }
    try {
      const r = await gatewayPost('/guestPayStatus', { paymentId: p.paymentId });
      if (r.status !== p.status) {
        p.status = r.status;
        paintSbp(s, p.boxId, p.takeaway);
        if (r.status === 'paid') toast('Оплата прошла');
      }
    } catch (_) { /* сеть моргнула — следующий опрос */ }
    setTimeout(tick, 3000);
  };
  setTimeout(tick, 3000);
}

// ---------- ДОСТАВКА И С СОБОЙ ----------
// Как в приложении на Android (kolibri_checkout_screen.dart): заказ уходит
// на шлюз (/guestDeliveryOrder), тот сверяет цены с меню, сначала пишет
// контакт в базу в РФ и передаёт заказ кассе. Заведение звонит гостю и
// подтверждает — только тогда готовят и, если гость выбрал «онлайн»,
// открывается оплата. За отклонённый заказ деньги не списываются.

/// Банки, у которых гость платит только по СБП; у остальных — страница
/// оплаты банка, где можно и по СБП, и картой (как sbpOnly в online_pay.dart).
const SBP_ONLY = ['tinkoff', 'raiffeisen'];
/// Банки, которые сейчас поддерживает шлюз (guest-pay.js, PROVIDERS).
const PAY_PROVIDERS = ['tinkoff', 'tinkoff_form', 'sber', 'alfa', 'vtb', 'mts', 'raiffeisen', 'robokassa', 'rbs_custom'];

/// Реквизиты продавца — гость видит их до заказа и оплаты (закон «О защите
/// прав потребителей»). Без них заказ и оплата из приложения недоступны.
/// Как sellerReady в lib/models/venue_models.dart и guest-pay.js.
function sellerReady() {
  const v = state.venue || {};
  return String(v.sellerName || '').trim().length >= 3
    && /^(\d{10}|\d{12})$/.test(String(v.sellerInn || ''))
    && /^(\d{13}|\d{15})$/.test(String(v.sellerOgrn || ''))
    && requisitesValid(String(v.sellerInn), String(v.sellerOgrn))
    && String(v.sellerAddress || '').trim().length >= 5;
}

/// Контрольные цифры ИНН и ОГРН и их тип (организация 10+13, ИП 12+15) —
/// как saas-gateway/requisites.js и lib/utils/ru_requisites.dart.
function requisitesValid(inn, ogrn) {
  const sum = (d, w) => (w.reduce((a, k, i) => a + Number(d[i]) * k, 0) % 11) % 10;
  const mod = (d, m) => [...d].reduce((r, c) => (r * 10 + Number(c)) % m, 0);
  const innOk = inn.length === 10
    ? sum(inn, [2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(inn[9])
    : inn.length === 12
      && sum(inn, [7, 2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(inn[10])
      && sum(inn, [3, 7, 2, 4, 10, 3, 5, 9, 4, 6, 8]) === Number(inn[11]);
  const ogrnOk = ogrn.length === 13
    ? /^[15]/.test(ogrn) && mod(ogrn.slice(0, 12), 11) % 10 === Number(ogrn[12])
    : ogrn.length === 15 && ogrn[0] === '3' && mod(ogrn.slice(0, 14), 13) % 10 === Number(ogrn[14]);
  return innOk && ogrnOk && (inn.length === 10) === (ogrn.length === 13);
}
function sellerLine() {
  if (!sellerReady()) return '';
  const v = state.venue;
  return `Продавец: ${v.sellerName.trim()}, ИНН ${v.sellerInn}, ${v.sellerOgrn.length === 15 ? 'ОГРНИП' : 'ОГРН'} ${v.sellerOgrn}, ${v.sellerAddress.trim()}`;
}
const sellerHtml = () => (sellerReady()
  ? `<p class="small muted center" style="margin:10px 0 0;font-size:11.5px">${esc(sellerLine())}</p>` : '');

const deliveryOn = () => (state.venue || {}).deliveryEnabled === true && sellerReady();
/// Владелец включил оплату из приложения, банк подтвердил реквизиты
/// (шлюз ставит onlinePay после проверки) и указан продавец.
const onlinePayReady = () => (state.venue || {}).guestSbpPay === true
  && PAY_PROVIDERS.includes((state.venue || {}).onlinePay) && sellerReady();

// Дистанционно нельзя продавать табак и кальяны (ст. 19 закона № 15-ФЗ) и
// алкоголь, включая пиво (ст. 16 закона № 171-ФЗ). Те же правила — на
// шлюзе (guest-delivery.js): он и решает, здесь — чтобы гость видел заранее.
const REMOTE_TOBACCO_RE = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар|чаш[аи]|забивк/i;
const ALCOHOL_RE = /(^|[^а-яё])(пив[оа]|пивн|вин[оа]($|[^а-яё])|винн|игрист|шампанск|просекко|виски|коньяк|водк|ром($|[^а-яё])|джин($|[^а-яё])|текил|ликёр|ликер|настойк|наливк|сидр|абсент|бренди|вермут|мартини|портвейн|херес|саке|бурбон|кальвадос|граппа|самбук|аперол|медовух|алко)/i;
function remoteSaleBanned(item, category = '') {
  const name = String(item.name || '');
  const cat = category && typeof category === 'object' ? category : { name: category };
  const catName = String(cat.name || '');
  // Категория кальянного цеха — кальяны, как бы ни назывались позиции.
  if (cat.kind === 'hookah' || item.kind === 'hookah') return true;
  if (item.tobacco === true || REMOTE_TOBACCO_RE.test(name) || REMOTE_TOBACCO_RE.test(catName)) return true;
  if ((item.fiscalSubject === 'excise' && item.exciseKind !== 'soft') || item.alcohol === true) return true;
  if (/безалк/i.test(name)) return false;
  return ALCOHOL_RE.test(name) || ALCOHOL_RE.test(catName);
}

/// Цена доставки — та же формула, что на шлюзе (saas-gateway/delivery-pricing.js
/// → quote): гость видит цену до заказа, а при заказе сервер считает заново.
function deliveryQuote(info, subtotal, zoneId, km = null) {
  const zones = (info && info.zones) || [];
  let zone = null;
  // Цена по расстоянию: точка отмечена — район не нужен (км считает сервер по дорогам).
  const bk = (info && info.byKm) || {};
  const far = bk.on === true && km !== null && Number.isFinite(km);
  if (far && bk.maxKm > 0 && km > bk.maxKm) {
    return { ok: false, tooFar: true, km, fee: 0, toFree: 0, short: 0, etaMin: info.etaMin, maxKm: bk.maxKm };
  }
  if (!far && zones.length) {
    zone = zones.find((z) => z.id === zoneId) || null;
    if (!zone) return { ok: false, needZone: true, fee: 0, toFree: 0, short: 0, etaMin: info.etaMin };
  }
  const pick = (k) => (zone && zone[k] !== null && zone[k] !== undefined ? zone[k] : Number(info[k]) || 0);
  const minOrder = pick('minOrder');
  const freeFrom = pick('freeFrom');
  const extraKm = far ? Math.max(0, Math.ceil(km - (Number(bk.baseKm) || 0) - 1e-9)) : 0;
  const base = pick('fee') + extraKm * (Number(bk.perKm) || 0);
  const short = minOrder > 0 && subtotal < minOrder ? Math.ceil(minOrder - subtotal) : 0;
  const free = freeFrom > 0 && subtotal >= freeFrom;
  const fee = free ? 0 : base;
  return { ok: !short, fee, zone, ...(far ? { km } : {}), minOrder, freeFrom, etaMin: pick('etaMin'), short, toFree: !free && freeFrom > 0 && base > 0 ? Math.ceil(freeFrom - subtotal) : 0 };
}
const DELIVERY_ITEM_ID = 'zalpos_delivery';

/// Цена штуки в доставке — та же формула, что на шлюзе
/// (delivery-pricing.js → deliveryUnit): своя цена позиции заменяет цену
/// меню, добавки и всё без своей цены — с наценкой, вверх до рубля.
function deliveryUnit(base, mods, own, markupPct) {
  const n = Number(markupPct);
  const pct = !Number.isFinite(n) || n <= 0 ? 0 : Math.min(100, Math.round(n * 2) / 2);
  const up = (v) => (pct > 0 ? Math.ceil(Math.round(v * (100 + pct)) / 100 - 1e-9) : Math.round(v * 100) / 100);
  const m = Math.max(0, Number(mods) || 0);
  const o = Number(own);
  if (Number.isFinite(o) && o > 0) return Math.round((o + up(m)) * 100) / 100;
  return up(Math.max(0, Number(base) || 0) + m);
}

/// Короткий номер заказа — тот же, что видит персонал на кассе и в Telegram.
/// Номер заказа: порядковый (orderNo — шлюз и касса ведут общий счётчик),
/// у старых заказов — последние 4 знака id. Как orderNumberLabel в кассе.
const orderNo = (id, no = 0) => (Number(no) > 0 ? String(Math.trunc(no)) : String(id).slice(-4).toUpperCase());

/// Шаги заказа — как DeliveryFlow (lib/models/delivery_status.dart).
const deliveryPath = (type) => (type === 'delivery'
  ? ['new', 'accepted', 'cooking', 'courier', 'done']
  : ['new', 'accepted', 'cooking', 'ready', 'done']);
function deliveryStatusOf(s) {
  const st = s.deliveryStatus;
  return st === 'cancelled' || deliveryPath(s.orderType).includes(st) ? st : 'new';
}
function deliveryLabel(type, st) {
  return {
    new: 'Ждёт подтверждения',
    accepted: 'Принят',
    cooking: 'Готовится',
    courier: 'У курьера',
    ready: 'Готов к выдаче',
    done: type === 'delivery' ? 'Доставлен' : 'Выдан',
    cancelled: 'Отменён',
  }[st] || '';
}

// Адрес и имя прошлого заказа — только в этом браузере, никуда не уходят.
const contactKey = () => 'deliveryContact:' + state.tenantId;
function loadContact() {
  try { return JSON.parse(localStorage.getItem(contactKey()) || '{}') || {}; } catch (_) { return {}; }
}
function saveContact(c) {
  try { localStorage.setItem(contactKey(), JSON.stringify(c)); } catch (_) {}
}

async function screenCheckout() {
  if (!deliveryOn()) {
    screenEl().innerHTML = `
      <h1>Доставка</h1>
      <p class="muted">Заведение сейчас не принимает заказы с доставкой и с собой из приложения.</p>
      <a class="btn btn-ghost" href="#/menu">${ic('menu')}В меню</a>`;
    return;
  }
  if (!Object.keys(state.cart).length) { location.hash = '#/menu'; return; }
  screenEl().innerHTML = `<h1>Оформление заказа</h1><div class="spinner"></div>`;

  let items = [];
  let cats = [];
  try {
    const [mi, mc] = await Promise.all([
      getDocs(collection(state.root, 'menuItems')),
      getDocs(collection(state.root, 'menuCategories')),
    ]);
    items = mi.docs.map((d) => ({ id: d.id, ...d.data() })).filter((i) => i.available !== false && i.byWeight !== true);
    cats = mc.docs.map((d) => ({ id: d.id, ...d.data() }));
  } catch (_) {
    screenEl().innerHTML = `<h1>Оформление заказа</h1>
      <p class="muted">Не удалось загрузить меню — проверьте интернет и попробуйте ещё раз.</p>
      <a class="btn btn-ghost" href="#/menu">${ic('back')}В меню</a>`;
    return;
  }
  // Условия доставки: цена, районы, что заведение не возит. Шлюз ещё не
  // обновился или недоступен — оформляем как раньше (цену назовут при звонке).
  let info = await gatewayPost('/guestDeliveryInfo', {}).catch(() => null);
  // Пока грузили, гость мог уйти на другой экран.
  if (location.hash !== '#/checkout') return;

  const catName = (id) => (cats.find((c) => c.id === id) || {}).name || '';
  const lines = Object.entries(state.cart).map(([key, qty]) => {
    const { id, mods } = parseLine(key);
    const it = items.find((i) => i.id === id);
    if (!it) return null;
    const hall = priceWith(it, mods);
    return {
      key, qty, mods, name: it.name, menuItemId: it.id,
      price: hall, base: Number(it.price) || 0, modsSum: Math.max(0, hall - (Number(it.price) || 0)),
      banned: remoteSaleBanned(it, cats.find((c) => c.id === it.categoryId) || ''),
    };
  }).filter(Boolean);
  const isOff = (l) => !!info && (info.off || []).includes(l.menuItemId);
  const skipped = lines.filter((l) => l.banned);

  const v = state.venue || {};
  const p = state.profile || {};
  const saved = loadContact();
  const online = onlinePayReady();
  const sbpOnly = SBP_ONLY.includes(v.onlinePay);
  let delivery = saved.type !== 'takeaway';
  let payOnline = false;
  let zoneId = info && (info.zones || []).some((z) => z.id === saved.zoneId) ? saved.zoneId : '';
  // Точка «📍 Где я» — только в этот заказ, в памяти телефона не храним.
  let geoMark = null;
  // Что уходит в заказ: без запрещённого законом и — в доставку — без того, что заведение не возит.
  const allowedNow = () => lines.filter((l) => !l.banned && !(delivery && isOff(l)));
  // Цены доставки (наценка, свои цены позиций) — когда шлюз их прислал.
  const priced = () => delivery && info && (Number(info.markupPct) > 0 || Object.keys(info.prices || {}).length > 0);
  const unit = (l) => (delivery && info ? deliveryUnit(l.base, l.modsSum, (info.prices || {})[l.menuItemId], info.markupPct) : l.price);
  const subtotal = () => Math.round(allowedNow().reduce((a, l) => a + unit(l) * l.qty, 0) * 100) / 100;
  // Расстояние до отмеченной точки, км (по дорогам, считает сервер) — для цены по километрам.
  let geoKm = null;
  const byKmOn = () => !!(info && info.byKm && info.byKm.on);
  const quoteNow = () => (delivery && info ? deliveryQuote(info, subtotal(), zoneId, geoKm) : null);
  const kmText = (km) => `${String(km).replace('.', ',')} км`;

  screenEl().innerHTML = `
    <div class="backbar"><button data-back aria-label="В меню">${ic('back')}</button><h1 style="margin:0">Оформление заказа</h1></div>

    <div class="chips" style="margin-top:14px">
      <button class="chip" data-type="delivery">Доставка</button>
      <button class="chip" data-type="takeaway">Заберу сам</button>
    </div>
    <p class="small muted" id="pickupHint" style="margin:0 0 12px">${v.address ? 'Забрать: ' + esc(v.address) : ''}</p>

    <div class="card">
      <label class="field"><span>Как к вам обращаться</span>
        <input id="dName" autocomplete="name" maxlength="60" value="${esc(saved.name || p.name || '')}"></label>
      <label class="field"><span>Телефон</span>
        <input id="dPhone" type="tel" inputmode="tel" autocomplete="tel" placeholder="+7 9XX XXX-XX-XX"
          value="${esc(saved.phone || (p.phone ? prettyPhone(p.phone) : ''))}"></label>
      <p class="small muted" id="dPhoneHint" style="margin:-4px 0 12px">Заведение позвонит, чтобы подтвердить заказ.</p>

      <div id="addrBox">
        <label class="field"><span>Улица и дом</span>
          <input id="dStreet" autocomplete="street-address" maxlength="120" value="${esc(saved.street || '')}"></label>
        <div class="btn-row">
          <label class="field"><span>Кв./офис</span><input id="dFlat" maxlength="12" value="${esc(saved.flat || '')}"></label>
          <label class="field"><span>Подъезд</span><input id="dEntrance" inputmode="numeric" maxlength="6" value="${esc(saved.entrance || '')}"></label>
        </div>
        <div class="btn-row">
          <label class="field"><span>Этаж</span><input id="dFloor" inputmode="numeric" maxlength="4" value="${esc(saved.floor || '')}"></label>
          <label class="field"><span>Домофон</span><input id="dIntercom" maxlength="12" value="${esc(saved.intercom || '')}"></label>
        </div>
        <button type="button" class="btn" id="dGeo" style="width:100%;margin:2px 0 4px">📍 Отметить, где я — курьер найдёт быстрее</button>
        <p class="small muted" id="dGeoHint" style="margin:0 0 12px">Необязательно. Точка нужна только курьеру для маршрута и стирается вместе с заказом.</p>
      </div>

      <label class="field"><span id="dCommentLabel">Комментарий</span>
        <textarea id="dComment" rows="2" maxlength="300" placeholder="Например: без лука, позвонить за 10 минут"></textarea></label>
    </div>

    <div id="zoneBox"></div>

    <h2>Оплата</h2>
    <div class="chips">
      <button class="chip" data-pay="receipt" id="payReceipt">При получении</button>
      ${online ? `<button class="chip" data-pay="online">${sbpOnly ? 'Онлайн по СБП' : 'Онлайн — СБП или картой'}</button>` : ''}
    </div>
    <p class="small muted" id="payHint" style="margin:0 0 12px"></p>

    <div class="card" id="billBox"></div>
    <div id="offBox"></div>
    ${skipped.length ? `<div class="card warn small">
      Не продаются с собой и с доставкой: ${esc(skipped.map((l) => l.name).join(', '))}.
      Табак, кальяны и алкоголь — только в заведении (законы № 15-ФЗ и № 171-ФЗ).</div>` : ''}

    <div>
      ${consentHtml()}
      <button class="btn-primary" id="dSend">Оформить заказ</button>
    </div>
    ${sellerHtml()}
    <p class="small muted center" style="margin:12px 0 0">Имя, телефон и адрес нужны заведению, чтобы подтвердить
      и передать заказ. Сначала они записываются на сервер в России, через 30 дней после выполнения заказа обезличиваются.</p>
    ${privacyNotice()}`;

  const paint = () => {
    screenEl().querySelectorAll('[data-type]').forEach((b) => b.classList.toggle('on', (b.dataset.type === 'delivery') === delivery));
    screenEl().querySelectorAll('[data-pay]').forEach((b) => b.classList.toggle('on', (b.dataset.pay === 'online') === payOnline));
    $('addrBox').style.display = delivery ? '' : 'none';
    $('pickupHint').style.display = !delivery && v.address ? '' : 'none';
    $('dCommentLabel').textContent = delivery ? 'Комментарий курьеру и кухне' : 'Комментарий к заказу';
    const pay = (info && info.payAtDoor) || { cash: true, card: true };
    const doorWays = [pay.cash && 'наличными', pay.card && 'картой', pay.qr && 'по QR'].filter(Boolean);
    $('payHint').textContent = payOnline
      ? 'Кнопка оплаты появится после того, как заведение подтвердит заказ.'
      : delivery ? `Курьеру при получении${doorWays.length ? ': ' + doorWays.join(', ') : ''}.` : 'На кассе заведения.';
    // Район доставки — если заведение их задало.
    const zones = delivery && info && geoKm === null ? info.zones || [] : [];
    $('zoneBox').innerHTML = zones.length ? `<h2>Район доставки</h2><div class="chips">${zones.map((z) => {
      const q = deliveryQuote(info, subtotal(), z.id);
      return `<button class="chip${z.id === zoneId ? ' on' : ''}" data-zone="${esc(z.id)}">${esc(z.name)} · ${q.fee ? money(q.fee) : 'бесплатно'}</button>`;
    }).join('')}</div>${zoneId ? '' : `<p class="small muted" style="margin:0 0 12px">Выберите район — от него зависят цена и время доставки.${byKmOn() ? ' Или нажмите «Отметить, где я» — посчитаем точную цену по расстоянию.' : ''}</p>`}` : '';
    $('zoneBox').querySelectorAll('[data-zone]').forEach((b) => { b.onclick = () => { zoneId = b.dataset.zone; paint(); }; });
    // Счёт: блюда, доставка, итог, подсказки.
    const list = allowedNow();
    const sum = subtotal();
    const q = quoteNow();
    const fee = q ? q.fee : 0;
    $('billBox').innerHTML = `
      ${list.map((l) => `<div class="bill-line">
        <span class="grow">${esc(l.name)}${l.mods.length ? ` <span class="muted small">(${esc(l.mods.join(', '))})</span>` : ''} ×${l.qty}</span>
        <span class="muted">${money(unit(l) * l.qty)}</span></div>`).join('') || '<p class="small muted" style="margin:0">В заказе пока нет позиций.</p>'}
      ${priced() ? `<p class="small muted" style="margin:4px 0 8px">Цены в доставке${Number(info.markupPct) > 0 ? ` — на ${String(info.markupPct).replace('.', ',')} % выше, чем в зале` : ' — свои у некоторых позиций'}: так решило заведение.</p>` : ''}
      ${q && !q.needZone && !q.tooFar ? `<div class="bill-line"><span class="grow">Доставка${q.km !== undefined ? ` · ${kmText(q.km)}` : q.zone ? ` · ${esc(q.zone.name)}` : ''}</span><span class="muted">${fee ? money(fee) : 'бесплатно'}</span></div>` : ''}
      ${q && q.tooFar ? `<p class="small" style="margin:8px 0 0;color:var(--danger)">Сюда не доставляем: до вас ${kmText(q.km)}, возим не дальше ${kmText(q.maxKm)}. Можно выбрать «Заберу сам».</p>` : ''}
      <div class="bill-total"><span>Итого</span><span>${money(sum + (q && !q.needZone ? fee : 0))}</span></div>
      ${q && q.toFree > 0 && q.ok ? `<p class="small" style="margin:8px 0 0;color:var(--gold)">До бесплатной доставки — ещё ${money(q.toFree)}</p>` : ''}
      ${q && q.short ? `<p class="small" style="margin:8px 0 0;color:var(--danger)">Минимальный заказ на доставку — ${money(q.minOrder)}: добавьте ещё на ${money(q.short)}</p>` : ''}
      ${q && !q.needZone && q.etaMin ? `<p class="small muted" style="margin:6px 0 0">Привезём примерно за ${q.etaMin} мин после подтверждения</p>` : ''}`;
    const off = delivery ? lines.filter((l) => !l.banned && isOff(l)) : [];
    $('offBox').innerHTML = off.length ? `<div class="card warn small">Не доставляем: ${esc(off.map((l) => l.name).join(', '))}.
      Их можно взять с собой — выберите «Заберу сам», или заказать в заведении. Остальное привезём.</div>` : '';
    const blocked = !list.length || (q && (q.needZone || q.short > 0 || q.tooFar));
    send.disabled = blocked || !consent.ready();
    send.dataset.blocked = blocked ? '1' : '';
    send.textContent = `Оформить заказ · ${money(sum + (q && !q.needZone ? fee : 0))}`;
  };
  screenEl().querySelectorAll('[data-type]').forEach((b) => {
    b.onclick = () => { delivery = b.dataset.type === 'delivery'; paint(); };
  });
  screenEl().querySelectorAll('[data-pay]').forEach((b) => {
    b.onclick = () => { payOnline = b.dataset.pay === 'online'; paint(); };
  });
  screenEl().querySelector('[data-back]').onclick = () => { location.hash = '#/menu'; };

  const geoBtn = $('dGeo');
  const geoHint = $('dGeoHint');
  if (geoBtn) {
    if (!('geolocation' in navigator)) geoBtn.hidden = true;
    geoBtn.onclick = () => {
      if (geoMark) {
        geoMark = null;
        geoKm = null;
        paint();
        geoBtn.textContent = '📍 Отметить, где я — курьер найдёт быстрее';
        geoHint.textContent = 'Точка убрана — курьер поедет по адресу.';
        return;
      }
      geoBtn.disabled = true;
      geoBtn.textContent = 'Определяем, где вы…';
      navigator.geolocation.getCurrentPosition((pos) => {
        geoBtn.disabled = false;
        const acc = Math.round(pos.coords.accuracy || 0);
        if (acc > 1500) {
          geoBtn.textContent = '📍 Отметить, где я — курьер найдёт быстрее';
          geoHint.textContent = `Телефон определил место неточно (±${acc} м) — курьер поедет по адресу. Включите GPS и попробуйте ещё раз.`;
          return;
        }
        geoMark = { lat: pos.coords.latitude, lng: pos.coords.longitude, acc };
        geoBtn.textContent = '✓ Точка отмечена — убрать';
        geoHint.textContent = `Курьер увидит точку на карте (точность ±${Math.max(5, acc)} м). Адрес и квартиру всё равно укажите.`;
        // Цена доставки сразу: сервер считает путь по дорогам от заведения,
        // а если заведение задало районы города по карте — находит район гостя.
        const areaZones = ((info && info.zones) || []).some((z) => z.area);
        if (byKmOn() || areaZones) {
          const mark = geoMark;
          gatewayPost('/guestDeliveryQuote', { geo: { lat: mark.lat, lng: mark.lng }, itemsTotal: subtotal(), zoneId }).then((r) => {
            if (geoMark !== mark || !r) return;
            if (r.outOfArea) {
              geoHint.textContent = 'Эта точка вне районов доставки заведения. Проверьте адрес — или выберите район вручную, если везти нужно в другое место.';
              return;
            }
            if (r.zone && r.zone.id) {
              zoneId = r.zone.id;
              geoHint.textContent = `Ваш район — ${r.zone.name}: цена доставки уже в счёте. Адрес и квартиру всё равно укажите.`;
            }
            if (r.byKm && Number.isFinite(Number(r.km))) {
              geoKm = Number(r.km);
              geoHint.textContent = `До вас ${kmText(geoKm)} — цена доставки посчитана и уже в счёте. Адрес и квартиру всё равно укажите.`;
            }
            paint();
          }).catch(() => {});
        }
      }, (err) => {
        geoBtn.disabled = false;
        geoBtn.textContent = '📍 Отметить, где я — курьер найдёт быстрее';
        geoHint.textContent = err && err.code === 1
          ? 'Браузер не дал доступ к геолокации — курьер поедет по адресу. Разрешить можно в настройках сайта.'
          : 'Не удалось определить место — курьер поедет по адресу.';
      }, { enableHighAccuracy: true, timeout: 15000, maximumAge: 60000 });
    };
  }

  const send = $('dSend');
  const consent = bindConsent(send, () => allowedNow().length > 0 && !send.dataset.blocked);
  paint();
  send.onclick = async () => {
    if (!consent.ready()) return toast(consentToast());
    const q = quoteNow();
    if (q && q.needZone) { $('zoneBox').scrollIntoView({ behavior: 'smooth', block: 'center' }); return toast('Выберите район доставки'); }
    if (q && q.short) return toast(`Минимальный заказ на доставку — ${money(q.minOrder)}: добавьте ещё на ${money(q.short)}`);
    const allowed = allowedNow();
    if (!allowed.length) return toast('В заказе нет позиций');
    const val = (id) => $(id).value.trim();
    const name = val('dName');
    const phoneRaw = val('dPhone');
    const problem = phoneProblem(phoneRaw);
    $('dPhoneHint').textContent = problem || 'Заведение позвонит, чтобы подтвердить заказ.';
    $('dPhoneHint').style.color = problem ? 'var(--danger)' : '';
    if (name.length < 2) { $('dName').focus(); return toast('Как к вам обращаться? Укажите имя'); }
    if (problem) { $('dPhone').focus(); return toast(problem); }
    if (delivery && val('dStreet').length < 5) { $('dStreet').focus(); return toast('Укажите улицу и дом'); }
    const address = {
      street: val('dStreet'), flat: val('dFlat'), entrance: val('dEntrance'),
      floor: val('dFloor'), intercom: val('dIntercom'),
    };
    const geo = delivery && geoMark ? { lat: geoMark.lat, lng: geoMark.lng, acc: geoMark.acc } : null;
    send.disabled = true;
    try {
      await commitConsent();
      const r = await gatewayPost('/guestDeliveryOrder', {
        orderType: delivery ? 'delivery' : 'takeaway',
        name,
        phone: normalizePhone(phoneRaw),
        ...(delivery ? { address } : {}),
        ...(geo ? { geo } : {}),
        comment: val('dComment'),
        payMethod: payOnline && online ? 'online' : 'on_receipt',
        ...(ORDER_FROM ? { from: ORDER_FROM } : {}),
        items: allowed.map((l) => ({ menuItemId: l.menuItemId, qty: l.qty, ...(l.mods.length ? { mods: l.mods } : {}) })),
        // Цены, которые гость видел: сервер проверит, что они не изменились.
        ...(q ? { delivery: { zoneId: q.km !== undefined ? '' : zoneId, fee: q.fee, markupPct: Number(info.markupPct) || 0, itemsTotal: subtotal(), ...(q.km !== undefined ? { km: q.km } : {}) } } : {}),
      });
      saveContact({ type: delivery ? 'delivery' : 'takeaway', name, phone: phoneRaw, ...address, ...(zoneId ? { zoneId } : {}) });
      // В корзине остаются только позиции, которые с собой не продаются, —
      // их можно заказать, когда гость придёт в заведение.
      allowed.forEach((l) => { delete state.cart[l.key]; });
      state.cartOrder = (state.cartOrder || []).filter((k) => state.cart[k]);
      toast(`Заказ №${r.orderNo || orderNo(r.sessionId)} оформлен — ждите звонка`);
      location.hash = '#/order/' + r.sessionId;
    } catch (e) {
      toast(e.message || 'Не удалось оформить заказ');
      send.disabled = false;
      // Заведение поменяло цену или районы, пока гость оформлял, — показываем новые.
      if (/Цена доставки изменилась|Цены доставки изменились|Цены изменились|района больше нет|Выберите район/i.test(e.message || '')) {
        info = await gatewayPost('/guestDeliveryInfo', {}).catch(() => info);
        paint();
      }
    }
  };
}

/// Заказ глазами гостя: шаги, состав, оплата после подтверждения, отмена,
/// пока заказ не подтвердили.
function screenOrder(id) {
  screenEl().innerHTML = `<h1>Заказ</h1><div class="spinner"></div>`;
  let s = null;
  let pending = [];

  const draw = () => {
    if (!s) return;
    const type = s.orderType === 'delivery' ? 'delivery' : 'takeaway';
    const st = deliveryStatusOf(s);
    const path = deliveryPath(type);
    const cur = path.indexOf(st);
    const cancelled = st === 'cancelled';
    const paid = Number(s.guestPaidTotal) || 0;
    const v = state.venue || {};
    const lines = (s.orderItems || []).length ? s.orderItems
      : pending.filter((o) => o.status !== 'rejected').flatMap((o) => o.items || []);
    let sum = (s.orderItems || []).length && Number(s.totalWithDiscount) > 0
      ? Number(s.totalWithDiscount)
      : sessionBill({ orderItems: lines, discountPercent: s.discountPercent });
    // Доставка: строка в чеке появляется после подтверждения — до этого цена из заказа.
    const dlv = type === 'delivery' && s.delivery ? s.delivery : null;
    const fee = dlv && Number(dlv.fee) > 0 ? Number(dlv.fee) : 0;
    const showFee = !!dlv && !lines.some((i) => i.menuItemId === DELIVERY_ITEM_ID);
    if (showFee) sum += fee;
    const courier = courierOf(s, draw);
    // Курьер приложения: стадия и точка на карте (свежая — до 10 минут).
    const stage = !cancelled && st !== 'done' ? s.courierStage || '' : '';
    const pos = s.courierPos && Number.isFinite(Number(s.courierPos.lat)) ? s.courierPos : null;
    const posAt = pos ? toDate(pos.at) : null;
    const posFresh = pos && posAt && Date.now() - posAt.getTime() < 10 * 60 * 1000 && (stage === 'onWay' || stage === 'arrived');
    const start = toDate(s.startTime);
    const promised = dlv && dlv.etaMin && start && !cancelled && st !== 'done' && st !== 'new'
      ? new Date(start.getTime() + dlv.etaMin * 60000).toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' }) : '';
    const hint = {
      new: `Заказ получен. Заведение позвонит вам, чтобы подтвердить состав${type === 'delivery' ? ' и адрес' : ''} — держите телефон рядом.`,
      accepted: 'Заказ подтверждён и скоро начнут готовить.',
      cooking: 'Готовим ваш заказ.',
      courier: `Курьер ${courier.name ? esc(courier.name) + ' ' : ''}в пути.`,
      ready: `Заказ готов — можно забирать${v.address ? ': ' + esc(v.address) : ''}.`,
      done: type === 'delivery' ? 'Заказ доставлен. Приятного аппетита!' : 'Заказ выдан. Приятного аппетита!',
      cancelled: `Заказ отменён${s.cancelReason ? ': ' + esc(s.cancelReason) : ''}.`,
    }[st];
    const stageHint = {
      toVenue: 'Курьер уже едет в заведение за вашим заказом.',
      onWay: `Курьер ${courier.name ? esc(courier.name) + ' ' : ''}везёт ваш заказ.`,
      arrived: 'Курьер у двери — встречайте!',
      failed: 'Курьер не смог передать заказ. Позвоните ему или в заведение.',
    }[stage];
    const fullyPaid = paid > 0 && sum > 0 && paid + 0.01 >= sum;
    let payBlock = '';
    if (!cancelled && st !== 'done') {
      if (s.payMethod === 'online') {
        payBlock = st === 'new'
          ? '<p class="small muted" style="margin:0">Оплата онлайн станет доступна сразу после подтверждения заказа.</p>'
          : fullyPaid ? `<p style="margin:0">${ic('check')} Оплачено онлайн: ${money(paid)}. Чек — от заведения.</p>`
            : onlinePayReady() ? '<div id="payPanel"></div>'
              : '<p class="small muted" style="margin:0">Онлайн-оплата сейчас недоступна — оплатите при получении.</p>';
      } else {
        payBlock = `<p class="small muted" style="margin:0">${type === 'delivery'
          ? 'Оплата при получении — курьеру. Чек придёт на ваш телефон.'
          : 'Оплата при получении — на кассе заведения.'}</p>`;
      }
    }

    screenEl().innerHTML = `
      <div class="overline">Заказ №${esc(orderNo(s.id, s.orderNo))}</div>
      <h1 style="margin-top:4px">${type === 'delivery' ? 'Доставка' : 'С собой'}</h1>
      <p class="${cancelled ? '' : 'muted'}" style="${cancelled ? 'color:var(--danger)' : stage === 'arrived' ? 'color:var(--gold);font-weight:700;font-size:18px' : ''}">${stageHint || hint}</p>
      ${promised ? `<p class="small muted" style="margin:-6px 0 12px">Обещали привезти к ${esc(promised)}</p>` : ''}
      ${posFresh ? `<div class="card" style="padding:8px"><div id="courierMap" role="img" aria-label="Курьер на карте" style="height:260px;border-radius:12px;overflow:hidden;background:var(--card2,#eee)"></div>
        <p class="small muted" style="margin:6px 4px 0">Курьер на карте · ${esc(posAt.toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' }))}</p></div>` : ''}
      ${(st === 'courier' || stage) && /^\d{11}$/.test(courier.phone) ? `<a class="btn btn-ghost" href="tel:+${esc(courier.phone)}"
        style="margin:0 0 14px">${ic('phone')}Позвонить курьеру${courier.name ? ' · ' + esc(courier.name) : ''}</a>` : ''}
      ${cancelled ? '' : `<div class="card dsteps">${path.map((x, i) => {
        const done = i < cur || st === 'done';
        const active = i === cur && st !== 'done';
        return `<div class="dstep${done ? ' done' : ''}${active ? ' active' : ''}"><i>${done ? ic('check') : ''}</i><span>${deliveryLabel(type, x)}</span></div>`;
      }).join('')}</div>`}
      <div class="card">
        ${lines.map((i) => `<div class="bill-line">
          <span class="grow">${esc(i.name)}${(i.mods || []).length ? ` <span class="muted small">(${esc(i.mods.join(', '))})</span>` : ''} ×${Number(i.qty) || 0}</span>
          <span class="muted">${money(lineSum(i))}</span></div>`).join('')}
        ${showFee ? `<div class="bill-line"><span class="grow">Доставка${dlv.zoneName ? ' · ' + esc(dlv.zoneName) : ''}</span><span class="muted">${fee ? money(fee) : 'бесплатно'}</span></div>` : ''}
        <div class="bill-total"><span>Итого</span><span>${money(sum)}</span></div>
        ${paid > 0 ? `<div class="bill-line" style="color:var(--gold)"><span class="grow">Оплачено онлайн</span><span>${money(paid)}</span></div>` : ''}
      </div>
      ${payBlock ? `<h2>Оплата</h2><div class="card">${payBlock}</div>` : ''}
      ${st === 'new' && paid <= 0 ? '<button class="btn-ghost" id="oCancel">Отменить заказ</button>' : ''}
      ${v.phone ? `<div style="height:10px"></div>
        <a class="btn btn-ghost" href="tel:${esc(String(v.phone).replace(/[^\d+]/g, ''))}">${ic('phone')}Позвонить в заведение</a>
        <p class="small muted center" style="margin:6px 0 0">${esc(v.phone)}</p>` : ''}
      <div style="height:10px"></div>
      <a class="btn btn-ghost" href="#/menu">${ic('menu')}В меню</a>
      ${sellerHtml()}`;

    if ($('payPanel')) paintSbp(s, 'payPanel', true);
    if (posFresh) mountCourierMap($('courierMap'), pos, s.deliveryGeo);
    const cancel = $('oCancel');
    if (cancel) {
      cancel.onclick = async () => {
        if (!(await guestAsk('Отменить заказ?\n\nЗаведение его ещё не подтвердило.', { ok: 'Отменить заказ', cancel: 'Не отменять', danger: true }))) return;
        cancel.disabled = true;
        try {
          await gatewayPost('/guestDeliveryCancel', { sessionId: s.id });
          toast('Заказ отменён');
        } catch (e) {
          toast(e.message || 'Не удалось отменить');
          cancel.disabled = false;
        }
      };
    }
  };

  sub(onSnapshot(doc(state.root, 'sessions', id), (d) => {
    if (!d.exists()) {
      screenEl().innerHTML = `<h1>Заказ</h1><p class="muted">Заказ не найден.</p>
        <a class="btn btn-ghost" href="#/menu">${ic('menu')}В меню</a>`;
      return;
    }
    s = { id: d.id, ...d.data() };
    draw();
  }, () => {
    screenEl().innerHTML = `<h1>Заказ</h1><p class="muted">Этот заказ недоступен.</p>`;
  }));
  // До подтверждения позиции лежат в заявке, а не в чеке.
  sub(onSnapshot(query(collection(state.root, 'guestOrders'),
    where('clientUid', '==', state.uid), where('sessionId', '==', id)), (q) => {
    pending = q.docs.map((d) => d.data());
    draw();
  }, () => {}));
}

/// Свои заказы с доставкой и с собой за последние сутки — карточками над
/// «Моим столом»: в работе и только что завершённые.
function renderMyOrders(boxId) {
  if (!state.uid) return;
  sub(onSnapshot(query(collection(state.root, 'sessions'),
    where('clientUid', '==', state.uid), where('source', '==', 'app')), (snap) => {
    const box = $(boxId);
    if (!box) return;
    const recent = Date.now() - 3 * 3600 * 1000;
    const list = snap.docs.map((d) => ({ id: d.id, ...d.data() }))
      .filter((o) => {
        const st = deliveryStatusOf(o);
        const at = toDate(o.startTime);
        return (st !== 'done' && st !== 'cancelled' && at && at.getTime() > Date.now() - 2 * 86400 * 1000)
          || (at && at.getTime() > recent);
      })
      .sort((a, b) => (toDate(b.startTime) || 0) - (toDate(a.startTime) || 0))
      .slice(0, 3);
    box.innerHTML = list.length ? `<h2 style="margin-top:0">Мои заказы</h2>` + list.map((o) => `
      <a class="card order-link" href="#/order/${esc(o.id)}">
        <span class="ic-wrap">${ic(o.orderType === 'delivery' ? 'truck' : 'bag', 'gold')}</span>
        <span class="grow"><b>${o.orderType === 'delivery' ? 'Доставка' : 'С собой'} №${esc(orderNo(o.id, o.orderNo))}</b>
          <span class="small muted" style="display:block">${deliveryLabel(o.orderType, deliveryStatusOf(o))}</span></span>
        ${ic('chevron')}
      </a>`).join('') : '';
  }, () => {}));
}

const CALL_LABELS = {
  coal: 'Поменять угли',
  refill: 'Перезабивка',
  waiter: 'Позвать кальянщика',
  bill: 'Счёт, пожалуйста',
  callWaiter: 'Позвать официанта',
  paid: 'Оплачено онлайн',
};

async function callStaff(type, s, btn) {
  const label = CALL_LABELS[type] || 'Вызов';
  // Не ждём ответа сервера: запись уходит сразу, а гость видит отклик
  // мгновенно. Иначе на слабой связи кнопка «висит», и её жмут повторно.
  addDoc(collection(state.root, 'waiterCalls'), {
    tableId: s.tableId || '',
    tableName: s.tableName || '',
    sessionId: s.id,
    clientUid: state.uid,
    guestName: rfMode() ? '' : ((state.profile || {}).name || ''),
    type,
    comment: '',
    status: 'new',
    createdAt: Timestamp.fromDate(new Date()),
  }).catch(() => toast('Не удалось передать вызов'));

  btn.disabled = true;
  const original = btn.innerHTML;
  btn.innerHTML = 'Передано';
  // Счёт и официанта получает официант, остальное — кальянщик.
  const toWhom = type === 'bill' || type === 'callWaiter' ? 'официанту' : roleWord('dat');
  toast(`${label} — передали ${toWhom}`);
  // Через минуту разрешаем позвать снова: кальянщик мог не услышать.
  setTimeout(() => { btn.disabled = false; btn.innerHTML = original; }, 60000);
}

function watchCalls() {
  sub(onSnapshot(
    query(collection(state.root, 'waiterCalls'), where('clientUid', '==', state.uid)),
    (snap) => {
      state.tableCache.calls = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
      paintCalls();
    }, () => {}));
}

function paintCalls() {
  const box = $('calls');
  if (!box) return;
  const fresh = Date.now() - 30 * 60 * 1000;
  const list = state.tableCache.calls
    .filter((c) => c.status === 'new')
    .filter((c) => { const t = toDate(c.createdAt); return t && t.getTime() > fresh; })
    .sort((a, b) => toDate(b.createdAt) - toDate(a.createdAt))
    .slice(0, 4);
  box.innerHTML = list.map((c) => {
    const t = toDate(c.createdAt);
    return `<div class="row small muted" style="margin-top:8px">
      <span style="color:var(--primary)">${ic('check')}</span>
      <span>${esc(CALL_LABELS[c.type] || 'Вызов')} — передали в ${t ? hhmm(t) : ''}</span>
    </div>`;
  }).join('');
}

function watchOrders(sessionId) {
  sub(onSnapshot(
    query(collection(state.root, 'guestOrders'), where('clientUid', '==', state.uid)),
    (snap) => {
      state.tableCache.orders = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
      paintOrders(sessionId);
    }, () => {}));
}

function paintOrders(sessionId) {
  const box = $('orders');
  if (!box) return;
  const list = state.tableCache.orders
    .filter((o) => o.sessionId === sessionId)
    .sort((a, b) => toDate(b.createdAt) - toDate(a.createdAt));
  if (!list.length) { box.innerHTML = ''; return; }

  const label = (st) => ({
    new: 'Ждёт подтверждения',
    preparing: 'Готовится',
    ready: 'Готов',
    rejected: 'Отклонён',
  }[st] || st);

  box.innerHTML = `<h2>Заказы из приложения</h2>` + list.map((o) => `
    <div class="card">
      <div class="row">
        <div class="grow">
          <div>${(o.items || []).map((i) => esc(i.name) + '×' + (i.qty || 1)).join(', ')}</div>
          <div class="small muted">${o.status === 'new' && TARGET_DAT[o.targetPosition]
            ? `Передан ${TARGET_DAT[o.targetPosition]} · ждёт подтверждения`
            : esc(label(o.status))}${o.rejectReason ? ' · ' + esc(o.rejectReason) : ''}</div>
        </div>
      </div>
    </div>`).join('');
}

async function unbind({ quiet = false } = {}) {
  const p = state.profile || {};
  const sid = p.activeSessionId;
  // Именно удаление, а не «обнулить uid»: правила разрешают владельцу
  // удалить свою метку, но не переписать её на чужой (иначе чек можно
  // было бы увести). Пустой uid — тоже чужой.
  try { if (sid) await deleteDoc(doc(state.root, 'sessionClaims', sid)); } catch (_) {}
  try {
    await setDoc(doc(state.loyaltyRoot, 'clients', state.uid), {
      activeSessionId: '', activeTableId: '',
      ...(state.chainId ? { activeTenantId: '' } : {}),
    }, { merge: true });
  } catch (_) {}
  if (quiet) return;
  toast('Стол отвязан');
  route();
}

/// Ссылки на карточку заведения в Яндекс Картах и 2ГИС (кабинет: Гости →
/// «Отзывы»). Показываем только https-адреса этих карт.
function reviewMapLinks() {
  const l = (state.venue && state.venue.reviewLinks) || {};
  if (l.askPublic === false) return [];
  const ok = (u, re) => { try { const x = new URL(u); return x.protocol === 'https:' && re.test(x.hostname) ? x.toString() : ''; } catch (_) { return ''; } };
  return [
    ['Яндекс Картах', ok(l.yandex, /(^|\.)(yandex\.(ru|com|by|kz|uz)|ya\.ru)$/i)],
    ['2ГИС', ok(l.gis, /(^|\.)(2gis\.(ru|com|kz|kg|uz|ae)|go\.2gis\.com)$/i)],
  ].filter(([, u]) => u);
}

/// Начатый отзыв: экран перерисовывается вместе с профилем (касса как раз
/// начисляет бонусы), и набранное не должно пропадать.
let reviewDraft = { id: '', rating: 0, text: '' };

/// Визит оценён или гость нажал «Не сейчас» — больше не спрашиваем.
const markVisitRated = (id) => setDoc(doc(state.loyaltyRoot, 'clients', state.uid), { ratedVisitId: id }, { merge: true });

/// total — сколько заплатили; у ещё видимого чека считаем сами, со скидкой.
function tableFinished(s, total = sessionBill(s), bonus = 0) {
  clearScreen();
  if (reviewDraft.id !== s.id) reviewDraft = { id: s.id, rating: 0, text: '' };
  screenEl().innerHTML = `
    <h1>Спасибо за визит!</h1>
    <p class="muted">Счёт (${esc(tableTitle(s.tableName))}) закрыт на ${money(total)}.</p>
    ${bonus > 0 ? `<p style="color:var(--gold)">Начислено ${Math.floor(bonus).toLocaleString('ru-RU')} ${plural(Math.floor(bonus), 'бонус', 'бонуса', 'бонусов')}</p>` : ''}
    <h2>Как всё прошло?</h2>
    <div class="card">
      <div class="stars" id="stars">
        ${[1, 2, 3, 4, 5].map((i) => `<button type="button" data-star="${i}" aria-label="${i} из 5">${ic('star')}</button>`).join('')}
      </div>
      <textarea id="reviewText" rows="3" maxlength="2000" placeholder="Что понравилось, что нет (необязательно)" style="margin-top:14px"></textarea>
      <button class="btn-primary" id="sendReview" disabled>Отправить отзыв</button>
      <button class="btn-link" id="reviewLater" style="width:100%;margin-top:6px">Не сейчас</button>
    </div>`;

  let rating = reviewDraft.rating;
  $('reviewText').value = reviewDraft.text;
  $('reviewText').oninput = () => { reviewDraft.text = $('reviewText').value; };
  $('reviewLater').onclick = async () => {
    try { await markVisitRated(s.id); await unbind({ quiet: true }); } catch (_) { return toast('Нет связи с сервером'); }
    if (location.hash === '#/table') tableEmpty();
  };
  const paint = () => {
    reviewDraft.rating = rating;
    screenEl().querySelectorAll('[data-star]').forEach((el) => {
      el.classList.toggle('on', Number(el.dataset.star) <= rating);
    });
    $('sendReview').disabled = rating === 0;
  };
  screenEl().querySelectorAll('[data-star]').forEach((el) => {
    el.onclick = () => { rating = Number(el.dataset.star); paint(); };
  });
  paint();

  $('sendReview').onclick = async () => {
    $('sendReview').disabled = true;
    try {
      await addDoc(collection(state.root, 'reviews'), {
        sessionId: s.id,
        clientUid: state.uid,
        guestName: rfMode() ? '' : ((state.profile || {}).name || ''),
        rating,
        text: $('reviewText').value.trim(),
        aiSummary: '',
        createdAt: Timestamp.fromDate(new Date()),
      });
      await markVisitRated(s.id).catch(() => {});
      const maps = rating >= 4 ? reviewMapLinks() : [];
      if (maps.length) {
        await unbind({ quiet: true });
        screenEl().innerHTML = `
          <h1>Спасибо!</h1>
          <p class="muted">Рады, что вам понравилось. Если не сложно — поделитесь впечатлением на карте:
            так нас легче найти новым гостям.</p>
          <div style="display:grid;gap:10px;margin-top:16px">
            ${maps.map(([name, url]) => `<a class="btn btn-primary" href="${esc(url)}" target="_blank" rel="noopener noreferrer">${ic('star')}Оставить отзыв в ${esc(name)}</a>`).join('')}
            <button class="btn btn-ghost" id="reviewDone">Не сейчас</button>
          </div>`;
        $('reviewDone').onclick = () => { $('reviewDone').remove(); route(); };
        return;
      }
      await unbind();
      toast(rating <= 3 ? 'Спасибо! Мы передали отзыв руководителю' : 'Спасибо! Ваш отзыв важен для нас');
    } catch (_) {
      toast('Не удалось отправить отзыв');
      $('sendReview').disabled = false;
    }
  };
}

// ---------- БРОНЬ ----------
//
// Как в приложении: день, число гостей, длительность и сетка свободного
// времени из часов работы и занятости столов — в нерабочий час
// забронировать нельзя.

const DURATIONS = [60, 90, 180, 270];
const GUEST_OPTIONS = [1, 2, 3, 4, 5, 6, 8, 10];

function durationLabel(minutes) {
  const h = Math.floor(minutes / 60);
  const m = minutes % 60;
  return m === 0 ? `${h} ч` : `${h} ч ${m} м`;
}

const WEEKDAYS_SHORT = ['Вс', 'Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб'];

/// Часы работы на день недели. В базе они лежат под номером дня так же,
/// как их понимает приложение: 1 — понедельник, 7 — воскресенье.
function workingWindow(day) {
  const hours = (state.venue && state.venue.workingHours) || {};
  const dartWeekday = day.getDay() === 0 ? 7 : day.getDay();
  const raw = String(hours[dartWeekday] || hours[String(dartWeekday)] || '').trim();
  if (!raw) return null;

  const m = raw.match(/(\d{1,2})[:.](\d{2})\s*[-–—]\s*(\d{1,2})[:.](\d{2})/);
  if (!m) return null;

  const open = new Date(day.getFullYear(), day.getMonth(), day.getDate(),
    Number(m[1]), Number(m[2]), 0, 0);
  let close = new Date(day.getFullYear(), day.getMonth(), day.getDate(),
    Number(m[3]), Number(m[4]), 0, 0);
  // Закрытие «раньше» открытия означает следующие сутки: 16:00–02:00.
  if (close <= open) close = new Date(close.getTime() + 24 * 60 * 60 * 1000);
  return { open, close, raw };
}

function screenBooking() {
  const p = state.profile || {};

  if (!bookingDraft.date || bookingDraft.date < localDate(currentWorkDay())) {
    bookingDraft.date = localDate(currentWorkDay());
  }
  if (!bookingDraft.duration) bookingDraft.duration = 90;

  const day = dayFromDraft();
  const win = workingWindow(day);
  const todayHours = workingWindow(currentWorkDay());

  screenEl().innerHTML = `
    <h1>Бронь стола</h1>
    ${todayHours
      ? `<p class="small" style="color:var(--gold);margin-bottom:16px">Работаем ${esc(todayHours.raw)}</p>`
      : `<p class="small muted">Часы работы не заданы — уточните у ${staffWord('acc')}.</p>`}

    <h2 style="margin-top:0">Дата</h2>
    <div style="display:flex;gap:8px;overflow-x:auto;padding-bottom:6px;-webkit-overflow-scrolling:touch">
      ${dateOptions().map((d) => {
        const key = localDate(d);
        const on = key === bookingDraft.date;
        return `<button class="daychip ${on ? 'on' : ''}" data-day="${key}">
          <small>${WEEKDAYS_SHORT[d.getDay()]}</small>${d.getDate()}</button>`;
      }).join('')}
    </div>

    <h2>Гостей</h2>
    <div>${GUEST_OPTIONS.map((n) => `
      <span class="chip ${n === bookingGuests() ? 'on' : ''}" data-guests="${n}">${n}</span>
    `).join('')}</div>

    <h2>Продолжительность</h2>
    <div>${DURATIONS.map((mn) => `
      <span class="chip ${mn === bookingDraft.duration ? 'on' : ''}" data-dur="${mn}">${durationLabel(mn)}</span>
    `).join('')}</div>

    <h2>Свободное время</h2>
    <div id="slots">${win ? '<div class="spinner"></div>'
      : '<p class="muted small">В этот день мы закрыты — выберите другую дату.</p>'}</div>
    <div id="slotSummary"></div>

    <h2>Контакты</h2>
    <div class="card">
      <label class="field"><span>Ваше имя</span>
        <input id="bName" value="${esc(p.name || '')}" placeholder="Как к вам обращаться"></label>
      <label class="field"><span>Телефон (обязательно)</span>
        <input id="bPhone" type="tel" inputmode="tel" required
          value="${esc(p.phone ? prettyPhone(p.phone) : '')}"
          placeholder="+7 999 123-45-67" ${p.phone ? 'readonly' : ''}></label>
      <p class="small muted" style="margin:-4px 0 12px">
        ${p.phone
          ? ic('lock', 'inline') + 'Номер привязан — сменить его можно только через администратора'
          : 'По нему подтвердим бронь. Можно +7, 8 или просто 9…'}</p>

      <label class="field"><span>Стол</span></label>
      <div class="row" style="margin:-6px 0 12px">
        <div class="grow small ${pickedTable ? '' : 'muted'}">
          ${pickedTable ? esc(pickedTable.name) : 'Любой свободный — подберём сами'}
        </div>
        <a class="btn-link" href="#/hall/pick" style="width:auto">
          ${pickedTable ? 'Изменить' : 'Выбрать на карте'}</a>
      </div>
      ${pickedTable ? `<button class="btn-ghost" id="bClearTable"
        style="margin-bottom:12px">Убрать выбор стола</button>` : ''}

      <label class="field"><span>Пожелания (необязательно)</span>
        <input id="bComment" placeholder="Диван у окна, день рождения, без музыки…"></label>
      <div>
        ${consentHtml()}
        <button class="btn-primary" id="bSend">Отправить заявку</button>
      </div>
      ${privacyNotice()}
      <p class="small muted center" style="margin:12px 0 0">
        Мы подтвердим бронь и закрепим стол.</p>
    </div>

    <div id="soon"></div>

    <h2>Мои брони</h2>
    <div id="myBookings"><div class="spinner"></div></div>`;

  screenEl().querySelectorAll('[data-day]').forEach((el) => {
    el.onclick = () => { bookingDraft.date = el.dataset.day; resetSlot(); route(); };
  });
  screenEl().querySelectorAll('[data-guests]').forEach((el) => {
    el.onclick = () => { bookingDraft.guests = Number(el.dataset.guests); resetSlot(); route(); };
  });
  screenEl().querySelectorAll('[data-dur]').forEach((el) => {
    el.onclick = () => { bookingDraft.duration = Number(el.dataset.dur); resetSlot(); route(); };
  });
  const clear = $('bClearTable');
  if (clear) clear.onclick = () => { pickedTable = null; route(); };

  bindConsent($('bSend'));
  $('bSend').onclick = sendBooking;
  if (win) loadSlots(day, win);
  renderBookingSoon('soon');
  watchMyBookings();
}

/// Смена дня, компании или длительности обнуляет выбор: прежние время и
/// стол к новым условиям уже не относятся.
function resetSlot() {
  bookingDraft.time = '';
  pickedTable = null;
}

/// Дата в местном виде ГГГГ-ММ-ДД. Через toISOString нельзя: он переводит
/// в UTC, и поздним вечером выбранный день «уезжал» на следующий.
function localDate(d) {
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

/// Рабочий день «сейчас»: после полуночи, пока идёт ночная смена
/// вчерашнего дня (16:00–02:00), — вчерашний: на его ночь ещё можно
/// забронировать. Иначе сегодняшний. Как currentWorkDay в приложении.
function currentWorkDay() {
  const now = new Date();
  const yesterday = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1);
  const win = workingWindow(yesterday);
  // 15 минут на подготовку стола + хотя бы полчаса брони.
  if (win && now.getTime() + 45 * 60 * 1000 < win.close.getTime()) return yesterday;
  return new Date(now.getFullYear(), now.getMonth(), now.getDate());
}

function dateOptions() {
  const out = [];
  const base = currentWorkDay();
  for (let i = 0; i < 14; i++) {
    out.push(new Date(base.getFullYear(), base.getMonth(), base.getDate() + i));
  }
  return out;
}

function dayFromDraft() {
  const [y, m, d] = String(bookingDraft.date).split('-').map(Number);
  return new Date(y, (m || 1) - 1, d || 1);
}

/// Считает свободное время так же, как приложение.
///
/// Слот годится, если: заведение в это время работает, бронь успевает
/// закончиться до закрытия, до начала осталось хотя бы 15 минут и есть
/// хотя бы один подходящий свободный стол.
async function loadSlots(day, win) {
  const box = $('slots');
  if (!box) return;

  let tables = [];
  let slots = [];
  try {
    const from = new Date(win.open.getTime() - 14 * 60 * 60 * 1000);
    const to = new Date(win.open.getTime() + 26 * 60 * 60 * 1000);
    const [tSnap, sSnap] = await Promise.all([
      getDocs(collection(state.root, 'tables')),
      getDocs(query(collection(state.root, 'reservationSlots'),
        where('startTime', '>=', Timestamp.fromDate(from)),
        where('startTime', '<', Timestamp.fromDate(to)))),
    ]);
    tables = tSnap.docs.filter((d) => d.id !== TAKEAWAY_ID).map((d) => ({ id: d.id, ...d.data() }));
    slots = sSnap.docs.map((d) => d.data()).filter((v) => v.active !== false);
  } catch (_) {
    lastHall = { tables: [], slots: [] };
    renderSlotSummary();
    box.innerHTML = `<p class="muted small">Не удалось загрузить свободное время.</p>`;
    return;
  }

  // Сводка и карта зала считаются по этим же столам и броням — второй раз
  // в базу не ходим. Запоминаем сразу: ниже есть ранние выходы, и на них
  // сводка показывала бы данные прошлого дня.
  lastHall = { tables, slots };

  const duration = bookingDraft.duration || 90;
  const guests = bookingGuests();
  // Запас на подготовку стола: 15 минут, как в приложении.
  const earliest = new Date(Date.now() + 15 * 60 * 1000);
  const lastStart = new Date(win.close.getTime() - duration * 60 * 1000);

  const free = [];
  for (let cur = new Date(win.open); cur <= lastStart;
       cur = new Date(cur.getTime() + 30 * 60 * 1000)) {
    if (cur <= earliest) continue;
    const end = new Date(cur.getTime() + duration * 60 * 1000);

    const busy = new Set();
    slots.forEach((v) => {
      const s = toDate(v.startTime);
      const e = toDate(v.endTime);
      if (s && e && v.tableId && s < end && e > cur) busy.add(v.tableId);
    });

    const ok = tables.some((t) => {
      if ((Number(t.seats) || 0) < guests) return false;
      if (busy.has(t.id)) return false;
      const freeAt = tableFreeAt(t);
      if (freeAt && cur < freeAt) return false;
      return true;
    });
    if (ok) free.push(new Date(cur));
  }

  if (!free.length) {
    box.innerHTML = `<p class="muted small">На выбранные день и условия
      свободного времени нет. Попробуйте другую дату, другую длительность
      или меньшую компанию.</p>`;
    renderSlotSummary();
    return;
  }

  box.innerHTML = `<div>${free.map((t) => {
    const key = `${pad(t.getHours())}:${pad(t.getMinutes())}`;
    return `<span class="chip ${key === bookingDraft.time ? 'on' : ''}"
      data-slot="${key}">${key}</span>`;
  }).join('')}</div>`;

  box.querySelectorAll('[data-slot]').forEach((el) => {
    el.onclick = () => {
      bookingDraft.time = el.dataset.slot;
      pickedTable = null; // стол выбирается уже под конкретное время
      route();
    };
  });

  renderSlotSummary();
}

/// Столы и брони, загруженные для сетки времени. Сводка считается по ним
/// же — второй раз ходить в базу незачем.
let lastHall = { tables: [], slots: [] };

/// Насколько близко к брони может кончиться чужой сеанс, чтобы стол
/// считался «впритык». Час — типичная перезабивка плюс уборка. То же
/// значение, что в приложении.
const EXTENSION_RISK_MS = 60 * 60 * 1000;

/// Момент, когда стол реально освободится, или null, если он свободен.
///
/// Один в один расчёт приложения (ReservationService._loadHall): плановый
/// конец сеанса плюс двадцать минут на уборку, а просроченный сеанс держит
/// стол ещё час от текущего момента — гости, засидевшиеся сверх времени,
/// со стола сами не встают.
function tableFreeAt(t) {
  const end = toDate(t.busyUntil);
  if (!end) return null;
  const now = Date.now();
  const base = end.getTime() < now ? now + 60 * 60 * 1000 : end.getTime();
  return new Date(base + 20 * 60 * 1000);
}

/// Свободен ли стол на интервал брони и не «впритык» ли он.
///
/// Возвращает 'free' — точно свободен, 'risky' — освободится незадолго до
/// брони (гости могут взять перезабивку и остаться), 'busy' — занят,
/// 'small' — мало мест.
function tableStateFor(t, start, end, bookedIds, guests) {
  if ((Number(t.seats) || 0) < guests) return 'small';
  if (bookedIds.has(t.id)) return 'busy';
  const freeAt = tableFreeAt(t);
  if (!freeAt) return 'free';
  if (start < freeAt) return 'busy';
  return (start - freeAt) < EXTENSION_RISK_MS ? 'risky' : 'free';
}

/// Свободные столы на интервал — так же, как считает приложение.
///
/// Сначала те, что точно будут свободны, потом «впритык» (их часто
/// продлевают), внутри группы — по возрастанию мест, чтобы двоим не
/// доставался стол на восьмерых.
async function freeTablesFor(start, end, guests) {
  const from = new Date(start.getTime() - 14 * 60 * 60 * 1000);
  const to = new Date(start.getTime() + 26 * 60 * 60 * 1000);
  const [tSnap, sSnap] = await Promise.all([
    getDocs(collection(state.root, 'tables')),
    getDocs(query(collection(state.root, 'reservationSlots'),
      where('startTime', '>=', Timestamp.fromDate(from)),
      where('startTime', '<', Timestamp.fromDate(to)))),
  ]);
  const tables = tSnap.docs.filter((d) => d.id !== TAKEAWAY_ID).map((d) => ({ id: d.id, ...d.data() }));
  const slots = sSnap.docs.map((d) => d.data()).filter((v) => v.active !== false);
  const booked = bookedTableIds(slots, start, end);

  return tables
    .map((t) => ({ t, st: tableStateFor(t, start, end, booked, guests) }))
    .filter((v) => v.st === 'free' || v.st === 'risky')
    .sort((a, b) => (a.st === b.st
      ? (Number(a.t.seats) || 0) - (Number(b.t.seats) || 0)
      : (a.st === 'free' ? -1 : 1)))
    .map((v) => v.t);
}

/// Какие столы заняты бронями на интервал.
function bookedTableIds(slots, start, end) {
  const out = new Set();
  slots.forEach((v) => {
    const s = toDate(v.startTime);
    const e = toDate(v.endTime);
    if (s && e && v.tableId && s < end && e > start) out.add(v.tableId);
  });
  return out;
}

/// Плашка «что на это время». Только числа: имён и телефонов других
/// гостей здесь нет и быть не должно.
function renderSlotSummary() {
  const box = $('slotSummary');
  if (!box) return;
  const start = bookingStart();
  if (!start) { box.innerHTML = ''; return; }

  const duration = bookingDraft.duration || 90;
  const end = new Date(start.getTime() + duration * 60 * 1000);
  const guests = bookingGuests();
  const booked = bookedTableIds(lastHall.slots, start, end);
  // Броней на это время — штуками, включая те, которым стол ещё не
  // назначен: место в зале они всё равно занимают.
  const bookings = lastHall.slots.filter((v) => {
    const s0 = toDate(v.startTime);
    const e0 = toDate(v.endTime);
    return s0 && e0 && s0 < end && e0 > start;
  }).length;

  let free = 0;
  let risky = 0;
  let occupiedNow = 0;
  lastHall.tables.forEach((t) => {
    // «Сидят сейчас» — по открытым чекам стола: у просроченного сеанса
    // busyUntil уже в прошлом, а гости за столом остались.
    if ((t.activeSessionIds || []).length > 0) occupiedNow++;
    const st = tableStateFor(t, start, end, booked, guests);
    if (st === 'free') free++;
    else if (st === 'risky') risky++;
  });

  const lines = [
    free > 0
      ? `Свободных подходящих столов: ${free}`
      : 'Подходящих свободных столов нет — попробуйте другое время',
    bookings > 0
      ? `На это время уже ${bookings} ${plural(bookings, 'бронь', 'брони', 'броней')}`
      : null,
    occupiedNow > 0
      ? `Сейчас в зале занято ${occupiedNow} из ${lastHall.tables.length}`
      : null,
    risky > 0
      ? `Ещё ${risky} ${plural(risky, 'стол освободится', 'стола освободятся', 'столов освободятся')}`
        + ' незадолго до брони — гости могут взять перезабивку и остаться'
      : null,
  ].filter(Boolean);

  box.innerHTML = `
    <div class="card" style="${free > 0 ? '' : 'border-color:var(--warning)'}">
      ${lines.map((l) => `<div class="small muted" style="margin-bottom:4px">· ${esc(l)}</div>`).join('')}
    </div>`;
}

/// «1 бронь», «2 брони», «5 броней».
/// «0 бонусов», «1 бонус», «1 250 бонусов» — сколько накопил гость (1 бонус = 1 ₽).
/// Бонусов нет и не начисляют — карточку не показываем.
const bonusesHidden = (p) => ACCRUAL_OFF && !(Number(p.bonusBalance) >= 0.005);

/// До какого дня действует подарок и когда сгорят бонусы (guest-bonuses.js).
function bonusTermHtml(p) {
  if (!(Number(p.bonusBalance) >= 0.005)) return '';
  const day = (v) => {
    const d = v && typeof v.toDate === 'function' ? v.toDate() : null;
    return d && d > new Date() ? `${two(d.getDate())}.${two(d.getMonth() + 1)}.${d.getFullYear()}` : '';
  };
  const gift = day(p.birthdayGift && p.birthdayGift.until), burn = day(p.bonusBurnAt);
  return (gift ? `<div class="small"><b>Подарок ко дню рождения действует до ${gift}</b></div>` : '')
    + (burn ? `<div class="small"><b>Бонусы сгорят ${burn}, если не зайдёте раньше</b></div>` : '');
}

function bonusesText(v) {
  const n = Math.max(0, Math.floor(Number(v) || 0));
  return `${n.toLocaleString('ru-RU')}<span class="unit"> ${plural(n, 'бонус', 'бонуса', 'бонусов')}</span>`;
}

function plural(n, one, few, many) {
  const last = n % 10;
  const teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last === 1) return one;
  if (!teen && last >= 2 && last <= 4) return few;
  return many;
}

const STATUS_LABEL = {
  new: 'Ждёт подтверждения',
  confirmed: 'Подтверждена',
  seated: 'Вы за столом',
  cancelled: 'Отменена',
  no_show: 'Снята — вас не дождались',
};

async function sendBooking() {
  await ensureOwnPd();
  const name = $('bName').value.trim();
  const locked = !!((state.profile || {}).phone);
  const phone = locked
    ? (state.profile.phone || '')
    : normalizePhone($('bPhone').value.trim());
  const guests = bookingGuests();
  const comment = $('bComment').value.trim();
  const duration = bookingDraft.duration || 90;

  if (!name) return toast('Укажите имя');
  if (!isValidRuPhone(phone)) {
    // Без номера бронь не принимаем — подсвечиваем поле и ведём к нему.
    const field = $('bPhone');
    if (field) { field.focus(); field.scrollIntoView({ block: 'center', behavior: 'smooth' }); }
    return toast(phone ? (phoneProblem(phone) || 'Проверьте номер телефона') : 'Укажите номер телефона — без него бронь не принимаем');
  }
  if (!bookingDraft.time) return toast('Выберите время из списка свободного');

  const start = bookingStart();
  if (!start) return toast('Выберите дату и время');
  if (start < new Date()) return toast('Это время уже прошло');

  // Страховка на случай, если гость выбрал время, а потом сменил день:
  // бронировать в нерабочий час нельзя, даже если слот остался на экране.
  const win = workingWindow(dayFromDraft());
  const end = new Date(start.getTime() + duration * 60 * 1000);
  if (!win || start < win.open || end > win.close) {
    return toast('В это время мы закрыты — выберите время из списка');
  }

  if (!consentReady($('bSend'))) return toast(consentToast());
  $('bSend').disabled = true;
  try {
    try {
      await commitConsent();
    } catch (e) {
      return toast(e.message);
    }
    // Стол назначаем всегда, как в приложении: не выбран — подбираем сами,
    // выбран — перепроверяем, пока гость листал карту, его могли занять.
    let table = pickedTable;
    const free = await freeTablesFor(start, end, guests);
    if (table && table.id) {
      if (!free.some((t) => t.id === table.id)) {
        toast('Этот стол только что заняли — выберите другой');
        pickedTable = null;
        return;
      }
    } else {
      if (!free.length) {
        toast('На это время свободных столов не осталось');
        return;
      }
      table = { id: free[0].id, name: free[0].name || '' };
    }

    // Имя и телефон — сначала на сервер в РФ, потом документ брони. В
    // режиме rf в документ они не попадают: правила базы проверяют
    // квитанцию сервера о том, что номер записан.
    const ref = doc(collection(state.root, 'reservations'));
    await piiPost({ tenantId: state.tenantId, kind: 'reservation', id: ref.id, name, phone });
    const rf = rfMode();
    await setDoc(ref, {
      clientUid: state.uid,
      guestName: rf ? '' : name,
      phone: rf ? '' : phone,
      guestsCount: guests,
      tableId: table.id,
      tableName: table.name || '',
      startTime: Timestamp.fromDate(start),
      durationMinutes: duration,
      status: 'new',
      comment,
      source: 'kolibri',
      preOrder: [],
      aiNote: '',
      sessionId: '',
      guestConfirmed: false,
      createdAt: Timestamp.fromDate(new Date()),
    });
    // Обезличенное зеркало занятости стола. Нужно, чтобы следующий гость
    // сразу увидел стол занятым на это время: сами брони ему читать
    // нельзя — там чужие имена и телефоны. Приложение на Android пишет
    // его так же, тем же id, что у брони.
    try {
      await setDoc(doc(state.root, 'reservationSlots', ref.id), {
        tableId: table.id,
        clientUid: state.uid,
        startTime: Timestamp.fromDate(start),
        endTime: Timestamp.fromDate(end),
        active: true,
      }, { merge: true });
    } catch (_) {
      // Зеркало вторично: сама бронь создана и видна кассе.
    }

    // Имя и телефон пригодятся в следующий раз — сохраняем в профиль.
    // Телефон меняется только если его ещё не задавали: к нему привязаны
    // бонусы, и правила базы менять его гостю не дают.
    const patch = { name };
    if (!(state.profile || {}).phone) {
      // Указатель «номер → гость» занимаем так же, как это делает
      // приложение: иначе касса по этому номеру нашла бы чужой профиль,
      // а бонусы уехали бы не туда.
      if (await phoneTakenByOther(phone)) {
        await guestAsk('Номер уже зарегистрирован\n\n'
          + `На этот номер уже есть профиль. Назовите ${staffWord('dat')} номер и `
          + '«ID устройства» из профиля — он объединит их на кассе. '
          + 'Бронь при этом уже отправлена.', { ok: 'Понятно', cancel: '' });
      } else {
        patch.phone = phone;
        // Режим rf: номер не кладём в Firestore даже ключом указателя.
        if (!rfMode()) {
          try {
            await setDoc(doc(state.loyaltyRoot, 'phoneIndex', phone), { uid: state.uid });
          } catch (_) {}
        }
      }
    }
    // Профиль гостя (имя/телефон) пишет сервер в РФ и сам зеркалит в
    // Firestore — напрямую в базу за рубежом эти поля не пишем.
    try {
      await piiPost({ tenantId: state.tenantId, uid: state.uid, ...patch });
      rememberOwnPd(patch);
    } catch (_) {
      // Бронь уже сохранена; профиль обновится при следующем визите.
    }
    pickedTable = null;
    bookingDraft.time = '';
    toast(bookingPrepayDue(state.venue || {}, { guestsCount: guests }) > 0 && onlinePayReady()
      ? 'Заявка отправлена — внесите предоплату в «Моих бронях»'
      : 'Заявка отправлена — скоро подтвердим');
  } catch (e) {
    // Другой гость забронировал этот стол на миг раньше.
    const busy = /table-busy/.test(String(e && e.code));
    if (busy) pickedTable = null;
    toast(busy ? 'Этот стол только что заняли — выберите другой' : 'Не удалось отправить заявку');
  } finally {
    // Именно finally: выше есть выходы по «стол заняли» и «столов не
    // осталось», и без него кнопка навсегда оставалась бы серой.
    const btn = $('bSend');
    if (btn) btn.disabled = false;
  }
}

/// Сколько предоплаты нужно за бронь — та же формула, что на шлюзе
/// (guest-pay.js, bookingPrepayDue); сумму к оплате всё равно считает сервер.
function bookingPrepayDue(v, r) {
  const n = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
  if (r && r.kind === 'banquet') return Math.max(n(r.banquetPrepay), 0);
  if (!v || v.bookingPrepay !== true) return 0;
  const guests = Math.max(1, Math.round(n(r && r.guestsCount) || 1));
  if (guests < Math.max(1, Math.round(n(v.bookingPrepayFrom) || 1))) return 0;
  return Math.max(n(v.bookingPrepayPerGuest) > 0 ? n(v.bookingPrepayPerGuest) * guests : n(v.bookingPrepayAmount), 0);
}

/// Строка о предоплате в карточке брони: внесена или кнопка «Внести».
function prepayHtml(r, active) {
  const need = bookingPrepayDue(state.venue || {}, r);
  const paid = Number(r.prepaidTotal) || 0;
  if (need <= 0 && paid <= 0) return '';
  if (paid >= need - 0.004) {
    return `<p class="small" style="margin:10px 0 0;color:var(--success, #3fae6a)">Предоплата ${money(paid)} внесена — она будет в счёте</p>`;
  }
  const rest = need - paid;
  if (!active) return '';
  if (!onlinePayReady()) {
    return `<p class="small muted" style="margin:10px 0 0">Нужна предоплата ${money(rest)} — заведение свяжется с вами</p>`;
  }
  return `<p class="small muted" style="margin:10px 0 6px">${r.kind === 'banquet' ? 'Предоплата банкета' : 'Бронь подтвердится после предоплаты'}: ${money(rest)}. Она войдёт в ваш счёт.</p>
    <button class="btn-primary" data-prepay="${esc(r.id)}">Внести предоплату ${money(rest)}</button>`;
}

async function startBookingPrepay(reservationId, btn) {
  btn.disabled = true;
  try {
    const r = await gatewayPost('/guestBookingPay', { reservationId });
    const link = r.url || r.payload;
    if (link && r.provider !== 'demo') window.open(link, '_blank', 'noopener');
    if (r.provider === 'demo') { toast('Демо: предоплата отмечена без денег'); return; }
    toast('Оплатите в банке — бронь обновится сама');
    const started = Date.now();
    const tick = async () => {
      if (Date.now() - started > 16 * 60 * 1000) return;
      try {
        const st = await gatewayPost('/guestPayStatus', { paymentId: r.paymentId });
        if (st.status === 'paid') { toast('Предоплата внесена'); return; }
        if (st.status === 'failed') { toast('Оплата не прошла'); btn.disabled = false; return; }
      } catch (_) { /* сеть моргнула — следующий опрос */ }
      setTimeout(tick, 3000);
    };
    setTimeout(tick, 3000);
  } catch (e) {
    toast(e.message || 'Не удалось начать оплату');
    btn.disabled = false;
  }
}

function watchMyBookings() {
  sub(onSnapshot(
    query(collection(state.root, 'reservations'), where('clientUid', '==', state.uid)),
    (snap) => {
      const box = $('myBookings');
      if (!box) return;
      const list = snap.docs.map((d) => ({ id: d.id, ...d.data() }))
        .sort((a, b) => toDate(b.startTime) - toDate(a.startTime))
        .slice(0, 10);
      if (!list.length) {
        box.innerHTML = `<p class="muted small">Броней пока нет.</p>`;
        return;
      }
      box.innerHTML = list.map((r) => {
        const t = toDate(r.startTime);
        const active = r.status === 'new' || r.status === 'confirmed';
        return `
          <div class="card">
            <div class="row">
              <div class="grow">
                <div style="font-weight:600">${t ? dmy(t) + ' в ' + hhmm(t) : ''}
                  ${r.tableName ? '· ' + esc(tableTitle(r.tableName)) : ''}</div>
                <div class="small muted">${r.guestsCount || 2} чел. ·
                  ${esc(STATUS_LABEL[r.status] || r.status)}${r.guestConfirmed ? ' · вы подтвердили' : ''}</div>
              </div>
            </div>
            ${prepayHtml(r, active)}
            ${active ? `
              <div class="btn-row" style="margin-top:12px">
                ${(r.status === 'new' || r.status === 'confirmed') && !r.guestConfirmed
                  ? `<button class="btn-ghost" data-come="${esc(r.id)}">Приду</button>` : '<span></span>'}
                <button class="btn-danger" data-cancel="${esc(r.id)}">Отменить</button>
              </div>` : ''}
          </div>`;
      }).join('');

      box.querySelectorAll('[data-cancel]').forEach((el) => {
        el.onclick = async () => {
          el.disabled = true;
          try {
            await updateDoc(doc(state.root, 'reservations', el.dataset.cancel), { status: 'cancelled' });
            // Снимаем занятость стола: иначе отменённая бронь продолжала
            // бы держать его в карте зала у других гостей.
            try {
              await setDoc(doc(state.root, 'reservationSlots', el.dataset.cancel),
                { active: false, clientUid: state.uid }, { merge: true });
            } catch (_) {}
            toast('Бронь отменена');
          } catch (_) { toast('Не удалось отменить'); el.disabled = false; }
        };
      });
      box.querySelectorAll('[data-prepay]').forEach((el) => {
        el.onclick = () => startBookingPrepay(el.dataset.prepay, el);
      });
      box.querySelectorAll('[data-come]').forEach((el) => {
        el.onclick = async () => {
          el.disabled = true;
          try {
            await updateDoc(doc(state.root, 'reservations', el.dataset.come), { guestConfirmed: true });
            toast('Спасибо, ждём вас');
          } catch (_) { toast('Не удалось отметить'); el.disabled = false; }
        };
      });
    }, () => {}));
}

/// Приводит любой российский номер к единому виду без «+»: 79001234567.
/// Правила те же, что в приложении (lib/utils/phone_utils.dart):
///   +7 900 123-45-67 · 7(900)123-45-67 · 8 900 123 45 67 · 9001234567
function normalizePhone(raw) {
  const d = String(raw || '').replace(/\D/g, '');
  if (!d) return String(raw || '').trim();
  if (d.length === 11) return d[0] === '8' ? '7' + d.slice(1) : d;
  if (d.length === 10 && d[0] === '9') return '7' + d;
  return d;
}

/// Похоже ли на российский номер: 11 цифр, начиная с 7.
function isValidRuPhone(normalized) {
  return normalized.length === 11 && normalized[0] === '7';
}

/// Что не так с номером — подсказка простыми словами; null — номер в
/// порядке. Как phoneProblem в lib/utils/phone_utils.dart.
function phoneProblem(raw) {
  const d = String(raw || '').replace(/\D/g, '');
  if (!d) return 'Введите номер телефона';
  if (isValidRuPhone(normalizePhone(raw))) return null;
  const hasCode = String(raw).trim().startsWith('+7') ||
    ((d[0] === '7' || d[0] === '8') && (d.length > 10 || d[1] === '9'));
  const national = hasCode ? d.slice(1) : d;
  const sample = 'например, +7 9XX XXX-XX-XX';
  if (national.length < 10) {
    const miss = 10 - national.length;
    const word = miss % 10 === 1 && miss % 100 !== 11 ? 'цифры' : 'цифр';
    return `Не хватает ${miss} ${word}: после +7 нужно 10 цифр (${sample})`;
  }
  if (national.length > 10) return `Лишние цифры: после +7 нужно ровно 10 цифр (${sample})`;
  return `Нужен российский номер: +7 и 10 цифр (${sample})`;
}
function prettyPhone(d) {
  if (!d || d.length !== 11) return d || '';
  return `+${d[0]} (${d.slice(1, 4)}) ${d.slice(4, 7)}-${d.slice(7, 9)}-${d.slice(9)}`;
}

/// Плашка «Бронь скоро — придёте?». Напоминаний по расписанию браузер не
/// умеет, так что спрашиваем, когда гость открыл страницу. «Не приду» сразу
/// отменяет бронь, и стол успевают отдать.
function renderBookingSoon(boxId) {
  // Перерисовываем по таймеру: плашка зависит от текущего времени, а
  // страницу могут держать открытой час.
  let draw = () => {};
  const tick = setInterval(() => draw(), 30 * 1000);
  sub(() => clearInterval(tick));

  sub(onSnapshot(
    query(collection(state.root, 'reservations'), where('clientUid', '==', state.uid)),
    (snap) => {
      const docs = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
      draw = () => renderSoonCard(boxId, docs);
      draw();
    }, () => {}));
}

function renderSoonCard(boxId, docs) {
  const box = $(boxId);
  if (!box) return;
  const now = Date.now();
  const soon = docs.filter((r) => {
    if (r.guestConfirmed) return false;
    if (r.status !== 'new' && r.status !== 'confirmed') return false;
    const t = toDate(r.startTime);
    if (!t) return false;
    const left = (t.getTime() - now) / 60000;
    // Полчаса до начала и не больше десяти минут после: опоздавшего
    // тоже стоит спросить, ждать ли его.
    return left <= 30 && left >= -10;
  }).sort((a, b) => toDate(a.startTime) - toDate(b.startTime));

  if (!soon.length) { box.innerHTML = ''; return; }
  const r = soon[0];
  const t = toDate(r.startTime);
  const left = Math.round((t.getTime() - now) / 60000);

  box.innerHTML = `
    <div class="card" style="border-color:var(--gold)">
      <div class="row">
        <span style="color:var(--gold)">${ic('calendar')}</span>
        <div class="grow" style="font-weight:700">
          ${left > 0 ? `Бронь через ${left} ${minutesWord(left)}` : 'Ваша бронь уже началась'}
        </div>
      </div>
      <div class="small muted" style="margin-top:6px">
        ${hhmm(t)}${r.tableName ? ', ' + esc(tableTitle(r.tableName)) : ''} ·
        ${r.guestsCount || 2} чел. Подтвердите, что придёте, — или освободите
        стол для других.
      </div>
      <div class="btn-row" style="margin-top:14px">
        <button class="btn-primary" data-come="${esc(r.id)}">Приду</button>
        <button class="btn-ghost" data-nocome="${esc(r.id)}">Не приду</button>
      </div>
    </div>`;

  box.querySelector('[data-come]').onclick = async (e) => {
    e.target.disabled = true;
    try {
      await updateDoc(doc(state.root, 'reservations', r.id), { guestConfirmed: true });
      toast('Спасибо, ждём вас');
    } catch (_) { toast('Не удалось отметить'); e.target.disabled = false; }
  };
  box.querySelector('[data-nocome]').onclick = async (e) => {
    e.target.disabled = true;
    try {
      await updateDoc(doc(state.root, 'reservations', r.id), { status: 'cancelled' });
      try {
        await setDoc(doc(state.root, 'reservationSlots', r.id),
          { active: false, clientUid: state.uid }, { merge: true });
      } catch (_) {}
      toast('Бронь отменена. Спасибо, что предупредили');
    } catch (_) { toast('Не удалось отменить'); e.target.disabled = false; }
  };
}

/// «через 1 минуту», «через 2 минуты», «через 25 минут».
function minutesWord(n) {
  const last = n % 10;
  const teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last === 1) return 'минуту';
  if (!teen && last >= 2 && last <= 4) return 'минуты';
  return 'минут';
}

// ---------- ПРОФИЛЬ ----------

function screenProfile() {
  const p = state.profile || {};
  const spent = Number(p.totalSpent) || 0;
  const tier = tierOf(spent);
  const next = nextTier(spent);

  screenEl().innerHTML = `
    <h1>Профиль</h1>

    <div class="card tier metal-${tierMetal(tier)}">
      <div class="muted small">Ваши бонусы · уровень «${esc(tier.name)}»</div>
      <div class="bonus">${bonusesText(p.bonusBalance)}</div>
      <div class="small muted">1 бонус = 1 ₽ при оплате</div>
      ${bonusTermHtml(p)}
      <div class="small muted">${ACCRUAL_OFF ? '' : `кешбэк ${tier.cashback}% · `}визитов: ${Number(p.visits) || 0}</div>
      ${next && !ACCRUAL_OFF ? `
        <div class="bar"><i style="width:${progressPercent(spent)}%"></i></div>
        <div class="small muted">До «${esc(next.name)}» — ${money(next.from - spent)}</div>
      ` : ''}
    </div>
    ${walletHtml(p)}

    <div class="card">
      <label class="field"><span>Имя</span>
        <input id="pName" value="${esc(p.name || '')}" placeholder="Как к вам обращаться"></label>
      <label class="field"><span>Телефон</span>
        <input id="pPhone" type="tel" inputmode="tel"
          value="${esc(p.phone ? prettyPhone(p.phone) : '')}"
          placeholder="+7 999 123-45-67" ${p.phone ? 'readonly' : ''}></label>
      <p class="small muted" style="margin:-4px 0 12px">
        ${p.phone
          ? ic('lock', 'inline') + 'Сменить номер можно только через администратора'
          : 'Укажите номер в любом формате: +7, 8 или просто 9…'}</p>
      ${!mailReceipts() && !p.email ? '' : `<label class="field"><span>Почта для чеков</span>
        <input id="pEmail" type="email" inputmode="email" autocomplete="email" autocapitalize="off" maxlength="120"
          value="${esc(p.email || '')}" placeholder="anna@mail.ru"></label>
      <p class="small muted" style="margin:-4px 0 12px">${mailReceipts() ? 'Чек придёт сюда после оплаты. Не пришёл — спросите официанта.'
        : 'Заведение не шлёт чеки на почту. Спросите официанта.'}</p>`}
      <div>
        ${consentHtml()}
        <button class="btn-primary" id="pSave">Сохранить</button>
      </div>
      ${privacyNotice()}
    </div>

    ${p.id && p.anonymized !== true ? `
    <div class="card" id="adsCard">
      <label class="consent-row" style="padding:0"><input type="checkbox" id="adsOn" ${p.adsConsent === true ? 'checked' : ''}>
        <span>Получать подарки и предложения заведения
          <a href="#" id="adsText">условия</a></span></label>
      <p class="small muted" style="margin:6px 0 0 30px">Только в этом приложении, без SMS и звонков.
        Снимите отметку — и сообщения прекратятся.</p>
    </div>` : ''}

    ${birthdayHtml(p)}

    <div class="card" style="border-color:color-mix(in srgb, var(--gold) 45%, transparent)">
      <div class="row" style="align-items:flex-start">
        <span style="color:var(--gold)">${ic('info')}</span>
        <div class="grow small muted">
          Бонусы копятся на этом устройстве и находятся по вашему номеру на
          кассе. Сменили телефон — назовите номер и покажите ID устройства
          ниже ${staffWord('dat')}, и мы перенесём историю визитов.
        </div>
      </div>
      <div id="deviceId" style="margin-top:12px;background:var(--inset, rgba(0,0,0,.25));
        border-radius:10px;padding:11px 12px;display:flex;align-items:center;
        gap:8px;cursor:pointer">
        <span class="muted">${ic('card')}</span>
        <span class="grow"><span class="muted small" style="display:block">ID устройства:</span>
          <b data-notr style="font-size:23px;letter-spacing:3px;line-height:1.25">${esc(shortDeviceId())}</b></span>
        <span class="muted small">копировать</span>
      </div>
    </div>

    <a class="btn btn-ghost" href="#/extras"
       style="display:flex;align-items:center;gap:12px;text-align:left">
      <span class="muted">•••</span>
      <span class="grow">Чаевые, сертификат, очередь, пригласить друга</span>
    </a>

    <h2>История визитов</h2>
    <div id="visits"><div class="spinner"></div></div>

    <h2>История бонусов</h2>
    <div id="bonusOps"><div class="spinner"></div></div>

    ${state.chainId && state.chainPicker ? `
      <p class="center" style="margin-top:20px">
        <button class="btn-ghost" id="switchVenueBtn">Сменить заведение сети</button>
      </p>` : ''}

    ${langButtonHtml('profile')}

    <p class="center" style="margin-top:24px">
      <button class="btn-ghost" id="logoutBtn">Выйти из профиля</button>
    </p>

    <p class="center" style="margin-top:12px">
      <button class="btn-link" id="deleteDataBtn" style="color:var(--muted);font-weight:500;width:auto;margin:0 auto">Удалить мои данные</button>
    </p>

    <p class="small muted center" style="margin-top:28px">
      ${esc(brandDisplayName())} · веб-версия</p>`;

  bindConsent($('pSave'));
  bindLangButtons(screenEl());
  $('pSave').onclick = saveProfile;
  $('deleteDataBtn').onclick = deleteMyData;
  $('logoutBtn').onclick = askLogout;
  bindAdsConsent();
  if ($('bdSave')) $('bdSave').onclick = saveBirthday;
  state.profileDirty = false;
  ['pName', 'pPhone', 'pEmail', 'bdDay', 'bdMonth'].forEach((id) => {
    const el = $(id);
    if (el) el.addEventListener('input', () => { state.profileDirty = true; });
  });
  if (state.chainId && state.chainPicker) {
    // Забываем выбранную точку и перезагружаем страницу — boot() спросит заново.
    $('switchVenueBtn').onclick = async () => {
      // Открытый стол останется в прежней точке, и «Мой стол» его не
      // покажет — предупреждаем.
      if ((state.profile || {}).activeSessionId) {
        const ok = await guestAsk('Сменить заведение?\n\nУ вас сейчас открыт стол в этом заведении. После '
          + 'смены заведения приложение перестанет его показывать (сам счёт '
          + `останется открытым, закрыть его сможет ${staffWord('nom')}). Сменить всё равно?`, { ok: 'Сменить', cancel: 'Остаться' });
        if (!ok) return;
        try { sessionStorage.setItem('zalStayPoint', state.profile.activeSessionId); } catch (_) {}
      }
      try {
        const slug = (location.hostname.split('.')[0] || '').trim();
        localStorage.removeItem('chainLocation:' + slug);
      } catch (_) {}
      location.reload();
    };
  }
  if ((state.profile || {}).phone) {
    $('pPhone').onclick = () => toast('Номер уже привязан. Попросите '
      + 'администратора изменить его на кассе.');
  }
  const idBox = $('deviceId');
  if (idBox) {
    idBox.onclick = async () => {
      try {
        await navigator.clipboard.writeText(shortDeviceId());
        toast('ID устройства скопирован');
      } catch (_) {
        toast('ID устройства: ' + shortDeviceId());
      }
    };
  }
  watchVisits();
  watchBonusOps();
}

/// История бонусов. orderBy обязателен: без него limit(50) берёт первые
/// документы по id, и свежие начисления постоянного гостя не попадали.
function watchBonusOps() {
  sub(onSnapshot(
    query(collection(state.loyaltyRoot, 'bonusOperations'),
      where('clientUid', '==', state.uid),
      orderBy('createdAt', 'desc'),
      limit(50)),
    (snap) => {
      const box = $('bonusOps');
      if (!box) return;
      if (snap.empty) {
        box.innerHTML = '<p class="muted small">Операций пока нет</p>';
        return;
      }
      box.innerHTML = snap.docs.map((d) => {
        const v = d.data();
        // Возврат ранее списанных бонусов — тоже плюс на счёт.
        const plus = v.type === 'accrual' || v.type === 'redeem_cancelled';
        // У начисления за визит в amount — оплаченная сумма, бонусы — в bonus.
        const amount = Number(v.bonus ?? v.amount) || 0;
        const when = toDate(v.createdAt);
        return `
          <div class="row" style="padding:10px 0;border-bottom:1px solid var(--border)">
            <span style="color:${plus ? 'var(--primary)' : 'var(--warning)'}">
              ${plus ? '⊕' : '⊖'}</span>
            <div class="grow">
              <div>${esc(bonusReason(v.reason, plus, v.type))}${v.reason === 'manual' && v.note ? `: ${esc(String(v.note).slice(0, 120))}` : ''}</div>
              <div class="small muted">${when ? dmyy(when) : ''}</div>
            </div>
            <div style="font-weight:700;color:${plus ? 'var(--primary)' : 'var(--warning)'}">
              ${plus ? '+' : '−'}${Math.round(Math.abs(amount))}</div>
          </div>`;
      }).join('');
    },
    () => {
      const box = $('bonusOps');
      if (box) box.innerHTML = '<p class="muted small">Не удалось загрузить историю</p>';
    }));
}

/// Человеческая подпись к бонусной операции — те же слова, что в приложении.
function bonusReason(reason, plus, type) {
  switch (reason) {
    case 'expired': return 'Бонусы сгорели';
    case 'referral_invitee': return 'Бонус за код друга';
    case 'referral_inviter': return 'Друг дошёл до нас';
    case 'giftCard': return 'Сертификат активирован';
    case 'birthday': return 'Подарок ко дню рождения';
    case 'winback': return 'Подарок: ждём вас снова';
    case 'refund': return plus ? 'Возврат чека: бонусы вернулись' : 'Возврат чека: бонусы за визит отменены';
    case 'refund_undone': return plus ? 'Возврат отменён: бонусы за визит' : 'Возврат отменён: бонусы списаны снова';
    case 'visit': return 'Начисление за визит';
    case 'manual': return plus ? 'Начислено заведением' : 'Списано заведением';
  }
  if (type === 'redeem_cancelled') return 'Оплата бонусами отменена';
  return plus ? 'Начисление за визит' : 'Списание бонусов';
}

/// Занят ли номер ДРУГИМ профилем. Чтение одного документа по id —
/// запрос по коллекции гостю правила базы не разрешают.
async function phoneTakenByOther(phone) {
  if (!phone) return false;
  try {
    // Режим rf: номеров в Firestore нет — отвечает справочник в РФ, и
    // гостю только «занят ли другим», без чужого uid.
    if (rfMode()) {
      const r = await piiPost({ tenantId: state.tenantId, kind: 'pii_phone', phone });
      return r.taken === true;
    }
    const idx = await getDoc(doc(state.loyaltyRoot, 'phoneIndex', phone));
    const owner = idx.exists() ? (idx.data().uid || '') : '';
    return !!owner && owner !== state.uid;
  } catch (_) {
    return false; // не проверили — не мешаем гостю
  }
}

const two = (n) => String(n).padStart(2, '0');

/// День рождения: гость вписывает один раз, дальше дату меняет персонал.
function birthdayHtml(p) {
  const bonus = BIRTHDAY_BONUS > 0 ? `<p class="small muted" style="margin:0 0 10px">Подарим бонусы к празднику: ${BIRTHDAY_BONUS}</p>` : '';
  if (Number(p.birthdayMonth)) {
    return `<div class="card"><b>День рождения: ${two(p.birthdayDay)}.${two(p.birthdayMonth)}</b>${bonus}</div>`;
  }
  if (!BIRTHDAY_BONUS || !p.id || p.anonymized === true) return '';
  const lang = document.documentElement.lang || 'ru';
  const month = (m) => new Date(2000, m - 1, 1).toLocaleDateString(lang === 'os' ? 'ru' : lang, { month: 'long' });
  const range = (n) => Array.from({ length: n }, (_, i) => i + 1);
  return `
    <div class="card" id="bdCard">
      <b>День рождения</b>${bonus}
      <div class="row" style="gap:10px">
        <label class="field grow"><span>День</span><select id="bdDay">${range(31).map((d) => `<option value="${d}">${d}</option>`).join('')}</select></label>
        <label class="field grow"><span>Месяц</span><select id="bdMonth" data-notr>${range(12).map((m) => `<option value="${m}">${esc(month(m))}</option>`).join('')}</select></label>
      </div>
      <p class="small muted" style="margin:0 0 10px">Указать дату можно один раз — потом её меняет персонал.</p>
      <button class="btn-ghost" id="bdSave">Сохранить дату</button>
    </div>`;
}

async function saveBirthday() {
  const day = Number($('bdDay').value), month = Number($('bdMonth').value);
  if (day > new Date(2000, month, 0).getDate()) { toast('В этом месяце нет такого дня'); return; }
  if (!consentGiven()) { toast('Сначала сохраните профиль: нужно согласие на обработку данных'); return; }
  const btn = $('bdSave');
  btn.disabled = true;
  try {
    await setDoc(doc(state.loyaltyRoot, 'clients', state.uid), { birthdayDay: day, birthdayMonth: month }, { merge: true });
    // Свежий профиль мог прийти, пока форма была «в правке», — рисуем сами.
    state.profileDirty = false;
    state.profile = { ...state.profile, birthdayDay: day, birthdayMonth: month };
    if (location.hash === '#/profile') route();
    toast('Сохранено');
  } catch (_) {
    toast('Не удалось сохранить. Проверьте интернет.');
  } finally {
    btn.disabled = false;
  }
}

async function saveProfile() {
  const btn = $('pSave');
  const locked = !!((state.profile || {}).phone);
  const raw = $('pPhone').value.trim();
  const phone = raw ? normalizePhone(raw) : '';
  const email = $('pEmail') ? $('pEmail').value.trim() : String((state.profile || {}).email || '');
  if (email && !emailOk(email)) { toast('Проверьте адрес почты'); return; }

  btn.disabled = true;
  btn.textContent = 'Сохраняем…';

  // Кнопку возвращаем в finally при любом исходе.
  try {
    // Номер новый — сначала проверяем, не занят ли он другим гостем.
    if (!locked && phone) {
      const problem = phoneProblem(raw);
      if (problem) {
        toast(problem);
        return;
      }
      if (await phoneTakenByOther(phone)) {
        // Про чужой профиль не рассказываем ничего — ни имени, ни
        // баланса: иначе бонусный счёт любого человека мог бы увидеть
        // тот, кто угадал его номер телефона.
        await guestAsk('Номер уже зарегистрирован\n\n'
          + 'На этот номер уже есть профиль. Чтобы его бонусы и история '
          + `появились на этом устройстве, назовите ${staffWord('dat')} номер и `
          + '«ID устройства» ниже — он объединит профили на кассе за пару '
          + 'секунд.\n\nЕсли вы сохраняли ссылку для входа — просто откройте её.', { ok: 'Понятно', cancel: '' });
        return;
      }
    }

    await commitConsent();
    const patch = { name: $('pName').value.trim() };
    if (!locked && phone) patch.phone = phone;
    // Имя и телефон — сначала в базу в РФ, сервер сам копирует их в профиль
    // Firestore. Напрямую в облако эти поля не пишем.
    await piiPost({ tenantId: state.tenantId, uid: state.uid, ...patch });
    if (email !== ((state.profile || {}).email || '')) await saveEmail(email);
    rememberOwnPd(patch);
    // Введённое сохранено — профиль можно перерисовать (номер станет
    // «только для чтения»). Обновление профиля могло прийти, пока шло
    // сохранение, и тогда было пропущено — перерисовываем сами.
    state.profileDirty = false;
    if (location.hash === '#/profile' && patch.phone && (state.profile || {}).phone) route();
    if (patch.phone && !rfMode()) {
      // Указатель «номер → гость» вторичен: его осечка профилю не мешает.
      try { await setDoc(doc(state.loyaltyRoot, 'phoneIndex', phone), { uid: state.uid }); } catch (_) {}
    }
    toast('Сохранено');
    // Гость пришёл сюда с QR стола без номера — номер есть, ведём за стол.
    if (patch.phone) {
      let pending = null;
      try { pending = JSON.parse(sessionStorage.getItem(BIND_AFTER_PHONE) || 'null'); } catch (_) { pending = null; }
      if (pending && pending.t && Date.now() - (pending.at || 0) < 30 * 60 * 1000) {
        try { sessionStorage.removeItem(BIND_AFTER_PHONE); } catch (_) {}
        toast('Номер сохранён — открываем ваш стол');
        location.hash = `#/t/${encodeURIComponent(pending.t)}${pending.k ? `/${encodeURIComponent(pending.k)}` : ''}`;
      }
    }
  } catch (e) {
    toast(String((e && e.message) || '').startsWith('Согласие')
      ? e.message : 'Не удалось сохранить: проверьте интернет и попробуйте снова');
  } finally {
    const b = $('pSave');
    if (b) { b.disabled = false; b.textContent = 'Сохранить'; }
  }
}

/// Заведение подключило свою почту и чеки на почту не выключило.
const mailReceipts = () => !!state.venue && state.venue.receiptMailReady === true && state.venue.receiptByEmail !== false;
const emailOk = (v) => v.length <= 120 && /^[^\s@<>",;:\\]+@[^\s@<>",;:\\]+\.[a-zа-яё0-9-]{2,}$/i.test(v);

/// Почта для чеков — в справочник в РФ; пустая строка убирает её.
async function saveEmail(email) {
  await piiPost({ tenantId: state.tenantId, kind: 'pii_put', k: 'guest', id: state.uid, fields: { email } });
  rememberOwnPd({ email: email.toLowerCase() });
}

/// «Чек на почту» из счёта: адрес вписывают прямо за столом.
async function askEmail() {
  if (!(await askConsent())) return;
  const now = (state.profile || {}).email || '';
  const el = document.createElement('div');
  el.className = 'sheet-backdrop';
  el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="Чек на почту">
    <div class="sheet-grip"></div>
    <h2 style="margin:0 0 10px">Чек на почту</h2>
    <p class="muted" style="margin:0 0 14px;line-height:1.5">Чек придёт сюда после оплаты. Не пришёл — спросите официанта.</p>
    <label class="field"><span>Почта для чеков</span>
      <input type="email" inputmode="email" autocomplete="email" autocapitalize="off" maxlength="120" value="${esc(now)}" placeholder="anna@mail.ru"></label>
    <button class="btn-primary" data-ok>Сохранить</button>
    ${now ? '<button class="btn-ghost" data-drop style="margin-top:10px">Не присылать чеки</button>' : ''}
    <button class="btn-ghost" data-cancel style="margin-top:10px">Отмена</button>
  </div>`;
  document.body.appendChild(el);
  const input = el.querySelector('input');
  if (!now) input.focus();
  const save = async (email, btn) => {
    btn.disabled = true;
    try {
      await saveEmail(email);
      el.remove();
      toast(email ? 'Чек придёт на почту' : 'Чеки больше не присылаем');
      if (location.hash.startsWith('#/table')) route();
    } catch (e) {
      btn.disabled = false;
      toast((e && e.text) || 'Не удалось сохранить: проверьте интернет и попробуйте снова');
    }
  };
  el.addEventListener('click', (e) => {
    if (e.target === el || e.target.closest('[data-cancel]')) el.remove();
    else if (e.target.closest('[data-drop]')) save('', e.target);
    else if (e.target.closest('[data-ok]')) {
      const v = input.value.trim();
      if (emailOk(v)) save(v, e.target); else toast('Проверьте адрес почты');
    }
  });
}

/// Ссылка входа в этот профиль (тот же ключ, что у иконки «Домой»): по ней
/// гость вернётся в профиль с бонусами после выхода или на другом телефоне.
function loginLinkOf(k) {
  return k && k.ok ? `${location.origin}${location.pathname}#g=${k.uid}.${k.secret}` : '';
}

/// «Выйти из профиля»: данные не удаляются, на телефоне остаётся пустой
/// новый профиль. Вернуться можно по ссылке входа
/// (предлагаем сохранить её до выхода) или через персонал по номеру телефона.
function askLogout() {
  const link = loginLinkOf(readGuestKey());
  const el = document.createElement('div');
  el.className = 'sheet-backdrop';
  el.innerHTML = `<div class="sheet" role="dialog" aria-modal="true" aria-label="Выйти из профиля">
    <div class="sheet-grip"></div>
    <div role="heading" aria-level="2" style="font:600 21px/1.3 var(--sans);margin:0 0 8px">Выйти из профиля?</div>
    <p style="margin:0 0 12px;line-height:1.5">Ваши бонусы, визиты и брони сохранятся — на этом телефоне откроется пустой профиль.</p>
    ${(state.profile || {}).activeSessionId ? `<div class="card warn" style="margin:0 0 12px"><p class="small" style="margin:0">Сейчас за вами открыт стол. После выхода
      счёт на этом телефоне будет не виден, а повторно отсканировать стол новый профиль не сможет — номер уже занят вашим профилем.
      Выходите после оплаты или сохраните ссылку для входа.</p></div>` : ''}
    ${link ? `<p class="small" style="margin:0 0 12px;line-height:1.5"><b>Чтобы вернуться</b>, сохраните ссылку для входа
      (например, отправьте её себе в мессенджер) и потом просто откройте её. Ссылку никому не пересылайте — по ней открывается ваш профиль.</p>
      <button class="btn-primary" id="lgCopy" style="margin-bottom:10px">Скопировать ссылку для входа</button>`
      : `<p class="small muted" style="margin:0 0 12px;line-height:1.5">Вернуть профиль потом поможет персонал: назовите номер телефона и «ID устройства» из профиля.</p>`}
    <button class="btn-ghost" id="lgGo" style="margin-bottom:8px">Выйти</button>
    <button class="btn-link" data-close style="width:100%">Отмена</button>
  </div>`;
  const close = () => el.remove();
  el.addEventListener('click', (e) => { if (e.target === el || e.target.closest('[data-close]')) close(); });
  document.body.appendChild(el);
  const copyBtn = el.querySelector('#lgCopy');
  if (copyBtn) {
    copyBtn.onclick = async () => {
      try {
        await navigator.clipboard.writeText(link);
        copyBtn.textContent = 'Ссылка скопирована ✓';
      } catch (_) {
        // Буфер обмена недоступен — показываем ссылку, чтобы выделить вручную.
        copyBtn.insertAdjacentHTML('afterend', `<textarea readonly rows="3" style="width:100%;margin:0 0 10px;font-size:12px">${esc(link)}</textarea>`);
        copyBtn.remove();
      }
    };
  }
  el.querySelector('#lgGo').onclick = async () => {
    const go = el.querySelector('#lgGo');
    go.disabled = true;
    try {
      // Ключ на этом телефоне забываем (на сервере он остаётся — ссылка
      // входа работает), и не даём автоматике вернуть тот же профиль.
      try { localStorage.removeItem(GUEST_KEY); } catch (_) {}
      state.restoreTried = true;
      state.urlKeyTried = true;
      try { sessionStorage.removeItem('zalBindAfterPhone'); } catch (_) {}
      close();
      location.hash = '#/';
      await signOut(state.auth);
      toast('Вы вышли из профиля');
    } catch (_) {
      go.disabled = false;
      toast('Не удалось выйти: проверьте интернет и попробуйте снова');
    }
  };
}

/// Гость удаляет свои данные сам и сразу (152-ФЗ): сначала первичная база
/// в РФ (pii-gateway), потом облако (saas-gateway /deleteGuestData). Сервер
/// удаляет и анонимный аккаунт — выходим, и onAuthStateChanged заводит новый.
async function deleteMyData() {
  const ok = await guestAsk('Удалить мои данные?\n\nВаше имя, номер телефона и день рождения сразу удалятся '
    + 'из профиля, броней и заказов, а бонусы сгорят. Отменить это нельзя.', { ok: 'Удалить', cancel: 'Не удалять', danger: true });
  if (!ok) return;
  const btn = $('deleteDataBtn');
  if (btn) btn.disabled = true;
  try {
    // Открытый счёт проверяем до всего: сервер откажет, а данные в базе в РФ
    // к тому моменту уже были бы стёрты — профиль и база разошлись бы.
    const sid = (state.profile || {}).activeSessionId || '';
    if (sid) {
      const ses = await getDoc(doc(state.root, 'sessions', sid)).catch(() => null);
      if (ses && ses.exists() && ses.data().status === 'active') {
        toast('У вас открыт счёт за столом — удалить данные можно после его закрытия');
        if (btn) btn.disabled = false;
        return;
      }
    }
    await piiPost({ tenantId: state.tenantId, kind: 'guest_delete' });
    const token = await state.auth.currentUser.getIdToken();
    const res = await netFetch(`${GATEWAY}/deleteGuestData`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
      body: JSON.stringify({ tenantId: state.tenantId }),
    });
    const json = await res.json().catch(() => ({}));
    if (!res.ok) {
      toast(json.error || 'Не удалось удалить данные — попробуйте ещё раз');
      if (btn) btn.disabled = false;
      return;
    }
    // Ключ восстановления сервер уже удалил — и здесь его не оставляем.
    try { localStorage.removeItem(GUEST_KEY); } catch (_) {}
    state.restoreTried = true;
    await signOut(state.auth);
    toast('Ваши данные удалены');
  } catch (e) {
    toast((e && e.text) || 'Не удалось удалить данные: проверьте интернет и попробуйте снова');
    if (btn) btn.disabled = false;
  }
}

function watchVisits() {
  sub(onSnapshot(
    query(collection(state.loyaltyRoot, 'clients', state.uid, 'visits'), orderBy('date', 'desc'), limit(50)),
    (snap) => {
      const box = $('visits');
      if (!box) return;
      if (snap.empty) {
        box.innerHTML = `<p class="muted small">Визитов пока нет. После первого
          посещения здесь появится история — она хранится всегда.</p>`;
        return;
      }
      box.innerHTML = snap.docs.map((d) => {
        const v = d.data();
        const date = toDate(v.date);
        const items = (v.items || []).map((i) => `${trMenu(i.name)} ×${i.qty}`).join(', ');
        return `
          <div class="card">
            <div class="row">
              <div class="grow">
                <div style="font-weight:600">${date ? dmy(date) + ' в ' + hhmm(date) : ''}
                  ${v.tableName ? `· <span>${esc(tableTitle(v.tableName))}</span>` : ''}</div>
                ${items ? `<div class="small muted ellipsis" data-notr>${esc(items)}</div>` : ''}
              </div>
              <div style="text-align:right">
                ${v.refunded
                  ? '<div class="muted" style="font-weight:600">возврат</div>'
                  : `<div style="font-weight:600">${money(v.total)}</div>
                ${Number(v.bonusEarned) > 0
                  ? `<div class="small" style="color:var(--gold)">+${money(v.bonusEarned)}</div>` : ''}`}
              </div>
            </div>
          </div>`;
      }).join('');
    }, () => {
      const box = $('visits');
      if (box) box.innerHTML = `<p class="muted small">Не удалось загрузить историю.</p>`;
    }));
}


// ---------- ЕЩЁ: ЧАЕВЫЕ, СЕРТИФИКАТ, ОЧЕРЕДЬ, ДРУГ ----------
//
// Четыре редких действия на одном экране — как в приложении на Android.
// Отдельная вкладка под каждое только запутывала бы нижнее меню.

/// Сколько бонусов получает каждая сторона — как ReferralService на
/// Android: заведение задаёт свои в «Профиле заведения» кассы и может
/// выключить приглашения (venueProfile.referralEnabled).
function refBonus(key, fallback) {
  const n = Number((state.venue || {})[key]);
  return Number.isFinite(n) && n >= 0 && n <= 100000 ? Math.round(n) : fallback;
}
const referralOn = () => (state.venue || {}).referralEnabled !== false;

function screenExtras() {
  screenEl().innerHTML = `
    <div class="row" style="margin-bottom:6px">
      <a class="btn btn-ghost icon-btn" href="#/profile" aria-label="Назад">${ic('back')}</a>
      <h1 style="margin:0">Ещё</h1>
    </div>

    ${(state.venue || {}).tipsEnabled !== false ? `<div class="card">
      <div class="row"><span style="color:var(--primary)">${ic('heart')}</span>
        <b class="grow">Чаевые</b></div>
      <div id="xTips" style="margin-top:12px"></div>
    </div>` : ''}

    <div class="card">
      <div class="row"><span style="color:var(--primary)">${ic('gift')}</span>
        <b class="grow">Подарочный сертификат</b></div>
      <p class="small muted" style="margin:12px 0 0">Введите код с сертификата —
        бонусы начислим на ваш счёт.</p>
      <div class="row" style="margin-top:12px;gap:10px">
        <input id="xCard" class="grow" placeholder="KLB-XXXX-XXXX"
          autocapitalize="characters" spellcheck="false">
        <button class="btn-ghost" id="xCardBtn">Активировать</button>
      </div>
      <div id="xCardMsg" class="small" style="margin-top:10px"></div>
      <div id="xCardClaim" class="small muted" style="margin-top:10px"></div>
    </div>

    <div class="card">
      <div class="row"><span style="color:var(--primary)">${ic('hourglass')}</span>
        <b class="grow">Занять очередь</b></div>
      <div id="xQueue" style="margin-top:12px"><div class="spinner"></div></div>
    </div>

    ${referralOn() ? `<div class="card">
      <div class="row"><span style="color:var(--primary)">${ic('users')}</span>
        <b class="grow">Пригласить друга</b></div>
      <div style="margin-top:12px">
        <div id="xMyCode" style="font-size:18px;font-weight:700">Ваш код: …</div>
        <p class="small muted" style="margin:6px 0 14px">Друг называет его в
          первый визит: ему ${refBonus('referralInviteeBonus', 200)} ${plural(refBonus('referralInviteeBonus', 200), 'бонус', 'бонуса', 'бонусов')}, вам — ${refBonus('referralInviterBonus', 300)}.</p>
        <div class="row" style="gap:10px">
          <input id="xRef" class="grow" placeholder="Код друга"
            autocapitalize="characters" spellcheck="false">
          <button class="btn-ghost" id="xRefBtn">Применить</button>
        </div>
        <div id="xRefMsg" class="small" style="margin-top:10px;color:var(--gold)"></div>
      </div>
    </div>` : ''}`;

  renderExtrasTips();
  renderQueue();
  if (referralOn()) ensureReferralCode();
  $('xCardBtn').onclick = activateGiftCard;
  watchGiftClaims();
  if ($('xRefBtn')) $('xRefBtn').onclick = applyReferralCode;
}

// ---------- ЧАЕВЫЕ ----------
//
// Гость выбирает, КОМУ — любому, кто сейчас на смене (meta/tipsTeam ведёт
// касса), или всей смене сразу, — и СКОЛЬКО: процент от счёта или своя
// сумма. «Добавить к счёту» — касса возьмёт чаевые вместе с оплатой;
// «Перевести напрямую» — по личной ссылке сотрудника, минуя кассу. Та же
// логика, что KolibriTipsPanel в приложении.

const TIP_TEAM = '__team__';
const TIP_PERCENTS = [5, 10, 15];
const TIP_FIXED = [100, 200, 500];
const POSITION_LABELS = {
  waiter: 'Официант', hookah_master: 'Кальянщик', bartender: 'Бармен', cook: 'Повар', host: 'Хостес',
};

/// Процент от счёта, округлённый до 10 ₽, но не меньше 10 ₽.
function tipFromPercent(bill, p) {
  if (bill <= 0 || p <= 0) return 0;
  const r = Math.round(bill * p / 100 / 10) * 10;
  return r < 10 ? 10 : r;
}

function sessionBill(s) {
  const items = (s && s.orderItems) || [];
  // Как в счёте выше: на позиции без скидок процент не действует.
  const discount = Math.min(100, Math.max(0, Number((s || {}).discountPercent) || 0));
  return Math.round((sumLines(items) - discountOff(sumLines(items.filter(promoLine)), discount)) * 100) / 100;
}

/// Кто на смене. Отмеченные больше 18 часов назад — забытые смены,
/// вчерашний сотрудник гостю не нужен. В режиме rf имён в документе нет —
/// они приходят из справочника в РФ (staffNameOf), до ответа сотрудника
/// не показываем.
function parseTipsTeam(data) {
  const members = (data && data.members) || {};
  const cutoff = Date.now() - 18 * 3600 * 1000;
  return Object.entries(members)
    .filter(([, m]) => m && typeof m === 'object')
    .filter(([, m]) => { const t = toDate(m.since); return !t || t.getTime() >= cutoff; })
    .map(([id, m]) => ({
      id,
      name: String(m.name || '').trim() || (rfMode() ? staffNameOf(id, paintTips) : ''),
      position: m.position || '',
      tipsLink: m.tipsLink || '',
    }))
    .filter((m) => m.name)
    .sort((a, b) => a.name.localeCompare(b.name, 'ru'));
}

function watchTips(sessionId) {
  const t = state.tips;
  if (t.watching && t.sid === sessionId) return;
  if (t.sid !== sessionId) Object.assign(t, { to: null, preset: 10, custom: '', mine: [] });
  t.sid = sessionId;
  t.watching = true;
  sub(onSnapshot(doc(state.root, 'meta', 'tipsTeam'), (d) => {
    t.teamDoc = d.exists() ? d.data() : null;
    t.team = parseTipsTeam(t.teamDoc);
    paintTips();
  }, () => { t.teamDoc = null; t.team = []; paintTips(); }));
  // Гостю правила дают читать только свои записи — отсюда clientUid.
  sub(onSnapshot(query(collection(state.root, 'tips'),
    where('sessionId', '==', sessionId), where('clientUid', '==', state.uid)), (snap) => {
    t.mine = snap.docs.map((d) => ({ id: d.id, ...d.data() }))
      .sort((a, b) => (toDate(a.createdAt) || 0) - (toDate(b.createdAt) || 0));
    paintTips();
  }, () => {}));
}

function tipsRecipients() {
  const t = state.tips;
  const s = t.session || {};
  // Имена из справочника могли прийти после снимка — пересобираем.
  if (rfMode() && t.teamDoc) t.team = parseTipsTeam(t.teamDoc);
  if (t.team.length) return t.team;
  const name = String(s.employeeName || '').trim()
    || (rfMode() && s.employeeId ? staffNameOf(s.employeeId, paintTips) : '');
  return name ? [{ id: s.employeeId || '', name, position: '', tipsLink: '' }] : [];
}

function tipsPreset(bill) {
  const p = state.tips.preset;
  if (p === -1) return -1;
  if (bill > 0 && p > 1000) return 10;
  if (bill <= 0 && p < 1000) return 1000 + TIP_FIXED[1];
  return p;
}

function tipsAmount(bill, preset) {
  if (preset === -1) return Number(String(state.tips.custom).replace(/\D/g, '')) || 0;
  if (preset > 1000) return preset - 1000;
  return tipFromPercent(bill, preset);
}

function paintTips() {
  const box = $('tipsPanel');
  if (!box) return;
  const t = state.tips;
  const s = t.session || {};
  const venue = state.venue || {};
  const team = tipsRecipients();
  const teamAllowed = venue.tipsTeamEnabled !== false && team.length !== 1;
  if (t.to == null || (t.to !== TIP_TEAM && !team.some((m) => m.id === t.to))) {
    const opener = team.find((m) => m.id && m.id === s.employeeId);
    t.to = opener ? opener.id : team.length ? team[0].id : (teamAllowed ? TIP_TEAM : null);
  }
  if (t.to === TIP_TEAM && !teamAllowed && team.length) t.to = team[0].id;
  const sel = t.to === TIP_TEAM ? null : (team.find((m) => m.id === t.to) || null);
  const bill = sessionBill(s);
  const preset = tipsPreset(bill);
  const amount = tipsAmount(bill, preset);
  const link = sel && /^https:\/\//.test(sel.tipsLink || '') ? sel.tipsLink : '';
  const chip = (attr, val, label, on) =>
    `<button class="chip${on ? ' on' : ''}" ${attr}="${esc(val)}">${esc(label)}</button>`;

  // Пока гость вводит свою сумму, форму не перерисовываем — иначе поле
  // теряло бы фокус на каждом обновлении списка смены.
  const typing = document.activeElement && document.activeElement.id === 'tipCustom';
  if (!typing) {
    box.innerHTML = `
      <div class="small muted" style="margin-bottom:8px">Кому</div>
      ${team.length || teamAllowed ? `<div class="chips">
        ${team.map((m) => chip('data-tip-to', m.id,
          POSITION_LABELS[m.position] ? `${m.name} · ${POSITION_LABELS[m.position]}` : m.name, t.to === m.id)).join('')}
        ${teamAllowed ? chip('data-tip-to', TIP_TEAM, 'Всей смене', t.to === TIP_TEAM) : ''}
      </div>` : `<p class="small muted">Смена ещё не отмечена — чаевые получит смена целиком.</p>`}
      <div class="small muted" style="margin:14px 0 8px">Сколько</div>
      <div class="chips">
        ${bill > 0
          ? TIP_PERCENTS.map((p) => chip('data-tip-p', p, `${p}% · ${money(tipFromPercent(bill, p))}`, preset === p)).join('')
          : TIP_FIXED.map((v) => chip('data-tip-p', 1000 + v, money(v), preset === 1000 + v)).join('')}
        ${chip('data-tip-p', -1, 'Своя сумма', preset === -1)}
      </div>
      ${preset === -1 ? `<input id="tipCustom" inputmode="numeric" maxlength="6" placeholder="Сумма, ₽"
        value="${esc(t.custom)}" style="margin-top:10px;max-width:180px">` : ''}
      <button class="btn-primary" id="tipAdd" style="margin-top:16px"></button>
      ${link ? `<button class="btn-ghost" id="tipLink" style="margin-top:8px">${ic('out')}Перевести напрямую: ${esc(sel.name)}</button>` : ''}
      <p class="small muted" style="margin:8px 0 0">Чаевые не входят в счёт заведения — их получит
        ${sel ? esc(sel.name) : 'смена, поровну'}.</p>
      <div id="tipsMine"></div>`;
    box.querySelectorAll('[data-tip-to]').forEach((el) => {
      el.onclick = () => { t.to = el.dataset.tipTo; paintTips(); };
    });
    box.querySelectorAll('[data-tip-p]').forEach((el) => {
      el.onclick = () => { t.preset = Number(el.dataset.tipP); paintTips(); };
    });
    const input = $('tipCustom');
    if (input) {
      input.oninput = () => {
        t.custom = input.value.replace(/\D/g, '');
        if (input.value !== t.custom) input.value = t.custom;
        paintTipsButton();
      };
    }
    $('tipAdd').onclick = () => leaveTip('bill', sel, team);
    if ($('tipLink')) $('tipLink').onclick = () => leaveTip('link', sel, team, link);
  }
  paintTipsButton();
  paintMyTips();
}

function paintTipsButton() {
  const btn = $('tipAdd');
  if (!btn) return;
  const bill = sessionBill(state.tips.session);
  const amount = tipsAmount(bill, tipsPreset(bill));
  btn.textContent = amount > 0 ? `Добавить к счёту · ${money(amount)}` : 'Добавить к счёту';
  btn.disabled = amount <= 0;
  if ($('tipLink')) $('tipLink').disabled = amount <= 0;
}

function paintMyTips() {
  const box = $('tipsMine');
  if (!box) return;
  const list = state.tips.mine.filter((x) => x.status !== 'cancelled');
  if (!list.length) { box.innerHTML = ''; return; }
  const status = (x) => x.method === 'link' ? 'переведено напрямую'
    : x.status === 'paid' ? 'оплачено, спасибо!' : 'добавим к счёту';
  box.innerHTML = `<div class="small muted" style="margin:14px 0 6px">Ваши чаевые за этот визит</div>`
    + list.map((x) => `
      <div class="row small" style="margin-top:4px">
        <span class="grow" style="${x.status === 'paid' ? 'color:var(--success, #22c55e)' : ''}">
          ${money(x.amount)} — ${esc(x.target === 'team' ? 'Всей смене'
            : (x.employeeName || (rfMode() ? staffNameOf(x.employeeId, paintTips) : '') || 'Смене'))} · ${status(x)}</span>
        ${x.method !== 'link' && x.status === 'pending'
          ? `<button class="btn-link" data-tip-cancel="${esc(x.id)}">Отменить</button>` : ''}
      </div>`).join('');
  box.querySelectorAll('[data-tip-cancel]').forEach((el) => {
    el.onclick = async () => {
      el.disabled = true;
      try {
        await updateDoc(doc(state.root, 'tips', el.dataset.tipCancel),
          { status: 'cancelled', cancelledAt: Timestamp.fromDate(new Date()) });
      } catch (_) { toast('Не удалось отменить — проверьте связь'); el.disabled = false; }
    };
  });
}

async function leaveTip(method, to, team, link = '') {
  const t = state.tips;
  const s = t.session || {};
  const bill = sessionBill(s);
  const amount = tipsAmount(bill, tipsPreset(bill));
  if (amount <= 0) return;
  if (amount > 100000) { toast('Слишком большая сумма — проверьте, пожалуйста'); return; }
  // Ссылку открываем сразу по нажатию — иначе браузер сочтёт это
  // всплывающим окном и заблокирует.
  if (method === 'link') window.open(link, '_blank', 'noopener');
  const btn = $(method === 'link' ? 'tipLink' : 'tipAdd');
  if (btn) btn.disabled = true;
  try {
    await addDoc(collection(state.root, 'tips'), {
      amount,
      target: to ? 'employee' : 'team',
      employeeId: to ? to.id : '',
      // Режим rf: имён сотрудников в Firestore нет — касса берёт их по id.
      employeeName: to ? (rfMode() ? '' : to.name) : 'Всей смене',
      position: to ? to.position : '',
      teamMembers: to ? [] : team.filter((m) => m.id).map((m) => (rfMode() ? { id: m.id } : { id: m.id, name: m.name })),
      sessionId: t.sid,
      tableName: s.tableName || '',
      clientUid: state.uid,
      comment: '',
      method,
      source: 'guest',
      // Правила базы разрешают гостю создавать чаевые только в этом
      // статусе: оплаченными их отмечает касса.
      status: 'pending',
      createdAt: Timestamp.fromDate(new Date()),
    });
    t.custom = '';
    toast(method === 'link'
      ? `Спасибо! ${to ? to.name : 'Сотрудник'} увидит, что вы перевели чаевые`
      : `Спасибо! ${money(amount)} добавим к счёту — ${staffWord('nom')} возьмёт их при оплате`);
  } catch (_) {
    toast('Не удалось отправить — проверьте связь');
  } finally {
    paintTips();
  }
}

/// Чаевые на экране «Ещё»: тот же блок, что на «Моём столе».
function renderExtrasTips() {
  const box = $('xTips');
  if (!box) return;
  const sessionId = (state.profile || {}).activeSessionId || '';
  if (!sessionId) {
    box.innerHTML = `<p class="small muted">Чаевые можно оставить во время
      визита — откройте свой стол.</p>`;
    return;
  }
  box.innerHTML = `<div id="tipsPanel"></div>`;
  // Сумма и тот, кто открыл стол, — из чека. Свой чек гостю читать можно.
  sub(onSnapshot(doc(state.root, 'sessions', sessionId), (d) => {
    state.tips.session = d.exists() ? { id: d.id, ...d.data() } : null;
    paintTips();
  }, () => {}));
  watchTips(sessionId);
}

// ---------- СЕРТИФИКАТ ----------

/// Гость не может начислить бонусы сам — отсюда уходит заявка, начисляет
/// касса, пока заведение работает — за секунды.
async function activateGiftCard() {
  const msg = $('xCardMsg');
  const btn = $('xCardBtn');
  const code = typedCode($('xCard').value);

  const say = (text, ok) => {
    msg.textContent = text;
    msg.style.color = ok ? 'var(--primary)' : 'var(--warning)';
  };

  if (!code) return say('Введите код сертификата.', false);

  btn.disabled = true;
  msg.textContent = 'Отправляем…';
  msg.style.color = 'var(--muted)';
  try {
    const d = await getDoc(doc(state.root, 'giftCards', code));
    if (!d.exists()) return say('Такого сертификата нет. Проверьте код.', false);

    const problem = giftCardProblem(d.data());
    if (problem) return say(problem, false);

    // Один гость — одна активация. Свои заявки читать можно, чужие нет.
    const mine = await getDocs(query(collection(state.root, 'giftCardClaims'),
      where('clientUid', '==', state.uid), where('code', '==', code)));
    if (!mine.empty) {
      const v = mine.docs[0].data();
      if (v.status === 'granted') return say('Вы уже активировали этот сертификат.', false);
      if (v.status === 'new') return say('Заявка уже отправлена — ждём начисления.', false);
      return say(v.reason || 'Сертификат уже использован.', false);
    }

    await addDoc(collection(state.root, 'giftCardClaims'), {
      code,
      clientUid: state.uid,
      // Правила базы разрешают гостю создавать заявку только такой:
      // сумму проставляет касса при начислении.
      status: 'new',
      reason: '',
      amount: 0,
      createdAt: Timestamp.fromDate(new Date()),
      processedAt: null,
    });
    $('xCard').value = '';
    say('Заявка принята — бонусы начислим в ближайшие минуты.', true);
  } catch (_) {
    say('Не удалось отправить — проверьте связь.', false);
  } finally {
    btn.disabled = false;
  }
}

/// Почему код не сработает — те же проверки, что в приложении.
function giftCardProblem(v) {
  const expires = toDate(v.expiresAt);
  const maxUses = Number(v.maxUses) || 0;
  const used = Number(v.usedCount) || 0;
  // bonusAmount — новое имя поля; faceValue осталось от версии, где
  // сертификат был кошельком, и читается ради старых кодов.
  const amount = Number(v.bonusAmount ?? v.faceValue) || 0;

  if (v.active === false) return 'Этот сертификат больше не действует.';
  if (expires && expires <= new Date()) return 'Срок действия сертификата истёк.';
  if (maxUses > 0 && used >= maxUses) return 'Сертификат разобрали — активации закончились.';
  if (amount <= 0) return 'Этот сертификат ничего не начисляет.';
  return null;
}

/// Что стало с отправленными заявками. Начисляет касса, поэтому показать
/// «ждём» честнее, чем оставить экран молчать.
function watchGiftClaims() {
  sub(onSnapshot(
    query(collection(state.root, 'giftCardClaims'), where('clientUid', '==', state.uid)),
    (snap) => {
      const box = $('xCardClaim');
      if (!box) return;
      if (snap.empty) { box.textContent = ''; return; }

      const last = snap.docs
        .map((d) => d.data())
        .sort((a, b) => (toDate(b.createdAt) || 0) - (toDate(a.createdAt) || 0))[0];

      if (last.status === 'granted') {
        box.textContent = `Сертификат ${last.code}: начислено `
          + `${Math.round(Number(last.amount) || 0)} ${plural(Math.round(Number(last.amount) || 0), 'бонус', 'бонуса', 'бонусов')}`;
        box.style.color = 'var(--primary)';
      } else if (last.status === 'rejected') {
        box.textContent = `Сертификат ${last.code}: `
          + (last.reason || 'активировать не вышло');
        box.style.color = 'var(--warning)';
      } else {
        box.textContent = `Сертификат ${last.code}: ждём начисления…`;
        box.style.color = 'var(--muted)';
      }
    }, () => {}));
}

// ---------- ОЧЕРЕДЬ ----------

function renderQueue() {
  sub(onSnapshot(
    query(collection(state.root, 'waitlist'), where('clientUid', '==', state.uid)),
    (snap) => {
      const box = $('xQueue');
      if (!box) return;
      const open = snap.docs
        .map((d) => ({ id: d.id, ...d.data() }))
        .filter((e) => e.status === 'waiting' || e.status === 'invited')
        .sort((a, b) => (toDate(b.createdAt) || 0) - (toDate(a.createdAt) || 0));

      if (open.length) {
        const e = open[0];
        box.innerHTML = `
          <p style="color:${e.status === 'invited' ? 'var(--primary)' : 'inherit'}">
            ${e.status === 'invited'
              ? 'Ваш стол готов — ждём вас!'
              : `Вы в очереди, ждать примерно ${Number(e.promisedMinutes) || 0} мин`}</p>
          <button class="btn-ghost" id="xLeave"
            style="margin-top:10px;color:var(--danger)">Выйти из очереди</button>`;
        $('xLeave').onclick = async () => {
          $('xLeave').disabled = true;
          try {
            await updateDoc(doc(state.root, 'waitlist', e.id), { status: 'left' });
            toast('Вы вышли из очереди');
          } catch (_) {
            toast('Не удалось — проверьте связь');
            $('xLeave').disabled = false;
          }
        };
        return;
      }

      box.innerHTML = `
        <p class="small muted">Если все столы заняты — встаньте в очередь:
          как только стол освободится, здесь появится «Ваш стол готов».</p>
        <div class="row" style="gap:8px;margin-top:12px;flex-wrap:wrap">
          ${[2, 4, 6].map((n) =>
            `<button class="btn-ghost" data-queue="${n}">${n} чел.</button>`).join('')}
        </div>`;
      box.querySelectorAll('[data-queue]').forEach((el) => {
        el.onclick = () => joinQueue(Number(el.dataset.queue), el);
      });
    },
    () => {
      const box = $('xQueue');
      if (box) box.innerHTML = '<p class="small muted">Не удалось загрузить очередь.</p>';
    }));
}

/// Оценка ожидания — тот же расчёт, что в приложении: по таймерам открытых
/// чеков, а не «минут двадцать». Занятость берётся из tables.busyUntil:
/// чужие чеки гостю читать нельзя.
async function estimateWait(guests) {
  try {
    const snap = await getDocs(collection(state.root, 'tables'));
    const waits = [];
    snap.docs.forEach((d) => {
      if (d.id === TAKEAWAY_ID) return;
      const v = d.data();
      if ((Number(v.seats) || 4) < guests) return;
      const end = toDate(v.busyUntil);
      // Свободный стол — гость сядет сразу, но 5 минут на уборку
      // закладываем всё равно.
      if (!end) { waits.push(5); return; }
      const mins = Math.round((end.getTime() - Date.now()) / 60000);
      waits.push(Math.min(240, Math.max(5, mins)));
    });
    if (!waits.length) return 60;
    waits.sort((a, b) => a - b);
    return waits[0] + 10; // запас на уборку и посадку
  } catch (_) {
    return 30;
  }
}

async function joinQueue(guests, btn) {
  await ensureOwnPd();
  const p = state.profile || {};
  // Как с бронью и столом: без номера в очередь не ставим — по нему зовут,
  // когда стол освободится. Правила базы проверяют то же самое.
  if (!p.phone) {
    toast('Укажите номер телефона в профиле, чтобы встать в очередь');
    location.hash = '#/profile';
    return;
  }
  if (!(await askConsent())) return;
  btn.disabled = true;
  try {
    const minutes = await estimateWait(guests);
    // Имя и телефон — сначала на сервер в РФ (152-ФЗ), потом очередь.
    const ref = doc(collection(state.root, 'waitlist'));
    await piiPost({ tenantId: state.tenantId, kind: 'waitlist', id: ref.id, name: (p.name || '').trim(), phone: p.phone || '' });
    const rf = rfMode();
    await setDoc(ref, {
      guestName: rf ? '' : ((p.name || '').trim() || 'Гость'),
      phone: rf ? '' : (p.phone || ''),
      clientUid: state.uid,
      guestsCount: guests,
      comment: '',
      // Правила базы разрешают гостю вставать в очередь только так.
      status: 'waiting',
      promisedMinutes: minutes,
      source: 'kolibri',
      createdAt: Timestamp.fromDate(new Date()),
    });
    // Позицию в очереди не показываем: чужие записи гостю читать нельзя,
    // а придумывать номер честнее не пытаться.
    toast(`Вы в очереди, ждать ~${minutes} мин`);
  } catch (_) {
    toast('Не удалось встать в очередь — проверьте связь');
  } finally {
    btn.disabled = false;
  }
}

// ---------- ПРИГЛАСИТЬ ДРУГА ----------

/// Код гостя. Генерируется один раз и живёт в профиле — тот же алгоритм,
/// что в ReferralService на Android, чтобы код в вебе и в приложении у
/// одного гостя совпадал.
async function ensureReferralCode() {
  const box = $('xMyCode');
  try {
    const existing = ((state.profile || {}).referralCode || '').trim();
    if (existing) { if (box) box.textContent = `Ваш код: ${existing}`; return; }

    const tail = state.uid.replace(/[^A-Za-z0-9]/g, '').toUpperCase();
    const base = 'KLB-' + tail.slice(0, 4).padEnd(4, '0');

    // Столкновения редки, но код всё же проверяем: занять чужой указатель
    // правила базы не дадут, и код молча не сохранился бы.
    let code = base;
    for (let i = 0; i < 5; i++) {
      const d = await getDoc(doc(state.loyaltyRoot, 'referralCodes', code));
      const owner = d.exists() ? (d.data().uid || '') : '';
      if (!owner || owner === state.uid) break;
      code = base + (i + 1);
    }

    // Сначала закрепляем код в указателе, потом пишем в профиль: если
    // закрепить не вышло, профиль не получит код, на который нельзя сослаться.
    await setDoc(doc(state.loyaltyRoot, 'referralCodes', code), { uid: state.uid });
    await setDoc(doc(state.loyaltyRoot, 'clients', state.uid), { referralCode: code }, { merge: true });
    if (box) box.textContent = `Ваш код: ${code}`;
  } catch (_) {
    if (box) box.textContent = 'Ваш код появится позже';
  }
}

/// Гость вводит код пригласившего. Бонусы начисляются не сразу, а после
/// первого оплаченного визита — иначе код можно было бы фармить, не
/// приходя в заведение. Проверки те же, что в приложении.
async function applyReferralCode() {
  const msg = $('xRefMsg');
  const code = typedCode($('xRef').value);
  const p = state.profile || {};

  const say = (text) => { msg.textContent = text; };

  if (!code) return say('Введите код.');
  if (!referralOn()) return say('Приглашения друзей здесь сейчас не действуют.');
  if ((p.referredBy || '').length > 0) return say('Код уже применён раньше.');
  if ((p.referralCode || '') === code) return say('Это ваш собственный код.');
  if ((Number(p.visits) || 0) > 0) return say('Код можно применить только до первого визита.');

  say('Проверяем…');
  try {
    const d = await getDoc(doc(state.loyaltyRoot, 'referralCodes', code));
    const inviter = d.exists() ? (d.data().uid || '') : '';
    if (!inviter) return say('Такого кода нет.');
    if (inviter === state.uid) return say('Это ваш собственный код.');

    await setDoc(doc(state.loyaltyRoot, 'clients', state.uid),
      { referredBy: inviter, referralCodeUsed: code }, { merge: true });
    const mine = refBonus('referralInviteeBonus', 200);
    say(`Код принят: после первого визита вам начислим ${mine} ${plural(mine, 'бонус', 'бонуса', 'бонусов')}, `
      + `другу — ${refBonus('referralInviterBonus', 300)}.`);
  } catch (_) {
    say('Не удалось применить код — проверьте связь.');
  }
}

// ---------- СКАНЕР QR ----------
//
// Камера телефона и сама откроет ссылку со стола, но гость в приложении
// ждёт кнопку внутри. В Safari нет BarcodeDetector — там подгружаем jsQR.

let scanStream = null;
let scanRaf = null;

function screenScan() {
  screenEl().innerHTML = `
    <h1>Сканировать QR стола</h1>
    <p class="muted small">Наведите камеру на код, наклеенный на вашем столе.</p>
    <div class="card" style="padding:0;overflow:hidden">
      <video id="cam" playsinline muted autoplay
        style="width:100%;display:block;background:#000;aspect-ratio:1/1;object-fit:cover"></video>
    </div>
    <div id="scanHint" class="small muted center">Запрашиваем доступ к камере…</div>
    <div style="height:14px"></div>
    <a class="btn btn-ghost" href="#/table">Отмена</a>`;

  startScanner();
  // Экран уходит — камеру обязательно гасим, иначе индикатор горит и
  // батарея тает, даже когда гость давно на другой вкладке.
  sub(stopScanner);
}

async function startScanner() {
  const video = $('cam');
  const hint = $('scanHint');
  if (!video || !hint) return;

  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
    hint.textContent = 'Этот браузер не умеет работать с камерой. '
      + 'Отсканируйте код обычной камерой телефона — она откроет стол сама.';
    return;
  }

  try {
    scanStream = await navigator.mediaDevices.getUserMedia({
      video: { facingMode: { ideal: 'environment' } },
      audio: false,
    });
  } catch (e) {
    hint.innerHTML = 'Нет доступа к камере. Разрешите его в настройках '
      + 'браузера — или просто отсканируйте код обычной камерой телефона, '
      + 'она откроет стол сама.';
    return;
  }

  // Пока браузер спрашивал разрешение, гость мог уйти с экрана. Если так
  // — камеру сразу гасим: иначе индикатор горит, а поток живёт впустую.
  if (!location.hash.startsWith('#/scan')) return stopScanner();

  video.srcObject = scanStream;
  try { await video.play(); } catch (_) {}
  hint.textContent = 'Наведите на код…';

  const detector = ('BarcodeDetector' in window)
    ? new window.BarcodeDetector({ formats: ['qr_code'] })
    : null;

  let jsQR = null;
  if (!detector) {
    try {
      // Safari своего разбора не имеет — подключаем библиотеку (jsQR 1.4.0,
      // лежит у нас: адрес гостя не уходит на чужие серверы).
      await loadScript(new URL('vendor/jsQR.js', import.meta.url).href);
      jsQR = window.jsQR;
    } catch (_) {
      hint.textContent = 'Не удалось загрузить распознавание кода. '
        + 'Отсканируйте код обычной камерой телефона.';
      return;
    }
  }

  const canvas = document.createElement('canvas');
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  let done = false;
  let lastLook = 0;

  const tick = async () => {
    if (done || !scanStream) return;

    // Разбирать каждый кадр незачем: на разбор уходит больше времени, чем
    // телефон успевает между кадрами, и на iPhone экран начинает дёргаться,
    // а батарея — греться. Десять раз в секунду код ловится так же.
    const nowMs = Date.now();
    // >= 2, а не HAVE_ENOUGH_DATA: Safari часто так и остаётся на
    // HAVE_CURRENT_DATA, и сканер не начал бы смотреть в кадр.
    const ready = video.readyState >= 2 && video.videoWidth > 0;

    if (ready && nowMs - lastLook >= 100) {
      lastLook = nowMs;
      let raw = null;
      try {
        if (detector) {
          const found = await detector.detect(video);
          if (found && found.length) raw = found[0].rawValue;
        } else {
          // Кадр меньше исходного: для кода этого хватает, а работы
          // телефону заметно меньше.
          const w = Math.min(420, video.videoWidth);
          const scale = w / video.videoWidth;
          canvas.width = w;
          canvas.height = Math.max(1, Math.round(video.videoHeight * scale));
          ctx.drawImage(video, 0, 0, canvas.width, canvas.height);
          const img = ctx.getImageData(0, 0, canvas.width, canvas.height);
          const res = jsQR(img.data, img.width, img.height, { inversionAttempts: 'dontInvert' });
          if (res) raw = res.data;
        }
      } catch (_) {}

      if (raw) {
        const tableId = tableIdFrom(raw);
        if (tableId) {
          done = true;
          stopScanner();
          const key = tableKeyFrom(raw);
          const target = '#/t/' + encodeURIComponent(tableId) + (key ? '/' + encodeURIComponent(key) : '');
          // Адрес сети, а код со стола другой точки — открываем ту точку:
          // иначе стол искался бы не там («Такого стола нет»).
          const other = pointOfQr(raw);
          if (other) return switchPoint(other, target);
          location.hash = target;
          return;
        }
        if (hint) hint.textContent = 'Это не код стола — наведите на код на столе.';
      }
    }
    scanRaf = requestAnimationFrame(tick);
  };
  scanRaf = requestAnimationFrame(tick);
}

/// Точка сети из адреса в QR (https://<код точки>.zalpos.ru/table/…), если
/// это не та точка, что открыта сейчас; иначе ''.
function pointOfQr(raw) {
  if (!state.chainPicker || !state.chainSlugs || !state.chainSlugs.size) return '';
  let host = '';
  try { host = new URL(String(raw)).hostname.toLowerCase(); } catch (_) { return ''; }
  const tid = state.chainSlugs.get(host.split('.')[0]) || '';
  return tid && tid !== state.tenantId ? tid : '';
}

function stopScanner() {
  if (scanRaf) { cancelAnimationFrame(scanRaf); scanRaf = null; }
  if (scanStream) {
    scanStream.getTracks().forEach((t) => { try { t.stop(); } catch (_) {} });
    scanStream = null;
  }
}

/// Своя карта ZalPOS (без рекламы и чужих виджетов): курьер и точка гостя.
/// Карта живёт одна на странице — при обновлении заказа метка плавно сдвигается.
let courierEmbed = null;
function mountCourierMap(slot, pos, geo) {
  if (!slot) return;
  const marks = [{ id: 'courier', kind: 'courier', lat: Number(pos.lat), lng: Number(pos.lng), label: 'Курьер',
    heading: Number.isFinite(Number(pos.heading)) ? Number(pos.heading) : undefined }];
  if (geo && Number.isFinite(Number(geo.lat)) && Number.isFinite(Number(geo.lng))) {
    marks.push({ id: 'guest', kind: 'guest', lat: Number(geo.lat), lng: Number(geo.lng), label: 'Вы' });
  }
  if (!courierEmbed) courierEmbed = window.ZalEmbed ? Promise.resolve() : loadScript(`${GATEWAY}/map/zal-embed.js`);
  courierEmbed.then(() => window.ZalEmbed.mount(slot, marks, { key: 'guest-courier' })).catch(() => {
    courierEmbed = null;
    slot.innerHTML = '<p class="small muted" style="margin:0;padding:16px">Карта временно недоступна</p>';
  });
}

function loadScript(src) {
  return new Promise((resolve, reject) => {
    const el = document.createElement('script');
    el.src = src;
    el.onload = resolve;
    el.onerror = () => reject(new Error('не загрузилось'));
    document.head.appendChild(el);
  });
}

/// Номер стола из любого формата наклейки: kolibri://table/5,
/// https://…/table/5, ссылка веб-версии или просто номер.
/// Секрет стола из кода: ?k=… в ссылке с наклейки или /t/{стол}/{секрет}.
function tableKeyFrom(raw) {
  const v = String(raw || '').trim();
  const param = v.match(/[?&]k=([^&#\s]+)/);
  if (param) return decodeURIComponent(param[1]);
  const path = v.match(/[#/]t\/[^/?#\s]+\/([^/?#\s]+)/);
  return path ? decodeURIComponent(path[1]) : '';
}

function tableIdFrom(raw) {
  const v = String(raw || '').trim();
  if (!v) return null;

  const m = v.match(/[#/]t\/([^/?#\s]+)/) || v.match(/\/table\/([^/?#\s]+)/);
  if (m) return decodeURIComponent(m[1]);

  const scheme = v.match(/^kolibri:\/\/table\/([^/?#\s]+)/i);
  if (scheme) return decodeURIComponent(scheme[1]);

  const param = v.match(/[?&]table=([^&\s]+)/);
  if (param) return decodeURIComponent(param[1]);

  // «Голый» номер стола — тоже допустим.
  if (/^[A-Za-z0-9_-]{1,40}$/.test(v)) return v;
  return null;
}

// ---------- КАРТА ЗАЛА ----------
//
// Геометрия — как на кассе (lib/utils/hall_layout.dart): x/y стола — доли
// «базовый холст 1000×640 минус плитка», а сама площадка больше (2496×2080,
// как kHallCanvas SaaS-кассы с 20.11.2026; было 1248×1040): столы правее и
// ниже прежней границы получают x/y больше 1.
const HALL = { basisW: 1000, basisH: 640, canvasW: 2496, canvasH: 2080, tile: 104, margin: 36 };

/// Размер и место плитки стола на площадке. Форма как в редакторе зала:
/// длинный и овальный — две клетки, барная стойка — три, вдоль или поперёк
/// (поворот); угловой — буква «Г» на 2×2 клетки, поворот выбирает угол
/// сгиба. 'triangle' — прежнее название углового.
function hallTileGeom(t) {
  const rot = (((Number(t.rotation) || 0) % 4) + 4) % 4;
  const kind = t.shape === 'triangle' ? 'corner' : t.shape;
  const cells = kind === 'bar' ? 3 : (kind === 'long' || kind === 'oval' || kind === 'corner') ? 2 : 1;
  const w = HALL.tile * (kind === 'corner' || rot % 2 === 0 ? cells : 1);
  const h = HALL.tile * (kind === 'corner' || rot % 2 === 1 ? cells : 1);
  const num = (v) => (typeof v === 'number' && Number.isFinite(v) ? v : 0.1);
  const left = Math.max(0, Math.min(HALL.canvasW - w, num(t.x) * (HALL.basisW - w)));
  const top = Math.max(0, Math.min(HALL.canvasH - h, num(t.y) * (HALL.basisH - h)));
  return { rot, kind, w, h, left, top };
}

/// Стена зала (коллекция hallWalls) — ломаная по углам на площадке, как её
/// нарисовал администратор в редакторе зала на кассе (lib/models/hall_wall.dart).
/// Точки — плоский список [x0, y0, x1, y1, …].
const HALL_WALL = 14;
function parseHallWall(doc) {
  const v = doc.data() || {};
  const raw = Array.isArray(v.points) ? v.points : [];
  const pts = [];
  for (let i = 0; i + 1 < raw.length && pts.length < 200; i += 2) {
    const x = raw[i], y = raw[i + 1];
    if (typeof x !== 'number' || typeof y !== 'number' || !Number.isFinite(x) || !Number.isFinite(y)) continue;
    pts.push([Math.max(0, Math.min(HALL.canvasW, x)), Math.max(0, Math.min(HALL.canvasH, y))]);
  }
  return { zone: String(v.zone || '').trim(), pts, closed: v.closed === true && pts.length >= 3 };
}

/// Подпись на схеме (коллекция hallLabels): «Вход», «Кухня», заметка —
/// центр подписи на площадке, как рисует касса (lib/models/hall_label.dart).
const HALL_LABEL_SIZE = 18;
function parseHallLabel(doc) {
  const v = doc.data() || {};
  const num = (x) => (typeof x === 'number' && Number.isFinite(x) ? x : 0);
  return {
    zone: String(v.zone || '').trim(),
    text: String(v.text || '').trim().replace(/\s+/g, ' ').slice(0, 40),
    x: Math.max(0, Math.min(HALL.canvasW, num(v.x))),
    y: Math.max(0, Math.min(HALL.canvasH, num(v.y))),
    // Дверь или лестница: рисунок, а подпись — только своя («2 этаж»).
    fix: hallFixtureOf(v),
  };
}

/// Рамка подписи для hallContentRect: заглавные с разрядкой ~0.86 кегля на знак.
function hallLabelGeom(l) {
  if (l.fix) {
    const b = hallFixtureBox(l.fix), text = hallFixtureCaption(l), c = captionOf(l.fix), w = text.length * HALL_LABEL_SIZE * 0.6;
    const x0 = text ? c.dx - (c.anchor === 'start' ? 0 : c.anchor === 'end' ? w : w / 2) : 0;
    const left = Math.min(b.l, x0), right = text ? Math.max(b.r, x0 + w) : b.r, bottom = text ? Math.max(b.b, c.dy + 12) : b.b;
    return { left: l.x + left, top: l.y + b.t, w: right - left, h: bottom - b.t };
  }
  const w = l.text.length * HALL_LABEL_SIZE * 0.86, h = HALL_LABEL_SIZE * 1.2;
  return { left: l.x - w / 2, top: l.y - h / 2, w, h };
}

const hallFixtureCaption = (l) => (l.text === FIX_TITLES[l.fix.kind] ? '' : l.text);

/// Рамка стены — как плитка стола для hallContentRect: стены тоже в кадре.
function hallWallGeom(w) {
  const xs = w.pts.map((p) => p[0]), ys = w.pts.map((p) => p[1]);
  const l = Math.min(...xs) - HALL_WALL / 2, t = Math.min(...ys) - HALL_WALL / 2;
  return { left: l, top: t, w: Math.max(...xs) + HALL_WALL / 2 - l, h: Math.max(...ys) + HALL_WALL / 2 - t };
}

/// Пол и стены, как рисует касса (hall_floor.dart, HallWallsPainter):
/// камень внутри стен, стены с латунной нитью. Стен нет — пол вокруг столов.
function hallWallsSvg(walls, area, labels, spots) {
  const r = (v) => Math.round(v * 10) / 10;
  const d = (pts, closed) => 'M' + pts.map(([x, y]) => `${r(x)} ${r(y)}`).join(' L') + (closed ? ' Z' : '');
  const ways = hallDoorLines(labels);
  const rooms = hallRoomContours(walls, spots, ways);
  const patches = hallPatches(rooms, spots);
  // Скруглённая площадка — по часовой стрелке, как и контуры: слитые места не «вырезаются».
  const pad = (x, y, dx, dy, q) => `M${r(x + q)} ${r(y)}h${r(dx - q * 2)}a${q} ${q} 0 0 1 ${q} ${q}v${r(dy - q * 2)}a${q} ${q} 0 0 1 ${-q} ${q}h${r(q * 2 - dx)}a${q} ${q} 0 0 1 ${-q} ${-q}v${r(q * 2 - dy)}a${q} ${q} 0 0 1 ${q} ${-q}z`;
  const pads = patches.map((p) => pad(p.l, p.t, p.r - p.l, p.b - p.t, 30)).join('');
  const floor = rooms.map((p) => d(p, true)).join('') + pads;
  const rim = hallRim(rooms, walls, ways).map((x) => d(x.pts, x.closed)).join('') + pads;
  const xy = rooms.flat().concat(patches.flatMap((p) => [[p.l, p.t], [p.r, p.b]])), xs = xy.map((p) => p[0]), ys = xy.map((p) => p[1]);
  const box = xy.length ? { l: Math.min(...xs), t: Math.min(...ys), w: Math.max(...xs) - Math.min(...xs), h: Math.max(...ys) - Math.min(...ys) } : { l: area.l, t: area.t, w: area.w, h: area.h };
  const fix = (kind) => labels.filter((x) => x.fix && x.fix.kind === kind).map((x) => hallFixtureSvg(x.fix, x.x, x.y)).join('');
  const line = (cls) => `<path class="${cls}" d="${walls.map((x) => d(x.pts, x.closed)).join('')}"/>`;
  return `<svg class="hall-walls" viewBox="${r(area.l)} ${r(area.t)} ${r(area.w)} ${r(area.h)}" aria-hidden="true">
    ${hallDefsSvg(box, state.venue?.hallFloor)}${hallFloorSvg(floor, rim, state.venue?.hallFloor)}
    ${fix('stairs')}${walls.length ? `<g class="hw">${line('hw-edge')}${line('hw-body')}${line('hw-brass')}</g>` : ''}${fix('door')}
    ${labels.map((x) => (x.fix ? ((c) => ({ text: hallFixtureCaption(x), x: x.x + c.dx, y: x.y + c.dy, anchor: c.anchor }))(captionOf(x.fix)) : x)).filter((x) => x.text).map((x) => `<text class="hw-label" x="${r(x.x)}" y="${r(x.y)}" text-anchor="${x.anchor || 'middle'}"
        dominant-baseline="central">${esc(x.text)}</text>`).join('')}
  </svg>`;
}

/// Часть площадки со столами (и стенами) и полями вокруг — не меньше
/// 3.2×2.4 плитки, чтобы два-три стола не раздувались на весь экран.
function hallContentRect(geoms) {
  let l = Infinity, t = Infinity, r = -Infinity, b = -Infinity;
  geoms.forEach((g) => {
    l = Math.min(l, g.left); t = Math.min(t, g.top);
    r = Math.max(r, g.left + g.w); b = Math.max(b, g.top + g.h);
  });
  l -= HALL.margin; t -= HALL.margin; r += HALL.margin; b += HALL.margin;
  const gx = Math.max(0, HALL.tile * 3.2 - (r - l)) / 2;
  const gy = Math.max(0, HALL.tile * 2.4 - (b - t)) / 2;
  l -= gx; r += gx; t -= gy; b += gy;
  // Сдвигаем внутрь площадки, сохраняя размер.
  if (l < 0) { r -= l; l = 0; }
  if (t < 0) { b -= t; t = 0; }
  if (r > HALL.canvasW) { l -= r - HALL.canvasW; r = HALL.canvasW; }
  if (b > HALL.canvasH) { t -= b - HALL.canvasH; b = HALL.canvasH; }
  l = Math.max(0, l); t = Math.max(0, t);
  return { l, t, w: r - l, h: b - t };
}
//
// Схема столов с кассы в реальном времени. Сесть за стол отсюда нельзя —
// только по коду на самом столе, чтобы счёт не занимали удалённо.

/// Стол, выбранный для брони. Живёт между экранами: гость уходит на карту
/// и возвращается в форму брони, где выбор должен сохраниться.
let pickedTable = null;

function screenHall(pickMode) {
  screenEl().innerHTML = `
    <h1>${pickMode ? 'Выберите стол' : 'Карта зала'}</h1>
    <p class="muted small">${pickMode
      ? 'Бледные столы на это время заняты или малы для вашей компании.'
      : 'Занятость столов обновляется в реальном времени.'}</p>
    <div class="chips" id="hallZones"></div>
    <div class="hall" id="hall"><div class="spinner"></div></div>
    <div class="legend">${pickMode
      ? '<span><i class="lg-free"></i> свободен</span><span><i class="lg-risky"></i> впритык</span><span><i class="lg-off"></i> занят</span>'
      : '<span><i class="lg-free"></i> свободен</span><span><i class="lg-busy"></i> занят</span>'}
    </div>
    <div style="height:16px"></div>
    <a class="btn btn-ghost" href="${pickMode ? '#/booking' : '#/table'}">${pickMode ? 'Отмена' : 'Назад'}</a>`;

  // Занятость по броням на выбранное время — только в режиме выбора.
  let busyByBooking = new Set();
  const when = pickMode ? bookingStart() : null;
  const durMs = (bookingDraft.duration || 90) * 60 * 1000;

  let tablesLoaded = false;
  // Зона зала (терраса, VIP…): у каждой зоны своя схема, как на кассе.
  let hallZone = null;
  // Стены и подписи всех зон (hallWalls, hallLabels).
  let walls = [];
  let labels = [];
  // Окно схемы: двигать, приближать, закрепить (hall-view.js).
  let view = null;
  const note = (box, text) => {
    if (view) { view.stop(); view = null; }
    box.innerHTML = `<p class="muted small" style="padding:20px">${text}</p>`;
  };

  const draw = (allTables) => {
    const box = $('hall');
    if (!box) return;
    // Зеркало броней иногда приходит раньше самих столов: без этой
    // проверки карта на мгновение писала «не настроена» и мигала.
    if (!tablesLoaded) return;
    const zones = [];
    allTables.forEach((t) => {
      const z = String(t.zone || '').trim();
      if (z && !zones.includes(z)) zones.push(z);
    });
    if (zones.length && allTables.some((t) => !String(t.zone || '').trim())) zones.push('');
    if (zones.length && !zones.includes(hallZone)) hallZone = zones[0];
    const zonesEl = $('hallZones');
    if (zonesEl) {
      zonesEl.innerHTML = zones.map((z) => `
        <button class="chip ${z === hallZone ? 'on' : ''}" data-zone="${esc(z)}">${esc(z || 'Без зоны')}</button>`).join('');
      zonesEl.querySelectorAll('[data-zone]').forEach((el) => {
        el.onclick = () => { hallZone = el.dataset.zone; draw(allTables); };
      });
    }
    const tables = zones.length
      ? allTables.filter((t) => String(t.zone || '').trim() === hallZone)
      : allTables;
    if (!tables.length) {
      note(box, 'Карта зала пока не настроена.');
      return;
    }
    // Показываем часть площадки со столами, как касса (hallContentRect):
    // площадка больше прежней, и целиком столы на ней были бы мелкими.
    const geoms = new Map(tables.map((t) => [t.id, hallTileGeom(t)]));
    const zoneWalls = walls.filter((w) => w.zone === (zones.length ? hallZone : ''));
    const zoneLabels = labels.filter((l) => l.zone === (zones.length ? hallZone : ''));
    const area = hallContentRect([...geoms.values(), ...zoneWalls.map(hallWallGeom), ...zoneLabels.map(hallLabelGeom)]);
    if (!view) {
      view = mountHallView(box, {
        icons: { plus: ic('zoomIn'), minus: ic('zoomOut'), fit: ic('fit'), lock: ic('lockShut'), unlock: ic('lockOpen') },
        label: tr,
        onLock: (on) => toast(on ? 'Схема закреплена: не двигается, столы нажимаются как обычно' : 'Схема откреплена: её снова можно двигать и приближать'),
      });
      const opened = view;
      sub(() => opened.stop());
    }
    const px = (v) => `${Math.round(v * 10) / 10}px`;
    view.field.innerHTML = hallWallsSvg(zoneWalls, area, zoneLabels, [...geoms.values()]) + tables.map((t) => {
      // Карта зала показывает, кто сидит сейчас. Выбор стола для брони —
      // про будущее: важно, дотянется ли текущий сеанс до брони (busyUntil)
      // и нет ли на это время чужой брони.
      const st = pickMode && when
          ? tableStateFor(t, when, new Date(when.getTime() + durMs),
              busyByBooking, bookingGuests())
          : ((t.activeSessionIds || []).length > 0 || t.status === 'occupied')
              ? 'busy' : 'free';
      const tooSmall = st === 'small';
      const bookedNow = busyByBooking.has(t.id);
      const cls = st === 'small' ? 'small'
          : st === 'busy' ? 'busy'
          : st === 'risky' ? 'risky' : 'free';
      // «Впритык» выбрать можно — это решение гостя, но он должен знать.
      const canPick = pickMode && (cls === 'free' || cls === 'risky');
      const g = geoms.get(t.id);
      const { rot, kind } = g;
      const top = hallLabelRect(kind, rot, hallTopRect(kind, rot, g.w, g.h));
      const seats = Number(t.seats) || 0;
      const chosen = pickedTable && pickedTable.id === t.id;
      const says = pickMode && cls === 'small' ? 'мало мест' : cls === 'busy' ? 'занят' : cls === 'risky' ? 'впритык'
        : `${seats} ${plural(seats, 'место', 'места', 'мест')}`;
      const short = hallShortName(t.name);
      // Нажатие по недоступному столу объясняет, почему он недоступен:
      // молчащая плитка выглядит как сломанная кнопка.
      const why = tooSmall
        ? `Стол на ${Number(t.seats) || 0} ${plural(Number(t.seats) || 0, 'место', 'места', 'мест')} — для ${bookingGuests()} ${plural(bookingGuests(), 'гостя', 'гостей', 'гостей')} мало`
        : bookedNow
          ? 'Этот стол уже забронирован на выбранное время'
          : 'Стол занят до этого времени — выберите другое время или стол';
      return `
        <div class="ht ${cls}${pickMode ? ' picking' : ''}${canPick ? ' pick' : ''}${chosen ? ' chosen' : ''}${kind === 'corner' ? ` ht-corner r${rot}` : ''}"
             ${canPick
               ? `role="button" tabindex="0" data-pick="${esc(t.id)}" data-name="${esc(t.name || '')}"
                  ${cls === 'risky' ? 'data-risky="1"' : ''}`
               : (pickMode ? `data-why="${esc(why)}"` : '')}
             aria-label="${esc(t.name || '')}, ${esc(says)}"
             style="left:${px(g.left - area.l)};top:${px(g.top - area.t)};width:${g.w}px;height:${g.h}px">
          ${hallTableSvg(g, seats)}
          <span class="ht-label${kind === 'bar' && rot % 2 === 0 ? ' flat' : kind === 'bar' ? ' slim' : ''}" style="left:${top.x}px;top:${top.y}px;width:${top.w}px;height:${top.h}px">
            <b class="${short.length > 4 ? 'long' : ''}">${esc(short)}</b><small>${esc(says)}</small></span>
        </div>`;
    }).join('');

    view.setArea(area, `${state.tenantId}/${zones.length ? hallZone : ''}`);

    box.querySelectorAll('[data-pick]').forEach((el) => {
      el.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); el.onclick(); } };
      el.onclick = () => {
        pickedTable = { id: el.dataset.pick, name: el.dataset.name };
        toast(el.dataset.risky
          ? `${el.dataset.name}: освободится незадолго до брони — гости могут остаться`
          : `Выбран ${el.dataset.name}`);
        location.hash = '#/booking';
      };
    });
    box.querySelectorAll('[data-why]').forEach((el) => {
      el.onclick = () => toast(el.dataset.why);
    });
  };

  let tables = [];
  sub(onSnapshot(collection(state.root, 'tables'), (snap) => {
    tablesLoaded = true;
    tables = snap.docs.filter((d) => d.id !== TAKEAWAY_ID).map((d) => ({ id: d.id, ...d.data() }))
      .sort((a, b) => String(a.name).localeCompare(String(b.name), 'ru', { numeric: true }));
    draw(tables);
  }, () => {
    const box = $('hall');
    if (box) note(box, 'Не удалось загрузить карту зала.');
  }));

  // Стены зала — как нарисовал администратор. Нет доступа (старые правила)
  // — схема просто без стен.
  sub(onSnapshot(collection(state.root, 'hallWalls'), (snap) => {
    walls = snap.docs.map(parseHallWall).filter((w) => w.pts.length >= 2).slice(0, 400);
    draw(tables);
  }, () => {}));
  sub(onSnapshot(collection(state.root, 'hallLabels'), (snap) => {
    labels = snap.docs.map(parseHallLabel).filter((l) => l.text).slice(0, 300);
    draw(tables);
  }, () => {}));

  // Обезличенное зеркало броней: стол и интервал, без имён и телефонов.
  // Самих броней гостю читать нельзя — там чужие контакты.
  if (pickMode && when) {
    const from = new Date(when.getTime() - 6 * 60 * 60 * 1000);
    const to = new Date(when.getTime() + 6 * 60 * 60 * 1000);
    const end = new Date(when.getTime() + durMs);
    sub(onSnapshot(
      query(collection(state.root, 'reservationSlots'),
        where('startTime', '>=', Timestamp.fromDate(from)),
        where('startTime', '<', Timestamp.fromDate(to))),
      (snap) => {
        busyByBooking = new Set();
        snap.docs.forEach((d) => {
          const v = d.data();
          if (v.active === false) return;
          const s = toDate(v.startTime);
          const e = toDate(v.endTime);
          if (!s || !e) return;
          // Пересекается с нашим интервалом — стол занят.
          if (s < end && e > when && v.tableId) busyByBooking.add(v.tableId);
        });
        draw(tables);
      }, () => {}));
  }
}

/// Что гость выбрал в форме брони — время и число гостей. Форма живёт на
/// другом экране, поэтому значения запоминаются при уходе на карту.
let bookingDraft = { date: '', time: '', guests: 2, duration: 90 };

function bookingStart() {
  if (!bookingDraft.date || !bookingDraft.time) return null;
  const d = new Date(`${bookingDraft.date}T${bookingDraft.time}:00`);
  if (isNaN(d)) return null;
  // Время после полуночи относится к ночи выбранного дня: заведение
  // 16:00–02:00, четверг, 00:30 — это 00:30 пятницы, а не утро четверга.
  const win = workingWindow(dayFromDraft());
  if (win && d < win.open) return new Date(d.getTime() + 24 * 60 * 60 * 1000);
  return d;
}
function bookingGuests() { return Number(bookingDraft.guests) || 2; }
