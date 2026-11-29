// Личный кабинет владельца заведения и панель платформы ZalPOS.
// Без сборки: ES-модули прямо в браузере. Вход и данные — на своём сервере
// платформы или (пока не переключены) в Firebase: решает сервер (/db/status),
// библиотеки Firebase тогда загружаются с CDN, конфиг — с хостинга
// (/__/firebase/init.json).

// Вход — Firebase Authentication или свой вход платформы (zal-auth.js).
import {
  initAuth, isOwnAuth, actionFromUrl, applyActionCode, confirmPasswordReset,
  onAuthStateChanged, signOut, sendEmailVerification,
  signInWithEmailAndPassword, createUserWithEmailAndPassword,
  sendSignInLinkToEmail, isSignInWithEmailLink, signInWithEmailLink,
  reauthenticateWithCredential, EmailAuthProvider, sendPasswordResetEmail,
  updatePassword, signInWithCustomToken,
} from './zal-auth.js';
// Данные — Firestore или свой сервер платформы (zal-db.js решает по серверу).
import {
  dataBackend, openDb, doc, getDoc, getDocs, setDoc, addDoc, updateDoc, deleteDoc, onSnapshot,
  collection, query, where, orderBy, limit, Timestamp, deleteField, writeBatch, increment,
} from './zal-db.js';
import { savingsEstimate, planTableRows } from './savings.js';
import { buildAccountingSheets, buildXlsx } from './accounting-export.js';
import { menuAbc, abcSummary } from './menu-abc.js';
import { dayKey, weekStart, weekDays, parseShift, planVsFact, weekTotals } from './staff-schedule.js';
import { A4_MM, buildImagePdf, renderTentPage, tableTentUrl, tentTables } from './table-tents.js';
import { STOCK_ZONES, zoneBalances, hasZones, planTransfer, zoneLabel } from './stock-zones.js';

// saas-gateway — сервер платформы (saas-gateway/README.md), живёт на том же
// домене, что и pii-gateway, по пути /saas/.
const SAAS_GATEWAY_URL = 'https://pii.zalpos.ru/saas';
// pii-gateway — первичная запись персональных данных в РФ.
const PII_GATEWAY_URL = 'https://pii.zalpos.ru/';

/** Email владельца и отметки о согласиях сначала пишутся в базу в РФ
 *  (ч. 5 ст. 18 152-ФЗ) и только потом в Firebase Auth. Не записалось —
 *  регистрацию не продолжаем. */
async function recordOwnerInRussia(email) {
  let res;
  try {
    res = await netFetch(PII_GATEWAY_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ kind: 'owner', email, offer: true, pdConsent: true, edition: LEGAL_EDITION }),
    });
  } catch (_) {
    throw new Error('Сервер регистрации недоступен — проверьте интернет и попробуйте ещё раз');
  }
  if (!res.ok) {
    let msg = '';
    try { msg = (await res.json()).error || ''; } catch (_) {}
    throw new Error(msg || `Сервер регистрации ответил ${res.status} — попробуйте через минуту`);
  }
}

/** Справочник заведения в РФ (pii-gateway, vault.js) токеном владельца или
 *  администратора. Имён сотрудников в Firestore нет — только id; сами
 *  имена лежат здесь (так у всех заведений платформы). */
async function piiCall(body) {
  const idToken = await state.auth.currentUser?.getIdToken();
  let res;
  try {
    res = await netFetch(PII_GATEWAY_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...(idToken ? { Authorization: `Bearer ${idToken}` } : {}) },
      body: JSON.stringify(body),
    });
  } catch (_) {
    throw new Error('Сервер данных в РФ недоступен — проверьте интернет и попробуйте ещё раз');
  }
  const json = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(json.error || `Сервер данных в РФ ответил ${res.status}`);
  return json;
}

/** После первого входа — привязать запись в РФ к аккаунту (не критично). */
async function linkOwnerInRussia(user) {
  try {
    const token = await user.getIdToken();
    await netFetch(PII_GATEWAY_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
      body: JSON.stringify({ kind: 'owner_link' }),
    });
  } catch (_) { /* привяжется при следующем входе */ }
}

// Прежние названия платформы. Их сохраняла форма «Брендинг» по умолчанию,
// поэтому в базе они означают «название не задано», а не имя заведения.
const LEGACY_PLATFORM_NAMES = ['Hookah POS', 'Hoocah POS', 'HookahPOS'];

// Платформа переехала с hookahpos.su на zalpos.ru. Старый адрес ведёт на
// новый — но только когда новый уже открывается (домен подключён к
// хостингу и выпущен сертификат), иначе консоль осталась бы недоступной.
if (/(^|\.)hookahpos\.su$/.test(location.hostname)) {
  fetch('https://zalpos.ru/', { method: 'HEAD', mode: 'no-cors', cache: 'no-store' })
    .then(() => location.replace(`https://zalpos.ru${location.pathname}${location.search}${location.hash}`))
    .catch(() => {});
}

/** Хэш PIN сотрудника — как PinHash в кассе (lib/utils/pin_hash.dart) и
 *  pinHashFor на сервере: PBKDF2-SHA256, 20 000 итераций, соль — заведение.
 *  Открытым текстом PIN в базу не пишем. */
async function hashEmployeePin(pin, tenantId) {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey('raw', enc.encode(pin), 'PBKDF2', false, ['deriveBits']);
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', hash: 'SHA-256', salt: enc.encode(`zalpos-pin:${tenantId}`), iterations: 20000 }, key, 256);
  return [...new Uint8Array(bits)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

// ---------- Telegram-бот заведения ----------
// Статус бота — один запрос на заведение, а не на каждую перерисовку.
const tgStatusCache = new Map();

function telegramBoxHtml(st) {
  if (!st) return '<div class="small muted">Проверяем…</div>';
  if (st.error) return `<div class="small" style="color:var(--danger)">${esc(st.error)}</div>`;
  const chain = st.chain;
  if (!st.configured) {
    return `
      <p class="small muted">Свой бот заведения: заказы с собой и доставки — в рабочую группу с кнопками статусов,
      владельцу — выручка, касса, средний чек, посадка, смена, брони, склад, неделя и топ продаж по кнопкам,
      начало и конец смен, отмены позиций, закрытие без оплаты и итоги каждое утро. Имена, телефоны и адреса
      гостей в Telegram не уходят. Управлять ботом смогут только те, чей Telegram ID вы впишете после подключения.</p>
      ${chain ? `<p class="small" style="margin:0 0 8px">Сеть «${esc(chain.name)}»: бот один на все точки (${chain.points.length}) —
      подключите его здесь, и он сразу покажет каждую точку и сводку по сети.</p>` : ''}
      <ol class="small muted" style="padding-left:18px;margin:8px 0">
        <li>В Telegram откройте <b>@BotFather</b> → <b>/newbot</b>, придумайте имя и адрес бота.</li>
        <li>Скопируйте токен (вида <code>123456:ABC…</code>) и вставьте сюда.</li>
      </ol>
      <label class="field"><span>Токен бота</span>
        <input id="f-tg-token" type="password" autocomplete="off" placeholder="123456789:AA…"></label>
      <button class="btn btn-primary" id="f-tg-setup">Подключить бота</button>
      <div id="f-tg-msg" class="small" style="margin-top:8px"></div>`;
  }
  const n = st.notify || {};
  const cb = (key, label) => `<label class="field-checkbox" style="display:flex;gap:8px;align-items:center;margin:4px 0">
    <input type="checkbox" class="f-tg-notify" data-key="${key}" style="width:auto" ${n[key] === false ? '' : 'checked'}> <span class="small">${label}</span></label>`;
  const allowed = st.allowed || [];
  const hasOwner = allowed.some((a) => a.role === 'owner');
  const ROLE = { owner: 'владелец или управляющий', staff: 'сотрудник — только кнопки заказов' };
  return `
    <div class="small">Бот: <b>@${esc(st.username)}</b> · токен хранится зашифрованным</div>
    ${chain ? `<div class="small" style="margin-top:8px;padding:8px 10px;border:1px solid var(--border);border-radius:10px">
      Бот сети «${esc(chain.name)}» — показывает все точки: ${esc(chain.points.join(', '))}.
      В Telegram кнопка «📍» сверху переключает точку или «Все точки» (сводка по сети).
      <span class="muted">Подключён в точке «${esc(chain.home)}»; список доступа и уведомления — общие для всей сети.</span>
      ${(chain.separate || []).length ? `<br><span class="muted">Пока со своим ботом: ${esc(chain.separate.join(', '))} — перевести на бот сети
      можно в кабинете этой точки (Настройки → Telegram-бот).</span>` : ''}</div>` : ''}
    ${st.chainBot ? `<div class="small" style="margin-top:8px;padding:8px 10px;border:1px solid var(--primary);background:var(--accent-soft);border-radius:10px">
      У сети «${esc(st.chainBot.name)}» есть общий бот <b>@${esc(st.chainBot.username)}</b> (подключён в точке «${esc(st.chainBot.home)}»):
      все точки в одном боте, переключение кнопкой «📍». Этот бот работает только для этой точки.
      <div style="margin-top:6px"><button class="btn btn-primary" id="f-tg-join" style="width:auto">Перейти на бот сети</button></div></div>` : ''}

    <div style="font-weight:600;margin:14px 0 4px">Кто управляет ботом</div>
    <p class="small muted" style="margin:0 0 8px">Отчёты, уведомления, подключение чатов и кнопки заказов — только для этих
      Telegram ID. Остальным бот ответит «Нет доступа», даже в рабочей группе. Свой ID узнаете, написав боту
      <b>/id</b> в Telegram.</p>
    ${allowed.length ? `<div style="margin-bottom:8px">${allowed.map((a, i) => `
      <div class="row" style="justify-content:space-between;gap:8px;padding:6px 0;border-bottom:1px solid var(--border)">
        <span class="small"><b>${esc(a.name || 'Без подписи')}</b> · ID ${esc(String(a.id))}<br><span class="muted">${ROLE[a.role] || ROLE.owner}</span></span>
        <button class="btn-link f-tg-del" data-i="${i}" style="color:var(--danger)">Убрать</button>
      </div>`).join('')}</div>` : '<p class="small" style="color:var(--danger);margin:0 0 8px">Список пуст — сначала впишите свой Telegram ID.</p>'}
    <div class="row" style="flex-wrap:wrap;gap:8px;align-items:flex-end">
      <label class="field" style="flex:1 1 150px;min-width:0;margin:0"><span>Telegram ID</span>
        <input id="f-tg-uid" inputmode="numeric" autocomplete="off" maxlength="15" placeholder="123456789"></label>
      <label class="field" style="flex:2 1 190px;min-width:0;margin:0"><span>Подпись (без ФИО)</span>
        <input id="f-tg-uname" maxlength="40" placeholder="курьер 1"></label>
      <label class="field" style="flex:1 1 230px;min-width:0;margin:0"><span>Права</span>
        <select id="f-tg-urole">
          <option value="owner">Владелец / управляющий</option>
          <option value="staff">Сотрудник</option>
        </select></label>
      <button class="btn btn-ghost" id="f-tg-add" style="width:auto;flex:0 0 auto">Добавить</button>
    </div>
    <p class="small muted" style="margin:6px 0 0">Владелец и управляющий получают отчёты и уведомления: им достаточно открыть
      <b>@${esc(st.username)}</b> в Telegram и нажать «Запустить». Сотрудник — только нажимает кнопки заказов
      в рабочей группе.</p>

    <div class="small" style="margin-top:14px">Владелец: ${st.owners.length ? esc(st.owners.join(', ')) : '<span class="muted">не подключён</span>'}</div>
    <button class="btn btn-ghost" id="f-tg-owner" style="margin-top:6px" ${hasOwner ? '' : 'disabled'}>Подключить мой Telegram</button>
    <div class="small" style="margin-top:10px">${chain ? 'Рабочая группа этой точки' : 'Рабочая группа'}: ${st.staffChat
      ? `${esc(st.staffChat)}${st.staffChatShared ? ` <span class="muted">— общая: группа точки «${esc(chain ? chain.home : '')}»</span>` : ''}`
      : '<span class="muted">не подключена</span>'}</div>
    <button class="btn btn-ghost" id="f-tg-staff" style="margin-top:6px" ${hasOwner ? '' : 'disabled'}>${st.staffChatShared
      ? 'Подключить группу этой точки' : st.staffChat ? 'Сменить группу' : chain ? 'Подключить группу этой точки' : 'Подключить группу сотрудников'}</button>
    ${hasOwner ? '' : '<div class="small muted" style="margin-top:6px">Кнопки подключения заработают, когда в списке будет хотя бы один владелец или управляющий.</div>'}
    <div class="small muted" style="margin:10px 0 4px">Что присылать</div>
    ${cb('delivery', 'Заказы с собой и доставки — в группу, с кнопками')}
    ${cb('shifts', 'Начало и конец смен — владельцу')}
    ${cb('alerts', 'Отмены, закрытие без оплаты, возвраты, скидки от 20% — владельцу')}
    ${cb('summary', chain ? 'Итоги: точки — сразу после её Z-отчёта, по сети — в 10:00, владельцу' : 'Итоги смены — сразу после Z-отчёта (не закрыли смену — в 10:00), владельцу')}
    ${cb('stations', 'Группа с темами: новые позиции заказов — в «Кухню», «Бар» и «Кальяны»')}
    ${cb('groupCash', 'Группа с темами: итоги дня — и в «Касса и отчёты»')}
    <p class="small muted" style="margin:4px 0 0">Включите в настройках группы Telegram «Темы» — бот сам создаст разделы: кухня, бар, кальяны, доставки, самовывоз, касса — и разложит сообщения по ним.</p>
    <button class="btn btn-ghost" id="f-tg-unlink" style="margin-top:8px;color:var(--danger)">Отключить бота</button>
    <div id="f-tg-msg" class="small" style="margin-top:8px"></div>`;
}

// ---------- Бот заведения в MAX (saas-gateway/max-bot.js) ----------
// Тот же бот, что в Telegram: отчёты, сигналы, итоги смены, заказы с
// кнопками в группе сотрудников. Можно подключить оба мессенджера.
const maxStatusCache = new Map();
const maxCmdCache = new Map(); // tenantId → «/start код» для группы

function maxBoxHtml(st, tenantId) {
  if (!st) return '<div class="small muted">Проверяем…</div>';
  if (st.error) return `<div class="small" style="color:var(--danger)">${esc(st.error)}</div>`;
  const chain = st.chain;
  if (!st.configured) {
    return `
      <p class="small muted" style="margin-top:0">Бот вашего заведения в мессенджере MAX — всё то же, что умеет Telegram-бот:
      выручка и отчёты кнопками, итоги смены сразу после Z-отчёта, начало и конец смен, отмены и возвраты,
      заказы с собой и доставки в группу сотрудников с кнопками статусов. Серверы MAX — в России.
      Имена, телефоны и адреса гостей бот не отправляет.</p>
      ${chain ? `<p class="small" style="margin:0 0 8px">Сеть «${esc(chain.name)}»: бот один на все точки (${chain.points.length}).</p>` : ''}
      <ol class="max-steps small">
        <li>Откройте <b>business.max.ru</b> и войдите по номеру телефона. Подтвердите организацию
          (ИП, ООО или самозанятый) — через Госуслуги или банк.</li>
        <li>В разделе <b>Чат-боты</b> создайте бота: название и описание. MAX проверяет бота — обычно до суток.</li>
        <li>Там же откройте <b>Интеграция</b> → <b>Получить токен</b>, скопируйте его и вставьте ниже.</li>
      </ol>
      <label class="field"><span>Токен бота MAX</span>
        <input id="f-max-token" type="password" autocomplete="off" placeholder="Вставьте токен целиком"></label>
      <button class="btn btn-primary" id="f-max-setup">Подключить бота</button>
      <div id="f-max-msg" class="small" style="margin-top:8px"></div>`;
  }
  const n = st.notify || {};
  const cb = (key, label) => `<label class="field-checkbox" style="display:flex;gap:8px;align-items:center;margin:4px 0">
    <input type="checkbox" class="f-max-notify" data-key="${key}" style="width:auto" ${n[key] === false ? '' : 'checked'}> <span class="small">${label}</span></label>`;
  const allowed = st.allowed || [];
  const hasOwner = allowed.some((a) => a.role === 'owner');
  const ROLE = { owner: 'владелец или управляющий', staff: 'сотрудник — только кнопки заказов' };
  const cmd = maxCmdCache.get(tenantId);
  const step = (no, done, title, body) => `<div class="max-step${done ? ' done' : ''}">
    <div class="max-step-no">${done ? '✓' : no}</div><div class="max-step-body"><div class="max-step-title">${title}</div>${body}</div></div>`;
  return `
    <div class="small">Бот: <b>${esc(st.username)}</b> · токен хранится зашифрованным</div>
    ${chain ? `<div class="small muted" style="margin-top:6px">Бот сети «${esc(chain.name)}»: ${esc(chain.points.join(', '))}. Точку переключает кнопка «📍».</div>` : ''}
    ${st.chainBot ? `<div class="small" style="margin-top:8px;padding:8px 10px;border:1px solid var(--primary);background:var(--accent-soft);border-radius:10px">
      У сети есть общий бот <b>${esc(st.chainBot.username)}</b> (точка «${esc(st.chainBot.home)}»).
      <div style="margin-top:6px"><button class="btn btn-primary" id="f-max-join" style="width:auto">Перейти на бот сети</button></div></div>` : ''}

    ${step(1, hasOwner, 'Впишите свой MAX ID', `
      <p class="small muted" style="margin:2px 0 8px">Найдите бота в MAX, нажмите «Начать» — бот пришлёт ваш MAX ID (число).
        Управлять ботом смогут только люди из этого списка.</p>
      ${allowed.length ? `<div style="margin-bottom:8px">${allowed.map((a, i) => `
        <div class="row" style="justify-content:space-between;gap:8px;padding:6px 0;border-bottom:1px solid var(--border)">
          <span class="small"><b>${esc(a.name || 'Без подписи')}</b> · ID ${esc(String(a.id))}<br><span class="muted">${ROLE[a.role] || ROLE.owner}</span></span>
          <button class="btn-link f-max-del" data-i="${i}" style="color:var(--danger)">Убрать</button>
        </div>`).join('')}</div>` : ''}
      <div class="row" style="flex-wrap:wrap;gap:8px;align-items:flex-end">
        <label class="field" style="flex:1 1 150px;min-width:0;margin:0"><span>MAX ID</span>
          <input id="f-max-uid" inputmode="numeric" autocomplete="off" maxlength="15" placeholder="123456789"></label>
        <label class="field" style="flex:2 1 190px;min-width:0;margin:0"><span>Подпись (без ФИО)</span>
          <input id="f-max-uname" maxlength="40" placeholder="управляющий"></label>
        <label class="field" style="flex:1 1 230px;min-width:0;margin:0"><span>Права</span>
          <select id="f-max-urole"><option value="owner">Владелец / управляющий</option><option value="staff">Сотрудник</option></select></label>
        <button class="btn btn-ghost" id="f-max-add" style="width:auto;flex:0 0 auto">Добавить</button>
      </div>`)}
    ${step(2, st.owners.length > 0, 'Откройте бота и нажмите «Начать»', `
      <p class="small muted" style="margin:2px 0 0">Владелец и управляющий из списка подключаются сами — бот пришлёт меню отчётов.
        ${st.owners.length ? `Подключены: <b>${esc(st.owners.join(', '))}</b>.` : 'Пока никто не подключён.'}</p>`)}
    ${step(3, !!st.staffChat, 'Группа сотрудников — по желанию', `
      <p class="small muted" style="margin:2px 0 8px">${st.staffChat
        ? `Подключена: <b>${esc(st.staffChat)}</b>${st.staffChatShared ? ' (общая группа сети)' : ''}.`
        : 'Сюда придут заказы с собой и доставки с кнопками «Готовится → Готов → Выдан».'}
        Создайте группу в MAX, добавьте бота и сделайте его администратором, затем отправьте в группе код.</p>
      ${cmd ? `<div class="max-cmd"><code id="f-max-cmd">${esc(cmd)}</code><button class="btn btn-ghost" id="f-max-copy" style="width:auto">Скопировать</button></div>
        <div class="small muted" style="margin-top:4px">Код действует 30 минут. Отправить должен человек из списка с правами владельца.</div>`
        : `<button class="btn btn-ghost" id="f-max-staff" ${hasOwner ? '' : 'disabled'}>${st.staffChat ? 'Сменить группу' : 'Получить код для группы'}</button>`}`)}

    <div class="small muted" style="margin:14px 0 4px">Что присылать</div>
    ${cb('delivery', 'Заказы с собой и доставки — в группу, с кнопками')}
    ${cb('shifts', 'Начало и конец смен — владельцу')}
    ${cb('alerts', 'Отмены, закрытие без оплаты, возвраты, скидки от 20% и другие сигналы — владельцу')}
    ${cb('summary', 'Итоги смены — сразу после Z-отчёта (не закрыли смену — в 10:00), владельцу')}
    <button class="btn btn-ghost" id="f-max-unlink" style="margin-top:8px;color:var(--danger)">Отключить бота</button>
    <div id="f-max-msg" class="small" style="margin-top:8px"></div>`;
}

function bindMaxBox(tenantId, redraw) {
  const refresh = async () => {
    try {
      const r = await callSaasGateway('maxStatus', { tenantId });
      maxStatusCache.set(tenantId, r.data);
    } catch (e) {
      maxStatusCache.set(tenantId, { error: e.message || 'Не удалось узнать статус бота' });
    }
    redraw();
  };
  if (!maxStatusCache.has(tenantId)) {
    maxStatusCache.set(tenantId, null);
    refresh();
    return;
  }
  const msg = (t, bad) => { const el = $('f-max-msg'); if (el) { el.textContent = t; el.style.color = bad ? 'var(--danger)' : ''; } };
  const dropOtherPoints = () => {
    if (!(maxStatusCache.get(tenantId) || {}).chain) return;
    for (const k of [...maxStatusCache.keys()]) if (k !== tenantId) maxStatusCache.delete(k);
  };
  if ($('f-max-setup')) $('f-max-setup').onclick = async () => {
    const token = ($('f-max-token').value || '').trim();
    if (!token) return msg('Вставьте токен бота из MAX для бизнеса', true);
    $('f-max-setup').disabled = true;
    msg('Проверяем токен…');
    try {
      await callSaasGateway('maxSetup', { tenantId, token });
      $('f-max-token').value = '';
      maxStatusCache.clear();
      redraw();
    } catch (e) {
      msg(e.message, true);
      $('f-max-setup').disabled = false;
    }
  };
  const saveAccess = async (allowed, done) => {
    try {
      const r = await callSaasGateway('maxAccess', { tenantId, allowed });
      dropOtherPoints();
      const st = maxStatusCache.get(tenantId);
      if (st) { st.allowed = r.data.allowed; st.owners = r.data.owners || []; }
      redraw();
      if (done) msg(done);
    } catch (e) {
      msg(e.message, true);
    }
  };
  if ($('f-max-add')) $('f-max-add').onclick = () => {
    const id = ($('f-max-uid').value || '').replace(/\s+/g, '');
    if (!/^[1-9]\d{0,14}$/.test(id)) return msg('MAX ID — это число. Нажмите «Начать» в боте — он пришлёт его.', true);
    const st = maxStatusCache.get(tenantId) || {};
    const list = (st.allowed || []).filter((a) => String(a.id) !== id);
    list.push({ id, name: ($('f-max-uname').value || '').trim(), role: $('f-max-urole').value });
    saveAccess(list, 'Добавлено. Теперь откройте бота в MAX и нажмите «Начать».');
  };
  document.querySelectorAll('.f-max-del').forEach((el) => {
    el.onclick = async () => {
      const st = maxStatusCache.get(tenantId) || {};
      const a = (st.allowed || [])[Number(el.dataset.i)];
      if (!a || !(await uiConfirm(`Убрать ${a.name || 'ID ' + a.id} из списка? Бот перестанет его слушаться.`))) return;
      saveAccess((st.allowed || []).filter((_, i) => i !== Number(el.dataset.i)), 'Убрано.');
    };
  });
  if ($('f-max-staff')) $('f-max-staff').onclick = async () => {
    $('f-max-staff').disabled = true;
    try {
      const r = await callSaasGateway('maxLinkCode', { tenantId, kind: 'staff' });
      maxCmdCache.set(tenantId, r.data.command);
      redraw();
    } catch (e) {
      msg(e.message, true);
      $('f-max-staff').disabled = false;
    }
  };
  if ($('f-max-copy')) $('f-max-copy').onclick = async () => {
    const t = maxCmdCache.get(tenantId) || '';
    try { await navigator.clipboard.writeText(t); toast('Код скопирован — отправьте его в группе'); } catch (_) { msg(`Скопируйте вручную: ${t}`); }
  };
  document.querySelectorAll('.f-max-notify').forEach((el) => {
    el.onchange = async () => {
      const st = maxStatusCache.get(tenantId) || {};
      const notify = { ...(st.notify || {}) };
      document.querySelectorAll('.f-max-notify').forEach((x) => { notify[x.dataset.key] = x.checked; });
      try {
        await callSaasGateway('maxNotify', { tenantId, notify });
        dropOtherPoints();
        if (st) st.notify = notify;
      } catch (e) {
        el.checked = !el.checked;
        msg(e.message, true);
      }
    };
  });
  if ($('f-max-join')) $('f-max-join').onclick = async () => {
    if (!(await uiConfirm('Перевести точку на бот сети? Бот этой точки отключится, список доступа перенесётся.'))) return;
    try {
      await callSaasGateway('maxJoinChain', { tenantId });
      maxStatusCache.clear();
      redraw();
    } catch (e) {
      msg(e.message, true);
    }
  };
  if ($('f-max-unlink')) $('f-max-unlink').onclick = async () => {
    if (!(await uiConfirm('Отключить бота в MAX? Отчёты, сигналы и кнопки заказов в MAX перестанут работать.'))) return;
    try {
      await callSaasGateway('maxUnlink', { tenantId });
      maxStatusCache.clear();
      maxCmdCache.delete(tenantId);
      redraw();
    } catch (e) {
      msg(e.message, true);
    }
  };
}

// ---------- Открытый API заведения (saas-gateway/open-api.js): ключи владельца
const apiKeysCache = new Map(); // tenantId → { keys } | { error } | null (загружаю)
const apiKeyFresh = new Map(); // tenantId → только что созданный ключ, показываем один раз
const API_BASE = `${SAAS_GATEWAY_URL}/api/v1`;

function isoToText(iso) {
  const d = iso ? new Date(iso) : null;
  if (!d || Number.isNaN(d.getTime())) return '—';
  return `${pad(d.getDate())}.${pad(d.getMonth() + 1)}.${d.getFullYear()} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function apiKeysBoxHtml(tenantId) {
  const st = apiKeysCache.get(tenantId);
  const fresh = apiKeyFresh.get(tenantId);
  const intro = `<p class="small muted" style="margin-top:0">Ключ даёт бухгалтерии, сайту, BI-системе или интегратору
    доступ на чтение к данным этой точки: меню, стоп-листу, чекам, Z-отчётам и складу. Имён, телефонов и адресов гостей
    и сотрудников в ответах нет. Изменить данные по ключу нельзя.</p>`;
  if (st === undefined || st === null) return `${intro}<p class="small muted">Загружаю ключи…</p>`;
  if (st.error) return `${intro}<p class="small" style="color:var(--danger)">${esc(st.error)}</p><button class="btn btn-ghost" id="f-api-retry">Повторить</button>`;
  const active = st.keys.filter((k) => k.status === 'active');
  const revoked = st.keys.filter((k) => k.status !== 'active');
  const row = (k) => `
    <div style="display:flex;flex-wrap:wrap;gap:8px 12px;align-items:center;justify-content:space-between;padding:9px 0;border-bottom:1px solid var(--border)">
      <div style="min-width:0;flex:1 1 220px">
        <div><b>${esc(k.name)}</b> <span class="small muted" style="font-family:var(--mono, monospace)">${esc(k.preview)}</span></div>
        <div class="small muted">Создан ${esc(isoToText(k.createdAt))} · ${k.lastUsedAt ? `последний запрос ${esc(isoToText(k.lastUsedAt))}` : 'запросов ещё не было'}${k.revokedAt ? ` · отозван ${esc(isoToText(k.revokedAt))}` : ''}</div>
      </div>
      ${k.status === 'active' ? `<button class="btn btn-ghost f-api-revoke" data-key="${esc(k.id)}" style="color:var(--danger);flex:none;width:auto;padding-left:18px;padding-right:18px">Отозвать</button>` : ''}
    </div>`;
  return `${intro}
    ${fresh ? `
      <div style="border:1px solid var(--primary);border-radius:10px;padding:12px;margin-bottom:12px">
        <div class="small"><b>Новый ключ — скопируйте его сейчас.</b> Мы храним только его отпечаток и больше его не покажем.</div>
        <div style="font-family:var(--mono, monospace);word-break:break-all;margin:8px 0;user-select:all" id="f-api-fresh">${esc(fresh)}</div>
        <button class="btn btn-primary" id="f-api-copy">Скопировать ключ</button>
        <button class="btn btn-ghost" id="f-api-hide" style="margin-top:8px">Я сохранил ключ</button>
      </div>` : ''}
    ${active.length ? active.map(row).join('') : '<p class="small muted">Ключей пока нет.</p>'}
    ${active.length < 5 ? `
      <label class="field" style="margin-top:12px"><span>Для чего ключ</span>
        <input id="f-api-name" maxlength="60" placeholder="Например: Бухгалтерия, сайт доставки">
      </label>
      <button class="btn btn-ghost" id="f-api-create">Создать ключ</button>` : '<p class="small muted">Активных ключей не больше пяти — отзовите ненужный, чтобы создать новый.</p>'}
    <div id="f-api-msg" class="small" style="margin-top:8px"></div>
    ${revoked.length ? `<details style="margin-top:10px"><summary class="small muted">Отозванные ключи (${revoked.length})</summary>${revoked.map(row).join('')}</details>` : ''}
    <details style="margin-top:12px"><summary class="small"><b>Как подключить</b></summary>
      <div class="small" style="margin-top:8px">Адрес: <code style="word-break:break-all">${esc(API_BASE)}/…</code>, ключ — в заголовке
        <code>Authorization: Bearer zp_…</code>. Ответ — JSON.</div>
      <div class="small" style="margin-top:6px"><code>GET /venue</code> — заведение · <code>GET /menu</code> — категории и позиции ·
        <code>GET /stoplist</code> — что в стоп-листе · <code>GET /stock</code> — остатки склада ·
        <code>GET /sales?from=2026-11-01&amp;to=2026-11-07</code> — закрытые чеки ·
        <code>GET /shifts?from=…&amp;to=…</code> — Z-отчёты.</div>
      <div class="small muted" style="margin-top:6px">Даты — по часовому поясу заведения, to включительно, период до 31 дня.
        Чеков больше 500 — в ответе next: передайте его как cursor. До 120 запросов в минуту на ключ.
        Подробнее — в «Инструкции», раздел «Открытый API».</div>
    </details>`;
}

// ---------- Гости: сегменты и «Вернуть гостя» (saas-gateway/guest-marketing.js)
// Только цифры: имён и телефонов гостей в кабинете нет. Сообщения получают
// лишь гости, которые сами отметили «Получать подарки и предложения».
const reviewsCache = new Map(); // tenantId → сводка отзывов | { error } | null
const walletCache = new Map(); // tenantId → депозиты и долги гостей (wallet.js) | { error } | null
const guestSegCache = new Map(); // tenantId → данные | { error } | null (загружаю)
const GUEST_SEGMENTS = [
  { id: 'new', label: 'Новые', hint: 'один визит, были за 30 дней' },
  { id: 'regular', label: 'Постоянные', hint: '2+ визита, были за 30 дней' },
  { id: 'lapsing', label: 'Давно не были', hint: '31–90 дней без визита' },
  { id: 'lost', label: 'Ушли', hint: 'больше 90 дней без визита' },
  { id: 'noVisits', label: 'Без визитов', hint: 'зарегистрировались, но не приходили' },
];
const fmtInt = (n) => (Number(n) || 0).toLocaleString('ru-RU');

function guestPromoPreviewHtml(c) {
  const bonus = Number(c.bonus) || 0;
  return `<div style="border:1px solid var(--border);border-radius:12px;padding:12px 14px">
      <div class="small" style="color:var(--primary);font-weight:600">Подарок от заведения</div>
      <div style="font-weight:600;margin:4px 0">${esc(c.title || 'Заголовок')}</div>
      <div class="small muted" style="line-height:1.5">${esc(c.text || 'Текст сообщения')}</div>
      ${bonus > 0 ? `<div class="small" style="margin-top:6px;font-weight:600">+${fmtInt(bonus)} бонусов уже на счету</div>` : ''}
    </div>`;
}

function guestsTabHtml(tenantId) {
  const st = guestSegCache.get(tenantId);
  const head = `<h1>Гости</h1>
    <p class="muted" style="margin-top:-6px">Кто приходит часто, кто давно не был и кого можно вернуть подарком.
      Только цифры — имён и телефонов здесь нет.</p>`;
  if (st === undefined || st === null) return `${head}<div class="spinner"></div>`;
  if (st.error) return `${head}<div class="card"><p style="color:var(--danger);margin-top:0">${esc(st.error)}</p>
    <button class="btn btn-ghost" id="f-guests-retry" style="width:auto">Повторить</button></div>`;
  const s = st.stats;
  const c = st.campaign;
  const L = st.limits;
  const dis = st.canEdit ? '' : 'disabled';
  const pct = (a, b) => (b > 0 ? Math.round((a / b) * 100) : 0);
  const camp = s.campaign;
  const last = st.lastRun && st.lastRun.at ? st.lastRun.at : null;
  return `${head}
    ${st.scope === 'chain' ? '<p class="small muted">Гости, бонусы и рассылка — общие на все точки сети.</p>' : ''}
    <div class="admin-stat-grid">
      <div class="card" style="text-align:center;padding:14px 8px">
        <div style="font-size:22px;font-weight:700">${fmtInt(s.total)}</div>
        <div class="small muted">Всего гостей в приложении</div>
      </div>
      ${GUEST_SEGMENTS.map((g) => `
        <div class="card" style="text-align:center;padding:14px 8px" title="${esc(g.hint)}">
          <div style="font-size:22px;font-weight:700">${fmtInt(s.segments[g.id])}</div>
          <div class="small"><b>${esc(g.label)}</b></div>
          <div class="small muted">${esc(g.hint)}</div>
        </div>`).join('')}
    </div>
    <div class="card small" style="line-height:1.7">
      Средний чек гостя из приложения: <b>${fmtInt(s.avgCheck)} ₽</b><br>
      ${s.topShare !== null ? `20% самых активных гостей приносят <b>${s.topShare}%</b> их выручки<br>` : ''}
      Дни рождения в этом месяце: <b>${fmtInt(s.birthdays)}</b><br>
      Согласны получать подарки и предложения: <b>${fmtInt(s.ads)}</b> из ${fmtInt(s.total)} (${pct(s.ads, s.total)}%)
    </div>

    <h2>Вернуть гостя</h2>
    <div class="card" id="f-winback">
      <p class="small" style="margin-top:0;line-height:1.55">Гостю, который был у вас, но не приходит выбранное число дней,
        приложение заведения покажет сообщение и начислит бонусы. Только тем, кто сам согласился получать предложения
        (галочка в профиле приложения), раз в день с ${L.hours[0]}:00 до ${L.hours[1]}:00 по времени заведения,
        не больше ${fmtInt(L.perDay)} гостей в день. Кто не пришёл после двух подарков подряд — больше не беспокоим.</p>
      ${st.hookah ? `<p class="small" style="border-left:3px solid var(--danger);padding-left:10px;line-height:1.55">
        Не упоминайте кальяны, табак и алкоголь — их рекламу запрещает закон (15-ФЗ, 38-ФЗ), такой текст не сохранится.
        Пригласите на кухню, чай, события. Бонусы на кальяны не тратятся.</p>` : ''}
      <label class="row" style="gap:8px;align-items:center;margin:10px 0">
        <input type="checkbox" id="f-wb-on" style="width:auto" ${c.enabled ? 'checked' : ''} ${dis}>
        <span><b>Включить «Вернуть гостя»</b></span></label>
      <div class="row" style="gap:12px;flex-wrap:wrap">
        <label class="field" style="flex:1 1 160px"><span>Если не приходил</span>
          <select id="f-wb-after" ${dis}>${L.afterDays.map((d) => `<option value="${d}" ${d === c.afterDays ? 'selected' : ''}>${d} ${pluralDays(d)}</option>`).join('')}</select></label>
        <label class="field" style="flex:1 1 160px"><span>Одному гостю — не чаще</span>
          <select id="f-wb-repeat" ${dis}>${L.repeatDays.map((d) => `<option value="${d}" ${d === c.repeatDays ? 'selected' : ''}>раза в ${d} ${pluralDays(d)}</option>`).join('')}</select></label>
        <label class="field" style="flex:1 1 160px"><span>Бонусы в подарок</span>
          <input id="f-wb-bonus" type="number" min="0" max="${L.maxBonus}" step="50" value="${c.bonus}" ${dis}></label>
      </div>
      <label class="field"><span>Заголовок</span>
        <input id="f-wb-title" maxlength="60" value="${esc(c.title)}" ${dis}></label>
      <label class="field"><span>Текст</span>
        <textarea id="f-wb-text" rows="3" maxlength="300" style="width:100%;resize:vertical" ${dis}>${esc(c.text)}</textarea></label>
      <div class="small muted" style="margin:4px 0 6px">Так гость увидит сообщение:</div>
      <div id="f-wb-preview">${guestPromoPreviewHtml(c)}</div>
      <div id="f-wb-msg" class="small" style="margin-top:10px"></div>
      ${st.canEdit ? '<button class="btn btn-primary" id="f-wb-save" style="margin-top:6px">Сохранить</button>'
        : `<p class="small muted">Настраивает владелец или администратор${st.scope === 'chain' ? ' сети' : ''}.</p>`}
      <div class="small" style="margin-top:12px;line-height:1.7">
        Подарок положен сейчас: <b>${fmtInt(s.eligible)}</b> ${s.eligible === 1 ? 'гостю' : 'гостям'}
        ${c.enabled ? '' : ' — рассылка выключена'}<br>
        ${last ? `Последняя рассылка: ${esc(isoToText(last))}, подарков: ${fmtInt(st.lastRun.sent)}<br>` : ''}
        За ${camp.days} дней: подарков <b>${fmtInt(camp.sent)}</b>, вернулись <b>${fmtInt(camp.returned)}</b>
        (${pct(camp.returned, camp.sent)}%)${camp.returned ? `, принесли <b>${fmtInt(camp.revenue)} ₽</b>` : ''}
      </div>
    </div>
    ${walletBoxHtml(tenantId)}
    ${reviewsBoxHtml(tenantId, st.canEdit)}`;
}

/** Гости → «Депозиты и долги» (касса SaaS, wallet.js): только цифры — кто
 *  именно должен, видно на кассе (Админ → «Депозиты и долги»). */
function walletBoxHtml(tenantId) {
  const w = walletCache.get(tenantId);
  const head = '<h2>Депозиты и долги</h2>';
  if (w === undefined || w === null) return `${head}<div class="card"><p class="small muted" style="margin:0">Загружаю…</p></div>`;
  if (w.error) return `${head}<div class="card"><p class="small" style="color:var(--danger);margin:0">${esc(w.error)}</p></div>`;
  const st = w.settings || {};
  if (!st.debtsOn && !st.depositsOn && !st.tableDepositOn && !w.debt.count && !w.deposit.count) {
    return `${head}<div class="card"><p class="small" style="margin:0;line-height:1.55">Гость может вносить деньги заранее (депозит) и
      платить ими счёт, а постоянным гостям можно закрывать счёт в долг — с лимитом и чеками по закону.
      Включается на кассе: Админ → «Депозиты и долги» → «Настройки».</p></div>`;
  }
  const rubs = (v) => `${fmtInt(Math.round(Number(v) || 0))} ₽`;
  const cell = (big, small, warn) => `<div class="card" style="text-align:center;padding:12px 8px">
    <div style="font-size:22px;font-weight:700${warn ? ';color:var(--danger)' : ''}">${big}</div><div class="small muted">${small}</div></div>`;
  return `${head}
    <div class="card">
      <div class="admin-stat-grid">
        ${cell(rubs(w.debt.total), `Должны заведению · ${fmtInt(w.debt.count)} ${w.debt.count === 1 ? 'гость' : 'гостей'}`)}
        ${st.remindDays > 0 ? cell(rubs(w.debt.overdueSum), `Долги старше ${st.remindDays} дней · ${fmtInt(w.debt.overdue)}`, w.debt.overdue > 0) : ''}
        ${cell(rubs(w.deposit.total), `На депозитах · ${fmtInt(w.deposit.count)} ${w.deposit.count === 1 ? 'гость' : 'гостей'}`)}
      </div>
      <p class="small muted" style="margin:8px 0 0;line-height:1.55">
        Долги: ${st.debtsOn ? `включены, лимит на гостя ${rubs(st.debtLimit)}${st.debtShowGuest ? ', гость видит свой долг в приложении' : ''}` : 'выключены'} ·
        депозиты: ${st.depositsOn ? 'включены' : 'выключены'} ·
        депозит стола: ${st.tableDepositOn ? (st.tableDepositBurn ? 'недобор сгорает' : 'недобор не сгорает') : 'выключен'}.
        Кто именно должен и погашение — на кассе: Админ → «Депозиты и долги».</p>
    </div>`;
}

/** Гости → «Отзывы»: оценки после закрытого счёта, ссылки на Яндекс Карты и 2ГИС (reviews.js). */
function reviewsBoxHtml(tenantId, canEdit) {
  const r = reviewsCache.get(tenantId);
  const head = '<h2>Отзывы</h2>';
  if (r === undefined || r === null) return `${head}<div class="card"><p class="small muted" style="margin:0">Загружаю отзывы…</p></div>`;
  if (r.error) return `${head}<div class="card"><p class="small" style="color:var(--danger);margin-top:0">${esc(r.error)}</p>
    <button class="btn btn-ghost" id="f-rv-retry" style="width:auto">Повторить</button></div>`;
  const stars = (n) => '★'.repeat(n) + '☆'.repeat(5 - n);
  const avg = (x) => (x.avg === null ? '—' : String(x.avg).replace('.', ','));
  const m = r.month;
  const dis = canEdit ? '' : 'disabled';
  return `${head}
    <div class="card">
      <p class="small" style="margin-top:0;line-height:1.55">После закрытого счёта гость ставит оценку в приложении или веб-версии.
        Оценку 3 и ниже вы сразу получаете в бот заведения — пока гость, может быть, ещё в зале. Гостю с оценкой 4–5
        приложение предложит оставить отзыв на Яндекс Картах или в 2ГИС, если вы укажете ссылки ниже.</p>
      <div class="admin-stat-grid">
        <div class="card" style="text-align:center;padding:12px 8px"><div style="font-size:22px;font-weight:700">${avg(r.week)}</div><div class="small muted">Средняя за 7 дней · ${fmtInt(r.week.count)}</div></div>
        <div class="card" style="text-align:center;padding:12px 8px"><div style="font-size:22px;font-weight:700">${avg(m)}</div><div class="small muted">За 30 дней · ${fmtInt(m.count)}</div></div>
        <div class="card" style="text-align:center;padding:12px 8px"><div style="font-size:22px;font-weight:700">${fmtInt(m.low)}</div><div class="small muted">Оценок 3 и ниже за 30 дней</div></div>
      </div>
      ${m.count ? `<div class="small muted" style="margin:6px 0 2px">За 30 дней: ${[5, 4, 3, 2, 1].map((n) => `${n}★ ${fmtInt(m.by[n - 1])}`).join(' · ')}</div>` : ''}
      ${r.reviews.length ? r.reviews.map((x) => `
        <div style="padding:9px 0;border-bottom:1px solid var(--border)">
          <div><span style="color:${x.rating <= 3 ? 'var(--danger)' : 'var(--primary)'};letter-spacing:1px">${stars(x.rating)}</span>
            <span class="small muted"> · ${esc(isoToText(x.createdAt))}${x.table ? ` · стол «${esc(x.table)}»` : ''}${x.waiter ? ` · ${esc(x.waiter)}` : ''}</span></div>
          ${x.text ? `<div class="small" style="margin-top:3px;white-space:pre-wrap">${esc(x.text)}</div>` : ''}
        </div>`).join('') : '<p class="small muted">Отзывов пока нет.</p>'}
      <h3 style="margin:16px 0 6px;font-size:15px">Отзывы на картах</h3>
      <label class="field"><span>Ссылка на заведение в Яндекс Картах</span>
        <input id="f-rv-yandex" inputmode="url" placeholder="https://yandex.ru/maps/org/…" value="${esc(r.links.yandex)}" ${dis}></label>
      <label class="field"><span>Ссылка на заведение в 2ГИС</span>
        <input id="f-rv-gis" inputmode="url" placeholder="https://2gis.ru/…" value="${esc(r.links.gis)}" ${dis}></label>
      <label class="small" style="display:flex;gap:8px;align-items:flex-start;margin:6px 0">
        <input type="checkbox" id="f-rv-ask" style="width:auto;margin-top:2px" ${r.links.askPublic || !(r.links.yandex || r.links.gis) ? 'checked' : ''} ${dis}>
        <span>Предлагать гостям с оценкой 4–5 оставить отзыв на картах</span></label>
      <p class="small muted" style="margin:4px 0 8px">Ссылку возьмите в карточке заведения: «Поделиться» → «Скопировать ссылку».
        Не обещайте гостям бонусы или скидки за отзыв на картах — карты такие отзывы удаляют.</p>
      <div id="f-rv-msg" class="small"></div>
      ${canEdit ? '<button class="btn btn-ghost" id="f-rv-save" style="margin-top:6px">Сохранить ссылки</button>' : ''}
    </div>`;
}

function bindGuestsTab(tenantId, redraw) {
  const load = async () => {
    try {
      const r = await callSaasGateway('guestSegments', { tenantId });
      guestSegCache.set(tenantId, r.data);
    } catch (e) {
      guestSegCache.set(tenantId, { error: e.message || 'Не удалось загрузить данные о гостях' });
    }
    redraw();
  };
  if (!guestSegCache.has(tenantId)) {
    guestSegCache.set(tenantId, null);
    load();
    return;
  }
  if ($('f-guests-retry')) $('f-guests-retry').onclick = () => { guestSegCache.set(tenantId, null); redraw(); load(); };
  const loadReviews = async () => {
    try {
      reviewsCache.set(tenantId, (await callSaasGateway('guestReviews', { tenantId, action: 'summary' })).data);
    } catch (e) {
      reviewsCache.set(tenantId, { error: e.message || 'Не удалось загрузить отзывы' });
    }
    redraw();
  };
  if (!reviewsCache.has(tenantId)) { reviewsCache.set(tenantId, null); loadReviews(); }
  if (!walletCache.has(tenantId)) {
    walletCache.set(tenantId, null);
    callSaasGateway('guestWallet', { tenantId })
      .then((r) => walletCache.set(tenantId, r.data))
      .catch((e) => walletCache.set(tenantId, { error: e.message || 'Не удалось загрузить депозиты и долги' }))
      .then(() => redraw());
  }
  if ($('f-rv-retry')) $('f-rv-retry').onclick = () => { reviewsCache.set(tenantId, null); redraw(); loadReviews(); };
  if ($('f-rv-save')) {
    $('f-rv-save').onclick = async () => {
      const b = $('f-rv-save');
      const msg = $('f-rv-msg');
      b.disabled = true;
      msg.textContent = '';
      try {
        const r = await callSaasGateway('guestReviews', {
          tenantId, action: 'links', yandex: $('f-rv-yandex').value.trim(), gis: $('f-rv-gis').value.trim(), askPublic: $('f-rv-ask').checked,
        });
        reviewsCache.set(tenantId, r.data);
        toast('Ссылки сохранены');
        redraw();
      } catch (e) {
        msg.textContent = e.message || 'Не удалось сохранить';
        msg.style.color = 'var(--danger)';
        b.disabled = false;
      }
    };
  }
  const form = () => ({
    enabled: !!($('f-wb-on') && $('f-wb-on').checked),
    afterDays: Number($('f-wb-after').value),
    repeatDays: Number($('f-wb-repeat').value),
    bonus: Math.max(0, Math.round(Number($('f-wb-bonus').value) || 0)),
    title: $('f-wb-title').value.trim(),
    text: $('f-wb-text').value.trim(),
  });
  const preview = () => { const el = $('f-wb-preview'); if (el && $('f-wb-title')) el.innerHTML = guestPromoPreviewHtml(form()); };
  ['f-wb-title', 'f-wb-text', 'f-wb-bonus'].forEach((id) => { if ($(id)) $(id).oninput = preview; });
  if ($('f-wb-title')) preview();
  const btn = $('f-wb-save');
  if (!btn) return;
  btn.onclick = async () => {
    const msg = $('f-wb-msg');
    btn.disabled = true;
    msg.textContent = '';
    try {
      const r = await callSaasGateway('guestCampaign', { tenantId, settings: form() });
      const cur = guestSegCache.get(tenantId) || {};
      guestSegCache.set(tenantId, { ...cur, campaign: r.data.campaign, stats: r.data.stats });
      toast(r.data.campaign.enabled ? '«Вернуть гостя» включено' : 'Сохранено');
      redraw();
    } catch (e) {
      msg.textContent = e.message || 'Не удалось сохранить';
      msg.style.color = 'var(--danger)';
      btn.disabled = false;
    }
  };
}

// ---------- Доставка: курьеры, цена и районы, что доставляем, отчёт
// (saas-gateway/courier.js, delivery-admin.js; docs/delivery.md). Данные
// гостей сюда не попадают: в заказах — номер, точка, статус и сумма.
const deliveryState = new Map(); // tenantId → состояние раздела
const DLV_SUBS = [
  ['now', 'Сейчас'], ['couriers', 'Курьеры'], ['price', 'Цена и районы'], ['menu', 'Что доставляем'], ['services', 'Службы доставки'], ['report', 'Отчёт'],
];
const dlvRub = (n) => `${(Math.round(Number(n) || 0)).toLocaleString('ru-RU')} ₽`;
const dlvAgo = (ms) => {
  if (!ms) return '—';
  const m = Math.max(0, Math.round((Date.now() - ms) / 60000));
  return m < 1 ? 'только что' : m < 60 ? `${m} мин назад` : `${Math.floor(m / 60)} ч назад`;
};
const dlvTime = (ms) => (ms ? new Date(ms).toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' }) : '—');
const dlvDate = (ms) => (ms ? new Date(ms).toLocaleDateString('ru-RU', { day: '2-digit', month: '2-digit', year: 'numeric' }) : '—');
let dlvSeq = 0;

function dlvStateOf(tenantId) {
  if (!deliveryState.has(tenantId)) deliveryState.set(tenantId, { sub: 'now', list: null, settings: null, form: null, menuEdits: { items: {}, cats: {} }, menuFilter: '', report: null, reportDay: '', fresh: null, editing: null });
  return deliveryState.get(tenantId);
}

const DLV_PROVIDER = { yandex: 'Яндекс Доставка', dostavista: 'Достависта' };

/**
 * Своя карта ZalPOS (без сторонних карт и рекламы): заведения — тёмные
 * метки с названием, курьеры — зелёные с номером («везёт» — когда с
 * заказом), курьеры служб доставки — с названием службы. Сама карта
 * монтируется после отрисовки (dlvMountMap) и при обновлении «Сейчас» раз
 * в 15 секунд не перезагружается — метки переезжают.
 */
function dlvMarks(points, couriers, extOrders = []) {
  const marks = [];
  for (const p of points || []) if (p.venuePos) marks.push({ id: `v:${p.id || p.name}`, lat: p.venuePos.lat, lng: p.venuePos.lng, kind: 'venue', label: p.name || 'Заведение' });
  for (const c of couriers || []) if (c.pos) marks.push({ id: `c:${c.id || c.no}`, lat: c.pos.lat, lng: c.pos.lng, kind: 'courier', label: `№${Number(c.no) || ''}${c.orders ? ' · везёт' : ''}`, heading: c.pos.heading });
  for (const o of extOrders) if (o.pos) marks.push({ id: `x:${o.id || o.no}`, lat: o.pos.lat, lng: o.pos.lng, kind: 'courier', label: DLV_PROVIDER[o.ext && o.ext.provider] || 'Служба' });
  return marks;
}
let dlvMapMarks = [];
function dlvMapHtml(points, couriers, extOrders = []) {
  dlvMapMarks = dlvMarks(points, couriers, extOrders);
  if (!dlvMapMarks.length) return '<p class="small muted" style="margin:0">Карта появится, когда курьеры начнут смену в приложении и разрешат геолокацию. Точка заведения отметится сама после первых заборов заказов.</p>';
  return `<div class="dlv-map" id="dlvMap" style="height:340px;border-radius:12px;overflow:hidden;background:var(--surface-2,#eee)"></div>
    <p class="small muted" style="margin:6px 0 0">Тёмная метка — заведение, зелёная с номером — курьер («везёт» — с заказом), с названием службы — курьер службы доставки. Обновляется раз в 15 секунд.</p>`;
}
let dlvEmbedLoading = null;
function dlvMountMap() {
  const slot = $('dlvMap');
  if (!slot || !dlvMapMarks.length) return;
  const go = () => window.ZalEmbed && window.ZalEmbed.mount(slot, dlvMapMarks, { key: 'dlv-now' });
  if (window.ZalEmbed) return go();
  if (!dlvEmbedLoading) {
    dlvEmbedLoading = new Promise((ok, bad) => {
      const el = document.createElement('script');
      el.src = `${SAAS_GATEWAY_URL}/map/zal-embed.js`;
      el.onload = ok;
      el.onerror = () => { dlvEmbedLoading = null; bad(new Error('карта не загрузилась')); };
      document.head.appendChild(el);
    });
  }
  dlvEmbedLoading.then(go).catch(() => { const sl = $('dlvMap'); if (sl) sl.innerHTML = '<p class="small muted" style="padding:16px;margin:0">Карта временно недоступна</p>'; });
}

function deliveryTabHtml(tenantId) {
  const st = dlvStateOf(tenantId);
  const head = `<h1>Доставка</h1>
    <p class="muted" style="margin-top:-6px">Курьеры в приложении, цена доставки, что везём — и всё, что происходит с заказами прямо сейчас.</p>
    <div class="row" style="gap:6px;flex-wrap:wrap;margin:6px 0 14px">${DLV_SUBS.map(([id, label]) =>
      `<button class="btn ${st.sub === id ? 'btn-primary' : 'btn-ghost'} f-dl-sub" data-sub="${id}" style="width:auto;padding:8px 14px">${label}</button>`).join('')}</div>`;
  const body = st.sub === 'now' ? dlvNowHtml(st)
    : st.sub === 'couriers' ? dlvCouriersHtml(st)
      : st.sub === 'price' ? dlvPriceHtml(st)
        : st.sub === 'menu' ? dlvMenuHtml(st)
          : st.sub === 'services' ? dlvServicesHtml(st)
            : dlvReportHtml(st);
  return `<div id="f-dl-root">${head}${body}</div>`;
}

function dlvErrorHtml(err) {
  return `<div class="card"><p style="color:var(--danger);margin-top:0">${esc(err)}</p>
    <button class="btn btn-ghost f-dl-retry" style="width:auto">Повторить</button></div>`;
}

function dlvNowHtml(st) {
  const L = st.list;
  if (!L) return '<div class="spinner"></div>';
  if (L.error) return dlvErrorHtml(L.error);
  const on = L.couriers.filter((c) => c.onShift);
  const free = L.orders.filter((o) => o.free);
  const moving = L.orders.filter((o) => o.courierId && ['onWay', 'arrived'].includes(o.stage));
  const cash = L.couriers.reduce((a, c) => a + (Number(c.cashOnHand) || 0), 0);
  const failed = L.orders.filter((o) => o.stage === 'failed');
  const pointName = (o) => (L.chain ? `<div class="small muted">${esc(o.point)}</div>` : '');
  const canTake = (o) => on.filter((c) => c.enabled && (!c.points.length || c.points.includes(o.t)));
  const services = (t) => ((L.services || {})[t] || []);
  const orderRow = (o) => {
    let who;
    const x = o.ext && !['cancelled', 'failed'].includes(o.ext.step) ? o.ext : null;
    if (o.courierId) who = `<b>№${esc(o.courierNo)}</b> · ${esc(o.stageLabel || '')}`;
    else if (x) {
      who = `<b>🚕 ${esc(DLV_PROVIDER[x.provider] || x.provider)}</b><div class="small">${esc(x.label)}${x.price ? ` · ${dlvRub(x.price)}` : ''}</div>
        ${x.courier ? `<div class="small muted">${esc(x.courier.name)}${x.courier.car ? ` · ${esc(x.courier.car)}` : ''}</div>` : ''}
        ${x.error ? `<div class="small" style="color:var(--danger)">${esc(x.error)}</div>` : ''}
        ${x.track ? `<a class="small" href="${esc(x.track)}" target="_blank" rel="noopener">Отслеживание</a>` : ''}`;
    } else if (o.external) who = '<span class="muted">курьер без приложения</span>';
    else if (o.stage === 'returned') who = '<span style="color:var(--danger)">вернули в заведение</span>';
    else who = '<span class="muted">свободен</span>';
    const assignable = !o.external && !x && (o.free || o.stage === 'toVenue');
    const lastExt = o.ext && ['cancelled', 'failed'].includes(o.ext.step) ? `<div class="small muted">${esc(DLV_PROVIDER[o.ext.provider] || '')}: ${esc(o.ext.label)}</div>` : '';
    const extBtn = x
      ? `${x.approve ? `<button class="btn btn-primary f-dx-approve" data-t="${esc(o.t)}" data-s="${esc(o.s)}" style="width:auto;padding:6px 10px;margin:2px 0">Подтвердить ${dlvRub(x.price)}</button>` : ''}
         ${['done'].includes(x.step) ? '' : `<button class="btn btn-ghost f-dx-cancel" data-t="${esc(o.t)}" data-s="${esc(o.s)}" style="width:auto;padding:6px 10px;margin:2px 0">Отменить вызов</button>`}`
      : o.free && services(o.t).length ? `<button class="btn btn-ghost f-dx-quote" data-t="${esc(o.t)}" data-s="${esc(o.s)}" data-no="${esc(o.no)}" style="width:auto;padding:6px 10px;margin:4px 0 0">🚕 Курьер службы</button>` : '';
    const opts = canTake(o);
    const assign = assignable
      ? `<select class="f-dl-assign" data-t="${esc(o.t)}" data-s="${esc(o.s)}" style="min-width:150px">
          <option value="">${o.courierId ? 'Снять курьера' : 'Назначить…'}</option>
          ${opts.map((c) => `<option value="${esc(c.id)}" ${c.id === o.courierId ? 'selected' : ''}>№${c.no} · ${esc(c.name.split(' ')[0])}${c.orders ? ` (везёт ${c.orders})` : ' (свободен)'}</option>`).join('')}
        </select>${opts.length ? '' : '<div class="small muted">нет курьеров на смене</div>'}` : '';
    return `<tr>
      <td><b>№${esc(o.no)}</b>${pointName(o)}${o.zone ? `<div class="small muted">${esc(o.zone)}</div>` : ''}</td>
      <td>${esc(o.status)}<div class="small muted">${o.ageMin} мин</div>${o.fail ? `<div class="small" style="color:var(--danger)">⚠️ ${esc(o.fail)}</div>` : ''}</td>
      <td>${who}${lastExt}</td>
      <td style="white-space:nowrap">${o.toCollect > 0 ? dlvRub(o.toCollect) : '<span class="muted">оплачен</span>'}</td>
      <td>${assign}${extBtn}</td></tr>`;
  };
  // Окно «Курьер службы»: цены служб и вызов.
  const Q = st.extQuote;
  const quoteCard = !Q ? '' : `<div class="card" style="border-left:4px solid var(--primary)">
      <div class="row" style="justify-content:space-between;align-items:center"><b>Курьер службы для заказа №${esc(Q.no)}</b>
        <button class="btn btn-ghost f-dx-close" style="width:auto;padding:4px 10px">Закрыть</button></div>
      ${Q.loading ? '<div class="spinner"></div>' : Q.error ? `<p style="color:var(--danger)">${esc(Q.error)}</p>` : `
        ${Q.unpaid ? `<p class="small" style="color:var(--danger);margin:8px 0 4px"><b>Заказ не оплачен (${dlvRub(Q.toCollect)}).</b> Курьер службы деньги за еду не берёт.</p>
          <label class="row small" style="gap:6px;align-items:center;margin:0 0 8px"><input type="checkbox" id="f-dx-unpaid" style="width:auto"> Гость оплатит заведению сам (по ссылке или переводом)</label>` : ''}
        ${Q.quotes.map((q) => `<div class="row" style="gap:10px;align-items:center;justify-content:space-between;border-top:1px solid var(--border);padding:8px 0;flex-wrap:wrap">
          <span><b>${esc(q.name)}</b>${q.error ? `<div class="small" style="color:var(--danger)">${esc(q.error)}</div>` : `<div class="small muted">${q.etaMin ? `приедет за ~${q.etaMin} мин · ` : ''}${q.distanceM ? `${(q.distanceM / 1000).toFixed(1).replace('.', ',')} км` : 'цена по тарифу службы'}</div>`}</span>
          ${q.error ? '' : `<button class="btn btn-primary f-dx-call" data-p="${esc(q.provider)}" data-price="${q.price}" style="width:auto">Вызвать за ${dlvRub(q.price)}</button>`}</div>`).join('')}
        <p class="small muted" style="margin:6px 0 0">Цена — предварительная, от службы. Яндекс может пересчитать её при вызове: если она вырастет больше чем на 20 %, вызов будет ждать вашего подтверждения.</p>`}
    </div>`;
  return `
    <div class="admin-stat-grid">
      <div class="card" style="text-align:center;padding:14px 8px"><div style="font-size:22px;font-weight:700">${on.length}</div><div class="small muted">курьеров на смене</div></div>
      <div class="card" style="text-align:center;padding:14px 8px"><div style="font-size:22px;font-weight:700;${free.length ? 'color:var(--danger)' : ''}">${free.length}</div><div class="small muted">заказов без курьера</div></div>
      <div class="card" style="text-align:center;padding:14px 8px"><div style="font-size:22px;font-weight:700">${moving.length}</div><div class="small muted">в пути</div></div>
      <div class="card" style="text-align:center;padding:14px 8px"><div style="font-size:22px;font-weight:700">${dlvRub(cash)}</div><div class="small muted">наличные у курьеров</div></div>
    </div>
    ${failed.length ? `<div class="card" style="border-left:4px solid var(--danger)"><b>Не удалось вручить: ${failed.length}</b><div class="small muted">Позвоните гостю или курьеру: курьер попробует ещё раз или вернёт заказ.</div></div>` : ''}
    <div class="card">${dlvMapHtml(L.points, on, L.orders.filter((o) => o.ext && o.pos))}</div>
    <h2>Заказы в работе</h2>
    ${L.dispatch === 'manual' && free.length ? `<div class="card" style="border-left:4px solid var(--primary)"><b>Ручное назначение</b><div class="small muted">Курьеры не видят свободные заказы — выберите курьера в колонке справа. Режим меняется во вкладке «Курьеры».</div></div>` : ''}
    ${quoteCard}
    ${L.orders.length ? `<div class="card" style="padding:6px 8px"><div style="overflow-x:auto"><table class="table">
      <thead><tr><th>Заказ</th><th>Статус</th><th>Курьер</th><th>К оплате</th><th></th></tr></thead>
      <tbody>${L.orders.map(orderRow).join('')}</tbody></table></div></div>`
    : '<div class="card"><p class="small muted" style="margin:0">Заказов доставки в работе нет. Новые появятся здесь, как только их подтвердят на кассе.</p></div>'}
    <h2>Курьеры на смене</h2>
    ${on.length ? `<div class="card" style="padding:6px 8px"><div style="overflow-x:auto"><table class="table">
      <thead><tr><th>Курьер</th><th>Заказов</th><th>На связи</th><th>Сегодня</th><th>Наличные</th></tr></thead>
      <tbody>${on.map((c) => `<tr><td><b>№${c.no}</b> · ${esc(c.name)}${c.phone ? `<div class="small"><a href="tel:+${esc(c.phone)}">+${esc(c.phone)}</a></div>` : ''}</td>
        <td>${c.orders || '—'}</td><td class="small">${dlvAgo(c.lastSeenAt)}${c.pos ? '' : '<div class="muted">без геолокации</div>'}</td>
        <td class="small">${c.today.trips} дост. · ${String(c.today.km).replace('.', ',')} км</td><td>${dlvRub(c.cashOnHand)}</td></tr>`).join('')}</tbody></table></div></div>`
    : `<div class="card"><p class="small muted" style="margin:0">Сейчас никто не на смене. Курьеры начинают смену в своём приложении — добавьте их во вкладке «Курьеры».</p></div>`}`;
}

const DLV_TRANSPORT = { foot: 'Пешком', bike: 'Велосипед или самокат', car: 'Автомобиль' };
const DLV_TRANSPORT_IC = { foot: '🚶', bike: '🚲', car: '🚗' };

function dlvCouriersHtml(st) {
  const L = st.list;
  if (!L) return '<div class="spinner"></div>';
  if (L.error) return dlvErrorHtml(L.error);
  const pointsName = (ids) => (!ids.length ? (L.chain ? 'все точки сети' : '') : ids.map((id) => (L.points.find((p) => p.id === id) || {}).name || id).join(', '));
  const slots = L.slots || { active: 0, max: -1 };
  const unlimited = slots.max < 0;
  const full = !unlimited && slots.active >= slots.max;
  const pct = unlimited ? 0 : Math.min(100, Math.round((slots.active / Math.max(1, slots.max)) * 100));
  const limitCard = `
    <div class="card dlc-limit${full ? ' full' : ''}">
      <div class="dlc-limit-row">
        <div>
          <div class="dlc-limit-n">Активных курьеров: <b>${slots.active}</b> из <b>${unlimited ? '∞' : slots.max}</b></div>
          <div class="small muted">${unlimited ? 'Тариф — без ограничений по числу курьеров.' : full ? 'Лимит тарифа исчерпан: чтобы добавить курьера, заблокируйте неактивного или увеличьте лимит.' : `Можно добавить ещё ${slots.max - slots.active}. Заблокированные курьеры место не занимают.`}</div>
        </div>
        ${unlimited ? '' : '<button class="btn btn-ghost f-dash-tab" data-tab="billing" style="width:auto">Увеличить лимит</button>'}
      </div>
      ${unlimited ? '' : `<div class="dlc-bar" role="progressbar" aria-valuemin="0" aria-valuemax="${slots.max}" aria-valuenow="${slots.active}"><i style="width:${pct}%"></i></div>`}
    </div>`;
  const mailWarn = L.mail === false ? `<div class="card" style="border-left:4px solid var(--warning)"><b>Почта сервера не настроена</b><div class="small muted">Письма с приглашением и кодами входа не уходят. Напишите в поддержку.</div></div>` : '';
  const editing = st.editing ? (st.editing === 'new' ? { id: '', name: '', email: '', phone: '', transport: '', points: [] } : L.couriers.find((c) => c.id === st.editing)) : null;
  const form = editing ? `
    <div class="card dlc-form" id="f-dl-form">
      <h3 style="margin-top:0">${editing.id ? `Курьер №${editing.no}` : 'Новый курьер'}</h3>
      <div class="dlc-grid">
        <label class="field"><span>Имя и фамилия</span><input id="f-dl-name" maxlength="60" value="${esc(editing.name)}" placeholder="Николай Петров" autocomplete="off"></label>
        <label class="field"><span>Email — для входа в приложение</span><input id="f-dl-email" type="email" inputmode="email" maxlength="120" value="${esc(editing.email || '')}" placeholder="courier@mail.ru" autocomplete="off" autocapitalize="none" spellcheck="false"></label>
        <label class="field"><span>Телефон</span><input id="f-dl-phone" inputmode="tel" maxlength="20" value="${editing.phone ? `+${esc(editing.phone)}` : ''}" placeholder="+7 900 000-00-00"></label>
        <div class="field"><span>Транспорт</span>
          <div class="dlc-seg" role="radiogroup" aria-label="Транспорт">${Object.entries(DLV_TRANSPORT).map(([id, label]) => `
            <label class="dlc-opt"><input type="radio" name="f-dl-tr" value="${id}" ${editing.transport === id ? 'checked' : ''}><span>${DLV_TRANSPORT_IC[id]} ${label}</span></label>`).join('')}</div></div>
      </div>
      ${L.chain && L.full ? `<div class="small" style="margin:10px 0 6px"><b>Точки</b> <span class="muted">— ни одной не отмечено: все точки сети</span></div>
        <div class="row" style="gap:12px;flex-wrap:wrap">${L.points.map((p) => `<label class="row" style="gap:6px;align-items:center"><input type="checkbox" class="f-dl-pt" value="${esc(p.id)}" style="width:auto" ${editing.points.includes(p.id) ? 'checked' : ''}> ${esc(p.name)}</label>`).join('')}</div>` : ''}
      <p class="small muted" style="margin:10px 0 0">${editing.id ? 'Смена почты выключит приложение на старом телефоне, на новую почту придёт приглашение.' : 'На почту курьеру придёт письмо: «Администратор заведения добавил вас как курьера в систему ZalPOS» — со ссылкой на приложение. Входит курьер по почте и одноразовому коду, без пароля.'} Гость видит имя курьера и может ему позвонить, пока заказ в пути.</p>
      <div id="f-dl-form-msg" class="small" style="margin-top:8px"></div>
      <div class="row" style="gap:8px;margin-top:10px;flex-wrap:wrap"><button class="btn btn-primary" id="f-dl-save" style="width:auto">${editing.id ? 'Сохранить' : 'Добавить и отправить приглашение'}</button>
        <button class="btn btn-ghost" id="f-dl-cancel" style="width:auto">Отмена</button></div>
    </div>` : '';
  const chip = (text, kind = '') => `<span class="dlc-chip ${kind}">${text}</span>`;
  const row = (c) => {
    const blocked = !c.enabled;
    const chips = [
      blocked ? chip(c.forgottenSelf ? 'Курьер удалил свои данные' : c.forgotten ? 'Данные удалены' : 'Заблокирован', 'bad') : chip('Активен', 'ok'),
      !blocked && c.onShift ? chip('● На смене', 'live') : '',
      !blocked && !c.linked ? chip(c.welcomedAt ? 'Приглашение отправлено' : 'Ещё не входил', 'muted') : '',
      c.consent ? chip(c.consent.current ? `Согласие ${dlvDate(c.consent.at)}` : 'Нужно новое согласие', c.consent.current ? '' : 'warn') : '',
      c.demo ? chip('Демо', 'muted') : '',
    ].join('');
    const meta = [c.email ? esc(c.email) : '', c.phone ? `+${esc(c.phone)}` : '', c.transport ? `${DLV_TRANSPORT_IC[c.transport] || ''} ${esc(DLV_TRANSPORT[c.transport] || c.transport)}` : '', esc(pointsName(c.points))].filter(Boolean).join(' · ');
    return `<div class="card dlc-card${blocked ? ' off' : ''}">
      <div class="dlc-head">
        <div class="dlc-av" aria-hidden="true">${c.no}</div>
        <div class="dlc-main">
          <div class="dlc-name">${esc(c.name)}</div>
          <div class="small muted dlc-meta">${meta || '—'}</div>
          <div class="dlc-chips">${chips}</div>
        </div>
        ${c.editable && !c.forgotten && !c.demo ? `<button class="dlc-switch f-dl-enable" role="switch" aria-checked="${c.enabled}" data-id="${esc(c.id)}" data-on="${c.enabled ? '0' : '1'}" title="${c.enabled ? 'Заблокировать' : 'Сделать активным'}"><span class="dlc-knob"></span><span class="dlc-sw-t">${c.enabled ? 'Активен' : 'Заблокирован'}</span></button>` : ''}
      </div>
      ${blocked ? '' : `<div class="dlc-today small">Сегодня: <b>${c.today.trips}</b> дост. · <b>${String(c.today.km).replace('.', ',')}</b> км${L.rates.ratePerTrip || L.rates.ratePerKm ? ` · заработал <b>${dlvRub(c.today.earned)}</b>` : ''}${c.cashOnHand > 0 ? ` · <b style="color:var(--warning)">наличные на руках ${dlvRub(c.cashOnHand)}</b>` : ''}</div>`}
      <div class="row dlc-actions">
        ${c.cashOnHand > 0 ? `<button class="btn btn-primary f-dl-cash" data-id="${esc(c.id)}" data-amount="${c.cashOnHand}" style="width:auto">Принять ${dlvRub(c.cashOnHand)}</button>` : ''}
        ${c.editable && c.enabled && !c.demo && c.email ? `<button class="btn btn-ghost f-dl-welcome" data-id="${esc(c.id)}" style="width:auto">${c.linked ? 'Письмо со ссылкой' : 'Отправить приглашение ещё раз'}</button>` : ''}
        ${c.editable && !c.forgotten && !c.demo ? `<button class="btn btn-ghost f-dl-edit" data-id="${esc(c.id)}" style="width:auto">Изменить</button>` : ''}
        ${c.editable && blocked && !c.forgotten ? `<button class="btn btn-ghost f-dl-forget" data-id="${esc(c.id)}" style="width:auto;color:var(--danger)">Удалить данные</button>` : ''}
      </div>
    </div>`;
  };
  const active = L.couriers.filter((c) => c.enabled);
  const off = L.couriers.filter((c) => !c.enabled);
  const dispatch = st.dispatchDraft || L.dispatch || 'pool';
  return `
    ${limitCard}
    ${mailWarn}
    ${form || `<button class="btn btn-primary" id="f-dl-new" style="width:auto;margin-bottom:12px" ${full ? 'disabled title="Лимит тарифа исчерпан"' : ''}>+ Добавить курьера</button>`}
    ${active.length ? active.map(row).join('') : '<div class="card dlc-empty"><div style="font-size:34px">🛵</div><b>Курьеров пока нет</b><p class="small muted" style="margin:4px 0 0">Добавьте курьера: имя, почта, телефон и транспорт. Он получит письмо, войдёт в приложение «Курьер ZalPOS» по почте и коду — и увидит заказы только вашего заведения.</p></div>'}
    ${off.length ? `<details class="dlc-off"><summary>Заблокированные · ${off.length}</summary>${off.map(row).join('')}</details>` : ''}
    ${L.full ? `<h2>Как курьеры получают заказы</h2>
      <div class="card">
        <div class="dlc-modes" role="radiogroup" aria-label="Режим раздачи заказов">
          <label class="dlc-mode"><input type="radio" name="f-dl-dispatch" value="pool" ${dispatch === 'pool' ? 'checked' : ''}>
            <span><b>Свободный пул</b><span class="small muted">Курьеры на смене видят свободные заказы и берут сами. Вы можете и назначить — во вкладке «Сейчас».</span></span></label>
          <label class="dlc-mode"><input type="radio" name="f-dl-dispatch" value="manual" ${dispatch === 'manual' ? 'checked' : ''}>
            <span><b>Ручное назначение</b><span class="small muted">Заказ курьеру назначает администратор во вкладке «Сейчас». Свободных заказов курьеры не видят.</span></span></label>
        </div>
        <h3 style="margin:16px 0 4px">Оплата курьерам</h3>
        <p class="small muted" style="margin-top:0">Курьер видит заработок в приложении, вы — в отчёте. 0 — не считать.${L.chain ? ' Ставки и режим — одни на всю сеть.' : ''}</p>
        <div class="row" style="gap:12px;flex-wrap:wrap">
          <label class="field" style="flex:1 1 160px"><span>За доставку, ₽</span><input id="f-dl-rate-trip" type="number" min="0" step="10" value="${L.rates.ratePerTrip}"></label>
          <label class="field" style="flex:1 1 160px"><span>За километр с заказом, ₽</span><input id="f-dl-rate-km" type="number" min="0" step="1" value="${L.rates.ratePerKm}"></label>
        </div>
        <button class="btn btn-primary" id="f-dl-rates" style="width:auto">Сохранить</button>
      </div>` : ''}
    <div class="card dlc-how small">
      <b>Как работает приложение курьера</b>
      <ul>
        <li>Приложение «Курьер ZalPOS»: <b>pii.zalpos.ru/saas/courier</b> — на Android можно скачать APK, на iPhone — открыть в Safari и добавить на экран «Домой».</li>
        <li>Вход — по почте и коду из письма. Курьер отмечает согласие с условиями и на передачу геопозиции во время смены — это простая электронная подпись; дата и редакция согласия видны в карточке.</li>
        <li>У двери гость платит курьеру <b>наличными или картой</b> (или по QR через банк заведения). Наличные на руках видны в карточке — примите их кнопкой «Принять».</li>
        <li>Геопозиция передаётся только на смене. Заблокированный курьер сразу выходит из приложения, его место в лимите освобождается.</li>
      </ul>
    </div>`;
}

/**
 * Место заведения и районы города (границы OpenStreetMap с нашего сервера
 * карты — map-districts.js): точка на карте → список районов вокруг с
 * галочками → отмеченные становятся районами доставки с границей (poly).
 */
const DLV_RADII = [5, 10, 20, 30];
function dlvAreaHtml(st) {
  const S = st.settings;
  const pos = S.venuePos;
  const dz = st.districts || {};
  const f = st.form;
  const chosen = new Set(f.zones.filter((z) => z.osm).map((z) => z.osm));
  const q = (dz.q || '').trim().toLowerCase();
  const list = (dz.list || []).filter((d) => !q || d.name.toLowerCase().includes(q) || (d.parent || '').toLowerCase().includes(q));
  const pending = st.posPending;
  const status = pos
    ? (S.venuePosFixed ? 'Место задано вручную.' : 'Место определено по заборам курьеров — проверьте и при необходимости поправьте.')
    : 'Место не задано — без него не работают районы города и цена по километрам.';
  let body = '';
  if (!pos) body = '<p class="small muted" style="margin:0">Сначала поставьте место заведения — появятся районы вокруг.</p>';
  else if (dz.loading) body = '<div class="spinner"></div>';
  else if (dz.error) body = `<p class="small" style="margin:0;color:var(--danger)">${esc(dz.error)}</p>`;
  else if (dz.list) {
    body = `
      <div class="row" style="gap:8px;flex-wrap:wrap;align-items:flex-end;margin-bottom:8px">
        <label class="field" style="flex:1 1 200px;margin:0"><span>Найти район</span><input id="f-dd-q" value="${esc(dz.q || '')}" placeholder="Название района или посёлка"></label>
        <label class="field" style="flex:0 1 150px;margin:0"><span>Вокруг заведения</span><select id="f-dd-km">${DLV_RADII.map((k) => `<option value="${k}" ${k === dz.km ? 'selected' : ''}>до ${k} км</option>`).join('')}</select></label>
      </div>
      <div class="row" style="gap:6px;flex-wrap:wrap;margin-bottom:8px">
        ${[3, 5, 10].map((k) => `<button class="btn btn-ghost f-dd-near" data-km="${k}" style="width:auto;padding:6px 12px">Все ближе ${k} км</button>`).join('')}
        ${chosen.size ? '<button class="btn btn-ghost" id="f-dd-none" style="width:auto;padding:6px 12px">Снять все</button>' : ''}
      </div>
      <div class="dd-list" role="group" aria-label="Районы рядом с заведением">${list.length ? list.map((d) => `
        <label class="dd-row${chosen.has(d.id) ? ' on' : ''}">
          <input type="checkbox" class="f-dd" data-id="${esc(d.id)}" ${chosen.has(d.id) ? 'checked' : ''}>
          <span class="grow"><b>${esc(d.name)}</b>${d.here ? ' <span class="chip">здесь заведение</span>' : ''}<br>
            <span class="small muted">${d.parent ? esc(d.parent) + ' · ' : ''}${d.here ? 'вы здесь' : `${String(d.km).replace('.', ',')} км`}</span></span>
        </label>`).join('') : '<p class="small muted" style="margin:6px 0">Ничего не нашлось.</p>'}</div>
      <p class="small muted" style="margin:8px 0 0">Отмечено: ${chosen.size}. Районы можно отмечать и нажатием на карту. Цены у отмеченных — ниже, в «Районах доставки»; не забудьте «Сохранить».</p>`;
  } else body = '<button class="btn btn-ghost" id="f-dd-load" style="width:auto">Показать районы рядом</button>';
  return `
    <h2>Место заведения и районы города</h2>
    <div class="card">
      <div id="dlvAreaMap" class="dlv-area-map" role="application" aria-label="Карта: место заведения и районы"></div>
      <p class="small muted" style="margin:8px 0">Нажмите на карту там, где заведение, — или вставьте координаты из Яндекс Карт или 2ГИС (в карточке места: «59.935700, 30.325800»).</p>
      <div class="row" style="gap:8px;flex-wrap:wrap;align-items:flex-end">
        <label class="field" style="flex:1 1 220px;margin:0"><span>Координаты заведения</span><input id="f-dl-pos" inputmode="decimal" value="${esc(pending ? `${pending.lat.toFixed(6)}, ${pending.lng.toFixed(6)}` : pos ? `${pos.lat}, ${pos.lng}` : '')}" placeholder="59.9357, 30.3258"></label>
        <button class="btn ${pending ? 'btn-primary' : 'btn-ghost'}" id="f-dl-pos-save" style="width:auto">Сохранить место</button>
      </div>
      <p class="small" id="f-dl-pos-msg" style="margin:8px 0 0">${pending ? '<b>Новое место отмечено на карте</b> — нажмите «Сохранить место».' : esc(status)}</p>
      <div style="margin-top:12px">${body}</div>
    </div>`;
}

/** Районы вокруг места заведения — с сервера карты (кэш 10 мин у браузера). */
async function dlvLoadDistricts(st, redraw) {
  const pos = st.settings && st.settings.venuePos;
  if (!pos) return;
  const km = (st.districts && st.districts.km) || 10;
  st.districts = { ...(st.districts || {}), loading: true, error: '', km };
  redraw();
  try {
    const r = await netFetch(`${SAAS_GATEWAY_URL}/map/districts?lat=${pos.lat}&lng=${pos.lng}&km=${km}`).then((x) => x.json());
    if (!r.ok) {
      const why = r.reason === 'building' || r.reason === 'noarea'
        ? 'Карты этого места на сервере ещё нет — она соберётся сама в течение суток после сохранения места. Пока можно добавить районы по названию.'
        : 'Не удалось получить районы — попробуйте позже.';
      st.districts = { ...st.districts, loading: false, list: null, error: why };
    } else {
      st.districts = { ...st.districts, loading: false, list: r.list, area: r.area, error: '' };
    }
  } catch (_) {
    st.districts = { ...st.districts, loading: false, list: null, error: 'Нет связи с сервером карты — попробуйте позже.' };
  }
  redraw();
}

/** Карта раздела: место заведения, новое место (до сохранения), районы. */
function dlvAreaMount(st, onArea, onClick) {
  const slot = $('dlvAreaMap');
  if (!slot) return;
  const pos = st.settings && st.settings.venuePos;
  const pending = st.posPending;
  const chosen = new Set(st.form.zones.filter((z) => z.osm).map((z) => z.osm));
  const marks = [];
  if (pos) marks.push({ id: 'venue', kind: 'venue', lat: pos.lat, lng: pos.lng, label: 'Заведение' });
  if (pending) marks.push({ id: 'pending', kind: 'guest', lat: pending.lat, lng: pending.lng, label: 'Новое место' });
  const list = (st.districts && st.districts.list) || [];
  const areas = list.map((d) => ({ id: d.id, rings: d.rings, on: chosen.has(d.id), areaKm2: d.areaKm2 }));
  // Камера — на заведение и ближние районы (не на всю область).
  const near = list.filter((d) => d.km <= 6).map((d) => ({ lat: d.center[0], lng: d.center[1] }));
  const fitPoints = [...marks, ...near];
  const go = () => window.ZalEmbed && window.ZalEmbed.mount(slot, marks, {
    key: 'dlv-area', areas, onArea, onClick,
    center: pos || pending || { lat: 55.7558, lng: 37.6173 },
    fitKey: `${pos ? `${pos.lat},${pos.lng}` : '-'}|${pending ? 'p' : ''}|${st.districts && st.districts.area ? st.districts.area.id : ''}|${list.length}`,
    fitPoints, maxZoom: 14,
  });
  if (window.ZalEmbed) return go();
  if (!dlvEmbedLoading) {
    dlvEmbedLoading = new Promise((ok, bad) => {
      const el = document.createElement('script');
      el.src = `${SAAS_GATEWAY_URL}/map/zal-embed.js`;
      el.onload = ok;
      el.onerror = () => { dlvEmbedLoading = null; bad(new Error('карта не загрузилась')); };
      document.head.appendChild(el);
    });
  }
  dlvEmbedLoading.then(go).catch(() => { const sl = $('dlvAreaMap'); if (sl) sl.innerHTML = '<p class="small muted" style="padding:16px;margin:0">Карта временно недоступна — координаты можно вписать вручную.</p>'; });
}

/** «59.935700, 30.325800», «59,9357 30,3258», ссылка Яндекс Карт (ll=/pt= — долгота, широта). */
function dlvParseCoords(text) {
  const s = String(text || '').trim();
  const ll = /[?&](?:ll|pt|whatshere%5Bpoint%5D|whatshere\[point\])=(-?\d+(?:\.\d+)?)(?:%2C|,)(-?\d+(?:\.\d+)?)/i.exec(s);
  if (ll) return { lat: Number(ll[2]), lng: Number(ll[1]) };
  // Десятичная запятая («59,9357 30,3258») — только если точек в тексте нет:
  // «59.9357,30.3258» — это уже две координаты через запятую.
  const norm = s.includes('.') ? s : s.replace(/(\d),(\d)/g, '$1.$2');
  const m = /(-?\d{1,3}(?:\.\d+)?)\s*[,;\s]\s*(-?\d{1,3}(?:\.\d+)?)/.exec(norm);
  if (!m) return null;
  const lat = Number(m[1]);
  const lng = Number(m[2]);
  return Number.isFinite(lat) && Number.isFinite(lng) ? { lat, lng } : null;
}

function dlvPriceHtml(st) {
  const S = st.settings;
  if (!S) return '<div class="spinner"></div>';
  if (S.error) return dlvErrorHtml(S.error);
  const f = st.form;
  const num = (v) => (v === null || v === undefined ? '' : v);
  // Район — карточкой с подписями у полей: на телефоне таблица обрезалась.
  const zoneRow = (z) => `<div class="dz-card" data-z="${esc(z.id)}">
      <div class="dz-head">
        ${z.poly
          ? `<div class="dz-title"><b>${esc(z.name)}</b> <span class="chip" title="Граница района — с карты: гость с отмеченной точкой попадёт в него сам">по карте</span></div>`
          : `<input class="f-dz dz-name" data-k="name" id="f-dz-${esc(z.id)}-name" maxlength="40" value="${esc(z.name)}" placeholder="Название района, например «Центр»" aria-label="Название района">`}
        <button class="btn btn-ghost f-dz-del" data-z="${esc(z.id)}" style="width:auto;color:var(--danger)" aria-label="Убрать район «${esc(z.name)}»">✕</button>
      </div>
      <div class="dz-grid">
        <label class="field"><span>Доставка, ₽</span><input class="f-dz" data-k="fee" id="f-dz-${esc(z.id)}-fee" type="number" inputmode="numeric" min="0" step="10" value="${num(z.fee)}" placeholder="${f.fee}"></label>
        <label class="field"><span>Мин. заказ, ₽</span><input class="f-dz" data-k="minOrder" id="f-dz-${esc(z.id)}-minOrder" type="number" inputmode="numeric" min="0" step="50" value="${num(z.minOrder)}" placeholder="${f.minOrder || 'нет'}"></label>
        <label class="field"><span>Бесплатно от, ₽</span><input class="f-dz" data-k="freeFrom" id="f-dz-${esc(z.id)}-freeFrom" type="number" inputmode="numeric" min="0" step="100" value="${num(z.freeFrom)}" placeholder="${f.freeFrom || 'никогда'}"></label>
        <label class="field"><span>Время, мин</span><input class="f-dz" data-k="etaMin" id="f-dz-${esc(z.id)}-etaMin" type="number" inputmode="numeric" min="10" max="600" step="5" value="${num(z.etaMin)}" placeholder="${f.etaMin}"></label>
      </div>
    </div>`;
  const pay = f.payAtDoor;
  const preview = [
    f.fee ? `доставка ${dlvRub(f.fee)}` : 'доставка бесплатно',
    f.freeFrom ? `бесплатно от ${dlvRub(f.freeFrom)}` : '',
    f.minOrder ? `минимальный заказ ${dlvRub(f.minOrder)}` : '',
    `привезём за ~${f.etaMin} мин`,
  ].filter(Boolean).join(' · ');
  return `
    <div class="card">
      <label class="row" style="gap:8px;align-items:center;margin:0 0 6px"><input type="checkbox" id="f-dl-enabled" style="width:auto" ${S.deliveryEnabled ? 'checked' : ''}>
        <span><b>Принимаем доставку и самовывоз из приложения гостя</b></span></label>
      <p class="small muted" style="margin:0">Выключено — гость не сможет оформить заказ на доставку в приложении.</p>
    </div>
    <h2>Цена доставки</h2>
    <div class="card">
      <div class="row" style="gap:12px;flex-wrap:wrap">
        <label class="field" style="flex:1 1 150px"><span>Стоимость доставки, ₽</span><input id="f-dl-fee" type="number" min="0" step="10" value="${f.fee}"></label>
        <label class="field" style="flex:1 1 150px"><span>Бесплатно от суммы, ₽</span><input id="f-dl-free" type="number" min="0" step="100" value="${f.freeFrom || ''}" placeholder="никогда"></label>
        <label class="field" style="flex:1 1 150px"><span>Минимальный заказ, ₽</span><input id="f-dl-min" type="number" min="0" step="50" value="${f.minOrder || ''}" placeholder="без минимума"></label>
        <label class="field" style="flex:1 1 150px"><span>Время доставки, мин</span><input id="f-dl-eta" type="number" min="10" max="600" step="5" value="${f.etaMin}"></label>
      </div>
      <div class="small" style="margin-top:4px">Гость увидит: <b id="f-dl-preview">${esc(preview)}</b></div>
      ${S.preset ? `<div class="row" style="gap:10px;flex-wrap:wrap;align-items:center;margin-top:10px">
        <button class="btn btn-ghost" id="f-dl-preset" style="width:auto">Подставить цены: ${esc(S.preset.name)}</button>
        <span class="small muted" style="flex:1 1 240px">Ориентир для региона: доставка ${dlvRub(S.preset.fee)} (до ${S.preset.baseKm} км), дальше ${dlvRub(S.preset.perKm)} за км, бесплатно от ${dlvRub(S.preset.freeFrom)}. Подставит в поля — цены можно поправить и сохранить.</span></div>` : ''}
    </div>
    <h2>Цена по расстоянию</h2>
    <div class="card">
      <label class="row" style="gap:8px;align-items:center;margin:0 0 8px"><input type="checkbox" id="f-dl-km-on" style="width:auto" ${f.byKm && f.byKm.on ? 'checked' : ''}>
        <span><b>Считать доставку по километрам</b></span></label>
      <div class="row" style="gap:12px;flex-wrap:wrap">
        <label class="field" style="flex:1 1 150px"><span>Км в базовой цене</span><input id="f-dl-km-base" type="number" min="0" max="100" step="0.5" value="${f.byKm ? f.byKm.baseKm : 3}"></label>
        <label class="field" style="flex:1 1 150px"><span>За каждый км дальше, ₽</span><input id="f-dl-km-per" type="number" min="0" max="1000" step="5" value="${f.byKm ? f.byKm.perKm : 30}"></label>
        <label class="field" style="flex:1 1 150px"><span>Не дальше, км</span><input id="f-dl-km-max" type="number" min="0" max="100" step="0.5" value="${f.byKm && f.byKm.maxKm ? f.byKm.maxKm : ''}" placeholder="без предела"></label>
      </div>
      <p class="small muted" style="margin:8px 0 0">Гость нажимает «Отметить, где я» — путь от заведения считается по дорогам на нашей карте, и цена сразу встаёт в счёт: базовая цена плюс доплата за километры сверх включённых. Если гость точку не отметил — действует базовая цена или район.
      ${S.venuePos ? '' : ' <b>Пока не работает:</b> у точки нет места на карте — оно появится само после трёх заказов, которые курьер заберёт в заведении.'}</p>
    </div>
    <h2>Цены блюд в доставке</h2>
    <div class="card">
      <div class="row" style="gap:12px;flex-wrap:wrap;align-items:flex-end">
        <label class="field" style="flex:0 1 220px;margin:0"><span>Наценка на блюда в доставке, %</span><input id="f-dl-markup" type="number" min="0" max="100" step="0.5" value="${f.markupPct || ''}" placeholder="0 — как в зале"></label>
        <span class="small muted" id="f-dl-markup-ex" style="flex:1 1 220px">${f.markupPct ? `Например, блюдо за 500 ₽ в доставке — ${dlvRub(Math.ceil(500 * (100 + f.markupPct) / 100 - 1e-9))}` : 'Цены в доставке — как в зале'}</span>
      </div>
      <p class="small muted" style="margin:8px 0 0">Как в агрегаторах: доставка дороже упаковкой и временем. Гость видит цены доставки при оформлении — до заказа, с пометкой. Своя цена для отдельной позиции — во вкладке «Что доставляем». Самовывоз и зал — без наценки. Заказы, которые касса оформляет по телефону, пока — по ценам зала.</p>
    </div>
    ${dlvAreaHtml(st)}
    <h2>Районы доставки</h2>
    <div class="card">
      <p class="small muted" style="margin-top:0">Необязательно. Отметьте районы города выше — или добавьте свой район по названию. Гость, отметивший точку «Где я», попадает в свой район сам; без точки — выбирает район из списка. Пустое поле — как базовая цена. Старые версии приложения гостя районов не знают — для них базовая цена, её назовут при звонке.</p>
      ${f.zones.length ? `<div class="dz-list">${f.zones.map(zoneRow).join('')}</div>` : '<p class="small muted">Районов нет — для всех адресов действует базовая цена.</p>'}
      <button class="btn btn-ghost" id="f-dz-add" style="width:auto">+ Свой район по названию</button>
    </div>
    <h2>Оплата при получении</h2>
    <div class="card">
      <label class="row" style="gap:8px;align-items:center;margin:4px 0"><input type="checkbox" id="f-dl-cash" style="width:auto" ${pay.cash ? 'checked' : ''}> Наличными курьеру</label>
      <label class="row" style="gap:8px;align-items:center;margin:4px 0"><input type="checkbox" id="f-dl-card" style="width:auto" ${pay.card ? 'checked' : ''}> Картой — у курьера свой терминал</label>
      <label class="row" style="gap:8px;align-items:flex-start;margin:4px 0"><input type="checkbox" id="f-dl-qr" style="width:auto;margin-top:3px" ${pay.qr && S.bankConnected ? 'checked' : ''} ${S.bankConnected ? '' : 'disabled'}> <span>По QR с телефона курьера (СБП, банк заведения)${S.bankConnected ? '' : ' — <span class="muted">подключите банк: Настройки → Интеграции</span>'}</span></label>
      <p class="small" style="border-left:3px solid var(--primary);padding-left:10px;line-height:1.55;margin-bottom:0">
        <b>Чек (54-ФЗ).</b> «Доставка» встаёт в чек отдельной позицией — услуга, без скидок. При оплате курьеру чек нужен <b>в момент оплаты</b>:
        курьер отмечает оплату — касса сразу получает сигнал «пробейте чек», гостю уходит электронный чек. Распечатать чек заранее нельзя.
        Оплаченный онлайн заказ: чек «предоплата 100%» при оплате и «полный расчёт» при вручении.</p>
    </div>
    <h2>Telegram</h2>
    <div class="card">
      <label class="row" style="gap:8px;align-items:center;margin:4px 0"><input type="checkbox" id="f-dl-link" style="width:auto" ${f.courierLink ? 'checked' : ''}> Кнопка «Ссылка курьеру» в карточке — для курьеров без приложения</label>
      <label class="row" style="gap:8px;align-items:center;margin:4px 0"><input type="checkbox" id="f-dl-live" style="width:auto" ${f.liveInTelegram ? 'checked' : ''}> Показывать курьера на карте в чате Telegram</label>
      <p class="small muted" style="margin:4px 0 0">Карта в Telegram передаёт координаты курьера на серверы мессенджера за рубежом — включайте, только если курьер согласен. Карта на странице адреса и в кабинете — на нашем сервере в России.</p>
    </div>
    ${S.chain ? `<label class="row" style="gap:8px;align-items:center;margin:12px 0"><input type="checkbox" id="f-dl-all" style="width:auto"> Применить ко всем точкам сети (цена, районы, наценка, оплата, Telegram)</label>` : ''}
    <div id="f-dl-price-msg" class="small" style="margin:8px 0"></div>
    <button class="btn btn-primary" id="f-dl-price-save" style="width:auto">Сохранить</button>`;
}

function dlvServicesHtml(st) {
  const V = st.services;
  if (!V) return '<div class="spinner"></div>';
  if (V.error) return dlvErrorHtml(V.error);
  const HOW = {
    yandex: 'Личный кабинет Яндекс Доставки для бизнеса → «Интеграция» → «Получить токен». Нужен договор с Яндекс Доставкой.',
    dostavista: 'Личный кабинет Достависты для бизнеса → «API» → «Токен». Нужен договор с Доставистой.',
  };
  const block = (scope, label) => Object.keys(DLV_PROVIDER).map((p) => {
    const c = (V[scope] || {})[p] || {};
    const id = `${scope}-${p}`;
    return `<div class="card">
      <div class="row" style="justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap">
        <b>${esc(DLV_PROVIDER[p])}${label}</b>
        ${c.connected ? `<span class="small" style="color:${c.enabled ? 'var(--success, #15803d)' : 'var(--muted)'}">${c.enabled ? '● подключена' : 'выключена'} · ключ ${esc(c.mask)}</span>` : '<span class="small muted">не подключена</span>'}
      </div>
      <p class="small muted" style="margin:6px 0">${HOW[p]}</p>
      <label class="field"><span>${c.connected ? 'Новый ключ (пусто — оставить прежний)' : 'Ключ (токен) API'}</span><input id="f-ds-token-${id}" type="password" autocomplete="off" spellcheck="false" placeholder="${c.connected ? '••••••••' : 'Вставьте токен'}"></label>
      ${p === 'yandex' ? `<label class="field"><span>Тариф</span><select id="f-ds-class-${id}">
        <option value="courier" ${c.taxiClass !== 'express' ? 'selected' : ''}>Курьер — пешком или на машине, дешевле</option>
        <option value="express" ${c.taxiClass === 'express' ? 'selected' : ''}>Экспресс — на машине, быстрее</option></select></label>` : ''}
      ${c.connected ? `<label class="row small" style="gap:6px;align-items:center;margin:4px 0 8px"><input type="checkbox" id="f-ds-on-${id}" style="width:auto" ${c.enabled ? 'checked' : ''}> Вызывать курьеров этой службы</label>` : ''}
      <div class="row" style="gap:8px;flex-wrap:wrap">
        <button class="btn btn-primary f-ds-save" data-p="${p}" data-scope="${scope}" style="width:auto">${c.connected ? 'Сохранить' : 'Подключить'}</button>
        ${c.connected ? `<button class="btn btn-ghost f-ds-del" data-p="${p}" data-scope="${scope}" style="width:auto">Удалить ключ</button>` : ''}
      </div>
    </div>`;
  }).join('');
  return `
    <div class="card small" style="line-height:1.6">
      Не хватает своих курьеров — вызовите курьера службы прямо из «Сейчас»: кнопка «🚕 Курьер службы» у заказа покажет цену, вызов — одним нажатием.
      Статус и место курьера службы видят касса, чат-бот, кабинет и гость на карте — как у своего курьера. Курьер службы деньги за еду не берёт: такой заказ гость оплачивает онлайн.
      Ключ хранится только зашифрованным, его не видно даже в кабинете. Имя, телефон и адрес гостя уходят службе — она в России и везёт заказ по вашему договору с ней.
    </div>
    <h2>Для этой точки</h2>
    ${block('point', '')}
    ${V.chain ? `<h2>Для всей сети</h2><p class="small muted">Один договор на сеть: адрес забора у каждой точки свой. Ключ точки, если он есть, важнее ключа сети.</p>${block('chain', ' · вся сеть')}` : ''}`;
}

function dlvMenuHtml(st) {
  const S = st.settings;
  if (!S) return '<div class="spinner"></div>';
  if (S.error) return dlvErrorHtml(S.error);
  const E = st.menuEdits;
  const catOff = (c) => (c.id in E.cats ? E.cats[c.id] : c.off);
  const itemOff = (i) => (i.id in E.items ? E.items[i.id] : i.off);
  const q = st.menuFilter.trim().toLowerCase();
  const cats = [...S.menu.categories, { id: '', name: 'Без категории', off: false, virtual: true }];
  const P = E.prices || (E.prices = {});
  const ownOf = (i) => (i.id in P ? P[i.id] : i.deliveryPrice);
  const mk = Number(S.settings && S.settings.markupPct) || 0;
  const autoPrice = (i) => (mk ? Math.ceil(Math.round(i.price * (100 + mk)) / 100 - 1e-9) : i.price);
  const changes = Object.keys(E.items).length + Object.keys(E.cats).length + Object.keys(P).length;
  const total = S.menu.items.filter((i) => !i.law).length;
  const yes = S.menu.items.filter((i) => !i.law && !itemOff(i) && !catOff(cats.find((c) => c.id === i.categoryId) || { off: false })).length;
  const blocks = cats.map((c) => {
    const items = S.menu.items.filter((i) => (c.virtual ? !S.menu.categories.some((x) => x.id === i.categoryId) : i.categoryId === c.id) && (!q || i.name.toLowerCase().includes(q)));
    if (!items.length) return '';
    const off = !c.virtual && catOff(c);
    return `<div class="card">
      <div class="row" style="gap:10px;align-items:center;justify-content:space-between;flex-wrap:wrap">
        <b>${esc(c.name)}</b>
        ${c.virtual ? '' : `<label class="row small" style="gap:6px;align-items:center"><input type="checkbox" class="f-dm-cat" data-id="${esc(c.id)}" style="width:auto" ${off ? '' : 'checked'}> доставляем категорию</label>`}
      </div>
      <div style="margin-top:6px">${items.map((i) => `<label class="row" style="gap:8px;align-items:center;padding:6px 0;border-top:1px solid var(--border);${off || i.law ? 'opacity:.55' : ''}">
          <input type="checkbox" class="f-dm-item" data-id="${esc(i.id)}" style="width:auto" ${i.law ? 'disabled' : !itemOff(i) ? 'checked' : ''} ${off ? 'disabled' : ''}>
          <span style="flex:1">${esc(i.name)}${i.stop ? ' <span class="small muted">(в стоп-листе)</span>' : ''}</span>
          ${i.law ? '<span class="small muted" style="white-space:nowrap">нельзя по закону</span>' : `<span class="small muted" style="white-space:nowrap">${dlvRub(i.price)}</span>
          <input class="f-dm-price" data-id="${esc(i.id)}" type="number" min="1" step="1" inputmode="decimal" aria-label="Цена «${esc(i.name)}» в доставке"
            style="width:96px;padding:6px 8px" value="${ownOf(i) ? ownOf(i) : ''}" placeholder="${dlvRub(autoPrice(i))}" title="Своя цена в доставке; пусто — цена зала${mk ? ` + ${mk} %` : ''}" ${off || itemOff(i) ? 'disabled' : ''}>`}</label>`).join('')}</div>
    </div>`;
  }).join('');
  return `
    <div class="card small" style="line-height:1.6">
      Доставляем <b>${yes}</b> из ${total} позиций. Снимите галочку — гость увидит «Не доставляем» и сможет заказать это только с собой или в зале.
      Табак, кальяны и алкоголь доставлять нельзя по закону (ст. 19 закона № 15-ФЗ, ст. 16 закона № 171-ФЗ) — они выключены всегда.
      <br>Справа — <b>цена в доставке</b>: пусто — цена зала${mk ? ` + наценка ${String(mk).replace('.', ',')} %` : ''} (серым — какой она будет), число — своя цена позиции.
    </div>
    <label class="field"><span>Поиск по меню</span><input id="f-dm-filter" value="${esc(st.menuFilter)}" placeholder="Название позиции"></label>
    ${blocks || '<p class="small muted">Ничего не нашлось.</p>'}
    <div style="position:sticky;bottom:12px;margin-top:10px">
      <button class="btn btn-primary" id="f-dm-save" style="width:auto" ${changes ? '' : 'disabled'}>${changes ? `Сохранить изменения (${changes})` : 'Изменений нет'}</button>
    </div>`;
}

function dlvReportHtml(st) {
  const R = st.report;
  const day = st.reportDay || (st.list && st.list.day) || '';
  const head = `<div class="card row" style="gap:12px;align-items:flex-end;flex-wrap:wrap">
      <label class="field" style="margin:0"><span>Рабочие сутки (с 06:00)</span><input id="f-dr-day" type="date" value="${esc(day)}"></label>
      <button class="btn btn-ghost" id="f-dr-load" style="width:auto">Показать</button></div>`;
  if (!R) return `${head}<div class="spinner"></div>`;
  if (R.error) return head + dlvErrorHtml(R.error);
  if (!R.rows.length) return `${head}<div class="card"><p class="small muted" style="margin:0">В этот день доставок курьерами приложения не было.</p></div>`;
  const sum = (k) => R.rows.reduce((a, r) => a + (Number(r[k]) || 0), 0);
  const RES = { done: 'вручён', returned: 'вернул', cancelled: 'отменён', active: 'в работе' };
  return `${head}
    <div class="card" style="padding:6px 8px"><div style="overflow-x:auto"><table class="table">
      <thead><tr><th>Курьер</th><th>Доставок</th><th>Не удалось</th><th>Км</th><th>Среднее время</th><th>Заработок</th><th>Наличные</th></tr></thead>
      <tbody>${R.rows.map((r) => `<tr><td><b>№${r.no}</b> · ${esc(r.name)}</td><td>${r.trips}</td><td>${r.failed || '—'}</td>
        <td>${String(r.km).replace('.', ',')}</td><td>${r.avgMin ? `${r.avgMin} мин` : '—'}</td><td>${dlvRub(r.earned)}</td><td>${dlvRub(r.cash)}</td></tr>`).join('')}
        <tr><td><b>Итого</b></td><td><b>${sum('trips')}</b></td><td>${sum('failed') || '—'}</td><td>${String(Math.round(sum('km') * 100) / 100).replace('.', ',')}</td><td></td><td><b>${dlvRub(sum('earned'))}</b></td><td><b>${dlvRub(sum('cash'))}</b></td></tr></tbody>
    </table></div></div>
    ${R.rows.map((r) => `<details class="card"><summary><b>№${r.no} · ${esc(r.name)}</b> — поездки (${r.list.length})</summary>
      <div style="overflow-x:auto;margin-top:8px"><table class="table"><thead><tr><th>Заказ</th><th>Взял</th><th>Забрал</th><th>Вручил</th><th>Км</th><th>Оплата</th><th>Итог</th></tr></thead>
      <tbody>${r.list.map((x) => `<tr><td>№${esc(x.orderNo)}${x.point ? `<div class="small muted">${esc(x.point)}</div>` : ''}</td><td>${dlvTime(x.takenAt)}</td><td>${dlvTime(x.pickedAt)}</td><td>${dlvTime(x.doneAt)}</td>
        <td>${String(x.km).replace('.', ',')}</td><td class="small">${x.payment ? `${{ cash: 'наличные', card: 'карта', online: 'онлайн', prepaid: 'оплачен' }[x.payment.method] || x.payment.method}${x.payment.amount ? ` ${dlvRub(x.payment.amount)}` : ''}` : '—'}</td>
        <td class="small">${RES[x.result] || esc(x.result)}${x.fail ? ` · ${esc(x.fail)}` : ''}</td></tr>`).join('')}</tbody></table></div></details>`).join('')}`;
}

function bindDeliveryTab(tenantId, redraw) {
  const st = dlvStateOf(tenantId);
  if (st.sub === 'now') dlvMountMap();
  const alive = () => !!$('f-dl-root');
  const loadList = async (quiet) => {
    try {
      const r = await callSaasGateway('courierAdminList', { tenantId });
      st.list = r.data;
    } catch (e) {
      if (!quiet || !st.list) st.list = { error: e.message || 'Не удалось загрузить курьеров' };
    }
    if (alive()) redraw();
  };
  const loadSettings = async () => {
    try {
      const r = await callSaasGateway('deliverySettings', { tenantId });
      st.settings = r.data;
      st.form = JSON.parse(JSON.stringify(r.data.settings));
      st.menuEdits = { items: {}, cats: {} };
    } catch (e) {
      st.settings = { error: e.message || 'Не удалось загрузить настройки доставки' };
    }
    if (alive()) redraw();
  };
  const loadReport = async () => {
    try {
      const r = await callSaasGateway('courierAdminReport', { tenantId, day: st.reportDay });
      st.report = r.data;
      st.reportDay = r.data.day;
    } catch (e) {
      st.report = { error: e.message || 'Не удалось загрузить отчёт' };
    }
    if (alive()) redraw();
  };
  const needList = ['now', 'couriers'].includes(st.sub) || (st.sub === 'report' && !st.reportDay);
  if (needList && st.list === null) { st.list = undefined; loadList(); }
  if (['price', 'menu'].includes(st.sub) && st.settings === null) { st.settings = undefined; loadSettings(); }
  if (st.sub === 'services' && !st.services) {
    st.services = undefined;
    callSaasGateway('deliveryServices', { tenantId })
      .then((r) => { st.services = r.data; })
      .catch((e) => { st.services = { error: e.message || 'Не удалось загрузить' }; })
      .finally(() => { if (alive()) redraw(); });
  }
  if (st.sub === 'report' && st.report === null && (st.reportDay || (st.list && st.list.day))) { st.report = undefined; loadReport(); }
  // «Сейчас» — живое: раз в 15 секунд, пока раздел открыт.
  if (!st.timer) {
    st.timer = setInterval(() => {
      if (!alive()) { clearInterval(st.timer); st.timer = null; return; }
      if (document.visibilityState === 'visible' && st.sub === 'now' && !document.querySelector('.f-dl-assign:focus')) loadList(true);
    }, 15000);
  }

  document.querySelectorAll('.f-dl-sub').forEach((b) => { b.onclick = () => { st.sub = b.dataset.sub; st.editing = null; redraw(); }; });
  document.querySelectorAll('.f-dl-retry').forEach((b) => { b.onclick = () => { st.list = null; st.settings = null; st.report = null; redraw(); }; });
  const call = async (name, data, okText) => {
    try {
      const r = await callSaasGateway(name, { tenantId, ...data });
      if (okText) toast(okText);
      return r.data;
    } catch (e) {
      toast(e.message || 'Не получилось');
      return null;
    }
  };

  // ----- Сейчас: назначить / снять курьера
  document.querySelectorAll('.f-dl-assign').forEach((sel) => {
    sel.onchange = async () => {
      sel.disabled = true;
      const ok = await call('courierAdminAssign', { t: sel.dataset.t, s: sel.dataset.s, courierId: sel.value || null }, sel.value ? 'Курьер назначен — заказ у него в приложении' : 'Курьер снят — заказ снова свободен');
      if (!ok) sel.disabled = false;
      loadList(true);
    };
  });

  // ----- Сейчас: курьер службы доставки
  document.querySelectorAll('.f-dx-quote').forEach((b) => {
    b.onclick = async () => {
      st.extQuote = { t: b.dataset.t, s: b.dataset.s, no: b.dataset.no, loading: true };
      redraw();
      try {
        const r = await callSaasGateway('deliveryExtQuote', { tenantId: b.dataset.t, sessionId: b.dataset.s });
        st.extQuote = { ...st.extQuote, loading: false, ...r.data };
      } catch (e) {
        st.extQuote = { ...st.extQuote, loading: false, error: e.message || 'Службы не ответили' };
      }
      if (alive()) redraw();
    };
  });
  if (document.querySelector('.f-dx-close')) document.querySelector('.f-dx-close').onclick = () => { st.extQuote = null; redraw(); };
  document.querySelectorAll('.f-dx-call').forEach((b) => {
    b.onclick = async () => {
      const Q = st.extQuote;
      b.disabled = true;
      const unpaidOk = !!($('f-dx-unpaid') && $('f-dx-unpaid').checked);
      const ok = await call('deliveryExtCall', { tenantId: Q.t, sessionId: Q.s, provider: b.dataset.p, quoted: Number(b.dataset.price) || 0, unpaidOk }, 'Курьер вызван — статус обновится сам');
      if (ok) { st.extQuote = null; loadList(true); } else b.disabled = false;
    };
  });
  document.querySelectorAll('.f-dx-approve').forEach((b) => {
    b.onclick = async () => { b.disabled = true; await call('deliveryExtApprove', { tenantId: b.dataset.t, sessionId: b.dataset.s }, 'Вызов подтверждён'); loadList(true); };
  });
  document.querySelectorAll('.f-dx-cancel').forEach((b) => {
    b.onclick = async () => {
      if (!(await uiConfirm('Отменить вызов курьера службы?'))) return;
      b.disabled = true;
      let r = await call('deliveryExtCancel', { tenantId: b.dataset.t, sessionId: b.dataset.s });
      if (r && r.paid && (await uiConfirm(r.message))) r = await call('deliveryExtCancel', { tenantId: b.dataset.t, sessionId: b.dataset.s, confirmPaid: true });
      if (r && r.ok) toast('Вызов отменён — заказ снова ждёт курьера');
      loadList(true);
    };
  });

  // ----- Службы доставки: ключи
  document.querySelectorAll('.f-ds-save').forEach((b) => {
    b.onclick = async () => {
      const id = `${b.dataset.scope}-${b.dataset.p}`;
      const token = ($(`f-ds-token-${id}`) || {}).value || '';
      const cls = $(`f-ds-class-${id}`);
      const on = $(`f-ds-on-${id}`);
      b.disabled = true;
      const ok = await call('deliveryServicesSave', {
        provider: b.dataset.p, token: token.trim(), forChain: b.dataset.scope === 'chain',
        ...(cls ? { taxiClass: cls.value } : {}), enabled: on ? on.checked : true,
      }, token.trim() ? 'Ключ проверен и сохранён' : 'Сохранено');
      b.disabled = false;
      if (ok) { st.services = null; st.list = null; redraw(); }
    };
  });
  document.querySelectorAll('.f-ds-del').forEach((b) => {
    b.onclick = async () => {
      if (!(await uiConfirm(`Удалить ключ ${DLV_PROVIDER[b.dataset.p]}?`))) return;
      const ok = await call('deliveryServicesSave', { provider: b.dataset.p, remove: true, forChain: b.dataset.scope === 'chain' }, 'Ключ удалён');
      if (ok) { st.services = null; st.list = null; redraw(); }
    };
  });

  // ----- Курьеры
  if ($('f-dl-new')) $('f-dl-new').onclick = () => { st.editing = 'new'; redraw(); setTimeout(() => { if ($('f-dl-name')) $('f-dl-name').focus(); }, 0); };
  if ($('f-dl-cancel')) $('f-dl-cancel').onclick = () => { st.editing = null; redraw(); };
  document.querySelectorAll('.f-dl-edit').forEach((b) => { b.onclick = () => { st.editing = b.dataset.id; redraw(); }; });
  if ($('f-dl-save')) {
    $('f-dl-save').onclick = async () => {
      const msg = $('f-dl-form-msg');
      const fail = (text) => { msg.textContent = text; msg.style.color = 'var(--danger)'; };
      const editing = st.editing === 'new' ? null : st.editing;
      const tr = document.querySelector('input[name="f-dl-tr"]:checked');
      const courier = {
        ...(editing ? { id: editing } : {}),
        name: $('f-dl-name').value.trim(),
        email: $('f-dl-email').value.trim().toLowerCase(),
        phone: $('f-dl-phone').value.trim(),
        transport: tr ? tr.value : '',
        points: [...document.querySelectorAll('.f-dl-pt:checked')].map((x) => x.value),
      };
      if (courier.name.length < 2) return fail('Укажите имя курьера');
      if (!/^[^\s@<>,;]{1,64}@[^\s@<>,;]{1,190}\.[^\s@<>,;.]{2,24}$/.test(courier.email)) return fail('Проверьте email курьера');
      if (!courier.transport) return fail('Выберите транспорт');
      $('f-dl-save').disabled = true;
      try {
        const r = await callSaasGateway('courierAdminSave', { tenantId, courier });
        st.editing = null;
        toast(editing ? 'Сохранено' : r.data.welcomed ? `Курьер №${r.data.no} добавлен — приглашение ушло на ${courier.email}` : `Курьер №${r.data.no} добавлен. Письмо не ушло — нажмите «Отправить приглашение ещё раз»`);
        await loadList(true);
      } catch (e) {
        fail(e.message || 'Не удалось сохранить');
        $('f-dl-save').disabled = false;
        if (e.code === 'COURIER_LIMIT_EXCEEDED') loadList(true);
      }
    };
  }
  document.querySelectorAll('.f-dl-welcome').forEach((b) => {
    b.onclick = async () => {
      const c = st.list.couriers.find((x) => x.id === b.dataset.id);
      b.disabled = true;
      if (await call('courierAdminWelcome', { courierId: c.id }, `Письмо отправлено на ${c.email}`)) loadList(true);
      else b.disabled = false;
    };
  });
  document.querySelectorAll('.f-dl-enable').forEach((b) => {
    b.onclick = async () => {
      const c = st.list.couriers.find((x) => x.id === b.dataset.id);
      const on = b.dataset.on === '1';
      if (!on && !(await uiConfirm(`Заблокировать курьера №${c.no} · ${c.name}? Он сразу выйдет из приложения, а заказы, которые он ещё не забрал, снова станут свободными. Место в лимите тарифа освободится.`))) return;
      b.disabled = true;
      if (await call('courierAdminEnable', { courierId: c.id, enabled: on }, on ? 'Курьер снова активен — он может войти по почте' : 'Курьер заблокирован')) loadList(true);
      else b.disabled = false;
    };
  });
  document.querySelectorAll('.f-dl-forget').forEach((b) => {
    b.onclick = async () => {
      const c = st.list.couriers.find((x) => x.id === b.dataset.id);
      if (!(await uiConfirm(`Удалить имя, почту и телефон курьера №${c.no}? Это нельзя отменить. Поездки в отчётах останутся за номером курьера.`))) return;
      if (await call('courierAdminForget', { courierId: c.id }, 'Данные курьера удалены')) loadList(true);
    };
  });
  document.querySelectorAll('.f-dl-cash').forEach((b) => {
    b.onclick = async () => {
      const c = st.list.couriers.find((x) => x.id === b.dataset.id);
      const raw = (await uiPrompt(`Сколько наличных сдал курьер №${c.no}? На руках: ${dlvRub(c.cashOnHand)}`, String(c.cashOnHand)));
      if (raw === null) return;
      const amount = Number(String(raw).replace(',', '.').replace(/[^\d.]/g, ''));
      if (await call('courierAdminCash', { courierId: c.id, amount }, `Принято ${dlvRub(amount)}`)) loadList(true);
    };
  });
  document.querySelectorAll('input[name="f-dl-dispatch"]').forEach((r) => { r.onchange = () => { st.dispatchDraft = r.value; }; });
  if ($('f-dl-rates')) {
    $('f-dl-rates').onclick = async () => {
      const d = document.querySelector('input[name="f-dl-dispatch"]:checked');
      const dispatch = d ? d.value : 'pool';
      if (await call('courierAdminRates', { ratePerTrip: Number($('f-dl-rate-trip').value) || 0, ratePerKm: Number($('f-dl-rate-km').value) || 0, dispatch }, dispatch === 'manual' ? 'Сохранено: заказы назначает администратор' : 'Сохранено: курьеры берут заказы сами')) {
        st.dispatchDraft = null;
        loadList(true);
      }
    };
  }

  // ----- Цена и районы: форма живёт в st.form, поля — по id района (строки не путаются при удалении)
  const syncForm = () => {
    if (!st.form || !$('f-dl-fee')) return;
    const n = (id) => { const v = $(id).value.trim(); return v === '' ? 0 : Number(v); };
    st.form.fee = n('f-dl-fee');
    st.form.freeFrom = n('f-dl-free');
    st.form.minOrder = n('f-dl-min');
    st.form.etaMin = n('f-dl-eta') || 60;
    st.form.payAtDoor = { cash: $('f-dl-cash').checked, card: $('f-dl-card').checked, qr: $('f-dl-qr').checked };
    st.form.courierLink = $('f-dl-link').checked;
    st.form.liveInTelegram = $('f-dl-live').checked;
    st.form.markupPct = n('f-dl-markup');
    if ($('f-dl-km-on')) st.form.byKm = { on: $('f-dl-km-on').checked, baseKm: n('f-dl-km-base'), perKm: n('f-dl-km-per'), maxKm: n('f-dl-km-max') };
    document.querySelectorAll('.f-dz').forEach((inp) => {
      const z = st.form.zones.find((x) => x.id === inp.closest('[data-z]').dataset.z);
      if (!z) return;
      const v = inp.value.trim();
      z[inp.dataset.k] = inp.dataset.k === 'name' ? v : v === '' ? null : Number(v);
    });
  };
  if ($('f-dl-fee')) {
    const updatePreview = () => {
      syncForm();
      const f = st.form;
      const el = $('f-dl-preview');
      if (el) el.textContent = [f.fee ? `доставка ${dlvRub(f.fee)}` : 'доставка бесплатно', f.freeFrom ? `бесплатно от ${dlvRub(f.freeFrom)}` : '', f.minOrder ? `минимальный заказ ${dlvRub(f.minOrder)}` : '', `привезём за ~${f.etaMin} мин`].filter(Boolean).join(' · ');
    };
    ['f-dl-fee', 'f-dl-free', 'f-dl-min', 'f-dl-eta'].forEach((id) => { $(id).oninput = updatePreview; });
    if ($('f-dl-markup')) {
      $('f-dl-markup').oninput = () => {
        const v = Math.min(100, Math.max(0, Math.round((Number($('f-dl-markup').value) || 0) * 2) / 2));
        $('f-dl-markup-ex').textContent = v ? `Например, блюдо за 500 ₽ в доставке — ${dlvRub(Math.ceil(500 * (100 + v) / 100 - 1e-9))}` : 'Цены в доставке — как в зале';
      };
    }
  }
  if ($('f-dl-preset')) {
    $('f-dl-preset').onclick = () => {
      syncForm();
      const p = st.settings.preset;
      Object.assign(st.form, { fee: p.fee, freeFrom: p.freeFrom, minOrder: p.minOrder, etaMin: p.etaMin, byKm: { on: !!st.settings.venuePos, baseKm: p.baseKm, perKm: p.perKm, maxKm: p.maxKm } });
      redraw();
      toast(`Подставлены цены: ${p.name}. Проверьте и нажмите «Сохранить»`);
    };
  }
  if ($('f-dz-add')) $('f-dz-add').onclick = () => { syncForm(); st.form.zones.push({ id: `n${Date.now().toString(36)}${dlvSeq++}`, name: '', fee: null, minOrder: null, freeFrom: null, etaMin: null }); redraw(); };
  document.querySelectorAll('.f-dz-del').forEach((b) => { b.onclick = () => { syncForm(); st.form.zones = st.form.zones.filter((z) => z.id !== b.dataset.z); redraw(); }; });

  // ----- Место заведения и районы города
  const districtById = (id) => ((st.districts && st.districts.list) || []).find((d) => d.id === id);
  const setDistrict = (id, want) => {
    const d = districtById(id);
    if (!d) return;
    const has = st.form.zones.some((z) => z.osm === id);
    if (want === undefined) want = !has;
    if (want && !has) {
      st.form.zones.push({ id: `d${id}`.slice(0, 32), name: d.name.slice(0, 40), osm: id, poly: d.rings, fee: null, minOrder: null, freeFrom: null, etaMin: null });
    } else if (!want && has) {
      st.form.zones = st.form.zones.filter((z) => z.osm !== id);
    }
  };
  if (st.sub === 'price' && st.settings && !st.settings.error && st.form && $('dlvAreaMap')) {
    dlvAreaMount(st,
      (id) => { syncForm(); setDistrict(id); redraw(); },
      (lat, lng) => { syncForm(); st.posPending = { lat, lng }; redraw(); });
    if (st.settings.venuePos && !st.districts) dlvLoadDistricts(st, redraw);
  }
  if ($('f-dd-load')) $('f-dd-load').onclick = () => dlvLoadDistricts(st, redraw);
  if ($('f-dd-q')) {
    $('f-dd-q').oninput = (e) => {
      st.districts.q = e.target.value;
      const pos = e.target.selectionStart;
      syncForm();
      redraw();
      const el = $('f-dd-q');
      if (el) { el.focus(); try { el.setSelectionRange(pos, pos); } catch (_) {} }
    };
  }
  if ($('f-dd-km')) $('f-dd-km').onchange = (e) => { syncForm(); st.districts.km = Number(e.target.value) || 10; dlvLoadDistricts(st, redraw); };
  document.querySelectorAll('.f-dd').forEach((cb) => { cb.onchange = () => { syncForm(); setDistrict(cb.dataset.id, cb.checked); redraw(); }; });
  document.querySelectorAll('.f-dd-near').forEach((b) => {
    b.onclick = () => {
      syncForm();
      const km = Number(b.dataset.km);
      const pick = ((st.districts && st.districts.list) || []).filter((d) => d.here || d.km <= km);
      pick.forEach((d) => setDistrict(d.id, true));
      toast(`Отмечено районов: ${pick.length}. Проверьте цены и нажмите «Сохранить»`);
      redraw();
    };
  });
  if ($('f-dd-none')) $('f-dd-none').onclick = () => { syncForm(); st.form.zones = st.form.zones.filter((z) => !z.osm); redraw(); };
  if ($('f-dl-pos-save')) {
    $('f-dl-pos-save').onclick = async () => {
      syncForm();
      const msg = $('f-dl-pos-msg');
      const c = dlvParseCoords($('f-dl-pos').value);
      if (!c) { msg.textContent = 'Не понял координаты — например: 59.9357, 30.3258'; msg.style.color = 'var(--danger)'; return; }
      $('f-dl-pos-save').disabled = true;
      try {
        const r = await callSaasGateway('deliveryVenuePos', { tenantId, lat: c.lat, lng: c.lng });
        st.settings.venuePos = r.data.venuePos;
        st.settings.venuePosFixed = true;
        st.settings.preset = r.data.preset;
        st.posPending = null;
        st.districts = null; // районы — вокруг нового места
        toast('Место заведения сохранено');
        redraw();
      } catch (e) {
        msg.textContent = e.message || 'Не удалось сохранить место';
        msg.style.color = 'var(--danger)';
        $('f-dl-pos-save').disabled = false;
      }
    };
  }
  if ($('f-dl-price-save')) {
    $('f-dl-price-save').onclick = async () => {
      syncForm();
      const msg = $('f-dl-price-msg');
      const all = !!($('f-dl-all') && $('f-dl-all').checked);
      if (all && !(await uiConfirm('Применить цену, районы и способы оплаты ко всем точкам сети?'))) return;
      $('f-dl-price-save').disabled = true;
      try {
        const r = await callSaasGateway('deliverySettingsSave', { tenantId, settings: st.form, applyToChain: all, deliveryEnabled: $('f-dl-enabled').checked });
        st.form = JSON.parse(JSON.stringify(r.data.settings));
        st.settings.settings = r.data.settings;
        st.settings.deliveryEnabled = $('f-dl-enabled').checked;
        toast(r.data.points > 1 ? `Сохранено для ${r.data.points} точек` : 'Сохранено');
        redraw();
      } catch (e) {
        msg.textContent = e.message || 'Не удалось сохранить';
        msg.style.color = 'var(--danger)';
        $('f-dl-price-save').disabled = false;
      }
    };
  }

  // ----- Что доставляем
  if ($('f-dm-filter')) $('f-dm-filter').oninput = (e) => { st.menuFilter = e.target.value; redraw(); };
  const markChanged = () => {
    const n = Object.keys(st.menuEdits.items).length + Object.keys(st.menuEdits.cats).length + Object.keys(st.menuEdits.prices || {}).length;
    const b = $('f-dm-save');
    if (b) { b.disabled = !n; b.textContent = n ? `Сохранить изменения (${n})` : 'Изменений нет'; }
  };
  document.querySelectorAll('.f-dm-item').forEach((cb) => {
    cb.onchange = () => {
      const item = st.settings.menu.items.find((i) => i.id === cb.dataset.id);
      const off = !cb.checked;
      if (off === item.off) delete st.menuEdits.items[item.id];
      else st.menuEdits.items[item.id] = off;
      markChanged();
    };
  });
  document.querySelectorAll('.f-dm-price').forEach((inp) => {
    inp.onchange = () => {
      const item = st.settings.menu.items.find((i) => i.id === inp.dataset.id);
      const P = st.menuEdits.prices || (st.menuEdits.prices = {});
      const v = inp.value.trim() === '' ? null : Math.round(Number(inp.value) * 100) / 100;
      if (v !== null && !(v > 0)) { inp.value = ''; return; }
      if ((item.deliveryPrice || null) === v) delete P[item.id];
      else P[item.id] = v;
      markChanged();
    };
  });
  document.querySelectorAll('.f-dm-cat').forEach((cb) => {
    cb.onchange = () => {
      const cat = st.settings.menu.categories.find((c) => c.id === cb.dataset.id);
      const off = !cb.checked;
      if (off === cat.off) delete st.menuEdits.cats[cat.id];
      else st.menuEdits.cats[cat.id] = off;
      redraw();
    };
  });
  if ($('f-dm-save')) {
    $('f-dm-save').onclick = async () => {
      $('f-dm-save').disabled = true;
      const r = await call('deliveryMenuSave', { items: st.menuEdits.items, categories: st.menuEdits.cats, prices: st.menuEdits.prices || {} }, 'Сохранено — гости увидят изменения сразу');
      if (r) { st.settings.menu = r.menu; st.menuEdits = { items: {}, cats: {}, prices: {} }; redraw(); } else markChanged();
    };
  }

  // ----- Отчёт
  if ($('f-dr-load')) $('f-dr-load').onclick = () => { st.reportDay = $('f-dr-day').value; st.report = undefined; redraw(); loadReport(); };
}

// ---------- Настройки → «Табло заказов» (saas-gateway/board.js)
const boardCache = new Map(); // tenantId → { url, hall } | { error } | null

function boardBoxHtml(tenantId) {
  const st = boardCache.get(tenantId);
  const intro = `<p class="small muted" style="margin-top:0">Экран для гостей: «Готовится» и «Готов — заберите» с номерами
    заказов с собой. Номер переходит в «Готов», когда кухня или бар отметили заказ готовым, и пропадает, когда его выдали.
    Откройте ссылку на телевизоре, планшете или мониторе с браузером. Имён и состава заказов на табло нет.</p>`;
  if (st === undefined) return `${intro}<button class="btn btn-ghost" id="f-board-get">Получить ссылку на табло</button>`;
  if (st === null) return `${intro}<p class="small muted">Загружаю…</p>`;
  if (st.error) return `${intro}<p class="small" style="color:var(--danger)">${esc(st.error)}</p><button class="btn btn-ghost" id="f-board-get">Повторить</button>`;
  return `${intro}
    <div style="font-family:var(--mono, monospace);word-break:break-all;margin:6px 0 10px;user-select:all">${esc(st.url)}</div>
    <div style="display:flex;flex-wrap:wrap;gap:8px">
      <button class="btn btn-primary" id="f-board-copy" style="width:auto;padding:0 18px">Скопировать ссылку</button>
      <a class="btn btn-ghost" href="${esc(st.url)}" target="_blank" rel="noopener" style="width:auto;padding:0 18px">Открыть табло</a>
      <button class="btn btn-ghost" id="f-board-rotate" style="width:auto;padding:0 18px">Сменить ссылку</button>
    </div>
    <label class="small" style="display:flex;gap:8px;align-items:flex-start;margin-top:12px">
      <input type="checkbox" id="f-board-hall" style="width:auto;margin-top:2px" ${st.hall ? 'checked' : ''}>
      <span>Показывать и заказы в зале — по названию стола (для фудкортов и кафе с выдачей у стойки)</span></label>
    <p class="small muted" style="margin:8px 0 0">«Сменить ссылку» — если её узнали посторонние: старая перестанет работать.</p>`;
}

function bindBoardBox(tenantId, redraw) {
  const call = async (body) => {
    boardCache.set(tenantId, boardCache.get(tenantId) || null);
    try {
      boardCache.set(tenantId, (await callSaasGateway('boardLink', { tenantId, ...body })).data);
    } catch (e) {
      boardCache.set(tenantId, { error: e.message || 'Не удалось получить ссылку' });
    }
    redraw();
  };
  if ($('f-board-get')) $('f-board-get').onclick = () => { boardCache.set(tenantId, null); redraw(); call({ action: 'get' }); };
  if ($('f-board-copy')) $('f-board-copy').onclick = () => copyToClipboard(boardCache.get(tenantId)?.url || '');
  if ($('f-board-rotate')) {
    $('f-board-rotate').onclick = async () => {
      if (!(await uiConfirm('Сменить ссылку на табло? Табло со старой ссылкой перестанут обновляться — откройте на них новую.', { ok: 'Сменить', danger: false }))) return;
      call({ action: 'rotate' }).then(() => toast('Ссылка сменена'));
    };
  }
  if ($('f-board-hall')) $('f-board-hall').onchange = (e) => call({ action: 'settings', hall: e.target.checked });
}

// ---------- Настройки → «Киоск самообслуживания» (saas-gateway/kiosk.js)
const kioskCache = new Map(); // tenantId → { url, takeawayOn } | { error } | null

function kioskBoxHtml(tenantId) {
  const st = kioskCache.get(tenantId);
  const intro = `<p class="small muted" style="margin-top:0">Планшет у стойки: гость сам выбирает блюда и добавки, отмечает
    «Здесь» или «С собой» и получает номер заказа. Платит на кассе по номеру. Заказ появляется в кассе в «С собой и доставка»
    с пометкой «Киоск» — кассир нажимает «Подтвердить» и принимает оплату. Имя и телефон гостя киоск не спрашивает.
    Табак, кальяны и алкоголь в киоске не продаются: возраст гостя не проверить.</p>`;
  if (st === undefined) return `${intro}<button class="btn btn-ghost" id="f-kiosk-get">Получить ссылку на киоск</button>`;
  if (st === null) return `${intro}<p class="small muted">Загружаю…</p>`;
  if (st.error) return `${intro}<p class="small" style="color:var(--danger)">${esc(st.error)}</p><button class="btn btn-ghost" id="f-kiosk-get">Повторить</button>`;
  return `${intro}
    ${st.takeawayOn ? '' : '<p class="small" style="color:var(--warning)">Включите выше «Заказы с собой и доставка» — без этого киоск не принимает заказы.</p>'}
    <div style="font-family:var(--mono, monospace);word-break:break-all;margin:6px 0 10px;user-select:all">${esc(st.url)}</div>
    <div style="display:flex;flex-wrap:wrap;gap:8px">
      <button class="btn btn-primary" id="f-kiosk-copy" style="width:auto;padding:0 18px">Скопировать ссылку</button>
      <a class="btn btn-ghost" href="${esc(st.url)}" target="_blank" rel="noopener" style="width:auto;padding:0 18px">Открыть киоск</a>
      <button class="btn btn-ghost" id="f-kiosk-rotate" style="width:auto;padding:0 18px">Сменить ссылку</button>
    </div>
    <p class="small muted" style="margin:8px 0 0">Откройте ссылку на планшете, нажмите ⛶ и закрепите экран (в Android — «Закрепление
      приложения»), чтобы гости не выходили из киоска. Номер заказа сразу виден на табло заказов.</p>`;
}

function bindKioskBox(tenantId, redraw) {
  const call = async (body) => {
    try {
      kioskCache.set(tenantId, (await callSaasGateway('kioskLink', { tenantId, ...body })).data);
    } catch (e) {
      kioskCache.set(tenantId, { error: e.message || 'Не удалось получить ссылку' });
    }
    redraw();
  };
  if ($('f-kiosk-get')) $('f-kiosk-get').onclick = () => { kioskCache.set(tenantId, null); redraw(); call({ action: 'get' }); };
  if ($('f-kiosk-copy')) $('f-kiosk-copy').onclick = () => copyToClipboard(kioskCache.get(tenantId)?.url || '');
  if ($('f-kiosk-rotate')) {
    $('f-kiosk-rotate').onclick = async () => {
      if (!(await uiConfirm('Сменить ссылку на киоск? Киоск со старой ссылкой перестанет принимать заказы — откройте на нём новую.', { ok: 'Сменить', danger: false }))) return;
      call({ action: 'rotate' }).then(() => toast('Ссылка сменена'));
    };
  }
}

// ---------- Настройки → «Телефония» (saas-gateway/telephony.js)
const telCache = new Map(); // tenantId → { url, enabled, hasSalt } | { error } | null
const TEL_PBX = [
  ['Манго Офис', 'Личный кабинет → «Интеграции» → «API-коннектор»: в поле «Адрес внешней системы» вставьте адрес выше. Подпись («соль») из того же окна по желанию впишите ниже — тогда касса проверит, что звонок пришёл именно от Манго.'],
  ['Новофон', 'В личном кабинете, в разделе интеграций и API, найдите уведомления о звонках (вебхуки): вставьте адрес и включите событие начала входящего звонка (NOTIFY_START). Проверку адреса Новофоном касса проходит сама.'],
  ['Телфин, Сипуни, UIS, Билайн, МТС Exolve, Asterisk и другие', 'В настройках АТС найдите «Уведомление о входящем звонке», «Вебхук» или «Вызов URL при звонке» — вставьте адрес. АТС должна передать номер звонящего (обычно параметр phone, from, caller или caller_id) — касса поймёт сама.'],
];

function telBoxHtml(tenantId) {
  const st = telCache.get(tenantId);
  const intro = `<p class="small muted" style="margin-top:0">Звонит гость — на кассе сразу всплывает карточка «Звонит +7 …»:
    постоянный ли это гость, сколько у него визитов и бонусов. Кнопки «Доставка» и «С собой» открывают заказ с уже вписанным номером —
    остаётся записать адрес и блюда. Нужна облачная АТС (виртуальный номер) — подключение в её личном кабинете, за 5 минут.</p>`;
  if (st === undefined) return `${intro}<button class="btn btn-ghost" id="f-tel-get">Подключить телефонию</button>`;
  if (st === null) return `${intro}<p class="small muted">Загружаю…</p>`;
  if (st.error) return `${intro}<p class="small" style="color:var(--danger)">${esc(st.error)}</p><button class="btn btn-ghost" id="f-tel-get">Повторить</button>`;
  return `${intro}
    <label class="field-checkbox" style="display:flex;align-items:center;gap:10px;margin:4px 0 10px">
      <input type="checkbox" id="f-tel-on" style="width:auto" ${st.enabled ? 'checked' : ''}>
      <span>Показывать звонки на кассе</span>
    </label>
    <div class="small muted" style="margin-bottom:4px">Адрес для АТС:</div>
    <div style="font-family:var(--mono, monospace);word-break:break-all;margin:0 0 10px;user-select:all">${esc(st.url)}</div>
    <div style="display:flex;flex-wrap:wrap;gap:8px">
      <button class="btn btn-primary" id="f-tel-copy" style="width:auto;padding:0 18px">Скопировать адрес</button>
      <button class="btn btn-ghost" id="f-tel-test" style="width:auto;padding:0 18px">Проверить звонок на кассе</button>
      <button class="btn btn-ghost" id="f-tel-rotate" style="width:auto;padding:0 18px">Сменить адрес</button>
    </div>
    <div class="tel-pbx">
      ${TEL_PBX.map(([name, how]) => `<details><summary>${esc(name)}</summary><p class="small">${esc(how)}</p></details>`).join('')}
    </div>
    <div class="row" style="gap:8px;align-items:flex-end;flex-wrap:wrap;margin-top:6px">
      <label class="grow" style="min-width:220px">
        <span class="small muted">Подпись Манго («соль»), необязательно${st.hasSalt ? ' — вписана' : ''}</span>
        <input id="f-tel-salt" type="password" autocomplete="off" placeholder="${st.hasSalt ? '•••••••• (вписана)' : 'из API-коннектора Манго'}">
      </label>
      <button class="btn btn-ghost" id="f-tel-salt-save" style="width:auto;padding:0 18px">Сохранить</button>
    </div>
    <p class="small muted" style="margin:10px 0 0">Номер звонящего хранится в справочнике в России и удаляется через 2 суток;
      в мессенджер он не уходит. Адрес — как пароль: не публикуйте его. Сменили адрес — впишите новый в АТС.</p>`;
}

function bindTelBox(tenantId, redraw) {
  const call = async (body) => {
    try {
      telCache.set(tenantId, (await callSaasGateway('telephonyLink', { tenantId, ...body })).data);
      return true;
    } catch (e) {
      telCache.set(tenantId, { error: e.message || 'Не удалось получить адрес' });
      return false;
    } finally {
      redraw();
    }
  };
  if ($('f-tel-get')) $('f-tel-get').onclick = () => { telCache.set(tenantId, null); redraw(); call({ action: 'get' }); };
  if ($('f-tel-copy')) $('f-tel-copy').onclick = () => copyToClipboard(telCache.get(tenantId)?.url || '');
  if ($('f-tel-on')) $('f-tel-on').onchange = (e) => call({ action: 'settings', enabled: e.target.checked });
  if ($('f-tel-test')) {
    $('f-tel-test').onclick = async () => {
      if (await call({ action: 'test' })) toast('Готово — на кассе в зале должна всплыть карточка «Звонит +7 (900) 000-00-00»');
    };
  }
  if ($('f-tel-salt-save')) {
    $('f-tel-salt-save').onclick = async () => {
      if (await call({ action: 'settings', mangoSalt: $('f-tel-salt').value })) toast($('f-tel-salt')?.value ? 'Подпись сохранена' : 'Сохранено');
    };
  }
  if ($('f-tel-rotate')) {
    $('f-tel-rotate').onclick = async () => {
      if (!(await uiConfirm('Сменить адрес для АТС? Старый перестанет работать — впишите новый в настройках АТС.', { ok: 'Сменить', danger: false }))) return;
      if (await call({ action: 'rotate' })) toast('Адрес сменён');
    };
  }
}

// ---------- Настройки → «Яндекс Еда и Купер» (saas-gateway/aggregators.js)
const aggCache = new Map(); // tenantId → { yandex, kuper } (ответы /aggregatorLink) | null
const AGG_INFO = {
  yandex: { name: 'Яндекс Еда', how: 'Напишите своему менеджеру Яндекс Еды: «подключаем кассу ZalPOS по API — интеграция, где касса сервер». Передайте ему адрес, client_id и client_secret. Яндекс сам заберёт меню и стоп-лист, заказы придут на кассу.' },
  kuper: { name: 'Купер', how: 'Передайте менеджеру Купера адрес для уведомлений о заказах и токен (заголовок Authorization: Bearer <токен>). Меню Купер может забрать по адресу …/menu с тем же токеном.' },
};

function aggBoxHtml(tenantId) {
  const st = aggCache.get(tenantId);
  if (!st) return '<p class="small muted" style="margin:0">Загружаю…</p>';
  const intro = `<p class="small muted" style="margin-top:0">Заказы агрегаторов приходят прямо на кассу в «С собой и доставка» с пометкой
    «Яндекс Еда» или «Купер» — без отдельного планшета. Кассир жмёт «Подтвердить», заказ уходит на кухню, статус «Принят → Готовится →
    Готов» агрегатор видит сам. Оплата — «через агрегатор», цены — из вашего меню. Табак, кальяны, алкоголь и весовой товар агрегаторам не отдаются.</p>`;
  const block = (kind) => {
    const x = st[kind] || {};
    const info = AGG_INFO[kind];
    if (x.error) return `<div class="agg-item"><b>${info.name}</b><p class="small" style="color:var(--danger)">${esc(x.error)}</p></div>`;
    if (!x.connected) {
      return `<div class="agg-item"><div class="agg-head"><b>${info.name}</b><button class="btn btn-ghost f-agg" data-kind="${kind}" data-action="create" style="width:auto">Подключить</button></div></div>`;
    }
    const last = x.lastOrderAt ? new Date(x.lastOrderAt).toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '';
    return `<div class="agg-item">
      <div class="agg-head"><b>${info.name}</b><span class="agg-on">подключено${last ? ` · последний заказ ${esc(last)}` : ' · заказов ещё не было'}</span></div>
      <div class="agg-kv"><span class="small muted">Адрес</span><code>${esc(x.url)}</code></div>
      ${kind === 'yandex' ? `<div class="agg-kv"><span class="small muted">client_id</span><code>${esc(x.clientId)}</code></div>` : ''}
      ${x.secret ? `<div class="agg-kv agg-secret"><span class="small muted">${kind === 'yandex' ? 'client_secret' : 'Токен'} — показывается один раз, сохраните</span><code>${esc(x.secret)}</code></div>`
        : `<p class="small muted" style="margin:6px 0 0">${kind === 'yandex' ? 'client_secret' : 'Токен'} показывали при подключении. Потеряли — «Новые ключи».</p>`}
      <p class="small" style="margin:8px 0">${esc(info.how)}</p>
      <div class="row" style="gap:8px;flex-wrap:wrap">
        <button class="btn btn-ghost f-agg-copy" data-kind="${kind}" style="width:auto">Скопировать для менеджера</button>
        <button class="btn btn-ghost f-agg" data-kind="${kind}" data-action="rotate" style="width:auto">Новые ключи</button>
        <button class="btn-link f-agg" data-kind="${kind}" data-action="disable" style="width:auto;color:var(--danger)">Отключить</button>
      </div>
    </div>`;
  };
  const off = (st.yandex && st.yandex.takeawayOn === false) || (st.kuper && st.kuper.takeawayOn === false);
  return `${intro}${off ? '<p class="small" style="color:var(--warning)">Включите выше «Заказы с собой и доставка» — без этого касса не примет заказы агрегаторов.</p>' : ''}
    ${block('yandex')}${block('kuper')}
    <p class="small muted" style="margin:10px 0 0">Первое подключение — с менеджером агрегатора на тестовом заказе. В Купере формат согласуется при подключении.</p>`;
}

function bindAggBox(tenantId, redraw) {
  const call = (body) => callSaasGateway('aggregatorLink', { tenantId, ...body }).then((r) => r.data);
  const st = aggCache.get(tenantId);
  if (st === undefined) {
    aggCache.set(tenantId, null);
    Promise.all(['yandex', 'kuper'].map((kind) => call({ kind, action: 'get' }).catch((e) => ({ error: e.message }))))
      .then(([yandex, kuper]) => { aggCache.set(tenantId, { yandex, kuper }); redraw(); });
    return;
  }
  if (!st) return;
  document.querySelectorAll('.f-agg').forEach((el) => {
    el.onclick = async () => {
      const { kind, action } = el.dataset;
      const name = AGG_INFO[kind].name;
      if (action === 'rotate' && !(await uiConfirm(`Выдать новые ключи для ${name}? Старые перестанут работать — передайте новые менеджеру.`, { ok: 'Выдать', danger: false }))) return;
      if (action === 'disable' && !(await uiConfirm(`Отключить ${name}? Заказы перестанут приходить на кассу.`, { ok: 'Отключить' }))) return;
      el.disabled = true;
      try {
        const r = await call({ kind, action });
        aggCache.set(tenantId, { ...aggCache.get(tenantId), [kind]: r });
      } catch (e) { aggCache.set(tenantId, { ...aggCache.get(tenantId), [kind]: { error: e.message } }); }
      redraw();
    };
  });
  document.querySelectorAll('.f-agg-copy').forEach((el) => {
    el.onclick = () => {
      const x = (aggCache.get(tenantId) || {})[el.dataset.kind] || {};
      const lines = el.dataset.kind === 'yandex'
        ? [`Адрес (base URL): ${x.url}`, `client_id: ${x.clientId}`, x.secret ? `client_secret: ${x.secret}` : 'client_secret: (сообщу отдельно)']
        : [`Адрес для заказов: ${x.url}`, x.secret ? `Токен (Authorization: Bearer): ${x.secret}` : 'Токен: (сообщу отдельно)'];
      copyToClipboard(lines.join('\n'));
    };
  });
}

// ---------- Склад → «Приход по накладной» → «Из ЭДО» (saas-gateway/edo.js)
const edoCache = new Map(); // tenantId → { cfg, docs, picked:Set, form, busy, error } | null
const EDO_NAME = { diadoc: 'Диадок', sbis: 'СБИС' };

function edoBoxHtml(tenantId) {
  const st = edoCache.get(tenantId);
  if (!st || !st.cfg) return `<div class="edo-box"><div class="small muted">Проверяю подключение к ЭДО…</div></div>`;
  const err = st.error ? `<p class="small" style="color:var(--danger);margin:8px 0 0">${esc(st.error)}</p>` : '';
  if (!st.cfg.configured || st.form) {
    const prov = (st.form && st.form.provider) || st.cfg.provider || 'diadoc';
    return `<div class="edo-box">
      <div class="edo-head"><b>Накладные из ЭДО сами</b>
        ${st.cfg.configured ? '<button class="btn-link" id="f-edo-cancel" style="width:auto">Отмена</button>' : ''}</div>
      <p class="small muted" style="margin:4px 0 10px">Подключите свой Диадок или СБИС один раз — входящие УПД появятся здесь списком,
        а о новой накладной бот сразу напишет вам. Проведение — как обычно: проверили сопоставление, нажали «Провести приход».</p>
      <div class="edo-prov">
        <label><input type="radio" name="f-edo-prov" value="diadoc" ${prov === 'diadoc' ? 'checked' : ''}> Диадок (Контур)</label>
        <label><input type="radio" name="f-edo-prov" value="sbis" ${prov === 'sbis' ? 'checked' : ''}> СБИС (Тензор)</label>
      </div>
      <div class="edo-grid">
        <label><span class="small muted">Логин</span><input id="f-edo-login" autocomplete="off" placeholder="${st.cfg.configured ? 'не менять — пусто' : ''}"></label>
        <label><span class="small muted">Пароль</span><input id="f-edo-pass" type="password" autocomplete="new-password" placeholder="${st.cfg.configured ? 'не менять — пусто' : ''}"></label>
        ${prov === 'diadoc' ? `<label class="edo-wide"><span class="small muted">Ключ API Диадока (ddauth_api_client_id) — выдаёт Контур по заявке в поддержку Диадока</span>
          <input id="f-edo-key" autocomplete="off" placeholder="${st.cfg.configured ? 'не менять — пусто' : ''}"></label>` : ''}
      </div>
      <p class="small muted" style="margin:8px 0">Лучше завести в ЭДО отдельного пользователя только для просмотра входящих — пароль хранится зашифрованным.</p>
      <button class="btn btn-primary" id="f-edo-save" style="width:auto" ${st.busy ? 'disabled' : ''}>${st.busy ? 'Проверяю доступ…' : 'Подключить'}</button>
      ${err}
    </div>`;
  }
  const rub = (v) => { const n = Math.round((Number(v) || 0) * 100) / 100; return `${n.toLocaleString('ru-RU', { minimumFractionDigits: n % 1 ? 2 : 0, maximumFractionDigits: 2 })} ₽`; };
  const docs = st.docs;
  const list = !docs ? '' : docs.length === 0
    ? '<p class="small muted" style="margin:8px 0 0">За 30 дней входящих УПД нет.</p>'
    : `<div class="edo-list">${docs.map((d) => `
        <label class="edo-row ${d.posted ? 'done' : ''}">
          <input type="checkbox" class="f-edo-pick" value="${esc(d.id)}" ${st.picked.has(d.id) ? 'checked' : ''}>
          <span class="edo-main"><b>№ ${esc(d.number || '—')}</b> <span class="muted">от ${esc(d.date || '—')}</span>
            <span class="edo-sup">${esc(d.supplier || 'Поставщик — в накладной')}</span></span>
          <span class="edo-sum">${d.total ? rub(d.total) : ''}${d.posted ? '<span class="edo-tag">проведена</span>' : ''}</span>
        </label>`).join('')}</div>
      <button class="btn btn-primary" id="f-edo-open" style="width:auto;margin-top:10px" ${st.picked.size && !st.busy ? '' : 'disabled'}>
        ${st.busy ? 'Загружаю…' : `Открыть выбранные${st.picked.size ? ` (${st.picked.size})` : ''}`}</button>`;
  return `<div class="edo-box">
    <div class="edo-head"><b>Из ЭДО · ${esc(EDO_NAME[st.cfg.provider] || 'ЭДО')}</b>${st.cfg.orgName ? ` <span class="small muted">${esc(st.cfg.orgName)}</span>` : ''}
      <span class="edo-actions"><button class="btn-link" id="f-edo-edit" style="width:auto">Настроить</button>
      <button class="btn-link" id="f-edo-off" style="width:auto;color:var(--danger)">Отключить</button></span></div>
    ${docs ? '' : `<button class="btn btn-ghost" id="f-edo-load" style="width:auto;margin-top:6px" ${st.busy ? 'disabled' : ''}>${st.busy ? 'Загружаю список…' : 'Показать входящие накладные'}</button>`}
    ${list}${err}
    <label class="small muted" style="display:flex;gap:8px;align-items:center;margin-top:10px">
      <input type="checkbox" id="f-edo-alerts" style="width:auto" ${st.cfg.alerts ? 'checked' : ''}> Писать в бот о новых накладных (проверка раз в час)</label>
  </div>`;
}

/** openDocs([{ name, buf, edoId }]) — та же загрузка, что у файла с диска. */
function bindEdoBox(tenantId, redraw, openDocs) {
  const st0 = edoCache.get(tenantId);
  const set = (patch) => { edoCache.set(tenantId, { ...(edoCache.get(tenantId) || {}), ...patch }); redraw(); };
  const call = (body) => callSaasGateway('edo', { tenantId, ...body }).then((r) => r.data);
  if (st0 === undefined) {
    edoCache.set(tenantId, { cfg: null, docs: null, picked: new Set() });
    call({ action: 'status' }).then((cfg) => set({ cfg })).catch((e) => set({ cfg: { configured: false }, error: e.message }));
    return;
  }
  const st = st0 || {};
  document.querySelectorAll('input[name=f-edo-prov]').forEach((el) => { el.onchange = () => set({ form: { provider: el.value } }); });
  if ($('f-edo-edit')) $('f-edo-edit').onclick = () => set({ form: { provider: st.cfg.provider }, error: '' });
  if ($('f-edo-cancel')) $('f-edo-cancel').onclick = () => set({ form: null, error: '' });
  if ($('f-edo-save')) {
    $('f-edo-save').onclick = async () => {
      const provider = (document.querySelector('input[name=f-edo-prov]:checked') || {}).value || 'diadoc';
      set({ busy: true, error: '' });
      try {
        const cfg = await call({ action: 'settings', settings: { provider, login: $('f-edo-login').value, password: $('f-edo-pass').value,
          apiKey: $('f-edo-key') ? $('f-edo-key').value : '', alerts: st.cfg ? st.cfg.alerts !== false : true } });
        set({ cfg, form: null, busy: false, docs: null, picked: new Set() });
        toast(`${EDO_NAME[cfg.provider]} подключён`);
      } catch (e) {
        // Ошибка проверки после сохранения — настройки уже записаны.
        const cfg = await call({ action: 'status' }).catch(() => st.cfg);
        set({ busy: false, error: e.message || String(e), cfg });
      }
    };
  }
  if ($('f-edo-off')) {
    $('f-edo-off').onclick = async () => {
      if (!(await uiConfirm('Отключить ЭДО? Доступ удалится, накладные можно будет загружать только файлом.', { ok: 'Отключить' }))) return;
      try { set({ cfg: await call({ action: 'disconnect' }), docs: null, picked: new Set(), form: null }); } catch (e) { set({ error: e.message }); }
    };
  }
  if ($('f-edo-alerts')) {
    $('f-edo-alerts').onchange = async (e) => {
      try {
        // Те же настройки, только переключатель (логин/пароль не меняются — пустые).
        set({ cfg: await call({ action: 'settings', settings: { provider: st.cfg.provider, alerts: e.target.checked } }) });
      } catch (err) { set({ error: err.message }); }
    };
  }
  if ($('f-edo-load')) {
    $('f-edo-load').onclick = async () => {
      set({ busy: true, error: '' });
      try {
        const r = await call({ action: 'list', days: 30 });
        set({ busy: false, docs: r.docs || [], picked: new Set() });
      } catch (e) { set({ busy: false, error: e.message || String(e) }); }
    };
  }
  document.querySelectorAll('.f-edo-pick').forEach((el) => {
    el.onchange = () => { const p = new Set(st.picked); el.checked ? p.add(el.value) : p.delete(el.value); set({ picked: p }); };
  });
  if ($('f-edo-open')) {
    $('f-edo-open').onclick = async () => {
      set({ busy: true, error: '' });
      try {
        const out = [];
        for (const id of st.picked) {
          const r = await call({ action: 'file', id });
          const bin = atob(r.xml);
          const bytes = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
          const d = (st.docs || []).find((x) => x.id === id) || {};
          out.push({ name: `№ ${d.number || id}`, buf: bytes.buffer, edoId: id });
        }
        set({ busy: false });
        await openDocs(out);
      } catch (e) { set({ busy: false, error: e.message || String(e) }); }
    };
  }
}

// ---------- Склад → «Фудкост и закупка» (saas-gateway/foodcost.js)
const foodcostCache = new Map(); // tenantId → данные | { error } | null

function foodcostBoxHtml(tenantId, canEdit) {
  const st = foodcostCache.get(tenantId);
  const head = '<h2>Фудкост и закупка</h2>';
  if (st === undefined || st === null) return `${head}<div class="card"><p class="small muted" style="margin:0">Считаю себестоимость…</p></div>`;
  if (st.error) return `${head}<div class="card"><p class="small" style="color:var(--danger);margin-top:0">${esc(st.error)}</p>
    <button class="btn btn-ghost" id="f-fc-retry" style="width:auto">Повторить</button></div>`;
  const c = st.settings;
  const dis = canEdit ? '' : 'disabled';
  const pct = (x) => `${String(x).replace('.', ',')}%`;
  const qty = (x) => String(x).replace('.', ',');
  const U = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
  return `${head}
    <div class="card">
      <p class="small" style="margin-top:0;line-height:1.55">Себестоимость порции по техкарте и ценам последних накладных —
        как в кассе. Блюдо подорожало и стало дороже порога — владельцу придёт сигнал в бот заведения с причиной:
        какой продукт подорожал.</p>
      ${st.withRecipe ? '' : '<p class="small muted">Пока ни у одного блюда нет техкарты или привязки к складу — заполните их в кассе: Админ → Меню → блюдо → «Состав».</p>'}
      ${st.uncosted > 0 ? `<p class="small muted">У ${fmtInt(st.uncosted)} блюд с техкартой не посчитать себестоимость: у продуктов нет цены закупки. Цена появится после прихода по накладной.</p>` : ''}
      ${st.dishes.length ? `
        <div class="small" style="margin:6px 0">Выше ${c.threshold}% от цены: <b>${fmtInt(st.over)}</b> из ${fmtInt(st.dishes.length)} блюд</div>
        <div style="overflow-x:auto"><table class="table"><thead><tr><th>Блюдо</th><th>Цена</th><th>Себестоимость</th><th>Фудкост</th></tr></thead><tbody>
          ${st.dishes.slice(0, 60).map((d) => `<tr><td>${esc(d.name)}</td><td style="white-space:nowrap">${fmtInt(d.price)} ₽</td>
            <td style="white-space:nowrap">${d.cost.toLocaleString('ru-RU')} ₽</td>
            <td style="white-space:nowrap;font-weight:600;color:${d.pct >= c.threshold ? 'var(--danger)' : 'inherit'}">${pct(d.pct)}</td></tr>`).join('')}
        </tbody></table></div>` : ''}
      <label class="small" style="display:flex;gap:8px;align-items:center;margin:12px 0 6px">
        <input type="checkbox" id="f-fc-alerts" style="width:auto" ${c.alerts ? 'checked' : ''} ${dis}>
        <span>Сигнал в бот, если блюдо подорожало и фудкост выше</span>
        <input id="f-fc-threshold" type="number" min="10" max="90" value="${c.threshold}" style="width:72px" ${dis}><span>%</span></label>
    </div>

    <div class="card">
      <b>Заявка на закупку</b>
      <p class="small muted" style="margin:4px 0 8px">По расходу за 14 дней и остаткам: чего не хватит на выбранное число дней
        и что ниже минимума. Количество округлено вверх.</p>
      <label class="small" style="display:flex;gap:8px;align-items:center;margin-bottom:8px">Запас на
        <select id="f-fc-cover" style="width:auto" ${dis}>${[1, 2, 3, 5, 7, 10, 14].map((d) => `<option value="${d}" ${d === c.coverDays ? 'selected' : ''}>${d} ${pluralDays(d)}</option>`).join('')}</select></label>
      ${st.order.length ? `
        <div style="overflow-x:auto"><table class="table"><thead><tr><th>Продукт</th><th>Заказать</th><th>Остаток</th><th>Почему</th></tr></thead><tbody>
          ${st.order.map((x) => `<tr><td>${esc(x.name)}</td><td style="white-space:nowrap;font-weight:600">${qty(x.order)} ${U[x.unit] || ''}</td>
            <td style="white-space:nowrap">${qty(x.quantity)} ${U[x.unit] || ''}</td><td class="small">${esc(x.why)}</td></tr>`).join('')}
        </tbody></table></div>
        ${st.orderTotal > 0 ? `<div class="small" style="margin-top:6px">Примерно на <b>${fmtInt(st.orderTotal)} ₽</b> по последним ценам закупки.</div>` : ''}
        <button class="btn btn-ghost" id="f-fc-copy" style="margin-top:8px">Скопировать заявку</button>`
        : '<p class="small muted">Всего хватает — заказывать нечего.</p>'}
      <label class="small" style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-top:12px">
        <input type="checkbox" id="f-fc-daily" style="width:auto" ${c.orderDaily ? 'checked' : ''} ${dis}>
        <span>Присылать заявку в бот каждый день в</span>
        <select id="f-fc-hour" style="width:auto" ${dis}>${[8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19].map((h) => `<option value="${h}" ${h === c.orderHour ? 'selected' : ''}>${h}:00</option>`).join('')}</select></label>
      <div id="f-fc-msg" class="small" style="margin-top:8px"></div>
      ${canEdit ? '<button class="btn btn-ghost" id="f-fc-save" style="margin-top:6px">Сохранить настройки</button>' : ''}
    </div>`;
}

function bindFoodcostBox(tenantId, redraw) {
  const load = async (body = { action: 'summary' }) => {
    try {
      foodcostCache.set(tenantId, (await callSaasGateway('foodcost', { tenantId, ...body })).data);
      return true;
    } catch (e) {
      if (body.action === 'settings') { const m = $('f-fc-msg'); if (m) { m.textContent = e.message || 'Не удалось сохранить'; m.style.color = 'var(--danger)'; } return false; }
      foodcostCache.set(tenantId, { error: e.message || 'Не удалось посчитать фудкост' });
      return false;
    } finally {
      if (body.action !== 'settings') redraw();
    }
  };
  if (!foodcostCache.has(tenantId)) { foodcostCache.set(tenantId, null); load(); return; }
  if ($('f-fc-retry')) $('f-fc-retry').onclick = () => { foodcostCache.set(tenantId, null); redraw(); load(); };
  const st = foodcostCache.get(tenantId);
  if ($('f-fc-copy') && st && st.order) {
    $('f-fc-copy').onclick = () => {
      const U = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
      copyToClipboard(st.order.map((x) => `${x.name} — ${String(x.order).replace('.', ',')} ${U[x.unit] || ''}`).join('\n'));
    };
  }
  if ($('f-fc-save')) {
    $('f-fc-save').onclick = async () => {
      $('f-fc-save').disabled = true;
      const ok = await load({ action: 'settings', settings: {
        alerts: $('f-fc-alerts').checked, threshold: Number($('f-fc-threshold').value),
        coverDays: Number($('f-fc-cover').value), orderDaily: $('f-fc-daily').checked, orderHour: Number($('f-fc-hour').value),
      } });
      if (ok) { toast('Настройки сохранены'); redraw(); } else if ($('f-fc-save')) $('f-fc-save').disabled = false;
    };
  }
}

// ---------- Схема зала по фото (saas-gateway/hall-import.js): «Перенос данных».
// Снимок плана → ИИ заведения → столы, стены и подписи кассы. Предпросмотр
// рисуется по тем же правилам, что схема в кассе (lib/utils/hall_layout.dart):
// доли x/y стола — от «базового холста 1000×640 минус плитка», плитка 104.
const HALL_GEO = { bw: 1000, bh: 640, cw: 2496, ch: 2080, tile: 104 };
const hallImpState = new Map(); // tenantId → { busy, error, plan, photo, aspect, zi, result, undo, loaded }

function hallTileGeom(t) {
  const n = t.shape === 'long' || t.shape === 'oval' ? 2 : t.shape === 'bar' ? 3 : 1;
  const T = HALL_GEO.tile;
  const s = t.shape === 'corner' ? { w: T * 2, h: T * 2 } : n === 1 ? { w: T, h: T } : (t.rotation % 2 ? { w: T, h: T * n } : { w: T * n, h: T });
  const left = Math.min(Math.max(0, t.x * (HALL_GEO.bw - s.w)), HALL_GEO.cw - s.w);
  const top = Math.min(Math.max(0, t.y * (HALL_GEO.bh - s.h)), HALL_GEO.ch - s.h);
  return { left, top, ...s };
}

function hallPlanSvg(z) {
  const rects = z.tables.map((t) => ({ t, g: hallTileGeom(t) }));
  const xs = [], ys = [];
  rects.forEach(({ g }) => { xs.push(g.left, g.left + g.w); ys.push(g.top, g.top + g.h); });
  z.walls.forEach((w) => { for (let i = 0; i + 1 < w.points.length; i += 2) { xs.push(w.points[i]); ys.push(w.points[i + 1]); } });
  z.labels.forEach((l) => { xs.push(l.x - 60, l.x + 60); ys.push(l.y - 20, l.y + 20); });
  if (!xs.length) return '';
  const pad = 40;
  const x0 = Math.min(...xs) - pad, y0 = Math.min(...ys) - pad;
  const w = Math.max(...xs) - x0 + pad, h = Math.max(...ys) - y0 + pad;
  const walls = z.walls.map((wl) => {
    const pts = [];
    for (let i = 0; i + 1 < wl.points.length; i += 2) pts.push(`${wl.points[i]},${wl.points[i + 1]}`);
    return wl.closed
      ? `<polygon points="${pts.join(' ')}" class="hp-room"/><polygon points="${pts.join(' ')}" class="hp-wall"/>`
      : `<polyline points="${pts.join(' ')}" class="hp-wall"/>`;
  }).join('');
  const tables = rects.map(({ t, g }) => {
    const cx = g.left + g.w / 2, cy = g.top + g.h / 2, inset = 8;
    let shape;
    if (t.shape === 'circle' || t.shape === 'oval') shape = `<ellipse cx="${cx}" cy="${cy}" rx="${g.w / 2 - inset}" ry="${g.h / 2 - inset}" class="hp-table"/>`;
    else if (t.shape === 'corner') {
      const T = HALL_GEO.tile, L = g.left + inset, Tp = g.top + inset, R = g.left + g.w - inset, B = g.top + g.h - inset;
      // Пустая клетка — как hallTileCells: поворот 0 — справа сверху, дальше по часовой стрелке.
      const empty = [[1, 0], [1, 1], [0, 1], [0, 0]][t.rotation % 4];
      const ex = g.left + empty[0] * T, ey = g.top + empty[1] * T;
      shape = `<path class="hp-table" d="M${L} ${Tp}H${R}V${B}H${L}Z"/><rect x="${ex}" y="${ey}" width="${T}" height="${T}" class="hp-cut"/>`;
    } else shape = `<rect x="${g.left + inset}" y="${g.top + inset}" width="${g.w - inset * 2}" height="${g.h - inset * 2}" rx="14" class="hp-table"/>`;
    return `${shape}<text x="${cx}" y="${cy - 4}" class="hp-name">${esc(t.name)}</text><text x="${cx}" y="${cy + 24}" class="hp-seats">${t.seats} мест${t.seats % 10 === 1 && t.seats % 100 !== 11 ? 'о' : t.seats % 10 >= 2 && t.seats % 10 <= 4 && (t.seats % 100 < 12 || t.seats % 100 > 14) ? 'а' : ''}</text>`;
  }).join('');
  const labels = z.labels.map((l) => `<text x="${l.x}" y="${l.y}" class="hp-label">${esc(l.text.toUpperCase())}</text>`).join('');
  return `<svg class="hall-preview" viewBox="${Math.round(x0)} ${Math.round(y0)} ${Math.round(w)} ${Math.round(h)}" role="img" aria-label="Схема зоны «${esc(z.name)}»">${walls}${tables}${labels}</svg>`;
}

function hallImportBoxHtml(tenantId) {
  const st = hallImpState.get(tenantId) || {};
  const undo = st.undo ? `<p class="small muted" style="margin:10px 0 0">Последний импорт схемы: ${esc(new Date(st.undo.at).toLocaleString('ru-RU', { day: 'numeric', month: 'long', hour: '2-digit', minute: '2-digit' }))}
      (${st.undo.mode === 'replace' ? 'замена' : 'добавление'}, ${esc(st.undo.zones.join(', '))}).
      <button class="btn-link" id="f-hall-undo" style="width:auto">Отменить импорт</button></p>` : '';
  const head = `
    <div class="small" style="font-weight:600;margin-bottom:4px">Схема зала по фото — распознает ИИ</div>
    <p class="small muted" style="margin-top:0">Сфотографируйте план помещения: план БТИ, рисунок от руки, скриншот схемы из прежней
    кассы или PDF. ИИ найдёт стены, столы с номерами и местами, зоны и подписи («Вход», «Бар»). Это черновик: проверьте его здесь,
    а точную расстановку доведите в кассе — Админ → «Схема зала». Не фотографируйте людей и документы с личными данными.</p>`;
  if (!st.plan) {
    return `<div class="card" style="margin-top:10px">${head}
      <label class="field"><span>Фото плана (JPEG, PNG, WebP) или PDF — одна страница</span>
        <input type="file" id="f-hall-file" accept="image/jpeg,image/png,image/webp,image/heic,image/*,application/pdf,.pdf"></label>
      ${st.busy ? `<p class="small muted">${esc(st.busy)}</p>` : ''}
      ${st.error ? `<p class="small" style="color:var(--danger)">${esc(st.error)}</p>` : ''}
      ${st.result ? `<p class="small" style="color:var(--ok, inherit)">${esc(st.result)}</p>` : ''}
      ${undo}</div>`;
  }
  const zi = Math.min(st.zi || 0, st.plan.zones.length - 1);
  const z = st.plan.zones[zi];
  const totalT = st.plan.zones.reduce((n, q) => n + q.tables.length, 0);
  const moved = st.plan.zones.reduce((n, q) => n + (q.moved || 0), 0);
  return `<div class="card" style="margin-top:10px">${head}
    <div class="small" style="margin:6px 0 10px">Нашли: зон — <b>${st.plan.zones.length}</b>, столов — <b>${totalT}</b>${moved ? `; ${moved} ${moved === 1 ? 'стол сдвинут' : 'столов сдвинуто'}, чтобы не наезжали друг на друга` : ''}.</div>
    ${st.plan.zones.length > 1 ? `<div class="hp-zones">${st.plan.zones.map((q, i) => `<button type="button" class="hp-zone-tab${i === zi ? ' on' : ''}" data-zi="${i}">${esc(q.name)} · ${q.tables.length}</button>`).join('')}</div>` : ''}
    <div class="hp-grid">
      <figure class="hp-fig"><figcaption class="small muted">Ваше фото</figcaption><img src="${st.photo}" alt="Фото плана зала"></figure>
      <figure class="hp-fig"><figcaption class="small muted">Так будет в кассе</figcaption>${hallPlanSvg(z)}</figure>
    </div>
    <label class="field"><span>Название зоны (как вкладка в кассе)</span><input id="f-hall-zname" maxlength="30" value="${esc(z.name)}"></label>
    ${z.tables.length ? `<details class="hp-tables" ${st.tablesOpen ? 'open' : ''}><summary class="small">Столы зоны: ${z.tables.length} — поправить названия и места</summary>
      <div class="hp-trows">${z.tables.map((t, i) => `<div class="hp-trow"><input class="f-hall-tname" data-i="${i}" maxlength="24" value="${esc(t.name)}" aria-label="Название стола">
        <input class="f-hall-tseats" data-i="${i}" type="number" min="1" max="40" value="${t.seats}" aria-label="Мест"><span class="small muted">мест</span></div>`).join('')}</div></details>` : ''}
    ${st.error ? `<p class="small" style="color:var(--danger)">${esc(st.error)}</p>` : ''}
    ${st.busy ? `<p class="small muted">${esc(st.busy)}</p>` : ''}
    <div class="row" style="gap:8px;flex-wrap:wrap;margin-top:12px">
      <button class="btn btn-primary" id="f-hall-add" style="width:auto" ${st.busy ? 'disabled' : ''}>Добавить в кассу</button>
      <button class="btn btn-ghost" id="f-hall-replace" style="width:auto" ${st.busy ? 'disabled' : ''}>Заменить схему зала</button>
      <button class="btn-link" id="f-hall-again" style="width:auto">Другое фото</button>
    </div>
    <p class="small muted" style="margin:8px 0 0">«Добавить» — новые зоны, столы и стены к тому, что уже есть. «Заменить» — эта схема вместо
    всей прежней; столы с открытыми чеками и «С собой» остаются. Передумали — «Отменить импорт» вернёт как было.</p>
    ${undo}</div>`;
}

async function hallPhotoPage(file) {
  const [page] = await menuPhotoPages([file], () => {});
  if (!page) throw new Error('не нашли картинку или страницу PDF');
  const photo = `data:image/jpeg;base64,${page.data}`;
  const img = new Image();
  await new Promise((ok, bad) => { img.onload = ok; img.onerror = () => bad(new Error('браузер не открыл картинку')); img.src = photo; });
  return { page, photo, aspect: img.naturalWidth / Math.max(1, img.naturalHeight) };
}

function bindHallImportBox(tenantId, redraw) {
  const st = hallImpState.get(tenantId) || {};
  hallImpState.set(tenantId, st);
  const set = (patch) => { Object.assign(st, patch); redraw(); };
  if (!st.loaded) {
    st.loaded = true;
    callSaasGateway('hallImport', { tenantId, action: 'status' }).then(({ data }) => set({ undo: data.undo })).catch(() => {});
  }
  if ($('f-hall-file')) {
    $('f-hall-file').onchange = async (e) => {
      const file = (e.target.files || [])[0];
      if (!file) return;
      set({ busy: 'Готовлю снимок…', error: '', result: '' });
      try {
        const { page, photo, aspect } = await hallPhotoPage(file);
        set({ busy: 'Распознаю схему… (до минуты)' });
        const { data } = await callSaasGateway('hallImport', { tenantId, action: 'recognize', page, aspect });
        set({ busy: '', plan: data, photo, aspect, zi: 0 });
      } catch (err) {
        set({ busy: '', error: `Не получилось распознать схему: ${err?.message || err}` });
      }
    };
  }
  if (!st.plan) {
    if ($('f-hall-undo')) $('f-hall-undo').onclick = () => hallUndo(tenantId, st, set);
    return;
  }
  const z = () => st.plan.zones[Math.min(st.zi || 0, st.plan.zones.length - 1)];
  document.querySelectorAll('.hp-zone-tab').forEach((b) => { b.onclick = () => set({ zi: Number(b.dataset.zi) || 0 }); });
  if ($('f-hall-zname')) $('f-hall-zname').onchange = (e) => { z().name = e.target.value.trim().slice(0, 30) || z().name; redraw(); };
  // Правка стола — перерисовываем только схему: список не сворачивается, курсор остаётся.
  const repaint = () => { const svg = document.querySelector('.hall-preview'); if (svg) svg.outerHTML = hallPlanSvg(z()); };
  const det = document.querySelector('.hp-tables');
  if (det) det.ontoggle = () => { st.tablesOpen = det.open; };
  document.querySelectorAll('.f-hall-tname').forEach((el) => { el.onchange = () => { const t = z().tables[Number(el.dataset.i)]; if (t && el.value.trim()) t.name = el.value.trim().slice(0, 24); repaint(); }; });
  document.querySelectorAll('.f-hall-tseats').forEach((el) => { el.onchange = () => { const t = z().tables[Number(el.dataset.i)]; if (t) { t.seats = Math.min(40, Math.max(1, Math.round(Number(el.value) || t.seats))); el.value = t.seats; } repaint(); }; });
  if ($('f-hall-again')) $('f-hall-again').onclick = () => set({ plan: null, photo: null, error: '', result: '' });
  const apply = async (mode) => {
    if (mode === 'replace') {
      const ok = await uiConfirm('Вся прежняя схема зала в кассе будет заменена этой. Столы с открытыми чеками и «С собой» останутся. Вернуть прежнюю можно кнопкой «Отменить импорт».',
        { title: 'Заменить схему зала?', ok: 'Заменить' });
      if (!ok) return;
    }
    set({ busy: 'Записываю в кассу…', error: '' });
    try {
      const { data } = await callSaasGateway('hallImport', { tenantId, action: 'apply', mode, plan: { zones: st.plan.zones } });
      const parts = [`столов — ${data.tables}`, `стен — ${data.walls}`, `подписей — ${data.labels}`];
      const extra = data.keptBusy ? ` Столы с открытыми чеками (${data.keptBusy}) оставлены как были.` : '';
      const status = await callSaasGateway('hallImport', { tenantId, action: 'status' }).then((r) => r.data.undo).catch(() => null);
      set({ busy: '', plan: null, photo: null, undo: status, result: `Готово: ${parts.join(', ')}.${extra} Откройте кассу — Админ → «Схема зала» и поправьте расстановку.` });
      toast('Схема зала записана в кассу');
    } catch (err) {
      set({ busy: '', error: err?.message || 'Не удалось записать схему' });
    }
  };
  if ($('f-hall-add')) $('f-hall-add').onclick = () => apply('add');
  if ($('f-hall-replace')) $('f-hall-replace').onclick = () => apply('replace');
  if ($('f-hall-undo')) $('f-hall-undo').onclick = () => hallUndo(tenantId, st, set);
}

async function hallUndo(tenantId, st, set) {
  const ok = await uiConfirm('Вернуть схему зала, какой она была до последнего импорта? Столы с открытыми чеками останутся.', { title: 'Отменить импорт схемы?', ok: 'Вернуть' });
  if (!ok) return;
  try {
    const { data } = await callSaasGateway('hallImport', { tenantId, action: 'undo' });
    set({ undo: null, plan: null, error: '', result: `Схема возвращена.${data.keptBusy ? ` Столы с открытыми чеками (${data.keptBusy}) остались.` : ''}` });
  } catch (err) {
    set({ error: err?.message || 'Не удалось отменить' });
  }
}

// ---------- ФГИС «Меркурий» (saas-gateway/mercury.js): «Склад» → «Меркурий».
// Входящие ветеринарные сертификаты площадки и их гашение «принято полностью».
const mercuryCache = new Map(); // tenantId → { status, docs, busy, error, result, picked:Set, open }

function mercuryFormHtml(st, canSettings) {
  const s = st.status || {};
  const dis = canSettings ? '' : 'disabled';
  const keep = s.configured ? 'оставьте пустым, чтобы не менять' : '';
  return `
    <div class="merc-form">
      <div class="merc-grid">
        <label class="field"><span>Логин API (из письма Ветис)</span><input id="f-merc-login" autocomplete="off" placeholder="${keep}" ${dis}></label>
        <label class="field"><span>Пароль API</span><input id="f-merc-password" type="password" autocomplete="new-password" placeholder="${keep}" ${dis}></label>
        <label class="field"><span>Ключ API (apiKey)</span><input id="f-merc-apikey" autocomplete="off" placeholder="${keep}" ${dis}></label>
        <label class="field"><span>Логин пользователя «Меркурий.ХС»</span><input id="f-merc-user" value="${esc(s.userLogin || '')}" ${dis}></label>
        <label class="field"><span>GUID хозяйствующего субъекта</span><input id="f-merc-issuer" value="${esc(s.issuerId || '')}" placeholder="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" ${dis}></label>
        <label class="field"><span>GUID площадки (заведения)</span><input id="f-merc-ent" value="${esc(s.enterpriseGuid || '')}" placeholder="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" ${dis}></label>
        <label class="field"><span>Название площадки (для себя)</span><input id="f-merc-entname" maxlength="120" value="${esc(s.enterpriseName || '')}" ${dis}></label>
        <label class="field"><span>Контур</span><select id="f-merc-env" ${dis}><option value="prod" ${s.env !== 'test' ? 'selected' : ''}>Рабочий</option><option value="test" ${s.env === 'test' ? 'selected' : ''}>Тестовый (api2.vetrf.ru)</option></select></label>
      </div>
      <label class="small" style="display:flex;gap:8px;align-items:center;margin:4px 0 10px"><input type="checkbox" id="f-merc-alerts" style="width:auto" ${s.alerts !== false ? 'checked' : ''} ${dis}>
        <span>Сообщать в бот заведения о новых входящих ВСД</span></label>
      <details class="small muted merc-help"><summary>Где взять эти данные</summary>
        <p>Доступ к Ветис.API выдаёт Россельхознадзор по заявке, подписанной электронной подписью (КЭП): портал заявок ВетИС — aplms.vetrf.ru. В письме придут логин, пароль и ключ API (apiKey).</p>
        <p>GUID хозяйствующего субъекта и GUID площадки — в «Меркурий.ХС» или в реестре «Цербер» (карточка организации и площадки). Логин пользователя — тот, под которым вы входите в «Меркурий.ХС»; у него должно быть право гасить ВСД на этой площадке.</p>
        <p>Сначала можно проверить на тестовом контуре — доступ к нему выдают отдельно.</p>
      </details>
      ${canSettings ? `<div class="row" style="gap:8px;flex-wrap:wrap"><button class="btn btn-primary" id="f-merc-save" style="width:auto">${s.configured ? 'Сохранить' : 'Подключить'}</button>
        ${s.configured ? '<button class="btn-link" id="f-merc-off" style="width:auto">Отключить «Меркурий»</button>' : ''}</div>` : '<p class="small muted">Подключает владелец или администратор.</p>'}
    </div>`;
}

function mercuryBoxHtml(tenantId, role) {
  const st = mercuryCache.get(tenantId) || {};
  const canSettings = role === 'owner' || role === 'admin';
  const head = '<h2>«Меркурий»: входящие ВСД</h2>';
  const intro = `<p class="small" style="margin-top:0;line-height:1.55">Мясо, молочка, рыба, яйца от поставщиков приходят с ветеринарным
    сертификатом (ВСД) в ФГИС «Меркурий». Принятый товар нужно «погасить» в течение рабочего дня — здесь это одна кнопка.</p>`;
  if (!st.status) return `${head}<div class="card"><p class="small muted" style="margin:0">Загружаю…</p></div>`;
  if (!st.status.configured) {
    return `${head}<div class="card">${intro}${st.error ? `<p class="small" style="color:var(--danger)">${esc(st.error)}</p>` : ''}${mercuryFormHtml(st, canSettings)}</div>`;
  }
  const s = st.status;
  const picked = st.picked || new Set();
  const docs = st.docs;
  const fmtV = (d) => `${String(d.volume).replace('.', ',')} ${esc(d.unit || '')}`;
  const list = !docs ? `<p class="small muted">${st.busy ? esc(st.busy) : 'Нажмите «Проверить ВСД», чтобы загрузить входящие.'}</p>`
    : !docs.length ? '<p class="small muted">Непогашенных входящих ВСД нет.</p>'
    : `<div class="merc-list">${docs.map((d) => `
        <label class="merc-row">
          <input type="checkbox" class="f-merc-pick" data-u="${esc(d.uuid)}" ${picked.has(d.uuid) ? 'checked' : ''} style="width:auto">
          <span class="merc-main"><b>${esc(d.product)}</b> <span class="merc-vol">${fmtV(d)}</span>
            <span class="small muted">${esc(d.supplier)}${d.produced ? ` · выработано ${esc(d.produced)}` : ''}${d.expires ? ` · годен до ${esc(d.expires)}` : ''}${d.issueDate ? ` · ВСД от ${esc(d.issueDate.split('-').reverse().join('.'))}` : ''}</span></span>
          <button type="button" class="btn btn-ghost f-merc-one" data-u="${esc(d.uuid)}" style="width:auto" ${st.busy ? 'disabled' : ''}>Погасить</button>
        </label>`).join('')}</div>`;
  return `${head}
    <div class="card">
      ${intro}
      <div class="small muted" style="margin-bottom:10px">Площадка: <b>${esc(s.enterpriseName || s.enterpriseGuid)}</b>${s.env === 'test' ? ' · <b>тестовый контур</b>' : ''} · пользователь ${esc(s.userLogin)}</div>
      <div class="row" style="gap:8px;flex-wrap:wrap;margin-bottom:10px">
        <button class="btn btn-ghost" id="f-merc-refresh" style="width:auto" ${st.busy ? 'disabled' : ''}>Проверить ВСД</button>
        ${docs && docs.length ? `<button class="btn btn-primary" id="f-merc-many" style="width:auto" ${st.busy || !picked.size ? 'disabled' : ''}>Погасить выбранные${picked.size ? ` (${picked.size})` : ''}</button>
          <button class="btn-link" id="f-merc-all" style="width:auto">${picked.size === docs.length ? 'Снять все' : 'Выбрать все'}</button>` : ''}
      </div>
      ${st.busy && docs ? `<p class="small muted">${esc(st.busy)}</p>` : ''}
      ${st.error ? `<p class="small" style="color:var(--danger)">${esc(st.error)}</p>` : ''}
      ${st.result ? `<p class="small">${st.result}</p>` : ''}
      ${list}
      <p class="small muted" style="margin:12px 0 0">Здесь — гашение «принято полностью»: товар соответствует документам и ветосмотру.
        Недостача, брак, возврат — оформите в «Меркурий.ХС»: там составляется акт несоответствия.</p>
      <details class="merc-settings" ${st.open ? 'open' : ''}><summary class="small">Настройки доступа к «Меркурию»</summary>${mercuryFormHtml(st, canSettings)}</details>
    </div>`;
}

function bindMercuryBox(tenantId, role, redraw) {
  const st = mercuryCache.get(tenantId) || {};
  mercuryCache.set(tenantId, st);
  const set = (patch) => { Object.assign(st, patch); redraw(); };
  const call = (body) => callSaasGateway('mercury', { tenantId, ...body }).then((r) => r.data);
  if (!st.status && !st.loading) {
    st.loading = true;
    call({ action: 'status' }).then((status) => set({ status, loading: false })).catch((e) => set({ status: { configured: false }, error: e.message, loading: false }));
    return;
  }
  const det = document.querySelector('.merc-settings');
  if (det) det.ontoggle = () => { st.open = det.open; };
  const load = async () => {
    set({ busy: 'Спрашиваю «Меркурий»… (до минуты)', error: '', result: '' });
    try {
      const { docs } = await call({ action: 'list' });
      const keep = new Set(docs.map((d) => d.uuid));
      set({ docs, busy: '', picked: new Set([...(st.picked || [])].filter((u) => keep.has(u))) });
    } catch (e) { set({ busy: '', error: e.message || 'Не удалось получить ВСД' }); }
  };
  if ($('f-merc-refresh')) $('f-merc-refresh').onclick = load;
  const accept = async (uuids) => {
    const ok = await uiConfirm(`Погасить ${uuids.length === 1 ? 'ВСД' : `${uuids.length} ВСД`} в «Меркурии» как «принято полностью»? Отменить гашение можно только в «Меркурий.ХС».`, { title: 'Погасить ВСД?', ok: 'Погасить' });
    if (!ok) return;
    set({ busy: `Гашу ${uuids.length === 1 ? 'ВСД' : `${uuids.length} ВСД`}… (до минуты на каждый)`, error: '', result: '' });
    try {
      const r = await call({ action: 'accept', uuids });
      const doneSet = new Set(r.done.map((d) => d.uuid));
      const lines = [];
      if (r.done.length) lines.push(`Погашено: <b>${r.done.length}</b> — ${r.done.map((d) => esc(d.product)).join(', ')}.`);
      if (r.failed.length) lines.push(`<span style="color:var(--danger)">Не погашено: ${r.failed.map((f) => esc(f.error)).join('; ')}</span>`);
      set({ busy: '', result: lines.join('<br>'), docs: (st.docs || []).filter((d) => !doneSet.has(d.uuid)), picked: new Set([...(st.picked || [])].filter((u) => !doneSet.has(u))) });
      if (r.done.length) toast(`Погашено ВСД: ${r.done.length}`);
    } catch (e) { set({ busy: '', error: e.message || 'Не удалось погасить' }); }
  };
  document.querySelectorAll('.f-merc-one').forEach((b) => { b.onclick = (e) => { e.preventDefault(); accept([b.dataset.u]); }; });
  document.querySelectorAll('.f-merc-pick').forEach((c) => { c.onchange = () => { const p = st.picked || new Set(); if (c.checked) p.add(c.dataset.u); else p.delete(c.dataset.u); set({ picked: p }); }; });
  if ($('f-merc-all')) $('f-merc-all').onclick = () => { const all = st.docs || []; set({ picked: (st.picked && st.picked.size === all.length) ? new Set() : new Set(all.map((d) => d.uuid)) }); };
  if ($('f-merc-many')) $('f-merc-many').onclick = () => accept([...(st.picked || [])].slice(0, 30));
  if ($('f-merc-save')) {
    $('f-merc-save').onclick = async () => {
      const v = (id) => ($(id)?.value || '').trim();
      $('f-merc-save').disabled = true;
      try {
        const status = await call({ action: 'settings', settings: {
          login: v('f-merc-login'), password: v('f-merc-password'), apiKey: v('f-merc-apikey'), userLogin: v('f-merc-user'),
          issuerId: v('f-merc-issuer'), enterpriseGuid: v('f-merc-ent'), enterpriseName: v('f-merc-entname'),
          env: $('f-merc-env').value, alerts: $('f-merc-alerts').checked,
        } });
        toast('«Меркурий» подключён');
        set({ status, error: '', open: false, docs: null });
        load();
      } catch (e) { set({ error: e.message || 'Не удалось сохранить' }); }
    };
  }
  if ($('f-merc-off')) {
    $('f-merc-off').onclick = async () => {
      if (!(await uiConfirm('Отключить «Меркурий»? Доступы к Ветис.API удалятся из ZalPOS.', { title: 'Отключить?', ok: 'Отключить' }))) return;
      try { set({ status: await call({ action: 'disconnect' }), docs: null, result: '' }); } catch (e) { set({ error: e.message }); }
    };
  }
}

// ---------- Вебхуки (saas-gateway/webhooks.js): события заведения на адрес владельца
const webhooksCache = new Map(); // tenantId → { hooks, events, max } | { error } | null
const webhookFresh = new Map(); // tenantId → { id, secret } — секрет показываем один раз

function webhooksBoxHtml(tenantId) {
  const st = webhooksCache.get(tenantId);
  const fresh = webhookFresh.get(tenantId);
  const intro = `<p class="small muted" style="margin-top:0">ZalPOS сам отправит событие на ваш адрес, как только оно случится:
    чек закрыт, смена закрыта, новая бронь, доставка, стоп-лист, склад. Так подключаются amoCRM, Битрикс24, 1С, свой сайт
    или сервисы-связки (Albato, ApiX-Drive, n8n): там создайте «вебхук» и вставьте его адрес сюда. Имён, телефонов и адресов
    гостей в событиях нет.</p>`;
  if (st === undefined || st === null) return `${intro}<p class="small muted">Загружаю…</p>`;
  if (st.error) return `${intro}<p class="small" style="color:var(--danger)">${esc(st.error)}</p><button class="btn btn-ghost" id="f-wh-retry">Повторить</button>`;
  const ev = st.events || {};
  const last = (h) => {
    const r = (h.recent || [])[0];
    if (!r) return 'отправок ещё не было';
    const ok = r.status >= 200 && r.status < 300;
    return `${ok ? '✅' : '⚠️'} ${esc(isoToText(r.at))} · ${esc(r.event)} · ${r.status ? `ответ ${r.status}` : esc(r.error || 'нет связи')}`;
  };
  const row = (h) => `
    <div style="padding:10px 0;border-bottom:1px solid var(--border)">
      <div style="word-break:break-all"><b>${esc(h.url)}</b>${h.active ? '' : ' <span class="small" style="color:var(--danger)">выключен</span>'}</div>
      <div class="small muted">${h.events.map((e) => esc(ev[e] || e)).join(' · ')}</div>
      <div class="small muted">Последняя отправка: ${last(h)}${h.disabledReason ? ` · ${esc(h.disabledReason)}` : ''}</div>
      <div style="display:flex;flex-wrap:wrap;gap:8px;margin-top:8px">
        <button class="btn btn-ghost f-wh-test" data-id="${esc(h.id)}" style="width:auto;padding:0 16px">Проверить</button>
        <button class="btn btn-ghost f-wh-toggle" data-id="${esc(h.id)}" data-on="${h.active ? '0' : '1'}" style="width:auto;padding:0 16px">${h.active ? 'Выключить' : 'Включить'}</button>
        <button class="btn btn-ghost f-wh-del" data-id="${esc(h.id)}" style="width:auto;padding:0 16px;color:var(--danger)">Удалить</button>
      </div>
    </div>`;
  return `${intro}
    ${fresh ? `
      <div style="border:1px solid var(--primary);border-radius:10px;padding:12px;margin-bottom:12px">
        <div class="small"><b>Секрет подписи — сохраните его сейчас.</b> Больше мы его не покажем. По нему ваш сервис
        проверяет, что событие пришло от ZalPOS (заголовок <code>X-ZalPOS-Signature</code>). Если сервис-связка подпись не
        проверяет — секрет можно не вставлять.</div>
        <div style="font-family:var(--mono, monospace);word-break:break-all;margin:8px 0;user-select:all">${esc(fresh.secret)}</div>
        <button class="btn btn-primary" id="f-wh-copy">Скопировать секрет</button>
        <button class="btn btn-ghost" id="f-wh-hide" style="margin-top:8px">Я сохранил секрет</button>
      </div>` : ''}
    ${st.hooks.length ? st.hooks.map(row).join('') : '<p class="small muted">Вебхуков пока нет.</p>'}
    ${st.hooks.length < (st.max || 5) ? `
      <label class="field" style="margin-top:12px"><span>Адрес (https://…)</span>
        <input id="f-wh-url" maxlength="500" inputmode="url" placeholder="https://… — адрес вебхука из вашей CRM или сервиса">
      </label>
      <div class="small" style="font-weight:600;margin:4px 0 6px">Какие события отправлять</div>
      ${Object.entries(ev).map(([k, label]) => `
        <label class="small" style="display:flex;gap:8px;align-items:flex-start;margin:4px 0">
          <input type="checkbox" class="f-wh-ev" value="${esc(k)}" ${k === 'order.closed' ? 'checked' : ''} style="width:auto;margin-top:2px">
          <span>${esc(label)}</span>
        </label>`).join('')}
      <button class="btn btn-ghost" id="f-wh-create" style="margin-top:8px">Добавить вебхук</button>` : `<p class="small muted">Не больше ${st.max || 5} вебхуков — удалите ненужный, чтобы добавить новый.</p>`}
    <div id="f-wh-msg" class="small" style="margin-top:8px"></div>
    <details style="margin-top:12px"><summary class="small"><b>Для программиста</b></summary>
      <div class="small" style="margin-top:8px">POST JSON: <code>{"id":"evt_…","type":"order.closed","createdAt":"…","venueId":"…","data":{…}}</code>.
        Заголовки: <code>X-ZalPOS-Event</code>, <code>X-ZalPOS-Delivery</code> (id события — повтор приходит с тем же id),
        <code>X-ZalPOS-Signature: t=&lt;unix&gt;,v1=&lt;HMAC-SHA256(секрет, "t.тело")&gt;</code>.</div>
      <div class="small muted" style="margin-top:6px">Ответьте 2xx за 10 секунд. Нет ответа — повторим через 1 мин, 5 мин, 30 мин, 2 ч и 6 ч;
        20 неудач подряд — вебхук выключится, владельцу придёт сигнал в бот заведения. Данные чека и Z-отчёта — в том же
        виде, что в открытом API.</div>
    </details>`;
}

function bindWebhooksBox(tenantId, redraw) {
  const load = async () => {
    try {
      const r = await callSaasGateway('webhooks', { tenantId, action: 'list' });
      webhooksCache.set(tenantId, r.data);
    } catch (e) {
      webhooksCache.set(tenantId, { error: e.message || 'Не удалось загрузить вебхуки' });
    }
    redraw();
  };
  if (!webhooksCache.has(tenantId)) { webhooksCache.set(tenantId, null); load(); return; }
  const msg = (t, bad) => { const el = $('f-wh-msg'); if (el) { el.textContent = t; el.style.color = bad ? 'var(--danger)' : ''; } };
  const act = async (body, okText) => {
    try {
      const r = await callSaasGateway('webhooks', { tenantId, ...body });
      webhooksCache.set(tenantId, { ...webhooksCache.get(tenantId), hooks: r.data.hooks });
      if (okText) toast(okText);
      redraw();
      return r.data;
    } catch (e) {
      msg(e.message || 'Не получилось', true);
      return null;
    }
  };
  if ($('f-wh-retry')) $('f-wh-retry').onclick = () => { webhooksCache.set(tenantId, null); redraw(); load(); };
  if ($('f-wh-copy')) $('f-wh-copy').onclick = () => copyToClipboard(webhookFresh.get(tenantId)?.secret || '');
  if ($('f-wh-hide')) $('f-wh-hide').onclick = () => { webhookFresh.delete(tenantId); redraw(); };
  if ($('f-wh-create')) {
    $('f-wh-create').onclick = async () => {
      const url = ($('f-wh-url').value || '').trim();
      const events = [...document.querySelectorAll('.f-wh-ev:checked')].map((x) => x.value);
      if (!/^https:\/\//i.test(url)) { msg('Вставьте адрес, который начинается с https://', true); return; }
      if (!events.length) { msg('Отметьте хотя бы одно событие', true); return; }
      $('f-wh-create').disabled = true;
      const d = await act({ action: 'create', url, events });
      if (d) { webhookFresh.set(tenantId, { id: d.id, secret: d.secret }); redraw(); }
      else if ($('f-wh-create')) $('f-wh-create').disabled = false;
    };
  }
  document.querySelectorAll('.f-wh-test').forEach((b) => {
    b.onclick = async () => {
      b.disabled = true;
      const d = await act({ action: 'test', hookId: b.dataset.id });
      const r = d && d.result;
      if (r) toast(r.status >= 200 && r.status < 300 ? `Работает: адрес ответил ${r.status} за ${r.ms} мс` : `Не дошло: ${r.status ? `ответ ${r.status}` : r.error || 'нет связи'}`);
    };
  });
  document.querySelectorAll('.f-wh-toggle').forEach((b) => {
    b.onclick = () => { b.disabled = true; act({ action: 'update', hookId: b.dataset.id, active: b.dataset.on === '1' }, b.dataset.on === '1' ? 'Вебхук включён' : 'Вебхук выключен'); };
  });
  document.querySelectorAll('.f-wh-del').forEach((b) => {
    b.onclick = async () => {
      if (!(await uiConfirm('Удалить вебхук? События на этот адрес больше не придут.'))) return;
      b.disabled = true;
      act({ action: 'delete', hookId: b.dataset.id }, 'Вебхук удалён');
    };
  });
}

function bindApiKeysBox(tenantId, redraw) {
  const load = async () => {
    try {
      const r = await callSaasGateway('apiKeys', { tenantId, action: 'list' });
      apiKeysCache.set(tenantId, { keys: r.data.keys || [] });
    } catch (e) {
      apiKeysCache.set(tenantId, { error: e.message || 'Не удалось загрузить ключи' });
    }
    redraw();
  };
  if (!apiKeysCache.has(tenantId)) {
    apiKeysCache.set(tenantId, null);
    load();
    return;
  }
  const msg = (t, bad) => { const el = $('f-api-msg'); if (el) { el.textContent = t; el.style.color = bad ? 'var(--danger)' : ''; } };
  if ($('f-api-retry')) $('f-api-retry').onclick = () => { apiKeysCache.set(tenantId, null); redraw(); load(); };
  if ($('f-api-copy')) $('f-api-copy').onclick = () => copyToClipboard(apiKeyFresh.get(tenantId));
  if ($('f-api-hide')) $('f-api-hide').onclick = () => { apiKeyFresh.delete(tenantId); redraw(); };
  if ($('f-api-create')) {
    $('f-api-create').onclick = async () => {
      const name = ($('f-api-name').value || '').trim();
      if (!name) { msg('Напишите, для чего ключ — так проще понять, какой отозвать.', true); return; }
      $('f-api-create').disabled = true;
      try {
        const r = await callSaasGateway('apiKeys', { tenantId, action: 'create', name });
        apiKeyFresh.set(tenantId, r.data.key);
        $('f-api-name').value = '';
        await load();
      } catch (e) {
        msg(e.message || 'Не удалось создать ключ', true);
        if ($('f-api-create')) $('f-api-create').disabled = false;
      }
    };
  }
  document.querySelectorAll('.f-api-revoke').forEach((b) => {
    b.onclick = async () => {
      if (!(await uiConfirm('Отозвать ключ? Программы, которые работают с ним, сразу потеряют доступ.'))) return;
      b.disabled = true;
      try {
        await callSaasGateway('apiKeys', { tenantId, action: 'revoke', keyId: b.dataset.key });
        toast('Ключ отозван');
        await load();
      } catch (e) {
        msg(e.message || 'Не удалось отозвать ключ', true);
        b.disabled = false;
      }
    };
  });
}

function bindTelegramBox(tenantId, redraw) {
  const refresh = async () => {
    try {
      const r = await callSaasGateway('telegramStatus', { tenantId });
      tgStatusCache.set(tenantId, r.data);
    } catch (e) {
      tgStatusCache.set(tenantId, { error: e.message || 'Не удалось узнать статус бота' });
    }
    redraw();
  };
  if (!tgStatusCache.has(tenantId)) {
    tgStatusCache.set(tenantId, null);
    refresh();
    return;
  }
  const msg = (t, bad) => { const el = $('f-tg-msg'); if (el) { el.textContent = t; el.style.color = bad ? 'var(--danger)' : ''; } };
  // У сети бот и его настройки общие: другие точки перечитают статус, а не
  // отправят на сервер устаревший список доступа.
  const dropOtherPoints = () => {
    if (!(tgStatusCache.get(tenantId) || {}).chain) return;
    for (const k of [...tgStatusCache.keys()]) if (k !== tenantId) tgStatusCache.delete(k);
  };
  const openLink = async (kind, hint) => {
    // Окно — сразу по клику: после await браузер его заблокирует.
    const win = window.open('', '_blank');
    try {
      const r = await callSaasGateway('telegramLinkCode', { tenantId, kind });
      if (win) win.location = r.data.link; else location.href = r.data.link;
      msg(hint);
    } catch (e) {
      if (win) win.close();
      msg(e.message, true);
    }
  };
  if ($('f-tg-setup')) $('f-tg-setup').onclick = async () => {
    const token = ($('f-tg-token').value || '').trim();
    if (!token) return msg('Вставьте токен из @BotFather', true);
    $('f-tg-setup').disabled = true;
    try {
      await callSaasGateway('telegramSetup', { tenantId, token });
      $('f-tg-token').value = '';
      tgStatusCache.clear();
      redraw();
    } catch (e) {
      msg(e.message, true);
      $('f-tg-setup').disabled = false;
    }
  };
  if ($('f-tg-owner')) $('f-tg-owner').onclick = () => openLink('owner', 'Нажмите «Запустить» в Telegram — и вы подключены, если ваш Telegram ID в списке. Обновите страницу, чтобы увидеть.');
  if ($('f-tg-staff')) $('f-tg-staff').onclick = () => openLink('staff', 'Выберите рабочую группу в Telegram и добавьте бота — группа подключится сама. Добавлять бота должен человек из списка с правами владельца.');
  // Кто управляет ботом: список уходит на сервер целиком.
  const saveAccess = async (allowed, done) => {
    try {
      const r = await callSaasGateway('telegramAccess', { tenantId, allowed });
      dropOtherPoints();
      const st = tgStatusCache.get(tenantId);
      if (st) {
        st.allowed = r.data.allowed;
        st.owners = r.data.owners || [];
      }
      redraw();
      if (done) msg(done);
    } catch (e) {
      msg(e.message, true);
    }
  };
  if ($('f-tg-add')) $('f-tg-add').onclick = () => {
    const id = ($('f-tg-uid').value || '').replace(/\s+/g, '');
    if (!/^[1-9]\d{0,14}$/.test(id)) return msg('Telegram ID — это число. Напишите своему боту /id — он пришлёт его.', true);
    const st = tgStatusCache.get(tenantId) || {};
    const list = (st.allowed || []).filter((a) => String(a.id) !== id);
    list.push({ id, name: ($('f-tg-uname').value || '').trim(), role: $('f-tg-urole').value });
    saveAccess(list, 'Добавлено. Теперь этот человек может управлять ботом.');
  };
  document.querySelectorAll('.f-tg-del').forEach((el) => {
    el.onclick = async () => {
      const st = tgStatusCache.get(tenantId) || {};
      const a = (st.allowed || [])[Number(el.dataset.i)];
      if (!a || !(await uiConfirm(`Убрать ${a.name || 'ID ' + a.id} из списка? Бот перестанет его слушаться, отчёты приходить не будут.`))) return;
      saveAccess((st.allowed || []).filter((_, i) => i !== Number(el.dataset.i)), 'Убрано.');
    };
  });
  document.querySelectorAll('.f-tg-notify').forEach((el) => {
    el.onchange = async () => {
      const notify = {};
      document.querySelectorAll('.f-tg-notify').forEach((x) => { notify[x.dataset.key] = x.checked; });
      try {
        await callSaasGateway('telegramNotify', { tenantId, notify });
        dropOtherPoints();
        const st = tgStatusCache.get(tenantId);
        if (st) st.notify = notify;
      } catch (e) {
        el.checked = !el.checked;
        msg(e.message, true);
      }
    };
  });
  if ($('f-tg-join')) $('f-tg-join').onclick = async () => {
    const st = tgStatusCache.get(tenantId) || {};
    const cb = st.chainBot || {};
    if (!(await uiConfirm(`Перевести точку на бот сети @${cb.username}? Этот бот (@${st.username}) отключится. `
      + 'Список «Кто управляет ботом» перенесётся в бот сети. Владельцу и управляющим — открыть бота сети и нажать «Запустить», '
      + 'рабочую группу точки — подключить заново кнопкой «Подключить группу этой точки».'))) return;
    $('f-tg-join').disabled = true;
    try {
      await callSaasGateway('telegramJoinChain', { tenantId });
      tgStatusCache.clear();
      redraw();
    } catch (e) {
      msg(e.message, true);
      $('f-tg-join').disabled = false;
    }
  };
  if ($('f-tg-unlink')) $('f-tg-unlink').onclick = async () => {
    const st = tgStatusCache.get(tenantId) || {};
    if (!(await uiConfirm(st.chain
      ? `Отключить бота всей сети «${st.chain.name}»? Уведомления и кнопки перестанут работать во всех точках.`
      : 'Отключить бота заведения? Уведомления и кнопки в Telegram перестанут работать.'))) return;
    try {
      await callSaasGateway('telegramUnlink', { tenantId });
      // У сети бот общий — статус других точек тоже устарел.
      tgStatusCache.clear();
      redraw();
    } catch (e) {
      msg(e.message, true);
    }
  };
}

/** Вызов saas-gateway с ID-токеном пользователя. Бросает Error с текстом,
 *  который можно показать пользователю. */
/** Скачать файл (docx, csv), который сервер отдаёт по POST. */
async function downloadFromGateway(path, data, fallbackName) {
  const idToken = await state.auth.currentUser?.getIdToken();
  const res = await netFetch(`${SAAS_GATEWAY_URL}/${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...(idToken ? { Authorization: `Bearer ${idToken}` } : {}) },
    body: JSON.stringify(data || {}),
  }, 180000);
  if (!res.ok) {
    const json = await res.json().catch(() => null);
    throw new Error(json?.error || `Сервис ответил ошибкой (${res.status})`);
  }
  const cd = res.headers.get('Content-Disposition') || '';
  const m = cd.match(/filename\*=UTF-8''([^;]+)/);
  const name = m ? decodeURIComponent(m[1]) : fallbackName;
  const url = URL.createObjectURL(await res.blob());
  const a = document.createElement('a');
  a.href = url;
  a.download = name;
  document.body.appendChild(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 5000);
  return name;
}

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

/** Долгие действия сервера (перенос данных, копии, удаление, сборки) — ждём дольше. */
const LONG_CALL = /import|migrat|backup|Backup|Delete|Purge|purge|authBackend|build|Build|restore|export|Export|robokassaCheck|aiKey|ai[A-Z]/;

const prevMonthIso = () => { const d = new Date(); d.setDate(1); d.setMonth(d.getMonth() - 1); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}`; };

async function callSaasGateway(path, data, { forceRefresh = false } = {}) {
  if (!SAAS_GATEWAY_URL) {
    throw new Error(
      'SAAS_GATEWAY_URL не задан в console.js — заведите свой сервис (см. saas-gateway/README.md) и пропишите его адрес.'
    );
  }
  // forceRefresh — сразу после reauthenticate(): серверу нужен токен со
  // свежим auth_time (requireRecentAuth).
  const idToken = await state.auth.currentUser?.getIdToken(forceRefresh);
  const res = await netFetch(`${SAAS_GATEWAY_URL}/${path}`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      ...(idToken ? { Authorization: `Bearer ${idToken}` } : {}),
    },
    body: JSON.stringify(data || {}),
  }, LONG_CALL.test(path) ? 300000 : 60000);
  const json = await res.json().catch(() => null);
  // 401 — токен устарел или отозван (например, сразу после того, как задали
  // пароль, или пароль сменили на другом устройстве): один раз повторяем со
  // свежим. Сервер отвечает 401 до любых изменений, так что повтор безопасен.
  // Пауза — отзыв считается по секундам: токен той же секунды тоже отозван.
  if (res.status === 401 && idToken && !forceRefresh) {
    await new Promise((r) => setTimeout(r, 1100));
    return callSaasGateway(path, data, { forceRefresh: true });
  }
  if (!res.ok) {
    const err = new Error(json?.error || `Сервис ответил ошибкой (${res.status})`);
    if (json?.code) err.code = json.code;
    err.status = res.status;
    throw err;
  }
  return { data: json };
}

/** Письмо входа, смены пароля или подтверждения почты в оформлении ZalPOS
 *  (handleSendAuthEmail). Сервер не смог — отправляет Firebase своим
 *  шаблоном (fallback). Упор в лимит (429) не обходим. */
async function sendAuthEmail(type, email, fallback, continueHashPath = '#/') {
  try {
    await callSaasGateway('sendAuthEmail', {
      type, email, continueUrl: `${location.origin}${location.pathname}${continueHashPath}`,
    });
  } catch (e) {
    if (e?.status === 429) throw e;
    await fallback();
  }
}

/** Логотип в saas-gateway. XMLHttpRequest, а не fetch: только у него есть
 *  прогресс отправки. Возвращает { xhr, promise } — xhr для отмены и
 *  проверки зависания, promise отдаёт путь файла без домена. */
function uploadBrandingLogoToGateway(tenantId, file, onProgress) {
  const xhr = new XMLHttpRequest();
  const promise = new Promise((resolve, reject) => {
    xhr.open('POST', `${SAAS_GATEWAY_URL}/uploadBrandingLogo?tenantId=${encodeURIComponent(tenantId)}`);
    xhr.upload.onprogress = (ev) => {
      if (ev.lengthComputable && onProgress) onProgress(Math.round((ev.loaded / ev.total) * 100));
    };
    xhr.onload = () => {
      let json = null;
      try { json = JSON.parse(xhr.responseText); } catch (_) { /* пустой ответ — ошибка ниже */ }
      if (xhr.status >= 200 && xhr.status < 300 && json?.path) resolve(json.path);
      else reject(new Error(json?.error || `Сервис ответил ошибкой (${xhr.status})`));
    };
    xhr.onerror = () => reject(new Error('Не удалось связаться с сервером'));
    xhr.onabort = () => reject(Object.assign(new Error('Загрузка отменена'), { code: 'upload/canceled' }));
    state.auth.currentUser.getIdToken().then((idToken) => {
      xhr.setRequestHeader('Authorization', `Bearer ${idToken}`);
      xhr.setRequestHeader('Content-Type', file.type);
      xhr.send(file);
    }, reject);
  });
  return { xhr, promise };
}

/** Иконка веб-версии гостя для главного экрана телефона: квадрат 512 и 192
 *  из логотипа — прозрачный логотип на фоне бренда с полями (подходит и для
 *  круглой «маски» Android), квадратный непрозрачный — во весь размер.
 *  Сервер кладёт рядом с логотипом и вписывает в манифест (/guestManifest). */
const guestIconSig = (b) => `${b.logoUrl}|${b.backgroundColor || ''}`;
const guestIconTried = new Set();
function drawGuestIcon(img, size, bg) {
  const c = document.createElement('canvas');
  c.width = size; c.height = size;
  const g = c.getContext('2d');
  const w = img.naturalWidth || img.width, h = img.naturalHeight || img.height;
  // Квадратный логотип без прозрачных углов — сам по себе иконка.
  let full = false;
  if (w && h && Math.abs(w / h - 1) < 0.08) {
    const t = document.createElement('canvas');
    t.width = 8; t.height = 8;
    const tg = t.getContext('2d');
    tg.drawImage(img, 0, 0, 8, 8);
    const px = tg.getImageData(0, 0, 8, 8).data;
    full = [0, 7, 56, 63].every((i) => px[i * 4 + 3] > 245);
  }
  g.fillStyle = /^#[0-9A-Fa-f]{6}$/.test(bg || '') ? bg : '#141414';
  g.fillRect(0, 0, size, size);
  g.imageSmoothingQuality = 'high';
  if (full) {
    g.drawImage(img, 0, 0, size, size);
  } else {
    const box = size * 0.64;
    const k = Math.min(box / w, box / h);
    g.drawImage(img, (size - w * k) / 2, (size - h * k) / 2, w * k, h * k);
  }
  return new Promise((resolve, reject) => c.toBlob((b) => (b ? resolve(b) : reject(new Error('не нарисовалась'))), 'image/png'));
}
async function ensureGuestIcons(tenantId, chainId, b) {
  if (!b || !b.logoUrl || b.guestIconOf === guestIconSig(b)) return;
  const sig = guestIconSig(b);
  const owner = (/\/branding\/([A-Za-z0-9_-]{1,64})\/logo\./.exec(b.logoUrl) || [])[1];
  if (!owner || guestIconTried.has(sig) || !state.auth?.currentUser) return;
  guestIconTried.add(sig);
  try {
    const img = await new Promise((resolve, reject) => {
      const i = new Image();
      i.crossOrigin = 'anonymous';
      i.onload = () => resolve(i);
      i.onerror = () => reject(new Error('логотип не загрузился'));
      i.src = `${SAAS_GATEWAY_URL}/brandingLogoFile?tenantId=${encodeURIComponent(owner)}&v=${Date.now()}`;
    });
    const token = await state.auth.currentUser.getIdToken();
    for (const size of [512, 192]) {
      const blob = await drawGuestIcon(img, size, b.backgroundColor);
      const r = await netFetch(`${SAAS_GATEWAY_URL}/uploadBrandingIcon?tenantId=${encodeURIComponent(owner)}&size=${size}`, {
        method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'image/png' }, body: blob,
      });
      if (!r.ok) throw new Error(`сервер ответил ${r.status}`);
    }
    await writeBrandingConfig(tenantId, { guestIconOf: sig, guestIconAt: Date.now() }, chainId);
  } catch (e) {
    console.warn('Иконка веб-версии гостя не обновилась:', e?.message || e);
  }
}

const state = {
  auth: null,
  db: null,
  uid: null,
  tenants: [],        // [{ id, role, name, slug }] — заведения этого владельца
  tenantsLoaded: false,
  activeTenantId: null,
  isSuperAdmin: false,
  accountSubs: [],     // подписки уровня аккаунта (список заведений)
  screenSubs: [],       // подписки текущего экрана (данные одного заведения)
  authLinkError: null,  // см. boot() — ссылка входа устарела/уже использована
};

const $ = (id) => document.getElementById(id);
const screenEl = () => $('screen');

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => (
    { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
  ));
}

// ---- Вложения обращений в поддержку: скриншоты и файлы. Лежат на сервере
// платформы (не в открытом доступе) — показываем, скачивая по входу.
const SUPPORT_MAX_FILES = 5;
// Сколько дней удалённое устройство можно восстановить (как DEVICE_RESTORE_DAYS в saas-gateway).
const DEVICE_RESTORE_DAYS = 30;
const SUPPORT_MAX_BYTES = 15 * 1024 * 1024;
const SUPPORT_ACCEPT = 'image/png,image/jpeg,image/webp,image/gif,application/pdf,text/plain,video/mp4,application/zip,.zip,.docx,.xlsx,.txt,.pdf';
const SUPPORT_EXT_TYPES = {
  png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', webp: 'image/webp', gif: 'image/gif', pdf: 'application/pdf',
  txt: 'text/plain', log: 'text/plain', mp4: 'video/mp4', zip: 'application/zip',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
};
const supportFileType = (f) => {
  const byExt = SUPPORT_EXT_TYPES[String(f.name || '').split('.').pop().toLowerCase()] || '';
  return Object.values(SUPPORT_EXT_TYPES).includes(f.type) ? f.type : byExt;
};

const dropPreviews = (list) => list.forEach((a) => { if (a.preview) URL.revokeObjectURL(a.preview); });

/** Проверить и добавить выбранные или вставленные файлы в черновик. */
function addSupportFiles(list, files) {
  for (const f of Array.from(files || [])) {
    if (list.length >= SUPPORT_MAX_FILES) { toast(`Не больше ${SUPPORT_MAX_FILES} файлов в сообщении`); break; }
    const type = supportFileType(f);
    if (!type) { toast(`«${f.name}»: такой тип не принимаем — картинка, PDF, текст, Word, Excel, ZIP или MP4`); continue; }
    if (f.size > SUPPORT_MAX_BYTES) { toast(`«${f.name}» больше 15 МБ`); continue; }
    // Скриншот из буфера приходит как «image.png» — дадим понятное имя.
    const name = /^image\.(png|jpe?g)$/i.test(f.name || '') ? `скриншот-${new Date().toLocaleTimeString('ru-RU').replace(/:/g, '-')}.png` : (f.name || 'файл');
    list.push({ file: f, type, name, size: f.size, preview: type.startsWith('image/') ? URL.createObjectURL(f) : '' });
  }
}

function pendingFilesHtml(list, cls) {
  if (!list.length) return '';
  return `<div class="att-list">${list.map((a, i) => `
    <div class="att-pending">
      ${a.preview ? `<img src="${esc(a.preview)}" alt="">` : '<span class="att-ico">📄</span>'}
      <span class="att-name">${esc(a.name)}<small>${fmtBytes(a.size)}</small></span>
      <button type="button" class="att-rm ${cls}" data-i="${i}" aria-label="Убрать">×</button>
    </div>`).join('')}</div>`;
}

async function uploadSupportFiles(ticketId, list) {
  const token = await state.auth.currentUser?.getIdToken();
  const out = [];
  // Частями по 768 КБ: перед сервером стоит nginx, который большие тела режет.
  const CHUNK = 768 * 1024;
  for (const a of list) {
    const parts = Math.max(1, Math.ceil(a.file.size / CHUNK));
    const upload = Array.from(crypto.getRandomValues(new Uint8Array(12)), (b) => b.toString(16).padStart(2, '0')).join('');
    let json = null;
    for (let i = 0; i < parts; i++) {
      const res = await netFetch(`${SAAS_GATEWAY_URL}/supportUpload?ticketId=${encodeURIComponent(ticketId)}&name=${encodeURIComponent(a.name)}&upload=${upload}&part=${i}&parts=${parts}`, {
        method: 'POST', headers: { 'Content-Type': a.type, ...(token ? { Authorization: `Bearer ${token}` } : {}) },
        body: a.file.slice(i * CHUNK, (i + 1) * CHUNK),
      });
      json = await res.json().catch(() => null);
      if (!res.ok) throw new Error(`«${a.name}»: ${json?.error || (res.status === 413 ? 'файл слишком большой' : `ошибка ${res.status}`)}`);
    }
    out.push({ id: json.id, name: json.name, type: json.type, size: json.size });
  }
  return out;
}

const supportBlobs = new Map(); // `${ticketId}/${fileId}` -> objectURL
async function supportFileUrl(ticketId, fileId) {
  const key = `${ticketId}/${fileId}`;
  if (supportBlobs.has(key)) return supportBlobs.get(key);
  const token = await state.auth.currentUser?.getIdToken();
  const res = await netFetch(`${SAAS_GATEWAY_URL}/supportFile?t=${encodeURIComponent(ticketId)}&f=${encodeURIComponent(fileId)}`, {
    headers: token ? { Authorization: `Bearer ${token}` } : {},
  });
  if (!res.ok) throw new Error(res.status === 404 ? 'файл не найден' : `ошибка ${res.status}`);
  const url = URL.createObjectURL(await res.blob());
  supportBlobs.set(key, url);
  return url;
}

function attachmentsHtml(ticketId, list) {
  const files = (Array.isArray(list) ? list : []).filter((a) => a && a.id).slice(0, SUPPORT_MAX_FILES);
  if (!files.length) return '';
  return `<div class="att-list">${files.map((a) => (String(a.type || '').startsWith('image/')
    ? `<button type="button" class="att-thumb f-att" data-t="${esc(ticketId)}" data-f="${esc(a.id)}" data-name="${esc(a.name || '')}" title="${esc(a.name || '')}">
         <img data-att="${esc(ticketId)}|${esc(a.id)}" alt="${esc(a.name || 'скриншот')}"></button>`
    : `<button type="button" class="att-file f-att" data-t="${esc(ticketId)}" data-f="${esc(a.id)}" data-name="${esc(a.name || '')}" data-dl="1">
         <span class="att-ico">📄</span><span class="att-name">${esc(a.name || 'файл')}<small>${a.size ? fmtBytes(a.size) : ''}</small></span></button>`)).join('')}</div>`;
}

/** Подгрузить миниатюры и повесить открытие/скачивание. */
function bindAttachments(root) {
  root.querySelectorAll('img[data-att]').forEach((img) => {
    if (img.src) return;
    const [t, f] = img.dataset.att.split('|');
    supportFileUrl(t, f).then((url) => { img.src = url; }).catch(() => { img.alt = 'не загрузилось'; });
  });
  root.querySelectorAll('.f-att').forEach((el) => {
    el.onclick = async () => {
      try {
        const url = await supportFileUrl(el.dataset.t, el.dataset.f);
        if (el.dataset.dl) {
          const a = document.createElement('a');
          a.href = url; a.download = el.dataset.name || 'файл';
          document.body.appendChild(a); a.click(); a.remove();
        } else {
          window.open(url, '_blank', 'noopener');
        }
      } catch (e) {
        toast(`Не удалось открыть файл: ${e?.message || e}`);
      }
    };
  });
}

/** Кнопка «Прикрепить», выбор файлов и вставка скриншота (Ctrl+V) в поле. */
function bindAttachPicker({ button, input, pasteInto, list, redraw }) {
  if (button && input) {
    button.onclick = () => input.click();
    input.onchange = () => { addSupportFiles(list, input.files); input.value = ''; redraw(); };
  }
  if (pasteInto) {
    pasteInto.onpaste = (e) => {
      const files = Array.from(e.clipboardData?.files || []);
      if (!files.length) return;
      e.preventDefault();
      addSupportFiles(list, files);
      redraw();
    };
  }
}

// Текст объявления: ссылки кликабельны, переносы строк сохраняются
// (white-space: pre-line у контейнера). Ссылку ищем в исходном тексте и
// экранируем по частям — иначе «->» сразу за адресом попадал бы в ссылку.
const LINK_RE = /\b(?:https?:\/\/|www\.)[^\s<>"'«»]+[^\s<>"'«».,;:!?)\]]/gi;
/** Текст с переносами и ссылками; bold — **жирное** из ответов поддержки. */
function richText(text, { bold = false } = {}) {
  const raw = String(text ?? '');
  const fmt = (part) => (bold ? esc(part).replace(/\*\*([^*\n]{1,200})\*\*/g, '<b>$1</b>') : esc(part));
  // Набрано одной строкой со стрелками «->» между пунктами (переносы
  // потерялись при вставке) — стрелка и есть перенос.
  const src = raw.includes('\n') ? raw : raw.replace(/\s+->\s+/g, '\n');
  let out = '';
  let last = 0;
  for (const m of src.matchAll(LINK_RE)) {
    const url = m[0];
    const href = /^https?:/i.test(url) ? url : `https://${url}`;
    out += fmt(src.slice(last, m.index)) +
      `<a href="${esc(href)}" target="_blank" rel="noopener noreferrer" class="rich-link">${esc(url)}</a>`;
    last = m.index + url.length;
  }
  out += fmt(src.slice(last));
  // «**zalpos.ru**» — жирная ссылка; оставшиеся «**» не показываем.
  return bold ? out.replace(/\*\*((?:(?!\*\*)[^\n]){1,200}?)\*\*/g, '<b>$1</b>').replace(/\*\*/g, '') : out;
}

// 1×1 прозрачный GIF — заглушка для <img src> логотипа, пока своего нет:
// пустой src сам по себе триггерит повторный запрос текущей страницы.
const TRANSPARENT_PIXEL = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBTAA7';

function colorFieldHtml(id, label, value, editable) {
  return `
    <div class="row" style="margin-bottom:10px">
      <div style="width:84px" class="small muted">${esc(label)}</div>
      <input type="color" id="${id}" value="${esc(value)}"
        style="width:44px;height:36px;padding:2px;flex:none" ${editable ? '' : 'disabled'}>
      <div class="grow small muted" id="${id}-hex">${esc(value)}</div>
    </div>
  `;
}

// Контраст по WCAG 2, как _contrastRatio в lib/theme/app_theme.dart:
// предупреждаем до сохранения, а приложение само откатит нечитаемую пару
// фон/текст на цвета по умолчанию.
function hexToRgb01(hex) {
  let h = String(hex ?? '').replace('#', '');
  if (h.length === 3) h = h.split('').map((c) => c + c).join('');
  const num = parseInt(h, 16) || 0;
  return { r: ((num >> 16) & 255) / 255, g: ((num >> 8) & 255) / 255, b: (num & 255) / 255 };
}
function srgbChannel(c) {
  return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
}
function relativeLuminance(hex) {
  const { r, g, b } = hexToRgb01(hex);
  return 0.2126 * srgbChannel(r) + 0.7152 * srgbChannel(g) + 0.0722 * srgbChannel(b);
}
function contrastRatio(hexA, hexB) {
  const la = relativeLuminance(hexA) + 0.05;
  const lb = relativeLuminance(hexB) + 0.05;
  return la > lb ? la / lb : lb / la;
}

// Готовые гаммы для приложения гостя — подходят любому типу заведения, с
// запасом по контрасту фон/текст и кнопка/текст. Первая совпадает с
// брендингом по умолчанию (createTenant, BrandingConfig).
const PREMIUM_PALETTES = [
  { id: 'graphite-copper', name: 'Графит и медь', primaryColor: '#B35C30', secondaryColor: '#CFA567', buttonColor: '#B35C30', backgroundColor: '#15120F', textColor: '#F2EADF' },
  { id: 'midnight', name: 'Полночный синий', primaryColor: '#0B5ED7', secondaryColor: '#162A4A', buttonColor: '#0B5ED7', backgroundColor: '#02050B', textColor: '#F8FAFC' },
  { id: 'emerald', name: 'Изумрудная ночь', primaryColor: '#9C7A22', secondaryColor: '#0E2A20', buttonColor: '#9C7A22', backgroundColor: '#071510', textColor: '#F4EFDD' },
  { id: 'bordeaux', name: 'Бордовый бархат', primaryColor: '#9C4A57', secondaryColor: '#3B0D14', buttonColor: '#9C4A57', backgroundColor: '#170406', textColor: '#F7E9E9' },
  { id: 'onyxgold', name: 'Оникс и золото', primaryColor: '#8C6B18', secondaryColor: '#1C1C1C', buttonColor: '#8C6B18', backgroundColor: '#0A0A0A', textColor: '#F5EFD6' },
  { id: 'amethyst', name: 'Аметистовые сумерки', primaryColor: '#7A4FB0', secondaryColor: '#2A1B3D', buttonColor: '#7A4FB0', backgroundColor: '#0D0714', textColor: '#F3EAFB' },
  { id: 'copper', name: 'Тлеющая медь', primaryColor: '#B25C29', secondaryColor: '#2B1B14', buttonColor: '#B25C29', backgroundColor: '#120B08', textColor: '#FBEDE1' },
  { id: 'graphite', name: 'Графит и серебро', primaryColor: '#5B6472', secondaryColor: '#1D2024', buttonColor: '#5B6472', backgroundColor: '#0E0F11', textColor: '#F2F3F5' },
  { id: 'sandstone', name: 'Песочный светлый', primaryColor: '#B5652E', secondaryColor: '#E4D8C4', buttonColor: '#B5652E', backgroundColor: '#F3ECE1', textColor: '#2B1D12' },
];

// Основной цвет заведений, созданных с палитрой по умолчанию (нынешней и
// прежней «Полночный синий») — цвета ещё не настраивали.
const DEFAULT_PRIMARY_COLORS = ['#B35C30', '#0B5ED7'];

function paletteSwatchesHtml(selectedId) {
  return `
    <div class="palette-grid">
      ${PREMIUM_PALETTES.map((p) => `
        <button type="button" class="palette-swatch${p.id === selectedId ? ' selected' : ''}" data-palette="${esc(p.id)}">
          <span class="palette-swatch-colors">
            <span style="background:${esc(p.backgroundColor)}"></span>
            <span style="background:${esc(p.buttonColor)}"></span>
            <span style="background:${esc(p.textColor)}"></span>
          </span>
          <span class="palette-swatch-name">${esc(p.name)}</span>
        </button>
      `).join('')}
    </div>
  `;
}

let toastTimer = null;
function toast(msg) {
  const t = $('toast');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove('show'), 3200);
}

/** Закрытые объявления платформы — в localStorage этого браузера.
 *  Приватный режим и выключенное хранилище не должны ронять «Обзор». */
function dismissedBroadcastIds() {
  try {
    return new Set(JSON.parse(localStorage.getItem('dismissedBroadcasts') || '[]'));
  } catch (_) {
    return new Set();
  }
}
function dismissBroadcast(id) {
  try {
    const ids = dismissedBroadcastIds();
    ids.add(id);
    localStorage.setItem('dismissedBroadcasts', JSON.stringify([...ids]));
  } catch (_) { /* не запомнится — не страшно */ }
}

/** Повторный ввод пароля перед опасным действием в панели платформы.
 *  Не 2FA (та требует платной Identity Platform), но открытый на чужом
 *  устройстве или украденный сеанс без пароля ничего опасного не сделает.
 *  Пароль есть у каждого аккаунта: при регистрации без пароля он
 *  создаётся случайным. true — пароль подтверждён, false — отменили. */
// ---------- ОКНА ПОДТВЕРЖДЕНИЯ ----------
// Своё окно вместо системных prompt()/confirm(): в стиле кабинета, светлое и
// тёмное, удобное на телефоне. uiDialog — общий вид, uiConfirm/uiPrompt —
// замены confirm()/prompt() (возвращают Promise).

/**
 * fields: [{ name, label, type ('text'|'password'|'number'), value, placeholder,
 *   autocomplete, hint, match — ok активна, только когда введено это значение
 *   (без учёта регистра), multiline }].
 * onOk(values) — проверка перед закрытием: вернула строку — это ошибка, окно
 * остаётся открытым; бросила — тоже. Возвращает значения полей (или true без
 * полей) либо null, если закрыли.
 */
function uiDialog({ title = '', text = '', html = '', fields = [], ok = 'OK', cancel = 'Отмена', danger = false, icon = '', onOk = null } = {}) {
  return new Promise((resolve) => {
    const prevFocus = document.activeElement;
    const wrap = document.createElement('div');
    wrap.className = 'zd-overlay';
    const id = `zd-${Date.now().toString(36)}`;
    const para = (s) => String(s || '').split(/\n{2,}/).map((p) => `<p>${esc(p).replace(/\n/g, '<br>')}</p>`).join('');
    wrap.innerHTML = `
      <div class="zd-card${danger ? ' danger' : ''}" role="dialog" aria-modal="true" aria-labelledby="${id}-t">
        ${icon ? `<div class="zd-icon" aria-hidden="true">${icon}</div>` : ''}
        <h2 class="zd-title" id="${id}-t">${esc(title)}</h2>
        <div class="zd-text">${para(text)}${html}</div>
        ${fields.map((f, i) => `
          <label class="zd-field">
            ${f.label ? `<span class="zd-label">${esc(f.label)}</span>` : ''}
            ${f.multiline
              ? `<textarea data-i="${i}" rows="3" placeholder="${esc(f.placeholder || '')}">${esc(f.value || '')}</textarea>`
              : `<input data-i="${i}" type="${esc(f.type || 'text')}" value="${esc(f.value || '')}" placeholder="${esc(f.placeholder || '')}"
                  autocomplete="${esc(f.autocomplete || (f.type === 'password' ? 'current-password' : 'off'))}" ${f.type === 'number' ? 'inputmode="decimal"' : ''}
                  autocapitalize="off" spellcheck="false">`}
            ${f.hint ? `<span class="zd-hint">${f.hint}</span>` : ''}
          </label>`).join('')}
        <p class="zd-error" role="alert" hidden></p>
        <div class="zd-actions">
          ${cancel ? `<button type="button" class="btn btn-ghost zd-cancel">${esc(cancel)}</button>` : ''}
          <button type="button" class="btn ${danger ? 'btn-danger' : 'btn-primary'} zd-ok">${esc(ok)}</button>
        </div>
      </div>`;
    document.body.appendChild(wrap);
    document.documentElement.classList.add('zd-open');
    const card = wrap.querySelector('.zd-card');
    const inputs = [...wrap.querySelectorAll('[data-i]')];
    const okBtn = wrap.querySelector('.zd-ok');
    const errEl = wrap.querySelector('.zd-error');
    const values = () => Object.fromEntries(fields.map((f, i) => [f.name || String(i), inputs[i].value]));
    const ready = () => fields.every((f, i) => !f.match || inputs[i].value.trim().toLowerCase() === String(f.match).toLowerCase());
    const sync = () => { okBtn.disabled = !ready(); };
    let busy = false;
    // Клавиатура телефона не сжимает страницу (Chrome на Android, Safari):
    // окно встаёт в видимую часть экрана, над клавиатурой.
    const vv = window.visualViewport;
    const fit = () => {
      if (!vv) return;
      wrap.style.top = `${Math.max(0, vv.offsetTop)}px`;
      wrap.style.height = `${vv.height}px`;
      wrap.style.bottom = 'auto';
      const a = document.activeElement;
      if (a && card.contains(a) && a.matches('input,textarea')) a.scrollIntoView({ block: 'nearest' });
    };
    if (vv) { vv.addEventListener('resize', fit); vv.addEventListener('scroll', fit); fit(); }
    const done = (v) => {
      if (vv) { vv.removeEventListener('resize', fit); vv.removeEventListener('scroll', fit); }
      document.removeEventListener('keydown', onKey, true);
      wrap.classList.add('closing');
      document.documentElement.classList.remove('zd-open');
      setTimeout(() => wrap.remove(), 160);
      try { if (prevFocus && prevFocus.focus) prevFocus.focus({ preventScroll: true }); } catch (_) {}
      resolve(v);
    };
    const submit = async () => {
      if (busy || !ready()) return;
      const v = fields.length ? values() : true;
      if (onOk) {
        busy = true;
        const label = okBtn.textContent;
        okBtn.disabled = true;
        okBtn.innerHTML = '<span class="zd-spin" aria-hidden="true"></span>Проверяем…';
        let problem = null;
        try { problem = await onOk(v); } catch (e) { problem = e?.message || String(e); }
        busy = false;
        okBtn.textContent = label;
        sync();
        if (problem) {
          errEl.textContent = problem;
          errEl.hidden = false;
          card.classList.remove('shake'); void card.offsetWidth; card.classList.add('shake');
          const pw = inputs.find((x) => x.type === 'password');
          if (pw) { pw.value = ''; pw.focus(); sync(); }
          return;
        }
      }
      done(v);
    };
    function onKey(e) {
      if (e.key === 'Escape') { e.preventDefault(); if (!busy) done(null); }
      else if (e.key === 'Enter' && !(e.target && e.target.tagName === 'TEXTAREA')) { e.preventDefault(); submit(); }
      else if (e.key === 'Tab') {
        const f = [...card.querySelectorAll('input,textarea,button:not([disabled])')];
        if (!f.length) return;
        const i = f.indexOf(document.activeElement);
        if (e.shiftKey && i <= 0) { e.preventDefault(); f[f.length - 1].focus(); }
        else if (!e.shiftKey && i === f.length - 1) { e.preventDefault(); f[0].focus(); }
      }
    }
    document.addEventListener('keydown', onKey, true);
    inputs.forEach((x) => x.addEventListener('input', () => { errEl.hidden = true; sync(); }));
    okBtn.onclick = submit;
    const c = wrap.querySelector('.zd-cancel');
    if (c) c.onclick = () => { if (!busy) done(null); };
    wrap.addEventListener('mousedown', (e) => { if (e.target === wrap && !busy) done(null); });
    sync();
    requestAnimationFrame(() => {
      wrap.classList.add('open');
      (inputs[0] || okBtn).focus({ preventScroll: true });
      if (inputs[0] && inputs[0].select && inputs[0].value) inputs[0].select();
    });
  });
}

/** Замена confirm(): да/нет. Первая строка текста до пустой — заголовок, если не задан. */
async function uiConfirm(text, { title = '', ok = 'Да', cancel = 'Отмена', danger = null } = {}) {
  let body = String(text || '');
  let head = title;
  if (!head) {
    const parts = body.split(/\n{2,}/);
    if (parts.length > 1 && parts[0].length <= 90) { head = parts.shift(); body = parts.join('\n\n'); } else { head = body.length <= 90 ? body : 'Подтвердите действие'; body = body.length <= 90 ? '' : body; }
  }
  const isDanger = danger ?? /удал|заблок|отключ|сброс|отмен|безвозврат|снять/i.test(`${head} ${body}`);
  return !!(await uiDialog({ title: head, text: body, ok: ok === 'Да' && isDanger ? 'Да, продолжить' : ok, cancel, danger: isDanger }));
}

/** Замена prompt(): строка или null. */
async function uiPrompt(text, value = '', { title = '', ok = 'Готово', type = 'text', placeholder = '', multiline = false } = {}) {
  const r = await uiDialog({ title: title || 'Введите', text, fields: [{ name: 'v', value: value ?? '', type, placeholder, multiline }], ok });
  return r ? r.v : null;
}

/** Повторный ввод пароля перед опасным действием (удаление, выход везде). */
async function reauthenticate(actionLabel, { title = 'Подтвердите паролем', text = '' } = {}) {
  const user = state.auth.currentUser;
  const r = await uiDialog({
    title,
    text: text || `Чтобы ${actionLabel}, введите пароль от своего аккаунта${user?.email ? ` ${user.email}` : ''}.`,
    fields: [{ name: 'password', type: 'password', label: 'Пароль', placeholder: 'Ваш пароль' }],
    ok: 'Подтвердить',
    danger: /удал|безвозврат/i.test(actionLabel),
    onOk: ({ password }) => checkPassword(password),
  });
  return !!r;
}

/** Пароль верный — null, иначе текст ошибки для окна. */
async function checkPassword(password) {
  if (!password) return 'Введите пароль';
  try {
    await reauthenticateWithCredential(state.auth.currentUser, EmailAuthProvider.credential(state.auth.currentUser.email, password));
    return null;
  } catch (e) {
    return e?.code === 'auth/wrong-password' || e?.code === 'auth/invalid-credential'
      ? 'Неверный пароль — попробуйте ещё раз'
      : e?.code === 'auth/too-many-requests' ? 'Слишком много попыток — подождите пару минут' : `Не удалось проверить пароль: ${e?.message || e}`;
  }
}

function clearScreen() {
  delete screenEl().dataset.screenKey;
  state.screenSubs.forEach((off) => { try { off(); } catch (_) {} });
  state.screenSubs = [];
  // Нижнюю навигацию и тему лендинга включают свои экраны, остальные
  // начинают без них.
  screenEl().classList.remove('has-tabbar');
  screenEl().classList.remove('landing');
  screenEl().classList.remove('partner-page');
}
function sub(off) { state.screenSubs.push(off); }

function pad(n) { return String(n).padStart(2, '0'); }
/** Ответ сервера → как из Firestore: { __ts: мс } — снова Timestamp
 *  (обращения поддержки хранятся на сервере, см. saas-gateway/local-db.js). */
function fromWire(v) {
  if (v === null || typeof v !== 'object') return v;
  if (Array.isArray(v)) return v.map(fromWire);
  const keys = Object.keys(v);
  if (keys.length === 1 && keys[0] === '__ts' && typeof v.__ts === 'number') return Timestamp.fromMillis(v.__ts);
  const out = {};
  for (const [k, x] of Object.entries(v)) out[k] = fromWire(x);
  return out;
}
/** Время последнего движения по обращению — для сортировки «новые сверху». */
function ticketTime(t) {
  const ts = t.updatedAt || t.createdAt;
  return ts && typeof ts.toMillis === 'function' ? ts.toMillis() : 0;
}
function fmtDate(ts) {
  const d = ts && typeof ts.toDate === 'function' ? ts.toDate() : null;
  if (!d) return '—';
  return `${pad(d.getDate())}.${pad(d.getMonth() + 1)}.${d.getFullYear()}`;
}

// Timestamp → "ГГГГ-ММ-ДД" для <input type="date">.
function tsToDateInputValue(ts) {
  const d = ts && typeof ts.toDate === 'function' ? ts.toDate() : null;
  if (!d) return '';
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

function fmtDateTime(ts) {
  const d = ts && typeof ts.toDate === 'function' ? ts.toDate() : null;
  if (!d) return '—';
  return `${fmtDate(ts)} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

// Как GRACE_PERIOD_DAYS в saas-gateway и gracePeriodDays в
// lib/models/tenant_models.dart — менять вместе.
const GRACE_PERIOD_DAYS = 10;

/// «1 день», «2 дня», «5 дней».
function pluralDays(n) {
  const last = n % 10;
  const teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last === 1) return 'день';
  if (!teen && last >= 2 && last <= 4) return 'дня';
  return 'дней';
}

/// Общее склонение по числу: plural(3, 'стол', 'стола', 'столов') → «стола».
function plural(n, one, few, many) {
  const last = n % 10;
  const teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last === 1) return one;
  if (!teen && last >= 2 && last <= 4) return few;
  return many;
}

/// «1 человек», «2 человека», «5 человек».
function pluralPeople(n) {
  const last = n % 10;
  const teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last >= 2 && last <= 4) return 'человека';
  return 'человек';
}

function daysUntilDataPurge(subscription) {
  if (subscription?.status !== 'past_due') return null;
  const since = subscription.pastDueSince?.toDate?.();
  if (!since) return null;
  const deadline = since.getTime() + GRACE_PERIOD_DAYS * 86400000;
  const remainingDays = Math.ceil((deadline - Date.now()) / 86400000);
  return Math.max(0, remainingDays);
}

// Дней до конца пробного периода, null — не триал или дата не задана.
function daysUntilTrialEnd(subscription) {
  if (subscription?.status !== 'trial') return null;
  const end = subscription.trialEndsAt?.toDate?.();
  if (!end) return null;
  return Math.ceil((end.getTime() - Date.now()) / 86400000);
}

const capitalize = (text) => (text ? text.charAt(0).toUpperCase() + text.slice(1) : text);

// Приветствие на «Обзоре»: время суток браузера и имя из email
// (отдельного поля с именем при регистрации нет). Имя — фирменным
// градиентом.
function greetingHtml() {
  const h = new Date().getHours();
  const greeting = h < 5 ? 'Доброй ночи' : h < 12 ? 'Доброе утро' : h < 18 ? 'Добрый день' : 'Добрый вечер';
  const local = (state.auth.currentUser?.email || '').split('@')[0] || '';
  const name = capitalize(local.split(/[.+_0-9]/)[0]);
  return name ? `${greeting}, <span class="grad-text">${esc(name)}</span>` : greeting;
}

// Названия тарифов на случай, когда список с сервера ещё не пришёл или в нём
// нет тарифа подписки (снят с продажи) — чтобы не показывать «start».
const PLAN_NAMES = { start: 'Старт', standard: 'Бизнес', pro: 'Про', chain: 'Сеть', 'chain-pro': 'Сеть Про' };

function planName(plans, planId) {
  if (!planId) return null;
  const plan = (plans || []).find((p) => p.id === planId);
  return (plan && plan.name) || PLAN_NAMES[planId] || null;
}

// Превышенные лимиты тарифа («сотрудников: 5 из 3») — повод для
// супер-админа предложить тариф побольше.
const PLAN_LIMIT_CHECKS = [
  ['devices', 'maxDevices', 'устройств'],
  ['tables', 'maxTables', 'столов'],
];
function planLimitWarnings(t, plans) {
  const plan = plans?.find((p) => p.id === t.subscription?.planId);
  if (!plan || !t.usage) return [];
  const warnings = [];
  PLAN_LIMIT_CHECKS.forEach(([usageKey, limitKey, label]) => {
    const limitValue = Number(plan[limitKey]) || 0;
    const used = Number(t.usage[usageKey]) || 0;
    // У сети лимит устройств — на каждую точку (usage считается по точке).
    const what = plan.isChainPlan && usageKey === 'devices' ? `${label} на точке` : label;
    if (limitValue > 0 && used > limitValue) warnings.push(`${what} ${used} из ${limitValue}`);
  });
  return warnings;
}

// Фото с камеры телефона весит мегабайты, а логотип показывается мелко
// (иконке приложения хватает и 1024 px). Уменьшаем перед загрузкой; нет
// canvas — отправляем как есть.
async function resizeImageForUpload(file, maxDim = 1024) {
  try {
    const bitmap = await createImageBitmap(file);
    const scale = Math.min(1, maxDim / Math.max(bitmap.width, bitmap.height));
    if (scale >= 1) return file; // уже достаточно маленький — не трогаем
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(bitmap.width * scale);
    canvas.height = Math.round(bitmap.height * scale);
    canvas.getContext('2d').drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    // Всегда PNG: у логотипов часто прозрачный фон.
    const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/png'));
    return blob ? new File([blob], file.name.replace(/\.\w+$/, '.png'), { type: 'image/png' }) : file;
  } catch (_) {
    return file;
  }
}

async function copyToClipboard(text) {
  if (!text) return;
  try {
    await navigator.clipboard.writeText(text);
    toast('Скопировано');
  } catch (_) {
    toast('Не удалось скопировать — выделите код вручную');
  }
}

function csvCell(v) {
  const s = String(v ?? '');
  return /[",\n;]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

// BOM нужен, иначе Excel на Windows показывает кириллицу в CSV кракозябрами.
function downloadCsv(filename, rows) {
  const csv = '﻿' + rows.map((row) => row.map(csvCell).join(';')).join('\r\n');
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 4000);
}

// Как в saas-gateway: без символов, которые путают на слух и на вид (0/O, 1/I).
const INVITE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
function randomInviteCode() {
  // Код открывает устройству все данные заведения — только криптослучайный.
  const bytes = new Uint32Array(8);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => INVITE_ALPHABET[b % INVITE_ALPHABET.length]).join('');
}

// Подпись участника: email из членства, иначе известный email, иначе это
// планшет, присоединённый по коду.
function memberLabel(m, knownEmail) {
  return m.email || knownEmail || `Устройство · ${(m.userId || '').slice(-4).toUpperCase()}`;
}

// Кириллица → латиница (как в загранпаспорте, упрощённо): «Колибри» → kolibri.
const TRANSLIT = {
  а: 'a', б: 'b', в: 'v', г: 'g', д: 'd', е: 'e', ё: 'e', ж: 'zh', з: 'z', и: 'i', й: 'y', к: 'k', л: 'l', м: 'm',
  н: 'n', о: 'o', п: 'p', р: 'r', с: 's', т: 't', у: 'u', ф: 'f', х: 'kh', ц: 'ts', ч: 'ch', ш: 'sh', щ: 'shch',
  ъ: '', ы: 'y', ь: '', э: 'e', ю: 'yu', я: 'ya',
};

function slugify(s) {
  return String(s ?? '')
    .toLowerCase()
    .trim()
    .replace(/[а-яё]/g, (c) => TRANSLIT[c] ?? '')
    .replace(/[_.]+/g, '-')
    .replace(/[^a-z0-9\s-]/g, '')
    .replace(/\s+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '')
    .slice(0, 40);
}

const TENANT_STATUS_LABELS = {
  trial: 'пробный период', active: 'активно', past_due: 'просрочена оплата',
  suspended: 'приостановлено', cancelled: 'отменено', deleted: 'удалено',
};
const ROLE_LABELS = { owner: 'владелец', admin: 'администратор', manager: 'менеджер', employee: 'сотрудник' };
const ROLE_ORDER = { owner: 0, admin: 1, manager: 2, employee: 3 };
// Специализация сотрудника (AppConstants.position*): от неё зависит, какие
// вызовы гостей ему приходят. universal получает все.
const POSITION_LABELS = {
  universal: 'Универсал (видит все вызовы)',
  waiter: 'Официант',
  hookah_master: 'Кальянщик',
  bartender: 'Бармен',
};
const SUB_STATUS_LABELS = {
  trial: 'пробный период', active: 'активна', past_due: 'просрочена',
  cancelled: 'отменена', incomplete: 'не оформлена',
};
const BUILD_STATUS_LABELS = {
  queued: 'в очереди', success: 'готова', failed: 'ошибка',
  superseded: 'заменена новой версией',
};
// Одно нажатие «Собрать APK» — три сборки: касса Android, касса Windows и
// приложение гостя.
const BUILD_TYPE_LABELS = {
  pos: 'Касса', guest: 'Гостевое приложение',
};
// Номер сборки → версия, как в кассе (lib/build_info.dart versionOf):
// 623 → «1.0.623», 1020 → «1.1.020».
function buildVersionOf(n) {
  const b = Number(n);
  if (!Number.isInteger(b) || b <= 0) return '';
  return `1.${Math.floor(b / 1000)}.${String(b % 1000).padStart(3, '0')}`;
}
function buildJobLabel(j) {
  const base = BUILD_TYPE_LABELS[j.type] || j.type || 'Сборка';
  return j.platform === 'windows' ? `${base} (Windows)` : base;
}
const BILLING_PURPOSE_LABELS = {
  subscription: 'оплата тарифа', renewal: 'автопродление', chainLocation: 'новая точка сети',
};
const AUDIT_ACTION_LABELS = {
  tenantCreated: 'Заведение создано',
  tenantSuspended: 'Заведение заблокировано',
  tenantEnabled: 'Заведение разблокировано',
  memberInvited: 'Приглашён участник',
  subscriptionPaid: 'Подписка оплачена',
  billingMarkedTest: 'Оплата отмечена тестовой',
  chainLocationPaid: 'Оплачена и добавлена точка сети',
  chainLocationPaymentUnapplied: 'Оплата точки сети без созданной точки — проверьте',
  billingMarkedReal: 'Оплата снова учитывается в выручке',
  subscriptionPaymentCanceled: 'Платёж отменён',
  subscriptionRenewalFailed: 'Продление не прошло',
  subscriptionCancelRequested: 'Автопродление отключено владельцем',
  subscriptionCancelWithdrawn: 'Автопродление возобновлено владельцем',
  buildJobRequested: 'Запрошена сборка APK',
  planChangedBySuperAdmin: 'Тариф изменён супер-админом',
  bonusPeriodGranted: 'Выдан бонусный период',
  buildJobAutoUpdate: 'Автообновление приложений',
  tenantConvertedToChain: 'Заведение переведено в сеть',
  subscriptionOverridden: 'Подписка изменена вручную',
  trialExpired: 'Пробный период закончился',
  tenantDataPurged: 'Данные удалены после просрочки',
  chainDataPurged: 'Данные сети удалены после просрочки',
  chainCreated: 'Создана сеть',
  billingUnknownInvoice: 'Оплата по неизвестному счёту',
  billingRefundNotified: 'Платёжный сервис сообщил о возврате',
  bankInvoiceCreated: 'Выставлен счёт',
  bankInvoicePaid: 'Счёт оплачен',
  demoTenantDeletedBySuperAdmin: 'Демо удалено супер-админом',
  billingAmountMismatch: 'Сумма оплаты не совпала со счётом',
};

/** Случайный пароль при регистрации по ссылке: владелец его не видит и
 *  задаёт свой. Пока не задал, этот пароль даёт полный доступ, поэтому
 *  crypto.getRandomValues, а не Math.random. */
function genSecurePassword() {
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%';
  const bytes = new Uint32Array(24);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => alphabet[b % alphabet.length]).join('');
}

/** Пароль для входа, который удобно переписать: без похожих символов
 *  (0/O, 1/l), группами — «zal-7kq2-m9xp-4tw3», около 60 бит случайности. */
function genReadablePassword() {
  const alphabet = 'abcdefghjkmnpqrstuvwxyz23456789';
  const bytes = new Uint32Array(12);
  crypto.getRandomValues(bytes);
  const chars = Array.from(bytes, (b) => alphabet[b % alphabet.length]).join('');
  return `zal-${chars.slice(0, 4)}-${chars.slice(4, 8)}-${chars.slice(8)}`;
}

/** Ставит владельцу новый пароль и показывает его; если на сервере настроена
 *  почта — пароль уходит ещё и письмом. Firebase требует недавний вход:
 *  при ошибке auth/requires-recent-login вызывающий просит войти заново. */
async function issueNewPassword(user) {
  const pass = genReadablePassword();
  await updatePassword(user, pass, { notify: false });
  try { await setDoc(doc(state.db, 'users', user.uid), { passwordSet: true }, { merge: true }); } catch (_) {}
  let emailed = false;
  try {
    await callSaasGateway('sendAuthEmail', { type: 'password', email: user.email, password: pass });
    emailed = true;
  } catch (_) { /* почта на сервере не настроена — пароль только на экране */ }
  showPasswordNotice(pass, emailed);
}

function showPasswordNotice(pass, emailed) {
  document.getElementById('password-notice')?.remove();
  const box = document.createElement('div');
  box.id = 'password-notice';
  box.setAttribute('role', 'dialog');
  box.setAttribute('aria-modal', 'true');
  box.style.cssText = 'position:fixed;inset:0;z-index:1000;display:flex;align-items:center;justify-content:center;'
    + 'padding:16px;background:rgba(3,6,12,.72)';
  box.innerHTML = `
    <div class="card" style="max-width:420px;width:100%;margin:0">
      <h2 style="margin-top:0">Пароль для входа</h2>
      <p class="small muted">Сохраните его: с ним можно входить по кнопке «Войти по паролю», без письма на почту.
        ${emailed ? 'Копию отправили вам на почту.' : ''}</p>
      <div style="font:600 20px/1.4 ui-monospace,Menlo,Consolas,monospace;letter-spacing:.5px;padding:14px;
        border-radius:12px;background:var(--surface-2);text-align:center;margin:14px 0;user-select:all">${esc(pass)}</div>
      <div class="row" style="gap:8px;flex-wrap:wrap">
        <button class="btn btn-ghost" id="f-pass-copy">Скопировать</button>
        <button class="btn btn-primary" id="f-pass-ok">Сохранил(а)</button>
      </div>
      <p class="small muted" style="margin-top:12px">Сменить пароль можно в «Настройках».</p>
    </div>`;
  document.body.appendChild(box);
  $('f-pass-copy').onclick = async () => {
    try { await navigator.clipboard.writeText(pass); toast('Пароль скопирован'); } catch (_) { toast('Выделите пароль и скопируйте вручную'); }
  };
  $('f-pass-ok').onclick = () => box.remove();
}

function authErrorMessage(e) {
  const map = {
    'auth/email-already-in-use': 'Этот email уже зарегистрирован — попробуйте войти',
    'auth/invalid-email': 'Некорректный email',
    'auth/weak-password': 'Пароль слишком простой — минимум 8 символов',
    'auth/requires-recent-login': 'Для этого действия войдите заново',
    'auth/missing-password': 'Введите пароль',
    'auth/user-not-found': 'Неверный email или пароль',
    'auth/wrong-password': 'Неверный email или пароль',
    'auth/invalid-credential': 'Неверный email или пароль',
    'auth/too-many-requests': 'Слишком много попыток — попробуйте позже',
    'auth/network-request-failed': 'Нет связи с сервером — проверьте интернет',
  };
  // Защита сервера (shield.js) сама объясняет: вход по паролю закрыт из-за
  // подбора, адрес сети закрыт на время или слишком много попыток.
  if ((e?.code === 'auth/password-locked' || e?.code === 'auth/too-many-requests' || e?.code === 'auth/password-reset-required') && e?.message && !e.message.startsWith('auth/')) return e.message;
  return map[e?.code] || `Не удалось выполнить: ${e?.message || e}`;
}

// Рабочие сутки 06:00–06:00: ночная смена — один день (как у бота заведения).
const DAY_START_HOUR = 6;

/** Начало текущих рабочих суток в часовом поясе заведения — как у бота. */
function businessDayStartIn(tz, now = new Date()) {
  let p;
  try {
    const f = new Intl.DateTimeFormat('en-US', { timeZone: tz, year: 'numeric', month: '2-digit', day: '2-digit',
      hour: '2-digit', minute: '2-digit', second: '2-digit', hourCycle: 'h23' });
    p = Object.fromEntries(f.formatToParts(now).map((x) => [x.type, x.value]));
  } catch (_) {
    return tz === 'Europe/Moscow' ? new Date(now.getTime() - 24 * 3600 * 1000) : businessDayStartIn('Europe/Moscow', now);
  }
  const sec = Math.floor(now.getTime() / 1000) * 1000;
  const offsetMin = Math.round((Date.UTC(+p.year, +p.month - 1, +p.day, +p.hour, +p.minute, +p.second) - sec) / 60000);
  let start = Date.UTC(+p.year, +p.month - 1, +p.day, DAY_START_HOUR, 0, 0) - offsetMin * 60000;
  if (+p.hour < DAY_START_HOUR) start -= 24 * 3600 * 1000;
  return new Date(start);
}

// ---------- ЗАПУСК ----------

/** Приложение Firebase — создаётся, только если вход или данные ещё у Firebase. */
// Firebase (Google, США) платформа не использует: вход и данные — только
// свой сервер в РФ, трансграничной передачи нет.
const firebaseApp = null;

const STATUS_CACHE_KEY = 'zalStatus';
async function boot() {
  // Где данные и вход — ответ сервера с прошлого раза: страница открывается
  // сразу, без ожидания /db/status (через VPN и мобильную сеть это секунды),
  // свежий ответ приходит фоном и пригодится в следующий раз.
  let status = null;
  try { status = JSON.parse(localStorage.getItem(STATUS_CACHE_KEY) || 'null'); } catch (_) { status = null; }
  const fresh = dataBackend(SAAS_GATEWAY_URL).then((s) => {
    if (s && s.backend && !s.offline) {
      try { localStorage.setItem(STATUS_CACHE_KEY, JSON.stringify(s)); } catch (_) { /* приватный режим */ }
    }
    return s;
  });
  const blockedScreen = (msg) => {
    screenEl().innerHTML = `
      <div class="brand">ZalPOS</div>
      <h1>Доступ временно закрыт</h1>
      <p class="muted">${esc(msg)}</p>
      <p class="muted small">Так бывает в общем Wi-Fi или мобильном интернете, если с того же адреса работает чужая программа. Можно переключиться на другую сеть. Касса тем временем работает без интернета.</p>`;
  };
  if (!status || !status.backend) {
    status = await fresh;
    if (status && status.blocked) return blockedScreen(status.blocked);
  } else {
    fresh.then((s) => {
      if (s && s.blocked) blockedScreen(s.blocked);
      else if (s && !s.offline) applyLegalMode(s);
    }).catch(() => {});
  }
  applyLegalMode(status);
  let authBackend = status.auth;
  try {
    if (authBackend) localStorage.setItem('zalAuthBackend', authBackend);
    else authBackend = localStorage.getItem('zalAuthBackend') || 'own';
  } catch (_) { authBackend = authBackend || 'own'; }
  try {
    state.auth = await initAuth({ gateway: SAAS_GATEWAY_URL, backend: authBackend, firebaseApp });
    state.db = await openDb(firebaseApp, { gateway: SAAS_GATEWAY_URL, auth: state.auth, status });
  } catch (_) {
    screenEl().innerHTML = `
      <div class="brand">ZalPOS</div>
      <h1>Нет связи с сервером</h1>
      <p class="muted">Проверьте интернет и обновите страницу.</p>`;
    return;
  }

  // Ссылки из писем своего входа: подтверждение почты и новый пароль.
  const action = actionFromUrl(window.location.href);
  if (action && action.mode !== 'signIn') await handleAuthAction(action);

  // Вход по ссылке из письма: пароль не нужен, клик по ссылке и так
  // доказывает владение почтой.
  if (isSignInWithEmailLink(state.auth, window.location.href)) {
    let email = window.localStorage.getItem('emailForSignIn');
    // Свой вход знает почту по коду ссылки — спрашивать не нужно.
    if (!email && isOwnAuth(state.auth)) email = '-';
    if (!email) {
      email = (await uiPrompt('Введите email, на который приходило письмо со ссылкой для входа:'));
    }
    if (email) {
      try {
        const cred = await signInWithEmailLink(state.auth, email, window.location.href);
        window.localStorage.removeItem('emailForSignIn');
        // Согласие отмечено на лендинге до отправки письма. Флага нет
        // (старая вкладка, очищено хранилище) — не блокируем вход, пишем
        // текущий момент.
        const offerAcceptedAtIso = window.localStorage.getItem('offerAcceptedAt');
        window.localStorage.removeItem('offerAcceptedAt');
        const userRef = doc(state.db, 'users', cred.user.uid);
        const existing = await getDoc(userRef);
        if (!existing.exists()) {
          await setDoc(userRef, {
            email: cred.user.email || email, createdAt: Timestamp.fromDate(new Date()),
            offerAcceptedAt: Timestamp.fromDate(offerAcceptedAtIso ? new Date(offerAcceptedAtIso) : new Date()),
            // Согласие на обработку ПД — отдельной отметкой (с 01.09.2025
            // его нельзя совмещать с другими документами).
            pdConsentAt: Timestamp.fromDate(offerAcceptedAtIso ? new Date(offerAcceptedAtIso) : new Date()),
            pdConsentEdition: LEGAL_EDITION,
          });
          linkOwnerInRussia(cred.user);
          // Вход был только по ссылке — пароля нет, а без него не работают
          // «Войти по паролю» и смена пароля. Создаём и показываем сразу.
          try { await issueNewPassword(cred.user); } catch (_) { /* задаст в «Настройках» */ }
        }
      } catch (_) {
        // Ссылка одноразовая или просрочена — объясним на экране входа.
        state.authLinkError = 'Ссылка для входа устарела или уже была использована — запросите новую.';
      }
    }
    // Убираем oobCode из адреса, иначе обновление страницы снова
    // попробует потраченную ссылку.
    history.replaceState(null, '', location.pathname + '#/');
  }

  onAuthStateChanged(state.auth, handleAuthChange);
}

/** Куда вернуться после ссылки из письма: только адрес этого сайта. */
function continueHash(url) {
  try {
    const u = new URL(url, location.href);
    if (u.origin === location.origin && u.hash) return u.hash;
  } catch (_) {}
  return '#/';
}

/** Ссылка своего входа: подтвердить почту или задать новый пароль. */
async function handleAuthAction(action) {
  const back = continueHash(action.continueUrl);
  if (action.mode === 'verifyEmail') {
    screenEl().innerHTML = '<div class="brand">ZalPOS</div><div class="spinner"></div>';
    let ok = true;
    let msg = '';
    try {
      await applyActionCode(state.auth, action.code);
    } catch (e) {
      ok = false;
      msg = e?.code === 'auth/too-many-requests' || e?.code === 'auth/network-request-failed'
        ? authErrorMessage(e)
        : 'Ссылка устарела или уже использована. Войдите в кабинет — там можно отправить письмо ещё раз.';
    }
    await new Promise((done) => {
      screenEl().innerHTML = `
        <div class="brand">ZalPOS</div>
        <h1>${ok ? 'Почта подтверждена' : 'Не удалось подтвердить почту'}</h1>
        <p class="muted">${ok ? 'Готово — адрес подтверждён. На него будут приходить ссылки для входа, уведомления об оплате и важные события заведения.' : esc(msg)}</p>
        <button class="btn btn-primary" id="f-verify-next">${ok ? 'Продолжить' : 'Войти в кабинет'}</button>`;
      $('f-verify-next').onclick = () => {
        history.replaceState(null, '', location.pathname + (ok ? back : '#/login'));
        done();
      };
    });
    return;
  }
  if (action.mode !== 'resetPassword') {
    history.replaceState(null, '', location.pathname + '#/');
    return;
  }
  await new Promise((done) => {
    screenEl().innerHTML = `
      <div class="brand">ZalPOS</div>
      <h1>Новый пароль</h1>
      <p class="muted">Придумайте пароль для входа — не короче 8 символов.
      После смены прежние входы на других устройствах завершатся.</p>
      <input id="f-reset-pass" type="password" autocomplete="new-password" placeholder="Новый пароль">
      <input id="f-reset-pass2" type="password" autocomplete="new-password" placeholder="Ещё раз">
      <p class="error" id="f-reset-error"></p>
      <button class="btn" id="f-reset-save">Сохранить и войти</button>
      <p class="small" style="margin-top:14px"><a href="#/" id="f-reset-cancel">Отмена</a></p>`;
    $('f-reset-cancel').onclick = (e) => {
      e.preventDefault();
      history.replaceState(null, '', location.pathname + '#/');
      done();
    };
    $('f-reset-save').onclick = async () => {
      const pass = $('f-reset-pass').value;
      const errEl = $('f-reset-error');
      errEl.textContent = '';
      if (pass.length < 8) { errEl.textContent = 'Пароль — не короче 8 символов'; return; }
      if (pass !== $('f-reset-pass2').value) { errEl.textContent = 'Пароли не совпадают'; return; }
      $('f-reset-save').disabled = true;
      try {
        const email = await confirmPasswordReset(state.auth, action.code, pass);
        if (email) await signInWithEmailAndPassword(state.auth, email, pass).catch(() => {});
        toast('Пароль сохранён');
        history.replaceState(null, '', location.pathname + back);
        done();
      } catch (e) {
        $('f-reset-save').disabled = false;
        errEl.textContent = e?.code === 'auth/invalid-action-code' || e?.code === 'auth/expired-action-code'
          ? 'Ссылка устарела или уже использована — запросите новую на экране входа («Забыли пароль?»)'
          : authErrorMessage(e);
      }
    };
  });
}

function handleAuthChange(user) {
  state.accountSubs.forEach((off) => { try { off(); } catch (_) {} });
  state.accountSubs = [];

  // Открыли из Telegram и ещё не вошли — входим по подписи Telegram.
  if (!user && state.tgInit && !state.tgTried) {
    state.tgTried = true;
    telegramLogin();
  }
  if (!user) {
    state.uid = null;
    state.tenants = [];
    state.tenantsLoaded = false;
    state.activeTenantId = null;
    state.isSuperAdmin = false;
    state.partner = null;
    state.partnerChecked = false;
    route();
    return;
  }

  state.uid = user.uid;
  state.tenantsLoaded = false;
  // Заведения с прошлого входа — кабинет открывается сразу, список
  // сверяется фоном (watchMemberships): через VPN это три запроса подряд.
  try {
    const cached = JSON.parse(localStorage.getItem(`${TENANTS_CACHE_KEY}:${user.uid}`) || 'null');
    if (Array.isArray(cached) && cached.length && cached.every((t) => t && typeof t.id === 'string')) {
      state.tenants = cached;
      state.tenantsLoaded = true;
      state.activeTenantId = pickVenue(cached);
    }
  } catch (_) { /* приватный режим */ }
  state.partner = null;
  state.partnerChecked = false;
  route();
  watchMemberships();
  checkPartner().finally(() => {
    if (state.uid !== user.uid) return;
    state.partnerChecked = true;
    if (location.hash === '#/partner' || (state.tenantsLoaded && !state.tenants.length)) route();
  });

  // Флаг платформы — отдельной лёгкой подпиской.
  state.accountSubs.push(onSnapshot(doc(state.db, 'superAdmins', state.uid), async (d) => {
    // «Выйти на всех устройствах»: этот вход старше — сервер и правила его
    // уже не пускают, поэтому выходим сразу.
    const validAfter = d.exists() ? d.data().sessionsValidAfter : null;
    if (typeof validAfter === 'number' && state.auth.currentUser) {
      try {
        const token = await state.auth.currentUser.getIdTokenResult();
        const authTime = Math.floor(new Date(token.authTime).getTime() / 1000);
        if (authTime <= validAfter) {
          toast('Сеансы панели завершены на всех устройствах — войдите заново');
          await signOut(state.auth);
          return;
        }
      } catch (_) {}
    }
    state.isSuperAdmin = d.exists();
    route();
  }, () => {
    state.isSuperAdmin = false;
    route();
  }));
}

const TENANTS_CACHE_KEY = 'zalTenants';

function watchMemberships() {
  const q = query(
    collection(state.db, 'tenantMembers'),
    where('userId', '==', state.uid),
    where('status', '==', 'active'),
  );
  state.accountSubs.push(onSnapshot(q, async (snap) => {
    const list = snap.docs.map((d) => ({ id: d.data().tenantId, role: d.data().role }));
    // Владелец обычно состоит в одном-двух заведениях — пара лишних чтений.
    await Promise.all(list.map(async (t) => {
      try {
        const tSnap = await getDoc(doc(state.db, 'tenants', t.id));
        t.name = tSnap.exists() ? tSnap.data().name : t.id;
        t.slug = tSnap.exists() ? tSnap.data().slug : '';
        // Сеть — чтобы сгруппировать точки в переключателе заведения.
        t.chainId = tSnap.exists() ? (tSnap.data().chainId || null) : null;
      } catch (_) {
        t.name = t.id;
        t.slug = '';
        t.chainId = null;
      }
    }));
    // Название сети — отдельным проходом по УНИКАЛЬНЫМ chainId (обычно
    // 0-1 сеть на владельца, не по одному чтению на каждую точку).
    const chainIds = [...new Set(list.map((t) => t.chainId).filter(Boolean))];
    await Promise.all(chainIds.map(async (chainId) => {
      try {
        const cSnap = await getDoc(doc(state.db, 'chains', chainId));
        const chainName = cSnap.exists() ? cSnap.data().name : chainId;
        list.filter((t) => t.chainId === chainId).forEach((t) => { t.chainName = chainName; });
      } catch (_) {
        list.filter((t) => t.chainId === chainId).forEach((t) => { t.chainName = chainId; });
      }
    }));
    state.tenants = list;
    state.tenantsLoaded = true;
    try { localStorage.setItem(`${TENANTS_CACHE_KEY}:${state.uid}`, JSON.stringify(list)); } catch (_) { /* приватный режим */ }
    if (!list.length) {
      state.activeTenantId = null;
    } else {
      state.activeTenantId = pickVenue(list);
    }
    route();
  }, () => {
    state.tenants = [];
    state.tenantsLoaded = true;
    route();
  }));
}

// Публичные страницы (оферта, конфиденциальность, статус, FAQ) — доступны
// и без входа, и уже вошедшему пользователю (ссылки в подвале лендинга и
// личного кабинета), поэтому проверяются раньше ветки !state.uid.
const PUBLIC_ROUTES = {
  '#/legal/offer': () => screenLegalOffer(),
  '#/legal/privacy': () => screenLegalPrivacy(),
  '#/legal/payment': () => screenLegalPayment(),
  '#/legal/consent': () => screenLegalConsent(),
  '#/status': () => screenStatus(),
  '#/faq': () => screenPublicFaq(),
  '#/guide': () => screenPublicGuide(),
  '#/demo-photos': () => screenDemoPhotos(),
  '#/partner-terms': () => screenPartnerTerms(),
  '#/referral-terms': () => screenReferralTerms(),
};

// Кнопка «Оплатить подписку» в кассе ведёт на #/billing: после входа кабинет
// откроется на вкладке «Оплата». Запоминаем в localStorage — вход по ссылке
// из письма возвращает на #/ и адрес теряет.
const PENDING_TAB_KEY = 'zalpos-pending-tab';
// Открытый раздел кабинета и выбранное заведение — в памяти вкладки
// (sessionStorage): после обновления страницы открывается тот же раздел, а не «Обзор».
const LAST_TAB_KEY = 'zalpos-tab';
const LAST_VENUE_KEY = 'zalpos-venue';
function rememberTab(tab) { try { sessionStorage.setItem(LAST_TAB_KEY, tab); } catch (_) {} }
function rememberedTab() { try { return sessionStorage.getItem(LAST_TAB_KEY) || ''; } catch (_) { return ''; } }
function rememberVenue() {
  try { if (state.uid && state.activeTenantId) sessionStorage.setItem(`${LAST_VENUE_KEY}:${state.uid}`, state.activeTenantId); } catch (_) {}
}
/** Заведение для кабинета: выбранное раньше в этой вкладке, иначе первое. */
function pickVenue(list) {
  if (state.activeTenantId && list.some((t) => t.id === state.activeTenantId)) return state.activeTenantId;
  let saved = '';
  try { saved = sessionStorage.getItem(`${LAST_VENUE_KEY}:${state.uid}`) || ''; } catch (_) {}
  return list.some((t) => t.id === saved) ? saved : list[0].id;
}

// ---------- ЧАТ ПОДДЕРЖКИ (круглая кнопка в углу) ----------
// Для посетителей сайта и вошедших без своего заведения (support-chat.js) —
// консультант по продукту и тарифам. В кабинете кнопки нет: там раздел
// «Поддержка». Модуль грузится отдельно и не задерживает первый экран.
let supportChat = null;
let supportChatLoading = null;
let supportChatCtx = { mode: 'hidden' };
function setSupportChat(ctx) {
  supportChatCtx = ctx;
  if (supportChat) { supportChat.setContext(ctx); return; }
  if (ctx.mode === 'hidden' || supportChatLoading) return;
  supportChatLoading = import('./support-chat.js').then((m) => {
    supportChat = m.mountSupportChat({
      gatewayUrl: SAAS_GATEWAY_URL,
      getToken: async () => (state.auth?.currentUser ? state.auth.currentUser.getIdToken() : null),
      consentEdition: LEGAL_EDITION,
    });
    supportChat.setContext(supportChatCtx);
  }).catch(() => { supportChatLoading = null; });
}
const SUPPORT_PAGE_NAMES = {
  '#/guide': 'Инструкция', '#/faq': 'Частые вопросы', '#/status': 'Статус сервиса', '#/demo-photos': 'Демо',
  '#/referral-terms': 'Приведи коллегу', '#/legal/offer': 'Оферта', '#/legal/privacy': 'Конфиденциальность', '#/legal/payment': 'Оплата и возврат',
  '#/legal/consent': 'Согласие', '#/login': 'Вход', '#/signup': 'Регистрация', '#/forgot': 'Восстановление пароля', '#/onboarding': 'Создание заведения',
};
/** Режим чата для текущей страницы; кабинет уточняет раздел сам (draw). */
function supportChatForRoute() {
  const h = location.hash;
  if (h === '#/admin' || h === '#/partner' || h.startsWith('#/invoice/') || h.startsWith('#/act/')) return setSupportChat({ mode: 'hidden' });
  const page = SUPPORT_PAGE_NAMES[h] || '';
  if (!state.uid) return setSupportChat({ mode: 'site', page: page || 'Главная' });
  if (!state.tenantsLoaded) return;
  // У кого есть заведение — поддержка в кабинете («Поддержка»), кнопка не нужна.
  if ((state.tenants || []).length || state.partner) return setSupportChat({ mode: 'hidden' });
  return setSupportChat({ mode: 'site', role: 'account', page: page || 'Создание заведения' });
}

function route() {
  // Ушли с главной — кнопка поддержки возвращается на своё место (bindLandingSticky).
  document.body.classList.remove('l-sticky-shown');
  // Ссылка из письма открылась в уже открытой вкладке (сменился только хеш) —
  // разбирается она при запуске страницы.
  if (location.hash.startsWith('#/auth?')) {
    if (actionFromUrl(location.href)) { location.reload(); return; }
    history.replaceState(null, '', location.pathname + '#/');
  }
  queueMicrotask(supportChatForRoute);
  // Панель платформы уже открыта для этого входа: route() зовётся снова, пока
  // догружаются заведения, проверка менеджера и флаг платформы. Ничего не
  // пересобираем и не переподписываем — иначе 13 разделов грузятся заново,
  // телефон «замирает» на секунды, а накопленные нажатия срабатывают не там.
  const key = screenKey();
  if (key && screenEl().dataset.screenKey === key) {
    const link = $('admin-console-link');
    if (link) link.outerHTML = adminConsoleLinkHtml();
    return;
  }
  clearScreen();
  if (PUBLIC_ROUTES[location.hash]) {
    return PUBLIC_ROUTES[location.hash]();
  }
  if (location.hash === '#/billing' || location.hash === '#/support' || location.hash === '#/devices') {
    try { window.localStorage.setItem(PENDING_TAB_KEY, location.hash.slice(2)); } catch (_) {}
    if (!state.uid) {
      authMode = 'login';
      return screenAuth();
    }
    history.replaceState(null, '', location.pathname + '#/');
  }
  if (location.hash === '#/partner' && !state.uid && state.tgInit && !state.tgError) return screenLoading();
  if (location.hash === '#/partner' && !state.uid) {
    // Кабинет менеджера — после входа вернёмся сюда же.
    try { sessionStorage.setItem('zalpos-after-login', '#/partner'); } catch (_) {}
    authMode = 'login';
    return screenAuth();
  }
  if (state.uid) {
    let back = null;
    try { back = sessionStorage.getItem('zalpos-after-login'); sessionStorage.removeItem('zalpos-after-login'); } catch (_) {}
    if (back && location.hash !== back) { location.hash = back; return; }
  }
  if (!state.uid) {
    // Не вошёл — лендинг; #/login и #/signup — вход и регистрация.
    if (location.hash === '#/login' || location.hash === '#/signup') {
      authMode = location.hash === '#/signup' ? 'signup' : 'login';
      return screenAuth();
    }
    if (location.hash === '#/forgot') return screenForgot();
    return screenLanding();
  }
  if (!isAccountRoute(location.hash)) history.replaceState(null, '', location.pathname + '#/');
  if (location.hash.startsWith('#/invoice/')) {
    return screenBankInvoice(location.hash.slice('#/invoice/'.length));
  }
  if (location.hash.startsWith('#/act/')) {
    return screenBankAct(location.hash.slice('#/act/'.length));
  }
  if (location.hash === '#/partner') {
    return state.partner ? screenPartner() : (state.partnerChecked ? screenNotPartner() : screenLoading());
  }
  // Менеджер без своего заведения: разделов владельца (создание заведения,
  // устройства, оплата) у него нет — только кабинет менеджера.
  if (state.partner && state.tenantsLoaded && !state.tenants.length && !state.isSuperAdmin) {
    if (location.hash !== '#/partner') history.replaceState(null, '', location.pathname + '#/partner');
    return screenPartner();
  }
  if (location.hash === '#/admin') {
    // Панель платформы не зависит от того, есть ли у супер-админа
    // собственное заведение — поэтому проверяется до tenantsLoaded/tenants.
    return state.isSuperAdmin ? screenSuperAdmin() : screenDashboardOrOnboarding();
  }
  // Явный переход к созданию заведения — в том числе для супер-админа без
  // своего заведения (ссылка «Своё заведение» в панели).
  if (location.hash === '#/onboarding') {
    return screenDashboardOrOnboarding();
  }
  // Супер-админ без своего заведения по умолчанию попадает в панель
  // платформы. Пока заведения не загружены, покажется загрузка.
  if (state.isSuperAdmin && state.tenantsLoaded && !state.tenants.length) {
    return screenSuperAdmin();
  }
  // Менеджер без своего заведения — сразу в кабинет менеджера.
  if (state.partner && state.tenantsLoaded && !state.tenants.length) {
    return screenPartner();
  }
  return screenDashboardOrOnboarding();
}

/** Адреса, которые у вошедшего открывают свой экран; остальные (#/login, #/signup, старые ссылки) — кабинет «#/». */
function isAccountRoute(h) {
  return h === '' || h === '#' || h === '#/' || h === '#/admin' || h === '#/partner' || h === '#/onboarding'
    || h.startsWith('#/invoice/') || h.startsWith('#/act/');
}

function screenNotPartner() {
  screenEl().innerHTML = `<div class="brand">ZalPOS</div><h1>Кабинет менеджера</h1>
    <div class="card"><p class="small" style="margin:0">Этот аккаунт не подключён к партнёрской программе. Если вы менеджер ZalPOS — войдите под той почтой, на которую пришло письмо, или напишите администратору.</p></div>
    <p class="small center muted"><a href="#/">← На главную</a></p>`;
}

function screenDashboardOrOnboarding() {
  if (!state.tenantsLoaded) return screenLoading();
  // Без заведения — сначала узнаём, не менеджер ли это (иначе мелькнёт «Создайте заведение»).
  if (!state.tenants.length && !state.partnerChecked) return screenLoading();
  if (!state.tenants.length) return screenOnboarding();
  return screenDashboard();
}

window.addEventListener('hashchange', route);
// Разбор адреса (?p=, ?v=, мини-приложение Telegram) — тоже после того, как
// модуль выполнится, но до boot(): их константы (PARTNER_REF_KEY,
// VENUE_REF_KEY, TG_INIT_KEY) объявлены ниже по файлу. Раньше вызов шёл
// сразу, константа была ещё недоступна, ошибку глотал try — и ссылки
// менеджеров ?p= не закрепляли заведения (20.11.2026).
Promise.resolve().then(() => { captureTelegramApp(); capturePartnerRef(); });
// Запуск — после того как весь модуль выполнится: boot() без ожидания сети
// (статус сервера из кэша) идёт синхронно и иначе обращается к переменным,
// объявленным ниже по файлу (DATA_IN_RF и др.), раньше их объявления.
Promise.resolve().then(boot);

// ---------- ЛЕНДИНГ ----------

// «Что внутри» на лендинге: шесть карточек, по-человечески, без списка из
// двадцати модулей. Подробности — в обзоре (#/guide), там всё с анимацией.
// Только то, что есть в любом тарифе (ИИ и приоритетная поддержка — в
// карточках тарифов).
// «Подключения» на лендинге: только то, что касса и сервер умеют на самом деле
// (банки — PROVIDERS в guest-pay.js и TerminalBank в кассе).
const LANDING_INTEGRATIONS = [
  ['Онлайн-касса', ['АТОЛ в зале', 'АТОЛ Онлайн', 'OrangeData', 'ОФД', 'чек пробивается сам', 'два юрлица']],
  ['Маркировка и закон', ['Честный знак', 'ТС ПИоТ', 'ЕГАИС (УТМ)', 'Меркурий (ВСД)', 'разливное пиво']],
  ['Оплата онлайн', ['Т-Банк', 'Сбер', 'Альфа-Банк', 'ВТБ', 'МТС Банк', 'Райффайзенбанк', 'Робокасса', 'СБП']],
  ['Терминал в зале', ['любой банк: Сбер, ВТБ, Газпромбанк, ПСБ, Совкомбанк, Точка, Модульбанк, Озон Банк и ещё 20', 'Arcus', 'Ingenico', 'PAX', 'Verifone']],
  ['Доставка', ['Яндекс Еда', 'Купер', 'Яндекс Доставка', 'Достависта', 'свои курьеры']],
  ['Учёт', ['1С', 'Диадок', 'СБИС', 'УПД', 'Excel', 'письмо бухгалтеру']],
  ['Связь и API', ['Telegram', 'MAX', 'Манго Офис', 'Новофон', 'Zadarma', 'вебхуки', 'открытый API']],
  ['Оборудование', ['принтеры 58/80 мм', 'USB, Wi-Fi, Windows', 'денежный ящик', 'весы Масса-К, CAS, Штрих', 'сканеры']],
];

const LANDING_FEATURES = [
  { icon: 'tablet', title: 'Зал, кухня и касса', short: 'Схема зала с таймерами, экран кухни, оплата любым способом — и работа без интернета.', desc: 'Схему зала рисуете прямо на планшете: стены, зоны, столы любой формы, у каждого свой таймер. Повар и бармен видят заказ на экране «Кухня и бар» или получают бумажный бегунок с пожеланиями гостя. Новый заказ звенит, пока его не примут, а «готово» вибрирует у официанта на телефоне или часах. Пропал интернет — касса работает дальше. Платить можно наличными, картой, через терминал любого банка, по QR СБП или частями, а в отчёте выручка разложена по банкам.' },
  { icon: 'phone', title: 'Приложение гостя', short: 'Меню по QR, заказ со стола, бонусы, бронь и оплата по СБП — под вашим логотипом.', desc: 'Под вашим названием и логотипом, не под нашим. Гость сканирует QR на столе, смотрит меню с фото, заказывает, зовёт официанта, оставляет чаевые, копит бонусы и бронирует стол. Счёт оплачивает сам, по СБП или картой. На iPhone ничего ставить не нужно, всё открывается в браузере.' },
  { icon: 'box', title: 'Склад', short: 'Списание по техкартам, заявка на закупку и сигнал, когда блюдо стало невыгодным.', desc: 'Продали пасту или лимонад, и продукты списались по граммовке. Уже в пятницу днём видно, чего не хватит к вечеру, а заявку поставщику касса составит сама по расходу за две недели. Подорожал продукт и блюдо стало невыгодным — бот скажет, какое и почему. Накладную поставщика из ЭДО загружаете файлом — приход и средняя себестоимость посчитаются сами. Расхождения считает инвентаризация, а накладную ЕГАИС принимаете прямо с кассы через ваш УТМ: целиком, с расхождениями или отказом.' },
  { icon: 'users', title: 'Смены и зарплата', short: 'Время прихода с сервера, ставки и проценты — зарплата за месяц одной кнопкой.', desc: 'Приход и уход отмечаются на кассе, время берётся с сервера, а не с телефона сотрудника. Ставка за час или за смену, процент по роли и бонус, если заведение выполнило план по выручке. Любая ручная правка видна в отчёте, так что приписать себе пару часов не получится.' },
  { icon: 'gift', title: 'Гости возвращаются', short: 'Бонусы с уровнями, сертификаты, отзывы на картах и сигнал о низкой оценке.', desc: 'Кешбэк бонусами с уровнями, скидочные карты, сертификаты и новости в ленте приложения. После визита гость ставит оценку: низкую вы получаете в бот сразу, пока гость ещё в зале, а довольного гостя приложение само пригласит оставить отзыв на Яндекс Картах или в 2ГИС.' },
  { icon: 'clock', title: 'Тайм-кафе и антикафе', short: 'Оплата за время отдельно от заказа: касса сама считает, кто сколько должен.', desc: 'Оплата за время отдельно от заказа: цена часа за гостя, отдельная цена первого часа, минимальная оплата, округление и стоп-чек. Касса сама считает, сколько должен каждый гость, а при закрытии стола пересчитывает время на момент оплаты.' },
  { icon: 'cloud', title: 'Работает без интернета', short: 'Пропала связь — заказы и чеки не останавливаются, потом всё уходит на сервер само.', desc: 'Пропала связь — касса продолжает принимать заказы, закрывать чеки, пересаживать гостей и делить счёт. Всё сохраняется на планшете и уходит на сервер само, когда связь вернётся, без дублей и потерь. На плашке видно, сколько изменений ещё ждёт отправки.' },
  { icon: 'server', title: 'Данные в России', short: 'Серверы и резервные копии в России, каждое заведение видит только свои данные.', desc: 'Вход, заказы, гости и сотрудники хранятся на наших серверах в России. Каждый час — зашифрованная резервная копия в другом городе России: даже авария дата-центра не сотрёт ваши данные. Заведению не нужно подавать уведомлений в Роскомнадзор о гостях и о передаче данных за рубеж: её нет.' },
  { icon: 'chart', title: 'Вы в курсе с телефона', short: 'Выручка, смена и недостача — в кабинете и боте; бухгалтеру — Excel и 1С.', desc: 'Выручка за сегодня, кто на смене, недостача в кассе, продажи по сотрудникам и блюдам. Итоги дня и каждую отмену чека присылает Telegram-бот вашего заведения, а выручка в боте, кабинете и Z-отчёте кассы считается одинаково. Если точек несколько, они живут в одном кабинете, а бонусы гостей общие. Бухгалтеру — Excel за месяц с листами для 1С.' },
];

// «Каждому в команде — своё» на лендинге: вкладки по ролям. Пишем только то,
// что касса умеет сейчас; без названий других программ и превосходных степеней.
const LANDING_ROLES = [
  { tab: 'Владельцу', icon: 'chart', title: 'Знаете, что происходит, даже когда вас нет',
    lead: 'Цифры с телефона, сигналы о важном — в бот вашего заведения.',
    points: [
      ['Выручка и смены с телефона. ', 'Кто на смене, сколько чеков, итоги дня и каждая отмена чека — в боте; выручка в боте, кабинете и Z-отчёте сходится.'],
      ['Недостача и плохая оценка — сразу. ', 'Смену закрыли с недостачей или гость поставил 1–3 звезды — сообщение приходит в ту же минуту.'],
      ['Фудкост под присмотром. ', 'Подорожал продукт и блюдо перешло ваш порог фудкоста — бот назовёт блюдо и причину.'],
      ['Гости возвращаются сами. ', '«Вернуть гостя» дарит бонусы тем, кто давно не был, — только тем, кто согласился получать предложения.'],
      ['Тариф по размеру. ', 'Выросли или открыли вторую точку — смените тариф в кабинете: оплаченные дни пересчитаются.'],
    ] },
  { tab: 'Управляющему', icon: 'box', title: 'Склад и люди без тетрадок',
    lead: 'Списание по техкартам, закупка по расходу, честные часы.',
    points: [
      ['Склад по техкартам. ', 'Продали блюдо — продукты списались по граммовке. Бар, кухня и кальянная — отдельные склады с перемещением.'],
      ['Заявка на закупку. ', 'Касса считает расход за две недели и предлагает, сколько докупить; по желанию — каждый день в бот.'],
      ['Накладные, ЕГАИС и «Меркурий». ', 'Накладная из ЭДО — файлом, ЕГАИС — с кассы через свой УТМ, ветеринарные сертификаты на мясо и молочку гасятся из кабинета.'],
      ['Смены и зарплата. ', 'Время прихода — с сервера, ставки, проценты и бонус за план; любая ручная правка видна.'],
      ['Учебный режим. ', 'Новичок учится на настоящей кассе: его чеки не уходят в налоговую, отчёты и склад.'],
    ] },
  { tab: 'Залу и кухне', icon: 'tablet', title: 'Быстро в пятницу вечером',
    lead: 'Схема зала, экран кухни и печать — без лишних нажатий.',
    points: [
      ['Схема зала с таймерами. ', 'Столы любой формы, брони сами встают на стол, вызов гостя загорается на кассе.'],
      ['Кухня и бар. ', 'Экран заказов или бумажный бегунок; новый заказ звенит, пока его не примут, «готово» — на телефоне официанта.'],
      ['Без интернета. ', 'Связь пропала — касса принимает заказы и закрывает чеки, потом всё уходит на сервер без дублей.'],
      ['Несколько касс сразу. ', 'Две кассы закрыли один чек одновременно — оплата пройдёт один раз, склад спишется один раз.'],
      ['Печать как удобно. ', 'Принтеры 58 и 80 мм, денежный ящик, печать с телефона официанта через кассу с принтером.'],
    ] },
  { tab: 'Гостю', icon: 'phone', title: 'Приложение под вашим логотипом',
    lead: 'Входит в тариф. На iPhone открывается в браузере, ставить ничего не нужно.',
    points: [
      ['Заказ со стола. ', 'QR на столе: меню с фото, заказ, «Позвать официанта», счёт и оплата по СБП.'],
      ['Бонусы и бронь. ', 'Кешбэк с уровнями, сертификаты, бронь стола и уведомления о заказе.'],
      ['Доставка и самовывоз. ', 'Цена доставки по адресу сразу в счёте, курьер на карте, оплата онлайн или курьеру.'],
      ['Меню на трёх языках. ', 'Гость переключает меню на английский или китайский.'],
      ['Киоск и табло. ', 'Планшет-киоск для заказа без очереди и табло «Готовится / Готов» с номерами заказов.'],
    ] },
  { tab: 'Бухгалтеру', icon: 'file', title: 'Отчёты и данные, которые можно забрать',
    lead: 'Чеки по закону, выгрузки и подключение к вашим программам.',
    points: [
      ['Чеки по 54-ФЗ. ', 'Через вашу онлайн-кассу: ставки НДС, предоплата и полный расчёт у доставки, маркировка через Честный ЗНАК.'],
      ['Excel за месяц. ', 'Продажи, оплаты, смены и листы для 1С: розничные продажи по дням, оплаты, номенклатура.'],
      ['Открытый API и вебхуки. ', 'Продажи, меню и остатки — в вашу CRM или учёт; события о чеках и сменах приходят сами.'],
      ['Оплата по счёту. ', 'ИП и организации платят за подписку по счёту и получают чек со своим ИНН.'],
    ] },
];

// Кнопка «Попробовать» внизу экрана на телефоне: видна, когда первый экран
// с формой ушёл вверх, и прячется у формы, у тарифов и у нижнего призыва.
function bindLandingSticky(scrollToEmail) {
  document.body.classList.remove('l-sticky-shown');
  const bar = $('l-sticky');
  if (!bar || typeof IntersectionObserver !== 'function') return;
  $('f-landing-sticky-cta').onclick = scrollToEmail;
  $('f-landing-sticky-demo').onclick = () => $('landing-demo')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  const watch = ['.landing-hero-section', '#landing-pricing', '#landing-demo', '.landing-cta-band', '.landing-footer']
    .map((q) => document.querySelector(q)).filter(Boolean);
  const seen = new Set();
  const io = new IntersectionObserver((entries) => {
    if (!bar.isConnected) { io.disconnect(); document.body.classList.remove('l-sticky-shown'); return; }
    entries.forEach((e) => (e.isIntersecting ? seen.add(e.target) : seen.delete(e.target)));
    const show = seen.size === 0 && window.scrollY > 200;
    bar.classList.toggle('on', show);
    // Запасной путь для браузеров без :has — кнопка поддержки встаёт над панелью.
    document.body.classList.toggle('l-sticky-shown', show);
    bar.setAttribute('aria-hidden', show ? 'false' : 'true');
    bar.querySelectorAll('button').forEach((b) => { b.tabIndex = show ? 0 : -1; });
  }, { threshold: 0 });
  watch.forEach((el) => io.observe(el));
}

function bindLandingRoles() {
  const box = $('landing-roles-box');
  if (!box) return;
  const tabs = [...box.querySelectorAll('.roles-tab')];
  const show = (i) => {
    tabs.forEach((t, k) => { t.classList.toggle('on', k === i); t.setAttribute('aria-selected', k === i ? 'true' : 'false'); });
    box.querySelectorAll('.roles-panel').forEach((p, k) => { p.hidden = k !== i; });
  };
  tabs.forEach((t, i) => {
    t.onclick = () => { show(i); t.scrollIntoView({ block: 'nearest', inline: 'center', behavior: 'smooth' }); };
    t.onkeydown = (e) => {
      if (e.key !== 'ArrowRight' && e.key !== 'ArrowLeft') return;
      const n = (i + (e.key === 'ArrowRight' ? 1 : tabs.length - 1)) % tabs.length;
      show(n); tabs[n].focus();
    };
  });
}


// ---- Тарифы: возможности, цены за период, карточки ----

// Что даёт тариф — как planCapabilities в saas-gateway: нет поля —
// возможность есть (старые тарифы до появления этих полей давали всё).
function planCaps(p) {
  return {
    guestApp: !p?.features || p.features.guestApp !== false,
    ai: p?.aiEnabled !== false,
    // Тариф ограничивает не сотрудников, а устройства с кассой: касса
    // сверх лимита не открывается (DeviceLimitGate), 0 — без ограничений.
    maxDevices: Math.max(0, Math.floor(Number(p?.maxDevices) || 0)),
    // Курьеров в приложении курьера: -1 — без ограничений (нет поля — как в сетке тарифов).
    maxCouriers: Number.isFinite(Number(p?.maxCouriers)) && p?.maxCouriers !== null && p?.maxCouriers !== '' ? Math.max(-1, Math.floor(Number(p.maxCouriers))) : -1,
    prioritySupport: p?.prioritySupport === true,
  };
}
const couriersWord = (n) => (n % 10 === 1 && n % 100 !== 11 ? 'курьер' : n % 10 >= 2 && n % 10 <= 4 && (n % 100 < 10 || n % 100 >= 20) ? 'курьера' : 'курьеров');

// Тарифы, которые можно выбрать: не в архиве, с ценой, одного вида
// (сеть или одно заведение), по возрастанию цены.
function sellablePlans(plans, chain) {
  return (plans || [])
    .filter((p) => p.archived !== true && !!p.isChainPlan === !!chain && Number(p.priceRub) > 0)
    .sort((a, b) => (Number(a.priceRub) || 0) - (Number(b.priceRub) || 0));
}

const BILLING_PERIODS = {
  monthly: { months: 1, field: 'priceRub', addField: 'priceRubAdditional', label: 'Помесячно', short: 'мес' },
  semiannual: { months: 6, field: 'priceRubSemiannual', addField: 'priceRubAdditionalSemiannual', label: '6 месяцев', short: '6 мес' },
  yearly: { months: 12, field: 'priceRubYearly', addField: 'priceRubAdditionalYearly', label: 'Год', short: 'год' },
};

// Цена тарифа за период (0 — на этот период не продаётся) и скидка к
// помесячной оплате, %.
function planPeriodPrice(p, period) {
  return Number(p?.[BILLING_PERIODS[period]?.field]) || 0;
}
function planPeriodDiscount(p, period) {
  const months = BILLING_PERIODS[period]?.months || 1;
  const total = planPeriodPrice(p, period);
  const monthly = Number(p?.priceRub) || 0;
  if (!total || !monthly || months === 1) return 0;
  return Math.max(0, Math.round((1 - total / (monthly * months)) * 100));
}
// Цена каждой следующей точки сети за период (как additionalLocationPriceForPeriod).
function planAdditionalPrice(p, period) {
  if (!p?.customAdditionalPrice) return planPeriodPrice(p, period);
  return Number(p?.[BILLING_PERIODS[period]?.addField]) || 0;
}

const rub = (n) => `${Math.round(Number(n) || 0).toLocaleString('ru-RU')} ₽`;

function planTagline(p) {
  const c = planCaps(p);
  if (p.isChainPlan) {
    if (c.maxDevices) return 'Несколько точек в одном кабинете: общие бонусы гостей и одно приложение на всю сеть';
    return c.prioritySupport
      ? 'Сеть без ограничений по устройствам, с приоритетной поддержкой'
      : 'Сеть без ограничений по устройствам на каждой точке';
  }
  if (c.maxDevices && c.maxDevices <= 2) return 'Кофейня, бар или небольшой зал';
  if (c.maxDevices) return 'Кафе и ресторан с полной сменой';
  return 'Большой зал без ограничений по устройствам';
}

// Строки карточки тарифа — как в меню: название, отточие, значение.
// Всё берётся из тарифа: на сайте не может оказаться того, чего в нём нет.
// [row] — { label, value, on }; value: строка или null (тогда галочка/прочерк).
function planFeatureRows(p, { priorityRow = p.prioritySupport === true } = {}) {
  const c = planCaps(p);
  const perPoint = p.isChainPlan ? ' на точке' : '';
  const rows = [
    { label: 'Касса, зал, брони, склад', on: true },
    { label: 'Смены, зарплата, ЕГАИС', on: true },
    { label: `Устройства с кассой${perPoint}`, value: c.maxDevices ? `до ${c.maxDevices}` : 'без ограничений', on: true },
    { label: 'Сотрудники', value: 'без ограничений', on: true },
    { label: 'Своя доставка, карта, маршруты', on: true },
    { label: `Приложение курьера (Android и веб)${p.isChainPlan ? ', на сеть' : ''}`, value: c.maxCouriers < 0 ? 'без ограничений' : c.maxCouriers ? `до ${c.maxCouriers} ${couriersWord(c.maxCouriers)}` : 'нет', on: c.maxCouriers !== 0 },
    { label: 'Приложение гостя', on: c.guestApp },
    { label: 'Меню по QR и заказ со стола', on: c.guestApp },
    { label: 'ИИ-помощник', on: c.ai },
  ];
  if (priorityRow) rows.push({ label: 'Приоритетная поддержка', on: c.prioritySupport });
  return rows;
}

function planFeatsHtml(p, opts = {}) {
  return planFeatureRows(p, opts).map((r) => `
    <li class="${r.on ? 'on' : 'off'}">
      <span class="pf-label">${esc(r.label)}</span><span class="pf-dots" aria-hidden="true"></span>
      <span class="pf-val">${r.value ? esc(r.value) : r.on ? `${LI.check}<span class="sr-only">есть</span>` : '<span class="li-off">—</span><span class="sr-only">нет</span>'}</span>
    </li>`).join('');
}

/**
 * Карточка тарифа на сайте. [period] — выбранный период оплаты: цена
 * показывается за месяц, итог за период — строкой ниже.
 */
function planCardHtml(p, { period = 'monthly', selected = false, recommended = false, priorityRow } = {}) {
  const isChain = !!p.isChainPlan;
  const usePeriod = planPeriodPrice(p, period) > 0 ? period : 'monthly';
  const months = BILLING_PERIODS[usePeriod].months;
  const total = planPeriodPrice(p, usePeriod);
  const perMonth = total / months;
  const discount = planPeriodDiscount(p, usePeriod);
  let note;
  if (usePeriod === 'monthly') {
    const yearly = planPeriodPrice(p, 'yearly');
    note = yearly ? `или ${rub(yearly)} за год: ${rub(yearly / 12)} в месяц` : 'оплата помесячно';
  } else {
    note = `${rub(total)} за ${usePeriod === 'yearly' ? 'год' : '6 месяцев'}${discount ? `, выгода ${discount} %` : ''}`;
  }
  const additional = isChain ? planAdditionalPrice(p, usePeriod) / months : 0;
  const trialDays = Number(p.trialDays) || 7;
  return `
    <div class="plan-card${recommended ? ' recommended' : ''}${selected ? ' selected' : ''}" data-plan-card="${esc(p.id)}">
      ${recommended ? '<div class="plan-ribbon">Рекомендуем</div>' : ''}
      <div class="plan-name">${esc(p.name || p.id)}</div>
      <div class="plan-tagline">${esc(planTagline(p))}</div>
      <div class="plan-price">
        ${isChain ? '<span class="plan-price-from">первая точка</span>' : ''}
        <span class="plan-price-num">${Math.round(perMonth).toLocaleString('ru-RU')}</span>
        <span class="plan-price-unit">₽ в месяц</span>
      </div>
      <div class="plan-price-note">${esc(note)}</div>
      ${isChain && additional > 0 ? `<div class="plan-price-add">+ ${rub(additional)} в месяц за каждую следующую точку</div>
        <div class="plan-price-note">Например, 3 точки: ${rub(perMonth + additional * 2)} в месяц</div>` : ''}
      <ul class="plan-feats">${planFeatsHtml(p, { priorityRow })}</ul>
      <div class="plan-trial">${trialDays} ${pluralDays(trialDays)} бесплатно${isChain ? ' на первую точку' : ''}, без карты</div>
      <button class="btn ${selected || recommended ? 'btn-primary' : 'btn-ghost'} ${isChain ? 'f-landing-chain-plan-pick' : 'f-landing-plan-pick'}" data-id="${esc(p.id)}">
        ${selected ? 'Тариф выбран' : 'Попробовать бесплатно'}
      </button>
      <button class="btn-link ${isChain ? 'f-landing-chain-plan-buy' : 'f-landing-plan-buy'}" data-id="${esc(p.id)}">
        Купить сразу, без пробного периода
      </button>
    </div>
  `;
}

/// Кальяны в заведении — как VenueTerms.isHookah в приложении: переключатель
/// hookahEnabled, а пока его не трогали — по типу (кальянная или нет).
function venueHookahOn(vp) {
  if (typeof vp?.hookahEnabled === 'boolean') return vp.hookahEnabled;
  return !['restaurant', 'cafe', 'bar'].includes(vp?.venueType);
}

// ---- Витрина: живая схема зала ----
//
// Как на кассе (lib/widgets/hall_plan_view.dart): холст в точках, плитка
// стола 104, шаг сетки 26, стены «как на чертеже» (HallWallsPainter).
// Ролик: стены прорисовываются, столы расставляются, дальше смена живёт —
// гость зовёт официанта, садятся новые гости, приходит бронь; потом
// официант переключает зал на список, открывает стол, добавляет в чек
// позиции из меню и возвращается к схеме; и заново.
const HALL_DEMO = {
  w: 624, h: 580,
  tables: [
    { id: 'bar', name: 'Бар', shape: 'bar', x: 52, y: 52, w: 312, st: 'busy', a: '2 чека', b: '1 640 ₽' },
    { id: 'vip', name: 'VIP', shape: 'rect', x: 442, y: 52, st: 'busy', a: '2 ч 05 мин', b: '8 700 ₽' },
    { id: 't1', name: 'Стол 1', shape: 'rect', x: 52, y: 234, st: 'busy', a: '1 ч 12 мин', b: '2 450 ₽' },
    { id: 't2', name: 'Стол 2', shape: 'circle', x: 208, y: 234, st: 'free', a: '4 места', b: '' },
    { id: 't3', name: 'Стол 3', shape: 'long', x: 364, y: 234, w: 208, st: 'busy', a: '47 мин', b: '1 430 ₽' },
    { id: 't4', name: 'Стол 4', shape: 'rect', x: 52, y: 390, st: 'ending', a: 'через 8 мин', b: '3 920 ₽' },
    { id: 't5', name: 'Стол 5', shape: 'rect', x: 208, y: 390, st: 'reserved', a: 'Бронь 19:30', b: '' },
    { id: 't6', name: 'Стол 6', shape: 'oval', x: 364, y: 390, w: 208, st: 'free', a: '6 мест', b: '' },
  ],
  // Меню в чеке — фото из демо-меню (demo-menu/, авторы — #/demo-photos).
  menu: [
    { id: 'lemonade', name: 'Лимонад манго', price: 390, img: 'lemonade' },
    { id: 'pasta', name: 'Паста карбонара', price: 690, img: 'carbonara' },
    { id: 'cake', name: 'Чизкейк', price: 350, img: 'cheesecake' },
    { id: 'tea', name: 'Улун', price: 290, img: 'oolong' },
  ],
};

const HALL_DEMO_ICONS = {
  plan: '<svg viewBox="0 0 24 24"><path d="M9 4 3 6.5v13L9 17l6 2.5 6-2.5v-13L15 6.5 9 4Z"/><path d="M9 4v13M15 6.5v13"/></svg>',
  list: '<svg viewBox="0 0 24 24"><rect x="3.5" y="4" width="7" height="7" rx="1.5"/><rect x="13.5" y="4" width="7" height="7" rx="1.5"/><rect x="3.5" y="13" width="7" height="7" rx="1.5"/><rect x="13.5" y="13" width="7" height="7" rx="1.5"/></svg>',
};

function hallDemoHtml() {
  const { w: W, h: H } = HALL_DEMO;
  const pct = (v, total) => `${(v / total * 100).toFixed(3)}%`;
  // Внешние стены с проёмом входа и перегородка VIP-зала. Тело стены —
  // встык: у свободного конца продлено на полтолщины, у упора в стену — нет.
  const walls = [
    { edge: 'M286 546 L26 546 L26 26 L598 26 L598 546 L390 546', body: 'M290.75 546 L26 546 L26 26 L598 26 L598 546 L385.25 546' },
    { edge: 'M390 26 L390 208 L494 208', body: 'M390 26 L390 208 L498.75 208' },
  ];
  return `
    <div class="hall-demo" id="hall-demo" aria-hidden="true">
      <div class="hd-layer">
        <svg class="hd-svg" viewBox="0 0 ${W} ${H}" preserveAspectRatio="xMidYMid meet">
          <defs>
            <linearGradient id="hdBody" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="${W}" y2="${H}">
              <stop offset="0" stop-color="#6E645A"/><stop offset="1" stop-color="#433C35"/>
            </linearGradient>
            <linearGradient id="hdRoom" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="${W}" y2="${H}">
              <stop offset="0" stop-color="#E9DFD0" stop-opacity=".07"/><stop offset="1" stop-color="#E9DFD0" stop-opacity=".02"/>
            </linearGradient>
            <filter id="hdShadow" filterUnits="userSpaceOnUse" x="-40" y="-40" width="${W + 80}" height="${H + 80}">
              <feDropShadow dx="0" dy="5" stdDeviation="5" flood-color="#000" flood-opacity=".5"/>
            </filter>
          </defs>
          <path class="hd-room" d="M26 26 H598 V546 H26 Z"/>
          <g filter="url(#hdShadow)">
            ${walls.map((x, i) => `<path class="hd-edge hd-w${i + 1}" pathLength="1" d="${x.edge}"/>`).join('')}
          </g>
          ${walls.map((x, i) => `<path class="hd-body hd-w${i + 1}" pathLength="1" d="${x.body}"/>`).join('')}
          <text class="hd-label" x="338" y="574" text-anchor="middle">вход</text>
          <text class="hd-label" x="404" y="196">VIP-зал</text>
        </svg>
        ${HALL_DEMO.tables.map((t, i) => `
          <div class="hd-slot" style="left:${pct(t.x, W)};top:${pct(t.y, H)};width:${pct(t.w || 104, W)};height:${pct(104, H)};--d:${(i * 0.09).toFixed(2)}s">
            <div class="hd-table ${t.shape} ${t.st}" data-hd="${t.id}">
              <b>${t.name}</b><span class="a">${t.a}</span><span class="b">${t.b}</span>
            </div>
          </div>`).join('')}
      </div>
      <div class="hd-list">
        ${HALL_DEMO.tables.map((t) => `
          <div class="hd-card ${t.st}" data-hd="${t.id}">
            <b>${t.name}</b><span class="a">${t.a}</span><span class="b">${t.b}</span>
          </div>`).join('')}
      </div>
      <div class="hd-check">
        <div class="hdc-head"><b>Стол 2</b><span>Чек № 57 · Алина</span></div>
        <div class="hdc-lines" id="hd-check-lines"><div class="hdc-empty">Добавьте позиции из меню</div></div>
        <div class="hdc-menu">
          ${HALL_DEMO.menu.map((m) => `
            <div class="hdc-item" data-hd-item="${m.id}">
              <img src="/demo-menu/${m.img}.jpg" alt="" loading="lazy">
              <span>${m.name}</span><b>${m.price.toLocaleString('ru-RU')} ₽</b>
            </div>`).join('')}
        </div>
        <div class="hdc-foot">
          <div class="hdc-total"><span>Итого</span><b id="hd-check-total">0 ₽</b></div>
          <div class="hdc-save" id="hd-check-save">Сохранить</div>
        </div>
      </div>
    </div>`;
}

let hallDemoTimers = [];
function startHallDemo() {
  const box = $('hall-demo');
  if (!box) return;
  const showcase = box.closest('.showcase');
  const tablet = box.closest('.mock-tablet');
  // Стол на схеме и его карточка в списке — одно состояние.
  const setTable = (id, st, a, b) => {
    box.querySelectorAll(`[data-hd="${id}"]`).forEach((el) => {
      el.classList.remove('free', 'busy', 'ending', 'reserved', 'call');
      el.classList.add(st);
      el.querySelector('.a').textContent = a;
      el.querySelector('.b').textContent = b;
    });
  };
  // Касание — кружок, как в записи экрана, и лёгкое нажатие самой кнопки.
  const tap = (el) => {
    const dot = tablet?.querySelector('.hd-tap');
    if (!el || !dot) return;
    const r = el.getBoundingClientRect(), p = tablet.getBoundingClientRect();
    dot.style.left = `${r.left - p.left + r.width / 2}px`;
    dot.style.top = `${r.top - p.top + r.height / 2}px`;
    dot.classList.remove('go');
    void dot.offsetWidth;
    dot.classList.add('go');
    el.classList.add('pressed');
    setTimeout(() => el.classList.remove('pressed'), 260);
  };
  const viewBtn = (v) => tablet?.querySelector(`[data-hd-view="${v}"]`);
  const setView = (v) => {
    box.classList.toggle('list-mode', v === 'list');
    ['plan', 'list'].forEach((x) => viewBtn(x)?.classList.toggle('on', x === v));
  };
  let checkSum = 0;
  const lines = () => $('hd-check-lines');
  const addLine = (id) => {
    const m = HALL_DEMO.menu.find((x) => x.id === id);
    const box2 = lines();
    if (!m || !box2) return;
    box2.querySelector('.hdc-empty')?.remove();
    box2.insertAdjacentHTML('beforeend',
      `<div class="hdc-line"><span>${m.name}</span><b>${m.price.toLocaleString('ru-RU')} ₽</b></div>`);
    checkSum += m.price;
    const total = $('hd-check-total');
    if (total) {
      total.textContent = `${checkSum.toLocaleString('ru-RU')} ₽`;
      total.classList.remove('bump');
      void total.offsetWidth;
      total.classList.add('bump');
    }
  };
  const resetCheck = () => {
    checkSum = 0;
    box.classList.remove('check-open');
    if (lines()) lines().innerHTML = '<div class="hdc-empty">Добавьте позиции из меню</div>';
    const total = $('hd-check-total');
    if (total) total.textContent = '0 ₽';
  };
  const setCounts = (free, busy) => {
    showcase.querySelector('[data-hd-count="free"]').textContent = free;
    showcase.querySelector('[data-hd-count="busy"]').textContent = busy;
  };
  const toggle = (id, cls, on) => $(id)?.classList.toggle(cls, on);
  const reset = () => {
    HALL_DEMO.tables.forEach((t) => setTable(t.id, t.st, t.a, t.b));
    setCounts(3, 5);
    setView('plan');
    resetCheck();
    toggle('hd-phone-call', 'on', false);
    toggle('hd-toast-call', 'show', false);
    toggle('hd-toast-booking', 'show', false);
  };
  const stop = () => {
    hallDemoTimers.forEach(clearTimeout);
    hallDemoTimers = [];
  };
  // Без анимаций (так настроено в системе) — сразу готовая схема.
  if (window.matchMedia?.('(prefers-reduced-motion: reduce)').matches) {
    box.classList.add('static');
    setTable('t3', 'call', 'Зовёт', '1 180 ₽');
    return;
  }
  showcase?.classList.add('live');
  const at = (ms, fn) => hallDemoTimers.push(setTimeout(fn, ms));
  const play = () => {
    stop();
    if (!document.body.contains(box)) return; // ушли с лендинга
    reset();
    box.classList.remove('play', 'out');
    void box.offsetWidth; // перезапуск CSS-анимаций
    box.classList.add('play');
    at(3600, () => { toggle('hd-phone-call', 'on', true); setTable('t3', 'call', 'Зовёт', '1 180 ₽'); toggle('hd-toast-call', 'show', true); });
    at(6600, () => { toggle('hd-phone-call', 'on', false); setTable('t3', 'busy', '48 мин', '1 180 ₽'); toggle('hd-toast-call', 'show', false); });
    at(8200, () => { setTable('t2', 'busy', 'только что', '0 ₽'); setCounts(2, 6); });
    at(10600, () => { setTable('t6', 'reserved', 'Бронь 20:00', ''); toggle('hd-toast-booking', 'show', true); });
    at(13600, () => toggle('hd-toast-booking', 'show', false));
    // Тот же зал списком: открыть стол и добавить в чек позиции из меню.
    at(14300, () => tap(viewBtn('list')));
    at(14600, () => setView('list'));
    at(16000, () => tap(box.querySelector('.hd-card[data-hd="t2"]')));
    at(16300, () => box.classList.add('check-open'));
    at(17500, () => tap(box.querySelector('[data-hd-item="lemonade"]')));
    at(17700, () => addLine('lemonade'));
    at(18700, () => tap(box.querySelector('[data-hd-item="pasta"]')));
    at(18900, () => addLine('pasta'));
    at(19900, () => tap($('hd-check-save')));
    at(20200, () => { box.classList.remove('check-open'); setTable('t2', 'busy', '2 мин', `${checkSum.toLocaleString('ru-RU')} ₽`); });
    at(21600, () => tap(viewBtn('plan')));
    at(21900, () => setView('plan'));
    at(24000, () => box.classList.add('out'));
    at(24700, play);
  };
  // Играет, только пока схему видно: не тратит батарею, а при возврате
  // к ней показывает ролик с начала.
  if (!('IntersectionObserver' in window)) return play();
  const io = new IntersectionObserver((entries) => {
    if (!document.body.contains(box)) { io.disconnect(); stop(); return; }
    if (entries.some((e) => e.isIntersecting)) {
      if (!hallDemoTimers.length) play();
    } else {
      stop();
    }
  }, { threshold: 0.35 });
  io.observe(box);
}

// Тонкие линейные иконки сайта (24×24, обводка 1.5) — один набор вместо
// эмодзи: эмодзи на разных устройствах рисуются по-разному и выглядят
// случайно. Цвет — currentColor.
const LI = (() => {
  const svg = (d) => `<svg class="li" viewBox="0 0 24 24" aria-hidden="true">${d}</svg>`;
  return {
    check: svg('<path d="M5 12.5l4.2 4.2L19 7"/>'),
    arrow: svg('<path d="M5 12h14M13 6l6 6-6 6"/>'),
    arrowDown: svg('<path d="M12 5v14M6 13l6 6 6-6"/>'),
    download: svg('<path d="M12 4v11M7.5 10.5 12 15l4.5-4.5M5 19.5h14"/>'),
    tablet: svg('<rect x="3" y="5" width="18" height="14" rx="2.2"/><path d="M10.5 16.2h3"/>'),
    phone: svg('<rect x="6.8" y="2.8" width="10.4" height="18.4" rx="2.4"/><path d="M10.8 18.2h2.4"/>'),
    bag: svg('<path d="M5.5 8h13l-1 12.5h-11zM9 8V6.5a3 3 0 0 1 6 0V8"/>'),
    send: svg('<path d="M21 3.5 10.5 14M21 3.5l-6.5 17-4-6.5-6.5-4z"/>'),
    monitor: svg('<rect x="3" y="4" width="18" height="12.5" rx="1.8"/><path d="M9 20.5h6M12 16.5v4"/>'),
    chart: svg('<path d="M4 19.5h16"/><path d="M6.5 16V11M11 16V6.5M15.5 16v-3.5M20 16V8.5"/>'),
    lock: svg('<rect x="5" y="10.5" width="14" height="9.5" rx="2"/><path d="M8.5 10.5V8a3.5 3.5 0 0 1 7 0v2.5"/>'),
    server: svg('<rect x="4" y="4.5" width="16" height="6" rx="1.6"/><rect x="4" y="13.5" width="16" height="6" rx="1.6"/><path d="M7.5 7.5h.01M7.5 16.5h.01"/>'),
    receipt: svg('<path d="M6.5 3.5h11v17l-2.75-1.8-2.75 1.8-2.75-1.8-2.75 1.8z"/><path d="M9.5 8h5M9.5 11.5h5"/>'),
    clock: svg('<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>'),
    cloud: svg('<path d="M7.5 18.5h9.5a3.75 3.75 0 0 0 .4-7.48A5.6 5.6 0 0 0 6.6 11a3.75 3.75 0 0 0 .9 7.5z"/>'),
    box: svg('<path d="M4 8 12 4l8 4v8l-8 4-8-4zM4 8l8 4 8-4M12 12v8"/>'),
    users: svg('<circle cx="9" cy="9" r="3.4"/><path d="M3 19c1.1-3 3.5-4.4 6-4.4s4.9 1.4 6 4.4M15.6 5.8a3.4 3.4 0 0 1 0 6.4M18 14.9c1.5.6 2.6 1.9 3.1 4.1"/>'),
    gift: svg('<rect x="4" y="9" width="16" height="11" rx="1.8"/><path d="M3.5 9h17M12 9v11M12 9c-1.6-3.6-5.7-3.6-5.7-1.2C6.3 9 9 9 12 9zm0 0c1.6-3.6 5.7-3.6 5.7-1.2C17.7 9 15 9 12 9z"/>'),
    play: svg('<path d="M8 5.5v13l10.5-6.5z"/>'),
    star: svg('<path d="m12 3.8 2.5 5.1 5.6.8-4 3.9.9 5.6-5-2.6-5 2.6.9-5.6-4-3.9 5.6-.8z"/>'),
    plug: svg('<path d="M9 3.5v5M15 3.5v5M6.5 8.5h11v3a5.5 5.5 0 0 1-11 0zM12 17v3.5"/>'),
    file: svg('<path d="M7 3.5h7l4 4v13H7z"/><path d="M14 3.5v4h4M9.5 12.5h6M9.5 16h6"/>'),
    // Касса и телефон гостя рядом — для ссылки «Как это выглядит у кассира и у гостя».
    screens: svg('<rect x="2.5" y="4.5" width="13" height="10" rx="1.6"/><path d="M6.5 19h5M9 14.5V19"/><rect x="15.5" y="8" width="6" height="12" rx="1.4"/><path d="M17.9 17.4h1.2"/>'),
    route: svg('<circle cx="6" cy="18" r="2.2"/><circle cx="18" cy="6" r="2.2"/><path d="M8.2 18H15a3 3 0 0 0 0-6H9a3 3 0 0 1 0-6h6.8"/>'),
  };
})();

// ---- Светлая и тёмная тема ----
// Тему до первой отрисовки ставит скрипт в index.html (выбор посетителя или
// тема устройства). Здесь — кнопка: в шапке сайта, в верхней панели
// кабинета и плавающая на страницах без шапки (.theme-fab в index.html).
const THEME_KEY = 'zalpos-theme';
const THEME_ICONS = `<svg class="li theme-icon-moon" viewBox="0 0 24 24" aria-hidden="true"><path d="M19.5 14.6A7.6 7.6 0 0 1 9.4 4.5a7.6 7.6 0 1 0 10.1 10.1z"/></svg>`
  + `<svg class="li theme-icon-sun" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4"/>`
  + `<path d="M12 2.8v2.1M12 19.1v2.1M2.8 12h2.1M19.1 12h2.1M5.5 5.5 7 7M17 17l1.5 1.5M5.5 18.5 7 17M17 7l1.5-1.5"/></svg>`;

function currentTheme() {
  return document.documentElement.getAttribute('data-theme') === 'dark' ? 'dark' : 'light';
}

function themeToggleHtml() {
  return `<button type="button" class="theme-toggle" aria-label="${currentTheme() === 'dark' ? 'Включить светлую тему' : 'Включить тёмную тему'}">${THEME_ICONS}</button>`;
}

function applyTheme(theme, { save = false } = {}) {
  document.documentElement.setAttribute('data-theme', theme);
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', theme === 'dark' ? '#0D0C0A' : '#F3EEE6');
  const label = theme === 'dark' ? 'Включить светлую тему' : 'Включить тёмную тему';
  document.querySelectorAll('.theme-toggle').forEach((b) => b.setAttribute('aria-label', label));
  if (save) { try { localStorage.setItem(THEME_KEY, theme); } catch (_) {} }
}

(function initThemeToggle() {
  const fab = document.querySelector('.theme-fab');
  if (fab) fab.innerHTML = THEME_ICONS;
  applyTheme(currentTheme());
  document.addEventListener('click', (e) => {
    const btn = e.target.closest && e.target.closest('.theme-toggle');
    if (!btn) return;
    applyTheme(currentTheme() === 'dark' ? 'light' : 'dark', { save: true });
  });
  // Пока посетитель сам не выбрал — тема следует за устройством.
  try {
    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', (e) => {
      let saved = null;
      try { saved = localStorage.getItem(THEME_KEY); } catch (_) {}
      if (saved !== 'light' && saved !== 'dark') applyTheme(e.matches ? 'dark' : 'light');
    });
  } catch (_) {}
})();

// Цифры лендинга из настоящих тарифов (renderLandingPlans): «меню» первого
// экрана, счёт «Из чего складывается цена» и список «Во всех тарифах».
// Обещание появляется, только если оно верно для каждого продаваемого
// тарифа: «устройства без ограничений» — если ни у одного тарифа нет
// лимита устройств, и так далее.
function renderLandingFacts(plans, recommendedId, chainPlans) {
  const menu = $('landing-hero-menu');
  const cheapest = plans[0];
  const trials = plans.map((p) => Number(p.trialDays) || 7);
  if (menu && cheapest) {
    const minTrial = Math.min(...trials);
    menu.innerHTML = `
      <div><dt>Тариф «${esc(cheapest.name || cheapest.id)}»</dt><dd>${esc(rub(cheapest.priceRub))} в месяц</dd></div>
      <div><dt>Пробный период</dt><dd>${new Set(trials).size > 1
        // «от 3 дней», «от 21 дня» — после «от» родительный падеж.
        ? `от ${minTrial} ${minTrial % 10 === 1 && minTrial % 100 !== 11 ? 'дня' : 'дней'}`
        : `${minTrial} ${pluralDays(minTrial)}`}, без карты</dd></div>
      <div><dt>Процент с ваших продаж</dt><dd>0 %</dd></div>`;
  }

  const all = (fn) => plans.length > 0 && plans.every(fn);
  // «Почему ZalPOS»: обещания — только верные для продаваемых тарифов.
  const whyGuest = $('why-guest-app');
  if (whyGuest && plans.length && !all((p) => planCaps(p).guestApp)) {
    const first = plans.find((p) => planCaps(p).guestApp);
    whyGuest.textContent = first
      ? `Меню, заказ со стола, бронь и бонусы под вашим логотипом. Входит в тариф «${first.name || first.id}» и старше.`
      : 'Меню, заказ со стола, брони и бонусы под вашим логотипом и в ваших цветах.';
  }
  const deliveryNote = $('delivery-plan-note');
  if (deliveryNote && plans.length && !all((p) => planCaps(p).guestApp)) {
    const first = plans.find((p) => planCaps(p).guestApp);
    deliveryNote.textContent = first
      ? `Доступно в тарифах с приложением гостя: «${first.name || first.id}» и старше.`
      : 'Работает в тарифах с приложением гостя.';
  }
  const whyPrice = $('why-price');
  if (whyPrice && plans.length) {
    const minTrial = Math.min(...trials);
    whyPrice.textContent = 'Фиксированная подписка: ни процента с выручки, ни платы за обновления. '
      + `${new Set(trials).size > 1 ? 'От ' : ''}${minTrial} ${pluralDays(minTrial)} бесплатно и без карты. Отключить можно в любой момент.`;
  }
  const chips = $('landing-pricing-chips');
  if (chips) {
    const items = [
      'Касса на Android и Windows', 'Карта зала и брони', 'Склад и техкарты',
      'Чеки через вашу ККТ АТОЛ', 'ЕГАИС через ваш УТМ', '«Меркурий»: гашение ВСД', 'Бонусы, скидочные карты, сертификаты',
      'Смены и зарплата', 'Отчёты и кабинет владельца',
      ...(all((p) => planCaps(p).guestApp)
        ? ['Приложение гостя с вашим логотипом', 'Доставка и самовывоз из приложения', 'Онлайн-оплата гостей через ваш банк']
        : []),
      'Telegram-бот заведения',
      'Сотрудники без ограничений',
      ...(all((p) => planCaps(p).maxDevices === 0) ? ['Устройства без ограничений'] : []),
      'Обновления без доплаты', 'Без процента с продаж',
    ];
    chips.innerHTML = items.map((t) => `<li class="pricing-chip">${LI.check}${esc(t)}</li>`).join('');
  }

  // «Открываете вторую точку» — цена сети из настоящего тарифа.
  const scale = $('landing-scale-chain');
  const chain = (chainPlans || [])[0];
  if (scale && chain) {
    const first = Number(chain.priceRub) || 0;
    const next = planAdditionalPrice(chain, 'monthly');
    scale.textContent = `Тариф «${chain.name || chain.id}»: у каждой точки свой зал и персонал, а гости, бонусы и кабинет общие. `
      + (next && next !== first
        ? `Первая точка стоит ${rub(first)} в месяц, каждая следующая ${rub(next)}.`
        : `${rub(first)} в месяц за точку.`);
  }
}

// Точки под лентой карточек на телефоне (.m-swipe): сколько карточек и
// какая сейчас посередине. На широком экране точки скрыты стилями.
function bindSwipeDots(box) {
  if (!box) return;
  let dots = box.nextElementSibling;
  if (!dots || !dots.classList.contains('m-dots')) {
    dots = document.createElement('div');
    dots.className = 'm-dots';
    dots.setAttribute('aria-hidden', 'true');
    box.after(dots);
  }
  dots.innerHTML = [...box.children].map(() => '<i></i>').join('');
  // Карточки берём заново при каждом пересчёте: тарифы перерисовываются.
  const mark = () => {
    const cards = [...box.children];
    const mid = box.scrollLeft + box.clientWidth / 2;
    const dist = (c) => Math.abs(c.offsetLeft + c.offsetWidth / 2 - mid);
    let best = 0;
    cards.forEach((c, i) => { if (dist(c) < dist(cards[best])) best = i; });
    [...dots.children].forEach((d, i) => d.classList.toggle('on', i === best));
  };
  if (!box.dataset.dots) {
    box.dataset.dots = '1';
    box.addEventListener('scroll', () => requestAnimationFrame(mark), { passive: true });
  }
  mark();
}

// На телефоне лента тарифов открывается на рекомендуемом.
function centerSwipeCard(box, card) {
  if (!box || !card || !window.matchMedia('(max-width: 719px)').matches) return;
  box.scrollLeft = card.offsetLeft - (box.clientWidth - card.offsetWidth) / 2;
}

function screenLanding() {
  let selectedPlanId = window.localStorage.getItem('selectedPlanId') || null;
  // Тёмно-синяя тема только у лендинга, кабинет остаётся в своей.
  screenEl().classList.add('landing');

  const LANDING_FAQ_PREVIEW = [FAQ_ITEMS[0], FAQ_ITEMS[4], FAQ_ITEMS[8], FAQ_ITEMS[6], FAQ_ITEMS[3]];

  screenEl().innerHTML = `
    <nav class="landing-nav">
      <div class="landing-inner landing-nav-inner">
        <a class="landing-logo" href="#/" aria-label="ZalPOS, на главную"><img class="landing-logo-icon" src="/icon-192.png" alt="" width="30" height="30">Zal<span>POS</span></a>
        <div class="landing-nav-links">
          <button type="button" data-scroll="landing-features">Возможности</button>
          <button type="button" data-scroll="landing-roles">Для кого</button>
          <button type="button" data-scroll="landing-delivery">Доставка</button>
          <button type="button" data-scroll="landing-pricing">Тарифы</button>
          <button type="button" data-scroll="landing-demo" class="nav-wide">Демо</button>
          <a href="#/guide" class="nav-wide">Обзор</a>
          <button type="button" data-scroll="landing-faq">Вопросы</button>
        </div>
        <div class="landing-nav-actions">
          ${themeToggleHtml()}
          <a class="landing-nav-login" href="#/login">Войти</a>
          <button class="btn btn-primary" id="f-landing-nav-cta"><span class="landing-nav-cta-full">Попробовать бесплатно</span><span class="landing-nav-cta-short">Попробовать</span></button>
        </div>
      </div>
    </nav>

    <section class="landing-section landing-hero-section">
      <div class="landing-inner landing-hero-grid">
        <div class="landing-hero-copy">
          <h1>Касса, в&nbsp;которой персонал <em>разберётся за&nbsp;вечер</em></h1>
          <p class="landing-hero-lede">Зал, кухня, склад, доставка и зарплата — в одной подписке, на планшете или
          компьютере, который у вас уже есть. Гости заказывают и платят сами, а выручку вы видите с телефона.</p>

          <ul class="landing-hero-points">
            <li>${LI.check}<span>Всё в тарифе: склад, своя доставка с приложением курьера, приложение гостя, киоск</span></li>
            <li>${LI.check}<span>Меню, склад и техкарты из старой кассы перенесём бесплатно</span></li>
            <li>${LI.check}<span>Демо за пару минут — без заявки и звонка менеджера</span></li>
          </ul>
          <div class="row landing-hero-actions">
            <button class="btn btn-primary" id="f-landing-hero-cta">Попробовать бесплатно</button>
            <a class="btn-link l-arrow-link" href="#/guide" id="f-landing-hero-guide">${LI.play} Смотреть обзор</a>
          </div>
          <dl class="menu-lines hero-menu" id="landing-hero-menu">
            <div><dt>Тариф</dt><dd>…</dd></div>
            <div><dt>Пробный период</dt><dd>…</dd></div>
            <div><dt>Процент с ваших продаж</dt><dd>0 %</dd></div>
          </dl>
        </div>

        <div class="landing-hero-form-wrap">
          <div class="card landing-hero-card">
            <div class="landing-form-title">Начните бесплатно</div>
            <p class="small muted l-form-sub">Кабинет откроется по ссылке из письма, пароль не нужен.</p>
            <p id="f-landing-skip-trial-note" class="small l-note" style="display:none">
              Выбрана оплата сразу, без пробного периода: после регистрации откроется страница оплаты.
            </p>
            <label class="field"><span>Email</span>
              <input id="f-landing-email" type="email" autocomplete="email" placeholder="you@example.com">
            </label>
            <label class="row l-consent">
              <input type="checkbox" id="f-landing-agree">
              <span class="small muted">Принимаю условия <a href="#/legal/offer" target="_blank" rel="noopener">публичной оферты</a></span>
            </label>
            <label class="row l-consent">
              <input type="checkbox" id="f-landing-pd">
              <span class="small muted">Даю <a href="#/legal/consent" target="_blank" rel="noopener">согласие на обработку персональных данных</a>${xborderConsentHtml()} (<a href="#/legal/privacy" target="_blank" rel="noopener">политика конфиденциальности</a>)</span>
            </label>
            <div id="f-landing-error" class="small l-error"></div>
            <button class="btn btn-primary" id="f-landing-start">Попробовать бесплатно</button>
            <p class="small muted l-form-foot">Пришлём ссылку для входа на почту. Ничего запоминать не нужно.</p>
          </div>

          <div class="owner-mock" aria-hidden="true">
            <div class="owner-mock-head"><span class="live-dot"></span> Кабинет владельца · сегодня</div>
            <div class="owner-mock-grid">
              <div><b>48 320 ₽</b><span>выручка</span></div>
              <div><b>37</b><span>чеков</span></div>
              <div><b>6</b><span>столов открыто</span></div>
            </div>
            <div class="owner-mock-row"><span>На смене</span><span>Анна · Илья · Марат</span></div>
            <div class="owner-mock-note">Пример экрана: так кабинет выглядит с телефона</div>
          </div>
          <p class="small muted l-demo-hint">Хотите сначала потрогать?
            <button class="btn-link" id="f-landing-goto-demo">Демо без регистрации</button></p>
        </div>
      </div>
    </section>

    <section class="l-proof" aria-label="Коротко о главном">
      <p class="landing-inner l-proof-line"><span>0&nbsp;% с&nbsp;продаж и&nbsp;доставки</span><span>Работает без&nbsp;интернета</span><span>Данные в&nbsp;России</span><span>Android и&nbsp;Windows</span></p>
    </section>

    <section class="landing-section l-dark landing-showcase" id="landing-showcase">
      <div class="landing-inner">
        <div class="l-head">
          <h2 class="landing-h2">Пятница, девять вечера, все столы заняты</h2>
          <p class="landing-h2-sub">Гость за третьим столом нажимает «Позвать официанта», и стол тут же загорается
          на кассе. Бронь на восемь вечера сама встаёт на свободный стол. Никто не бегает по залу с блокнотом.</p>
        </div>
        <div class="showcase" aria-hidden="true">
          <div class="mock-tablet">
            <div class="mock-bar">
              <b>Зал · Основной</b>
              <span class="mock-chip free">Свободны <i data-hd-count="free">3</i></span>
              <span class="mock-chip busy">Заняты <i data-hd-count="busy">5</i></span>
              <span class="hd-view">
                <span class="hd-view-btn on" data-hd-view="plan">${HALL_DEMO_ICONS.plan}Схема</span>
                <span class="hd-view-btn" data-hd-view="list">${HALL_DEMO_ICONS.list}Список</span>
              </span>
            </div>
            ${hallDemoHtml()}
            <div class="hd-tap"></div>
          </div>
          <div class="mock-phone">
            <div class="mp-notch"></div>
            <div class="mp-title">Стол 3</div>
            <div class="mp-timer"><span>С вами</span><b>47 мин</b></div>
            <div class="mp-btns">
              <div class="mp-btn on" id="hd-phone-call">Позвать официанта</div>
              <div class="mp-btn">Счёт, пожалуйста</div>
            </div>
            <div class="mp-bill">
              <div><span>Лимонад манго</span><span>390 ₽</span></div>
              <div><span>Паста карбонара</span><span>690 ₽</span></div>
              <div><span>Чизкейк</span><span>350 ₽</span></div>
              <div class="mp-total"><span>Итого</span><span>1 430 ₽</span></div>
            </div>
            <div class="mp-bonus">+ 71 бонус за визит</div>
          </div>
          <div class="mock-toast t1" id="hd-toast-call"><i></i>Стол 3 зовёт официанта</div>
          <div class="mock-toast t2" id="hd-toast-booking"><i></i>Новая бронь: сегодня 20:00, Стол 6</div>
        </div>
      </div>
    </section>

    <section class="landing-section" id="landing-features">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Что внутри</h2>
          <p class="landing-h2-sub">Касса, зал, склад, смены и лояльность есть в любом тарифе. Модулей за отдельные
          деньги у нас нет и не будет.</p>
        </div>
        <div class="feature-grid m-swipe">
          ${LANDING_FEATURES.map((f, i) => `
            <div class="feature-card">
              <div class="feature-no" aria-hidden="true">${String(i + 1).padStart(2, '0')}</div>
              <div class="feature-title">${esc(f.title)}</div>
              <div class="feature-desc">${esc(f.short || f.desc)}</div>
              ${f.short ? `<details class="feature-more"><summary>Подробнее</summary><p>${esc(f.desc)}</p></details>` : ''}
            </div>
          `).join('')}
        </div>
        <div class="int-block" id="landing-integrations">
          <h3 class="int-title">Подключения</h3>
          <dl class="int-lines">
            ${LANDING_INTEGRATIONS.map(([g, list]) => `<div><dt>${esc(g)}</dt><dd>${list.map((x) => `<span>${esc(x)}</span>`).join('')}</dd></div>`).join('')}
          </dl>
          <p class="int-note">Каждое подключение заведение включает само&nbsp;— в&nbsp;кабинете или на&nbsp;кассе, без выезда специалиста. <a href="/integracii/">Подробно о&nbsp;каждой интеграции</a> · <a href="/vozmozhnosti/">все возможности</a></p>
        </div>
        <a class="l-more" href="#/guide"><span class="l-more-ico">${LI.play}</span><span><b>Посмотрите, как это выглядит в работе</b>
          <span>Обзор с анимацией: куда нажимать официанту, бармену и вам</span></span>${LI.arrow}</a>
      </div>
    </section>

    <section class="landing-section landing-section-alt" id="landing-roles">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Каждому в&nbsp;команде&nbsp;— своё</h2>
          <p class="landing-h2-sub">Владелец, управляющий, зал, гость и&nbsp;бухгалтер работают в&nbsp;одной системе.
          Выберите, кто вы, и&nbsp;посмотрите, что меняется именно у&nbsp;вас.</p>
        </div>
        <div class="roles" id="landing-roles-box">
          <div class="roles-tabs" role="tablist" aria-label="Для кого">
            ${LANDING_ROLES.map((r, i) => `<button type="button" role="tab" class="roles-tab${i ? '' : ' on'}" id="role-tab-${i}"
              aria-selected="${i ? 'false' : 'true'}" aria-controls="role-panel-${i}" data-role="${i}">${LI[r.icon] || ''}<span>${esc(r.tab)}</span></button>`).join('')}
          </div>
          ${LANDING_ROLES.map((r, i) => `<div class="roles-panel" role="tabpanel" id="role-panel-${i}" aria-labelledby="role-tab-${i}"${i ? ' hidden' : ''}>
            <div class="roles-lead"><b>${esc(r.title)}</b><span>${esc(r.lead)}</span></div>
            <ul class="roles-list">${r.points.map(([t, d]) => `<li><b>${esc(t.trim().replace(/\.$/, ''))}</b><span>${esc(d)}</span></li>`).join('')}</ul>
          </div>`).join('')}
        </div>
      </div>
    </section>

    <section class="landing-section" id="landing-delivery">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Своя доставка с&nbsp;приложением курьера</h2>
          <p class="landing-h2-sub">Гость заказывает домой или навынос, вы подтверждаете, ваш курьер везёт по&nbsp;маршруту
          в&nbsp;своём приложении — на&nbsp;Android или в&nbsp;браузере любого телефона.
          Процент с&nbsp;заказов мы не&nbsp;берём, за&nbsp;онлайн-оплату платите только комиссию своему банку.
          <span id="delivery-plan-note"></span></p>
        </div>
        <div class="dlv">
          <ol class="dlv-path">
            <li><b>Гость заказывает</b><span>«Доставка» или «заберу сам» в&nbsp;приложении с&nbsp;вашим логотипом. Цена доставки
              по&nbsp;адресу сразу в&nbsp;счёте.</span></li>
            <li><b>Вы подтверждаете</b><span>Заказ приходит на&nbsp;кассу с&nbsp;номером гостя. Одно нажатие&nbsp;— и&nbsp;он
              уже на&nbsp;кухне и&nbsp;в&nbsp;чеке.</span></li>
            <li><b>Курьер везёт</b><span>Берёт заказ в&nbsp;своём приложении и&nbsp;едет по&nbsp;маршруту. Вы видите курьеров
              на&nbsp;карте в&nbsp;кабинете.</span></li>
            <li><b>Гость получает</b><span>Оплата онлайн заранее или у&nbsp;двери: наличными со&nbsp;сдачей, картой или по&nbsp;QR.
              Чек пробивается сам.</span></li>
          </ol>
          <div class="dlv-setup">
            <div class="dlv-setup-title">Что настраиваете вы</div>
            <dl class="menu-lines dlv-lines">
              <div><dt>Карта и&nbsp;маршруты</dt><dd>свои, без&nbsp;рекламы</dd></div>
              <div><dt>Цена доставки</dt><dd>районы, км, «бесплатно&nbsp;от»</dd></div>
              <div><dt>Приложение курьера</dt><dd>Android и&nbsp;браузер</dd></div>
              <div><dt>Вход курьера</dt><dd>по&nbsp;коду из&nbsp;письма</dd></div>
              <div><dt>Нет своего курьера</dt><dd>Яндекс Доставка, Достависта</dd></div>
              <div><dt>Процент с&nbsp;заказов</dt><dd>0&nbsp;%</dd></div>
            </dl>
          </div>
        </div>
        <p class="dlv-law">Табак и алкоголь в доставку не попадут: продавать их дистанционно закон запрещает.</p>
        <div class="scale-strip">
          <div><b>Онлайн-оплата через ваш банк</b><span>Т-Банк, Сбербанк, Альфа-Банк, ВТБ, МТС Банк, Райффайзенбанк,
            Робокасса или другой банк на&nbsp;шлюзе RBS. Тот&nbsp;же банк показывает QR на&nbsp;экране кассы. Реквизиты
            вписываются в&nbsp;кассе, кнопка «Проверить» сразу скажет, подходят&nbsp;ли они.</span></div>
          <div><b>Тот же счёт за&nbsp;столом</b><span>Гость в&nbsp;зале тоже может заплатить сам, не&nbsp;дожидаясь официанта
            с&nbsp;терминалом. На&nbsp;кассе появится «Оплачено онлайн», сумма подставится сама.</span></div>
          <div><b>По&nbsp;закону</b><span>Чек по&nbsp;54-ФЗ пробивает ваша онлайн-касса. Имена, телефоны и&nbsp;адреса
            гостей хранятся в&nbsp;России, а&nbsp;через 30&nbsp;дней после заказа мы их обезличиваем.</span></div>
        </div>
        <a class="l-more" href="#/guide"><span class="l-more-ico line">${LI.screens}</span><span><b>Как это выглядит у&nbsp;кассира и&nbsp;у&nbsp;гостя</b>
          <span>Обзор с&nbsp;анимацией: заказ, звонок, подтверждение, оплата</span></span>${LI.arrow}</a>
      </div>
    </section>

    <section class="landing-section l-dark" id="landing-start">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Как перейти за&nbsp;один вечер</h2>
          <p class="landing-h2-sub">Без выезда специалиста и&nbsp;без платного внедрения. Старую кассу можно не&nbsp;выключать,
          пока не&nbsp;убедитесь, что всё на&nbsp;месте.</p>
        </div>
        <ol class="l-steps">
          <li><i>1</i><b>Регистрация по&nbsp;почте</b><span>Две минуты: почта и&nbsp;название заведения. Пробный период
            сразу, карта не&nbsp;нужна.</span></li>
          <li><i>2</i><b>Перенос меню и&nbsp;склада</b><span>Загрузите выгрузку Excel или CSV из&nbsp;прежней кассы, а&nbsp;бумажное
            меню и&nbsp;план зала&nbsp;— фото. Не&nbsp;хотите разбираться&nbsp;— пришлите файл, и&nbsp;мы перенесём меню, склад, техкарты
            и&nbsp;сотрудников бесплатно.</span></li>
          <li><i>3</i><b>Касса на&nbsp;своём устройстве</b><span>Скачайте кассу на&nbsp;планшет или компьютер и&nbsp;подключите
            по&nbsp;коду из&nbsp;кабинета. Сотрудники входят по&nbsp;PIN, новичка можно посадить в&nbsp;учебный режим.</span></li>
          <li><i>4</i><b>Первая смена</b><span>Гости сканируют QR на&nbsp;столах, курьер ставит приложение, итоги дня
            приходят вам в&nbsp;бот. Вопросы&nbsp;— в&nbsp;чат поддержки прямо из&nbsp;кабинета.</span></li>
        </ol>
        <div class="l-steps-cta">
          <button class="btn btn-primary" id="f-landing-steps-cta">Попробовать бесплатно</button>
          <a class="l-arrow-link" href="/pereezd/">Как проходит переезд ${LI.arrow}</a>
        </div>
      </div>
    </section>

    <section class="landing-section landing-section-alt landing-pricing-section" id="landing-pricing">
      <div class="landing-inner">
        <div class="l-head l-head-center">
          <h2 class="landing-h2">Сколько стоит</h2>
          <p class="landing-h2-sub" id="landing-pricing-sub">Пробный период есть на любом тарифе, карта для него не нужна. Процент с продаж мы не берём.</p>
        </div>
        <div class="pricing-switches">
          <div id="landing-pricing-toggle" class="landing-pricing-toggle" style="display:none">
            <button type="button" class="landing-pricing-toggle-btn active" data-mode="single">Одно заведение</button>
            <button type="button" class="landing-pricing-toggle-btn" data-mode="chain">Сеть заведений</button>
          </div>
          <div id="landing-period-toggle" class="landing-pricing-toggle">
            <button type="button" class="landing-pricing-toggle-btn active" data-period="monthly">Помесячно</button>
            <button type="button" class="landing-pricing-toggle-btn" data-period="semiannual">6 месяцев <span class="period-save" data-save="semiannual"></span></button>
            <button type="button" class="landing-pricing-toggle-btn" data-period="yearly">Год <span class="period-save" data-save="yearly"></span></button>
          </div>
        </div>
        <div id="landing-plans" class="landing-plans-grid m-swipe"><div class="spinner"></div></div>
        <div id="landing-chain-plans" class="landing-plans-grid m-swipe" style="display:none"></div>
        <div class="scale-strip">
          <div><b>Начните с небольшого</b><span>Когда команда вырастет, смените тариф в кабинете. Меню, зал, гости и история
            останутся на месте.</span></div>
          <div><b>Открываете вторую точку</b><span id="landing-scale-chain">Тариф «Сеть»: у каждой точки свой зал и персонал,
            а гости, бонусы и кабинет общие.</span></div>
          <div><b>Платите как удобно</b><span>Помесячно, за полгода или за год со скидкой. ИП и организации платят
            по счёту и получают чек со своим ИНН.</span></div>
        </div>
        <div class="pricing-included">
          <div class="pricing-included-title">Во всех тарифах</div>
          <ul class="pricing-chips" id="landing-pricing-chips"></ul>
        </div>
        <div class="plan-table-wrap" id="landing-plan-table" aria-label="Все тарифы в одной таблице"></div>
        <p class="pricing-note">Оплачивается отдельно и не нам: онлайн-касса и ОФД, если пробиваете фискальные чеки, эквайринг банка,
        а для продажи алкоголя ещё УТМ и электронная подпись.</p>
        <div class="savings-calc" id="landing-calc">
          <div class="savings-calc-head">
            <h3>Сколько вы сэкономите за год</h3>
            <p>Подставьте свои цифры: сколько платите за кассу сейчас и сколько заказов идёт через агрегаторы доставки.
            Процент с продаж ZalPOS не берёт.</p>
          </div>
          <div class="savings-calc-grid">
            <label class="calc-field"><span>Устройств с кассой: <b id="calc-tills-v">2</b></span>
              <input type="range" id="calc-tills" min="1" max="15" step="1" value="2"></label>
            <label class="calc-field"><span>Платите за кассу и учёт сейчас, ₽ в месяц</span>
              <input type="number" id="calc-current" min="0" step="100" value="5000" inputmode="numeric"></label>
            <label class="calc-field"><span>Заказы через агрегаторы доставки, ₽ в месяц: <b id="calc-delivery-v">300 000</b></span>
              <input type="range" id="calc-delivery" min="0" max="3000000" step="10000" value="300000"></label>
            <label class="calc-field"><span>Комиссия агрегатора, %: <b id="calc-commission-v">25</b></span>
              <input type="range" id="calc-commission" min="0" max="40" step="1" value="25"></label>
            <label class="calc-field"><span>Сколько этих заказов перейдёт в свою доставку и QR, %: <b id="calc-share-v">30</b></span>
              <input type="range" id="calc-share" min="0" max="100" step="5" value="30"></label>
          </div>
          <div class="savings-calc-result" id="calc-result" aria-live="polite"></div>
          <p class="savings-calc-note">Расчёт по вашим цифрам. Не учтены эквайринг, ОФД и оплата своих курьеров — их вы платите и сейчас.</p>
        </div>
      </div>
    </section>

    <section class="landing-section" id="landing-demo">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Посмотрите сами, до&nbsp;регистрации</h2>
          <p class="landing-h2-sub">Скачайте кассу и нажмите «Демо». Откроется сеть из&nbsp;двух заведений с&nbsp;неделей
          истории: залы и&nbsp;брони, доставка на&nbsp;всех этапах, оплата онлайн, Яндекс&nbsp;Еда, экран кухни,
          модификаторы, отчёты и&nbsp;зарплата. Оставлять заявку и&nbsp;ждать звонка не&nbsp;придётся.</p>
        </div>
        <div class="demo-board">
          <div class="demo-downloads">
            <p class="demo-route"><span>Скачайте кассу</span>${LI.arrow}<span>нажмите «Демо»</span>${LI.arrow}<span>войдите по&nbsp;PIN-коду</span></p>
            <div class="demo-dl" data-platform="android">
              <div class="demo-dl-icon">${LI.tablet}</div>
              <div class="demo-dl-text"><b>Касса для Android</b><span>Планшет или телефон</span></div>
              <button class="btn btn-primary" id="f-landing-download-apk">${LI.download}<span>Скачать APK</span></button>
            </div>
            <div class="demo-dl" data-platform="windows">
              <div class="demo-dl-icon">${LI.monitor}</div>
              <div class="demo-dl-text"><b>Касса для Windows</b><span>Windows 10 и&nbsp;11, установка без прав администратора</span></div>
              <button class="btn btn-primary" id="f-landing-download-windows">${LI.download}<span>Скачать для Windows</span></button>
            </div>
            <div class="demo-dl demo-dl-guest" data-platform="guest">
              <div class="demo-dl-icon">${LI.phone}</div>
              <div class="demo-dl-text"><b>Приложение гостя</b><span>Android. Введите код демо с&nbsp;экрана входа кассы, вида&nbsp;<code>demo-ab12cd</code></span></div>
              <button class="btn btn-ghost" id="f-landing-download-guest-demo">${LI.download}<span>Скачать APK</span></button>
            </div>
            <p class="demo-hint" id="landing-demo-hint" hidden></p>
          </div>
          <div class="demo-pins-card">
            <div class="bill-head"><span>PIN-коды демо</span><span>Сотрудники</span></div>
            <div class="demo-pins-cols">
              ${[['Демо · Центр', ['1111', '2222', '3333', '111111']], ['Демо · Набережная', ['4444', '5555', '6666', '222222']]].map(([venue, pins]) => `
                <div>
                  <div class="demo-pins-venue">${venue}</div>
                  <ul class="bill-lines">
                    ${['Кальянщик', 'Официант', 'Бармен', 'Администратор'].map((role, i) =>
                      `<li><span>${role}</span><i aria-hidden="true"></i><b>${pins[i]}</b></li>`).join('')}
                  </ul>
                </div>`).join('')}
            </div>
            <p class="demo-pins-note">Касса при входе спросит точку: у каждой свои сотрудники, гости и бонусы общие.</p>
          </div>
        </div>
        <p class="demo-foot">Через 3 дня демо само возвращается в&nbsp;исходный вид. Та же касса подключается и&nbsp;к&nbsp;вашему
        заведению — по&nbsp;коду из&nbsp;личного кабинета.</p>
      </div>
    </section>

    <section class="landing-section landing-section-alt" id="landing-why">
      <div class="landing-inner">
        <div class="l-head l-head-row">
          <h2 class="landing-h2">Почему ZalPOS</h2>
          <p class="landing-h2-sub">Мы убрали то, что обычно мешает начать: заявки на&nbsp;демо, платное внедрение
          и&nbsp;доплаты за&nbsp;модули.</p>
        </div>
        <div class="risk-grid why-grid m-swipe">
          <div class="risk-item"><b>Демо без заявки</b><span>Скачали кассу, нажали «Демо», и&nbsp;через пару минут вы
            в&nbsp;работающем заведении. Ни&nbsp;звонка менеджера, ни&nbsp;выезда специалиста.</span></div>
          <div class="risk-item"><b>Приложение гостя в&nbsp;цене</b><span id="why-guest-app">Меню, заказ со&nbsp;стола, бронь и&nbsp;бонусы
            под вашим логотипом. Оно входит в&nbsp;тариф, отдельно мы его не&nbsp;продаём.</span></div>
          <div class="risk-item"><b>Переезд бесплатно</b><span>Меню, склад, техкарты и&nbsp;сотрудников из&nbsp;выгрузки прежней
            кассы перенесёт наш специалист. Если захотите сами&nbsp;— в&nbsp;обзоре каждый шаг показан анимацией.</span></div>
          <div class="risk-item"><b>Android и&nbsp;Windows вместе</b><span>Планшет в&nbsp;зале, телефон официанта
            и&nbsp;моноблок на&nbsp;баре работают в&nbsp;одной смене по&nbsp;одной подписке.</span></div>
          <div class="risk-item"><b>Данные под защитой</b><span>Каждое заведение видит только свои данные. Телефоны гостей
            хранятся в&nbsp;России, как требует 152-ФЗ. Оператор данных гостей у&nbsp;нас ZalPOS, поэтому вам не&nbsp;нужно
            подавать о&nbsp;них уведомления в&nbsp;Роскомнадзор. Резервная копия&nbsp;— каждый час, зашифрованная, в&nbsp;другом городе России.</span></div>
          <div class="risk-item"><b>Честная цена</b><span id="why-price">Фиксированная подписка: ни&nbsp;процента с&nbsp;выручки,
            ни&nbsp;платы за&nbsp;обновления. Сменили тариф&nbsp;— оплаченные дни пересчитаются, а&nbsp;не&nbsp;сгорят. Отключить автопродление
            можно в&nbsp;кабинете в&nbsp;любой момент.</span></div>
        </div>
      </div>
    </section>

    <section class="landing-section" id="landing-faq">
      <div class="landing-inner l-split">
        <div class="l-head">
          <h2 class="landing-h2">Частые вопросы</h2>
          <p class="small"><a class="l-arrow-link" href="#/faq">Все вопросы ${LI.arrow}</a></p>
        </div>
        <div class="faq-list">
          ${LANDING_FAQ_PREVIEW.map((item, i) => `
            <div class="faq-item" data-faq="preview-${i}">
              <div class="faq-question"><span>${esc(item.q)}</span><span class="faq-toggle" aria-hidden="true"></span></div>
              <div class="faq-answer">${esc(item.a)}</div>
            </div>
          `).join('')}
        </div>
      </div>
    </section>

    <section class="landing-section l-dark landing-cta-band">
      <div class="landing-inner landing-cta-inner">
        <h3>Первая смена в&nbsp;ZalPOS <em>уже сегодня</em></h3>
        <p>Регистрация по email, карта не нужна. А&nbsp;можно начать с&nbsp;демо: скачайте кассу, и&nbsp;через пару минут
        вы в&nbsp;работающем заведении.</p>
        <div class="landing-cta-buttons">
          <button class="btn" id="f-landing-cta-bottom">Попробовать бесплатно</button>
          <button class="btn landing-cta-ghost" id="f-landing-cta-demo">${LI.download} Скачать демо-кассу</button>
        </div>
      </div>
    </section>

    <div class="l-sticky" id="l-sticky" aria-hidden="true">
      <button class="btn btn-primary" id="f-landing-sticky-cta" tabindex="-1">Попробовать бесплатно</button>
      <button class="btn btn-ghost" id="f-landing-sticky-demo" tabindex="-1">Демо</button>
    </div>

    <footer class="landing-section landing-footer">
      <div class="landing-inner">
        ${siteFooterHtml()}
      </div>
    </footer>

  `;

  document.querySelectorAll('.landing-nav-links [data-scroll]').forEach((el) => {
    el.onclick = () => document.getElementById(el.dataset.scroll)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  });

  // Ссылка входа была просрочена/уже использована (см. boot()) — показываем
  // один раз прямо на лендинге, а не молчим о том, почему вход не сработал.
  if (state.authLinkError) {
    const el = $('f-landing-error');
    if (el) el.textContent = state.authLinkError;
    state.authLinkError = null;
  }

  const submit = async () => {
    const email = $('f-landing-email').value.trim();
    const errEl = $('f-landing-error');
    errEl.textContent = '';
    if (!email) { errEl.textContent = 'Введите email'; return; }
    if (!$('f-landing-agree')?.checked) { errEl.textContent = 'Нужно принять условия оферты'; return; }
    if (!$('f-landing-pd')?.checked) { errEl.textContent = 'Нужно согласие на обработку персональных данных — без него мы не сможем создать личный кабинет'; return; }
    $('f-landing-start').disabled = true;
    try {
      await recordOwnerInRussia(email);
      window.zalGoal?.('signup');
      await sendAuthEmail('signIn', email, () => sendSignInLinkToEmail(state.auth, email, {
        url: `${location.origin}${location.pathname}#/`,
        handleCodeInApp: true,
      }));
      window.localStorage.setItem('emailForSignIn', email);
      window.localStorage.setItem('offerAcceptedAt', new Date().toISOString());
      if (selectedPlanId) window.localStorage.setItem('selectedPlanId', selectedPlanId);
      screenEl().innerHTML = `
        <div class="brand">ZalPOS</div>
        <h1>Проверьте почту</h1>
        <p class="muted">Отправили ссылку для входа на <b>${esc(email)}</b>.
        Откройте письмо на этом же телефоне и перейдите по ссылке — она
        сразу откроет личный кабинет, без пароля.</p>
        <p class="small center muted" style="margin-top:20px">
          Уже есть аккаунт? <a href="#/login">Войти по паролю</a>
        </p>
      `;
    } catch (e) {
      errEl.textContent = authErrorMessage(e);
      $('f-landing-start').disabled = false;
    }
  };
  $('f-landing-start').onclick = submit;
  $('f-landing-email').addEventListener('keydown', (e) => { if (e.key === 'Enter') submit(); });
  if ($('f-landing-download-apk')) $('f-landing-download-apk').onclick = downloadPublicApk;
  if ($('f-landing-download-guest-demo')) $('f-landing-download-guest-demo').onclick = downloadGuestDemoApk;

  const scrollToEmail = () => {
    $('f-landing-email')?.scrollIntoView({ behavior: 'smooth', block: 'center' });
    $('f-landing-email')?.focus();
  };
  if ($('f-landing-cta-bottom')) $('f-landing-cta-bottom').onclick = scrollToEmail;
  if ($('f-landing-steps-cta')) $('f-landing-steps-cta').onclick = scrollToEmail;
  bindLandingRoles();
  bindLandingSticky(scrollToEmail);
  if ($('f-landing-hero-cta')) $('f-landing-hero-cta').onclick = scrollToEmail;
  if ($('f-landing-goto-demo')) {
    $('f-landing-goto-demo').onclick = () => $('landing-demo')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  }
  if ($('f-landing-cta-demo')) $('f-landing-cta-demo').onclick = (e) => { window.zalGoal?.('demo'); return downloadDemoForThisDevice(e); };
  if ($('f-landing-download-windows')) $('f-landing-download-windows').onclick = downloadWindowsDemo;
  suggestDemoPlatform();

  startHallDemo();
  document.querySelectorAll('.wrap.landing .feature-grid.m-swipe, .wrap.landing .why-grid.m-swipe').forEach(bindSwipeDots);
  if ($('f-landing-nav-cta')) $('f-landing-nav-cta').onclick = scrollToEmail;

  document.querySelectorAll('.faq-item').forEach((el) => {
    el.querySelector('.faq-question')?.addEventListener('click', () => el.classList.toggle('open'));
  });


  // Период оплаты и выбранный тариф переживают перезагрузку страницы.
  let landingPeriod = ['monthly', 'semiannual', 'yearly'].includes(window.localStorage.getItem('selectedBillingPeriod'))
    ? window.localStorage.getItem('selectedBillingPeriod') : 'monthly';
  let latestPlans = [];

  const renderPlanTable = () => {
    const box = $('landing-plan-table');
    if (!box) return;
    const rows = planTableRows(latestPlans);
    box.innerHTML = rows.length ? `<table class="plan-table">
      <thead><tr><th>Тариф</th><th>₽ в месяц</th><th>₽ за год</th><th>Устройств с кассой</th><th>Курьеров</th><th>ИИ</th><th>Доп. точка сети</th></tr></thead>
      <tbody>${rows.map((r) => `<tr><th scope="row">${esc(r.name)}</th><td>${esc(r.month)}</td><td>${esc(r.year)}</td>
        <td>${esc(r.devices)}</td><td>${esc(r.couriers)}</td><td>${esc(r.ai)}</td><td>${esc(r.extra)}</td></tr>`).join('')}</tbody>
    </table>` : '';
  };
  const renderCalc = () => {
    const out = $('calc-result');
    if (!out) return;
    const v = (id) => Number(($(id) || {}).value) || 0;
    const r = savingsEstimate({ tills: v('calc-tills'), currentMonthly: v('calc-current'), deliveryMonthly: v('calc-delivery'),
      commissionPct: v('calc-commission'), sharePct: v('calc-share') }, latestPlans);
    const rub = (n) => `${Math.round(n).toLocaleString('ru-RU')} ₽`;
    [['calc-tills-v', v('calc-tills')], ['calc-delivery-v', v('calc-delivery').toLocaleString('ru-RU')],
      ['calc-commission-v', v('calc-commission')], ['calc-share-v', v('calc-share')]].forEach(([id, t]) => { if ($(id)) $(id).textContent = String(t); });
    if (!r.plan) { out.innerHTML = '<p class="small muted">Тарифы загружаются…</p>'; return; }
    out.innerHTML = `
      <div class="calc-total"><span>Экономия за год</span><b>${r.totalYear > 0 ? rub(r.totalYear) : '0 ₽'}</b></div>
      <div class="calc-lines">
        <div><span>Подходящий тариф</span><b>${esc(r.plan.name || r.plan.id)} · ${rub(r.ourMonthly)}/мес</b></div>
        <div><span>Разница в подписке за год</span><b>${r.subscriptionYear >= 0 ? rub(r.subscriptionYear) : `−${rub(-r.subscriptionYear)}`}</b></div>
        <div><span>Комиссия, которую не отдадите агрегатору</span><b>${rub(r.commissionYear)}</b></div>
      </div>`;
  };
  ['calc-tills', 'calc-current', 'calc-delivery', 'calc-commission', 'calc-share'].forEach((id) => {
    const el = $(id);
    if (el) el.addEventListener('input', renderCalc);
  });

  const renderLandingPlans = () => {
    renderPlanTable();
    renderCalc();
    const plans = sellablePlans(latestPlans, false);
    const chainPlans = sellablePlans(latestPlans, true);
    const body = $('landing-plans');
    if (!body) return;
    // «Рекомендуем» — средний из трёх и больше, у двух — дорогой.
    const recommendedId = plans.length >= 3 ? plans[Math.floor(plans.length / 2)].id : plans.length === 2 ? plans[1].id : null;
    body.innerHTML = plans.length
      ? plans.map((p) => planCardHtml(p, { period: landingPeriod, selected: p.id === selectedPlanId, recommended: p.id === recommendedId,
        priorityRow: plans.some((x) => x.prioritySupport === true) })).join('')
      : '<p class="small muted">Тарифы скоро появятся.</p>';
    body.classList.toggle('three', plans.length === 3);
    centerSwipeCard(body, recommendedId ? body.querySelector(`[data-plan-card="${recommendedId}"]`) : null);
    bindSwipeDots(body);
    const chainBody = $('landing-chain-plans');
    if (chainBody) {
      chainBody.innerHTML = chainPlans.map((p) => planCardHtml(p, { period: landingPeriod, selected: p.id === selectedPlanId,
        priorityRow: chainPlans.some((x) => x.prioritySupport === true) })).join('');
      chainBody.classList.toggle('one', chainPlans.length === 1);
      if (chainBody.style.display !== 'none') bindSwipeDots(chainBody);
    }

    // Выгода за период — по лучшему тарифу; периода нет ни у одного — прячем кнопку.
    ['semiannual', 'yearly'].forEach((period) => {
      const all = [...plans, ...chainPlans];
      const best = Math.max(0, ...all.map((p) => planPeriodDiscount(p, period)));
      const label = document.querySelector(`[data-save="${period}"]`);
      if (label) label.textContent = best ? `−${best}%` : '';
      const btn = document.querySelector(`#landing-period-toggle [data-period="${period}"]`);
      if (btn) btn.style.display = all.some((p) => planPeriodPrice(p, period) > 0) ? '' : 'none';
    });
    document.querySelectorAll('#landing-period-toggle [data-period]').forEach((b) => {
      b.classList.toggle('active', b.dataset.period === landingPeriod);
    });

    // Первый экран, «Из чего складывается цена» и «Во всех тарифах» — только
    // из настоящих тарифов: на сайте не должно быть обещаний, которых в
    // тарифах нет.
    renderLandingFacts(plans, recommendedId, chainPlans);
    const trial = [...new Set(plans.map((p) => Number(p.trialDays) || 7))];
    const subEl = $('landing-pricing-sub');
    if (subEl && !subEl.dataset.chain) {
      subEl.textContent = trial.length === 1
        ? `${trial[0]} ${pluralDays(trial[0])} бесплатно на любом тарифе, карта для этого не нужна. Процент с продаж мы не берём.`
        : 'Пробный период есть на любом тарифе, карта для него не нужна. Процент с продаж мы не берём.';
    }
    bindPlanButtons();
  };

  const updateSkipTrialNote = () => {
    const note = $('f-landing-skip-trial-note');
    if (note) note.style.display = window.localStorage.getItem('skipTrial') === '1' ? 'block' : 'none';
  };
  // presetIsChain решает, откроется ли онбординг сразу с отметкой «Это сеть».
  const selectLandingPlan = (id, { isChain, buyNow }) => {
    selectedPlanId = id;
    window.localStorage.setItem('selectedPlanId', selectedPlanId);
    window.localStorage.setItem('selectedBillingPeriod', landingPeriod);
    if (isChain) window.localStorage.setItem('presetIsChain', '1');
    else window.localStorage.removeItem('presetIsChain');
    // Выбрали тариф с пробным периодом — сбрасываем «Купить сразу» от
    // другого тарифа, иначе после регистрации неожиданно откроется оплата.
    if (buyNow) window.localStorage.setItem('skipTrial', '1');
    else window.localStorage.removeItem('skipTrial');
    renderLandingPlans();
    updateSkipTrialNote();
    $('f-landing-email')?.scrollIntoView({ behavior: 'smooth', block: 'center' });
  };
  function bindPlanButtons() {
    document.querySelectorAll('.f-landing-plan-pick').forEach((el) => {
      el.onclick = () => selectLandingPlan(el.dataset.id, { isChain: false, buyNow: false });
    });
    document.querySelectorAll('.f-landing-plan-buy').forEach((el) => {
      el.onclick = () => selectLandingPlan(el.dataset.id, { isChain: false, buyNow: true });
    });
    document.querySelectorAll('.f-landing-chain-plan-pick').forEach((el) => {
      el.onclick = () => selectLandingPlan(el.dataset.id, { isChain: true, buyNow: false });
    });
    document.querySelectorAll('.f-landing-chain-plan-buy').forEach((el) => {
      el.onclick = () => selectLandingPlan(el.dataset.id, { isChain: true, buyNow: true });
    });
  }

  document.querySelectorAll('#landing-period-toggle [data-period]').forEach((btn) => {
    btn.onclick = () => {
      landingPeriod = btn.dataset.period;
      try { window.localStorage.setItem('selectedBillingPeriod', landingPeriod); } catch (_) {}
      renderLandingPlans();
    };
  });

  // Переключатель «Одно заведение / Сеть» — только если есть тарифы сети.
  const SINGLE_SUB_FALLBACK = 'Пробный период есть на любом тарифе, карта для него не нужна. Процент с продаж мы не берём.';
  const CHAIN_SUB = 'Для нескольких точек одного владельца. Кабинет, оплата и бонусы гостей общие, а точку гость выбирает в приложении.';
  const setMode = (mode) => {
    const toggle = $('landing-pricing-toggle');
    toggle?.querySelectorAll('.landing-pricing-toggle-btn').forEach((btn) => {
      btn.classList.toggle('active', btn.dataset.mode === mode);
    });
    [['landing-plans', 'single'], ['landing-chain-plans', 'chain']].forEach(([id, m]) => {
      const box = $(id);
      if (!box) return;
      box.style.display = mode === m ? '' : 'none';
      // Точки ленты на телефоне — вместе с ней.
      const dots = box.nextElementSibling;
      if (dots?.classList.contains('m-dots')) dots.style.display = mode === m ? '' : 'none';
      if (mode === m && m === 'chain') bindSwipeDots(box);
    });
    const subEl = $('landing-pricing-sub');
    if (subEl) {
      if (mode === 'chain') {
        subEl.dataset.chain = '1';
        subEl.textContent = CHAIN_SUB;
      } else {
        delete subEl.dataset.chain;
        subEl.textContent = SINGLE_SUB_FALLBACK;
        renderLandingPlans();
      }
    }
  };
  $('landing-pricing-toggle')?.querySelectorAll('.landing-pricing-toggle-btn').forEach((btn) => {
    btn.onclick = () => setMode(btn.dataset.mode);
  });

  let modeSet = false;
  // Лендинг рисуется раньше, чем откроется база (медленная связь, VPN):
  // подписку на тарифы ставим, когда база готова, и только пока лендинг на
  // экране; не открылась за 40 с — честная надпись вместо упавшего скрипта.
  const plansBox = $('landing-plans');
  const watchPlans = (tries = 0) => {
    if (!plansBox || !document.body.contains(plansBox)) return;
    if (!state.db) {
      if (tries < 130) { setTimeout(() => watchPlans(tries + 1), 300); return; }
      plansBox.innerHTML = '<p class="small muted">Тарифы не загрузились — нет связи с сервером. Проверьте интернет (или выключите VPN) и обновите страницу.</p>';
      return;
    }
    subscribePlans();
  };
  const subscribePlans = () => sub(onSnapshot(collection(state.db, 'plans'), (snap) => {
    latestPlans = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    const hasChain = sellablePlans(latestPlans, true).length > 0;
    const toggle = $('landing-pricing-toggle');
    if (toggle) toggle.style.display = hasChain ? '' : 'none';
    renderLandingPlans();
    // Выбирал тариф сети раньше — сразу открываем эту вкладку.
    if (!modeSet) {
      modeSet = true;
      setMode(hasChain && window.localStorage.getItem('presetIsChain') === '1' ? 'chain' : 'single');
    }
    updateSkipTrialNote();
  }, () => {
    const body = $('landing-plans');
    if (body) body.innerHTML = '<p class="small muted">Тарифы недоступны.</p>';
  }));
  watchPlans();
}

// ---------- ПУБЛИЧНЫЕ СТРАНИЦЫ (оферта, конфиденциальность, статус, FAQ) ----------
// Доступны по прямой ссылке и без входа — см. PUBLIC_ROUTES выше.

// Подвал сайта — один и тот же на главной, в документах, статусе и FAQ:
// колонки «Продукт / Документы / Доверие» без подчёркнутых ссылок.
// Реквизиты Исполнителя (ИП, ИНН, ОГРНИП, email) — в оферте (раздел 14)
// и политике конфиденциальности; отдельной строкой их не дублируем.
function siteFooterHtml({ home = false, top: topHtml = '', extraDocs = '' } = {}) {
  const loggedIn = !!state.auth?.currentUser;
  const top = topHtml || (home
    ? `<a class="l-footer-back" href="#/">← На главную</a>`
    : loggedIn ? `<a class="l-footer-back" href="#/">В личный кабинет →</a>`
      : `<p class="small muted">Уже есть аккаунт? <a class="l-footer-back" href="#/login">Войти по паролю</a></p>`);
  return `
        <div class="l-footer-top">
          <a class="landing-logo" href="#/"><img class="landing-logo-icon" src="/icon-192.png" alt="" width="30" height="30" loading="lazy">Zal<span>POS</span></a>
          ${top}
        </div>
        <nav class="l-footer-cols" aria-label="Разделы сайта">
          <div><div class="l-footer-h">Продукт</div>
            <a href="/podpiska/">Что входит в подписку</a><a href="/vozmozhnosti/">Все возможности</a><a href="/integracii/">Интеграции</a><a href="/guide/">Инструкция</a><a href="/blog/">Блог</a><a href="/faq/">Частые вопросы</a><a href="#/status">Статус сервиса</a></div>
          <div><div class="l-footer-h">Для кого</div>
            <a href="/dlya/kalyannoy/">Для кальянной</a><a href="/dlya/kofeyni/">Для кофейни</a><a href="/dlya/bara/">Для бара</a><a href="/dlya/restorana/">Для ресторана</a><a href="/dlya/dostavki/">Для доставки</a><a href="/pereezd/">Переезд на ZalPOS</a></div>
          <div><div class="l-footer-h">Документы</div>
            <a href="#/legal/offer">Оферта</a><a href="#/legal/payment">Оплата и возврат</a><a href="#/legal/privacy">Конфиденциальность</a>${extraDocs}<a href="#" data-cookie-settings hidden>Настройки cookie</a></div>
          <div><div class="l-footer-h">Доверие</div>
            <span>${DATA_IN_RF && AUTH_IN_RF ? 'Вход и все данные — на серверах в России (152-ФЗ)' : 'Персональные данные первично записываются на сервер в России (152-ФЗ)'}</span><span>Реквизиты исполнителя — в оферте, раздел 14</span></div>
        </nav>
        <p class="small muted l-footer-pay">${PAYMENT_METHODS_TEXT}</p>`;
}

// Платёжный сервис и способы оплаты — для оферты, подвала и страницы
// «Оплата и возврат» (их проверяет модерация Робокассы). Если сменится
// провайдер (BILLING_PROVIDER на сервере), поправить здесь.
const PAYMENT_SERVICE = 'Robokassa (Робокасса)';
const PAYMENT_METHODS_TEXT = 'Оплата банковскими картами «Мир», Visa, Mastercard и через СБП — платёжный сервис Robokassa';

// Реквизиты владельца платформы (Безопасность → Платформа → «Реквизиты»).
let legalCache = null;
async function loadPlatformLegal() {
  if (legalCache) return legalCache;
  try {
    const d = await getDoc(doc(state.db, 'platformConfig', 'legal'));
    legalCache = d.exists() ? d.data() : {};
  } catch (_) {
    legalCache = {};
  }
  return legalCache;
}

// ФИО из выписки ЕГРИП приходит заглавными и с «ИНДИВИДУАЛЬНЫЙ
// ПРЕДПРИНИМАТЕЛЬ» в начале — приводим к виду для документов (full) и
// подвала (short, «ИП Иванов Иван Иванович»). Организация — как записана.
function legalParty(l) {
  const raw = String(l.fullName || '').trim();
  const isOrg = !/^ИП\s|индивидуальн/i.test(raw) && (l.ogrnip || '').length === 13;
  if (isOrg) return { isOrg, full: raw, short: raw };
  let name = raw.replace(/^(ИП|индивидуальный\s+предприниматель)\s+/i, '').trim();
  if (name === name.toUpperCase()) {
    name = name.toLowerCase().replace(/(^|[\s\-.])([a-zа-яё])/g, (m, p, c) => p + c.toUpperCase());
  }
  return { isOrg, full: `Индивидуальный предприниматель ${name}`, short: `ИП ${name}` };
}

/** Как выдаётся чек: самозанятый — из «Мой налог» (422-ФЗ), иначе —
 *  кассовый чек по 54-ФЗ. */
function receiptRuleText(l) {
  return l && l.taxRegime === 'npd'
    ? 'Исполнитель применяет специальный налоговый режим «Налог на профессиональный доход» (Федеральный закон № 422-ФЗ) и не является плательщиком НДС. Чек формируется в приложении «Мой налог» и направляется в электронной форме на email Заказчика: при оплате картой — сразу, на физическое лицо; при оплате по счёту индивидуальным предпринимателем или организацией — с указанием ИНН покупателя, не позднее 9-го числа месяца, следующего за месяцем оплаты (ст. 14 Федерального закона № 422-ФЗ); ссылка на такой чек появляется и в личном кабинете.'
    : 'При оплате картой или через СБП формируется кассовый чек в соответствии с Федеральным законом № 54-ФЗ и направляется в электронной форме на email Заказчика. При оплате по счёту с расчётного счёта индивидуального предпринимателя или организации кассовый чек не применяется (п. 9 ст. 2 Федерального закона № 54-ФЗ): основанием для учёта служат счёт и акт, которые формируются в личном кабинете.';
}

async function fillLegalRequisites() {
  const l0 = await loadPlatformLegal();
  document.querySelectorAll('.legal-receipt').forEach((node) => { node.textContent = receiptRuleText(l0); });
  document.querySelectorAll('.legal-contacts').forEach((node) => {
    const c = [l0.email ? `email: ${l0.email}` : '', l0.phone ? `телефон: ${l0.phone}` : ''].filter(Boolean).join(', ');
    if (c) node.textContent = c;
  });
  const el = $('legal-requisites');
  if (!el) return;
  const l = l0;
  if (!l.fullName) return;
  const v = (x) => esc(x || '—');
  const party = legalParty(l);
  const who = esc(party.full)
    + (l.taxRegime === 'npd' ? ', применяющий специальный налоговый режим «Налог на профессиональный доход»' : '');
  // По строке на реквизит — в одном абзаце номера счетов и адрес рвались
  // посреди строки, и нужное было трудно найти глазами.
  const lines = el.dataset.kind === 'privacy'
    ? [
        who,
        `${party.isOrg ? 'ОГРН' : 'ОГРНИП'}: ${v(l.ogrnip)}`,
        `ИНН: ${v(l.inn)}`,
        `Адрес: ${v(l.address)}`,
        // Номер в реестре — только когда он есть: строка с прочерком
        // выглядела как недоделанная.
        ...(l.rknNumber ? [`Номер в реестре операторов персональных данных Роскомнадзора: ${v(l.rknNumber)}`] : []),
        `Email для обращений по вопросам персональных данных: ${v(l.email)}`,
      ]
    : [
        who,
        `${party.isOrg ? 'ОГРН' : 'ОГРНИП'}: ${v(l.ogrnip)}`,
        `ИНН: ${v(l.inn)}`,
        `Адрес места жительства и для корреспонденции: ${v(l.address)}`,
        `Расчётный счёт: ${v(l.bankAccount)}`,
        `Банк: ${v(l.bankName)}`,
        `БИК: ${v(l.bik)}`,
        `Корреспондентский счёт: ${v(l.corrAccount)}`,
        `Email для претензий: ${v(l.email)}`,
        ...(l.phone ? [`Телефон: ${v(l.phone)}`] : []),
      ];
  el.innerHTML = lines.join('<br>');
}

function publicPageWrapHtml(title, bodyHtml) {
  return `
    <div class="brand">ZalPOS</div>
    <h1>${esc(title)}</h1>
    ${bodyHtml}
    <footer class="site-footer">${siteFooterHtml({ home: true })}</footer>
  `;
}

function legalSection(title, paragraphs) {
  return `<h2>${title}</h2>${paragraphs.map((p) => `<p class="small muted">${p}</p>`).join('')}`;
}

// Редакция № 2 — вход через Firebase Authentication (Google, США). С дня
// включения своего входа платформы (сервер сообщает дату, /db/status →
// authSince) действует редакция № 3: вход на сервере в РФ, новые данные за
// рубеж не передаются. Номер редакции пишется в отметки о согласиях.
let LEGAL_EDITION = 'Редакция № 2 от 24 октября 2026 г.';
/** Вход на своём сервере (а не Firebase) — по ответу сервера при запуске. */
let AUTH_IN_RF = false;
/** Сервер сообщил, что вход свой (даже если дату включения он не знает). */
let AUTH_OWN = false;
/** Данные заведений на своём сервере (а не в Cloud Firestore). */
let DATA_IN_RF = false;
/** В Google ещё остались копии с прежних версий (Firestore, учётные записи
 *  Firebase) — по ответу сервера; пока он не сообщил обратное, считаем, что да. */
let LEGACY_GOOGLE = true;
function applyLegalMode(status) {
  DATA_IN_RF = status?.backend === 'local';
  LEGACY_GOOGLE = status?.legacyGoogle !== false;
  const since = status?.auth === 'own' && status.authSince ? new Date(status.authSince) : null;
  AUTH_IN_RF = !!since && !Number.isNaN(since.getTime());
  AUTH_OWN = status?.auth === 'own';
  if (AUTH_IN_RF) {
    // № 4 (9 ноября 2026 г.) — отдельное согласие гостей на подарки и
    // предложения, «Вернуть гостя». № 5 (11 ноября 2026 г.) — курьеры и
    // приложение курьера, точка гостя для доставки, службы доставки,
    // карты. № 6 (12 ноября 2026 г.) — свободные курьеры (отменены). № 7
    // (13 ноября 2026 г.) — курьеров подключает только заведение (в пределах
    // тарифа), вход курьера по почте и коду с согласием-ПЭП. № 8 (13 ноября
    // 2026 г.) — оператор данных курьера — заведение, платформа — по его
    // поручению; курьер сам удаляет данные и отзывает согласие в приложении.
    // № 9 (14 ноября 2026 г.) — карты и маршруты свои (OpenStreetMap, сервер
    // в РФ), сторонним сервисам — только по нажатию «Открыть в …».
    // № 10 (20 ноября 2026 г.) — уведомление за 3 дня до каждого
    // автосписания подписки (поправки ЗоЗПП о подписках с 01.03.2026),
    // возврат за неиспользованные дни физлицу-потребителю на «Оплата и возврат».
    // Свой вход включили позже — от его даты.
    // № 11 (дата из metrika.js) — Яндекс Метрика на публичных страницах сайта
    // по согласию на cookie. Пока счётчик не включён, действует № 10.
    const ed7 = new Date('2026-11-20T00:00:00+03:00');
    const ed11 = METRIKA_ON() ? new Date(`${window.ZalMetrika.since}T00:00:00+03:00`) : null;
    const base = ed11 && !Number.isNaN(ed11.getTime()) && ed11 >= ed7 ? ed11 : ed7;
    const from = since > base ? since : base;
    LEGAL_EDITION = `Редакция № ${base === ed7 ? 10 : 11} от ${from.toLocaleDateString('ru-RU', { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'Europe/Moscow' })}`;
  }
}
/** Яндекс Метрика включена (metrika.js: номер счётчика и дата включения). */
function METRIKA_ON() { return !!(window.ZalMetrika && window.ZalMetrika.id && window.ZalMetrika.since); }
const xborderConsentHtml = () => (AUTH_IN_RF || AUTH_OWN ? '' : ', в том числе на их трансграничную передачу');

/** Условия «Приведи коллегу» — отдельная страница, не меняет оферту. */
function screenReferralTerms() {
  screenEl().innerHTML = publicPageWrapHtml('Приведи коллегу', `
    <div class="card">
      ${legalSection('Условия акции «Приведи коллегу»', [
        'Организатор — исполнитель по публичной оферте ZalPOS (реквизиты — в оферте, раздел 14). Участник — владелец заведения или сети с действующей учётной записью в ZalPOS.',
        'Участник делится персональной ссылкой из кабинета (раздел «Оплата»). Приглашённым считается новое заведение или сеть, созданные по этой ссылке в течение 30 дней после перехода и принадлежащие другому владельцу. Пригласить себя, своё другое заведение или точку своей сети нельзя.',
        'После первой оплаты подписки приглашённым (тестовые платежи и бесплатные периоды не считаются) участник получает 30 календарных дней пользования своим тарифом бесплатно: они добавляются к пробному или оплаченному сроку, а если подписка не действует — к следующему оплаченному сроку.',
        'Бонус за одно приглашённое заведение выдаётся один раз. Всего участник может получить не больше 12 месяцев по этой акции. Бесплатные дни не обмениваются на деньги и не возвращаются при отказе от подписки; приглашённый получает обычные условия тарифа.',
        'Участник рассылает ссылку только тем, кто согласен её получить, — без массовых рассылок и без указания ZalPOS как отправителя. При злоупотреблениях (фиктивные заведения, накрутка) организатор вправе не выдать или отменить бонус.',
        'Организатор вправе изменить или прекратить акцию, опубликовав новые условия на этой странице; уже начисленные дни сохраняются.',
      ])}
    </div>
  `);
}

function screenLegalOffer() {
  screenEl().innerHTML = publicPageWrapHtml('Публичная оферта', `
    <p class="small muted">${LEGAL_EDITION} Договор-оферта на предоставление права использования программного комплекса ZalPOS (ст. 435, 437 ГК РФ).</p>
    <div class="card">
      ${legalSection('1. Термины', [
        '<b>Исполнитель</b> — индивидуальный предприниматель, правообладатель и оператор Платформы (реквизиты — раздел 14). <b>Платформа</b> — программный комплекс ZalPOS: личный кабинет, кассовое приложение для Android и Windows, гостевое приложение и веб-страницы заведений. <b>Заказчик</b> — физическое лицо, индивидуальный предприниматель или юридическое лицо, акцептовавшее оферту. <b>Заведение</b> — объект общественного питания Заказчика (кафе, ресторан, бар, лаунж и т. п.), созданный в личном кабинете. <b>Тариф</b> — объём функций, лимиты и стоимость, опубликованные в личном кабинете. <b>Гость</b> — посетитель Заведения, пользующийся гостевым приложением или чьи данные вносит персонал Заказчика.',
      ])}
      ${legalSection('2. Акцепт и заключение договора', [
        'Оферта адресована лицам, использующим Платформу для работы заведений общественного питания. Акцептом является регистрация личного кабинета с отметкой о согласии с офертой и Политикой обработки персональных данных, а также оплата Тарифа. Договор заключён с момента акцепта и действует до расторжения (раздел 11).',
        'Сторона договора по каждому оплаченному периоду определяется способом оплаты (раздел 5): при оплате банковской картой или через Систему быстрых платежей Заказчиком выступает физическое лицо, производящее оплату от своего имени; при оплате по счёту — индивидуальный предприниматель или юридическое лицо, указанные в счёте. Лицо, действующее от имени юридического лица или индивидуального предпринимателя, подтверждает свои полномочия.',
      ])}
      ${legalSection('3. Предмет договора', [
        'Исполнитель предоставляет Заказчику простую (неисключительную) лицензию на использование Платформы по модели SaaS (удалённый доступ через сеть Интернет) на территории всего мира на срок оплаченного периода, в объёме выбранного Тарифа. Заказчик не вправе модифицировать, декомпилировать Платформу и создавать производные продукты.',
        'Функции Платформы, включая учёт заказов и оплат, карту зала, склад, бронирование, программу лояльности, учёт смен и зарплаты, гостевое приложение и отчёты, определяются Тарифом. Исполнитель вправе развивать Платформу, не уменьшая объём функций оплаченного периода.',
        'Порядок оказания услуги: доступ к Платформе в объёме оплаченного Тарифа открывается автоматически в личном кабинете на сайте https://zalpos.ru сразу после подтверждения оплаты платёжным сервисом; приложения скачиваются в личном кабинете. Материальные носители не передаются, доставка не осуществляется. Право использования считается предоставленным в момент открытия доступа.',
      ])}
    </div>
    <div class="card">
      ${legalSection('4. Пробный период', [
        'При первой регистрации предоставляется бесплатный пробный период, длительность которого указана в карточке Тарифа. Платёжные данные для пробного периода не требуются. По его окончании доступ приостанавливается до оплаты. Исполнитель вправе не предоставлять повторный пробный период тому же лицу или Заведению.',
      ])}
      ${legalSection('5. Стоимость, порядок оплаты и чеки', [
        `Стоимость указана в Тарифе в рублях РФ и опубликована на сайте https://zalpos.ru и в личном кабинете; оплата — авансом за месяц, полгода или год. Оплата принимается через платёжный сервис ${PAYMENT_SERVICE} банковскими картами «Мир», Visa, Mastercard, через Систему быстрых платежей и другими способами, доступными на странице оплаты. Данные карты вводятся на защищённой странице платёжного сервиса; Исполнитель их не получает и не хранит.`,
        'Индивидуальные предприниматели и юридические лица оплачивают по счёту, выставленному в личном кабинете, переводом с расчётного счёта; через платёжный сервис принимаются только платежи физических лиц. Оплата по счёту — авансовая; доступ продлевается после поступления денежных средств на расчётный счёт Исполнителя (обычно 1–3 рабочих дня). Счёт действителен 10 банковских дней.',
        '<span class="legal-receipt">Чек об оплате направляется в электронной форме на email Заказчика в порядке, установленном законодательством РФ.</span> При оплате картой или через СБП чек подтверждает оплату и предоставление доступа, акты не составляются. При оплате по счёту после поступления денежных средств Исполнитель формирует в личном кабинете акт о предоставлении права использования за оплаченный период; акт можно распечатать и подписать со стороны Заказчика. Если Заказчик в течение 5 рабочих дней со дня формирования акта не направил мотивированных возражений, право использования считается предоставленным надлежащим образом, а акт — принятым.',
        'Автопродление включается только отдельной отметкой Заказчика перед оплатой. При включённом автопродлении Заказчик поручает списывать оплату очередного периода по действующей цене Тарифа с карты, которой произведена оплата; автопродление отключается в личном кабинете в любой момент. Не позднее чем за 3 дня до каждого автоматического списания Исполнитель направляет на email Заказчика уведомление о сумме и дате списания со ссылкой, где отключить автопродление; без такого уведомления списание не производится. После отключения автопродления списания не производятся. Исполнитель вправе изменять стоимость Тарифов, уведомив Заказчика не менее чем за 30 дней; изменение не распространяется на оплаченный период.',
        'При неоплате очередного периода доступ ко всем приложениям Заведения приостанавливается; данные сохраняются 10 календарных дней, после чего могут быть удалены безвозвратно.',
      ])}
    </div>
    <div class="card">
      ${legalSection('6. Права и обязанности сторон', [
        'Исполнитель обязуется: обеспечивать работоспособность Платформы; заблаговременно сообщать о плановых работах; оказывать техническую поддержку в личном кабинете и по email; обеспечивать конфиденциальность и безопасность данных Заказчика.',
        'Заказчик обязуется: использовать Платформу по назначению и в соответствии с законодательством РФ; обеспечивать сохранность доступа к личному кабинету и кодов приглашения устройств; своевременно вносить оплату; соблюдать раздел 7 при работе с персональными данными Гостей и работников. Согласия Гостей Платформа получает от имени Исполнителя; согласия своих работников, когда они требуются законом, получает Заказчик.',
        'Заказчик самостоятельно отвечает за содержание меню, цен, акций, скидок, программы лояльности, публикаций и рассылок Заведения и их соответствие законодательству, в том числе Федеральному закону № 15-ФЗ (ограничения оборота табачной и никотинсодержащей продукции), Федеральному закону «О рекламе» (рассылки — только с предварительного согласия получателя) и Федеральному закону № 54-ФЗ. По умолчанию Платформа не применяет скидки и бонусы к позициям табачной и никотинсодержащей продукции; отключая это ограничение, Заказчик подтверждает, что такие позиции не содержат табака и никотина, и принимает ответственность на себя.',
        'Платформа не является контрольно-кассовой техникой. Для выдачи кассовых чеков Гостям Заказчик использует собственную зарегистрированную ККТ, договор с оператором фискальных данных и, при необходимости, договор эквайринга; Платформа обеспечивает техническое подключение к ним.',
      ])}
    </div>
    <div class="card">
      ${legalSection('7. Персональные данные', [
        '<b>7.1. Гости.</b> Оператором персональных данных Гостей, обрабатываемых в Платформе (имя, номер телефона, день и месяц рождения, адрес доставки, сведения о бронированиях, заказах, посещениях, бонусах и отзывах), является Исполнитель: он определяет цели обработки — предоставление Гостям бронирования, заказов, доставки и программы лояльности в заведениях, работающих на Платформе, — состав данных и действия с ними. Заказчик в отношении этих данных оператором не является и не обязан уведомлять Роскомнадзор об их обработке.',
        '<b>7.2. Поручение Заказчику.</b> Исполнитель поручает Заказчику (ч. 3 ст. 6 Федерального закона № 152-ФЗ) обработку персональных данных Гостей только в Платформе и только для обслуживания Гостей в Заведении: просмотр, запись, уточнение, использование (связь с Гостем по брони и заказу, выдача и доставка заказа, начисление и списание бонусов), удаление. Заказчик обязуется: допускать к данным только своих работников, которым они нужны для работы, под их личными PIN-кодами; соблюдать конфиденциальность и не передавать данные третьим лицам; не копировать и не выгружать их из Платформы и не использовать в других целях, в том числе для рекламных рассылок; вносить имена, телефоны и адреса Гостей только в Платформу (первичная запись — в базу данных на территории РФ, ч. 5 ст. 18 Федерального закона № 152-ФЗ); принимать меры по ст. 18.1 и 19 этого закона — ознакомить работников с требованиями к обработке персональных данных, не оставлять кассу без присмотра и не сообщать PIN-коды посторонним; не позднее 24 часов сообщать Исполнителю об инцидентах с данными и о запросах Гостей об их данных. Обрабатывая данные Гостей вне Платформы или в собственных целях, Заказчик становится их самостоятельным оператором и отвечает за такую обработку сам.',
        '<b>7.3. Работники.</b> Оператором персональных данных работников Заказчика (имя, должность, время смен, сведения для расчёта зарплаты, PIN-код в защищённом виде), в том числе курьеров Заказчика (имя, адрес электронной почты, номер телефона, вид транспорта, местоположение телефона во время смены в приложении курьера, поездки и принятые у Гостей суммы, сведения о согласии курьера), является Заказчик как работодатель или заказчик их услуг. Акцептуя оферту, Заказчик поручает Исполнителю их обработку (ч. 3 ст. 6 Федерального закона № 152-ФЗ) в целях исполнения договора: запись, систематизацию, накопление, хранение, уточнение, извлечение, использование, блокирование, удаление и уничтожение.',
        '<b>7.4. Обязанности Исполнителя.</b> Соблюдать конфиденциальность данных, принимать меры защиты по ст. 19 Федерального закона № 152-ФЗ, записывать имена, телефоны и адреса Гостей и имена работников в базу данных на территории РФ и хранить их там, уведомлять Заказчика об инцидентах с данными его работников не позднее 24 часов с момента выявления и по окончании договора удалять данные в сроки раздела 5.',
        (DATA_IN_RF
          ? '<b>7.5. Хранение только в РФ.</b> Имена, телефоны и адреса Гостей и имена работников всех Заведений хранятся только на сервере в РФ; данные Заведений для синхронизации устройств (меню, заказы, суммы, идентификаторы) — на том же сервере Исполнителя в РФ; резервные копии — в зашифрованном виде в хранилище в РФ (ключ шифрования — только у Исполнителя). Персональные данные'
          : '<b>7.5. Хранение только в РФ.</b> Имена, телефоны и адреса Гостей и имена работников всех Заведений хранятся только на сервере в РФ; в зарубежную облачную инфраструктуру, используемую для синхронизации устройств, передаются лишь обезличенные данные (меню, заказы, суммы, идентификаторы). Персональные данные')
          + ' Гостей и работников Заказчика за пределы РФ не передаются.'
          + (LEGACY_GOOGLE ? ' Копии, сохранившиеся в зарубежной инфраструктуре с прежних версий Платформы, Исполнитель сам переносит в РФ и удаляет оттуда.' : ''),
        '<b>7.6. Роскомнадзор.</b> Об обработке персональных данных Гостей в Платформе Роскомнадзор уведомляет Исполнитель как их оператор. Использование Платформы не требует от Заказчика уведомления о трансграничной передаче: её нет, пока Заказчик сам не включит показ своего курьера на карте в чате чат-бота в мессенджере (раздел «Доставка», по умолчанию выключено) — тогда координаты курьера уходят на серверы мессенджера за пределами РФ, и согласие курьера и уведомление Роскомнадзора по ст. 12 Федерального закона № 152-ФЗ — на Заказчике. Обязанность работодателя уведомить Роскомнадзор об обработке персональных данных своих работников (ст. 22 Федерального закона № 152-ФЗ) существует у Заказчика независимо от использования Платформы; памятка с готовым текстом — в личном кабинете.',
        '<b>7.7. ИИ-помощники</b> подключаются Заказчиком по собственному желанию с ключом выбранного им провайдера ИИ; договор с провайдером заключает Заказчик. Исполнитель передаёт провайдеру только сведения, нужные для ответа, без телефонов и email Гостей; имена Гостей — первой буквой, работников — условными обозначениями.',
        '<b>7.8. Подарки и предложения Гостям («Вернуть гостя»).</b> По поручению Заказчика Исполнитель показывает в приложении Заведения сообщения и начисляет бонусы Гостям, которые давно не приходили. Сообщения получают только Гости, давшие Исполнителю отдельное согласие на получение рекламы (ст. 18 Федерального закона «О рекламе»); Гость отказывается от них в профиле приложения, и направление прекращается сразу. Содержание сообщений и размер подарка определяет Заказчик как рекламодатель и отвечает за их соответствие законодательству; Платформа не принимает тексты с упоминанием табачной, никотинсодержащей и алкогольной продукции и ссылок. Исполнитель не передаёт Заказчику сведения о том, кто из Гостей получил сообщение, — только общие цифры.',
        '<b>7.9. Курьеры и приложение курьера.</b> Курьеров Заказчик подключает сам в личном кабинете (раздел «Доставка» → «Курьеры») в пределах числа активных курьеров по Тарифу; самостоятельной регистрации курьеров в Платформе нет, курьер видит заказы только Заведения, которое его подключило. Курьер входит в приложение курьера по адресу электронной почты и одноразовому коду из письма и при входе подписывает простой электронной подписью (ст. 5 Федерального закона от 06.04.2011 № 63-ФЗ) согласие с условиями использования приложения и согласие Заказчику на обработку своих персональных данных, в том числе на передачу местоположения во время смены; запись о согласии (дата и время, IP-адрес, адрес почты, редакция условий) хранится в Платформе. Оператором персональных данных курьеров является Заказчик; Исполнитель обрабатывает их только по поручению Заказчика (ч. 3 ст. 6 Федерального закона № 152-ФЗ) для работы Платформы, с соблюдением конфиденциальности и мер защиты, и с курьерами в договорных или иных отношениях не состоит. Курьер может сам в любой момент удалить свои данные и отозвать согласие кнопкой в приложении курьера — тогда его имя, почта, телефон и запись о согласии стираются, в истории поездок остаётся только номер курьера. Условия работы и оплаты курьера устанавливает Заказчик по договору с курьером (трудовому или гражданско-правовому); Исполнитель не является работодателем или заказчиком курьера, не оказывает услуги доставки, не принимает оплату от Гостей, не производит выплат курьерам и не рассматривает споры между Заказчиком и курьером. Заказчик отвечает за наличие договора с курьером и за то, что указанный адрес почты принадлежит курьеру, и своевременно блокирует доступ курьера, с которым прекращены отношения (блокировка действует сразу и освобождает место в лимите Тарифа). Наличные и оплату картой у двери курьер принимает от имени Заказчика; применение контрольно-кассовой техники при расчётах с Гостем — обязанность Заказчика.',
        'Обработка персональных данных самого Заказчика и его представителей осуществляется по Политике обработки персональных данных, опубликованной на сайте.',
      ])}
      ${legalSection('8. Интеллектуальная собственность и данные Заказчика', [
        'Исключительные права на Платформу, её программный код, интерфейс и обозначение ZalPOS принадлежат Исполнителю. Данные, внесённые Заказчиком (меню, склад, продажи, смены и т. д.), принадлежат Заказчику; Исполнитель использует их только для исполнения договора. До удаления данных Заказчик вправе запросить их выгрузку через поддержку — без персональных данных Гостей, которые обрабатываются по разделу 7.',
      ])}
    </div>
    <div class="card">
      ${legalSection('9. Ответственность', [
        'Стороны несут ответственность в соответствии с законодательством РФ. Исполнитель не отвечает за перерывы в работе, вызванные сбоями сетей связи, оборудования Заказчика или инфраструктуры сторонних провайдеров, а также за косвенные убытки и упущенную выгоду Заказчика. Совокупная ответственность Исполнителя ограничена суммой, уплаченной Заказчиком за последние 3 месяца.',
      ])}
      ${legalSection('10. Обстоятельства непреодолимой силы', [
        'Стороны освобождаются от ответственности за неисполнение обязательств вследствие обстоятельств непреодолимой силы, в том числе решений органов власти, массовых сбоев сети Интернет, хостинг-провайдеров и центров обработки данных, не зависящих от воли сторон.',
      ])}
      ${legalSection('11. Срок действия, расторжение и возврат денежных средств', [
        'Договор действует до расторжения. Заказчик вправе расторгнуть его в любой момент, отказавшись от продления; оплаченный период используется до конца, возврат за неиспользованные дни не производится, если иное не согласовано сторонами или не предусмотрено законом. Заказчик — физическое лицо, приобретающее доступ для личных нужд, не связанных с предпринимательской деятельностью, вправе отказаться от договора в любое время с возвратом оплаты за неиспользованную часть периода (ст. 32 Закона РФ «О защите прав потребителей»). Исполнитель вправе приостановить доступ при существенном нарушении Заказчиком условий оферты, уведомив его по email.',
        'Денежные средства возвращаются: при ошибочной или повторной оплате; если услуга не была оказана по вине Исполнителя — пропорционально периоду, в котором Платформа была недоступна; в иных случаях, предусмотренных законодательством РФ. Для возврата Заказчик направляет заявление на email из раздела 14 с указанием даты и суммы платежа и причины возврата. Заявление рассматривается в течение 10 рабочих дней; возврат производится тем же способом, которым была произведена оплата (при оплате по счёту — на расчётный счёт плательщика). Срок зачисления средств зависит от банка Заказчика и обычно составляет от 1 до 30 дней.',
        'Исполнитель вправе изменять оферту, публикуя новую редакцию на сайте не менее чем за 10 дней до её вступления в силу. Продолжение использования Платформы означает согласие с новой редакцией.',
      ])}
    </div>
    <div class="card">
      ${legalSection('12. Порядок разрешения споров', [
        'Претензионный порядок обязателен; срок ответа на претензию — 30 календарных дней. Неурегулированные споры с индивидуальными предпринимателями и юридическими лицами рассматриваются в арбитражном суде по месту нахождения Исполнителя, с физическими лицами — в суде общей юрисдикции по правилам подсудности, установленным законом.',
      ])}
      ${legalSection('13. Уведомления', [
        'Юридически значимые сообщения направляются по email, указанному при регистрации (для Заказчика), и по email из раздела 14 (для Исполнителя), а также через личный кабинет. Сообщения по email признаются сторонами равнозначными документам на бумаге.',
      ])}
      ${legalSection('14. Реквизиты Исполнителя', [
        '<span id="legal-requisites" data-kind="offer">Индивидуальный предприниматель [ФИО полностью]. ОГРНИП: [указать]. ИНН: [указать]. Адрес для корреспонденции: [указать]. Банковские реквизиты: р/с [указать], банк [указать], БИК [указать], к/с [указать]. Email: [указать].</span>',
      ])}
    </div>
  `);
  fillLegalRequisites();
}

/** «Оплата и возврат» — выжимка из оферты для покупателя и модерации
 *  платёжного сервиса: как оплатить, как открывается доступ, чек,
 *  автопродление, возврат, контакты. */
function screenLegalPayment() {
  screenEl().innerHTML = publicPageWrapHtml('Оплата и возврат', `
    <div class="card">
      ${legalSection('Что вы оплачиваете', [
        'Подписку на облачную программу ZalPOS для кафе, ресторанов и баров: личный кабинет, кассовое приложение для Android и Windows, гостевое приложение и веб-страницы заведения. Тарифы и цены в рублях — <a href="#/">на главной странице</a> и в личном кабинете; оплата авансом за месяц, полгода или год. Перед оплатой можно бесплатно пользоваться пробным периодом.',
      ])}
      ${legalSection('Как оплатить', [
        `В личном кабинете выберите тариф и нажмите «Оплатить» — откроется защищённая страница платёжного сервиса ${PAYMENT_SERVICE}. Принимаются банковские карты «Мир», Visa, Mastercard, оплата через Систему быстрых платежей и другие способы, доступные на странице оплаты.`,
        'Данные карты вводятся только на странице платёжного сервиса и передаются по защищённому соединению с подтверждением 3-D Secure. Мы их не получаем и не храним.',
        'Картой и через СБП платят физические лица — от своего имени, чек выдаётся на физическое лицо.',
      ])}
      ${legalSection('Оплата от ИП и организаций — по счёту', [
        'Если нужен чек на ИП или организацию (для учёта расходов), в личном кабинете выберите «ИП или организация», укажите название и ИНН и нажмите у нужного тарифа кнопку оплаты — появится счёт, его можно распечатать или сохранить в PDF. Оплатите его переводом с расчётного счёта; подписка продлится, когда деньги поступят, обычно через 1–3 рабочих дня. Отдельный договор подписывать не нужно: оплата счёта — согласие с публичной офертой (лицензионным договором), она и есть договор (п. 3 ст. 438 ГК РФ). После оплаты в личном кабинете у счёта появится акт для бухгалтерии.',
      ])}
      ${legalSection('Когда откроется доступ', [
        'Сразу после подтверждения оплаты — обычно в течение нескольких минут — подписка продлевается автоматически, доступ открывается в личном кабинете на zalpos.ru. Доставки нет: все приложения скачиваются в личном кабинете.',
      ])}
      ${legalSection('Чек', [
        '<span class="legal-receipt">Чек об оплате направляется в электронной форме на email, указанный при оплате.</span>',
      ])}
    </div>
    <div class="card">
      ${legalSection('Автопродление', [
        'Автопродление включается только по вашему желанию — отдельной галочкой «Автопродление» перед оплатой (по умолчанию она снята). Тогда оплата следующего периода по текущей цене тарифа списывается с той же карты автоматически в последний день текущего. За 3 дня до списания мы пришлём письмо с суммой и датой и ссылкой, где отключить автопродление; без такого письма деньги не списываются. Отключить автопродление можно в любой момент в личном кабинете, в разделе «Оплата»; уже оплаченный период продолжает действовать до конца. Без галочки ничего автоматически не списывается — следующий период оплачивается вручную.',
      ])}
      ${legalSection('Возврат денежных средств', [
        'Деньги возвращаются при ошибочной или повторной оплате, если услуга не была оказана по нашей вине (пропорционально времени, когда программа была недоступна), и в других случаях, предусмотренных законодательством РФ. За неиспользованные дни оплаченного периода при добровольном отказе возврат не производится — подпиской можно пользоваться до конца оплаченного периода. Исключение — физическое лицо, оплатившее доступ для личных нужд, не связанных с предпринимательской деятельностью: при отказе ему возвращается оплата за неиспользованные дни (ст. 32 Закона РФ «О защите прав потребителей»).',
        'Как вернуть: напишите нам (<span class="legal-contacts">контакты — в реквизитах ниже</span>) и укажите дату и сумму платежа, email личного кабинета и причину. Заявление рассматривается в течение 10 рабочих дней, деньги возвращаются тем же способом, которым была произведена оплата (при оплате по счёту — на расчётный счёт плательщика); срок зачисления зависит от банка и обычно составляет от 1 до 30 дней. Если вы оплачивали как физическое лицо для личных нужд, при отказе от подписки мы вернём оплату за неиспользованную часть периода.',
      ])}
      ${legalSection('Документы', [
        'Полные условия — в <a href="#/legal/offer">публичной оферте</a>, обработка данных — в <a href="#/legal/privacy">политике конфиденциальности</a>.',
      ])}
      ${legalSection('Реквизиты', [
        '<span id="legal-requisites" data-kind="offer">Реквизиты правообладателя — в <a href="#/legal/offer">публичной оферте</a>.</span>',
      ])}
    </div>
  `);
  fillLegalRequisites();
}

/** Согласие на обработку персональных данных владельца кабинета — отдельный
 *  документ (ч. 1 и 4 ст. 9 152-ФЗ; с 01.09.2025 согласие оформляется
 *  отдельно от оферты и других документов). Даётся отдельной галочкой при
 *  регистрации; момент — users/{uid}.pdConsentAt. */
function screenLegalConsent() {
  screenEl().innerHTML = publicPageWrapHtml('Согласие на обработку персональных данных', `
    <p class="small muted">${LEGAL_EDITION}</p>
    <div class="card">
      ${legalSection('Кому даётся согласие', [
        'Отмечая при регистрации пункт о согласии, я, действуя свободно, своей волей и в своём интересе, даю согласие Оператору — <span id="legal-requisites" data-kind="privacy">индивидуальному предпринимателю, правообладателю платформы ZalPOS (реквизиты — в политике конфиденциальности)</span> — на обработку моих персональных данных на условиях ниже.',
      ])}
      ${legalSection('Какие данные', [
        'Адрес электронной почты; имя и номер телефона, если я их укажу; сведения о созданных мной заведениях, тарифе и оплатах; сообщения в поддержку; IP-адрес, сведения о браузере и устройстве, дата и время входов.',
      ])}
      ${legalSection('Зачем', [
        'Регистрация и вход в личный кабинет ZalPOS; заключение и исполнение договора-оферты, включая приём оплаты; направление писем о входе, оплате и работе сервиса; техническая поддержка; обеспечение безопасности и предотвращение злоупотреблений.',
      ])}
      ${legalSection('Что с ними делают', [
        'Сбор, запись, систематизация, накопление, хранение, уточнение, извлечение, использование, передача (предоставление, доступ), блокирование, удаление и уничтожение — с использованием средств автоматизации.',
        AUTH_IN_RF
          ? 'В том числе передача платёжному сервису Robokassa (Россия) — для приёма оплаты. Вход в личный кабинет выполняется на сервере Оператора в России; все данные хранятся на этом сервере, трансграничная передача не осуществляется.'
          : 'В том числе трансграничная передача компании Google LLC на серверы в США — адреса электронной почты, пароля в защищённом виде (хеш), технических идентификаторов и IP-адреса при входе — для авторизации в личном кабинете (сервис Firebase Authentication), и передача платёжному сервису Robokassa (Россия) — для приёма оплаты. Остальные данные хранятся на сервере Оператора в России.',
      ])}
      ${legalSection('Срок и отзыв', [
        'Согласие действует до его отзыва, но не дольше 3 лет после прекращения договора. Отозвать согласие можно письмом на email Оператора, указанный в политике конфиденциальности; после отзыва обработка прекращается в течение 10 рабочих дней, кроме случаев, когда она необходима для исполнения договора или требуется законом.',
      ])}
    </div>
  `);
  fillLegalRequisites();
}

function screenLegalPrivacy() {
  screenEl().innerHTML = publicPageWrapHtml('Политика обработки персональных данных', `
    <p class="small muted">${LEGAL_EDITION} Политика разработана во исполнение ст. 18.1 Федерального закона от 27.07.2006 № 152-ФЗ «О персональных данных» и определяет порядок обработки и меры защиты персональных данных при использовании Платформы ZalPOS.</p>
    <div class="card">
      ${legalSection('1. Оператор', [
        'Оператор — индивидуальный предприниматель, правообладатель Платформы ZalPOS (реквизиты — раздел 12). Оператор является оператором персональных данных пользователей личного кабинета и Гостей заведений, работающих на Платформе. Заведения обрабатывают данные Гостей по поручению Оператора — только в Платформе и только для обслуживания Гостей (бронь, заказ, доставка, бонусы).',
        'В отношении данных работников заведений оператором является заведение-работодатель (Заказчик), а Оператор обрабатывает их по его поручению на основании договора-оферты.',
      ])}
      ${legalSection('2. Субъекты и состав данных', [
        '<b>Пользователи личного кабинета</b> (владельцы и представители заведений): email, имя, роль, сведения об оплатах, журнал действий в кабинете; при оплате по счёту — ФИО индивидуального предпринимателя или наименование организации, ИНН и КПП плательщика.',
        '<b>Работники заведений</b>: имя, должность, PIN-код входа в кассу (в защищённом виде), время смен, сведения для расчёта зарплаты.',
        '<b>Курьеры заведений</b> (по поручению заведения, которое их подключило; самостоятельной регистрации курьеров нет): имя, адрес электронной почты, номер телефона, вид транспорта — их вносит заведение; местоположение телефона — только пока курьер на смене в приложении курьера; поездки (время, километры, результат), принятые у Гостей суммы и способ оплаты; модель устройства и IP-адрес при входе; сведения о согласии (дата и время, IP-адрес, адрес почты, редакция условий). Курьер входит по адресу почты и одноразовому коду и при входе подписывает согласие простой электронной подписью (ст. 5 Федерального закона № 63-ФЗ, ч. 4 ст. 9 Федерального закона № 152-ФЗ); условия для курьеров — в приложении курьера. Последняя точка курьера стирается в конце смены, в заказе — после вручения; в истории поездок остаются только километры, без координат. Оператор данных курьера — заведение, которое его подключило; платформа обрабатывает их только по его поручению. Курьер может сам удалить свои данные и отозвать согласие кнопкой «Удалить мои данные и отозвать согласие» в профиле приложения курьера; то же может сделать заведение — имя, почта, телефон, устройство и запись о согласии стираются, в истории поездок остаётся только номер курьера.',
        '<b>Менеджеры партнёрской программы</b>: email, имя, налоговый статус, реквизиты для выплат (номер телефона для СБП, банк, ФИО, ИНН), ссылки на чеки из приложения «Мой налог», сведения о начислениях и выплатах, идентификатор аккаунта в мессенджере (если менеджер подключил чат-бота).',
        '<b>Гости заведений</b>: имя, номер телефона, день и месяц рождения (если Гость их укажет), адрес доставки и точка на карте для доставки (если Гость сам отметит её кнопкой «Где я» при заказе), сведения о бронированиях, заказах, посещениях, бонусах и отзывах.',
        'Специальные категории и биометрические персональные данные не обрабатываются. Платформа не предназначена для сбора данных лиц младше 14 лет.',
      ])}
      ${legalSection('3. Цели обработки', [
        'Заключение и исполнение договора с Заказчиком; предоставление доступа к Платформе и техническая поддержка; предоставление Гостям бронирования, заказов, доставки и программы лояльности в заведениях на Платформе; ведение учёта смен и зарплаты работников по поручению заведений; направление сервисных уведомлений; направление Гостям, давшим отдельное согласие, подарков и предложений заведения в его приложении; исполнение требований законодательства, в том числе о бухгалтерском учёте, применении ККТ и налоге на профессиональный доход (чеки с ИНН покупателя).',
      ])}
      ${legalSection('4. Правовые основания', [
        'Согласие субъекта персональных данных; исполнение договора, стороной или выгодоприобретателем по которому является субъект (в том числе когда Гость сообщает телефон для брони или заказа по телефону); поручение оператора-работодателя по ч. 3 ст. 6 Федерального закона № 152-ФЗ — для данных работников; исполнение обязанностей, возложенных законодательством РФ.',
        'Гости дают Оператору согласие на обработку персональных данных отметкой в приложении или веб-версии заведения перед первой отправкой имени, телефона или адреса. Отметка с датой, редакцией текста, IP-адресом и сведениями о браузере хранится на сервере в РФ; при отзыве согласия IP-адрес и сведения о браузере удаляются.',
        'Подарки и предложения заведения (рекламные сообщения) Гость получает только при отдельном согласии — отметке «Получать подарки и предложения заведения» в профиле приложения или веб-версии (ст. 18 Федерального закона от 13.03.2006 № 38-ФЗ «О рекламе», ст. 15 Закона № 152-ФЗ). Отметка не ставится по умолчанию и не влияет на бонусы, бронирование и заказы. Для таких сообщений используются сведения о посещениях, покупках и бонусах Гостя; они показываются только в приложении заведения — без SMS, звонков, писем и push-сервисов Google и Apple, не чаще одного раза в месяц. Снять отметку можно в профиле в любой момент — сообщения прекращаются сразу. Запись о согласии с датой, редакцией текста, IP-адресом и сведениями о браузере хранится на сервере в РФ; при отказе IP-адрес и сведения о браузере удаляются.',
      ])}
    </div>
    <div class="card">
      ${legalSection('5. Порядок и условия обработки', [
        'Обработка ведётся с использованием средств автоматизации и включает сбор, запись, систематизацию, накопление, хранение, уточнение, извлечение, использование, передачу (предоставление, доступ), блокирование, удаление и уничтожение.',
        'Доступ к данным Гостей заведения имеют его работники в пределах назначенных ролей и только в Платформе — по поручению Оператора, с обязанностью соблюдать конфиденциальность и не использовать данные в других целях. Персонал Оператора получает доступ только для технической поддержки и в необходимом объёме. Данные разных заведений изолированы друг от друга.',
        'Данные не передаются третьим лицам, кроме случаев, предусмотренных законом, и поставщиков инфраструктуры, указанных в разделе 6, действующих на условиях конфиденциальности.',
        `При оплате тарифа email плательщика и сведения о платеже передаются платёжному сервису ${PAYMENT_SERVICE} для приёма оплаты и отправки чека; данные банковской карты вводятся на странице платёжного сервиса и Оператору не передаются. При оплате по счёту реквизиты плательщика используются для выставления счёта и формирования чека с ИНН покупателя в приложении «Мой налог» (сведения о чеке передаются в ФНС России в силу Федерального закона № 422-ФЗ).`,
        'Доставку заказа может выполнять курьер заведения или, по выбору заведения, российская служба доставки, с которой у заведения заключён договор (например, Яндекс Доставка, Достависта). Службе доставки передаются только сведения, нужные для доставки: имя и номер телефона Гостя, адрес и точка доставки, комментарий к доставке, номер и стоимость заказа. Пока курьер (заведения или службы) везёт заказ, Гость видит его местоположение на карте.',
        'Карты, районы и маршруты в приложениях и кабинете — собственные: их рисует и считает сервер Платформы в Российской Федерации по открытым картографическим данным OpenStreetMap; координаты и адреса точек (заведение, курьер, место доставки) сторонним картографическим сервисам не передаются. Только если курьер или сотрудник сам нажмёт «Открыть в Яндекс Картах», «Навигатор» или «2ГИС», выбранному им сервису (ООО «Яндекс», ООО «ДубльГИС», Российская Федерация) передаются адрес или координаты точки — без имён и телефонов.',
        'Если заведение подключило ИИ-помощников, запросы к ним обрабатывает провайдер ИИ, выбранный заведением, по договору заведения с этим провайдером. Провайдеру передаются текст вопроса и сведения, нужные для ответа (меню, занятость столов, брони); имена гостей заменяются первой буквой, телефоны и email гостей не передаются. Гостям не следует сообщать в чате ИИ-помощника свои персональные данные.',
      ])}
      ${legalSection('6. Место хранения и трансграничная передача', [
        'Все персональные данные из раздела 2 при сборе записываются и хранятся в базе данных на сервере Оператора в центре обработки данных в Новосибирской области (Российская Федерация) (ч. 5 ст. 18 Федерального закона № 152-ФЗ). На этом же сервере хранятся данные заведений (меню, заказы, смены, склад), через него синхронизируются устройства. Резервные копии всех данных делаются каждый час, шифруются на сервере Оператора (AES-256) и хранятся в объектном хранилище в г. Санкт-Петербурге (Российская Федерация); ключ шифрования есть только у Оператора, хранилищу данные недоступны. Ежечасные копии хранятся до 2 суток, ежедневные — 14 дней, еженедельные — 8 недель, затем удаляются автоматически.',
        'Персональные данные Гостей, работников заведений и менеджеров партнёрской программы за пределы РФ не передаются.',
        AUTH_IN_RF
          ? 'Вход в личный кабинет, кабинет менеджера и приложения Платформы выполняется собственной системой авторизации Оператора на том же сервере в РФ: адрес электронной почты, пароль в защищённом виде (хеш), технические идентификаторы устройств и сведения о входах хранятся только там, письма для подтверждения почты и сброса пароля отправляет этот сервер. ' + (LEGACY_GOOGLE ? 'Учётные записи, созданные до перехода на эту систему, хранились также в сервисе Firebase Authentication компании Google LLC (США); Оператор удаляет их оттуда, новые данные в этот сервис не передаются.' : 'Учётные записи, созданные до перехода на эту систему, хранились также в сервисе Firebase Authentication компании Google LLC (США) и удалены оттуда Оператором; данные в этот сервис не передаются.') + ' Push-уведомления через сервисы Google на Платформе не используются.'
          : 'Вход в личный кабинет, кабинет менеджера и приложения Платформы выполняется через сервис авторизации Firebase Authentication компании Google LLC (серверы в США). Для пользователей личного кабинета ему передаются адрес электронной почты, пароль в защищённом виде (хеш), технические идентификаторы и IP-адрес при входе; через этот сервис могут отправляться письма для подтверждения почты и сброса пароля. Для касс и приложений гостей передаются только случайные технические идентификаторы устройства, без имён, телефонов и адресов. Push-уведомления через сервисы Google на Платформе не используются.',
        'Обращения в техническую поддержку принимаются в личном кабинете и хранятся на сервере Оператора в РФ: до передачи сотрудникам поддержки (через мессенджер) и ИИ-ассистенту поддержки из темы и текста обращения автоматически удаляются номера телефонов, адреса электронной почты, ИНН и другие номера, номера банковских карт, имена пользователей и фамилии, имена и отчества — дальше обрабатывается только обезличенный текст. Скриншоты и файлы обращений хранятся только на сервере в РФ и за её пределы не передаются; текст со скриншота распознаётся на этом сервере, обезличивается так же, как текст обращения, и только он передаётся ИИ-ассистенту и сотрудникам поддержки. Обращения через чат-бот поддержки в мессенджере не принимаются.',
        'Для оперативной обработки обращений Оператор вправе осуществлять автоматизированную передачу данных на сторонние технологические платформы, включая сервисы электронной почты и информационные чат-боты в мессенджерах, используемые исключительно для оперативного уведомления Администрации о новых обращениях. Через чат-боты в мессенджерах передаётся только обезличенный текст обращения (без имён, телефонов, адресов электронной почты и иных данных, позволяющих установить личность). Данные не передаются третьим лицам в маркетинговых или иных целях, не связанных с обработкой запроса пользователя.',
        'Чат поддержки на сайте (кнопка в правом нижнем углу) работает и без входа в кабинет. Сообщения посетителя проходят через сервер Оператора в РФ и обезличиваются так же, как обращения из кабинета, до записи и до передачи ИИ-ассистенту и сотрудникам поддержки; указывать имя, телефон и другие контактные данные не нужно. Чтобы продолжить диалог, в браузере посетителя (localStorage) хранятся случайный ключ диалога и случайный ключ браузера; на сервере — только их хеши. По хешу ключа браузера сотрудники поддержки видят условный номер («Гость 4821»), чтобы не путать диалоги разных посетителей; имя, телефон и другие данные, позволяющие установить личность, для этого не используются. IP-адрес используется только для защиты от спама (ограничения частоты сообщений) и вместе с диалогом не сохраняется. Диалоги посетителей сайта удаляются автоматически через 30 дней. На вопросы отвечает ИИ-ассистент; по просьбе посетителя («оператор») подключается сотрудник поддержки.',
        'Мессенджер используется по выбору пользователя: если владелец или менеджер подключил чат-бота Платформы в мессенджере, ему приходят уведомления о работе заведения или о своих клиентах и выплатах — без имён, телефонов и адресов Гостей и работников, без реквизитов и ИНН. Почту владельцев, вопросы в поддержку и ссылки на чеки бот менеджеров не принимает: их вводят в кабинете (в том числе открытом внутри мессенджера), и они сразу записываются на сервер в РФ. Кабинет менеджера внутри мессенджера открывается без пароля по цифровой подписи мессенджера; изменить реквизиты для выплат там нельзя — только после входа по паролю.',
        'Заведение может само включить показ своего курьера на карте в чате чат-бота в мессенджере (настройка в разделе «Доставка», по умолчанию выключена). Тогда координаты курьера передаются на серверы мессенджера за пределами РФ; заведение как оператор данных своих курьеров включает её только с согласия курьера и само выполняет требования ст. 12 Федерального закона № 152-ФЗ. Данные Гостей при этом не передаются.',
        AUTH_IN_RF
          ? 'Трансграничная передача персональных данных Оператором не осуществляется.'
          : 'Трансграничная передача персональных данных — только адреса электронной почты и данных для входа пользователей личного кабинета в сервис авторизации Google LLC (США). Она осуществляется с согласия пользователя, данного при регистрации, и после уведомления Роскомнадзора в порядке ст. 12 Федерального закона № 152-ФЗ; получатель обеспечивает защиту данных (шифрование при хранении и передаче, сертификация ISO/IEC 27001, 27017, 27018).',
      ])}
      ${legalSection('6.1. Партнёрская программа', [
        'Менеджеры партнёрской программы ZalPOS могут направить владельцу заведения приглашение на почту — только если владелец дал менеджеру согласие на его получение (ст. 18 Федерального закона № 38-ФЗ «О рекламе»). Оператор обрабатывает адрес почты приглашённого, имя менеджера и отметку о согласии (дата, текст отметки) для отправки приглашения и учёта вознаграждения менеджера; эти данные хранятся только на сервере Оператора в РФ. В каждом письме есть ссылка отказа: после неё приглашения на этот адрес больше не направляются, а адрес хранится только в виде хеша для исполнения отказа. Приглашение действует 30 дней; после регистрации, отказа или окончания срока адрес в записи о приглашении заменяется скрытым (например, a***@mail.ru).',
        'Если владелец зарегистрировался по приглашению или по ссылке менеджера, менеджер видит только название заведения, тариф, даты и суммы оплат и своё вознаграждение — без адреса почты, телефона и других данных владельца. Для учёта перехода по ссылке менеджера в браузере (localStorage) на 30 дней сохраняется код ссылки.',
        'Реквизиты менеджера для выплат (телефон для СБП, банк, ФИО, ИНН) хранятся на сервере Оператора в РФ в зашифрованном виде и используются только для перевода вознаграждения, оформления договора и актов; менеджеру в кабинете видна их маска. Для проверки статуса самозанятого ИНН передаётся в открытый сервис ФНС России. Сотрудникам поддержки в мессенджере эти данные не передаются — только код ссылки менеджера и суммы.',
      ])}
      ${legalSection('7. Сроки обработки и хранения', [
        'Данные обрабатываются в течение срока действия договора с заведением и 10 календарных дней после его прекращения, после чего уничтожаются, если более длительный срок не требуется по закону. Данные, обработка которых прекращена по требованию субъекта, уничтожаются в течение 10 рабочих дней.',
      ])}
    </div>
    <div class="card">
      ${legalSection('8. Права субъекта персональных данных', [
        'Субъект вправе получать сведения об обработке своих данных, требовать их уточнения, блокирования или уничтожения, отозвать согласие, обжаловать действия Оператора в Роскомнадзоре или в суде (ст. 14 Федерального закона № 152-ФЗ).',
        'Гость может сам удалить свои данные кнопкой «Удалить мои данные» в профиле приложения или веб-версии заведения: имя, телефон и день рождения удаляются сразу, в том числе из базы на сервере в РФ, а накопленные бонусы аннулируются.',
        'Запросы направляются на email из раздела 12; ответ даётся в течение 10 рабочих дней. Гость может обратиться и в заведение — оно передаёт запрос Оператору не позднее 24 часов. Работники заведений по вопросам своих данных обращаются к работодателю.',
      ])}
      ${legalSection('9. Меры защиты', [
        'Назначено лицо, ответственное за организацию обработки персональных данных; утверждена настоящая Политика; доступ к данным разграничен по ролям и защищён авторизацией; данные передаются по защищённым каналам (TLS); ведутся резервное копирование и журналирование действий; обеспечивается антивирусная защита; уровень защищённости информационной системы определён в соответствии с Постановлением Правительства РФ № 1119.',
        'Об инцидентах с персональными данными Оператор уведомляет Роскомнадзор в сроки ч. 3.1 ст. 21 Федерального закона № 152-ФЗ: в течение 24 часов — о самом инциденте, в течение 72 часов — о результатах расследования.',
      ])}
      ${legalSection('10. Файлы cookie и локальное хранилище', METRIKA_ON() ? [
        'Сайт и приложения используют локальное хранилище браузера и устройства для сохранения входа и настроек.',
        'На публичных страницах сайта zalpos.ru (главная, блог, инструкция, документы, вход и регистрация) с согласия посетителя работает сервис веб-аналитики Яндекс Метрика (ООО «ЯНДЕКС», ИНН 7736207543, данные обрабатываются в России). Он использует файлы cookie и собирает сведения о посещении: какие страницы открыты, откуда пришёл посетитель, тип устройства и браузера, примерное местоположение по IP-адресу. Цель — понимать, какие страницы полезны, и оценивать рекламу. Запись действий посетителя (Вебвизор) и карта кликов не используются; в личном кабинете после входа, в кассе, в приложениях гостя и курьера счётчик не работает.',
        'Счётчик включается только после нажатия «Разрешить» в уведомлении о cookie. Отказаться или отозвать согласие можно в любой момент ссылкой «Настройки cookie» внизу сайта — после этого сведения не передаются. Сторонние рекламные счётчики не используются.',
      ] : [
        'Сайт и приложения используют локальное хранилище браузера и устройства для сохранения входа и настроек. Сторонние рекламные и аналитические счётчики не используются.',
      ])}
    </div>
    <div class="card">
      ${legalSection('11. Заключительные положения', [
        'Оператор вправе изменять Политику; новая редакция действует с момента публикации на этой странице.',
      ])}
      ${legalSection('12. Реквизиты и контакты', [
        '<span id="legal-requisites" data-kind="privacy">Индивидуальный предприниматель [ФИО полностью]. ОГРНИП: [указать]. ИНН: [указать]. Адрес: [указать]. Email для обращений по вопросам персональных данных: [указать].</span>',
      ])}
    </div>
  `);
  fillLegalRequisites();
}

function screenStatus() {
  screenEl().innerHTML = publicPageWrapHtml('Статус системы', `
    <div class="card">
      <div class="row" style="align-items:center;gap:10px">
        <div style="width:10px;height:10px;border-radius:50%;background:#3DD68C;flex:none"></div>
        <div class="small">Платформа работает на серверах в России: резервная копия каждый час в другом городе, в зашифрованном виде, постоянный контроль работы и защита от взлома</div>
      </div>
      <p class="small muted" style="margin-top:12px">Сервер сам следит за работой каждые 2 минуты и восстанавливает зависшие службы; о сбоях мы узнаём сразу. Данные не передаются за рубеж.</p>
    </div>
    <div class="card">
      <div class="small muted">Если вход в кабинет или касса не открывается — напишите в поддержку, указав код заведения и время сбоя. Касса при этом продолжает работать без интернета.</div>
    </div>
  `);
}

function screenPublicFaq() {
  screenEl().innerHTML = publicPageWrapHtml('Частые вопросы', `
    <div class="card">
      ${FAQ_ITEMS.map((item, i) => `
        <div class="faq-item" data-faq="${i}">
          <div class="faq-question"><span>${esc(item.q)}</span><span class="faq-toggle">+</span></div>
          <div class="faq-answer">${esc(item.a)}${item.link ? ` <a href="${item.link.href}">${esc(item.link.text)}</a>` : ''}</div>
        </div>
      `).join('')}
    </div>
  `);
  document.querySelectorAll('.faq-item').forEach((el) => {
    el.querySelector('.faq-question')?.addEventListener('click', () => el.classList.toggle('open'));
  });
}

// ---------------------------------------------------------------- Инструкция
// Текст — в guide.js, грузится при первом открытии: лендингу он не нужен.
// Одна разметка для вкладки кабинета и публичной страницы #/guide, ссылку
// на которую владелец отправляет сотрудникам.
const GUIDE_PUBLIC_URL = 'https://zalpos.ru/#/guide';
let guideData = null;
let guideScenes = null; // guide-scenes.js: живые иллюстрации «куда нажимать»
let guideLoadFailed = false;
let guidePromise = null;
const guideTexts = new Map(); // id статьи → текст для поиска

// Стили иллюстраций — отдельным файлом, лендинг их не грузит. Не
// загрузились — инструкция всё равно откроется, просто без анимаций.
function loadGuideCss() {
  if (document.getElementById('guide-css')) return Promise.resolve();
  return new Promise((resolve) => {
    const link = document.createElement('link');
    link.id = 'guide-css';
    link.rel = 'stylesheet';
    link.href = 'guide.css';
    link.onload = link.onerror = () => resolve();
    document.head.appendChild(link);
  });
}

function loadGuide() {
  if (!guidePromise) {
    guidePromise = Promise.all([
      import('./guide.js'),
      import('./guide-scenes.js').catch(() => null),
      loadGuideCss(),
    ]).then(([m, scenes]) => {
      guideData = m.GUIDE;
      guideScenes = scenes;
      guideLoadFailed = false;
      guideData.forEach((sec) => sec.items.forEach((it, i) => {
        guideTexts.set(`${sec.id}-${i}`, guideNorm([sec.title, it.title, it.where, it.intro,
          ...(it.steps || []), ...(it.tips || []), ...(it.faq || []).flat()].join(' ')));
      }));
      return guideData;
    }).catch((e) => { guidePromise = null; throw e; });
  }
  return guidePromise;
}

// Кнопки и разделы в тексте статьи — жирным вместо «ёлочек» (guide-scenes.js).
const guideUi = (s) => (guideScenes && guideScenes.uiText ? guideScenes.uiText(s) : esc(s));
const guideNorm = (s) => String(s || '').toLowerCase().replace(/ё/g, 'е').replace(/[ \s]+/g, ' ');

// «Кабинет · Устройства» — в кабинете это ещё и переход на вкладку.
function guideCabinetTab(where) {
  const m = /^Кабинет · ([^·]+?)(?: и | · |$)/.exec(where || '');
  return m ? DASHBOARD_NAV.find((t) => t.label === m[1].trim()) : null;
}

function guideBodyHtml(openSet, inCabinet) {
  const searchIcon = '<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="11" cy="11" r="6.5"/><path d="m16 16 4 4"/></svg>';
  return `
    <div class="guide">
      <label class="guide-search">
        ${searchIcon}
        <input id="f-guide-search" type="search" placeholder="Найти: смена, возврат, бронь, QR-код…" autocomplete="off" aria-label="Поиск по инструкции">
      </label>
      <nav class="guide-chips" aria-label="Разделы инструкции">
        ${guideData.map((sec) => `<button type="button" class="guide-chip" data-guide-jump="${esc(sec.id)}">${esc(sec.title)}</button>`).join('')}
      </nav>
      <p class="guide-found small muted" id="guide-found" hidden></p>
      ${guideData.map((sec) => `
        <section class="guide-section" id="guide-${esc(sec.id)}" data-guide-section>
          <h3 class="guide-section-title">${esc(sec.title)}</h3>
          <p class="small muted guide-section-lead">${esc(sec.lead || '')}</p>
          <div class="guide-list">
            ${sec.items.map((it, i) => {
              const id = `${sec.id}-${i}`;
              const tab = inCabinet ? guideCabinetTab(it.where) : null;
              const scene = it.scene && guideScenes && guideScenes.hasScene(it.scene) ? it.scene : '';
              return `
                <details class="guide-item" data-guide-id="${esc(id)}"${openSet.has(id) ? ' open' : ''}>
                  <summary>
                    <span class="guide-item-head">
                      <span class="guide-item-title">${esc(it.title)}</span>
                      ${it.where ? `<span class="guide-where">${esc(it.where)}</span>` : ''}
                    </span>
                    <span class="guide-toggle" aria-hidden="true"></span>
                  </summary>
                  <div class="guide-item-body${scene ? ' has-scene' : ''}${scene && guideScenes.isWideScene(scene) ? ' wide' : ''}">
                    <div class="guide-text">
                      ${it.intro ? `<p class="guide-lede">${guideUi(it.intro)}</p>` : ''}
                      <ol class="guide-steps">${(it.steps || []).map((st) => `<li>${guideUi(st)}</li>`).join('')}</ol>
                      ${(it.tips || []).map((t) => `<p class="guide-tip">${guideUi(t)}</p>`).join('')}
                      ${(it.faq || []).length ? `<div class="guide-faq"><p class="guide-faq-title">Если что-то не так</p>
                        ${it.faq.map(([q, a]) => `<p class="guide-q">${guideUi(q)}</p><p class="guide-a">${guideUi(a)}</p>`).join('')}</div>` : ''}
                      ${tab ? `<button type="button" class="btn-link f-dash-tab guide-go" data-tab="${esc(tab.id)}">Открыть «${esc(tab.label)}» ${LI.arrow}</button>` : ''}
                    </div>
                    ${scene ? `<figure class="gx" data-scene="${esc(scene)}"></figure>` : ''}
                  </div>
                </details>`;
            }).join('')}
          </div>
        </section>
      `).join('')}
    </div>
  `;
}

// Поиск, с которым откроется инструкция (ссылка «Где взять ключ» и т. п.).
let guidePendingQuery = '';

function bindGuide(root, openSet) {
  const input = root.querySelector('#f-guide-search');
  const items = [...root.querySelectorAll('.guide-item')];
  const sections = [...root.querySelectorAll('[data-guide-section]')];
  const found = root.querySelector('#guide-found');
  const chips = root.querySelector('.guide-chips');
  let searching = false;

  // Иллюстрация живёт, только пока статья раскрыта.
  const scene = (el) => {
    const fig = el.querySelector('figure.gx');
    if (!fig || !guideScenes) return;
    if (el.open) guideScenes.mountScene(fig); else guideScenes.unmountScene(fig);
  };
  items.forEach((el) => {
    el.addEventListener('toggle', () => {
      scene(el);
      // Во время поиска статьи раскрывает сам поиск — это не выбор человека.
      if (searching) return;
      if (el.open) openSet.add(el.dataset.guideId); else openSet.delete(el.dataset.guideId);
    });
    if (el.open) scene(el);
  });
  root.querySelectorAll('[data-guide-jump]').forEach((btn) => {
    btn.onclick = () => document.getElementById(`guide-${btn.dataset.guideJump}`)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  });

  const apply = () => {
    const words = guideNorm(input.value).trim().split(' ').filter(Boolean);
    searching = words.length > 0;
    let count = 0;
    items.forEach((el) => {
      const text = guideTexts.get(el.dataset.guideId) || '';
      const hit = !searching || words.every((w) => text.includes(w));
      el.hidden = !hit;
      if (hit && searching) count++;
      el.open = searching ? hit : openSet.has(el.dataset.guideId);
    });
    sections.forEach((sec) => { sec.hidden = !sec.querySelector('.guide-item:not([hidden])'); });
    chips.hidden = searching;
    found.hidden = !searching;
    found.textContent = !searching ? '' : count
      ? `Найдено: ${count} ${plural(count, 'статья', 'статьи', 'статей')}`
      : 'Ничего не нашлось — попробуйте другое слово, например «смена», «чек» или «склад».';
  };
  input.addEventListener('input', apply);
  if (guidePendingQuery) {
    input.value = guidePendingQuery;
    guidePendingQuery = '';
  }
  if (input.value) apply();
}

function screenPublicGuide() {
  const fill = () => {
    if (!guideData) return;
    const box = $('guide-public');
    if (!box) return;
    box.innerHTML = guideBodyHtml(new Set(), false);
    bindGuide(box, new Set());
  };
  screenEl().innerHTML = publicPageWrapHtml('Инструкция ZalPOS', `
    <p class="small muted guide-intro">Как настроить заведение и работать в кассе каждый день: касса, зал, меню, смены,
    оплата, брони, склад и кабинет владельца. Найдите нужное через поиск или выберите раздел.</p>
    <div id="guide-public"><div class="card"><div class="spinner"></div></div></div>
  `);
  if (guideData) fill();
  else loadGuide().then(fill).catch(() => {
    const box = $('guide-public');
    if (box) box.innerHTML = '<div class="card"><p class="small">Не удалось загрузить инструкцию — проверьте интернет и обновите страницу.</p></div>';
  });
}

// Авторы фото демо-меню (лицензии CC BY/BY-SA требуют указывать авторство).
// Список ведётся в demo-menu/CREDITS.txt рядом с самими фото, здесь — в
// читаемом виде: фото, автор, источник и лицензия.
function screenDemoPhotos() {
  screenEl().innerHTML = publicPageWrapHtml('Фото блюд в демо-заведении', `
    <p class="small muted">Фото в демо-меню — только для примера, со свободных фотостоков. В вашем заведении
    гости увидят ваши фото и ваше меню. Фото обрезаны до квадрата и уменьшены; изменённые фото под
    лицензией CC BY-SA распространяются на тех же условиях.</p>
    <div class="credits-grid" id="credits-grid"><div class="spinner"></div></div>
  `);
  const licenseUrl = {
    'CC0 1.0': 'https://creativecommons.org/publicdomain/zero/1.0/deed.ru',
    'PDM 1.0': 'https://creativecommons.org/publicdomain/mark/1.0/deed.ru',
    'BY 2.0': 'https://creativecommons.org/licenses/by/2.0/deed.ru',
    'BY-SA 2.0': 'https://creativecommons.org/licenses/by-sa/2.0/deed.ru',
  };
  fetch('/demo-menu/CREDITS.txt').then((r) => (r.ok ? r.text() : Promise.reject(new Error(String(r.status))))).then((text) => {
    const box = $('credits-grid');
    if (!box) return;
    const rows = text.split('\n').map((line) => line.match(/^(\S+\.jpg) — (.*), (https?:\/\/\S+), (.+)$/)).filter(Boolean);
    box.innerHTML = rows.map(([, file, author, source, license]) => {
      const lic = license.trim();
      const licHref = licenseUrl[lic];
      return `
        <div class="credit-card">
          <img src="/demo-menu/${esc(file)}" alt="" loading="lazy">
          <div class="credit-text">
            <div class="credit-author">${author === 'автор не указан' ? 'Автор не указан' : esc(author)}</div>
            <div class="small muted">
              <a href="${esc(source)}" target="_blank" rel="noopener nofollow">Источник</a> ·
              ${licHref ? `<a href="${licHref}" target="_blank" rel="noopener nofollow">${esc(lic.startsWith('C') || lic.startsWith('P') ? lic : 'CC ' + lic)}</a>` : esc(lic)}
            </div>
          </div>
        </div>`;
    }).join('');
  }).catch(() => {
    const box = $('credits-grid');
    if (box) box.innerHTML = '<p class="small muted">Не удалось загрузить список — попробуйте обновить страницу.</p>';
  });
}

// ---------- ВОССТАНОВЛЕНИЕ ПАРОЛЯ ----------

/** «Забыли пароль?»: почта → письмо со ссылкой. Есть ли такой аккаунт, не
 *  сообщаем (иначе по форме можно перебирать чужие адреса) — ответ один. */
function screenForgot(sentTo = '') {
  let email = sentTo;
  if (!email) { try { email = sessionStorage.getItem('zalpos-forgot-email') || ''; } catch (_) {} }
  if (!sentTo) {
    screenEl().innerHTML = `
      <div class="brand">ZalPOS</div>
      <h1>Восстановление пароля</h1>
      <p class="muted">Укажите почту, с которой входите в ZalPOS. Пришлём ссылку — по ней вы зададите новый пароль.</p>
      <div class="card">
        <label class="field"><span>Email</span>
          <input id="f-forgot-email" type="email" autocomplete="email" inputmode="email" placeholder="you@example.com" value="${esc(email)}">
        </label>
        <div id="f-forgot-error" class="small" style="color:var(--danger);margin-bottom:10px"></div>
        <button class="btn btn-primary" id="f-forgot-send">Отправить ссылку</button>
      </div>
      <p class="small center muted"><a href="#/login">← Вернуться ко входу</a></p>`;
    const input = $('f-forgot-email');
    if (!email) input.focus();
    const send = async () => {
      const value = input.value.trim().toLowerCase();
      const errEl = $('f-forgot-error');
      errEl.textContent = '';
      if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(value)) { errEl.textContent = 'Проверьте адрес почты'; input.focus(); return; }
      $('f-forgot-send').disabled = true;
      $('f-forgot-send').textContent = 'Отправляем…';
      try {
        await sendAuthEmail('passwordReset', value, () => sendPasswordResetEmail(state.auth, value), '#/login');
        try { sessionStorage.setItem('zalpos-forgot-email', value); } catch (_) {}
        screenForgot(value);
      } catch (e) {
        // Неизвестный адрес — тот же ответ, что и для известного.
        if (e?.code === 'auth/user-not-found' || e?.code === 'auth/invalid-email') { screenForgot(value); return; }
        $('f-forgot-send').disabled = false;
        $('f-forgot-send').textContent = 'Отправить ссылку';
        errEl.textContent = e?.status === 429 ? 'Слишком много запросов — попробуйте через несколько минут' : authErrorMessage(e);
      }
    };
    $('f-forgot-send').onclick = send;
    input.addEventListener('keydown', (e) => { if (e.key === 'Enter') send(); });
    return;
  }
  screenEl().innerHTML = `
    <div class="brand">ZalPOS</div>
    <h1>Проверьте почту</h1>
    <p class="muted">Если в ZalPOS есть аккаунт с адресом <b>${esc(sentTo)}</b>, на него отправлено письмо со ссылкой для смены пароля. Ссылка действует 1 час.</p>
    <div class="card">
      <p class="small muted" style="margin:0 0 14px">Письма нет через пару минут? Проверьте папки «Спам» и «Промоакции» и что адрес написан верно.</p>
      <button class="btn btn-ghost" id="f-forgot-again" disabled>Отправить ещё раз</button>
      <p class="small center muted" style="margin:14px 0 0"><a href="#/forgot" id="f-forgot-other">Указать другую почту</a></p>
    </div>
    <p class="small center muted"><a href="#/login">← Вернуться ко входу</a></p>`;
  const again = $('f-forgot-again');
  let left = 60;
  const tick = () => {
    if (!document.body.contains(again)) return;
    if (left <= 0) { again.disabled = false; again.textContent = 'Отправить ещё раз'; return; }
    again.textContent = `Отправить ещё раз · ${left} с`;
    left--;
    setTimeout(tick, 1000);
  };
  tick();
  again.onclick = async () => {
    again.disabled = true;
    try {
      await sendAuthEmail('passwordReset', sentTo, () => sendPasswordResetEmail(state.auth, sentTo), '#/login');
      toast('Письмо отправлено ещё раз');
    } catch (e) {
      if (e?.code !== 'auth/user-not-found') toast(e?.status === 429 ? 'Слишком много запросов — попробуйте позже' : authErrorMessage(e));
    }
    screenForgot(sentTo);
  };
  $('f-forgot-other').onclick = (e) => {
    e.preventDefault();
    try { sessionStorage.removeItem('zalpos-forgot-email'); } catch (_) {}
    screenForgot();
  };
}

// ---------- ВХОД / РЕГИСТРАЦИЯ ----------

let authMode = 'login'; // 'login' | 'signup' — держим отдельно от state: это выбор экрана, а не данные аккаунта.

function screenAuth() {
  screenEl().innerHTML = `
    <div class="brand">ZalPOS</div>
    <h1>${authMode === 'login' ? 'Вход в консоль' : 'Регистрация владельца'}</h1>
    <p class="muted">Личный кабинет владельца заведения: подписка, код
    приглашения устройств, брендинг приложения для гостей.</p>
    <div class="card">
      <label class="field"><span>Email</span>
        <input id="f-email" type="email" autocomplete="email" placeholder="you@example.com">
      </label>
      ${authMode === 'login' ? `
        <label class="field"><span>Пароль</span>
          <input id="f-pass" type="password" autocomplete="current-password" placeholder="Минимум 8 символов">
        </label>
        <p class="small center muted" style="margin:-6px 0 14px"><a href="#/forgot" id="f-forgot">Забыли пароль?</a></p>
      ` : `
        <p class="small muted" style="margin-bottom:14px">Пароль придумывать не
        нужно — сразу после регистрации пришлём на почту ссылку, чтобы задать
        свой (и вторым письмом — ссылку для подтверждения самого email).</p>
      `}
      ${authMode === 'signup' ? `
        <label class="row" style="align-items:flex-start;gap:8px;margin-bottom:8px">
          <input type="checkbox" id="f-agree" style="width:auto">
          <span class="small muted">Принимаю условия <a href="#/legal/offer" target="_blank" rel="noopener">публичной оферты</a></span>
        </label>
        <label class="row" style="align-items:flex-start;gap:8px;margin-bottom:14px">
          <input type="checkbox" id="f-pd" style="width:auto">
          <span class="small muted">Даю <a href="#/legal/consent" target="_blank" rel="noopener">согласие на обработку персональных данных</a>${xborderConsentHtml()} (<a href="#/legal/privacy" target="_blank" rel="noopener">политика конфиденциальности</a>)</span>
        </label>
      ` : ''}
      <div id="f-error" class="small" style="color:var(--danger);margin-bottom:10px"></div>
      <button class="btn btn-primary" id="f-submit">${authMode === 'login' ? 'Войти' : 'Создать аккаунт'}</button>
    </div>
    <p class="small center muted">
      ${authMode === 'login' ? 'Ещё нет аккаунта?' : 'Уже есть аккаунт?'}
      <a href="#" id="f-switch">${authMode === 'login' ? 'Зарегистрироваться' : 'Войти'}</a>
    </p>
    <p class="small center muted"><a href="#/">← На главную</a></p>
  `;
  // Пришли по приглашению менеджера — почта уже известна.
  if (authMode === 'signup' && partnerRefEmail() && $('f-email') && !$('f-email').value) $('f-email').value = partnerRefEmail();

  $('f-switch').onclick = (e) => {
    e.preventDefault();
    authMode = authMode === 'login' ? 'signup' : 'login';
    screenAuth();
  };

  // Введённую почту — на страницу восстановления, чтобы не вводить заново.
  if ($('f-forgot')) {
    $('f-forgot').onclick = () => {
      try { sessionStorage.setItem('zalpos-forgot-email', $('f-email').value.trim()); } catch (_) {}
    };
  }

  const submit = async () => {
    const email = $('f-email').value.trim();
    const pass = authMode === 'login' ? $('f-pass').value : genSecurePassword();
    const errEl = $('f-error');
    errEl.style.color = 'var(--danger)';
    errEl.textContent = '';
    if (!email || (authMode === 'login' && !pass)) {
      errEl.textContent = authMode === 'login' ? 'Заполните email и пароль' : 'Введите email';
      return;
    }
    if (authMode === 'signup' && !$('f-agree')?.checked) {
      errEl.textContent = 'Нужно принять условия оферты';
      return;
    }
    if (authMode === 'signup' && !$('f-pd')?.checked) {
      errEl.textContent = 'Нужно согласие на обработку персональных данных — без него мы не сможем создать личный кабинет';
      return;
    }
    $('f-submit').disabled = true;
    try {
      if (authMode === 'login') {
        await signInWithEmailAndPassword(state.auth, email, pass);
      } else {
        await recordOwnerInRussia(email);
        window.zalGoal?.('signup');
        const cred = await createUserWithEmailAndPassword(state.auth, email, pass);
        await setDoc(doc(state.db, 'users', cred.user.uid), {
          email, createdAt: Timestamp.fromDate(new Date()),
          offerAcceptedAt: Timestamp.fromDate(new Date()),
          pdConsentAt: Timestamp.fromDate(new Date()),
          pdConsentEdition: LEGAL_EDITION,
        }, { merge: true });
        linkOwnerInRussia(cred.user);
        // Без подтверждения почты заведение не создать — защита от регистрации на чужой адрес.
        // Письмо не ушло (почта сервера недоступна) — экран подтверждения
        // скажет об этом честно, а не «мы отправили».
        state.verifyMailError = '';
        try { await sendAuthEmail('verifyEmail', cred.user.email, () => sendEmailVerification(cred.user)); } catch (e) { state.verifyMailError = e?.message || String(e); }
        // Пароль сгенерирован случайно — по этому письму владелец задаст свой.
        try { await sendAuthEmail('passwordReset', email, () => sendPasswordResetEmail(state.auth, email)); } catch (_) {}
      }
      // Дальше экран сменит onAuthStateChanged.
    } catch (e) {
      errEl.textContent = authErrorMessage(e);
      $('f-submit').disabled = false;
    }
  };
  $('f-submit').onclick = submit;
  if ($('f-pass')) $('f-pass').addEventListener('keydown', (e) => { if (e.key === 'Enter') submit(); });
}

function screenLoading() {
  screenEl().innerHTML = `<div class="brand">ZalPOS</div><div class="spinner"></div>`;
}

// ---------- ПОДТВЕРЖДЕНИЕ ПОЧТЫ ----------

function screenVerifyEmail() {
  const email = state.auth.currentUser?.email || '';
  screenEl().innerHTML = `
    <div class="brand">ZalPOS</div>
    <h1>Подтвердите почту</h1>
    ${state.verifyMailError ? `<div class="card" style="border-color:var(--danger);background:var(--danger-soft)"><p class="small" style="margin:0;color:var(--danger)"><b>Письмо пока не отправилось.</b> ${esc(state.verifyMailError)}. Нажмите «Отправить письмо ещё раз» через минуту. Если не помогает — напишите нам в чат поддержки на сайте.</p></div>` : ''}
    <p class="muted">${state.verifyMailError ? 'Письмо придёт' : 'Мы отправили письмо'} со ссылкой на <b>${esc(email)}</b>.
    Перейдите по ней, потом вернитесь сюда и нажмите «Проверить» —
    создание заведения открывается только после этого. Если регистрировались
    только что — придёт и второе письмо, со ссылкой, чтобы задать пароль для
    входа (пароль при регистрации не спрашивали специально).</p>
    <div class="card">
      <button class="btn btn-primary" id="f-verify-check">Проверить</button>
      <button class="btn btn-ghost" id="f-verify-resend" style="margin-top:10px">Отправить письмо ещё раз</button>
      <div id="f-verify-msg" class="small muted" style="margin-top:8px"></div>
    </div>
    <button class="btn btn-ghost" id="f-signout">Выйти</button>
  `;

  $('f-verify-check').onclick = async () => {
    const msgEl = $('f-verify-msg');
    $('f-verify-check').disabled = true;
    try {
      await state.auth.currentUser.reload();
      if (state.auth.currentUser.emailVerified) {
        route();
      } else {
        msgEl.textContent = 'Пока не подтверждено — проверьте почту (и папку «Спам»).';
      }
    } catch (e) {
      msgEl.textContent = `Не удалось проверить: ${e?.message || e}`;
    } finally {
      $('f-verify-check').disabled = false;
    }
  };

  $('f-verify-resend').onclick = async () => {
    const msgEl = $('f-verify-msg');
    $('f-verify-resend').disabled = true;
    try {
      await sendAuthEmail('verifyEmail', state.auth.currentUser.email,
        () => sendEmailVerification(state.auth.currentUser));
      msgEl.textContent = 'Письмо отправлено ещё раз.';
      if (state.verifyMailError) { state.verifyMailError = ''; screenVerifyEmail(); $('f-verify-msg').textContent = 'Письмо отправлено — проверьте почту (и папку «Спам»).'; }
    } catch (e) {
      msgEl.textContent = `Не удалось отправить: ${e?.message || e}`;
    } finally {
      $('f-verify-resend').disabled = false;
    }
  };

  $('f-signout').onclick = () => signOut(state.auth);
}

// ---------- СОЗДАНИЕ ЗАВЕДЕНИЯ ----------

function screenOnboarding() {
  // Без подтверждённой почты заведение не создаём; сервер проверяет то же.
  if (!state.auth.currentUser?.emailVerified) {
    return screenVerifyEmail();
  }

  let selectedPaletteId = PREMIUM_PALETTES[0].id;

  screenEl().innerHTML = `
    <div class="row" style="justify-content:space-between;align-items:flex-start;margin-bottom:8px">
      <div class="brand">ZalPOS</div>
      ${state.isSuperAdmin ? '<a href="#/admin" class="btn-link">Платформа</a>' : ''}
    </div>
    <h1>Новое заведение</h1>
    <p class="muted">Код заведения используется в ссылках и как основа
    имени Android-приложения — только латиница, цифры и дефис.</p>
    <div class="card">
      <label class="field-checkbox" style="display:flex;align-items:center;gap:8px;margin-bottom:14px">
        <input type="checkbox" id="f-is-chain" style="width:auto">
        <span>Это сеть из нескольких заведений одного владельца (общий биллинг и лояльность на все точки)</span>
      </label>
      <div id="f-chain-fields" style="display:none">
        <label class="field"><span>Название сети</span>
          <input id="f-chain-name" placeholder="Сеть «Лето»">
        </label>
        <label class="field"><span>Код сети</span>
          <input id="f-chain-slug" placeholder="leto">
        </label>
        <div class="small muted" style="margin:-6px 0 14px">Ниже — первая точка сети. Ещё точки можно
        добавить позже из личного кабинета кнопкой «Добавить точку сети».</div>
      </div>
      <label class="field"><span id="f-name-label">Название заведения</span>
        <input id="f-name" placeholder="Кафе «Лето»">
      </label>
      <label class="field"><span id="f-slug-label">Код заведения</span>
        <input id="f-slug" placeholder="kafe-leto">
      </label>
      <label class="field"><span>Тип заведения</span>
        <select id="f-venue-type">
          <option value="hookah">Кальянная / лаунж</option>
          <option value="restaurant">Ресторан</option>
          <option value="cafe">Кафе / кофейня</option>
          <option value="bar">Бар</option>
        </select>
      </label>
      <div class="small muted" style="margin:-6px 0 14px">От типа зависят слова в приложении гостя
      («позвать кальянщика» или «позвать официанта») и кнопки вызова за столом. Сменить можно на кассе:
      Настройки → Профиль заведения.</div>
      <label class="field"><span>Лейбл в приложении (короткое имя под иконкой)</span>
        <input id="f-brand-name" placeholder="Оставьте пустым — возьмём из названия" maxlength="12">
      </label>
      <div class="small muted" style="margin-bottom:8px">Цветовая гамма клиентского приложения — выберите готовую или настройте свою ниже, сменить можно и позже в разделе «Брендинг»</div>
      ${paletteSwatchesHtml(selectedPaletteId)}

      <div class="small muted" style="margin:14px 0 8px">Свои цвета</div>
      ${colorFieldHtml('f-color-primary', 'Основной', PREMIUM_PALETTES[0].primaryColor, true)}
      ${colorFieldHtml('f-color-secondary', 'Вторичный', PREMIUM_PALETTES[0].secondaryColor, true)}
      ${colorFieldHtml('f-color-button', 'Кнопки', PREMIUM_PALETTES[0].buttonColor, true)}
      ${colorFieldHtml('f-color-bg', 'Фон', PREMIUM_PALETTES[0].backgroundColor, true)}
      ${colorFieldHtml('f-color-text', 'Текст', PREMIUM_PALETTES[0].textColor, true)}
      <div id="f-contrast-warning" class="small" style="color:var(--warning);margin:4px 0 12px"></div>

      <div class="small muted" style="margin-bottom:8px">Предпросмотр</div>
      <div id="f-brand-preview" style="border-radius:14px;padding:16px;border:1px solid var(--border);margin-bottom:16px">
        <div id="f-preview-title" style="font-weight:700;margin-bottom:12px"></div>
        <button id="f-preview-btn" type="button" style="width:auto;padding:10px 20px;border-radius:12px;border:none;font-weight:600">Оплатить</button>
      </div>

      <div id="f-error" class="small" style="color:var(--danger);margin-bottom:10px"></div>
      <button class="btn btn-primary" id="f-submit">Создать заведение</button>
    </div>
    <button class="btn btn-ghost" id="f-signout">Выйти</button>
  `;

  const nameEl = $('f-name');
  const slugEl = $('f-slug');
  let slugTouched = false;
  slugEl.addEventListener('input', () => { slugTouched = true; });
  nameEl.addEventListener('input', () => {
    // Код подставляем из названия сам, пока владелец не начал править его
    // руками — после первой правки больше не перезаписываем.
    if (!slugTouched) slugEl.value = slugify(nameEl.value);
  });

  const chainNameEl = $('f-chain-name');
  const chainSlugEl = $('f-chain-slug');
  let chainSlugTouched = false;
  chainSlugEl.addEventListener('input', () => { chainSlugTouched = true; });
  chainNameEl.addEventListener('input', () => {
    if (!chainSlugTouched) chainSlugEl.value = slugify(chainNameEl.value);
  });
  const applyChainToggle = (isChain) => {
    $('f-chain-fields').style.display = isChain ? '' : 'none';
    $('f-name-label').textContent = isChain ? 'Название первой точки' : 'Название заведения';
    $('f-slug-label').textContent = isChain ? 'Код первой точки' : 'Код заведения';
    $('f-submit').textContent = isChain ? 'Создать сеть' : 'Создать заведение';
  };
  $('f-is-chain').addEventListener('change', (e) => applyChainToggle(e.target.checked));
  // Пришёл с лендинга с тарифом сети — сразу отмечаем «Это сеть».
  if (window.localStorage.getItem('presetIsChain') === '1') {
    $('f-is-chain').checked = true;
    applyChainToggle(true);
  }

  document.querySelectorAll('.palette-swatch').forEach((el) => {
    el.onclick = () => {
      selectedPaletteId = el.dataset.palette;
      document.querySelectorAll('.palette-swatch').forEach((s) => {
        s.classList.toggle('selected', s.dataset.palette === selectedPaletteId);
      });
      const palette = PREMIUM_PALETTES.find((p) => p.id === selectedPaletteId);
      if (palette) applyPaletteToColorInputs(palette);
    };
  });
  BRANDING_COLOR_FIELD_IDS.forEach((id) => {
    $(id)?.addEventListener('input', () => {
      $(`${id}-hex`).textContent = $(id).value;
      updateBrandPreview();
    });
  });
  $('f-brand-name')?.addEventListener('input', updateBrandPreview);
  updateBrandPreview();

  // Сеть создана, а первая точка нет (например, занят код) — повторное
  // нажатие не должно заводить вторую сеть.
  let createdChainId = null;
  $('f-submit').onclick = async () => {
    const isChain = $('f-is-chain').checked;
    const name = nameEl.value.trim();
    // Код вписали по-русски или с пробелами — приводим к латинице сами.
    const slug = slugify(slugEl.value);
    const chainName = chainNameEl.value.trim();
    const chainSlug = slugify(chainSlugEl.value);
    if (slug) slugEl.value = slug;
    if (chainSlug) chainSlugEl.value = chainSlug;
    const label = $('f-brand-name').value.trim();
    const errEl = $('f-error');
    errEl.textContent = '';
    if (isChain && chainName.length < 2) {
      errEl.textContent = 'Введите название сети';
      return;
    }
    if (isChain && !chainSlug) {
      errEl.textContent = 'Код сети не получился из названия автоматически (например, из-за кириллицы) — впишите его латиницей вручную';
      return;
    }
    if (name.length < 2) {
      errEl.textContent = isChain ? 'Введите название первой точки' : 'Введите название заведения';
      return;
    }
    if (!slug) {
      errEl.textContent = (isChain ? 'Код точки' : 'Код заведения') + ' не получился из названия автоматически (например, из-за кириллицы) — впишите его латиницей вручную';
      return;
    }
    $('f-submit').disabled = true;
    try {
      // Тариф, выбранный на лендинге: пробный период от него не зависит, он
      // определяет лимиты и цену после триала.
      const chosenPlanId = window.localStorage.getItem('selectedPlanId');
      // «Купить сразу»: заведение создаётся обычным путём, а оплата
      // открывается сразу, до кабинета.
      const skipTrial = window.localStorage.getItem('skipTrial') === '1';
      const chosenPeriod = ['semiannual', 'yearly'].includes(window.localStorage.getItem('selectedBillingPeriod'))
        ? window.localStorage.getItem('selectedBillingPeriod') : 'monthly';

      // Сеть: сначала пустая сеть, потом первая точка с её chainId.
      let chainId = isChain ? createdChainId : null;
      if (isChain && !chainId) {
        const chainRes = await callSaasGateway(
          'createChain',
          { name: chainName, slug: chainSlug, ...(chosenPlanId ? { planId: chosenPlanId } : {}), ...partnerRefBody() }
        );
        chainId = chainRes.data.chainId;
        createdChainId = chainId;
      }
      const res = await callSaasGateway(
        'createTenant',
        {
          name, slug, venueType: $('f-venue-type').value,
          ...(chosenPlanId && !isChain ? { planId: chosenPlanId } : {}), ...(chainId ? { chainId } : {}), ...partnerRefBody(),
        }
      );
      forgetPartnerRef();
      window.localStorage.removeItem('selectedPlanId');
      window.localStorage.removeItem('skipTrial');
      window.localStorage.removeItem('presetIsChain');
      window.localStorage.removeItem('selectedBillingPeriod');
      const tenantId = res.data.tenantId;
      state.activeTenantId = tenantId;
      // Сервер завёл брендинг по умолчанию — дописываем выбранные цвета и
      // лейбл (у сети — в брендинг самой сети: его читают приложения гостей).
      // Цвета берём из полей, чтобы учесть ручные правки поверх гаммы.
      const appName = label || (isChain ? chainName : name);
      try {
        await writeBrandingConfig(tenantId, {
          appName,
          shortName: appName.slice(0, 12),
          primaryColor: $('f-color-primary').value,
          secondaryColor: $('f-color-secondary').value,
          buttonColor: $('f-color-button').value,
          backgroundColor: $('f-color-bg').value,
          textColor: $('f-color-text').value,
        }, chainId);
      } catch (_) {
        // Необязательный шаг: заведение уже работает с брендингом по умолчанию.
      }
      // «Купить сразу» — на оплату до отрисовки кабинета. Не открылась —
      // говорим об этом: заведение уже создано, оплатить можно из кабинета.
      if (skipTrial && chosenPlanId) {
        const paid = await startCheckout(tenantId, chosenPlanId, chosenPeriod, chainId);
        if (!paid) {
          toast('Не удалось перейти к оплате — заведение создано, оплатите его во вкладке «Тарифы»');
        }
        return;
      }
      // Новое членство придёт через watchMemberships, экран перерисуется сам.
    } catch (e) {
      errEl.textContent = `Не удалось создать заведение: ${e?.message || e}`;
      $('f-submit').disabled = false;
    }
  };

  $('f-signout').onclick = () => signOut(state.auth);
}

// ---------- ЛИЧНЫЙ КАБИНЕТ ----------

const TIMEZONE_OPTIONS = [
  { id: 'Europe/Kaliningrad', label: 'Калининград (UTC+2)' },
  { id: 'Europe/Moscow', label: 'Москва (UTC+3)' },
  { id: 'Europe/Riga', label: 'Рига / Вильнюс / Таллин (UTC+2/+3)' },
  { id: 'Europe/Kyiv', label: 'Киев (UTC+2/+3)' },
  { id: 'Europe/Minsk', label: 'Минск (UTC+3)' },
  { id: 'Asia/Yekaterinburg', label: 'Екатеринбург (UTC+5)' },
  { id: 'Asia/Almaty', label: 'Алма-Ата (UTC+6)' },
  { id: 'Asia/Novosibirsk', label: 'Новосибирск (UTC+7)' },
  { id: 'Asia/Vladivostok', label: 'Владивосток (UTC+10)' },
];

// Вопросы, которые на самом деле задают при выборе и подключении.
// Галочка согласия в «Поддержке»: отметили один раз — дальше стоит сама
// (каждое обращение всё равно хранит своё согласие с датой и редакцией).
const SUPPORT_CONSENT_KEY = 'zalpos-support-consent';
function supportConsentGiven() {
  try { return window.localStorage.getItem(SUPPORT_CONSENT_KEY) === LEGAL_EDITION; } catch (_) { return false; }
}
function rememberSupportConsent() {
  try { window.localStorage.setItem(SUPPORT_CONSENT_KEY, LEGAL_EDITION); } catch (_) {}
}

const FAQ_ITEMS = [
  { q: 'Что входит в пробный период?', a: 'Все функции выбранного тарифа. Оплата не запрашивается, пока пробный период не закончится, банковская карта не нужна. Срок указан в карточке тарифа. В пробный период тариф можно бесплатно поменять в разделе «Оплата», например чтобы попробовать тариф с ИИ-помощником.' },
  { q: 'Что будет, если не оплатить вовремя?', a: 'Касса и приложение на всех устройствах заведения блокируются сразу после окончания оплаченного периода. Данные при этом хранятся ещё 10 дней: оплатите за это время, и всё вернётся как было. Потом данные удаляются безвозвратно.' },
  { q: 'Как подключить планшет на кассе?', a: 'В кабинете откройте «Устройства» и нажмите «Собрать APK». Через несколько минут появится касса, собранная именно для вашего заведения. Скачайте её на планшет и откройте: она подключится сама, коды вводить не нужно. Если вы ставили общую демо-кассу, нажмите в ней «Присоединить планшет к заведению» и введите код заведения и код приглашения из того же раздела.' },
  { q: 'Можно ли сменить тариф позже?', a: 'Да, в кабинете в разделе «Тарифы», без обращения в поддержку. В пробный период — бесплатно и сразу. После оплаты новый тариф начнёт действовать сразу после его оплаты, а оставшиеся оплаченные дни не сгорят: они пересчитаются по цене нового тарифа и добавятся к сроку.' },
  { q: 'Есть ли фискализация чеков (54-ФЗ)?', a: 'Да. Касса отправляет чек с позициями, ставками НДС и способами оплаты в ваш регистратор АТОЛ в заведении или в облачную кассу (АТОЛ Онлайн, OrangeData). Саму ККТ с фискальным накопителем, договор с ОФД и регистрацию в ФНС оформляете вы: система к ним подключается, но не заменяет их. Карты у стойки принимаются через терминал любого банка: Сбер, ВТБ, Альфа-Банк, Т-Банк, Газпромбанк, ПСБ, Райффайзенбанк, Совкомбанк и ещё два десятка. Если Windows-касса подключена к терминалу кабелем, сумма уходит на него сама через программу банка (UPOS у Сбера, ARCUS 2 и другие). Нет терминала? Касса покажет QR СБП на экране. Онлайн-оплата из приложения идёт через интернет-эквайринг вашего банка. Всё настраивается в разделе «Интеграции» на кассе.' },
  { q: 'Где хранятся данные заведения?', a: 'На наших серверах в России: имена, телефоны и адреса гостей, имена сотрудников, а также меню, чеки, смены и склад. Данные гостей и сотрудников за границу не уходят, поэтому из-за ZalPOS подавать что-то в Роскомнадзор вам не нужно. Резервная копия делается каждый час и хранится в зашифрованном виде в другом городе России. Другие заведения платформы ваших данных не видят: это закреплено правилами доступа и проверено автотестами.' },
  { q: 'Сколько сотрудников и устройств можно подключить?', a: 'Сотрудников — сколько угодно на любом тарифе. Число устройств с кассой (планшетов, телефонов, компьютеров) указано в карточке тарифа, отдельно за устройство платить не нужно. На устройстве сверх лимита касса не откроется: удалите неиспользуемое в кабинете на вкладке «Устройства» (удалённое можно восстановить 30 дней) или перейдите на тариф с большим числом устройств. Обновление или переустановка кассы на том же планшете нового места не занимает: это то же устройство. Онлайн-касса (ККТ) для фискальных чеков покупается отдельно у её поставщика.' },
  { q: 'Что будет с данными, если я перестану пользоваться?', a: 'После отмены подписки данные хранятся 10 дней (грейс-период), затем удаляются безвозвратно. Копию заведения можно скачать самостоятельно: Кабинет · Настройки → «Скачать бэкап». В файле будут меню, зал, чеки, смены, склад и бонусы. Очень большое заведение выгрузим по запросу в поддержку.' },
  { q: 'Можно ли принимать доставку через своё приложение?', a: 'Да. Включите «Заказы с собой и доставка», и в меню приложения гостя появится кнопка «Доставка или с собой». Заказ приходит на кассу с именем и телефоном гостя: вы перезваниваете, подтверждаете, и позиции встают в чек. Табак, кальяны и алкоголь в такой заказ не попадают, их нельзя продавать дистанционно. Процент с заказов мы не берём.' },
  { q: 'Куда приходят деньги, когда гость платит из приложения?', a: 'Сразу на расчётный счёт заведения, через ваш интернет-эквайринг: Т-Банк, Сбербанк, Альфа-Банк, ВТБ, МТС Банк, Райффайзенбанк (СБП), Робокассу или другой банк на шлюзе RBS. ZalPOS деньги не принимает и не хранит. Комиссию берёт банк по вашему договору, возвраты делаются в его личном кабинете. Чек по 54-ФЗ пробивает ваша онлайн-касса.' },
  { q: 'Откуда фото блюд в демо-заведении?', a: 'Это фото со свободных фотостоков, просто для примера. В вашем заведении будут ваше меню и ваши фото. Авторы и лицензии указаны на отдельной странице.', link: { href: '#/demo-photos', text: 'Авторы фото →' } },
];

function screenDashboard() {
  screenEl().classList.add('has-tabbar');
  markScreen();
  rememberVenue();
  // Переключатель заведения — в боковом меню, доступен с любой вкладки.
  screenEl().innerHTML = `<div id="dash-body"><div class="spinner"></div></div>`;
  watchDashboardData(state.activeTenantId);
}

// Свои SVG-иконки вместо эмодзи: у эмодзи разная палитра и размеры, ряд
// выглядел случайным. Один viewBox 24×24, цвет задаёт фон чипа.
// Иконки разделов — свой набор в стиле ZalPOS: тонкая линия на сетке 24,
// скруглённые концы и одна медная деталь у каждой (как ромб в логотипе):
// .ac — медная линия, .ac-f — медная заливка (цвет — в console.css).
const NAV_ICON_PATHS = {
  home: '<path d="M4 10.4 12 4l8 6.4"/><path d="M6 9.2v10a.8.8 0 0 0 .8.8h10.4a.8.8 0 0 0 .8-.8v-10"/><path class="ac" d="M10 20v-3.6a2 2 0 0 1 4 0V20"/>',
  book: '<path d="M12 7.2C10.2 5.8 7.7 5.2 4.5 5.2v12.6c3.2 0 5.7.6 7.5 2 1.8-1.4 4.3-2 7.5-2V5.2c-3.2 0-5.7.6-7.5 2Z"/><path d="M12 7.2v12.6"/><path class="ac-f" d="M15 5.7v4.6l1.25-.95 1.25.95V5.4Z"/>',
  device: '<rect x="6.5" y="3" width="11" height="18" rx="2.4"/><path d="M10.6 5.8h2.8"/><circle class="ac-f" cx="12" cy="17.7" r="1.05"/>',
  card: '<rect x="3" y="5.5" width="18" height="13" rx="2.4"/><path d="M3 9.6h18"/><path d="M13.5 14.6h4"/><rect class="ac" x="6" y="12.6" width="4" height="3.2" rx=".9"/>',
  gem: '<path d="M7 4.5h10l3.5 4.8L12 19.8 3.5 9.3Z"/><path d="M3.5 9.3h17"/><path d="M9.6 9.3 12 19.8l2.4-10.5"/><path class="ac-f" d="M9.6 9.3 12 4.8l2.4 4.5Z"/>',
  palette: '<path d="M12 3.6a8.4 8.4 0 1 0 0 16.8c1.15 0 1.8-.8 1.8-1.7 0-1.15-1-1.6-1-2.6 0-.9.7-1.6 1.6-1.6h2.2a3.8 3.8 0 0 0 3.8-3.9c0-4-3.8-7-8.4-7Z"/><circle cx="7.6" cy="11.4" r=".95"/><circle cx="14.6" cy="7.9" r=".95"/><circle class="ac-f" cx="10.1" cy="7.7" r="1.2"/>',
  users: '<circle cx="9" cy="8.6" r="3.2"/><path d="M3.5 19.6c.4-3.2 2.7-5.3 5.5-5.3s5.1 2.1 5.5 5.3"/><path class="ac" d="M15.4 5.6a2.9 2.9 0 0 1 0 5.8M17.3 14.4c1.8.6 2.9 2.4 3.2 5.2"/>',
  spark: '<path d="M10.5 5c.6 3.7 2.4 5.5 6 6.1-3.6.6-5.4 2.4-6 6.1-.6-3.7-2.4-5.5-6-6.1 3.6-.6 5.4-2.4 6-6.1Z"/><path class="ac-f" d="M18 3.4l.65 1.75 1.75.65-1.75.65L18 8.2l-.65-1.75-1.75-.65 1.75-.65Z"/>',
  user: '<rect x="3" y="5" width="18" height="14" rx="2.4"/><circle cx="9" cy="10.9" r="2.2"/><path d="M5.9 16.2c.5-1.6 1.6-2.4 3.1-2.4s2.6.8 3.1 2.4"/><path class="ac" d="M14.6 10.2h3.6M14.6 13.6h2.4"/>',
  gear: '<path d="M4 7h8.6M17.4 7H20M4 12h2.6M11.4 12H20M4 17h10.6"/><circle cx="15" cy="7" r="2.1"/><circle cx="9" cy="12" r="2.1"/><circle class="ac-f" cx="17.2" cy="17" r="2.1"/>',
  question: '<circle cx="12" cy="12" r="8.5"/><path d="M9.7 9.7a2.4 2.4 0 1 1 3.5 2.1c-.75.4-1.2.9-1.2 1.7v.3"/><circle class="ac-f" cx="12" cy="16.6" r="1.05"/>',
  chat: '<path d="M20 12.1c0 3.6-3.6 6.4-8 6.4-1.1 0-2.15-.2-3.1-.5l-4.4 1.5 1.25-3.4C4.65 14.9 4 13.6 4 12.1c0-3.6 3.6-6.4 8-6.4s8 2.8 8 6.4Z"/><circle class="ac-f" cx="8.5" cy="12.1" r="1"/><circle class="ac-f" cx="12" cy="12.1" r="1"/><circle class="ac-f" cx="15.5" cy="12.1" r="1"/>',
  logout: '<path d="M13.5 4.5H7.2a2.2 2.2 0 0 0-2.2 2.2v10.6a2.2 2.2 0 0 0 2.2 2.2h6.3"/><path class="ac" d="M10.5 12H20M16.8 8.8 20 12l-3.2 3.2"/>',
  badge: '<path d="M12 3.5 19 6v5.4c0 4.3-2.9 7.8-7 9.1-4.1-1.3-7-4.8-7-9.1V6Z"/><path class="ac" d="M8.8 12.2l2.2 2.2 4.2-4.6"/>',
  building: '<path d="M5 11.4v8.1h14v-8.1"/><path d="M10 19.5v-4.6h4v4.6"/><path class="ac" d="M4 9.6 5.4 4.5h13.2L20 9.6a2 2 0 0 1-4 0 2 2 0 0 1-4 0 2 2 0 0 1-4 0 2 2 0 0 1-4 0Z"/>',
  bell: '<path d="M6.5 16.4V11a5.5 5.5 0 0 1 11 0v5.4l1.6 1.6H4.9Z"/><path d="M12 3.4v2.1"/><path class="ac" d="M10.1 20.4a2.1 2.1 0 0 0 3.8 0"/>',
  list: '<path d="M9.5 7h10M9.5 12h10M9.5 17h6.5"/><circle class="ac-f" cx="5.4" cy="7" r="1.15"/><circle class="ac-f" cx="5.4" cy="12" r="1.15"/><circle class="ac-f" cx="5.4" cy="17" r="1.15"/>',
  lock: '<rect x="5" y="10.5" width="14" height="10" rx="2.4"/><path d="M8.5 10.5V8a3.5 3.5 0 0 1 7 0v2.5"/><circle class="ac-f" cx="12" cy="14.6" r="1.25"/><path class="ac" d="M12 15.6v1.8"/>',
  plus: '<path d="M12 20.5s6.5-5.6 6.5-10.7a6.5 6.5 0 0 0-13 0c0 5.1 6.5 10.7 6.5 10.7Z"/><path class="ac" d="M12 7v5.6M9.2 9.8h5.6"/>',
  back: '<path d="M19.5 12h-14"/><path class="ac" d="M10.5 6.5 5 12l5.5 5.5"/>',
  upload: '<path d="M4.5 14.5v3.3a2.2 2.2 0 0 0 2.2 2.2h10.6a2.2 2.2 0 0 0 2.2-2.2v-3.3"/><path d="M7.5 9 12 4.5 16.5 9"/><path class="ac" d="M12 4.8v10"/>',
  heart: '<path d="M12 19.6s-7.5-4.4-7.5-9.9A4.1 4.1 0 0 1 12 7.4a4.1 4.1 0 0 1 7.5 2.3c0 5.5-7.5 9.9-7.5 9.9Z"/><path class="ac" d="M8.4 10.6h2.1l1-1.6 1.4 3.2 1-1.6h1.7"/>',
  box: '<path d="M4 8.2 12 4.4l8 3.8v7.6L12 19.6 4 15.8Z"/><path d="M4 8.2l8 3.8 8-3.8M12 12v7.6"/><path class="ac" d="M8 6.3l8 3.8"/>',
  scooter: '<circle cx="6.5" cy="16.5" r="2.4"/><circle cx="17.5" cy="16.5" r="2.4"/><path d="M8.9 16.5h6.2l-1.6-6.3h-3.2M13.5 10.2l1.1-3.7h2.1"/><path class="ac" d="M3.5 9.2h4.6M2.8 12.2h3.6"/>',
};

function navIconHtml(name, color) {
  // Значок — линейный, цвета текста: цветные плитки под каждым разделом
  // спорили между собой и с содержимым. [color] больше не нужен.
  void color;
  return `<span class="nav-icon"><svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${NAV_ICON_PATHS[name] || ''}</svg></span>`;
}

// Провайдеры ИИ — те же значения, что AiVendors в
// lib/services/ai/ai_settings.dart и AI_VENDOR_DEFAULTS в saas-gateway.
const AI_VENDORS = [
  { id: 'tooken', title: 'Tooken Club', baseUrl: 'https://tooken.club/v1', model: 'gpt-4o-mini',
    hint: 'Ключ из личного кабинета tooken.club', models: ['gpt-4o-mini', 'gpt-4o', 'claude-sonnet-4-5', 'deepseek-chat'] },
  { id: 'darkapi', title: 'DarkAPI', baseUrl: 'https://darkapi.shop/v1', model: 'deepseek-chat',
    hint: 'Ключ из кабинета darkapi.shop — там же адрес API', models: ['deepseek-chat', 'deepseek-reasoner'],
    note: 'Имена моделей у DarkAPI свои — сверьте с кабинетом darkapi.shop.' },
  { id: 'gemini', title: 'Google Gemini', baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai', model: 'gemini-flash-latest',
    hint: 'Ключ из Google AI Studio (aistudio.google.com → Get API key)', models: ['gemini-flash-latest', 'gemini-flash-lite-latest', 'gemini-pro-latest'],
    note: 'Google не пускает к Gemini API из России — нужен прокси в «Адресе API» или резервный провайдер.' },
  { id: 'custom', title: 'Свой шлюз', baseUrl: '', model: 'gpt-4o-mini',
    hint: 'Ключ из кабинета вашего шлюза', models: [], note: 'Любой OpenAI- или Anthropic-совместимый шлюз — укажите его адрес.' },
];
const aiVendor = (id) => AI_VENDORS.find((v) => v.id === id) || AI_VENDORS[0];
// Шлюзы дополнительных ключей: основные и те, что касса понимает только в
// очереди дополнительных (AiVendors.presets в кассе, AI_EXTRA_VENDOR_DEFAULTS
// на сервере — держать синхронно).
const AI_EXTRA_MAX = 8;
const AI_EXTRA_VENDORS = [
  ...AI_VENDORS.filter((v) => v.id !== 'custom'),
  { id: 'openrouter', title: 'OpenRouter', baseUrl: 'https://openrouter.ai/api/v1', model: 'openai/gpt-4o-mini',
    hint: 'Ключ из openrouter.ai/keys', models: ['openai/gpt-4o-mini', 'openai/gpt-4o', 'deepseek/deepseek-chat'] },
  { id: 'deepseek', title: 'DeepSeek', baseUrl: 'https://api.deepseek.com/v1', model: 'deepseek-chat',
    hint: 'Ключ из platform.deepseek.com', models: ['deepseek-chat', 'deepseek-reasoner'] },
  { id: 'openai', title: 'OpenAI', baseUrl: 'https://api.openai.com/v1', model: 'gpt-4o-mini',
    hint: 'Ключ из platform.openai.com', models: ['gpt-4o-mini', 'gpt-4o'], note: 'Из России без прокси в «Адресе API» может не работать.' },
  { id: 'anthropic', title: 'Anthropic (Claude)', baseUrl: 'https://api.anthropic.com/v1', model: 'claude-haiku-5-5', anthropic: true,
    hint: 'Ключ из console.anthropic.com', models: ['claude-haiku-5-5', 'claude-sonnet-5-5'], note: 'Из России без прокси в «Адресе API» может не работать.' },
  AI_VENDORS.find((v) => v.id === 'custom'),
];
const aiExtraVendor = (id) => AI_EXTRA_VENDORS.find((v) => v.id === id) || AI_EXTRA_VENDORS[AI_EXTRA_VENDORS.length - 1];
const aiExtraIsAnthropic = (k) => !!aiExtraVendor(k.vendor).anthropic || (k.vendor === 'custom' && k.format === 'anthropic');

// Меню кабинета — по группам: каждый день, заведение, подписка, помощь.
// Порядок групп и подписи — для владельца, который заходит с телефона.
const DASHBOARD_NAV = [
  { id: 'overview', icon: 'home', color: '#2F6FED', label: 'Обзор', group: '' },
  { id: 'stock', icon: 'box', color: '#22C55E', label: 'Склад', group: 'Каждый день', hint: 'остатки, фудкост, закупка' },
  { id: 'guests', icon: 'heart', color: '#E11D48', label: 'Гости', group: 'Каждый день', hint: 'отзывы, «Вернуть гостя»' },
  { id: 'delivery', icon: 'scooter', color: '#16A34A', label: 'Доставка', group: 'Каждый день', hint: 'курьеры, цены, районы' },
  { id: 'devices', icon: 'device', color: '#0EA5E9', label: 'Устройства', group: 'Заведение', hint: 'кассы и планшеты' },
  { id: 'team', icon: 'users', color: '#10B981', label: 'Команда', group: 'Заведение', hint: 'сотрудники и PIN' },
  { id: 'branding', icon: 'palette', color: '#EC4899', label: 'Брендинг', group: 'Заведение', hint: 'приложение гостя, QR' },
  { id: 'ai', icon: 'spark', color: '#A855F7', label: 'ИИ', group: 'Заведение', hint: 'помощник и разборы' },
  { id: 'settings', icon: 'gear', color: '#64748B', label: 'Настройки', group: 'Заведение', hint: 'табло, киоск, бот, вебхуки' },
  { id: 'import', icon: 'upload', color: '#14B8A6', label: 'Перенос данных', group: 'Заведение', hint: 'из другой кассы' },
  { id: 'plans', icon: 'gem', color: '#8B5CF6', label: 'Тарифы', group: 'Подписка', hint: 'выбрать или сменить тариф' },
  { id: 'billing', icon: 'card', color: '#F59E0B', label: 'Оплата', group: 'Подписка', hint: 'счета, «Приведи коллегу»' },
  { id: 'profile', icon: 'user', color: '#06B6D4', label: 'Профиль', group: 'Аккаунт', hint: 'почта, пароль, выход' },
  { id: 'guide', icon: 'book', color: '', label: 'Инструкция', group: 'Помощь' },
  { id: 'faq', icon: 'question', color: '#EF4444', label: 'Частые вопросы', group: 'Помощь' },
  { id: 'support', icon: 'chat', color: '#22C55E', label: 'Поддержка', group: 'Помощь' },
];

// Точки одной сети — под общим <optgroup>, иначе у владельца сети из пяти
// точек получается плоский список похожих названий.
function tenantSwitcherOptionsHtml() {
  const option = (t) => `<option value="${esc(t.id)}" ${t.id === state.activeTenantId ? 'selected' : ''}>${esc(t.name || t.id)}</option>`;
  const standalone = state.tenants.filter((t) => !t.chainId);
  const chainGroups = new Map();
  state.tenants.forEach((t) => {
    if (!t.chainId) return;
    if (!chainGroups.has(t.chainId)) chainGroups.set(t.chainId, { name: t.chainName || t.chainId, items: [] });
    chainGroups.get(t.chainId).items.push(t);
  });
  let html = standalone.map(option).join('');
  chainGroups.forEach((group) => {
    html += `<optgroup label="Сеть «${esc(group.name)}»">${group.items.map(option).join('')}</optgroup>`;
  });
  return html;
}

function dashboardNavHtml(activeTab, showBillingDot, tenantName, chainId) {
  const activeMeta = DASHBOARD_NAV.find((t) => t.id === activeTab);
  return `
    <div class="dash-topbar">
      <button class="hamburger-btn" id="f-nav-open" aria-label="Меню">
        <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M4 7h16M4 12h16M4 17h10"/></svg>
      </button>
      <div class="dash-topbar-title">
        <div class="dash-topbar-tenant">${esc(tenantName || 'ZalPOS')}</div>
        <div class="dash-topbar-tab">${esc(activeMeta?.label || '')}</div>
      </div>
      <button type="button" class="dash-guide-btn f-dash-tab${activeTab === 'guide' ? ' active' : ''}" data-tab="guide" aria-label="Инструкция">
        ${navIconHtml('book')}<span>Инструкция</span>
      </button>
      ${themeToggleHtml()}
      <span class="brand-gem" aria-hidden="true"></span>
    </div>
    <div class="nav-backdrop" id="nav-backdrop"></div>
    <div class="nav-drawer" id="nav-drawer">
      <div class="nav-drawer-brand"><span class="brand-gem" aria-hidden="true"></span>ZalPOS${themeToggleHtml()}</div>
      ${state.tenants.length > 1 ? `
        <label class="field"><span>Заведение</span>
          <select id="f-nav-tenant-pick">
            ${tenantSwitcherOptionsHtml()}
          </select>
        </label>
      ` : `<div class="nav-drawer-tenant">${esc(tenantName || '')}</div>`}
      ${DASHBOARD_NAV.map((t, i) => `
        ${t.group && t.group !== (DASHBOARD_NAV[i - 1] || {}).group ? `<div class="nav-group">${esc(t.group)}</div>` : ''}
        <button class="nav-item${t.id === activeTab ? ' active' : ''} f-dash-tab" data-tab="${t.id}"${t.hint ? ` title="${esc(t.hint)}"` : ''}>
          ${navIconHtml(t.icon, t.color)}
          <span class="nav-text"><span>${esc(t.label)}</span>${t.hint ? `<small>${esc(t.hint)}</small>` : ''}</span>
          ${t.id === 'billing' && showBillingDot ? '<span class="nav-dot"></span>' : ''}
        </button>
      `).join('')}
      ${chainId ? `
        <div class="nav-divider"></div>
        <button class="nav-item" id="f-nav-add-location">
          ${navIconHtml('plus', '#22C55E')}<span>Добавить точку сети</span>
        </button>
      ` : ''}
      ${state.isSuperAdmin ? `
        <div class="nav-divider"></div>
        <a href="#/admin" class="nav-item" style="text-decoration:none">
          ${navIconHtml('badge', '#F97316')}<span>Платформа</span>
        </a>
      ` : ''}
      ${state.partner ? `
        <a href="#/partner" class="nav-item" style="text-decoration:none">
          ${navIconHtml('users', '#14B8A6')}<span>Кабинет менеджера</span>
        </a>
      ` : ''}
      <div class="nav-divider"></div>
      <button class="nav-item" id="f-nav-signout">
        ${navIconHtml('logout', '#475569')}<span>Выйти</span>
      </button>
    </div>
  `;
}

function watchDashboardData(tenantId) {
  const body = $('dash-body');
  let activeTab = 'overview';
  try {
    const pending = window.localStorage.getItem(PENDING_TAB_KEY);
    if (pending) {
      window.localStorage.removeItem(PENDING_TAB_KEY);
      if (DASHBOARD_NAV.some((t) => t.id === pending)) { activeTab = pending; rememberTab(pending); }
    } else {
      const last = rememberedTab();
      if (DASHBOARD_NAV.some((t) => t.id === last)) activeTab = last;
    }
  } catch (_) {}
  // Открытые статьи инструкции: экран перерисовывается целиком при каждом
  // обновлении данных, без этого статьи схлопывались бы сами.
  const guideOpen = new Set();
  let tenant = null;
  let invite = null;
  let devices = null; // кассы заведения: tenants/{id}/devices
  let branding = null;
  let subscription = null;
  // Подписка ещё не пришла — не пишем «Тариф не выбран» (он выбран, просто
  // данные в пути).
  let subscriptionLoaded = false;
  let members = null;
  let plans = null;
  let buildJobs = null;
  let generalSettings = null;
  // Пересчёт «сегодня» под часовой пояс заведения, когда придут настройки.
  let onGeneralSettings = null;
  let venueProfile = null;
  // Режим rf: имена сотрудников из справочника в РФ (id → имя).
  const staffNames = new Map();
  let staffNamesAsked = '';
  // Имена сотрудников — в справочнике в РФ у всех заведений; в документе
  // имя может остаться только у старой записи, ещё не перенесённой.
  const rfMode = () => true;
  /** Имя сотрудника: из документа (старая запись) или из справочника. */
  const empName = (e) => String((e && e.name) || '') || staffNames.get(e && e.id) || '';
  /** Поле «кто сделал»: в режиме rf там ссылка staff:<id>. */
  const whoName = (raw) => {
    const v = String(raw || '');
    if (!v.startsWith('staff:')) return v;
    return staffNames.get(v.slice(6)) || 'сотрудник';
  };
  /** Подтянуть имена сотрудников из справочника (один запрос на состав). */
  const loadStaffNames = async () => {
    if (!rfMode() || !employees) return;
    const ids = employees.map((e) => e.id).filter((id) => !staffNames.has(id));
    for (const sh of recentClosedShifts || []) {
      const v = String(sh.closedBy || '');
      if (v.startsWith('staff:') && !staffNames.has(v.slice(6))) ids.push(v.slice(6));
    }
    const key = [...new Set(ids)].sort().join(',');
    if (!key || key === staffNamesAsked) return;
    staffNamesAsked = key;
    try {
      const res = await piiCall({ tenantId, kind: 'pii_lookup', refs: key.split(',').map((id) => ({ k: 'staff', id })) });
      for (const r of res.staff || []) staffNames.set(String(r.id), String(r.name || ''));
      draw();
    } catch (_) {
      staffNamesAsked = ''; // спросим при следующем обновлении
    }
  };
  // ИИ: публичные настройки, ключи и несохранённые правки формы. draw()
  // перерисовывает экран целиком, поэтому правки держим в aiDraft.
  let aiPub = null;
  let aiSec = null;
  let aiLegacy = null; // настройки самой точки сети до перехода на общие
  let aiDraft = null;
  let aiAutoFixTried = false;
  let paymentHistory = null;
  // Счета для ИП и организаций и черновик формы плательщика — по той же
  // причине, что aiDraft.
  let bankInvoices = null;
  // Перенос данных из другой кассы (import-core.js — разбор выгрузок).
  // Шаги: pick → map → preview → done. Файл живёт только в браузере.
  let imp = { step: 'pick' };
  // Склад кабинета: остатки (живые) и приход по накладной УПД.
  let stockItems = null;
  let stockWatching = false;
  let stockFilter = '';
  // Перемещение между складами: выбранная позиция, откуда/куда, сколько, итог.
  let stockMove = { itemId: '', from: 'main', to: 'bar', qty: '', error: '', done: '' };
  let upd = { step: 'pick' };
  let updCore = null;
  const loadUpdCore = async () => (updCore = updCore || await import('./upd-import.js'));
  let importCore = null;
  const IMPORT_LOG_KEY = `zalposImports_${tenantId}`;
  const importLog = () => { try { return JSON.parse(window.localStorage.getItem(IMPORT_LOG_KEY) || '[]'); } catch (_) { return []; } };
  const saveImportLog = (list) => { try { window.localStorage.setItem(IMPORT_LOG_KEY, JSON.stringify(list.slice(0, 20))); } catch (_) {} };
  const loadImportCore = async () => (importCore = importCore || await import('./import-core.js'));
  // Подтверждения перед переносом (коды проверяет /recordImportConsent).
  // text — готовый HTML, без данных пользователя.
  const IMPORT_CONSENTS = [
    { id: 'partial', title: 'Понимаю, что перенос может быть неполным',
      text: 'Проверю меню, цены, остатки, техкарты и сотрудников в кассе до начала работы и при необходимости поправлю вручную. Ошибочный перенос можно отменить целиком.' },
    { id: 'owner_data', title: 'Данные принадлежат моему заведению, и я вправе их переносить',
      text: 'Файл выгружен из учётной записи моего заведения штатной функцией прежней системы. В нём нет данных гостей и чужих заведений.' },
    { id: 'staff_assignment', staff: true, title: 'Поручаю ZalPOS хранить имена сотрудников',
      text: 'Заведение — работодатель и оператор персональных данных сотрудников и вправе поручить их обработку (ч. 3 ст. 6 152-ФЗ): сотрудники согласны, что их имена ведутся в кассе. Переносятся только имя и должность; ZalPOS хранит имена на серверах в России по поручению заведения — по <a href="#/legal/offer" target="_blank" rel="noopener">договору-оферте</a> и <a href="#/legal/privacy" target="_blank" rel="noopener">Политике конфиденциальности</a>.' },
  ];
  // Что точно не переносится — честно, по каждому типу.
  const IMPORT_NOT_MOVED = {
    menu: 'Модификаторы, комбо, фото, налоговые ставки и признаки маркировки не переносятся — их нужно настроить в кассе.',
    stock: 'История приходов и списаний не переносится — только текущий остаток, цена закупки и минимум.',
    recipes: 'Переносятся состав, количество, отход и число порций; варианты и замены ингредиентов, технология приготовления и фото — нет.',
    staff: 'Переносятся имя и должность; PIN-коды, ставки, графики и права доступа — нет.',
    cards: 'Переносятся номер и процент скидки; имена, телефоны и бонусы гостей — нет.',
  };
  const tcol = (name) => collection(state.db, 'tenants', tenantId, name);

  /** Что уже есть в заведении — чтобы не плодить дубли. */
  async function importExisting() {
    const [cats, menu, stock, cards] = await Promise.all(['menuCategories', 'menuItems', 'inventoryItems', 'discountCards'].map((c) => getDocs(tcol(c))));
    const rows = (snap) => snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    return {
      categories: rows(cats), menu: rows(menu), stock: rows(stock), cards: rows(cards),
      staffNames: (employees || []).map((e) => empName(e)).filter(Boolean),
    };
  }

  /** Записи пачками: в одной пачке Firestore — до 500 операций. */
  async function commitOps(ops, onProgress) {
    for (let i = 0; i < ops.length; i += 400) {
      const batch = writeBatch(state.db);
      for (const op of ops.slice(i, i + 400)) {
        if (op.type === 'set') batch.set(op.ref, op.data);
        else if (op.type === 'update') batch.update(op.ref, op.data);
        else batch.delete(op.ref);
      }
      await batch.commit();
      if (onProgress) onProgress(Math.min(ops.length, i + 400), ops.length);
    }
  }

  /** Выполнить план переноса. Каждая созданная запись помечена importId —
   *  так перенос можно отменить целиком. */
  async function runImport(plan, existing) {
    const I = importCore;
    const importId = `imp${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
    const now = Timestamp.now();
    const ops = [];
    const result = { importId, created: 0, updated: 0, pins: [], warnings: [] };
    const progress = (done, all) => { imp.progress = `Записываю: ${done} из ${all}`; draw(); };
    // Подтверждения — в журнал на сервере до первой записи. Без журнала не
    // переносим; 404 — сервер ещё не обновлён, тогда не держим работу.
    const consents = Object.keys(imp.consent || {}).filter((k) => imp.consent[k]);
    try {
      await callSaasGateway('recordImportConsent', { tenantId, importId, kind: plan.kind, consents, file: imp.fileName || '' });
    } catch (err) {
      if (err?.status !== 404) throw new Error(`не сохранились подтверждения (${err?.message || err}) — проверьте интернет и повторите`);
    }
    if (plan.kind === 'menu') {
      const catId = new Map(existing.categories.map((c) => [I.nameKey(c.name), c.id]));
      let order = Math.max(0, ...existing.categories.map((c) => Number(c.order) || 0));
      for (const name of plan.newCategories) {
        const ref = doc(tcol('menuCategories'));
        catId.set(I.nameKey(name), ref.id);
        ops.push({ type: 'set', ref, data: { name, order: ++order, imageUrl: '', kind: '', importId } });
      }
      for (const it of plan.create) {
        ops.push({ type: 'set', ref: doc(tcol('menuItems')), data: {
          categoryId: catId.get(I.nameKey(it.category)), name: it.name, price: it.price, description: it.description || '',
          available: true, imageUrl: '', weight: it.weight || 0, weightUnit: it.weightUnit || 'g', inventoryItemId: '', components: [], recipePortions: 1,
          modifierGroups: [], staffBonus: 0, tobacco: false, vat: '', fiscalSubject: 'commodity', importId,
        } });
        result.created++;
      }
      for (const it of plan.update) {
        ops.push({ type: 'update', ref: doc(tcol('menuItems'), it.id), data: {
          price: it.price, categoryId: catId.get(I.nameKey(it.category)), ...(it.description ? { description: it.description } : {}),
          ...(it.weight > 0 ? { weight: it.weight, weightUnit: it.weightUnit || 'g' } : {}),
        } });
        result.updated++;
      }
    } else if (plan.kind === 'stock' || plan.kind === 'recipes') {
      const stockId = new Map(existing.stock.map((x) => [I.nameKey(x.name), x.id]));
      const newItem = (it) => {
        const ref = doc(tcol('inventoryItems'));
        stockId.set(I.nameKey(it.name), ref.id);
        ops.push({ type: 'set', ref, data: {
          name: it.name, category: it.category || '', unit: it.unit, quantity: it.quantity || 0, minQuantity: it.min || 0,
          active: true, note: '', updatedAt: now, isMarked: false, gtin: '', costPrice: it.cost || 0, recipe: [], recipeOutput: 0, importId,
        } });
        if (it.quantity > 0) {
          ops.push({ type: 'set', ref: doc(tcol('inventoryMovements')), data: {
            itemId: ref.id, itemName: it.name, unit: it.unit, type: 'receipt', delta: it.quantity, resultingQty: it.quantity,
            reason: 'Начальный остаток — перенос из прежней системы', createdAt: now, importId,
          } });
        }
      };
      if (plan.kind === 'stock') {
        for (const it of plan.create) { newItem(it); result.created++; }
        for (const it of plan.update) {
          const data = { updatedAt: now, ...(it.cost > 0 ? { costPrice: it.cost } : {}), ...(it.min > 0 ? { minQuantity: it.min } : {}) };
          if (it.quantity != null && Math.abs(it.quantity - it.was) > 1e-9) {
            data.quantity = it.quantity;
            ops.push({ type: 'set', ref: doc(tcol('inventoryMovements')), data: {
              itemId: it.id, itemName: it.name, unit: it.unit, type: 'correction', delta: it.quantity - it.was, resultingQty: it.quantity,
              reason: 'Остаток по переносу из прежней системы', createdAt: now, importId,
            } });
          }
          ops.push({ type: 'update', ref: doc(tcol('inventoryItems'), it.id), data });
          result.updated++;
        }
      } else {
        for (const s of plan.newStock) newItem({ name: s.name, unit: s.unit, quantity: 0, category: 'Продукты' });
        for (const d of [...plan.create, ...plan.update]) {
          ops.push({ type: 'update', ref: doc(tcol('menuItems'), d.id), data: {
            components: d.lines.map((l) => ({ inventoryItemId: stockId.get(I.nameKey(l.ingredient)), weight: l.amount, weightUnit: l.unit, ...(l.loss > 0 ? { lossPercent: l.loss } : {}) })),
            recipePortions: d.portions, inventoryItemId: '', recipeImportId: importId,
          } });
          if (d.hadRecipe) result.updated++; else result.created++;
        }
        if (plan.newStock.length) result.warnings.push(`Новые продукты на складе: ${plan.newStock.length} — с нулевым остатком. Перенесите остатки или проведите приход.`);
      }
    } else if (plan.kind === 'staff') {
      // Сотрудников тариф не ограничивает — переносим всех.
      const list = plan.create;
      const takenHashes = new Set((employees || []).map((e) => e.pinHash).filter(Boolean));
      const taken = new Set();
      const people = [];
      for (const it of list) {
        let pin;
        let hash;
        do {
          pin = I.newPin(it.role, taken);
          hash = await hashEmployeePin(pin, tenantId);
        } while (takenHashes.has(hash));
        takenHashes.add(hash);
        people.push({ ...it, ref: doc(tcol('employees')), pin, hash });
      }
      // Имена — сначала в справочник в РФ (как при добавлении в «Команде»).
      for (let i = 0; i < people.length; i += 200) {
        await piiCall({ tenantId, kind: 'pii_put', items: people.slice(i, i + 200).map((x) => ({ k: 'staff', id: x.ref.id, fields: { name: x.name } })) });
      }
      for (const x of people) {
        staffNames.set(x.ref.id, x.name);
        ops.push({ type: 'set', ref: x.ref, data: {
          role: x.role, pinHash: x.hash, position: x.position, hourlyRateEnabled: false, hourlyRate: 0,
          overtimeEnabled: false, overtimeThresholdHours: 8, overtimeMultiplier: 1.5, salesPercentEnabled: false, salesPercentRate: 0, importId,
        } });
        result.pins.push({ name: x.name, role: x.role, pin: x.pin });
        result.created++;
      }
    } else if (plan.kind === 'cards') {
      for (const it of plan.create) {
        ops.push({ type: 'set', ref: doc(tcol('discountCards')), data: { cardNumber: it.number, discountPercent: it.percent, active: true, importId } });
        result.created++;
      }
      for (const it of plan.update) {
        ops.push({ type: 'update', ref: doc(tcol('discountCards'), it.id), data: { discountPercent: it.percent } });
        result.updated++;
      }
    }
    await commitOps(ops, progress);
    // Касса берёт меню из кеша сервера — сбросим его, чтобы перенос был виден сразу.
    callSaasGateway('invalidateTenantCache', { tenantId }).catch(() => {});
    saveImportLog([{ id: importId, at: Date.now(), kind: plan.kind, file: imp.fileName || '', created: result.created, updated: result.updated, consents }, ...importLog()]);
    return result;
  }

  /** Отменить перенос: удалить созданное им, снять перенесённые рецепты. */
  async function undoImport(importId) {
    const ops = [];
    const created = {};
    for (const c of ['menuItems', 'inventoryMovements', 'inventoryItems', 'employees', 'discountCards', 'menuCategories']) {
      const snap = await getDocs(query(tcol(c), where('importId', '==', importId)));
      created[c] = snap.docs;
    }
    // Категорию, в которую потом добавили свои позиции, не удаляем.
    const keepCats = new Set();
    if (created.menuCategories.length) {
      const all = await getDocs(tcol('menuItems'));
      const gone = new Set(created.menuItems.map((d) => d.id));
      for (const d of all.docs) if (!gone.has(d.id)) keepCats.add(d.data().categoryId);
    }
    for (const [c, docs] of Object.entries(created)) {
      for (const d of docs) if (!(c === 'menuCategories' && keepCats.has(d.id))) ops.push({ type: 'delete', ref: d.ref });
    }
    const recipes = await getDocs(query(tcol('menuItems'), where('recipeImportId', '==', importId)));
    for (const d of recipes.docs) {
      if (!created.menuItems.some((x) => x.id === d.id)) ops.push({ type: 'update', ref: d.ref, data: { components: [], recipePortions: 1, recipeImportId: deleteField() } });
    }
    await commitOps(ops);
    for (const d of created.employees) await piiCall({ tenantId, kind: 'pii_erase', k: 'staff', id: d.id }).catch(() => {});
    callSaasGateway('invalidateTenantCache', { tenantId }).catch(() => {});
    saveImportLog(importLog().filter((x) => x.id !== importId));
    return ops.length;
  }
  const payerDraft = { mode: 'individual', type: 'ip', name: '', inn: '', kpp: '' };
  // Объявления платформы. Скрытые запоминаем в localStorage: синхронизировать
  // «прочитано» между устройствами ради баннера незачем.
  let broadcasts = null;
  // Обращения в поддержку; переписку грузим только для открытого тикета.
  let supportTickets = null;
  // Ошибку загрузки показываем как ошибку, а не как «обращений нет».
  let supportTicketsError = '';
  let loadSupportTickets = async () => {};
  let selectedTicketId = null;
  let ticketMessages = null;
  // Файлы, выбранные, но ещё не отправленные: в новое обращение и в ответ.
  const ticketDraftFiles = [];
  const replyDraftFiles = [];
  // Пока сообщение уходит — надпись на кнопке «Отправить» (и защита от повторов).
  let replySending = '';
  sub(() => { clearTimeout(ticketPollTimer); ticketPollTimer = null; });
  // Обращения и переписка — на сервере поддержки, а не в Firestore: читаем
  // их опросом (это не тратит лимит базы). Открытое обращение — раз в 15 с,
  // после своего сообщения — каждые 4 с (ответ ассистента приходит за
  // 5–30 с); перерисовываем, только если что-то изменилось.
  let ticketPollTimer = null;
  let ticketPollFastUntil = 0;
  let ticketSeenAt = 0;
  const loadTicketMessages = async (id) => {
    const r = fromWire((await callSaasGateway('supportTicketMessages', { ticketId: id })).data);
    if (selectedTicketId !== id) return;
    const t = r.ticket || {};
    const at = Math.max(t.updatedAt?.toMillis?.() || 0, t.aiTypingAt?.toMillis?.() || 0);
    const ticket = (supportTickets || []).find((x) => x.id === id);
    if (ticketMessages && at <= ticketSeenAt && (r.messages || []).length === ticketMessages.length) return;
    ticketSeenAt = at;
    if (ticket) Object.assign(ticket, t);
    ticketMessages = r.messages || [];
    draw();
  };
  const ticketPoll = (delay = null) => {
    clearTimeout(ticketPollTimer);
    ticketPollTimer = null;
    if (!selectedTicketId) return;
    const id = selectedTicketId;
    ticketPollTimer = setTimeout(async () => {
      if (selectedTicketId !== id) return;
      if (document.visibilityState === 'visible' || ticketMessages === null) {
        try {
          await loadTicketMessages(id);
        } catch (e) {
          if (ticketMessages === null && selectedTicketId === id) {
            ticketMessages = [];
            toast(`Не удалось загрузить переписку: ${e?.message || e}`);
            draw();
          }
        }
      }
      ticketPoll();
    }, delay ?? (Date.now() < ticketPollFastUntil ? 4000 : 15000));
  };
  // null — первый снапшот ещё не пришёл, не путать с нулём.
  let liveOpenSessions = null;
  let liveOnShift = null;
  let todayRevenue = null;
  // Точки сети: выручка и чеки за сегодня — для сравнения на «Обзоре».
  const chainToday = {};
  let todayChecksCount = null;
  // Кассовые смены, закрытые за последние 7 дней, — для недостачи
  // наличных в «Требует внимания» (пересчёт при закрытии в кассе).
  let recentClosedShifts = null;
  let devicesCount = null;
  // Сотрудники кассы (имя + PIN). Не путать с members — те входят в эту
  // веб-панель по email.
  let employees = null;
  // Сотрудник в форме редактирования; null — форма добавления.
  let editingEmployeeId = null;
  // Загруженный, но ещё не сохранённый логотип.
  let pendingLogoUrl = null;
  // Пока логотип грузится, сохранение брендинга ждёт: иначе сохранились бы
  // имя и цвета, а логотип молча потерялся.
  let logoUploading = false;

  const selectTicket = (ticketId) => {
    selectedTicketId = ticketId;
    ticketMessages = null;
    ticketSeenAt = 0;
    replyDraftFiles.splice(0);
    // Переписку — сразу, дальше опросом.
    ticketPoll(0);
    draw();
  };

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    // Без документа заведения нет ни названия, ни роли.
    if (!tenant) return;
    const role = (state.tenants.find((t) => t.id === tenantId) || {}).role || '';
    const canManage = role === 'owner' || role === 'admin';
    const sortedMembers = (members || []).slice().sort((a, b) =>
      (ROLE_ORDER[a.role] ?? 9) - (ROLE_ORDER[b.role] ?? 9));

    // draw() срабатывает на любое обновление экрана (сборка APK, команда…).
    // Чтобы не стереть несохранённые правки брендинга, берём значения из уже
    // отрисованных полей, а не из Firestore.
    const existingName = $('f-brand-name')?.value;
    const existingColor = (id) => $(id)?.value;

    // По умолчанию — палитра AppColors (lib/theme/app_colors.dart), как в
    // createTenant. Старое название платформы — не имя заведения.
    const savedName = LEGACY_PLATFORM_NAMES.includes(branding?.appName) ? '' : branding?.appName;
    const brandName = existingName ?? (savedName || tenant.name || 'ZalPOS');
    const logoUrl = pendingLogoUrl ?? (branding?.logoUrl || '');
    const def = PREMIUM_PALETTES[0];
    const primaryColor = existingColor('f-color-primary') ?? (branding?.primaryColor || def.primaryColor);
    const secondaryColor = existingColor('f-color-secondary') ?? (branding?.secondaryColor || def.secondaryColor);
    const buttonColor = existingColor('f-color-button') ?? (branding?.buttonColor || def.buttonColor);
    const backgroundColor = existingColor('f-color-bg') ?? (branding?.backgroundColor || def.backgroundColor);
    const textColor = existingColor('f-color-text') ?? (branding?.textColor || def.textColor);

    const daysLeft = daysUntilDataPurge(subscription);
    const dangerBannerHtml = daysLeft === null ? '' : `
      <div class="card danger">
        <div style="font-weight:700;margin-bottom:6px">⚠ Подписка не продлена</div>
        <div class="small">
          Касса и приложение на всех устройствах заведения уже заблокированы.
          ${daysLeft > 0
            ? `Данные заведения будут БЕЗВОЗВРАТНО удалены через ${daysLeft} ${pluralDays(daysLeft)}, если подписку не продлить.`
            : 'Срок продления истёк — данные заведения будут удалены при ближайшей проверке.'}
          После удаления заведение придётся настраивать заново — меню, столы, сотрудников и всё остальное.
        </div>
      </div>
    `;

    const checklistSteps = [
      { done: !!(branding && (branding.logoUrl || (branding.primaryColor && !DEFAULT_PRIMARY_COLORS.includes(branding.primaryColor.toUpperCase())))), label: 'Настроить фирменные цвета и лого', tab: 'branding' },
      { done: sortedMembers.length > 1, label: 'Пригласить первого сотрудника', tab: 'team' },
      { done: (buildJobs || []).some((j) => j.status === 'success'), label: 'Собрать и установить APK на планшет', tab: 'devices' },
    ];
    const allStepsDone = checklistSteps.every((s) => s.done);

    // В отличие от чек-листа, эти пункты появляются и исчезают по ситуации
    // всё время жизни заведения.
    const attentionItems = [];
    const trialDaysLeft = daysUntilTrialEnd(subscription);
    if (trialDaysLeft !== null && trialDaysLeft <= 3) {
      attentionItems.push({
        tab: 'plans',
        text: trialDaysLeft > 0
          ? `Пробный период заканчивается через ${trialDaysLeft} ${pluralDays(trialDaysLeft)} — выберите тариф`
          : 'Пробный период заканчивается сегодня — выберите тариф',
      });
    }
    if (subscription?.cancelAtPeriodEnd && subscription?.currentPeriodEnd) {
      const periodDaysLeft = Math.ceil((subscription.currentPeriodEnd.toMillis() - Date.now()) / 86400000);
      if (periodDaysLeft <= 7) {
        attentionItems.push({ tab: 'billing', text: `Автопродление выключено — доступ закончится ${fmtDate(subscription.currentPeriodEnd)}` });
      }
    }
    if (devicesCount === 0 && (buildJobs || []).some((j) => j.status === 'success')) {
      attentionItems.push({ tab: 'devices', text: 'APK собран, но ни одно устройство ещё не присоединилось — установите его на планшет и введите код заведения' });
    }
    if ((buildJobs || [])[0]?.status === 'failed') {
      attentionItems.push({ tab: 'devices', text: 'Последняя сборка APK не удалась — попробуйте собрать снова или напишите в поддержку' });
    }
    // Ответ поддержки — чтобы владелец не пропустил его, не заходя в раздел.
    for (const t of supportTickets || []) {
      if (t.lastAuthorRole === 'super_admin' && t.status !== 'closed') {
        attentionItems.push({ tab: 'support', text: `Поддержка ответила на обращение «${t.subject || 'без темы'}»` });
      }
    }
    // Недостача при пересчёте кассы — владелец узнаёт сразу, а не из
    // X-отчёта, который открывают на кассе. Копейки округления не в счёт.
    for (const sh of recentClosedShifts || []) {
      const expected = Number(sh.closingExpectedCash);
      const counted = Number(sh.closingCountedCash);
      if (!Number.isFinite(expected) || !Number.isFinite(counted)) continue;
      const shortage = Math.round((expected - counted) * 100) / 100;
      if (shortage < 1) continue;
      const when = sh.closedAt ? fmtDateTime(sh.closedAt) : '';
      attentionItems.push({
        tab: null,
        text: `Недостача ${shortage.toLocaleString('ru-RU')} ₽ при закрытии смены${when ? ` ${when}` : ''}${sh.closedBy ? ` — закрыл(а) ${whoName(sh.closedBy)}` : ''}. Подробности — в X-отчёте кассы, «Прошлые смены»`,
      });
    }

    // Тариф и сколько осталось до конца триала или списания: название —
    // крупно, срок — строкой под ним; tone красит значок тарифа.
    const subscriptionInfo = (() => {
      if (!subscriptionLoaded || (subscription?.planId && plans === null)) return { title: 'Тариф', detail: 'Загружаю…', tone: 'ok' };
      const plan = planName(plans, subscription?.planId);
      const title = plan ? `Тариф «${plan}»` : 'Тариф не выбран';
      if (!subscription?.status) return { title, detail: 'Выберите тариф в разделе «Тарифы»', tone: 'warn' };
      if (subscription.status === 'trial') {
        return {
          title,
          detail: `Пробный период${trialDaysLeft !== null
            ? (trialDaysLeft > 0 ? ` · осталось ${trialDaysLeft} ${pluralDays(trialDaysLeft)}` : ' · заканчивается сегодня')
            : ''}`,
          tone: trialDaysLeft !== null && trialDaysLeft <= 3 ? 'warn' : 'ok',
        };
      }
      if (subscription.status === 'active' && subscription.currentPeriodEnd) {
        const periodDaysLeft = Math.ceil((subscription.currentPeriodEnd.toMillis() - Date.now()) / 86400000);
        const verb = subscription.cancelAtPeriodEnd ? 'закончится' : 'продлится';
        return {
          title,
          detail: `Активна · ${verb} через ${periodDaysLeft > 0 ? `${periodDaysLeft} ${pluralDays(periodDaysLeft)}` : 'меньше дня'} (${fmtDate(subscription.currentPeriodEnd)})`,
          tone: 'ok',
        };
      }
      if (subscription.status === 'past_due') return { title, detail: 'Оплата просрочена', tone: 'bad' };
      if (subscription.status === 'cancelled') return { title, detail: 'Подписка отменена', tone: 'bad' };
      return { title, detail: SUB_STATUS_LABELS[subscription.status] || subscription.status, tone: 'ok' };
    })();

    const visibleBroadcasts = (broadcasts || []).filter((b) => !dismissedBroadcastIds().has(b.id));
    const broadcastsHtml = visibleBroadcasts.length ? visibleBroadcasts.map((b) => `
      <div class="card">
        <div class="row" style="justify-content:space-between;align-items:flex-start">
          <div class="grow" style="min-width:0">
            <div style="font-weight:700">📣 ${esc(b.title || '')}</div>
            <div class="small muted rich-text" style="margin-top:4px">${richText(b.body || '')}</div>
          </div>
          <button class="btn-link f-broadcast-dismiss" data-id="${esc(b.id)}" style="width:auto;flex-shrink:0">✕</button>
        </div>
      </div>
    `).join('') : '';

    // Точки этой же сети — открыть или добавить прямо с «Обзора».
    const chainLocationsHtml = () => {
      const chainName = (state.tenants.find((t) => t.chainId === tenant.chainId) || {}).chainName || '';
      const locations = state.tenants.filter((t) => t.chainId === tenant.chainId);
      return `
        <div class="card">
          <div class="muted small">Сеть заведений</div>
          <div style="font-size:16px;font-weight:700;margin:4px 0">${esc(chainName)}</div>
          <div class="small muted" style="margin-bottom:8px">Общий биллинг и лояльность на все точки сети.</div>
          ${(() => {
            const max = Math.max(1, ...locations.map((t) => (chainToday[t.id] || {}).revenue || 0));
            return locations.map((t) => {
              const st = chainToday[t.id];
              const rev = st ? st.revenue : null;
              const avg = st && st.checks ? Math.round(st.revenue / st.checks) : 0;
              return `
            <div style="padding:7px 0;border-bottom:1px solid var(--border)">
              <div class="row" style="justify-content:space-between">
                <div class="grow">${esc(t.name || t.id)}${t.id === tenantId ? ' <span class="muted small">(эта)</span>' : ''}</div>
                ${t.id !== tenantId ? `<button class="btn-link f-chain-location-switch" data-id="${esc(t.id)}" style="width:auto">Открыть</button>` : ''}
              </div>
              <div class="small muted">Сегодня: ${rev === null ? '—' : `${Number(rev).toLocaleString('ru-RU')} ₽ · чеков ${st.checks}${avg ? ` · средний ${avg.toLocaleString('ru-RU')} ₽` : ''}`}</div>
              ${rev ? `<div style="height:4px;border-radius:2px;background:var(--primary);opacity:.75;margin-top:4px;width:${Math.round((rev / max) * 100)}%"></div>` : ''}
            </div>`;
            }).join('');
          })()}
          <button class="btn btn-ghost" id="f-add-chain-location" style="margin-top:8px">+ Добавить точку сети</button>
        </div>
      `;
    };

    // Живые цифры: значок, цифра, подпись; «сейчас» — с пульсирующей точкой.
    const liveStat = (icon, color, value, label, live) => `
      <div class="card live-stat" style="--stat:${color}">
        <div class="live-stat-head">
          ${navIconHtml(icon, color)}
          ${live ? '<span class="live-dot" title="Обновляется в реальном времени"></span>' : ''}
        </div>
        <div class="live-stat-value">${value}</div>
        <div class="live-stat-label">${label}</div>
      </div>
    `;
    const quickAction = (tab, icon, color, title, hint) => `
      <button class="quick-action f-dash-tab" data-tab="${tab}">
        ${navIconHtml(icon, color)}
        <span class="quick-action-text"><b>${title}</b><span>${hint}</span></span>
        <svg class="quick-action-arrow" viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="m9 6 6 6-6 6"/></svg>
      </button>
    `;
    const venueLogo = branding?.logoUrl || '';
    const statusTone = tenant.status === 'active' || tenant.status === 'trial' ? 'ok' : 'bad';

    const overviewHtml = () => `
      ${broadcastsHtml}
      ${devicesOverHtml()}
      <div class="dash-hero">
        <div class="dash-date">${esc(new Date().toLocaleDateString('ru-RU', { weekday: 'long', day: 'numeric', month: 'long' }))}</div>
        <div class="dash-greeting">${greetingHtml()}</div>
      </div>
      <div class="card venue-card">
        <div class="venue-card-top">
          <div class="venue-avatar">${venueLogo
            ? `<img src="${esc(venueLogo)}" alt="">`
            : esc((tenant.name || 'Z').trim().charAt(0).toUpperCase())}</div>
          <div class="grow">
            <div class="venue-kicker">Заведение</div>
            <div class="venue-name-row">
              <div class="venue-name">${esc(tenant.name || '')}</div>
              ${role === 'owner' || role === 'admin' ? `<button type="button" class="venue-rename" id="f-tenant-rename" title="Переименовать" aria-label="Переименовать">
                <svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 20h4L19 9l-4-4L4 16Z"/><path d="m13.5 6.5 4 4"/></svg>
              </button>` : ''}
            </div>
          </div>
        </div>
        <div class="venue-chips">
          <span class="venue-chip ${statusTone}"><i></i>${esc(capitalize(TENANT_STATUS_LABELS[tenant.status] || tenant.status || '—'))}</span>
          <span class="venue-chip">${esc(capitalize(ROLE_LABELS[role] || role || '—'))}</span>
          <button type="button" class="venue-chip code" id="f-copy-slug" title="Код заведения — скопировать">
            ${esc(tenant.slug || '')}
            <svg viewBox="0 0 24 24" width="13" height="13" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V5a1 1 0 0 1 1-1h10"/></svg>
          </button>
        </div>
        <button type="button" class="venue-plan f-dash-tab" data-tab="billing">
          ${navIconHtml('gem', subscriptionInfo.tone === 'bad' ? '#EF4444' : subscriptionInfo.tone === 'warn' ? '#F59E0B' : '#8B5CF6')}
          <span class="grow">
            <span class="venue-plan-title">${esc(subscriptionInfo.title)}</span>
            <span class="venue-plan-detail">${esc(subscriptionInfo.detail)}</span>
          </span>
          <span class="venue-plan-more">Подробнее</span>
        </button>
      </div>
      ${tenant.chainId ? chainLocationsHtml() : ''}
      <div class="live-stats-grid">
        ${liveStat('list', '#2F6FED', liveOpenSessions === null ? '—' : liveOpenSessions, 'Открытых столов сейчас', true)}
        ${liveStat('users', '#10B981', liveOnShift === null ? '—' : liveOnShift, 'Сотрудников на смене', true)}
        ${liveStat('card', '#F59E0B', todayRevenue === null ? '—' : `${Number(todayRevenue).toLocaleString('ru-RU')} ₽`, 'Выручка сегодня', false)}
        ${liveStat('badge', '#A855F7', todayChecksCount === null ? '—' : todayChecksCount, 'Чеков закрыто сегодня', false)}
      </div>
      ${dangerBannerHtml}
      <button type="button" class="card guide-promo f-dash-tab" data-tab="guide">
        ${navIconHtml('book')}
        <span class="guide-promo-text"><b>Инструкция по ZalPOS</b><span>Как настроить заведение и работать в кассе: шаги, кнопки, поиск</span></span>
        <span class="guide-promo-cta">Открыть</span>
      </button>
      ${attentionItems.length ? `
        <h2>Требует внимания</h2>
        <div class="card">
          ${attentionItems.map((it) => `
            <div class="checklist-item">
              <div class="checklist-check" style="border-color:var(--warning);color:var(--warning)">!</div>
              <div class="checklist-label">${esc(it.text)}</div>
              ${it.tab ? `<button class="btn-link f-dash-tab" data-tab="${it.tab}" style="width:auto">Перейти</button>` : ''}
            </div>
          `).join('')}
        </div>
      ` : ''}
      ${!allStepsDone ? `
        <h2>Настройка заведения</h2>
        <div class="card">
          ${checklistSteps.map((s) => `
            <div class="checklist-item${s.done ? ' done' : ''}">
              <div class="checklist-check">✓</div>
              <div class="checklist-label">${esc(s.label)}</div>
              ${!s.done ? `<button class="btn-link f-dash-tab" data-tab="${s.tab}" style="width:auto">Перейти</button>` : ''}
            </div>
          `).join('')}
        </div>
      ` : ''}
      <div class="card acc-export">
        <div class="acc-export-head"><b>Для бухгалтера</b>
          <span class="small muted">Один файл Excel за месяц: чеки и виды оплаты, продажи по позициям, возвраты, приходы по накладным,
          смены сотрудников, премии и штрафы. Отдельные листы «1С — …»: продажи по дням со ставкой НДС, оплаты по дням
          и номенклатура — в виде таблиц «Отчёта о розничных продажах» для загрузки в 1С.</span></div>
        <div class="row acc-export-row">
          <select id="f-acc-month" aria-label="Месяц выгрузки">${accMonthOptions()}</select>
          <button type="button" class="btn btn-primary" id="f-acc-export" style="width:auto">Скачать Excel</button>
        </div>
        <div class="small" id="f-acc-status" aria-live="polite"></div>
        ${role === 'owner' || role === 'admin' ? `<div id="f-accmail-box">${accMailHtml(tenantId)}</div>` : ''}
      </div>
      ${menuAbcBoxHtml(tenantId)}
      <h2>Быстрый доступ</h2>
      <div class="quick-actions">
        ${quickAction('devices', 'device', '#0EA5E9', 'Устройства', 'Код приглашения и сборка APK')}
        ${quickAction('billing', 'card', '#F59E0B', 'Оплата', 'Продление и счета')}
        ${quickAction('branding', 'palette', '#EC4899', 'Брендинг', 'Логотип и цвета приложения')}
        ${quickAction('team', 'users', '#10B981', 'Команда', 'Кто управляет заведением')}
        ${quickAction('faq', 'question', '#EF4444', 'FAQ', 'Ответы на частые вопросы')}
        ${quickAction('support', 'chat', '#22C55E', 'Поддержка', 'Напишите нам — ответим')}
      </div>
    `;

    // Устройства с кассой и лимит тарифа. Каждое физическое устройство —
    // планшет на кухне, планшет на баре, телефон официанта, компьютер —
    // считается отдельно. Касса работает на первых подключённых в пределах
    // лимита (lib/services/plan_capabilities.dart, DeviceLimitGate) —
    // порядок здесь тот же.
    const deviceStats = () => {
      const max = planCaps((plans || []).find((p) => p.id === subscription?.planId)).maxDevices;
      const ms = (v) => (v && typeof v.toMillis === 'function' ? v.toMillis() : Infinity);
      const list = [...(devices || [])].sort((a, b) => ms(a.createdAt) - ms(b.createdAt) || a.id.localeCompare(b.id));
      const off = (d) => d.status === 'disabled' || d.status === 'removed';
      const active = list.filter((d) => !off(d));
      const working = new Set(active.slice(0, max || active.length).map((d) => d.id));
      // Удалённое можно восстановить DEVICE_RESTORE_DAYS дней, потом сервер стирает его сам.
      const expired = (d) => {
        const since = [ms(d.removedAt), ms(d.updatedAt)].find((t) => t < Infinity);
        return since !== undefined && Date.now() - since >= DEVICE_RESTORE_DAYS * 864e5;
      };
      return { max, list, active, removed: list.filter((d) => off(d) && !expired(d)), working, over: max > 0 && active.length > max };
    };
    const restoreLeft = (d) => {
      const t = d.removedAt?.toMillis?.() ?? d.updatedAt?.toMillis?.();
      if (!t) return `Восстановить можно ${DEVICE_RESTORE_DAYS} дней с удаления.`;
      const left = Math.max(1, Math.ceil((t + DEVICE_RESTORE_DAYS * 864e5 - Date.now()) / 864e5));
      return `Восстановить можно до ${fmtDate({ toDate: () => new Date(t + DEVICE_RESTORE_DAYS * 864e5) })} (ещё ${left} ${left % 10 === 1 && left % 100 !== 11 ? 'день' : [2, 3, 4].includes(left % 10) && ![12, 13, 14].includes(left % 100) ? 'дня' : 'дней'}), потом оно сотрётся само.`;
    };
    const devWord = (n) => (n % 10 === 1 && n % 100 !== 11 ? 'устройство' : [2, 3, 4].includes(n % 10) && ![12, 13, 14].includes(n % 100) ? 'устройства' : 'устройств');
    // На главной: устройств больше, чем по тарифу, — сразу два выхода.
    const devicesOverHtml = () => {
      if (!devices) return '';
      const st = deviceStats();
      if (!st.over) return '';
      const extra = st.active.length - st.max;
      return `<div class="card" style="border-color:var(--warning);margin-bottom:14px">
        <div style="font-weight:700">Подключено ${st.active.length} ${devWord(st.active.length)}, а по тарифу — ${st.max}</div>
        <p class="small muted" style="margin:6px 0 10px">${extra === 1 ? 'На последнем подключённом устройстве' : `На ${extra} последних подключённых`} касса не работает.
        Удалите устройство, которым больше не пользуетесь, или перейдите на тариф с большим числом устройств.</p>
        <div class="row" style="gap:8px;flex-wrap:wrap">
          <button class="btn btn-ghost f-dash-tab" data-tab="devices">${role === 'owner' ? 'Удалить ненужное устройство' : 'Посмотреть устройства'}</button>
          <button class="btn f-dash-tab" data-tab="plans">Выбрать тариф больше</button>
        </div>
      </div>`;
    };
    const devicesListHtml = () => {
      if (!devices) return '';
      const { max, active, removed, working } = deviceStats();
      // Удалять и восстанавливать устройства может только владелец заведения.
      const isOwner = role === 'owner';
      const PLATFORM = { android: 'Android', windows: 'Windows', ios: 'iOS', web: 'браузер' };
      const title = (d) => d.deviceName || (d.platform === 'windows' ? 'Компьютер с Windows' : d.platform === 'android' ? 'Android-устройство' : 'Устройство');
      const row = (d) => {
        const off = d.status === 'disabled' || d.status === 'removed';
        const over = !off && !working.has(d.id);
        const seen = d.seenAt || d.lastSeenAt;
        return `<div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:6px 12px;padding:10px 0;border-top:1px solid var(--border)">
          <div style="min-width:200px;flex:1 1 220px">
            <div style="font-weight:600">${esc(title(d))}${d.platform ? ` <span class="muted small">· ${esc(PLATFORM[d.platform] || d.platform)}</span>` : ''}</div>
            ${d.usage ? `<div class="small">${esc(d.usage)}</div>` : ''}
            ${!d.deviceName && !off ? '<div class="small" style="color:var(--warning)">Без названия — касса спросит его при следующем входе, или нажмите «Переименовать»</div>' : ''}
            <div class="small muted">Подключено ${fmtDate(d.createdAt)}${seen ? ` · на связи ${fmtDateTime(seen)}` : ''}</div>
            ${off ? `<div class="small" style="color:var(--muted)">${d.removedAt ? `Удалено ${fmtDate(d.removedAt)}` : 'Удалено'} — касса на нём не работает. ${restoreLeft(d)}</div>` : ''}
            ${over ? '<div class="small" style="color:var(--warning)">Сверх лимита тарифа — касса на нём не работает</div>' : ''}
          </div>
          ${canManage ? `<div class="row" style="gap:14px;flex:none;margin-left:auto">
            ${off ? '' : `<button class="btn-link" data-device-rename="${esc(d.id)}" data-name="${esc(d.deviceName || '')}">Переименовать</button>`}
            ${isOwner && off ? `<button class="btn-link" data-device-restore="${esc(d.id)}" data-name="${esc(title(d))}">Восстановить</button>
            <button class="btn-link" data-device-purge="${esc(d.id)}" data-name="${esc(title(d))}" style="color:var(--danger)">Удалить навсегда</button>` : ''}
            ${isOwner && !off ? `<button class="btn-link" data-device-remove="${esc(d.id)}" data-name="${esc(title(d))}" style="color:var(--danger)">Удалить</button>` : ''}
          </div>` : ''}
        </div>`;
      };
      return `
      <h2>Подключённые устройства</h2>
      <div class="card">
        <p class="small muted" style="margin-top:0">Каждое устройство с кассой считается отдельно: планшет на кухне, планшет на баре,
        телефон официанта, компьютер. ${max
          ? `По тарифу — до ${max} ${max % 10 === 1 && max % 100 !== 11 ? 'устройства' : 'устройств'}${tenant?.chainId ? ' на этой точке' : ''}, сейчас подключено ${active.length}.`
          : `По тарифу число устройств не ограничено, сейчас подключено ${active.length}.`}
        ${role === 'owner'
          ? `Устройство больше не нужно — удалите его: касса на нём перестанет работать, а место освободится. Передумали — восстановите его ниже в течение ${DEVICE_RESTORE_DAYS} дней.`
          : 'Удалять и восстанавливать устройства может только владелец заведения.'}</p>
        ${active.length ? active.map(row).join('') : '<p class="small muted">Пока ни одного устройства. Скачайте кассу ниже — она подключится сама.</p>'}
        ${removed.length ? `<details style="margin-top:16px"${removed.length <= 3 ? ' open' : ''}>
          <summary style="cursor:pointer;font-weight:600">Удалённые устройства (${removed.length}) <span class="small muted" style="font-weight:400">— восстановить можно ${DEVICE_RESTORE_DAYS} дней, потом они стираются сами</span></summary>
          ${removed.map(row).join('')}
          ${isOwner && removed.length > 1 ? `<div style="padding-top:10px;border-top:1px solid var(--border)"><button class="btn-link" id="f-device-purge-all" style="color:var(--danger)">Удалить навсегда все удалённые (${removed.length})</button></div>` : ''}
        </details>` : ''}
        ${max && active.length >= max ? `<p class="small" style="margin:12px 0 0">Нужно больше устройств — <a href="#" class="f-dash-tab" data-tab="plans">выберите тариф больше</a>, оплаченные дни пересчитаются.</p>` : ''}
      </div>`;
    };

    const devicesHtml = () => `
      <h2>Код приглашения устройства</h2>
      <div class="card">
        <p class="small muted">Введите его на планшете вместе с кодом заведения
        (<code>${esc(tenant.slug || '')}</code>), чтобы привязать устройство к этому заведению.
        Это секрет — если он попадёт в чужие руки, к вашему заведению сможет
        подключиться посторонний планшет, поэтому по умолчанию код скрыт.</p>
        <div class="row" style="justify-content:space-between;align-items:center">
          <div id="f-invite-code" class="invite-code-hidden" data-code="${esc(invite?.code || '—')}"
            style="font-size:26px;font-weight:700;letter-spacing:.08em;cursor:pointer;filter:blur(7px);user-select:none;transition:filter .15s"
            title="Нажмите, чтобы показать">${esc(invite?.code || '—')}</div>
          <button class="btn-link" id="f-copy-code">Скопировать</button>
        </div>
        <p class="small muted" id="f-invite-code-hint" style="margin-top:4px">Код скрыт — нажмите на него, чтобы показать</p>
        ${canManage ? `<button class="btn btn-ghost" id="f-rotate-code" style="margin-top:12px">Обновить код</button>` : ''}
      </div>

      ${devicesListHtml()}

      <h2>Сборка APK</h2>
      <div class="card">
        ${planCaps((plans || []).find((p) => p.id === subscription?.planId)).guestApp ? `
        <p class="small muted">Одна кнопка — сразу три личных приложения
        этого заведения: касса для Android-планшета, касса для Windows и
        гостевое приложение для телефонов гостей.</p>` : `
        <p class="small muted">Одна кнопка — кассы этого заведения для Android-планшета и для Windows.</p>
        <p class="small" style="color:var(--warning)">Приложение для гостей и меню по QR не входят в ваш тариф —
        их можно подключить, сменив тариф в разделе «Оплата» (в пробный период — бесплатно).</p>`}
        <p class="small muted">Обе кассы сами присоединяются к заведению по
        коду заведения и коду приглашения устройства выше — вводить их
        вручную не нужно. Windows-версия — обычный установщик: скачайте
        и запустите его, касса появится на рабочем столе и в меню «Пуск».
        Если Windows покажет «Система Windows защитила ваш компьютер» —
        нажмите «Подробнее» → «Выполнить в любом случае».</p>
        <p class="small muted">Гостевое приложение — меню, заказ из-за
        стола, вызов персонала, бонусы; название и логотип берутся из
        раздела «Брендинг».</p>
        <p class="small muted">Собрать приложения нужно один раз. Дальше
        они обновляются сами: когда выходит новая версия ZalPOS, сервер
        собирает её для вашего заведения, а приложения на планшетах и
        телефонах гостей скачивают обновление и предлагают его установить.
        Нажимать «Собрать APK» снова стоит только после смены логотипа или
        названия в «Брендинге».</p>
        <p class="small muted">На Windows недоступны сканер через камеру и
        Bluetooth-принтер чека — вместо них работают USB/Bluetooth-сканер
        «пистолет» с ручным вводом кода и сетевой Wi-Fi/LAN-принтер.</p>
        ${canManage ? (() => {
          // Пока сборка в очереди, кнопка неактивна — не плодим дубли.
          const hasQueued = (buildJobs || []).some((j) => j.status === 'queued');
          return `<button class="btn btn-ghost" id="f-request-build" ${hasQueued ? 'disabled' : ''}>${hasQueued ? 'Сборка уже идёт…' : 'Собрать APK'}</button>`;
        })() : ''}
        <div id="f-build-error" class="small" style="color:var(--danger);margin-top:6px"></div>
        ${(buildJobs || []).some((j) => j.status !== 'superseded') ? buildJobs.filter((j) => j.status !== 'superseded').map((j) => `
          <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-top:1px solid var(--border)">
            <div class="grow small muted">
              <span style="color:var(--text)">${esc(buildJobLabel(j))}${buildVersionOf(j.buildNumber) ? ` · <b>версия ${buildVersionOf(j.buildNumber)}</b>` : ''}</span>
              <div>${fmtDateTime(j.createdAt)} · ${esc(BUILD_STATUS_LABELS[j.status] || j.status)}</div>
              ${j.status === 'failed' && j.errorMessage ? `<div>${esc(j.errorMessage)}</div>` : ''}
            </div>
            ${j.status === 'success' ? `
              <button class="btn-link f-build-download" data-job-id="${esc(j.id)}" style="width:auto">Скачать</button>
            ` : ''}
          </div>
        `).join('') : '<p class="small muted" style="margin-top:10px">Сборок пока не было.</p>'}
      </div>
    `;

    const billingHtml = () => `
      ${dangerBannerHtml}
      <h2>Оплата</h2>
      <div class="card">
        <div class="small muted">Тариф: ${esc(planName(plans, subscription?.planId) || subscription?.planId || '—')}</div>
        <div class="small muted">Статус: ${esc(SUB_STATUS_LABELS[subscription?.status] || subscription?.status || '—')}</div>
        ${subscription?.trialEndsAt ? `<div class="small muted">Пробный период до: ${fmtDate(subscription.trialEndsAt)}</div>` : ''}
        ${subscription?.currentPeriodEnd && subscription?.status === 'active' ? `<div class="small muted">Оплачено до: ${fmtDate(subscription.currentPeriodEnd)}</div>` : ''}
        ${subscription?.cancelAtPeriodEnd ? `
          <div class="small" style="color:var(--warning);margin-top:6px">Автопродление отключено — доступ работает до конца оплаченного периода, новых списаний не будет.</div>
        ` : ''}
        ${canManage ? `<button class="btn btn-primary f-dash-tab" data-tab="plans" style="margin-top:14px">Перейти к тарифам</button>` : ''}
        ${canManage && subscription?.status === 'active' && subscription?.cancelAtPeriodEnd && subscription?.provider === 'robokassa' && !subscription?.robokassaParentInvId ? `
          <p class="small muted" style="margin:10px 0 0">Автопродление не подключено: прошлую оплату сделали без него. Чтобы
          продлевалось само, в «Тарифах» отметьте «Автопродление» и оплатите следующий период — он добавится к текущему сроку.</p>
        ` : canManage && subscription?.status === 'active' ? `
          <button class="btn btn-ghost" id="f-toggle-autorenew" style="margin-top:10px">
            ${subscription?.cancelAtPeriodEnd ? 'Возобновить автопродление' : 'Отключить автопродление'}
          </button>
          <div id="f-toggle-autorenew-error" class="small" style="color:var(--danger);margin-top:6px"></div>
        ` : ''}
      </div>
      ${role === 'owner' && !tenant?.isDemo ? '<div id="f-vref"></div>' : ''}

      ${(bankInvoices || []).length ? `
        <h2>Счета на оплату</h2>
        <div class="card">
          ${bankInvoices.map((b) => `
            <div class="row" style="justify-content:space-between;align-items:center;gap:8px;padding:8px 0;border-top:1px solid var(--border);flex-wrap:wrap">
              <div class="grow small">
                Счёт № ${esc(String(b.number))} от ${fmtDate(b.createdAt)} · ${Number(b.amount || 0).toLocaleString('ru-RU')} ₽
                <div class="muted">${esc(b.payer?.name || '')} · ${esc(BANK_INVOICE_STATUS_LABELS[b.status] || b.status)}</div>
              </div>
              <a class="btn-link" href="#/invoice/${esc(b.id)}" style="width:auto">Открыть</a>
              ${b.receiptUrl ? `<a class="btn-link" href="${esc(b.receiptUrl)}" target="_blank" rel="noopener" style="width:auto">Чек</a>` : ''}
              ${b.status === 'paid' ? `<a class="btn-link" href="#/act/${esc(b.id)}" style="width:auto">Акт</a>` : ''}
              ${canManage && b.status === 'pending' ? `<button class="btn-link f-bank-cancel" data-id="${esc(b.id)}" style="width:auto">Отменить</button>` : ''}
            </div>
          `).join('')}
        </div>
      ` : ''}

      <h2>История платежей</h2>
      <div class="card">
        ${(paymentHistory || []).length ? `
          ${paymentHistory.map((e) => `
            <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-top:1px solid var(--border)">
              <div class="grow small muted">
                ${fmtDateTime(e.receivedAt)} · ${esc(BILLING_PURPOSE_LABELS[e.purpose] || e.purpose || 'оплата')}${e.test ? ' · тестовая, без списания денег' : ''}
              </div>
              <div class="small" style="font-weight:600">${Number(e.amount || 0).toLocaleString('ru-RU')} ₽</div>
            </div>
          `).join('')}
        ` : '<p class="small muted">Платежей пока не было.</p>'}
      </div>
    `;

    const plansHtml = () => `
      <h2>Тарифы</h2>
      ${tenant.chainId ? `
        <p class="small muted" style="margin-top:-4px">Цена — за первую точку сети, каждая следующая — по своей
        цене; итог за все точки — в счёте на оплате.</p>
      ` : ''}
      <div class="card">
        ${canManage && plans ? `
          ${(() => {
            // Продаваемые тарифы своего вида; архивный текущий — тоже, его можно продлить.
            const isChain = !!tenant.chainId;
            const list = sellablePlans(plans, isChain);
            const current = plans.find((p) => p.id === subscription?.planId);
            if (current && current.archived === true && !!current.isChainPlan === isChain) list.unshift(current);
            const inTrial = subscription?.status === 'trial';
            return `<div class="cab-plans">${list.map((p) => {
              const isCurrent = subscription?.planId === p.id;
              const paidCurrent = isCurrent && subscription?.status === 'active';
              const yearly = planPeriodPrice(p, 'yearly');
              const semi = planPeriodPrice(p, 'semiannual');
              return `
              <div class="cab-plan${isCurrent ? ' current' : ''}">
                <div class="row" style="justify-content:space-between;align-items:center;gap:8px">
                  <div style="font-weight:800;font-size:16px">${esc(p.name || p.id)}</div>
                  ${isCurrent ? '<span class="cab-plan-badge">Ваш тариф</span>' : ''}
                </div>
                <div class="small muted" style="margin:2px 0 8px">${esc(planTagline(p))}</div>
                <div class="cab-plan-price">${rub(p.priceRub)}<span>/мес${isChain ? ' за первую точку' : ''}</span></div>
                ${isChain && planAdditionalPrice(p, 'monthly') > 0 ? `<div class="small muted">+ ${rub(planAdditionalPrice(p, 'monthly'))}/мес за каждую следующую точку</div>` : ''}
                ${yearly || semi ? `<div class="small muted">${[semi ? `${rub(semi)} за 6 мес` : '', yearly ? `${rub(yearly)} за год${planPeriodDiscount(p, 'yearly') ? ` (−${planPeriodDiscount(p, 'yearly')}%)` : ''}` : ''].filter(Boolean).join(' · ')}</div>` : ''}
                <ul class="plan-feats compact">${planFeatsHtml(p, { priorityRow: list.some((x) => x.prioritySupport === true) })}</ul>
                ${subscription?.status === 'active' && !isCurrent && p.archived !== true ? `
                  <button class="btn btn-primary f-plan-switch" data-plan="${esc(p.id)}" data-name="${esc(p.name || p.id)}" style="margin-bottom:4px">Перейти без доплаты</button>
                ` : ''}
                ${subscription?.status === 'active' && !isCurrent && p.archived !== true ? '<div class="small muted" style="margin-bottom:10px">Оплаченные дни пересчитаются по цене этого тарифа.</div>' : ''}
                ${semi || yearly ? `
                  <select class="f-plan-period" id="f-plan-period-${esc(p.id)}" data-plan="${esc(p.id)}" style="margin-bottom:8px">
                    <option value="monthly">Оплатить на месяц</option>
                    ${semi ? '<option value="semiannual">Оплатить на 6 месяцев</option>' : ''}
                    ${yearly ? '<option value="yearly">Оплатить на год (выгоднее)</option>' : ''}
                  </select>
                ` : ''}
                ${inTrial && !isCurrent && p.archived !== true ? `
                  <button class="btn btn-ghost f-plan-trial-switch" data-plan="${esc(p.id)}" style="margin-bottom:8px">Перейти на этот тариф — бесплатно до конца пробного периода</button>
                ` : ''}
                <button class="btn ${subscription?.status === 'past_due' || (inTrial && isCurrent) ? 'btn-primary' : 'btn-ghost'} f-plan-checkout" data-plan="${esc(p.id)}">
                  ${paidCurrent ? 'Продлить' : isCurrent ? 'Оплатить' : inTrial ? 'Оплатить этот тариф' : 'Перейти и оплатить'}
                </button>
                ${paidCurrent && subscription?.currentPeriodEnd ? `<div class="small muted" style="margin-top:6px">Оплачено до ${fmtDate(subscription.currentPeriodEnd)}. Продлите заранее — новый срок добавится к этой дате.</div>` : ''}
              </div>
            `;
            }).join('')}</div>`;
          })()}
          <div style="margin-top:14px">
            <div class="small" style="font-weight:600;margin-bottom:6px">Кто платит</div>
            <label class="small" style="display:flex;gap:8px;align-items:flex-start">
              <input type="radio" name="f-payer-mode" value="individual" ${payerDraft.mode === 'individual' ? 'checked' : ''} style="width:auto;margin-top:2px">
              <span>Физическое лицо — картой или по СБП. Вы платите от своего имени, чек придёт на email.</span>
            </label>
            <label class="small" style="display:flex;gap:8px;align-items:flex-start;margin-top:6px">
              <input type="radio" name="f-payer-mode" value="business" ${payerDraft.mode === 'business' ? 'checked' : ''} style="width:auto;margin-top:2px">
              <span>ИП или организация — счёт на оплату с расчётного счёта, чек с вашим ИНН (для учёта расходов).</span>
            </label>
            ${payerDraft.mode === 'business' ? `
              <div class="card" style="margin-top:10px">
                <select id="f-payer-type" style="margin-bottom:8px">
                  <option value="ip" ${payerDraft.type === 'ip' ? 'selected' : ''}>Индивидуальный предприниматель</option>
                  <option value="org" ${payerDraft.type === 'org' ? 'selected' : ''}>Организация (ООО, АО и др.)</option>
                </select>
                <input id="f-payer-name" value="${esc(payerDraft.name)}" placeholder="${payerDraft.type === 'ip' ? 'ФИО предпринимателя' : 'Название организации, например ООО «Ромашка»'}" style="margin-bottom:8px">
                <input id="f-payer-inn" value="${esc(payerDraft.inn)}" inputmode="numeric" maxlength="12" placeholder="ИНН — ${payerDraft.type === 'ip' ? '12' : '10'} цифр" style="margin-bottom:8px">
                ${payerDraft.type === 'org' ? `<input id="f-payer-kpp" value="${esc(payerDraft.kpp)}" maxlength="9" placeholder="КПП (если есть)" style="margin-bottom:8px">` : ''}
                <p class="small muted" style="margin:0">Нажмите у нужного тарифа кнопку оплаты — появится счёт для оплаты
                переводом. Подписка продлится, когда деньги поступят на счёт, обычно через 1–3 рабочих дня.</p>
              </div>
            ` : ''}
          </div>
          <label class="small" style="display:${payerDraft.mode === 'business' ? 'none' : 'flex'};gap:8px;align-items:flex-start;margin-top:12px">
            <input type="checkbox" id="f-autorenew-consent" style="width:auto;margin-top:2px">
            <span>Автопродление: в последний день оплаченного периода списывать оплату
            следующего по текущей цене тарифа с карты, которой я плачу сейчас. Отключить можно
            в любой момент в разделе «Оплата» (<a href="#/legal/payment" target="_blank">условия</a>).</span>
          </label>
          <div id="f-checkout-error" class="small" style="color:var(--danger);margin-top:6px"></div>
          <p class="small muted" style="margin:10px 0 0">🛡 Страница оплаты долго грузится или не открывается? Выключите VPN
          на время оплаты: платёжные страницы российских банков и Robokassa через VPN часто открываются медленно или блокируются.</p>
        ` : '<p class="small muted">Тарифы пока не заданы платформой.</p>'}
      </div>
      ${role === 'owner' && tenant.chainId && !tenant.demo && plans && sellablePlans(plans, false).length ? `
        <h2 style="margin-top:24px">Перейти на тариф для одного заведения</h2>
        <p class="small muted" style="margin-top:-4px">${state.tenants.filter((t) => t.chainId === tenant.chainId).length > 1
          ? 'В сети несколько точек — на обычный тариф можно перейти, когда останется одна точка (лишние удаляются в разделе «Заведение» каждой точки).'
          : 'Сеть из одной точки можно сделать обычным заведением: оплаченный срок сохранится, гости, бонусы и брендинг останутся, дальше — по цене выбранного тарифа.'}</p>
        ${state.tenants.filter((t) => t.chainId === tenant.chainId).length > 1 ? '' : `<div class="card">
          ${sellablePlans(plans, false).map((p) => `
            <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid var(--border)">
              <div class="grow">
                <div>${esc(p.name || p.id)}</div>
                <div class="small muted">${(Number(p.priceRub) || 0).toLocaleString('ru-RU')} ₽/мес</div>
              </div>
              <button class="btn btn-ghost f-convert-to-single" data-plan="${esc(p.id)}" data-name="${esc(p.name || p.id)}" style="width:auto">Перейти</button>
            </div>
          `).join('')}
        </div>`}
      ` : ''}
      ${role === 'owner' && !tenant.chainId && plans && plans.some((p) => p.isChainPlan) ? `
        <h2 style="margin-top:24px">Перейти на тариф сети</h2>
        <p class="small muted" style="margin-top:-4px">Если планируете открыть ещё точки — можно перевести
        уже работающее заведение в сеть: оно останется первой точкой, гости и бонусы никуда не денутся,
        просто биллинг и лояльность станут общими на все точки сети.</p>
        <div class="card">
          ${plans.filter((p) => p.isChainPlan).map((p) => `
            <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid var(--border)">
              <div class="grow">
                <div>${esc(p.name || p.id)}</div>
                <div class="small muted">от ${(Number(p.priceRub) || 0).toLocaleString('ru-RU')} ₽/мес за первую точку</div>
              </div>
              <button class="btn btn-ghost f-convert-to-chain" data-plan="${esc(p.id)}" style="width:auto">Перевести в сеть</button>
            </div>
          `).join('')}
        </div>
      ` : ''}
    `;

    const brandingHtml = () => `
      <h2>Брендинг</h2>
      <p class="small muted">Название, логотип и цвета — для приложения гостей и веб-меню
      по QR. Касса у всех заведений в едином стиле ZalPOS: её видит только персонал.</p>
      ${tenant.chainId ? `
        <div class="card" style="border-color:rgba(139,92,246,.45)">
          <p class="small muted">Это заведение — точка сети. Ниже правится брендинг ВСЕЙ сети
          (гостевое приложение и веб-версия сети общие на все точки) — изменения увидят гости
          в любом заведении этой сети, не только здесь.</p>
        </div>
      ` : ''}
      <div class="card">
        <label class="field"><span>Имя приложения</span>
          <input id="f-brand-name" value="${esc(brandName)}" ${canManage ? '' : 'disabled'}>
        </label>

        <div class="row" style="align-items:center;margin-bottom:16px">
          <img id="f-logo-preview" src="${esc(logoUrl || TRANSPARENT_PIXEL)}" alt=""
            style="width:56px;height:56px;border-radius:12px;object-fit:cover;background:var(--surface-2);flex:none">
          ${canManage ? `
            <div class="grow">
              <input type="file" id="f-logo-file" accept="image/png,image/jpeg,image/webp">
              <div id="f-logo-progress-wrap" style="display:none;margin-top:6px">
                <div class="upload-progress"><div class="upload-progress-bar" id="f-logo-progress-bar"></div></div>
                <div class="row" style="margin-top:3px;justify-content:space-between">
                  <div class="small muted" id="f-logo-progress-text">Подготовка…</div>
                  <button class="btn-link" id="f-logo-cancel" type="button" style="width:auto">Отменить</button>
                </div>
              </div>
              <div id="f-logo-error" class="small" style="color:var(--danger)"></div>
            </div>
          ` : '<div class="grow small muted">Логотип не задан</div>'}
        </div>

        ${canManage ? `
          <div class="small muted" style="margin-bottom:8px">Готовая гамма (применяет цвета ниже — сохранить нужно отдельно)</div>
          ${paletteSwatchesHtml(null)}
        ` : ''}

        <div class="small muted" style="margin-bottom:8px">Цвета</div>
        <p class="small muted" style="margin:-4px 0 10px">Цвета бренда — для приложения и веб-версии
        для гостей. Касса для персонала — в стиле ZalPOS: тёмная или светлая тема
        переключается в самой кассе (меню ☰ → «Тема»).</p>
        ${colorFieldHtml('f-color-primary', 'Основной', primaryColor, canManage)}
        ${colorFieldHtml('f-color-secondary', 'Вторичный', secondaryColor, canManage)}
        ${colorFieldHtml('f-color-button', 'Кнопки', buttonColor, canManage)}
        ${colorFieldHtml('f-color-bg', 'Фон', backgroundColor, canManage)}
        ${colorFieldHtml('f-color-text', 'Текст', textColor, canManage)}
        <div id="f-contrast-warning" class="small" style="color:var(--warning);margin:4px 0 12px"></div>

        <div class="small muted" style="margin-bottom:8px">Предпросмотр</div>
        <div id="f-brand-preview" style="border-radius:14px;padding:16px;border:1px solid var(--border)">
          <div id="f-preview-title" style="font-weight:700;margin-bottom:12px"></div>
          <button id="f-preview-btn" type="button" style="width:auto;padding:10px 20px;border-radius:12px;border:none;font-weight:600">Оплатить</button>
        </div>

        ${canManage ? `<button class="btn btn-primary" id="f-save-branding" style="margin-top:16px">Сохранить брендинг</button>` : ''}
        <div id="f-branding-error" class="small" style="color:var(--danger);margin-top:8px"></div>
      </div>
      <div class="card tents-card">
        <h3 style="margin-top:0">Тейбл-тенты с QR</h3>
        <p class="small muted">Домики на стол: лист A4 складывается пополам, с обеих сторон — логотип,
        название, номер стола и QR этого стола. Гость наводит камеру — открываются меню, заказ, вызов
        официанта и счёт. По одному листу на стол, файл PDF — печатайте на плотной бумаге.</p>
        <button type="button" class="btn btn-primary" id="f-tents" style="width:auto">Скачать PDF</button>
        <div id="f-tents-status" class="small muted" style="margin-top:8px" role="status" aria-live="polite"></div>
      </div>
      ${bookingLinkCardHtml(tenant, tenantId, buttonColor)}
      ${bookingPrepayCardHtml(venueProfile, canManage)}
    `;

    const teamHtml = () => `
      <h2>Команда</h2>
      <div class="card">
        ${members === null ? '<div class="small muted">Загрузка…</div>' : sortedMembers.map((m) => `
          <div style="padding:8px 0;border-bottom:1px solid var(--border)">
            <div class="ellipsis">${esc(memberLabel(m, m.userId === state.uid ? state.auth.currentUser?.email : null))}${m.userId === state.uid ? ' <span class="muted small">(вы)</span>' : ''}</div>
            <div class="small muted">${esc(ROLE_LABELS[m.role] || m.role)}${m.status !== 'active' ? ' · отключён' : ''}</div>
            ${canManage && m.userId !== state.uid && ['manager', 'employee'].includes(m.role) ? `
              <div class="row" style="flex-wrap:wrap;margin-top:6px">
                <select class="f-member-role" data-uid="${esc(m.userId)}" style="width:auto;margin:0">
                  <option value="manager" ${m.role === 'manager' ? 'selected' : ''}>Менеджер</option>
                  <option value="employee" ${m.role === 'employee' ? 'selected' : ''}>Сотрудник</option>
                </select>
                <button class="btn-link f-member-toggle" data-uid="${esc(m.userId)}" data-active="${m.status === 'active' ? '1' : '0'}">
                  ${m.status === 'active' ? 'Отключить' : 'Включить'}
                </button>
                <button class="btn-link f-member-delete" data-uid="${esc(m.userId)}" data-device="${m.email ? '0' : '1'}" data-label="${esc(memberLabel(m))}" style="color:var(--danger)">
                  Удалить
                </button>
              </div>
            ` : ''}
          </div>
        `).join('') || '<div class="small muted">Пока только вы</div>'}

        ${canManage ? `
          <div style="margin-top:14px">
            <label class="field"><span>Пригласить по email</span>
              <input id="f-invite-email" type="email" placeholder="coworker@example.com">
            </label>
            <div class="row">
              <select id="f-invite-role" class="grow">
                <option value="manager">Менеджер</option>
                <option value="employee" selected>Сотрудник</option>
              </select>
              <button class="btn btn-ghost" id="f-invite-submit" style="width:auto">Пригласить</button>
            </div>
            <p class="small muted" style="margin-top:6px">Приглашаемый должен
            сначала сам зарегистрироваться в этой консоли —
            тогда его можно будет найти по email.</p>
            <div id="f-invite-error" class="small" style="color:var(--danger)"></div>
          </div>
        ` : ''}
      </div>

      <h2>График смен</h2>
      <div class="card sched-card" id="f-sched"><div class="small muted">Загрузка графика…</div></div>

      <h2>Сотрудники кассы (вход по PIN)</h2>
      <div class="card">
        <p class="small muted">Отдельно от доступа к ЭТОЙ веб-панели выше:
        эти сотрудники входят прямо в кассу на планшете по имени и
        PIN-коду — им не нужен email и эта страница вообще. У «Сотрудника»
        PIN из 4 цифр, у «Администратора» — из 6.</p>
        ${employees === null ? '<div class="small muted">Загрузка…</div>' : (employees.length === 0
          ? '<div class="small muted">Пока нет ни одного сотрудника с PIN-входом</div>'
          : employees.slice().sort((a, b) => empName(a).localeCompare(empName(b))).map((e) => {
            const pinLen = e.role === 'admin' ? 6 : 4;
            return `
          <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid var(--border)">
            <div class="grow" style="min-width:0">
              <div class="ellipsis">${esc(empName(e) || (rfMode() ? '…' : ''))}</div>
              <div class="small muted">
                ${e.role === 'admin' ? 'Администратор' : 'Сотрудник'} · PIN
                <span title="PIN хранится зашифрованным — посмотреть его нельзя, только задать новый">${'•'.repeat(pinLen)}</span>
                ${e.position && e.position !== 'universal' ? ` · ${esc(POSITION_LABELS[e.position] || e.position)}` : ''}
              </div>
            </div>
            ${canManage ? `
              <button class="btn-link f-emp-edit" data-id="${esc(e.id)}" style="width:auto">Изменить</button>
              <button class="btn-link f-emp-delete" data-id="${esc(e.id)}" data-name="${esc(empName(e))}" style="width:auto;color:var(--danger)">Удалить</button>
            ` : ''}
          </div>
        `;
          }).join(''))}

        ${canManage ? `
          <div style="margin-top:14px">
            <div class="small muted" style="margin-bottom:6px">${editingEmployeeId ? 'Редактирование сотрудника' : 'Новый сотрудник'}</div>
            <label class="field"><span>Имя</span>
              <input id="f-emp-name" placeholder="Имя для кассы (без фамилии)">
            </label>
            <p class="small muted" style="margin:-6px 0 10px">Можно вписать псевдоним («Аня-бар», «Кальянщик 2») — кассе нужно только различать сотрудников. Чем меньше личных данных, тем проще с 152-ФЗ.</p>
            <div class="row">
              <select id="f-emp-role" class="grow">
                <option value="employee">Сотрудник (PIN — 4 цифры)</option>
                <option value="admin">Администратор (PIN — 6 цифр)</option>
              </select>
            </div>
            <label class="field"><span>PIN-код</span>
              <input id="f-emp-pin" type="text" inputmode="numeric" placeholder="${editingEmployeeId ? 'пусто — оставить прежний' : '0000'}" maxlength="6">
            </label>
            <label class="field"><span>Специализация</span>
              <select id="f-emp-position">
                ${Object.entries(POSITION_LABELS).map(([v, label]) =>
                  `<option value="${esc(v)}">${esc(label)}</option>`).join('')}
              </select>
            </label>
            <p class="small muted" style="margin-top:-4px">Определяет, какие вызовы гостя
            из-за стола придут этому сотруднику (см. кнопки «Позвать» в клиентском
            приложении) — например, официант не будет получать вызов кальянщика на угли.</p>
            <div class="row">
              <button class="btn btn-ghost" id="f-emp-submit" style="width:auto">Сохранить</button>
              ${editingEmployeeId ? `<button class="btn-link" id="f-emp-cancel" style="width:auto">Отменить</button>` : ''}
            </div>
            <p class="small muted" style="margin-top:6px">После сохранения сообщите сотруднику
            имя и PIN-код лично — по ним он войдёт в кассу на планшете.</p>
            <div id="f-emp-error" class="small" style="color:var(--danger)"></div>
          </div>
        ` : ''}
      </div>
    `;

    const memberSince = (() => {
      const iso = state.auth.currentUser?.metadata?.creationTime;
      if (!iso) return '—';
      const d = new Date(iso);
      return `${pad(d.getDate())}.${pad(d.getMonth() + 1)}.${d.getFullYear()}`;
    })();

    const profileHtml = () => {
      const email = state.auth.currentUser?.email || '';
      const letter = (email.trim()[0] || '?').toUpperCase();
      return `
      <h2>Профиль</h2>
      <div class="card prof-head">
        <div class="prof-ava" aria-hidden="true">${esc(letter)}</div>
        <div class="prof-who">
          <div class="prof-mail">${esc(email || '—')}</div>
          <div class="prof-meta"><span class="prof-chip">${esc(ROLE_LABELS[role] || role)}</span>
            <span class="small muted">в ZalPOS с ${esc(memberSince)}</span></div>
        </div>
      </div>

      <h2>Заведение</h2>
      <div class="card prof-rows">
        <div class="prof-row"><span class="small muted">Название</span><b>${esc(tenant.name || '—')}</b></div>
        <div class="prof-row"><span class="small muted">Команда</span>
          <a href="#" class="f-dash-tab" data-tab="team">${sortedMembers.length} ${pluralPeople(sortedMembers.length)} →</a></div>
        <div class="prof-row"><span class="small muted">ID для поддержки</span>
          <span class="prof-id"><code>${esc(tenantId)}</code>
          <button type="button" class="btn-link" id="f-profile-copy-id" style="width:auto">Скопировать</button></span></div>
      </div>

      <h2>Пароль</h2>
      <div class="card">
        <label class="field"><span>Текущий пароль</span>
          <input id="f-pass-current" type="password" autocomplete="current-password">
        </label>
        <label class="field"><span>Новый пароль</span>
          <input id="f-pass-new" type="password" autocomplete="new-password" placeholder="Минимум 8 символов">
        </label>
        <button class="btn btn-primary" id="f-pass-change">Сменить пароль</button>
        <div id="f-pass-change-msg" class="small" style="margin-top:8px"></div>
        <details class="prof-forgot">
          <summary class="small">Не помню пароль или входил по ссылке из письма</summary>
          <p class="small muted" style="margin:8px 0">Создайте новый пароль — он появится на экране, сохраните его.</p>
          <button class="btn btn-ghost" id="f-pass-generate">Создать новый пароль</button>
          <div id="f-pass-generate-msg" class="small" style="margin-top:8px;color:var(--danger)"></div>
        </details>
      </div>

      <button class="btn btn-ghost prof-exit" id="f-profile-signout">Выйти из аккаунта</button>
    `;
    };

    const settingsHtml = () => `
      <nav class="set-toc" aria-label="Разделы настроек">
        <button type="button" class="set-chip" data-goto="set-venue">Заведение</button>
        ${canManage ? '<button type="button" class="set-chip" data-goto="set-conn">Подключения</button>' : ''}
        ${role === 'owner' ? '<button type="button" class="set-chip" data-goto="set-data">Данные</button>' : ''}
        <button type="button" class="set-chip" data-goto="set-info">Справка</button>
      </nav>

      <section class="set-group" id="set-venue">
      <div class="set-group-title">Заведение</div>
      <h2>Настройки заведения</h2>
      <div class="card">
        <label class="field"><span>Часовой пояс</span>
          <select id="f-timezone" ${canManage ? '' : 'disabled'}>
            ${TIMEZONE_OPTIONS.map((tz) => `<option value="${esc(tz.id)}" ${generalSettings?.timezone === tz.id ? 'selected' : ''}>${esc(tz.label)}</option>`).join('')}
          </select>
        </label>
        <div class="small muted">Валюта: ${esc(generalSettings?.currency || 'RUB')} · Язык интерфейса: русский</div>
        <div class="small" style="margin-top:8px">✓ Имена и телефоны гостей и сотрудников хранятся только в России и за границу не передаются — из-за ZalPOS подавать в Роскомнадзор ничего не нужно.</div>
        ${canManage ? `<button class="btn btn-ghost" id="f-save-settings" style="margin-top:12px">Сохранить</button>` : ''}
        <div id="f-settings-error" class="small" style="color:var(--danger);margin-top:8px"></div>
      </div>

      <h2>Функции заведения</h2>
      <div class="card">
        <label class="field-checkbox" style="display:flex;align-items:flex-start;gap:10px">
          <input type="checkbox" id="f-hookah-mode" style="width:auto;margin-top:3px"
            ${venueHookahOn(venueProfile) ? 'checked' : ''} ${canManage ? '' : 'disabled'}>
          <span><b>Заведение с кальянами</b><br>
          <span class="small muted">Только с этой функцией гость видит за столом кнопки «Позвать кальянщика»,
          «Поменять угли» и «Перезабивка» и таймер сеанса, а касса — перезабивку и напоминания про угли.
          Без неё у гостя «Позвать официанта» и «Счёт, пожалуйста».</span></span>
        </label>
        <div id="f-hookah-mode-msg" class="small" style="margin-top:8px"></div>
      </div>

      <div class="card">
        <label class="field-checkbox" style="display:flex;align-items:flex-start;gap:10px">
          <input type="checkbox" id="f-delivery-mode" style="width:auto;margin-top:3px"
            ${venueProfile && venueProfile.deliveryEnabled === true ? 'checked' : ''} ${canManage ? '' : 'disabled'}>
          <span><b>Заказы с собой и доставка</b><br>
          <span class="small muted">Кнопка в шапке зала кассы: заказ без стола, статусы «Принят → Готовится → У курьера →
          Доставлен». Включение и выключение видно на всех кассах сразу, без перезапуска.</span></span>
        </label>
      </div>

      ${canManage ? `<h2>Табло заказов</h2>
        <div class="card" id="f-board-box">${boardBoxHtml(tenantId)}</div>` : ''}
      ${role === 'owner' || role === 'admin' ? `<h2>Киоск самообслуживания</h2>
        <div class="card" id="f-kiosk-box">${kioskBoxHtml(tenantId)}</div>` : ''}
      ${role === 'owner' || role === 'admin' ? `<h2>Яндекс Еда и Купер</h2>
        <div class="card" id="f-agg-box">${aggBoxHtml(tenantId)}</div>` : ''}
      ${role === 'owner' || role === 'admin' ? `<h2>Телефония: звонки на кассу</h2>
        <div class="card" id="f-tel-box">${telBoxHtml(tenantId)}</div>` : ''}
      </section>

      ${canManage ? `<section class="set-group" id="set-conn">
      <div class="set-group-title">Подключения</div>
      <p class="small muted" style="margin:-4px 0 6px">Бот заведения, свои программы, CRM и 1С.</p>` : ''}
      ${canManage ? `
        <h2>Telegram-бот заведения</h2>
        <div class="card" id="f-tg-box">${telegramBoxHtml(tgStatusCache.get(tenantId))}</div>
        <h2>Бот в MAX</h2>
        <div class="card" id="f-max-box">${maxBoxHtml(maxStatusCache.get(tenantId), tenantId)}</div>
      ` : ''}

      ${role === 'owner' ? `
        <h2>Открытый API</h2>
        <div class="card" id="f-api-box">${apiKeysBoxHtml(tenantId)}</div>
        <h2>Вебхуки</h2>
        <div class="card" id="f-wh-box">${webhooksBoxHtml(tenantId)}</div>
      ` : ''}

      ${canManage ? '</section>' : ''}

      ${role === 'owner' ? `<section class="set-group" id="set-data">
      <div class="set-group-title">Данные</div>` : ''}
      ${role === 'owner' ? `
        <h2>Резервная копия</h2>
        <div class="card">
          <p class="small muted">Все данные ${tenant.chainId ? 'точки' : 'заведения'} одним файлом: меню, залы и столы,
          чеки и смены, бонусы гостей, сотрудники, склад, брони и настройки. Имён, телефонов и адресов
          гостей в файле нет: их оператор — ZalPOS, и так заведению не нужно ничего подавать о них в
          Роскомнадзор. Храните файл у себя. Скачать можно раз в 3 дня.</p>
          <button class="btn btn-ghost" id="f-backup-tenant">Скачать бэкап ${tenant.chainId ? 'точки' : 'заведения'}</button>
          ${tenant.chainId ? `<button class="btn btn-ghost" id="f-backup-chain" style="margin-top:8px">Скачать бэкап всей сети</button>` : ''}
        </div>
      ` : ''}

      ${role === 'owner' ? '</section>' : ''}

      <section class="set-group" id="set-info">
      <div class="set-group-title">Справка</div>
      <h2>Системные требования</h2>
      <div class="card">
        <div class="small" style="padding:7px 0;border-bottom:1px solid var(--border)">📶 Интернет — Wi-Fi или мобильный. Пропадёт связь — касса продолжит принимать заказы и оплаты и досинхронизирует их сама</div>
        <div class="small" style="padding:7px 0;border-bottom:1px solid var(--border)">📱 Android 8.0 и новее, экран от 8 дюймов рекомендован</div>
        <div class="small" style="padding:7px 0;border-bottom:1px solid var(--border)">🖨️ Принтер чеков — опционально, Bluetooth/USB, настраивается в самом приложении кассы</div>
        <div class="small" style="padding:7px 0">☁️ Все данные хранятся на серверах в России, копия — каждый час в другом городе: ничего не теряется при поломке или замене планшета</div>
      </div>

      <h2>Документы и статус</h2>
      <div class="card">
        <div class="small" style="padding:7px 0;border-bottom:1px solid var(--border)"><a href="#/legal/offer">Публичная оферта</a></div>
        <div class="small" style="padding:7px 0;border-bottom:1px solid var(--border)"><a href="#/legal/privacy">Политика конфиденциальности</a></div>
        <div class="small" style="padding:7px 0"><a href="#/status">Статус системы</a></div>
      </div>
      </section>
    `;

    const faqHtml = () => `
      <h2>Частые вопросы</h2>
      <p class="small muted">Пошаговые действия в кассе и кабинете — в разделе <a href="#" class="f-dash-tab" data-tab="guide">«Инструкция»</a>.</p>
      <div class="card">
        ${FAQ_ITEMS.map((item, i) => `
          <div class="faq-item" data-faq="${i}">
            <div class="faq-question">
              <span>${esc(item.q)}</span>
              <span class="faq-toggle">+</span>
            </div>
            <div class="faq-answer">${esc(item.a)}</div>
          </div>
        `).join('')}
      </div>
      <p class="small center muted">Не нашли ответ? <a href="#" class="f-dash-tab" data-tab="support">Напишите в поддержку</a></p>
    `;

    const selectedTicket = (supportTickets || []).find((t) => t.id === selectedTicketId) || null;

    const ticketThreadHtml = () => `
      <button class="btn-link f-ticket-back" id="f-ticket-back" style="width:auto;margin-bottom:10px">← Все обращения</button>
      <div class="card">
        <div class="row" style="justify-content:space-between;align-items:flex-start">
          <div style="font-weight:700">${esc(selectedTicket.subject || '')}</div>
          <div class="small muted">${selectedTicket.status === 'closed' ? 'Решено' : 'Открыто'}</div>
        </div>
        <div style="margin-top:10px">
          ${ticketMessages === null ? '<div class="spinner"></div>' : (ticketMessages.length ? ticketMessages.map((m) => `
            <div style="margin:8px 0;padding:8px 10px;border-radius:10px;background:${m.authorRole === 'super_admin' || m.authorRole === 'ai' ? 'var(--surface-2)' : 'transparent'};border:1px solid var(--border)">
              <div class="small muted">${esc(m.authorRole === 'ai' ? '🤖 Ассистент ZalPOS' : m.authorRole === 'super_admin' ? (m.authorName ? `${m.authorName} · поддержка ZalPOS` : 'Поддержка ZalPOS') : 'Вы')} · ${fmtDateTime(m.createdAt)}</div>
              ${m.text ? `<div class="small rich-text" style="margin-top:2px">${richText(m.text, { bold: m.authorRole !== 'owner' })}</div>` : ''}
              ${attachmentsHtml(selectedTicket.id, m.attachments)}
            </div>
          `).join('') : '<p class="small muted">Сообщений пока нет.</p>')}
          ${(() => {
            // Сервер ставит aiTypingAt, пока ассистент готовит ответ.
            const at = selectedTicket.aiTypingAt && selectedTicket.aiTypingAt.toMillis ? selectedTicket.aiTypingAt.toMillis() : 0;
            return at && Date.now() - at < 3 * 60 * 1000 && selectedTicket.status !== 'closed'
              ? '<div class="typing-bubble small muted">🤖 Ассистент печатает<span class="typing-dots"><i></i><i></i><i></i></span></div>' : '';
          })()}
        </div>
        <textarea id="f-ticket-reply" rows="3" placeholder="Ваш ответ… Скриншот можно вставить сюда (Ctrl+V)" style="width:100%;resize:vertical;margin-top:10px"></textarea>
        ${pendingFilesHtml(replyDraftFiles, 'f-reply-rm')}
        <div class="row att-actions">
          <button class="btn btn-primary" id="f-ticket-reply-send" style="width:auto" ${replySending ? 'disabled' : ''}>${esc(replySending || 'Отправить')}</button>
          <button type="button" class="btn btn-ghost att-add" id="f-reply-attach" style="width:auto">📎 Прикрепить</button>
          <input type="file" id="f-reply-files" accept="${SUPPORT_ACCEPT}" multiple hidden>
        </div>
        <button class="btn-link f-ticket-toggle-status" id="f-ticket-toggle-status" data-status="${esc(selectedTicket.status)}" style="width:auto;margin-top:8px">
          ${selectedTicket.status === 'closed' ? 'Переоткрыть обращение' : 'Обращение решено'}
        </button>
      </div>
    `;

    const ticketListHtml = () => `
      <h2>Поддержка</h2>
      <div class="card">
        <label class="field"><span>Тема</span>
          <input id="f-ticket-subject" placeholder="Например: не собирается APK">
        </label>
        <label class="field"><span>Сообщение</span>
          <textarea id="f-ticket-message" rows="3" placeholder="Опишите, что случилось. Скриншот можно вставить сюда (Ctrl+V)"></textarea>
        </label>
        ${pendingFilesHtml(ticketDraftFiles, 'f-new-rm')}
        <button type="button" class="btn btn-ghost att-add" id="f-ticket-attach" style="width:auto;margin:0 0 14px">📎 Прикрепить скриншот или файл</button>
        <input type="file" id="f-ticket-files" accept="${SUPPORT_ACCEPT}" multiple hidden>
        <label class="consent-row">
          <input type="checkbox" id="f-ticket-consent" ${supportConsentGiven() ? 'checked' : ''}>
          <span class="consent-text">
            <span>Согласен на обработку данных обращения</span>
            <span class="small muted">Обращение проходит через сервер в России: телефоны, почты, ИНН, номера карт и ФИО в тексте скрываются автоматически, скриншоты остаются в России — ассистент получает только распознанный с них текст, тоже без личных данных. Не пишите пароли, коды из СМС и данные гостей.
              <a href="#/legal/privacy" target="_blank" rel="noopener" class="nowrap">Политика конфиденциальности</a></span>
          </span>
        </label>
        <button class="btn btn-primary" id="f-ticket-create">Создать обращение</button>
      </div>
      ${(supportTickets || []).length ? `<div class="card">${supportTickets.map((t) => `
        <div class="row f-ticket-open" data-id="${esc(t.id)}" style="justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid var(--border);cursor:pointer">
          <div class="small grow" style="min-width:0">
            <b>${esc(t.subject || '')}</b>
            <div class="muted">${fmtDateTime(t.updatedAt || t.createdAt)}</div>
          </div>
          ${(t.lastAuthorRole === 'super_admin' || t.lastAuthorRole === 'ai') && t.status !== 'closed'
            ? '<div class="small" style="color:var(--success);font-weight:700;white-space:nowrap">Есть ответ</div>'
            : `<div class="small muted">${t.status === 'closed' ? 'Решено' : 'Открыто'}</div>`}
        </div>
      `).join('')}</div>` : (supportTicketsError
        ? `<p class="small" style="color:var(--danger)">Не удалось загрузить обращения: ${esc(supportTicketsError)}</p>`
        : '<p class="small muted">Обращений пока не было.</p>')}
      <p class="small center muted">Что-то не открывается вообще? Сначала проверьте <a href="#/status">статус системы</a>.</p>
    `;

    const supportHtml = () => selectedTicket ? ticketThreadHtml() : ticketListHtml();

    // ИИ: владелец только вставляет ключи. Чей ключ, какие у него модели и
    // какую брать для быстрых и сложных задач — решает сервер (/aiKeyProbe).
    // Хранение прежнее: первый ключ — основной провайдер, остальные —
    // дополнительные (касса и сервер их уже понимают).
    const aiState = () => {
      if (aiDraft) return aiDraft;
      const pub = aiPub || aiLegacy?.pub || {};
      const sec = (aiPub ? aiSec : aiLegacy?.sec) || {};
      const legacyVendor = pub.vendor || (pub.baseUrl ? (String(pub.baseUrl).includes('darkapi') ? 'darkapi'
        : String(pub.baseUrl).includes('generativelanguage') ? 'gemini'
          : String(pub.baseUrl).includes('tooken') ? 'tooken' : 'custom') : 'tooken');
      const fromVendor = (id) => {
        if (!id || !AI_VENDORS.some((v) => v.id === id)) return null;
        const p = (pub.vendors || {})[id] || {};
        const k = (sec.vendors || {})[id] || {};
        let key = k.apiKey || '';
        let base = k.baseUrl || '';
        if (!key && id === legacyVendor && pub.apiKey) { key = pub.apiKey; base = base || pub.baseUrl || ''; }
        if (!key && !p.hasKey) return null;
        return {
          id: `v-${id}`, vendor: id, savedKey: key, apiKey: '', baseUrl: base, baseUrl0: base,
          model: p.model || (id === legacyVendor ? pub.model || '' : ''), analyticsModel: p.analyticsModel || '',
          format: p.format || '', enabled: true, hasKey: true,
        };
      };
      const keys = [fromVendor(legacyVendor)];
      if (pub.fallbackVendor && pub.fallbackVendor !== legacyVendor) keys.push(fromVendor(pub.fallbackVendor));
      const secExtra = sec.extraKeys || {};
      (Array.isArray(pub.extraKeys) ? pub.extraKeys : []).filter((k) => k && k.id).slice(0, AI_EXTRA_MAX).forEach((k) => {
        const s = secExtra[k.id] || {};
        keys.push({
          id: String(k.id), vendor: k.vendor || 'custom', savedKey: s.apiKey || '', apiKey: '', baseUrl: s.baseUrl || '', baseUrl0: s.baseUrl || '',
          model: k.model || '', analyticsModel: k.analyticsModel || '', format: k.format || '',
          enabled: k.enabled !== false, hasKey: !!(k.hasKey || s.apiKey),
        });
      });
      return { enabled: pub.enabled === true, keys: keys.filter(Boolean), removed: [], migrated: !aiPub && !!aiLegacy };
    };

    const aiKeyCardHtml = (k, i, total) => {
      const dis = canManage ? '' : 'disabled';
      const v = aiExtraVendor(k.vendor);
      const known = k.hasKey && !k.apiKey;
      const models = k.model ? `быстрые ответы — ${esc(k.model)}${k.analyticsModel && k.analyticsModel !== k.model ? `, сложные — ${esc(k.analyticsModel)}` : ''}` : 'модели подберутся при сохранении';
      return `
        <div class="card ai-extra${k.enabled ? '' : ' ai-extra-off'}">
          <div class="row" style="justify-content:space-between;align-items:center;gap:8px">
            <b>Ключ ${i + 1}${known ? ` · ${esc(v.title)}` : ''}</b>
            <span class="small muted">${i === 0 ? 'основной' : 'запасной'}${k.enabled ? '' : ' · выключен'}</span>
          </div>
          ${known ? `<p class="small" style="margin:6px 0 0">✓ Подключён: ${models}</p>` : ''}
          <label class="field"><span>${known ? 'Заменить ключ' : 'API-ключ'}</span>
            <input type="password" autocomplete="off" id="f-ai-k-${esc(k.id)}" class="f-ai-k" data-i="${i}" data-field="apiKey" value="${esc(k.apiKey)}"
              placeholder="${known ? 'сохранён — вставьте новый, только если меняете' : 'Вставьте ключ любого провайдера'}" ${dis}>
          </label>
          <details${k.vendor === 'custom' && k.baseUrl ? ' open' : ''} style="margin-top:4px">
            <summary class="small muted" style="cursor:pointer">Ключ своего шлюза, которого нет в списке</summary>
            <label class="field" style="margin-top:6px"><span>Адрес API шлюза</span>
              <input class="f-ai-k" data-i="${i}" data-field="baseUrl" value="${esc(k.baseUrl)}" placeholder="https://ваш-шлюз/v1" ${dis}>
            </label>
          </details>
          ${canManage ? `
            <div class="row ai-extra-actions">
              ${total > 1 ? `<label class="row" style="gap:6px;align-items:center;margin:0;cursor:pointer">
                <input type="checkbox" class="f-ai-k-on" data-i="${i}" style="width:auto" ${k.enabled ? 'checked' : ''}>
                <span class="small">Включён</span>
              </label>` : ''}
              <span class="grow"></span>
              ${i > 0 ? `<button class="btn-link f-ai-k-move" data-i="${i}" style="width:auto">↑ Сделать основным</button>` : ''}
              <button class="btn-link f-ai-k-del" data-i="${i}" style="width:auto;color:var(--danger)">Удалить</button>
            </div>` : ''}
        </div>`;
    };

    const aiHtml = () => {
      const st = aiState();
      const chainName = tenant.chainName || (state.tenants.find((t) => t.id === tenantId) || {}).chainName || '';
      return `
        <h2>ИИ-помощники</h2>
        <div class="card">
          <p class="small muted" style="margin-top:0">${tenant.chainId
            ? `Общие настройки для всей сети${chainName ? ` «${esc(chainName)}»` : ''}: ключ покупается один раз и работает во всех точках сети.`
            : 'ИИ подсказывает кассиру, собирает отчёты и отвечает гостям в приложении. Оплата — напрямую провайдеру ИИ по его тарифам.'}</p>
          <p class="small" style="margin:6px 0 0"><b>Как подключить:</b> вставьте API-ключ и нажмите «Сохранить». Подойдёт ключ любого провайдера —
            Tooken Club, DarkAPI, OpenRouter, DeepSeek, OpenAI, Claude, Gemini или своего шлюза. Чей это ключ, какие у него модели и какую брать
            для быстрых и для сложных задач, система определит сама. VPN не нужен: касса обращается к ИИ через сервер ZalPOS.</p>
          <p class="small" style="margin:6px 0 0">Ключа ещё нет? <a href="#" class="f-dash-tab" data-tab="guide" data-guide-q="где взять ключ">Где взять ключ</a> — проще всего Tooken Club, оплата в рублях.</p>
          ${st.migrated ? '<p class="small" style="color:var(--warning,#F59E0B)">Сейчас работают прежние настройки этой точки. После сохранения они станут общими для всей сети.</p>' : ''}
          <label class="row" style="gap:8px;align-items:center;margin:10px 0 0">
            <input type="checkbox" id="f-ai-enabled" ${st.enabled ? 'checked' : ''} ${canManage ? '' : 'disabled'}>
            <span>ИИ-помощники включены</span>
          </label>
        </div>
        ${st.keys.map((k, i) => aiKeyCardHtml(k, i, st.keys.length)).join('')}
        ${canManage && st.keys.length < AI_EXTRA_MAX + 1
          ? `<button class="btn btn-ghost" id="f-ai-k-add" style="width:auto;margin:0 0 6px">＋ ${st.keys.length ? 'Добавить запасной ключ' : 'Добавить ключ'}</button>
             ${st.keys.length ? '<p class="small muted" style="margin:0 0 14px">Запасной ключ отвечает, если у основного кончились деньги или провайдер молчит, — касса переключится сама. Ключ Tooken Club при сохранении сам становится основным.</p>' : ''}`
          : ''}
        ${canManage ? `
          <div class="row" style="gap:8px;flex-wrap:wrap">
            <button class="btn btn-primary" id="f-ai-save" style="width:auto">Сохранить</button>
            ${st.keys.some((k) => k.hasKey) ? '<button class="btn btn-ghost" id="f-ai-test" style="width:auto">Проверить связь</button>' : ''}
          </div>` : '<p class="small muted">Менять настройки ИИ может владелец или администратор.</p>'}
        <div id="f-ai-msg" class="small" style="margin-top:10px;white-space:pre-line"></div>
        <p class="small muted">Какие помощники работают в кассе и длина ответа — в кассе: Админ → Настройки ИИ.</p>
      `;
    };

    const guideTabHtml = () => {
      if (!guideData) {
        loadGuide().then(() => { if (activeTab === 'guide') draw(); })
          .catch(() => { guideLoadFailed = true; if (activeTab === 'guide') draw(); });
        return `<h2>Инструкция</h2>${guideLoadFailed
          ? '<div class="card"><p class="small">Не удалось загрузить инструкцию — проверьте интернет и обновите страницу.</p></div>'
          : '<div class="card"><div class="spinner"></div></div>'}`;
      }
      return `
        <h2>Инструкция</h2>
        <p class="small muted guide-intro">Как настроить заведение и работать в кассе каждый день. Найдите нужное через поиск или выберите раздел.</p>
        ${guideBodyHtml(guideOpen, true)}
        <div class="card guide-share">
          <div class="small"><b>Ссылка для сотрудников</b> — инструкция открывается без входа в кабинет:</div>
          <div class="row" style="justify-content:space-between;align-items:center;gap:10px;margin-top:6px">
            <code class="guide-share-url">${esc(GUIDE_PUBLIC_URL)}</code>
            <button class="btn-link" id="f-guide-copy" style="width:auto">Скопировать</button>
          </div>
        </div>
        <p class="small center muted">Не нашли ответ? <a href="#" class="f-dash-tab" data-tab="support">Напишите в поддержку</a></p>
      `;
    };

    const importHtml = () => {
      const I = importCore;
      const kinds = I ? I.KINDS : null;
      const log = importLog();
      const KIND_ORDER = ['menu', 'stock', 'recipes', 'staff', 'cards'];
      const LABEL = { menu: 'Меню', stock: 'Склад', recipes: 'Техкарты', staff: 'Сотрудники', cards: 'Скидочные карты' };
      const intro = `
        <h2>Перенос данных</h2>
        <div class="card">
          <p class="small" style="margin-top:0">Перенесите данные из прежней кассы — и касса ZalPOS сразу готова к работе:
          меню с ценами и категориями, склад с остатками и ценами закупки, техкарты, сотрудники с новыми PIN-кодами, скидочные карты.</p>
          <ol class="small muted" style="padding-left:18px;margin:8px 0">
            <li>В прежней системе выгрузите данные в Excel или CSV её штатной функцией «Экспорт» / «Выгрузить в Excel»: номенклатуру (меню), остатки склада, техкарты, сотрудников, дисконтные карты.</li>
            <li>Выберите сразу все файлы выгрузки (или одну книгу Excel, где меню, склад и сотрудники — на разных листах). Мы узнаем, что где, и перенесём по очереди: меню → склад → техкарты → сотрудники → карты.</li>
            <li>Проверьте, какие столбцы мы узнали, посмотрите предпросмотр и нажмите «Перенести». Ошибся — «Отменить перенос».</li>
          </ol>
          <p class="small muted" style="margin:0">Формат своей системы не подошёл — скачайте шаблон, вставьте в него столбцы из выгрузки и загрузите:
            ${KIND_ORDER.map((k) => `<a href="#" class="f-imp-template" data-kind="${k}">${LABEL[k]}</a>`).join(' · ')}</p>
        </div>
        <div class="card" style="margin-top:10px">
          <p class="small muted" style="margin:0"><b>Что не переносится и почему.</b> Телефоны, имена и бонусы гостей: согласие на обработку
          данных гости давали вашей прежней системе, а в ZalPOS гость подтверждает его сам, когда входит в приложение (152-ФЗ).
          История чеков остаётся в прежней системе и у вашего ОФД, отчёты ZalPOS начнутся с первого дня работы. PIN-коды не переносятся —
          создадим новые. Файл обрабатывается в вашем браузере; имена сотрудников сохраняются только на сервере в России.</p>
        </div>`;
      // На шагах проверки и итога — без вступления: кнопки ближе.
      const head = '<h2>Перенос данных</h2>';
      const history = log.length ? `
        <h2>Прошлые переносы</h2>
        <div class="card">
          ${log.map((x) => `
            <div class="row" style="justify-content:space-between;align-items:center;gap:8px;padding:8px 0;border-top:1px solid var(--border);flex-wrap:wrap">
              <div class="grow small">${esc(LABEL[x.kind] || x.kind)} · ${fmtDateTime(Timestamp.fromMillis(x.at))}${x.file ? ` · ${esc(x.file)}` : ''}
                <div class="muted">создано ${x.created}${x.updated ? `, обновлено ${x.updated}` : ''}</div></div>
              ${canManage ? `<button class="btn-link f-imp-undo" data-id="${esc(x.id)}" style="width:auto">Отменить перенос</button>` : ''}
            </div>`).join('')}
        </div>` : '';
      if (!canManage) return `${intro}<p class="small muted">Переносить данные может владелец или администратор.</p>`;
      if (imp.step === 'pick' || !kinds) {
        return `${intro}
          <div class="card" style="margin-top:10px">
            <label class="field"><span>Файлы выгрузки: Excel (.xlsx, .xls), .ods, .xml или CSV — можно несколько сразу</span>
              <input type="file" id="f-imp-file" multiple accept=".xlsx,.xls,.ods,.xml,.htm,.html,.csv,.txt,text/csv,application/vnd.ms-excel,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,application/vnd.oasis.opendocument.spreadsheet"></label>
            ${imp.busy ? '<p class="small muted">Читаю файл…</p>' : ''}
            ${imp.error ? `<p class="small" style="color:var(--danger)">${esc(imp.error)}</p>` : ''}
          </div>
          <div class="card" style="margin-top:10px">
            <div class="small" style="font-weight:600;margin-bottom:4px">Меню на фото или в PDF — распознает ИИ</div>
            <p class="small muted" style="margin-top:0">Сфотографируйте страницы меню (ровно, при хорошем свете) или загрузите PDF —
            ИИ вашего заведения (раздел «ИИ») распознает разделы, названия, цены и граммовку. Дальше — обычный предпросмотр,
            где всё можно поправить. До ${MENU_AI_PAGES} снимков или страниц за раз.</p>
            <label class="field"><span>Фото меню (JPEG, PNG, WebP) или PDF</span>
              <input type="file" id="f-imp-ai" multiple accept="image/jpeg,image/png,image/webp,image/heic,image/*,application/pdf,.pdf"></label>
            ${imp.aiBusy ? `<p class="small muted">${esc(imp.aiBusy)}</p>` : ''}
            ${imp.aiError ? `<p class="small" style="color:var(--danger)">${esc(imp.aiError)}</p>` : ''}
          </div>
          ${hallImportBoxHtml(tenantId)}${history}`;
      }
      if (imp.step === 'queue') {
        // Несколько файлов или листов: что где узнали — проверить и начать по очереди.
        return `${head}
          <div class="card" style="margin-top:10px">
            <div class="small" style="font-weight:600;margin-bottom:6px">Нашли данные для переноса: ${imp.queue.length}</div>
            <p class="small muted" style="margin-top:0">Перенесём по очереди. Каждую часть вы проверите в предпросмотре перед переносом.</p>
            ${imp.queue.map((q, i) => `
              <div class="row" style="gap:8px;align-items:center;padding:8px 0;border-top:1px solid var(--border);flex-wrap:wrap">
                <div class="grow small" style="min-width:160px">${esc(q.fileName)}${q.sheets.length > 1 ? ` · лист «${esc(q.sheets[q.sheetIdx].name)}»` : ''}
                  <div class="muted">${(() => { const n = q.sheets[q.sheetIdx].rows.length; const m10 = n % 10, m100 = n % 100; return `${n} ${m10 === 1 && m100 !== 11 ? 'строка' : m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14) ? 'строки' : 'строк'}`; })()}</div></div>
                <select class="f-imp-qkind" data-i="${i}" style="width:auto">
                  <option value="">Пропустить</option>
                  ${KIND_ORDER.map((k) => `<option value="${k}" ${k === q.kind ? 'selected' : ''}>${LABEL[k]}</option>`).join('')}
                </select>
              </div>`).join('')}
            ${imp.error ? `<p class="small" style="color:var(--danger)">${esc(imp.error)}</p>` : ''}
            <div class="row" style="gap:8px;margin-top:12px;flex-wrap:wrap">
              <button class="btn btn-ghost" id="f-imp-back" style="width:auto">Другие файлы</button>
              <button class="btn btn-primary" id="f-imp-qstart" style="width:auto">Начать перенос по очереди</button>
            </div>
          </div>${history}`;
      }
      const sheet = imp.sheets[imp.sheetIdx];
      const headers = sheet.rows[imp.headerIdx] || [];
      const def = kinds[imp.kind];
      const colOpts = (sel) => `<option value="">— нет —</option>${headers.map((h, i) => `<option value="${i}" ${String(sel) === String(i) ? 'selected' : ''}>${esc(h || `Столбец ${i + 1}`)}</option>`).join('')}`;
      if (imp.step === 'map') {
        return `${head}
          <div class="card" style="margin-top:10px">
            <div class="small" style="font-weight:600;margin-bottom:8px">${imp.queue ? `Часть ${imp.qi + 1} из ${imp.queue.length} · ` : ''}${esc(imp.fileName)}</div>
            ${imp.sheets.length > 1 ? `<label class="field"><span>Лист</span><select id="f-imp-sheet">${imp.sheets.map((sh, i) => `<option value="${i}" ${i === imp.sheetIdx ? 'selected' : ''}>${esc(sh.name)} (${sh.rows.length} строк)</option>`).join('')}</select></label>` : ''}
            <label class="field"><span>Что в файле</span><select id="f-imp-kind">${KIND_ORDER.map((k) => `<option value="${k}" ${k === imp.kind ? 'selected' : ''}>${LABEL[k]}</option>`).join('')}</select></label>
            <p class="small muted" style="margin-top:-4px">${esc(def.hint)}</p>
            <label class="field"><span>Строка с названиями столбцов</span><input type="number" id="f-imp-header" min="1" max="${sheet.rows.length}" value="${imp.headerIdx + 1}"></label>
            <div class="small" style="font-weight:600;margin:10px 0 6px">Какой столбец что значит</div>
            ${def.fields.map((f) => `<label class="field"><span>${esc(f.label)}${f.required ? ' *' : ''}</span><select class="f-imp-map" data-field="${f.key}">${colOpts(imp.map[f.key])}</select></label>`).join('')}
            ${imp.kind !== 'staff' ? `<label class="small" style="display:flex;gap:8px;align-items:flex-start;margin-top:8px">
              <input type="checkbox" id="f-imp-update" ${imp.update ? 'checked' : ''} style="width:auto;margin-top:2px">
              <span>${{ menu: 'Позиции с тем же названием обновить: цена, категория, описание', stock: 'Продукты с тем же названием обновить: остаток, цена закупки, минимум', recipes: 'Заменить рецепт у блюд, где он уже есть', cards: 'У карт с тем же номером обновить скидку' }[imp.kind]}. Иначе — пропустить.</span></label>` : ''}
            ${imp.error ? `<p class="small" style="color:var(--danger)">${esc(imp.error)}</p>` : ''}
            <div class="row" style="gap:8px;margin-top:12px;flex-wrap:wrap">
              <button class="btn btn-ghost" id="f-imp-back" style="width:auto">${imp.queue ? 'Другие файлы' : 'Другой файл'}</button>
              ${imp.queue && imp.qi + 1 < imp.queue.length ? '<button class="btn btn-ghost" id="f-imp-qskip" style="width:auto">Пропустить эту часть</button>' : ''}
              <button class="btn btn-primary" id="f-imp-preview" style="width:auto">Предпросмотр</button>
            </div>
          </div>${history}`;
      }
      const plan = imp.plan;
      if (imp.step === 'preview') {
        const sample = plan.create.slice(0, 8);
        const line = (x) => ({
          menu: () => `${esc(x.name)}${x.weight > 0 ? `, ${String(x.weight).replace('.', ',')} ${({ g: 'г', ml: 'мл', pcs: 'шт' })[x.weightUnit] || x.weightUnit}` : ''} — ${rub(x.price)} · ${esc(x.category)}`,
          stock: () => `${esc(x.name)} — ${x.quantity} ${x.unit}${x.cost ? ` · ${rub(x.cost)} за ${{ g: 'кг', ml: 'л' }[x.unit] || x.unit}` : ''}`,
          recipes: () => `${esc(x.dish)}: ${x.lines.map((l) => `${esc(l.ingredient)} ${l.amount} ${l.unit}`).join(', ')}${x.portions > 1 ? ` · на ${x.portions} порц.` : ''}`,
          staff: () => `${esc(x.name)} — ${x.role === 'admin' ? 'администратор' : 'сотрудник'}`,
          cards: () => `Карта ${esc(x.number)} — ${x.percent} %`,
        }[plan.kind])();
        const errs = [...imp.rowErrors.map((e) => `Строка ${e.row}: ${e.msg}`), ...plan.errors.map((e) => e.msg)];
        // Без всех отметок «Перенести» не нажимается; коды — в журнале на сервере.
        const consents = IMPORT_CONSENTS.filter((c) => !c.staff || plan.kind === 'staff');
        const consentOk = consents.every((c) => imp.consent && imp.consent[c.id]);
        return `${head}
          <div class="card" style="margin-top:10px">
            <div class="small" style="font-weight:600">${esc(LABEL[plan.kind])} · ${esc(imp.fileName)}</div>
            <p class="small" style="margin:8px 0">Создадим: <b>${plan.create.length}</b>${plan.newCategories.length ? ` (новых категорий: ${plan.newCategories.length})` : ''}${plan.newStock.length ? ` · новых продуктов на складе: ${plan.newStock.length}` : ''}
              · обновим: <b>${plan.update.length}</b> · пропустим: <b>${plan.skip.length}</b>${errs.length ? ` · с ошибками: <b>${errs.length}</b>` : ''}</p>
            ${sample.length ? `<ul class="small" style="padding-left:18px;margin:6px 0">${sample.map((x) => `<li>${line(x)}</li>`).join('')}${plan.create.length > sample.length ? `<li class="muted">и ещё ${plan.create.length - sample.length}</li>` : ''}</ul>` : ''}
            ${plan.skip.length ? `<details class="small muted"><summary>Что пропустим</summary>${plan.skip.slice(0, 50).map((x) => `<div>${esc(x.name || x.dish || x.number)} — ${esc(x.why)}</div>`).join('')}</details>` : ''}
            ${errs.length ? `<details class="small" style="color:var(--danger)" open><summary>Ошибки — эти строки не перенесём</summary>${errs.slice(0, 50).map((m) => `<div>${esc(m)}</div>`).join('')}${errs.length > 50 ? `<div>и ещё ${errs.length - 50}</div>` : ''}</details>` : ''}
            ${plan.kind === 'staff' ? '<p class="small muted">Каждому создадим новый PIN: сотруднику — 4 цифры, администратору — 6. Список покажем один раз — сохраните его и раздайте лично.</p>' : ''}
            <div class="imp-warn small">
              <b>Перенос может быть неполным.</b> Выгрузки разных систем устроены по-разному: мы переносим только то, что показано
              выше. ${esc(IMPORT_NOT_MOVED[plan.kind])} Перед началом работы проверьте результат в кассе.
            </div>
            ${consents.map((c) => `
              <label class="consent-row">
                <input type="checkbox" class="f-imp-consent" data-id="${c.id}" ${imp.consent && imp.consent[c.id] ? 'checked' : ''} ${imp.busy ? 'disabled' : ''}>
                <span class="consent-text"><span>${esc(c.title)}</span><span class="small muted">${c.text}</span></span>
              </label>`).join('')}
            ${imp.progress ? `<p class="small muted">${esc(imp.progress)}</p>` : ''}
            ${imp.error ? `<p class="small" style="color:var(--danger)">${esc(imp.error)}</p>` : ''}
            <div class="row" style="gap:8px;margin-top:12px;flex-wrap:wrap">
              <button class="btn btn-ghost" id="f-imp-edit" style="width:auto" ${imp.busy ? 'disabled' : ''}>Назад</button>
              <button class="btn btn-primary" id="f-imp-run" style="width:auto" ${imp.busy || !consentOk || !(plan.create.length + plan.update.length) ? 'disabled' : ''}>${imp.busy ? 'Переношу…' : 'Перенести'}</button>
            </div>
          </div>${history}`;
      }
      const r = imp.result;
      return `${head}
        <div class="card" style="margin-top:10px">
          <div class="small" style="font-weight:600">Готово: ${esc(LABEL[plan.kind])}</div>
          <p class="small" style="margin:8px 0">Создано: <b>${r.created}</b>${r.updated ? ` · обновлено: <b>${r.updated}</b>` : ''}. Касса подхватит изменения в течение нескольких минут — или перезапустите её.</p>
          ${r.warnings.map((w) => `<p class="small" style="color:var(--warning);margin:4px 0">${esc(w)}</p>`).join('')}
          ${r.pins.length ? `
            <div class="small" style="font-weight:600;margin-top:10px">PIN-коды для входа в кассу — сохраните сейчас, больше не покажем</div>
            <div id="f-imp-pins" class="small" style="margin:6px 0;font-family:ui-monospace,monospace">${r.pins.map((x) => `<div>${esc(x.name)} — ${x.role === 'admin' ? 'администратор' : 'сотрудник'} — ${x.pin}</div>`).join('')}</div>
            <button class="btn btn-ghost" id="f-imp-copy-pins" style="width:auto">Скопировать список</button>` : ''}
          <div class="row" style="gap:8px;margin-top:12px;flex-wrap:wrap">
            ${imp.queue && imp.qi + 1 < imp.queue.length
              ? `<button class="btn btn-primary" id="f-imp-qnext" style="width:auto">Дальше: ${esc(LABEL[imp.queue[imp.qi + 1].kind])} (${imp.qi + 2} из ${imp.queue.length})</button>`
              : '<button class="btn btn-primary" id="f-imp-next" style="width:auto">Перенести ещё файл</button>'}
          </div>
        </div>${history}`;
    };

    // Склад: остатки и приход по накладной (УПД из ЭДО) — upd-import.js.
    const STOCK_UNIT = { g: 'г', kg: 'кг', ml: 'мл', l: 'л', pcs: 'шт' };
    const STOCK_PRICE_UNIT = { g: '₽/кг', kg: '₽/кг', ml: '₽/л', l: '₽/л', pcs: '₽/шт' };
    const fmtQty = (q) => (Math.round((Number(q) || 0) * 1000) / 1000).toLocaleString('ru-RU');
    const stockHtml = () => {
      const canPost = role === 'owner' || role === 'admin';
      const items = (stockItems || []).filter((x) => x.active !== false);
      const term = (stockFilter || '').trim().toLowerCase();
      const shown = items.filter((x) => !term || String(x.name || '').toLowerCase().includes(term))
        .sort((a, b) => String(a.name || '').localeCompare(String(b.name || ''), 'ru'));
      const U = updCore;
      const lineRow = (d, di, l, li) => {
        const choice = d.choices[li];
        const item = items.find((x) => x.id === choice);
        const compatible = U ? items.filter((x) => !l.unit || U.convertQty(1, l.unit, x.unit) !== null)
          .map((x) => ({ x, s: U.similarity(l.name, x.name) })).sort((a, b) => b.s - a.s).slice(0, 40) : [];
        const delta = item && U ? U.convertQty(l.qty, l.unit || item.unit, item.unit) : null;
        return `<tr>
          <td>${esc(l.name)}</td>
          <td style="white-space:nowrap">${fmtQty(l.qty)} ${esc(l.unitLabel || STOCK_UNIT[l.unit] || '')}</td>
          <td style="white-space:nowrap">${l.price.toLocaleString('ru-RU')} ₽</td>
          <td><select class="f-upd-choice" data-d="${di}" data-l="${li}" ${canPost ? '' : 'disabled'}>
            <option value="new" ${choice === 'new' ? 'selected' : ''}>＋ Новая позиция склада</option>
            <option value="skip" ${choice === 'skip' ? 'selected' : ''}>— не приходовать —</option>
            ${compatible.map(({ x }) => `<option value="${esc(x.id)}" ${choice === x.id ? 'selected' : ''}>${esc(x.name)} (${STOCK_UNIT[x.unit] || ''})</option>`).join('')}
          </select>
          ${item && delta !== null ? `<div class="small muted">+${fmtQty(delta)} ${STOCK_UNIT[item.unit] || ''} → станет ${fmtQty((Number(item.quantity) || 0) + delta)}</div>` : ''}
          ${choice === 'new' ? `<div class="small muted">новая: ${fmtQty(l.qty)} ${STOCK_UNIT[l.unit || 'pcs']}</div>` : ''}</td>
        </tr>`;
      };
      const updCard = () => {
        if (upd.step === 'done') {
          return `<div class="card"><b>Приход проведён</b>
            <p class="small" style="margin:6px 0 0">${esc(upd.summary || '')}</p>
            <button class="btn btn-ghost" id="f-upd-again" style="width:auto;margin-top:10px">Загрузить ещё накладную</button></div>`;
        }
        if (upd.step === 'preview') {
          return `<div class="card">
            ${upd.docs.map((d, di) => `
              <div style="margin-bottom:14px">
                <b>${esc(d.supplier.name || 'Поставщик не указан')}</b>${d.supplier.inn ? ` <span class="small muted">ИНН ${esc(d.supplier.inn)}</span>` : ''}
                <div class="small muted">Накладная № ${esc(d.number || '—')} от ${esc(d.date || '—')} · строк ${d.lines.length} · на сумму ${d.total.toLocaleString('ru-RU')} ₽ с НДС${d.dup ? ' · <b style="color:var(--danger)">уже проведена раньше</b>' : ''}</div>
                <div style="overflow-x:auto;margin-top:8px"><table class="table">
                  <thead><tr><th>Товар в накладной</th><th>Кол-во</th><th>Цена</th><th>Позиция склада</th></tr></thead>
                  <tbody>${d.lines.map((l, li) => lineRow(d, di, l, li)).join('')}</tbody>
                </table></div>
              </div>`).join('')}
            <p class="small muted">Цена — за единицу накладной с НДС. Цена закупки позиции пересчитается как средняя: остаток по старой цене и приход по новой.</p>
            ${upd.error ? `<p class="small" style="color:var(--danger)">${esc(upd.error)}</p>` : ''}
            ${canPost ? `<div class="row" style="gap:8px;flex-wrap:wrap">
              <button class="btn btn-primary" id="f-upd-post" style="width:auto">Провести приход</button>
              <button class="btn btn-ghost" id="f-upd-cancel" style="width:auto">Отмена</button>
            </div>` : '<p class="small muted">Провести приход может владелец или администратор.</p>'}
          </div>`;
        }
        return `<div class="card">
          <b>Приход по накладной</b>
          <p class="small muted" style="margin:6px 0 10px">Загрузите XML-файл УПД — его выгружают системы ЭДО (Диадок, СБИС, Контур и другие) или присылает поставщик.
            Строки сами сопоставятся с позициями склада, остатки и цены закупки пересчитаются. Можно выбрать несколько файлов сразу.</p>
          ${canPost ? '<input type="file" id="f-upd-file" accept=".xml,text/xml,application/xml" multiple>' : '<p class="small muted">Проводить приход может владелец или администратор.</p>'}
          ${upd.error ? `<p class="small" style="color:var(--danger);margin-top:8px">${esc(upd.error)}</p>` : ''}
          ${canPost ? `<div id="f-edo-box">${edoBoxHtml(tenantId)}</div>` : ''}
        </div>`;
      };
      const zoned = items.some(hasZones);
      const zonesCell = (x) => {
        if (!hasZones(x)) return '<span class="muted">основной склад</span>';
        const b = zoneBalances(x);
        return STOCK_ZONES.filter((z) => z.id === 'main' ? b.main !== 0 : b[z.id] > 0)
          .map((z) => `<span style="white-space:nowrap${b[z.id] < 0 ? ';color:var(--danger)' : ''}">${esc(z.label)}: ${fmtQty(b[z.id])}</span>`).join('<br>');
      };
      const moveItem = items.find((x) => x.id === stockMove.itemId);
      const moveCard = () => `
        <div class="card" id="stock-move">
          <b>Перемещение между складами</b>
          <p class="small muted" style="margin:6px 0 10px">Основной склад, бар, кухня, кальянная. Выдали продукты в цех — отметьте здесь:
          общий остаток не меняется, а касса при продаже спишет сначала из того цеха, который готовит позицию (вид раздела меню:
          кухня, бар, кальяны), не хватит — с основного склада.</p>
          ${canPost ? `
          <div class="move-grid">
            <label class="field"><span>Позиция</span><select id="f-move-item">
              <option value="">— выберите —</option>
              ${items.slice().sort((a, b) => String(a.name || '').localeCompare(String(b.name || ''), 'ru'))
                .map((x) => `<option value="${esc(x.id)}" ${x.id === stockMove.itemId ? 'selected' : ''}>${esc(x.name || '')}</option>`).join('')}
            </select></label>
            <label class="field"><span>Откуда</span><select id="f-move-from">${STOCK_ZONES.map((z) => `<option value="${z.id}" ${z.id === stockMove.from ? 'selected' : ''}>${esc(z.label)}${moveItem ? ` (${fmtQty(zoneBalances(moveItem)[z.id])})` : ''}</option>`).join('')}</select></label>
            <label class="field"><span>Куда</span><select id="f-move-to">${STOCK_ZONES.map((z) => `<option value="${z.id}" ${z.id === stockMove.to ? 'selected' : ''}>${esc(z.label)}</option>`).join('')}</select></label>
            <label class="field"><span>Сколько${moveItem ? `, ${esc(STOCK_UNIT[moveItem.unit] || '')}` : ''}</span><input id="f-move-qty" type="text" inputmode="decimal" autocomplete="off" placeholder="например, 2,5" value="${esc(stockMove.qty || '')}"></label>
          </div>
          <button class="btn btn-primary" id="f-move-go" style="width:auto">Переместить</button>` : '<p class="small muted">Перемещать может владелец или администратор.</p>'}
          <div id="f-move-status" class="small ${stockMove.error ? 'error' : 'muted'}" style="margin-top:8px" role="status" aria-live="polite">${esc(stockMove.error || stockMove.done || '')}</div>
        </div>`;
      return `
        <h2>Склад</h2>
        ${updCard()}
        ${items.length ? moveCard() : ''}
        <div class="card">
          <div class="row" style="justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap">
            <b>Остатки</b>
            <input id="f-stock-filter" placeholder="Поиск по названию" value="${esc(stockFilter || '')}" style="max-width:260px">
          </div>
          ${stockItems === null ? '<div class="spinner"></div>' : !items.length
            ? '<p class="small muted">На складе пока пусто. Загрузите накладную выше, перенесите склад из прежней системы («Перенос данных») или заведите продукты в кассе: Админ → Склад.</p>'
            : `<div style="overflow-x:auto;margin-top:8px"><table class="table">
                <thead><tr><th>Позиция</th><th>Остаток</th>${zoned ? '<th>Где лежит</th>' : ''}<th>Цена закупки</th></tr></thead>
                <tbody>${shown.slice(0, 400).map((x) => {
                  const low = Number(x.minQuantity) > 0 && Number(x.quantity) <= Number(x.minQuantity);
                  return `<tr><td>${esc(x.name || '')}${x.category ? ` <span class="small muted">· ${esc(x.category)}</span>` : ''}</td>
                    <td style="white-space:nowrap;${Number(x.quantity) < 0 || low ? 'color:var(--danger)' : ''}">${fmtQty(x.quantity)} ${STOCK_UNIT[x.unit] || ''}${low ? ' · мало' : ''}</td>
                    ${zoned ? `<td class="small">${zonesCell(x)}</td>` : ''}
                    <td style="white-space:nowrap">${Number(x.costPrice) > 0 ? `${Number(x.costPrice).toLocaleString('ru-RU')} ${STOCK_PRICE_UNIT[x.unit] || '₽'}` : '<span class="muted">—</span>'}</td></tr>`;
                }).join('')}</tbody>
              </table></div>
              ${shown.length > 400 ? `<p class="small muted">Показаны первые 400 из ${shown.length} — уточните поиск.</p>` : ''}`}
          <p class="small muted" style="margin-top:8px">Списание по техкартам при продаже, инвентаризация и заготовки — в кассе: Админ → Склад.</p>
        </div>
        ${foodcostBoxHtml(tenantId, canPost)}
        ${mercuryBoxHtml(tenantId, role)}`;
    };

    const TAB_RENDERERS = {
      overview: overviewHtml, guide: guideTabHtml, devices: devicesHtml, billing: billingHtml, plans: plansHtml,
      branding: brandingHtml, team: teamHtml, ai: aiHtml, profile: profileHtml, settings: settingsHtml,
      faq: faqHtml, support: supportHtml, import: importHtml, stock: stockHtml, guests: () => guestsTabHtml(tenantId),
      delivery: () => deliveryTabHtml(tenantId),
    };
    renderKeepingInputs(body, (TAB_RENDERERS[activeTab] || overviewHtml)() + dashboardNavHtml(activeTab, daysLeft !== null, tenant.name, tenant.chainId));
    // В кабинете кнопки чата нет: у него есть раздел «Поддержка».
    setSupportChat({ mode: 'hidden' });

    document.querySelectorAll('.f-dash-tab').forEach((el) => {
      el.onclick = (e) => {
        e.preventDefault();
        if (activeTab !== el.dataset.tab) window.scrollTo(0, 0);
        activeTab = el.dataset.tab;
        rememberTab(activeTab);
        // Ссылка на конкретную статью: инструкция откроется с поиском по ней.
        if (el.dataset.guideQ) guidePendingQuery = el.dataset.guideQ;
        draw();
      };
    });
    if (activeTab === 'overview') bindMenuAbc(tenantId, draw);
    if (activeTab === 'overview' && $('f-accmail-box')) bindAccMail(tenantId, draw);
    if (activeTab === 'overview' && $('f-acc-export')) {
      $('f-acc-export').onclick = () => exportForAccountant(tenantId, tenant.name, generalSettings?.timezone || 'Europe/Moscow');
    }
    if (activeTab === 'branding' && $('f-tents')) {
      $('f-tents').onclick = () => downloadTableTents(tenantId, tenant, branding);
    }
    if (activeTab === 'branding') bindBookingLinkCard(tenant, tenantId, buttonColor);
    if (activeTab === 'branding') bindBookingPrepayCard(tenantId);
    if (activeTab === 'team') bindStaffSchedule(tenantId, employees || [], canManage, (e) => empName(e) || (rfMode() ? '…' : ''));
    if (activeTab === 'guests') bindGuestsTab(tenantId, draw);
    if (activeTab === 'delivery') bindDeliveryTab(tenantId, draw);
    if (activeTab === 'stock') {
      if (!stockWatching) {
        stockWatching = true;
        sub(onSnapshot(tcol('inventoryItems'), (snap) => {
          stockItems = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
          if (activeTab === 'stock') draw();
        }, () => { stockItems = stockItems || []; if (activeTab === 'stock') draw(); }));
      }
      if (!updCore) loadUpdCore().then(() => { if (activeTab === 'stock') draw(); }).catch(() => {});
      bindFoodcostBox(tenantId, draw);
      bindMercuryBox(tenantId, role, draw);
      if ($('f-stock-filter')) $('f-stock-filter').oninput = (e) => { stockFilter = e.target.value; draw(); };
      const keepMove = () => {
        stockMove.itemId = ($('f-move-item') || {}).value || '';
        stockMove.from = ($('f-move-from') || {}).value || 'main';
        stockMove.to = ($('f-move-to') || {}).value || 'bar';
        stockMove.qty = ($('f-move-qty') || {}).value || '';
      };
      ['f-move-item', 'f-move-from', 'f-move-to'].forEach((id) => { if ($(id)) $(id).onchange = () => { keepMove(); stockMove.error = ''; stockMove.done = ''; draw(); }; });
      if ($('f-move-qty')) $('f-move-qty').oninput = () => keepMove();
      if ($('f-move-go')) $('f-move-go').onclick = async () => {
        keepMove();
        const it = (stockItems || []).find((x) => x.id === stockMove.itemId);
        stockMove.error = '';
        stockMove.done = '';
        try {
          if (!it) throw new Error('Выберите позицию склада');
          const plan = planTransfer(it, stockMove.from, stockMove.to, Number(String(stockMove.qty).replace(',', '.')));
          $('f-move-go').disabled = true;
          const now = Timestamp.now();
          const batch = writeBatch(state.db);
          const data = { updatedAt: now };
          for (const [k, v] of Object.entries(plan.inc)) data[k] = increment(v);
          batch.update(doc(tcol('inventoryItems'), it.id), data);
          batch.set(doc(tcol('inventoryMovements')), {
            itemId: it.id, itemName: it.name || '', unit: it.unit || 'pcs', type: 'transfer', delta: 0,
            resultingQty: Number(it.quantity) || 0, fromZone: stockMove.from, toZone: stockMove.to, qty: plan.qty,
            reason: `Перемещение: ${zoneLabel(stockMove.from)} → ${zoneLabel(stockMove.to)}, ${fmtQty(plan.qty)} ${STOCK_UNIT[it.unit] || ''}`.trim(),
            employeeName: state.auth.currentUser?.email || '', createdAt: now,
          });
          await batch.commit();
          stockMove.done = `Перемещено: ${it.name} — ${fmtQty(plan.qty)} ${STOCK_UNIT[it.unit] || ''}, ${zoneLabel(stockMove.from)} → ${zoneLabel(stockMove.to)}.`;
          stockMove.qty = '';
        } catch (err) {
          stockMove.error = err?.message || String(err);
        }
        draw();
      };
      // Накладные с диска или из ЭДО: [{ name, buf, edoId? }] → предпросмотр.
      const openUpdSources = async (sources) => {
        try {
          const U = await loadUpdCore();
          const items = (stockItems || []).filter((x) => x.active !== false);
          const docs = [];
          for (const f of sources) {
            let d;
            try {
              d = U.parseUpd(U.decodeXml(f.buf));
            } catch (err) {
              throw new Error(`${f.name}: ${err?.message || err}`);
            }
            if (f.edoId) d.edoId = f.edoId;
            d.key = [d.supplier.inn || d.supplier.name, d.number, d.date].join('|');
            // Та же накладная уже проведена — предупреждаем (приход не задвоится).
            const seen = await getDocs(query(tcol('inventoryMovements'), where('invoiceKey', '==', d.key), limit(1))).catch(() => null);
            d.dup = !!(seen && seen.docs && seen.docs.length);
            d.choices = d.lines.map((l) => { const m = U.matchItem(l, items); return m ? m.id : 'new'; });
            docs.push(d);
          }
          upd = { step: 'preview', docs, error: '' };
        } catch (err) {
          upd = { step: 'pick', error: err?.message || String(err) };
        }
        draw();
      };
      if ($('f-upd-file')) $('f-upd-file').onchange = async (e) => {
        const files = [...(e.target.files || [])];
        if (!files.length) return;
        const sources = [];
        for (const f of files) sources.push({ name: f.name, buf: await f.arrayBuffer() });
        await openUpdSources(sources);
      };
      if ($('f-edo-box')) bindEdoBox(tenantId, draw, openUpdSources);
      document.querySelectorAll('.f-upd-choice').forEach((el) => {
        el.onchange = () => { upd.docs[Number(el.dataset.d)].choices[Number(el.dataset.l)] = el.value; draw(); };
      });
      if ($('f-upd-cancel')) $('f-upd-cancel').onclick = () => { upd = { step: 'pick' }; draw(); };
      if ($('f-upd-again')) $('f-upd-again').onclick = () => { upd = { step: 'pick' }; draw(); };
      if ($('f-upd-post')) $('f-upd-post').onclick = async () => {
        const btn = $('f-upd-post');
        const U = updCore;
        const dups = upd.docs.filter((d) => d.dup);
        if (dups.length && !(await uiConfirm(`Накладная № ${dups[0].number} уже проводилась. Провести приход ещё раз?`))) return;
        btn.disabled = true;
        try {
          const now = Timestamp.fromDate(new Date());
          const byId = new Map((stockItems || []).map((x) => [x.id, { ...x }]));
          const ops = [];
          let added = 0;
          let created = 0;
          for (const d of upd.docs) {
            const reason = `Накладная № ${d.number || '—'} от ${d.date || '—'}${d.supplier.name ? `, ${d.supplier.name}` : ''}`;
            d.lines.forEach((l, li) => {
              const choice = d.choices[li];
              if (choice === 'skip') return;
              if (choice === 'new') {
                const unit = l.unit || 'pcs';
                const ref = doc(tcol('inventoryItems'));
                ops.push({ type: 'set', ref, data: {
                  name: l.name, category: '', unit, quantity: l.qty, minQuantity: 0, active: true, note: '', updatedAt: now,
                  isMarked: false, gtin: '', costPrice: U.costPerPriceUnit(l, unit), recipe: [], recipeOutput: 0,
                } });
                ops.push({ type: 'set', ref: doc(tcol('inventoryMovements')), data: {
                  itemId: ref.id, itemName: l.name, unit, type: 'receipt', delta: l.qty, resultingQty: l.qty, reason, invoiceKey: d.key, createdAt: now,
                } });
                created++;
                return;
              }
              const it = byId.get(choice);
              if (!it) return;
              const delta = U.convertQty(l.qty, l.unit || it.unit, it.unit);
              if (delta === null) throw new Error(`«${l.name}»: в накладной ${l.unitLabel || l.unit}, а на складе ${STOCK_UNIT[it.unit]} — выберите другую позицию или «Новая позиция»`);
              const pu = U.priceUnit(it.unit);
              const was = Math.max(0, Number(it.quantity) || 0);
              const cost = U.averageCost(U.convertQty(was, it.unit, pu), Number(it.costPrice) || 0, U.convertQty(delta, it.unit, pu), U.costPerPriceUnit(l, it.unit));
              it.quantity = (Number(it.quantity) || 0) + delta;
              it.costPrice = cost;
              ops.push({ type: 'update', ref: doc(tcol('inventoryItems'), it.id), data: { quantity: increment(delta), costPrice: cost, updatedAt: now } });
              ops.push({ type: 'set', ref: doc(tcol('inventoryMovements')), data: {
                itemId: it.id, itemName: it.name, unit: it.unit, type: 'receipt', delta, resultingQty: it.quantity, reason, invoiceKey: d.key, createdAt: now,
              } });
              added++;
            });
          }
          // Пачками: у хранилища предел на одну запись.
          for (let i = 0; i < ops.length; i += 400) {
            const batch = writeBatch(state.db);
            ops.slice(i, i + 400).forEach((o) => (o.type === 'set' ? batch.set(o.ref, o.data) : batch.update(o.ref, o.data)));
            await batch.commit();
          }
          const edoIds = upd.docs.map((d) => d.edoId).filter(Boolean);
          if (edoIds.length) {
            callSaasGateway('edo', { tenantId, action: 'posted', ids: edoIds }).catch(() => {});
            const es = edoCache.get(tenantId);
            if (es && es.docs) edoCache.set(tenantId, { ...es, picked: new Set(), docs: es.docs.map((x) => (edoIds.includes(x.id) ? { ...x, posted: true } : x)) });
          }
          upd = { step: 'done', summary: `Оприходовано строк: ${added + created}${created ? `, из них новых позиций склада: ${created}` : ''}. Остатки и цены закупки обновлены — касса увидит их сразу.` };
        } catch (err) {
          upd.error = `Не проведено: ${err?.message || err}`;
        }
        draw();
      };
    }
    if (activeTab === 'import') {
      if (!importCore) loadImportCore().then(draw).catch((e) => { imp.error = `Не загрузился модуль переноса: ${e?.message || e}`; draw(); });
      const I = importCore;
      // Модуль мог догрузиться после этой отрисовки — берём актуальный.
      const toMap = (kind = '') => {
        const core = importCore;
        const sheet = imp.sheets[imp.sheetIdx];
        imp.headerIdx = core.findHeader(sheet.rows);
        imp.kind = kind || core.guessKind(sheet.rows[imp.headerIdx]) || imp.kind || 'menu';
        imp.map = core.guessMapping(imp.kind, sheet.rows[imp.headerIdx]);
      };
      // Часть очереди «всё сразу» — обычные шаги: столбцы → предпросмотр → перенос.
      const startPart = (queue, qi) => {
        const q = queue[qi];
        imp = { step: 'map', fileName: q.fileName, sheets: q.sheets, sheetIdx: q.sheetIdx, update: false, queue, qi };
        toMap(q.kind);
        draw();
      };
      document.querySelectorAll('.f-imp-template').forEach((el) => {
        el.onclick = async (e) => {
          e.preventDefault();
          const core = await loadImportCore();
          const blob = new Blob([core.templateCsv(el.dataset.kind)], { type: 'text/csv;charset=utf-8' });
          const a = document.createElement('a');
          a.href = URL.createObjectURL(blob);
          a.download = `zalpos-${el.dataset.kind}.csv`;
          a.click();
          setTimeout(() => URL.revokeObjectURL(a.href), 2000);
        };
      });
      if ($('f-imp-file')) {
        $('f-imp-file').onchange = async (e) => {
          const files = [...(e.target.files || [])].slice(0, 10);
          if (!files.length) return;
          imp = { step: 'pick', busy: true };
          draw();
          try {
            const core = await loadImportCore();
            const ORDER = ['menu', 'stock', 'recipes', 'staff', 'cards'];
            const parts = [];
            const failed = [];
            for (const file of files) {
              try {
                if (file.size > 15 * 1024 * 1024) throw new Error('больше 15 МБ — выгрузите данные частями');
                const sheets = await core.readTable(new Uint8Array(await file.arrayBuffer()), file.name);
                // Каждый лист со строками — отдельная часть; что в нём, угадываем по заголовкам.
                const found = sheets.map((sh, i) => ({ sh, i })).filter(({ sh }) => sh.rows.length > 1).map(({ sh, i }) => ({
                  fileName: file.name, sheets, sheetIdx: i, kind: core.guessKind(sh.rows[core.findHeader(sh.rows)]) || '',
                }));
                const known = found.filter((x) => x.kind);
                parts.push(...(known.length ? known : found.slice(0, 1)));
              } catch (err) {
                failed.push(`${file.name}: ${err?.message || err}`);
              }
            }
            if (!parts.length) throw new Error(failed.join('; ') || 'в файлах нет строк');
            if (parts.length === 1 && !failed.length) {
              const [q] = parts;
              imp = { step: 'map', fileName: q.fileName, sheets: q.sheets, sheetIdx: q.sheetIdx, update: false };
              toMap(q.kind);
            } else {
              parts.sort((a, b) => (ORDER.indexOf(a.kind) + 1 || 99) - (ORDER.indexOf(b.kind) + 1 || 99));
              imp = { step: 'queue', queue: parts, error: failed.length ? `Не прочитали: ${failed.join('; ')}` : '' };
            }
          } catch (err) {
            imp = { step: 'pick', error: `Не получилось прочитать файл: ${err?.message || err}` };
          }
          draw();
        };
      }
      if ($('f-hall-file') || $('f-hall-add')) bindHallImportBox(tenantId, draw);
      if ($('f-imp-ai')) {
        $('f-imp-ai').onchange = async (e) => {
          const files = [...(e.target.files || [])].slice(0, MENU_AI_PAGES);
          if (!files.length) return;
          imp = { step: 'pick', aiBusy: 'Готовлю снимки…' };
          draw();
          try {
            const pages = await menuPhotoPages(files, (t) => { imp.aiBusy = t; draw(); });
            if (!pages.length) throw new Error('не нашли ни одной картинки или страницы PDF');
            const rows = [['Категория', 'Название', 'Цена', 'Описание', 'Выход']];
            const seen = new Set();
            const failed = [];
            for (let i = 0; i < pages.length; i++) {
              imp.aiBusy = `Распознаю ${pages.length > 1 ? `снимок ${i + 1} из ${pages.length}` : 'снимок'}… (до минуты на каждый)`;
              draw();
              try {
                const { data } = await callSaasGateway('menuImportAi', { tenantId, pages: [pages[i]] });
                for (const r of (data.rows || []).slice(1)) {
                  const key = r.slice(0, 3).join('|').toLowerCase();
                  if (!seen.has(key)) { seen.add(key); rows.push(r); }
                }
              } catch (err) {
                if (err.status === 412 || err.status === 429) throw err;
                failed.push(`снимок ${i + 1}: ${err.message || err}`);
              }
            }
            if (rows.length < 2) throw new Error(failed.join('; ') || 'позиций с ценами не нашлось');
            imp = { step: 'map', fileName: `Меню с ${pages.length > 1 ? `${pages.length} снимков` : 'снимка'} — распознано ИИ`,
              sheets: [{ name: 'Меню', rows }], sheetIdx: 0, update: false };
            toMap('menu');
            if (failed.length) imp.error = `Часть снимков не распознана: ${failed.join('; ')}`;
          } catch (err) {
            imp = { step: 'pick', aiError: `Не получилось распознать меню: ${err?.message || err}` };
          }
          draw();
        };
      }
      if ($('f-imp-sheet')) $('f-imp-sheet').onchange = (e) => { imp.sheetIdx = Number(e.target.value) || 0; toMap(); draw(); };
      if ($('f-imp-kind')) $('f-imp-kind').onchange = (e) => { imp.kind = e.target.value; imp.map = I.guessMapping(imp.kind, imp.sheets[imp.sheetIdx].rows[imp.headerIdx] || []); draw(); };
      if ($('f-imp-header')) $('f-imp-header').onchange = (e) => {
        const rows = imp.sheets[imp.sheetIdx].rows;
        imp.headerIdx = Math.min(rows.length - 1, Math.max(0, (Number(e.target.value) || 1) - 1));
        imp.map = I.guessMapping(imp.kind, rows[imp.headerIdx]);
        draw();
      };
      document.querySelectorAll('.f-imp-map').forEach((el) => {
        el.onchange = () => {
          if (el.value === '') delete imp.map[el.dataset.field];
          else imp.map[el.dataset.field] = Number(el.value);
        };
      });
      if ($('f-imp-update')) $('f-imp-update').onchange = (e) => { imp.update = e.target.checked; };
      if ($('f-imp-back')) $('f-imp-back').onclick = () => { imp = { step: 'pick' }; draw(); };
      if ($('f-imp-edit')) $('f-imp-edit').onclick = () => { imp.step = 'map'; imp.error = ''; draw(); };
      if ($('f-imp-next')) $('f-imp-next').onclick = () => { imp = { step: 'pick' }; draw(); };
      document.querySelectorAll('.f-imp-qkind').forEach((el) => {
        el.onchange = () => { imp.queue[Number(el.dataset.i)].kind = el.value; };
      });
      if ($('f-imp-qstart')) $('f-imp-qstart').onclick = () => {
        const ORDER = ['menu', 'stock', 'recipes', 'staff', 'cards'];
        const queue = imp.queue.filter((q) => q.kind).sort((a, b) => ORDER.indexOf(a.kind) - ORDER.indexOf(b.kind));
        if (!queue.length) { imp.error = 'Выберите, что в файлах, хотя бы для одной части'; draw(); return; }
        startPart(queue, 0);
      };
      if ($('f-imp-qnext')) $('f-imp-qnext').onclick = () => startPart(imp.queue, imp.qi + 1);
      if ($('f-imp-qskip')) $('f-imp-qskip').onclick = () => startPart(imp.queue, imp.qi + 1);
      if ($('f-imp-preview')) {
        $('f-imp-preview').onclick = async () => {
          imp.error = '';
          const missing = I.KINDS[imp.kind].fields.filter((f) => f.required && imp.map[f.key] == null);
          if (missing.length) { imp.error = `Выберите столбец: ${missing.map((f) => f.label).join(', ')}`; draw(); return; }
          const rows = imp.sheets[imp.sheetIdx].rows.slice(imp.headerIdx + 1);
          const { items, errors } = I.buildRows(imp.kind, rows, imp.map, { headerIndex: imp.headerIdx, headers: imp.sheets[imp.sheetIdx].rows[imp.headerIdx] || [] });
          if (!items.length) { imp.error = 'В файле не нашлось строк для переноса — проверьте столбцы и строку заголовков'; draw(); return; }
          try {
            imp.existing = await importExisting();
            imp.plan = I.planImport(imp.kind, items, imp.existing, { update: imp.update });
            imp.rowErrors = errors;
            imp.consent = {};
            imp.step = 'preview';
          } catch (err) {
            imp.error = `Не получилось проверить данные заведения: ${err?.message || err}`;
          }
          draw();
        };
      }
      document.querySelectorAll('.f-imp-consent').forEach((el) => {
        el.onchange = () => { imp.consent = { ...(imp.consent || {}), [el.dataset.id]: el.checked }; draw(); };
      });
      if ($('f-imp-run')) {
        $('f-imp-run').onclick = async () => {
          imp.busy = true;
          imp.error = '';
          draw();
          try {
            imp.result = await runImport(imp.plan, imp.existing);
            imp.step = 'done';
          } catch (err) {
            imp.error = `Перенос прервался: ${err?.message || err}. Уже записанное можно отменить в «Прошлых переносах».`;
          }
          imp.busy = false;
          imp.progress = '';
          draw();
        };
      }
      if ($('f-imp-copy-pins')) $('f-imp-copy-pins').onclick = () => copyToClipboard(imp.result.pins.map((x) => `${x.name} — ${x.role === 'admin' ? 'администратор' : 'сотрудник'} — PIN ${x.pin}`).join('\n'));
      document.querySelectorAll('.f-imp-undo').forEach((el) => {
        el.onclick = async () => {
          if (!(await uiConfirm('Отменить перенос? Созданные им позиции, продукты, сотрудники и карты удалятся, перенесённые рецепты снимутся. Обновлённые цены и остатки не вернутся.'))) return;
          el.disabled = true;
          try {
            const n = await undoImport(el.dataset.id);
            toast(`Перенос отменён: изменений — ${n}`);
          } catch (err) {
            toast(`Не удалось отменить: ${err?.message || err}`);
          }
          draw();
        };
      });
    }
    if (activeTab === 'guide' && guideData) {
      bindGuide(body, guideOpen);
      if ($('f-guide-copy')) $('f-guide-copy').onclick = () => copyToClipboard(GUIDE_PUBLIC_URL);
    }
    // Название для кабинета и панели платформы; в приложениях — своё, из
    // «Брендинга». Правила дают владельцу менять в документе только name.
    if ($('f-copy-slug')) $('f-copy-slug').onclick = () => copyToClipboard(tenant.slug || '');
    if ($('f-tg-box')) bindTelegramBox(tenantId, draw);
    if ($('f-max-box')) bindMaxBox(tenantId, draw);
    document.querySelectorAll('.set-chip').forEach((b) => {
      b.onclick = () => { const g = document.getElementById(b.dataset.goto); if (g) g.scrollIntoView({ behavior: 'smooth', block: 'start' }); };
    });
    if ($('f-board-box')) bindBoardBox(tenantId, draw);
    if ($('f-kiosk-box')) bindKioskBox(tenantId, draw);
    if ($('f-tel-box')) bindTelBox(tenantId, draw);
    if ($('f-agg-box')) bindAggBox(tenantId, draw);
    if ($('f-api-box')) bindApiKeysBox(tenantId, draw);
    if ($('f-wh-box')) bindWebhooksBox(tenantId, draw);
    if ($('f-backup-tenant')) $('f-backup-tenant').onclick = () => exportVenueBackup({ tenantId, fileKey: tenant.slug, label: tenant.name });
    if ($('f-backup-chain')) $('f-backup-chain').onclick = () => {
      const chain = state.tenants.find((t) => t.chainId === tenant.chainId) || {};
      exportVenueBackup({ chainId: tenant.chainId, fileKey: chain.chainSlug || chain.chainName, label: chain.chainName || 'сеть' });
    };
    const renameBtn = $('f-tenant-rename');
    if (renameBtn) renameBtn.onclick = async () => {
      const next = ((await uiPrompt('Новое название заведения', tenant.name || '')) || '').trim();
      if (!next || next === tenant.name) return;
      if (next.length > 80) { alert('Слишком длинное название — не больше 80 символов'); return; }
      try {
        await updateDoc(doc(state.db, 'tenants', tenantId), { name: next, updatedAt: Timestamp.now() });
        tenant.name = next;
        draw();
      } catch (e) {
        alert('Не удалось переименовать: ' + (e?.message || e));
      }
    };
    document.querySelectorAll('.f-chain-location-switch').forEach((el) => {
      el.onclick = () => { state.activeTenantId = el.dataset.id; route(); };
    });
    if ($('f-add-chain-location')) $('f-add-chain-location').onclick = () => addChainLocation(tenant.chainId);
    if ($('f-nav-add-location')) $('f-nav-add-location').onclick = () => addChainLocation(tenant.chainId);
    document.querySelectorAll('.f-broadcast-dismiss').forEach((el) => {
      el.onclick = () => {
        dismissBroadcast(el.dataset.id);
        draw();
      };
    });
    if (activeTab === 'ai') {
      const aiRoot = () => (tenant.chainId ? ['chains', tenant.chainId] : ['tenants', tenantId]);
      const ensureDraft = () => { if (!aiDraft) aiDraft = JSON.parse(JSON.stringify(aiState())); return aiDraft; };
      const aiMsg = (text, ok = true) => {
        const el = $('f-ai-msg');
        if (el) { el.textContent = text; el.style.color = ok ? 'var(--success,#22C55E)' : 'var(--danger)'; }
      };
      const keyAt = (el) => ensureDraft().keys[Number(el.dataset.i)];
      document.querySelectorAll('.f-ai-k').forEach((el) => {
        el.oninput = el.onchange = () => { const k = keyAt(el); if (k) k[el.dataset.field] = el.value.trim(); };
      });
      if ($('f-ai-enabled')) $('f-ai-enabled').onchange = (e) => { ensureDraft().enabled = e.target.checked; };
      document.querySelectorAll('.f-ai-k-on').forEach((el) => {
        el.onchange = () => { const k = keyAt(el); if (k) { k.enabled = el.checked; draw(); } };
      });
      document.querySelectorAll('.f-ai-k-move').forEach((el) => {
        el.onclick = () => {
          const list = ensureDraft().keys;
          const i = Number(el.dataset.i);
          const [k] = list.splice(i, 1);
          list.unshift(k);
          draw();
        };
      });
      document.querySelectorAll('.f-ai-k-del').forEach((el) => {
        el.onclick = async () => {
          const d = ensureDraft();
          const k = d.keys[Number(el.dataset.i)];
          if (!k || (k.hasKey && !(await uiConfirm(`Удалить ключ ${Number(el.dataset.i) + 1}? Он перестанет работать после сохранения.`)))) return;
          d.keys.splice(Number(el.dataset.i), 1);
          if (!k.id.startsWith('v-')) d.removed.push(k.id);
          draw();
        };
      });
      if ($('f-ai-k-add')) $('f-ai-k-add').onclick = () => {
        const d = ensureDraft();
        if (d.keys.length >= AI_EXTRA_MAX + 1) return;
        const id = `k${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
        // Первый ключ — сразу включаем ИИ: иначе «сохранил, а не работает».
        if (!d.keys.length) d.enabled = true;
        d.keys.push({ id, vendor: 'custom', savedKey: '', apiKey: '', baseUrl: '', model: '', analyticsModel: '', format: '', enabled: true, hasKey: false });
        draw();
        const input = document.getElementById(`f-ai-k-${id}`);
        if (input) { input.scrollIntoView({ block: 'center', behavior: 'smooth' }); input.focus({ preventScroll: true }); }
      };

      // Проверка ключа на сервере: провайдер, модели, пробный ответ.
      const probe = async (k, n) => {
        const { data: r } = await callSaasGateway('aiKeyProbe', { tenantId, apiKey: k.apiKey || k.savedKey, baseUrl: k.baseUrl || '' });
        if (!r?.ok) throw new Error(`Ключ ${n}: ${r?.reason || 'не подключился'}`);
        Object.assign(k, {
          vendor: r.vendor, format: r.format || '', model: r.light || '', analyticsModel: r.heavy || r.light || '',
          // Адрес храним только у своего шлюза — у известных берётся свой.
          baseUrl: r.vendor === 'custom' ? r.baseUrl : (k.baseUrl ? r.baseUrl : ''),
        });
        return r;
      };

      const saveAi = async () => {
        const d = ensureDraft();
        const keys = d.keys.filter((k) => k.apiKey || k.savedKey || k.hasKey);
        if (d.enabled && !keys.length) throw new Error('Вставьте API-ключ — без него ИИ не заработает');
        // Каждый ключ — через сервер, и сохранённые тоже: провайдер и модели
        // всегда по самому ключу (старые настройки могли записать его не тому
        // провайдеру или с устаревшими моделями).
        const vendorBefore = new Map(keys.map((k) => [k, k.vendor]));
        for (let i = 0; i < keys.length; i++) {
          const k = keys[i];
          if (!k.apiKey && !k.savedKey) throw new Error(`Ключ ${i + 1}: вставьте его ещё раз — сохранённый ключ не прочитался`);
          aiMsg(`Подключаю ключ ${i + 1}…`);
          await probe(k, i + 1);
        }
        // Tooken Club — основной по умолчанию: только что вставленный ключ
        // Tooken встаёт первым, остальные — запасными. Порядок, выбранный
        // потом кнопкой «Сделать основным», не трогаем (ключ уже не новый).
        const tk = keys.findIndex((k) => (k.apiKey || vendorBefore.get(k) !== 'tooken') && k.vendor === 'tooken' && k.enabled !== false);
        if (tk > 0) {
          const [k] = keys.splice(tk, 1);
          keys.unshift(k);
          d.keys.splice(d.keys.indexOf(k), 1);
          d.keys.unshift(k);
        }
        const main = keys.find((k) => k.enabled) || keys[0];
        const rest = keys.filter((k) => k !== main);
        // Основной — в слоте провайдера: свои у Tooken, DarkAPI и Gemini, остальные — как «свой шлюз».
        const mainSlot = main && AI_VENDORS.some((v) => v.id === main.vendor && v.id !== 'custom') ? main.vendor : 'custom';
        const secVendors = {};
        const pubVendors = {};
        AI_VENDORS.forEach((v) => {
          const on = main && v.id === mainSlot;
          const base = on ? (main.baseUrl || (mainSlot === 'custom' ? aiExtraVendor(main.vendor).baseUrl : '')) : '';
          secVendors[v.id] = { baseUrl: base, apiKey: on ? (main.apiKey || main.savedKey) : '' };
          pubVendors[v.id] = {
            format: on && mainSlot === 'custom' ? (main.format || (aiExtraVendor(main.vendor).anthropic ? 'anthropic' : 'openai')) : '',
            model: on ? main.model : '', analyticsModel: on ? main.analyticsModel : '', hasKey: !!on,
          };
        });
        const extras = rest.map((k) => ({ ...k, id: k.id.startsWith('v-') ? `k${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}` : k.id }));
        const secExtras = {};
        extras.forEach((k) => { secExtras[k.id] = { baseUrl: k.baseUrl || '', apiKey: k.apiKey || k.savedKey }; });
        (d.removed || []).forEach((id) => { if (!secExtras[id]) secExtras[id] = deleteField(); });
        // Прежние дополнительные, ставшие основным, — из списка дополнительных убираем.
        if (main && !main.id.startsWith('v-') && !secExtras[main.id]) secExtras[main.id] = deleteField();
        const pubExtras = extras.map((k) => ({
          id: k.id, vendor: AI_EXTRA_VENDORS.some((v) => v.id === k.vendor) ? k.vendor : 'custom',
          format: k.vendor === 'custom' ? (k.format || '') : '', model: k.model || '',
          analyticsModel: k.analyticsModel || '', enabled: k.enabled !== false, hasKey: true,
        }));
        // Сначала ключи (только персонал), потом публичная часть без ключей.
        await setDoc(doc(state.db, ...aiRoot(), 'meta', 'aiSecrets'), { vendors: secVendors, extraKeys: secExtras }, { merge: true });
        const del = deleteField();
        await setDoc(doc(state.db, ...aiRoot(), 'meta', 'aiSettings'), {
          enabled: d.enabled, vendor: mainSlot, fallbackVendor: '', vendors: pubVendors,
          extraKeys: pubExtras, updatedAt: Timestamp.fromDate(new Date()),
          apiKey: del, baseUrl: del, provider: del, model: del, analyticsModel: del, vendorKeys: del,
        }, { merge: true });
        aiDraft = null;
        document.querySelectorAll('.f-ai-k[data-field="apiKey"]').forEach((el) => { el.value = ''; });
      };

      // Проверка всех сохранённых ключей настоящим запросом через сервер (как ходит касса).
      const testAll = async () => {
        const st = aiState();
        if (!st.enabled) return { head: 'ИИ выключен — включите «ИИ-помощники включены» вверху и нажмите «Сохранить»', ok: false, lines: [] };
        const slots = [];
        st.keys.forEach((k, i) => {
          if (!k.hasKey || !k.enabled) return;
          const anthropic = k.format === 'anthropic' || !!aiExtraVendor(k.vendor).anthropic;
          slots.push({ slot: i === 0 ? 'primary' : (k.id.startsWith('v-') ? (k.id === `v-${aiPub?.fallbackVendor}` ? 'fallback' : 'primary') : `extra:${k.id}`),
            label: `Ключ ${i + 1} · ${aiExtraVendor(k.vendor).title}`, anthropic });
        });
        const idToken = await state.auth.currentUser?.getIdToken();
        const check = async (s) => {
          try {
            const res = await netFetch(`${SAAS_GATEWAY_URL}/aiProxy`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', ...(idToken ? { Authorization: `Bearer ${idToken}` } : {}) },
              body: JSON.stringify({
                tenantId, slot: s.slot, format: s.anthropic ? 'anthropic' : 'openai',
                path: s.anthropic ? 'v1/messages' : 'chat/completions',
                body: { messages: [{ role: 'user', content: 'Ответь одним словом: OK' }], max_tokens: 256 },
              }),
            });
            const json = await res.json().catch(() => null);
            if (!res.ok) {
              const err = json?.error;
              throw new Error(typeof err === 'string' ? err : (err?.message || `провайдер ответил ${res.status}`));
            }
            return { ok: true, line: `✓ ${s.label} — отвечает` };
          } catch (e) {
            return { ok: false, line: `✕ ${s.label} — ${e?.message || e}` };
          }
        };
        const results = await Promise.all(slots.map(check));
        const okCount = results.filter((r) => r.ok).length;
        const head = !results.length ? 'Нет включённых ключей'
          : okCount === results.length ? 'ИИ работает: касса и приложение гостя будут отвечать'
            : (okCount ? `Работают ${okCount} из ${results.length} — ИИ ответит через рабочие` : 'Ни один ключ не ответил');
        return { head, ok: !!results.length && okCount === results.length, lines: results.map((r) => r.line) };
      };

      // Ключ Tooken, записанный старыми настройками как другой провайдер
      // (касса ходила бы с ним не туда), — исправляем сами при открытии.
      const mislabeled = canManage && !aiDraft && aiState().keys.some((k) => /^tc_(live|test)_/.test(k.savedKey || '') && k.vendor !== 'tooken');
      if (mislabeled && !aiAutoFixTried) {
        aiAutoFixTried = true;
        aiMsg('Сохранённый ключ — от Tooken Club, а записан как другой провайдер. Исправляю…');
        saveAi().then(() => {
          draw();
          aiMsg('Исправлено: ключ Tooken Club — основной.', true);
        }).catch((e) => aiMsg(`Не удалось исправить: ${e?.message || e}. Нажмите «Сохранить».`, false));
      }
      if ($('f-ai-save')) $('f-ai-save').onclick = async () => {
        const btn = $('f-ai-save');
        btn.disabled = true;
        try {
          await saveAi();
          draw();
          aiMsg('Сохранено. Проверяю связь…');
          const r = await testAll();
          aiMsg(`Сохранено. ${r.head}${r.lines.length ? `\n${r.lines.join('\n')}` : ''}`, r.ok);
        } catch (e) {
          aiMsg(`Не сохранено: ${e?.message || e}`, false);
        } finally {
          if ($('f-ai-save')) $('f-ai-save').disabled = false;
        }
      };
      if ($('f-ai-test')) $('f-ai-test').onclick = async () => {
        const btn = $('f-ai-test');
        btn.disabled = true;
        aiMsg('Проверяю…');
        try {
          if (aiDraft) await saveAi();
          const r = await testAll();
          aiMsg(`${r.head}${r.lines.length ? `\n${r.lines.join('\n')}` : ''}`, r.ok);
        } catch (e) {
          aiMsg(`${e?.message || e}`, false);
        } finally {
          if ($('f-ai-test')) $('f-ai-test').disabled = false;
        }
      };
    }

    document.querySelectorAll('.f-ticket-open').forEach((el) => {
      el.onclick = () => selectTicket(el.dataset.id);
    });
    if ($('f-ticket-back')) $('f-ticket-back').onclick = () => selectTicket(null);
    if (activeTab === 'support') {
      bindAttachments(body);
      bindAttachPicker({ button: $('f-ticket-attach'), input: $('f-ticket-files'), pasteInto: $('f-ticket-message'), list: ticketDraftFiles, redraw: draw });
      bindAttachPicker({ button: $('f-reply-attach'), input: $('f-reply-files'), pasteInto: $('f-ticket-reply'), list: replyDraftFiles, redraw: draw });
      document.querySelectorAll('.f-new-rm, .f-reply-rm').forEach((el) => {
        el.onclick = () => {
          const list = el.classList.contains('f-new-rm') ? ticketDraftFiles : replyDraftFiles;
          const [gone] = list.splice(Number(el.dataset.i), 1);
          if (gone && gone.preview) URL.revokeObjectURL(gone.preview);
          draw();
        };
      });
    }
    if ($('f-ticket-create')) {
      $('f-ticket-create').onclick = async () => {
        const subjectEl = $('f-ticket-subject');
        const messageEl = $('f-ticket-message');
        const subject = subjectEl.value.trim();
        const text = messageEl.value.trim();
        if (!subject || (!text && !ticketDraftFiles.length)) {
          toast('Заполните тему и сообщение');
          return;
        }
        if (!$('f-ticket-consent').checked) {
          toast('Отметьте согласие на обработку данных обращения — без него поддержка не сможет ответить');
          return;
        }
        rememberSupportConsent();
        const btn = $('f-ticket-create');
        btn.disabled = true;
        try {
          // Через сервер в РФ: тема и текст обезличиваются до записи в базу
          // (согласие по ч. 1 ст. 9 152-ФЗ — с редакцией текста).
          const withFiles = ticketDraftFiles.length > 0;
          const created = await callSaasGateway('supportSend', {
            tenantId, subject, consent: true, consentEdition: LEGAL_EDITION, ...(withFiles ? {} : { text }),
          });
          const ticketId = created.data.ticketId;
          let masked = created.data.masked;
          let uploadError = '';
          if (withFiles) {
            btn.textContent = 'Загружаю файлы…';
            const attachments = await uploadSupportFiles(ticketId, ticketDraftFiles).catch((e) => { uploadError = e?.message || String(e); return []; });
            if (text || attachments.length) {
              const sent = await callSaasGateway('supportSend', { ticketId, text, attachments });
              masked = masked || sent.data.masked;
            }
          }
          if (!uploadError) dropPreviews(ticketDraftFiles);
          ticketDraftFiles.splice(0);
          if ($('f-ticket-subject')) $('f-ticket-subject').value = '';
          if ($('f-ticket-message')) $('f-ticket-message').value = '';
          toast(uploadError ? `Обращение создано, но файл не загрузился: ${uploadError}`
            : masked ? 'Обращение создано. Личные данные в тексте скрыты — они не нужны поддержке' : 'Обращение создано');
          await loadSupportTickets();
          selectTicket(ticketId);
        } catch (e) {
          toast(`Не удалось создать обращение: ${e?.message || e}`);
        } finally {
          btn.disabled = false;
          btn.textContent = 'Создать обращение';
        }
      };
    }
    if ($('f-ticket-reply-send')) {
      $('f-ticket-reply-send').onclick = async () => {
        const replyEl = $('f-ticket-reply');
        const text = replyEl.value.trim();
        if ((!text && !replyDraftFiles.length) || !selectedTicket || replySending) return;
        const ticket = selectedTicket;
        // Форму очищаем сразу — видно, что сообщение ушло; при ошибке вернём.
        const files = replyDraftFiles.splice(0);
        replySending = files.length ? 'Загружаю файлы…' : 'Отправляю…';
        replyEl.value = '';
        draw();
        try {
          const attachments = files.length ? await uploadSupportFiles(ticket.id, files) : [];
          // Через сервер в РФ: текст обезличивается до записи в базу.
          const sent = await callSaasGateway('supportSend', { ticketId: ticket.id, text, attachments });
          if (sent.data.masked) toast('Личные данные в тексте скрыты — они не нужны поддержке');
          // Ответ ассистента обычно приходит за 5–30 с — проверяем чаще.
          ticketPollFastUntil = Date.now() + 3 * 60 * 1000;
          ticketSeenAt = 0;
          ticketPoll();
          dropPreviews(files);
        } catch (e) {
          replyDraftFiles.unshift(...files);
          const el = $('f-ticket-reply');
          if (el && !el.value.trim()) el.value = text;
          toast(`Не удалось отправить: ${e?.message || e}`);
        } finally {
          replySending = '';
          draw();
        }
      };
    }
    if ($('f-ticket-toggle-status')) {
      $('f-ticket-toggle-status').onclick = async () => {
        if (!selectedTicket) return;
        try {
          await callSaasGateway('supportTicketStatus', { ticketId: selectedTicket.id, status: selectedTicket.status === 'closed' ? 'open' : 'closed' });
          await loadSupportTickets();
          ticketSeenAt = 0;
          ticketPoll(0);
        } catch (e) {
          toast(`Не удалось изменить статус: ${e?.message || e}`);
        }
      };
    }

    // На широком экране панель видна всегда, а кнопка и подложка скрыты
    // стилями — обработчики там просто не срабатывают.
    const navDrawer = $('nav-drawer');
    const navBackdrop = $('nav-backdrop');
    const closeNav = () => { navDrawer?.classList.remove('open'); navBackdrop?.classList.remove('open'); };
    if ($('f-nav-open')) $('f-nav-open').onclick = () => { navDrawer?.classList.add('open'); navBackdrop?.classList.add('open'); };
    if (navBackdrop) navBackdrop.onclick = closeNav;
    document.querySelectorAll('.f-dash-tab').forEach((el) => { el.addEventListener('click', closeNav); });
    if ($('f-nav-signout')) $('f-nav-signout').onclick = () => signOut(state.auth);
    if ($('f-nav-tenant-pick')) {
      $('f-nav-tenant-pick').onchange = (e) => {
        state.activeTenantId = e.target.value;
        route();
      };
    }
    if ($('f-profile-signout')) $('f-profile-signout').onclick = () => signOut(state.auth);
    if ($('f-profile-copy-id')) $('f-profile-copy-id').onclick = () => copyToClipboard(tenantId);
    if ($('f-pass-change')) {
      $('f-pass-generate').onclick = async () => {
        const btn = $('f-pass-generate');
        const msgEl = $('f-pass-generate-msg');
        msgEl.textContent = '';
        btn.disabled = true;
        try {
          await issueNewPassword(state.auth.currentUser);
        } catch (e) {
          msgEl.textContent = e?.code === 'auth/requires-recent-login'
            ? 'Для безопасности войдите заново по ссылке из письма (выйти → ввести почту на главной) и нажмите ещё раз — в течение 5 минут после входа.'
            : authErrorMessage(e);
        } finally {
          btn.disabled = false;
        }
      };
      $('f-pass-change').onclick = async () => {
        const currentEl = $('f-pass-current');
        const newEl = $('f-pass-new');
        const msgEl = $('f-pass-change-msg');
        msgEl.style.color = 'var(--danger)';
        msgEl.textContent = '';
        if (!currentEl.value || !newEl.value) {
          msgEl.textContent = 'Заполните оба поля';
          return;
        }
        if (newEl.value.length < 8) {
          msgEl.textContent = 'Новый пароль — минимум 8 символов';
          return;
        }
        const btn = $('f-pass-change');
        btn.disabled = true;
        try {
          // Сначала подтверждаем текущий пароль: открытая вкладка ещё не
          // значит, что за компьютером владелец.
          await reauthenticateWithCredential(
            state.auth.currentUser,
            EmailAuthProvider.credential(state.auth.currentUser.email, currentEl.value)
          );
          await updatePassword(state.auth.currentUser, newEl.value);
          // Пока ждали ответа, экран мог перерисоваться — берём поля заново.
          if ($('f-pass-current')) $('f-pass-current').value = '';
          if ($('f-pass-new')) $('f-pass-new').value = '';
          msgEl.style.color = 'var(--primary)';
          msgEl.textContent = 'Пароль изменён';
        } catch (e) {
          msgEl.textContent = e?.code === 'auth/wrong-password' || e?.code === 'auth/invalid-credential'
            ? 'Текущий пароль неверен'
            : authErrorMessage(e);
        } finally {
          btn.disabled = false;
        }
      };
    }

    document.querySelectorAll('.faq-item').forEach((el) => {
      el.querySelector('.faq-question')?.addEventListener('click', () => {
        el.classList.toggle('open');
      });
    });
    if ($('f-hookah-mode')) {
      $('f-hookah-mode').onchange = async (e) => {
        const on = e.target.checked;
        const msg = $('f-hookah-mode-msg');
        e.target.disabled = true;
        try {
          await setDoc(doc(state.db, 'tenants', tenantId, 'meta', 'venueProfile'), { hookahEnabled: on }, { merge: true });
          toast(on ? 'Кальяны включены — кнопки появятся у гостей' : 'Кальяны выключены — кальянных кнопок у гостей нет');
        } catch (err) {
          e.target.checked = !on;
          if (msg) { msg.style.color = 'var(--danger)'; msg.textContent = `Не удалось сохранить: ${err?.message || err}`; }
        } finally {
          e.target.disabled = false;
        }
      };
    }
    if ($('f-delivery-mode')) {
      $('f-delivery-mode').onchange = async (e) => {
        const on = e.target.checked;
        e.target.disabled = true;
        try {
          await setDoc(doc(state.db, 'tenants', tenantId, 'meta', 'venueProfile'), { deliveryEnabled: on }, { merge: true });
          toast(on ? 'С собой и доставка включены на кассах' : 'С собой и доставка выключены');
        } catch (err) {
          e.target.checked = !on;
          toast(`Не удалось сохранить: ${err?.message || err}`);
        } finally {
          e.target.disabled = false;
        }
      };
    }
    if ($('f-save-settings')) {
      $('f-save-settings').onclick = async () => {
        const btn = $('f-save-settings');
        btn.disabled = true;
        try {
          await setDoc(doc(state.db, 'tenants', tenantId, 'settings', 'general'), {
            timezone: $('f-timezone').value,
          }, { merge: true });
          toast('Настройки сохранены');
        } catch (e) {
          toast(`Не удалось сохранить: ${e?.message || e}`);
        } finally {
          btn.disabled = false;
        }
      };
    }

    if ($('f-copy-code')) $('f-copy-code').onclick = () => copyToClipboard(invite?.code || '');
    if ($('f-rotate-code')) $('f-rotate-code').onclick = () => rotateInviteCode(tenantId);
    document.querySelectorAll('[data-device-remove]').forEach((btn) => {
      btn.onclick = async () => {
        if (!(await uiConfirm(`Удалить «${btn.dataset.name}»? Касса на этом устройстве перестанет работать, место по тарифу освободится. Вернуть его можно кнопкой «Восстановить» в течение ${DEVICE_RESTORE_DAYS} дней.`))) return;
        btn.disabled = true;
        try {
          await callSaasGateway('removeDevice', { tenantId, uid: btn.dataset.deviceRemove });
          toast('Устройство удалено');
        } catch (e) {
          toast(e?.message || String(e));
          btn.disabled = false;
        }
      };
    });
    const purgeDevices = async (btn, body, question, done) => {
      if (!(await uiConfirm(question))) return;
      btn.disabled = true;
      try {
        const r = await callSaasGateway('purgeDevice', { tenantId, ...body });
        toast(done(r?.data?.purged || 0));
      } catch (e) {
        toast(e?.message || String(e));
        btn.disabled = false;
      }
    };
    document.querySelectorAll('[data-device-purge]').forEach((btn) => {
      btn.onclick = () => purgeDevices(btn, { uid: btn.dataset.devicePurge },
        `Удалить «${btn.dataset.name}» навсегда? Восстановить его будет нельзя — только подключить заново кодом приглашения.`,
        () => 'Устройство удалено навсегда');
    });
    if ($('f-device-purge-all')) {
      const btn = $('f-device-purge-all');
      btn.onclick = () => purgeDevices(btn, { all: true },
        'Удалить навсегда все удалённые устройства? Восстановить их будет нельзя.',
        (n) => `Удалено навсегда: ${n}`);
    }
    document.querySelectorAll('[data-device-restore]').forEach((btn) => {
      btn.onclick = async () => {
        btn.disabled = true;
        try {
          await callSaasGateway('restoreDevice', { tenantId, uid: btn.dataset.deviceRestore });
          toast(`«${btn.dataset.name}» восстановлено — касса на нём снова работает`);
        } catch (e) {
          toast(e?.message || String(e));
          btn.disabled = false;
        }
      };
    });
    document.querySelectorAll('[data-device-rename]').forEach((btn) => {
      btn.onclick = async () => {
        const name = (await uiPrompt('Как назвать устройство? Например: «Планшет на кухне», «Касса на баре», «Телефон Ани»', btn.dataset.name || ''));
        if (name === null) return;
        try {
          await updateDoc(doc(state.db, 'tenants', tenantId, 'devices', btn.dataset.deviceRename), { deviceName: name.trim().slice(0, 40) });
          toast('Название сохранено');
        } catch (e) {
          toast(`Не удалось сохранить: ${e?.message || e}`);
        }
      };
    });
    document.querySelectorAll('[data-device-toggle]').forEach((btn) => {
      btn.onclick = async () => {
        const enable = btn.dataset.enable === '1';
        if (!enable && !(await uiConfirm('Отключить кассу на этом устройстве? Она перестанет работать, пока вы не включите её снова.'))) return;
        btn.disabled = true;
        try {
          await callSaasGateway(enable ? 'enableDevice' : 'disableDevice', { tenantId, uid: btn.dataset.deviceToggle });
          toast(enable ? 'Касса включена' : 'Касса отключена');
        } catch (e) {
          toast(e?.message || String(e));
          btn.disabled = false;
        }
      };
    });
    // Размытие — от взгляда через плечо, не более: в DOM код открытым текстом.
    const inviteCodeEl = $('f-invite-code');
    if (inviteCodeEl) {
      inviteCodeEl.onclick = () => {
        const revealed = inviteCodeEl.style.filter === 'none';
        inviteCodeEl.style.filter = revealed ? 'blur(7px)' : 'none';
        inviteCodeEl.title = revealed ? 'Нажмите, чтобы показать' : 'Нажмите, чтобы скрыть';
        const hint = $('f-invite-code-hint');
        if (hint) hint.textContent = revealed
          ? 'Код скрыт — нажмите на него, чтобы показать'
          : 'Код виден — нажмите на него, чтобы снова скрыть';
      };
    }

    if ($('f-vref')) loadVenueReferral(tenantId);
    if ($('f-toggle-autorenew')) {
      $('f-toggle-autorenew').onclick = () => toggleAutorenew(tenantId, !subscription?.cancelAtPeriodEnd, tenant?.chainId || null);
    }

    updateBrandPreview();
    if (canManage) {
      BRANDING_COLOR_FIELD_IDS.forEach((id) => {
        $(id)?.addEventListener('input', () => {
          $(`${id}-hex`).textContent = $(id).value;
          updateBrandPreview();
        });
      });
      $('f-brand-name')?.addEventListener('input', updateBrandPreview);
      document.querySelectorAll('.palette-swatch').forEach((el) => {
        el.onclick = () => {
          const palette = PREMIUM_PALETTES.find((p) => p.id === el.dataset.palette);
          if (!palette) return;
          document.querySelectorAll('.palette-swatch').forEach((s) => s.classList.toggle('selected', s === el));
          applyPaletteToColorInputs(palette);
        };
      });
      if ($('f-logo-file')) {
        $('f-logo-file').onchange = async (e) => {
          const file = e.target.files?.[0];
          if (!file) return;
          const errEl = $('f-logo-error');
          const progressWrap = $('f-logo-progress-wrap');
          const progressBar = $('f-logo-progress-bar');
          const progressText = $('f-logo-progress-text');
          errEl.textContent = '';
          if (file.size > 5 * 1024 * 1024) {
            errEl.textContent = 'Файл больше 5 МБ — выберите изображение поменьше';
            return;
          }
          // Локальное превью сразу, серверный URL подменит его после загрузки.
          const localPreviewUrl = URL.createObjectURL(file);
          $('f-logo-preview').src = localPreviewUrl;
          logoUploading = true;
          if ($('f-save-branding')) $('f-save-branding').disabled = true;
          if (progressWrap) progressWrap.style.display = 'block';
          if (progressBar) progressBar.style.width = '0%';
          if (progressText) progressText.textContent = 'Подготовка…';
          const cancelBtn = $('f-logo-cancel');
          let stallTimer = null;
          try {
            const uploadFile = await resizeImageForUpload(file);
            let lastProgressAt = Date.now();
            const { xhr, promise } = uploadBrandingLogoToGateway(tenantId, uploadFile, (pct) => {
              lastProgressAt = Date.now();
              if (progressBar) progressBar.style.width = `${pct}%`;
              if (progressText) progressText.textContent = `Загружается… ${pct}%`;
            });
            if (cancelBtn) cancelBtn.onclick = () => xhr.abort();
            // 20 секунд без прогресса — соединение, скорее всего, оборвалось,
            // а XHR сам не отменится и оставит «Сохранить» заблокированной.
            stallTimer = setInterval(() => {
              if (Date.now() - lastProgressAt > 20000) xhr.abort();
            }, 5000);
            const relPath = await promise;
            pendingLogoUrl = `${new URL(SAAS_GATEWAY_URL).origin}${relPath}?v=${Date.now()}`;
            if ($('f-logo-preview')) $('f-logo-preview').src = pendingLogoUrl;
          } catch (err) {
            const canceled = err?.code === 'upload/canceled';
            errEl.textContent = canceled
              ? 'Загрузка прервана — слишком медленное или нестабильное соединение. Проверьте интернет и попробуйте снова.'
              : `Не удалось загрузить: ${err?.message || err}`;
            if (!canceled) toast(`Логотип не загружен: ${err?.message || err}`);
          } finally {
            if (stallTimer) clearInterval(stallTimer);
            if (cancelBtn) cancelBtn.onclick = null;
            URL.revokeObjectURL(localPreviewUrl);
            logoUploading = false;
            if (progressWrap) progressWrap.style.display = 'none';
            if ($('f-save-branding')) $('f-save-branding').disabled = false;
          }
        };
      }
      if ($('f-save-branding')) {
        $('f-save-branding').onclick = async () => {
          const errEl = $('f-branding-error');
          errEl.textContent = '';
          if (logoUploading) {
            errEl.textContent = 'Подождите, логотип ещё загружается…';
            return;
          }
          const btn = $('f-save-branding');
          btn.disabled = true;
          try {
            await writeBrandingConfig(tenantId, {
              appName: $('f-brand-name').value.trim() || tenant.name,
              primaryColor: $('f-color-primary').value,
              secondaryColor: $('f-color-secondary').value,
              buttonColor: $('f-color-button').value,
              backgroundColor: $('f-color-bg').value,
              textColor: $('f-color-text').value,
              ...(pendingLogoUrl ? { logoUrl: pendingLogoUrl } : {}),
            }, tenant.chainId);
            pendingLogoUrl = null;
            toast('Брендинг сохранён');
          } catch (e) {
            errEl.textContent = `Не удалось сохранить: ${e?.message || e}`;
          } finally {
            btn.disabled = false;
          }
        };
      }
    }

    document.querySelectorAll('.f-member-role').forEach((el) => {
      el.onchange = () => changeMemberRole(tenantId, el.dataset.uid, el.value);
    });
    document.querySelectorAll('.f-member-toggle').forEach((el) => {
      el.onclick = () => toggleMemberStatus(tenantId, el.dataset.uid, el.dataset.active === '1', tenant.chainId);
    });
    document.querySelectorAll('.f-member-delete').forEach((el) => {
      el.onclick = () => deleteMember(tenantId, el.dataset.uid, el.dataset.device === '1', el.dataset.label, tenant.chainId);
    });
    if ($('f-invite-submit')) {
      $('f-invite-submit').onclick = async () => {
        const email = $('f-invite-email').value.trim();
        const inviteRole = $('f-invite-role').value;
        const errEl = $('f-invite-error');
        errEl.textContent = '';
        if (!email) { errEl.textContent = 'Введите email'; return; }
        $('f-invite-submit').disabled = true;
        try {
          await callSaasGateway('inviteTenantMember', { tenantId, email, role: inviteRole });
          $('f-invite-email').value = '';
          toast('Приглашение добавлено');
        } catch (e) {
          errEl.textContent = e?.message || 'Не удалось пригласить';
        } finally {
          $('f-invite-submit').disabled = false;
        }
      };
    }

    document.querySelectorAll('.f-emp-edit').forEach((el) => {
      el.onclick = () => {
        const emp = (employees || []).find((x) => x.id === el.dataset.id);
        if (!emp) return;
        editingEmployeeId = emp.id;
        // Заполняем текущие поля — draw() перенесёт значения в новую разметку.
        if ($('f-emp-name')) $('f-emp-name').value = empName(emp);
        if ($('f-emp-role')) $('f-emp-role').value = emp.role || 'employee';
        // PIN хранится хэшем: пустое поле при правке — оставить прежний.
        if ($('f-emp-pin')) $('f-emp-pin').value = '';
        if ($('f-emp-position')) $('f-emp-position').value = emp.position || 'universal';
        draw();
      };
    });
    if ($('f-emp-cancel')) {
      $('f-emp-cancel').onclick = () => {
        editingEmployeeId = null;
        if ($('f-emp-name')) $('f-emp-name').value = '';
        if ($('f-emp-role')) $('f-emp-role').value = 'employee';
        if ($('f-emp-pin')) $('f-emp-pin').value = '';
        if ($('f-emp-position')) $('f-emp-position').value = 'universal';
        draw();
      };
    }
    document.querySelectorAll('.f-emp-delete').forEach((el) => {
      el.onclick = async () => {
        if (!(await uiConfirm(`Удалить сотрудника «${el.dataset.name}»? Он больше не сможет войти по своему PIN-коду.`))) return;
        try {
          await deleteDoc(doc(state.db, 'tenants', tenantId, 'employees', el.dataset.id));
          if (editingEmployeeId === el.dataset.id) editingEmployeeId = null;
          toast('Сотрудник удалён');
        } catch (e) {
          toast(`Не удалось удалить: ${e?.message || e}`);
        }
      };
    });
    if ($('f-emp-submit')) {
      $('f-emp-submit').onclick = async () => {
        const errEl = $('f-emp-error');
        errEl.textContent = '';
        const name = $('f-emp-name').value.trim();
        const role = $('f-emp-role').value === 'admin' ? 'admin' : 'employee';
        const pin = $('f-emp-pin').value.trim();
        const position = $('f-emp-position') ? $('f-emp-position').value : 'universal';
        // Длина PIN — как в AppConstants.pinLengthForRole, иначе касса его
        // не примет.
        const requiredLen = role === 'admin' ? 6 : 4;
        if (!name) { errEl.textContent = 'Введите имя'; return; }
        const editing = editingEmployeeId ? (employees || []).find((e) => e.id === editingEmployeeId) : null;
        // При правке без смены роли пустой PIN — оставить прежний.
        const keepPin = !pin && editing && (editing.role || 'employee') === role && (editing.pinHash || editing.pinCode);
        if (!keepPin && (!/^\d+$/.test(pin) || pin.length !== requiredLen)) {
          errEl.textContent = `PIN-код должен состоять ровно из ${requiredLen} цифр`;
          return;
        }
        $('f-emp-submit').disabled = true;
        try {
          const pinHash = pin ? await hashEmployeePin(pin, tenantId) : '';
          if (pin && (employees || []).some((e) => e.id !== editingEmployeeId && (e.pinHash === pinHash || e.pinCode === pin))) {
            errEl.textContent = 'Этот PIN-код уже занят другим сотрудником';
            return;
          }
          // Режим rf: имя — только в справочник в РФ и до записи в Firestore
          // (не записалось — сотрудника не сохраняем); в документе — id.
          const rf = rfMode();
          if (editingEmployeeId) {
            if (rf) {
              await piiCall({ tenantId, kind: 'pii_put', items: [{ k: 'staff', id: editingEmployeeId, fields: { name } }] });
              staffNames.set(editingEmployeeId, name);
            }
            const upd = { name: rf ? deleteField() : name, role, position };
            if (pinHash) Object.assign(upd, { pinHash, pinCode: deleteField() });
            await updateDoc(doc(state.db, 'tenants', tenantId, 'employees', editingEmployeeId), upd);
            toast('Сотрудник обновлён');
          } else {
            const ref = doc(collection(state.db, 'tenants', tenantId, 'employees'));
            if (rf) {
              await piiCall({ tenantId, kind: 'pii_put', items: [{ k: 'staff', id: ref.id, fields: { name } }] });
              staffNames.set(ref.id, name);
            }
            // Остальные поля — дефолты Employee() из lib/models/employee.dart.
            await setDoc(ref, {
              ...(rf ? {} : { name }), role, pinHash, position,
              hourlyRateEnabled: false, hourlyRate: 0,
              overtimeEnabled: false, overtimeThresholdHours: 8, overtimeMultiplier: 1.5,
              salesPercentEnabled: false, salesPercentRate: 0,
            });
            toast('Сотрудник добавлен — сообщите ему имя и PIN для входа в кассу');
          }
          editingEmployeeId = null;
          $('f-emp-name').value = '';
          $('f-emp-role').value = 'employee';
          $('f-emp-pin').value = '';
          if ($('f-emp-position')) $('f-emp-position').value = 'universal';
          draw();
        } catch (e) {
          errEl.textContent = `Не удалось сохранить: ${e?.message || e}`;
        } finally {
          if ($('f-emp-submit')) $('f-emp-submit').disabled = false;
        }
      };
    }
    document.querySelectorAll('.f-plan-checkout').forEach((el) => {
      el.onclick = () => {
        const periodSelect = document.querySelector(`.f-plan-period[data-plan="${el.dataset.plan}"]`);
        const period = periodSelect?.value || 'monthly';
        if (payerDraft.mode === 'business') {
          startBankInvoice(tenantId, el.dataset.plan, period, tenant?.chainId || null, {
            type: payerDraft.type, name: payerDraft.name, inn: payerDraft.inn, kpp: payerDraft.type === 'org' ? payerDraft.kpp : '',
          }, el);
          return;
        }
        startCheckout(tenantId, el.dataset.plan, period, tenant?.chainId || null,
          $('f-autorenew-consent')?.checked === true);
      };
    });
    document.querySelectorAll('.f-plan-trial-switch').forEach((el) => {
      el.onclick = async () => {
        el.disabled = true;
        try {
          await callSaasGateway('changeTrialPlan', tenant?.chainId
            ? { chainId: tenant.chainId, planId: el.dataset.plan }
            : { tenantId, planId: el.dataset.plan });
          toast('Тариф изменён — пробный период продолжается');
        } catch (e) {
          toast(`Не удалось сменить тариф: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
    document.querySelectorAll('input[name="f-payer-mode"]').forEach((el) => {
      el.onchange = () => { payerDraft.mode = el.value; draw(); };
    });
    if ($('f-payer-type')) $('f-payer-type').onchange = (e) => { payerDraft.type = e.target.value; draw(); };
    [['f-payer-name', 'name'], ['f-payer-inn', 'inn'], ['f-payer-kpp', 'kpp']].forEach(([id, key]) => {
      if ($(id)) $(id).oninput = (e) => { payerDraft[key] = e.target.value; };
    });
    document.querySelectorAll('.f-bank-cancel').forEach((el) => {
      el.onclick = async () => {
        if (!(await uiConfirm('Отменить счёт? Если вы уже оплатили его, не отменяйте — напишите в поддержку.'))) return;
        el.disabled = true;
        try {
          await callSaasGateway('cancelBankInvoice', { id: el.dataset.id });
        } catch (e) {
          toast(`Не удалось отменить счёт: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
    document.querySelectorAll('.f-plan-switch').forEach((el) => {
      el.onclick = async () => {
        el.disabled = true;
        try {
          const q = await planSwitchPreview(tenantId, el.dataset.plan);
          if (!q) return;
          if (!q.canSwitch) {
            await uiDialog({ title: 'Сначала оплатите', text: 'Оплаченных дней почти не осталось — пересчитывать нечего. Выберите период и нажмите «Перейти и оплатить»: новый срок добавится к текущему.', cancel: '' });
            return;
          }
          const fewer = planShrinkNote(plans, subscription?.planId, el.dataset.plan);
          if (!(await uiDialog({
            title: `Перейти на «${el.dataset.name}»?`,
            text: `${planSwitchText(q)}${fewer ? `\n\n${fewer}` : ''}`,
            ok: 'Перейти',
          }))) return;
          const r = (await callSaasGateway('changePlan', { tenantId, planId: el.dataset.plan })).data;
          toast(`Готово: тариф «${el.dataset.name}»${r.endAt ? `, оплачено до ${fmtDayMs(r.endAt)}` : ''}`);
          route();
        } catch (e) {
          toast(`Не удалось сменить тариф: ${e?.message || e}`);
        } finally {
          el.disabled = false;
        }
      };
    });
    document.querySelectorAll('.f-convert-to-chain').forEach((el) => {
      el.onclick = () => convertTenantToChain(tenantId, tenant, el.dataset.plan);
    });
    document.querySelectorAll('.f-convert-to-single').forEach((el) => {
      el.onclick = async () => {
        const q = await planSwitchPreview(tenantId, el.dataset.plan);
        if (!q) return;
        if (!(await uiDialog({
          title: `Перейти на «${el.dataset.name}» для одного заведения?`,
          text: `${planSwitchText(q)}\n\nГости, бонусы и брендинг останутся в заведении. Добавить точки потом можно, снова перейдя на тариф сети.`,
          ok: 'Перейти',
        }))) return;
        el.disabled = true;
        try {
          await callSaasGateway('convertChainToSingle', { tenantId, planId: el.dataset.plan });
          const entry = state.tenants.find((t) => t.id === tenantId);
          if (entry) { entry.chainId = null; entry.chainName = ''; }
          toast(`Готово: заведение на тарифе «${el.dataset.name}»${q.newEndAt ? `, оплачено до ${fmtDayMs(q.newEndAt)}` : ''}`);
          route();
        } catch (e) {
          el.disabled = false;
          toast(`Не удалось перейти: ${e?.message || e}`);
        }
      };
    });
    if ($('f-request-build')) {
      $('f-request-build').onclick = () => requestBuild(tenantId);
    }
    document.querySelectorAll('.f-build-download').forEach((el) => {
      el.onclick = () => downloadBuild(el.dataset.jobId);
    });
  };

  getDocs(collection(state.db, 'plans')).then((snap) => {
    plans = snap.docs.map((d) => ({ id: d.id, ...d.data() })).sort((a, b) => (Number(a.priceRub) || 0) - (Number(b.priceRub) || 0));
    draw();
  }).catch(() => { plans = []; draw(); });

  // Подписка точки сети лежит в subscriptions/{chainId}, а chainId известен
  // только из документа заведения — слушатель заводим из его снапшота.
  let unsubSubscription = null;
  const watchSubscriptionFor = (chainId) => {
    if (unsubSubscription) { unsubSubscription(); unsubSubscription = null; }
    unsubSubscription = onSnapshot(doc(state.db, 'subscriptions', chainId || tenantId), (d) => {
      subscription = d.exists() ? d.data() : null;
      subscriptionLoaded = true;
      draw();
    }, () => { subscriptionLoaded = true; draw(); });
  };
  sub(() => { if (unsubSubscription) unsubSubscription(); });

  // У точки сети свой брендинг тоже есть, но гости видят брендинг сети —
  // его и показываем.
  let unsubBranding = null;
  const watchBrandingFor = (chainId) => {
    if (unsubBranding) { unsubBranding(); unsubBranding = null; }
    const ref = chainId
      ? doc(state.db, 'chains', chainId, 'branding', 'config')
      : doc(state.db, 'tenants', tenantId, 'branding', 'config');
    unsubBranding = onSnapshot(ref, (d) => {
      branding = d.exists() ? d.data() : null;
      draw();
      // Новый логотип или фон — перерисовать иконку веб-версии гостя
      // (только владелец и админ: им можно писать брендинг).
      const role = (state.tenants.find((t) => t.id === tenantId) || {}).role || '';
      if (branding && (role === 'owner' || role === 'admin')) ensureGuestIcons(tenantId, chainId, branding);
    }, () => {});
  };
  sub(() => { if (unsubBranding) unsubBranding(); });

  // ИИ: у сети — общие настройки на все точки (chains/{id}/meta/ai*), у
  // одиночного заведения — свои. Пока у сети общих нет, показываем прежние
  // настройки точки (aiLegacy), при сохранении они станут общими.
  let unsubAi = [];
  const watchAiFor = (chainId) => {
    unsubAi.forEach((u) => u());
    unsubAi = [];
    aiPub = null; aiSec = null; aiLegacy = null; aiDraft = null;
    const root = chainId ? ['chains', chainId] : ['tenants', tenantId];
    unsubAi.push(onSnapshot(doc(state.db, ...root, 'meta', 'aiSettings'), (d) => {
      aiPub = d.exists() ? d.data() : null;
      if (!aiPub && chainId && !aiLegacy) {
        Promise.all([
          getDoc(doc(state.db, 'tenants', tenantId, 'meta', 'aiSettings')),
          getDoc(doc(state.db, 'tenants', tenantId, 'meta', 'aiSecrets')).catch(() => null),
        ]).then(([p, k]) => {
          if (p.exists()) { aiLegacy = { pub: p.data(), sec: k && k.exists() ? k.data() : {} }; draw(); }
        }).catch(() => {});
      }
      draw();
    }, () => {}));
    unsubAi.push(onSnapshot(doc(state.db, ...root, 'meta', 'aiSecrets'), (d) => {
      aiSec = d.exists() ? d.data() : null;
      draw();
    }, () => {}));
  };
  sub(() => unsubAi.forEach((u) => u()));

  sub(onSnapshot(doc(state.db, 'tenants', tenantId), (d) => {
    const prevChainId = tenant?.chainId || null;
    const firstLoad = !tenant;
    tenant = d.exists() ? d.data() : null;
    const nextChainId = tenant?.chainId || null;
    if (nextChainId !== prevChainId || !unsubSubscription) watchSubscriptionFor(nextChainId);
    if (nextChainId !== prevChainId || !unsubBranding) watchBrandingFor(nextChainId);
    if (nextChainId !== prevChainId || firstLoad) watchAiFor(nextChainId);
    draw();
  }, () => {}));
  sub(onSnapshot(doc(state.db, 'tenants', tenantId, 'settings', 'deviceInvite'), (d) => {
    invite = d.exists() ? d.data() : null;
    draw();
  }, () => {}));
  sub(onSnapshot(collection(state.db, 'tenants', tenantId, 'devices'), (snap) => {
    devices = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    draw();
  }, () => {}));
  sub(onSnapshot(doc(state.db, 'tenants', tenantId, 'settings', 'general'), (d) => {
    generalSettings = d.exists() ? d.data() : null;
    if (onGeneralSettings) onGeneralSettings();
    draw();
  }, () => {}));
  sub(onSnapshot(doc(state.db, 'tenants', tenantId, 'meta', 'venueProfile'), (d) => {
    venueProfile = d.exists() ? d.data() : null;
    loadStaffNames();
    draw();
  }, () => {}));
  sub(onSnapshot(query(collection(state.db, 'broadcasts'), where('active', '==', true), orderBy('createdAt', 'desc'), limit(5)), (snap) => {
    broadcasts = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    draw();
  }, () => {
    broadcasts = [];
    draw();
  }));
  // Обращения заведения — с сервера поддержки, опросом раз в 30 с, пока
  // вкладка открыта (лимит Firebase это не тратит).
  let ticketsAlive = true;
  sub(() => { ticketsAlive = false; });
  loadSupportTickets = async () => {
    try {
      const list = fromWire((await callSaasGateway('supportTicketList', { tenantId })).data.tickets || []);
      if (!ticketsAlive) return;
      supportTickets = list.sort((a, b) => ticketTime(b) - ticketTime(a));
      supportTicketsError = '';
    } catch (e) {
      if (supportTickets === null) supportTickets = [];
      supportTicketsError = e?.message || String(e);
    }
    draw();
  };
  loadSupportTickets();
  const ticketsTimer = setInterval(() => { if (document.visibilityState === 'visible') loadSupportTickets(); }, 30000);
  sub(() => clearInterval(ticketsTimer));
  sub(onSnapshot(query(collection(state.db, 'tenantMembers'), where('tenantId', '==', tenantId)), (snap) => {
    members = snap.docs.map((d) => d.data());
    draw();
  }, () => {
    members = [];
    draw();
  }));
  sub(onSnapshot(collection(state.db, 'tenants', tenantId, 'employees'), (snap) => {
    employees = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    draw();
    loadStaffNames();
  }, () => {
    employees = [];
    draw();
  }));
  // Тост — только на переходе queued → success/failed, а не на каждом
  // снапшоте и не для сборок, готовых до открытия кабинета.
  const knownBuildStatuses = new Map();
  sub(onSnapshot(
    query(collection(state.db, 'buildJobs'), where('tenantId', '==', tenantId), orderBy('createdAt', 'desc'), limit(10)),
    (snap) => {
      buildJobs = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
      buildJobs.forEach((j) => {
        const prevStatus = knownBuildStatuses.get(j.id);
        if (prevStatus === 'queued' && j.status === 'success') {
          toast('Сборка APK готова — скачайте её во вкладке «Устройства»');
        } else if (prevStatus === 'queued' && j.status === 'failed') {
          toast('Сборка APK не удалась — подробности во вкладке «Устройства»');
        }
        knownBuildStatuses.set(j.id, j.status);
      });
      draw();
    },
    () => { buildJobs = []; draw(); },
  ));
  sub(onSnapshot(
    query(collection(state.db, 'billingEvents'), where('tenantId', '==', tenantId), orderBy('receivedAt', 'desc'), limit(50)),
    (snap) => {
      paymentHistory = snap.docs.map((d) => d.data());
      draw();
    },
    () => { paymentHistory = []; draw(); },
  ));
  sub(onSnapshot(
    query(collection(state.db, 'bankInvoices'), where('tenantId', '==', tenantId), limit(50)),
    (snap) => {
      bankInvoices = snap.docs.map((d) => ({ id: d.id, ...d.data() }))
        .sort((a, b) => (b.number || 0) - (a.number || 0));
      draw();
    },
    () => { bankInvoices = []; draw(); },
  ));

  // Живые цифры «Обзора».
  sub(onSnapshot(
    query(collection(state.db, 'tenants', tenantId, 'sessions'), where('status', '==', 'active')),
    (snap) => { liveOpenSessions = snap.size; draw(); },
    () => { liveOpenSessions = 0; draw(); },
  ));
  sub(onSnapshot(
    query(collection(state.db, 'tenants', tenantId, 'staffShifts'), where('status', '==', 'open')),
    (snap) => { liveOnShift = snap.size; draw(); },
    () => { liveOnShift = 0; draw(); },
  ));
  {
    // Одно неравенство по closedAt — хватает встроенного индекса; открытые
    // смены (closedAt == null) в выборку не попадают.
    const weekAgo = new Date(Date.now() - 7 * 86400000);
    sub(onSnapshot(
      query(
        collection(state.db, 'tenants', tenantId, 'shifts'),
        where('closedAt', '>=', Timestamp.fromDate(weekAgo)),
        orderBy('closedAt', 'desc'),
        limit(20),
      ),
      (snap) => { recentClosedShifts = snap.docs.map((d) => d.data()); draw(); loadStaffNames(); },
      () => { recentClosedShifts = []; draw(); },
    ));
  }
  sub(onSnapshot(collection(state.db, 'tenants', tenantId, 'devices'), (snap) => {
    devicesCount = snap.size;
    draw();
  }, () => { devicesCount = 0; draw(); }));
  // «Сегодня» — рабочие сутки с 6:00 по времени заведения, как в боте и
  // X-отчёте кассы. Выручка как Z-отчёт: оплаты чеков, закрытых за сутки,
  // минус возвраты, оформленные за сутки (за какой бы день ни был чек).
  {
    const watchDay = (tid, tz, onChange) => {
      const from = Timestamp.fromDate(businessDayStartIn(tz));
      let sales = null;
      let refunds = null;
      // «Без скидок и бонусов на кальяны» — как на кассе (settings/loyalty).
      let excludeTobacco = true;
      getDoc(doc(state.db, 'tenants', tid, 'settings', 'loyalty'))
        .then((d) => { const v = d.data()?.excludeTobaccoFromPromo; excludeTobacco = typeof v === 'boolean' ? v : true; emit(); })
        .catch(() => {});
      const emit = () => {
        if (!sales || !refunds) return;
        let revenue = 0;
        let checks = 0;
        for (const s of sales) {
          // Учебный чек стажёра — не выручка (как в Z-отчёте кассы и в боте).
          if (s.closedWithoutPayment || s.training === true) continue;
          checks++;
          revenue += sessionBill(s, excludeTobacco);
        }
        for (const s of refunds) if (s.refunded === true && !s.closedWithoutPayment && s.training !== true) revenue -= sessionBill(s, excludeTobacco);
        onChange({ revenue: Math.round(revenue * 100) / 100, checks });
      };
      const col = collection(state.db, 'tenants', tid, 'sessions');
      const offs = [
        onSnapshot(query(col, where('status', '==', 'closed'), where('closedAt', '>=', from)),
          (snap) => { sales = snap.docs.map((d) => d.data()); emit(); }, () => { sales = []; emit(); }),
        onSnapshot(query(col, where('refundedAt', '>=', from)),
          (snap) => { refunds = snap.docs.map((d) => d.data()); emit(); }, () => { refunds = []; emit(); }),
      ];
      return () => offs.forEach((off) => { try { off(); } catch (_) {} });
    };
    // Часовой пояс приходит с настройками заведения — по нему и пересчитываем.
    let dayTz = null;
    let dayOff = null;
    const restartDay = () => {
      const tz = generalSettings?.timezone || 'Europe/Moscow';
      if (tz === dayTz && dayOff) return;
      dayTz = tz;
      if (dayOff) dayOff();
      const offs = [watchDay(tenantId, tz, ({ revenue, checks }) => { todayRevenue = revenue; todayChecksCount = checks; draw(); })];
      // Остальные точки сети — те же цифры, чтобы сравнить точки между собой.
      const me = state.tenants.find((t) => t.id === tenantId);
      if (me && me.chainId) {
        state.tenants.filter((t) => t.chainId === me.chainId).forEach((t) => {
          offs.push(watchDay(t.id, tz, (v) => { chainToday[t.id] = v; draw(); }));
        });
      }
      dayOff = () => offs.forEach((off) => off());
    };
    restartDay();
    onGeneralSettings = restartDay;
    sub(() => { if (dayOff) dayOff(); onGeneralSettings = null; });
  }
}

// Счёт чека — та же формула, что у кассы (SessionModel.totalWithDiscount,
// Z-отчёт) и у бота (guest-pay.js sessionBill): позиции минус скидка на то,
// что можно удешевлять. Выручка «Сегодня» — по счетам, как в Z-отчёте и в
// боте, а не по суммам оплат (предоплата, переплата, ошибка ввода их
// разводят). Сверка трёх формул — saas-gateway/test.revenue-parity.js.
// ---- ИИ-импорт меню: фото и страницы PDF → JPEG до ~0,9 МБ (лимит одного
// запроса к API). PDF рисует pdf.js (vendor/pdfjs, грузится только здесь).
const MENU_AI_PAGES = 10;
const MENU_AI_MAX_B64 = 900000;

async function canvasToJpegB64(canvas) {
  for (const q of [0.85, 0.75, 0.65, 0.55, 0.45]) {
    const url = canvas.toDataURL('image/jpeg', q);
    const b64 = url.slice(url.indexOf(',') + 1);
    if (b64.length <= MENU_AI_MAX_B64) return b64;
  }
  // Очень мелкий шрифт и огромная страница — уменьшаем ещё.
  const c2 = document.createElement('canvas');
  c2.width = Math.round(canvas.width * 0.7);
  c2.height = Math.round(canvas.height * 0.7);
  c2.getContext('2d').drawImage(canvas, 0, 0, c2.width, c2.height);
  return canvasToJpegB64(c2);
}

function fitCanvas(w, h, max = 2000) {
  const k = Math.min(1, max / Math.max(w, h));
  const c = document.createElement('canvas');
  c.width = Math.max(1, Math.round(w * k));
  c.height = Math.max(1, Math.round(h * k));
  const ctx = c.getContext('2d');
  ctx.fillStyle = '#fff';
  ctx.fillRect(0, 0, c.width, c.height);
  return { c, ctx, k };
}

let pdfjsLib = null;
async function loadPdfJs() {
  if (pdfjsLib) return pdfjsLib;
  pdfjsLib = await import('./vendor/pdfjs/pdf.min.js');
  pdfjsLib.GlobalWorkerOptions.workerSrc = new URL('./vendor/pdfjs/pdf.worker.min.js', import.meta.url).href;
  return pdfjsLib;
}

async function menuPhotoPages(files, progress) {
  const pages = [];
  for (const file of files) {
    if (pages.length >= MENU_AI_PAGES) break;
    if (file.size > 40 * 1024 * 1024) throw new Error(`${file.name}: больше 40 МБ`);
    const isPdf = file.type === 'application/pdf' || /\.pdf$/i.test(file.name);
    if (isPdf) {
      progress(`Открываю PDF «${file.name}»…`);
      const pdfjs = await loadPdfJs();
      const doc = await pdfjs.getDocument({ data: new Uint8Array(await file.arrayBuffer()) }).promise;
      for (let n = 1; n <= doc.numPages && pages.length < MENU_AI_PAGES; n++) {
        progress(`Готовлю страницу ${n} из ${doc.numPages}…`);
        const page = await doc.getPage(n);
        const base = page.getViewport({ scale: 1 });
        const scale = Math.min(3, 2000 / Math.max(base.width, base.height));
        const vp = page.getViewport({ scale });
        const { c, ctx } = fitCanvas(vp.width, vp.height, 4000);
        await page.render({ canvasContext: ctx, viewport: vp }).promise;
        pages.push({ mediaType: 'image/jpeg', data: await canvasToJpegB64(c) });
      }
      continue;
    }
    progress(`Готовлю снимок «${file.name}»…`);
    let bmp;
    try {
      bmp = await createImageBitmap(file);
    } catch (_) {
      throw new Error(`${file.name}: браузер не открыл картинку — сохраните её как JPEG или PNG`);
    }
    const { c, ctx } = fitCanvas(bmp.width, bmp.height);
    ctx.drawImage(bmp, 0, 0, c.width, c.height);
    pages.push({ mediaType: 'image/jpeg', data: await canvasToJpegB64(c) });
  }
  return pages;
}

// ---- «Для бухгалтера»: месяц → Excel (accounting-export.js).
function accMonthOptions() {
  const now = new Date();
  const out = [];
  for (let i = 0; i < 13; i++) {
    const d = new Date(now.getFullYear(), now.getMonth() - i, 1);
    const v = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}`;
    const label = d.toLocaleDateString('ru-RU', { month: 'long', year: 'numeric' });
    out.push(`<option value="${v}"${i === 1 ? ' selected' : ''}>${esc(label.charAt(0).toUpperCase() + label.slice(1))}${i === 0 ? ' (идёт)' : ''}</option>`);
  }
  return out.join('');
}

/** Начало месяца «2026-11» в поясе заведения (сутки с 00:00 по его часам). */
function monthStartIn(ym, tz) {
  const [y, m] = ym.split('-').map(Number);
  const utc = Date.UTC(y, m - 1, 1);
  // Сдвиг пояса на эту дату: сколько показывают часы заведения в полночь UTC.
  const parts = new Intl.DateTimeFormat('en-US', { timeZone: tz, hour: 'numeric', hourCycle: 'h23', day: 'numeric' }).formatToParts(new Date(utc));
  const h = Number(parts.find((p) => p.type === 'hour').value);
  const day = Number(parts.find((p) => p.type === 'day').value);
  const offsetH = day === 1 ? h : h - 24;
  return new Date(utc - offsetH * 3600000);
}

// ---------- ABC-анализ меню (кабинет · «Обзор») ----------
// Считается по кнопке (чеки за период читаются один раз), результат живёт
// до перезагрузки страницы. Логика — как в отчётах кассы (menu-abc.js).
const abcState = new Map();
const ABC_PERIODS = [[7, '7 дней'], [30, '30 дней'], [90, '90 дней']];
const ABC_HINT = {
  A: 'Дают основную выручку: всегда в наличии, на видном месте в меню, официанты предлагают первыми.',
  B: 'Середина: продвигайте — в сочетаниях, в рекомендациях, на тейбл-тентах.',
  C: 'Почти не продаются: замените, упростите или уберите — меньше закупок и списаний.',
};

function menuAbcBoxHtml(tenantId) {
  const st = abcState.get(tenantId) || { days: 30 };
  const rub = (v) => `${Math.round(v).toLocaleString('ru-RU')} ₽`;
  const pct = (v) => `${(v * 100).toLocaleString('ru-RU', { maximumFractionDigits: v < 0.1 ? 1 : 0 })}%`;
  let body = '';
  if (st.loading) body = '<div class="small muted" style="margin-top:10px">Считаю продажи…</div>';
  else if (st.error) body = `<div class="small" style="color:var(--danger);margin-top:10px">${esc(st.error)}</div>`;
  else if (st.result && !st.result.items.length) body = '<div class="small muted" style="margin-top:10px">За этот период продаж нет.</div>';
  else if (st.result) {
    const r = st.result;
    const sum = abcSummary(r.items);
    const filter = st.filter || '';
    const rows = r.items.filter((i) => !filter || i.cls === filter);
    body = `
      <div class="abc-sum">${['A', 'B', 'C'].map((c) => `
        <button type="button" class="abc-chip abc-${c}${filter === c ? ' on' : ''}" data-abc-filter="${c}" aria-pressed="${filter === c}">
          <span class="abc-badge abc-${c}">${c}</span>
          <span><b>${sum[c].count}</b> ${plural(sum[c].count, 'позиция', 'позиции', 'позиций')}<small>${r.total > 0 ? pct(sum[c].revenue / r.total) : '0%'} выручки</small></span>
        </button>`).join('')}
      </div>
      <p class="small muted" style="margin:8px 0 10px">${filter ? `<b>${filter}.</b> ${esc(ABC_HINT[filter])} <button type="button" class="btn-link" data-abc-filter="" style="width:auto">Показать все</button>`
        : `${r.checks.toLocaleString('ru-RU')} ${plural(r.checks, 'чек', 'чека', 'чеков')} · выручка по позициям ${rub(r.total)}. Нажмите на A, B или C — что с ними делать.`}</p>
      <div class="table-wrap"><table class="abc-table">
        <thead><tr><th>Позиция</th><th class="num">Продано</th><th class="num">Выручка</th><th class="num">Доля</th></tr></thead>
        <tbody>${rows.slice(0, 300).map((i) => `<tr>
          <td><span class="abc-badge abc-${i.cls}">${i.cls}</span> ${esc(i.name)}</td>
          <td class="num">${Number(i.qty).toLocaleString('ru-RU')}</td>
          <td class="num">${rub(i.revenue)}</td>
          <td class="num"><span class="abc-bar"><i style="width:${Math.max(2, Math.round(i.share * 100 / (r.items[0].share || 1)))}%"></i></span>${pct(i.share)}</td>
        </tr>`).join('')}</tbody>
      </table></div>
      ${rows.length > 300 ? `<p class="small muted">Показаны первые 300 из ${rows.length}.</p>` : ''}
      ${r.unsold.length ? `<details class="abc-unsold"><summary>Ни разу не продавались за период: ${r.unsold.length}</summary>
        <p class="small">${r.unsold.slice(0, 200).map((u) => esc(u.name)).join(' · ')}${r.unsold.length > 200 ? ' …' : ''}</p>
        <p class="small muted">Выключенные в меню позиции здесь не показаны.</p></details>` : ''}`;
  }
  return `
      <div class="card abc-card">
        <div class="acc-export-head"><b>ABC-анализ меню</b>
          <span class="small muted">Какие позиции приносят деньги, а какие только занимают место в меню и на складе.
          A — дают 80% выручки, B — следующие 15%, C — остальные 5%. Возвраты и учебные чеки не считаются.</span></div>
        <div class="row acc-export-row">
          <select id="f-abc-days" aria-label="Период анализа">${ABC_PERIODS.map(([d, l]) => `<option value="${d}"${d === st.days ? ' selected' : ''}>${l}</option>`).join('')}</select>
          <button type="button" class="btn btn-primary" id="f-abc-run" style="width:auto"${st.loading ? ' disabled' : ''}>${st.result ? 'Пересчитать' : 'Посчитать'}</button>
        </div>
        ${body}
      </div>`;
}

function bindMenuAbc(tenantId, draw) {
  const btn = $('f-abc-run');
  if (!btn) return;
  const st = abcState.get(tenantId) || { days: 30 };
  abcState.set(tenantId, st);
  document.querySelectorAll('[data-abc-filter]').forEach((el) => {
    el.onclick = () => { st.filter = st.filter === el.dataset.abcFilter ? '' : el.dataset.abcFilter; draw(); };
  });
  $('f-abc-days').onchange = (e) => { st.days = Number(e.target.value) || 30; };
  btn.onclick = async () => {
    st.days = Number($('f-abc-days').value) || 30;
    st.loading = true;
    st.error = '';
    draw();
    try {
      const from = Timestamp.fromDate(new Date(Date.now() - st.days * 86400000));
      const [sSnap, mSnap] = await Promise.all([
        getDocs(query(collection(state.db, 'tenants', tenantId, 'sessions'), where('status', '==', 'closed'), where('closedAt', '>=', from))),
        getDocs(collection(state.db, 'tenants', tenantId, 'menuItems')).catch(() => ({ docs: [] })),
      ]);
      st.result = menuAbc(sSnap.docs.map((d) => d.data()), mSnap.docs.map((d) => ({ id: d.id, ...d.data() })));
      st.filter = '';
    } catch (e) {
      st.error = `Не удалось посчитать: ${e && e.message ? e.message : 'нет связи'}. Попробуйте ещё раз.`;
    }
    st.loading = false;
    draw();
  };
}

// ---------- «Для бухгалтера» → сама на почту и 1С по адресу (saas-gateway/accounting-mail.js)
const accMailCache = new Map(); // tenantId → настройки | { error } | null
const ACC_PERIODS = [['day', 'каждый день — за вчера'], ['week', 'каждый понедельник — за прошлую неделю'], ['month', '1-го числа — за прошлый месяц']];

function accMailHtml(tenantId) {
  const st = accMailCache.get(tenantId);
  if (!st) return '<div class="accmail"><span class="small muted">Загружаю…</span></div>';
  if (st.error && !('enabled' in st)) return `<div class="accmail"><span class="small" style="color:var(--danger)">${esc(st.error)}</span></div>`;
  const when = st.lastSentAt ? new Date(st.lastSentAt).toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '';
  return `<div class="accmail">
    <label class="accmail-on"><input type="checkbox" id="f-accmail-on" ${st.enabled ? 'checked' : ''}>
      <span><b>Отправлять бухгалтеру автоматически</b><br><span class="small muted">Тот же файл приходит на почту сам — после 7:00 по времени заведения.</span></span></label>
    <div class="accmail-row">
      <input id="f-accmail-email" type="email" inputmode="email" autocomplete="off" placeholder="buh@example.ru" value="${esc(st.email || '')}" aria-label="Почта бухгалтера">
      <select id="f-accmail-period" aria-label="Как часто">${ACC_PERIODS.map(([v, t]) => `<option value="${v}" ${st.period === v ? 'selected' : ''}>${t}</option>`).join('')}</select>
    </div>
    <div class="row" style="gap:8px;flex-wrap:wrap;margin-top:8px">
      <button class="btn btn-ghost" id="f-accmail-save" style="width:auto">Сохранить</button>
      <button class="btn btn-ghost" id="f-accmail-send" style="width:auto" ${st.email ? '' : 'disabled'}>Отправить сейчас</button>
    </div>
    ${!st.mailReady ? '<p class="small" style="color:var(--warning);margin:8px 0 0">Почта сервера не настроена — письма не уйдут, напишите в поддержку.</p>' : ''}
    ${when ? `<p class="small muted" style="margin:8px 0 0">Последнее письмо: ${esc(when)}${st.lastLabel ? ` · за ${esc(st.lastLabel)}` : ''}</p>` : ''}
    ${st.lastError ? `<p class="small" style="color:var(--danger);margin:6px 0 0">Не отправилось: ${esc(st.lastError)}</p>` : ''}
    ${st.error ? `<p class="small" style="color:var(--danger);margin:6px 0 0">${esc(st.error)}</p>` : ''}
    <details class="accmail-1c"><summary>1С может забирать продажи сама</summary>
      <p class="small">Для программиста 1С: «Настройки» → «Открытый API» → создать ключ, затем обработка загрузки в 1С делает запрос
      <code>GET https://pii.zalpos.ru/saas/api/v1/accounting?from=2026-11-01&amp;to=2026-11-30</code> с заголовком
      <code>Authorization: Bearer &lt;ключ&gt;</code>. В ответе — розничные продажи по дням (номенклатура, количество, сумма со скидкой, ставка НДС, товар или услуга),
      оплаты по дням и номенклатура, те же цифры, что в листах «1С» файла. Период — до 31 дня. Полное описание полей пришлёт поддержка.</p>
    </details>
  </div>`;
}

function bindAccMail(tenantId, redraw) {
  const set = (v) => { accMailCache.set(tenantId, v); redraw(); };
  const call = (body) => callSaasGateway('accountingMail', { tenantId, ...body }).then((r) => r.data);
  const st = accMailCache.get(tenantId);
  if (!st) {
    call({ action: 'get' }).then(set).catch((e) => set({ error: e.message || 'Не загрузилось' }));
    return;
  }
  const form = () => ({ email: $('f-accmail-email').value.trim(), period: $('f-accmail-period').value, enabled: $('f-accmail-on').checked });
  const save = async (quiet) => {
    try {
      set(await call({ action: 'settings', ...form() }));
      if (!quiet) toast('Сохранено');
      return true;
    } catch (e) { set({ ...st, ...form(), error: e.message || String(e) }); return false; }
  };
  if ($('f-accmail-save')) $('f-accmail-save').onclick = () => save(false);
  if ($('f-accmail-on')) $('f-accmail-on').onchange = () => save(true);
  if ($('f-accmail-email')) $('f-accmail-email').oninput = () => { if ($('f-accmail-send')) $('f-accmail-send').disabled = !$('f-accmail-email').value.trim(); };
  if ($('f-accmail-send')) {
    $('f-accmail-send').onclick = async () => {
      const btn = $('f-accmail-send');
      btn.disabled = true;
      btn.textContent = 'Отправляю…';
      if (!(await save(true))) return;
      try {
        const r = await call({ action: 'send', period: form().period });
        toast(`Отправлено на ${r.to}: за ${r.label}, чеков ${r.checks}`);
      } catch (e) { set({ ...accMailCache.get(tenantId), error: e.message || String(e) }); }
      finally { const b = $('f-accmail-send'); if (b) { b.disabled = false; b.textContent = 'Отправить сейчас'; } }
    };
  }
}

async function exportForAccountant(tenantId, venueName, tz) {
  const status = $('f-acc-status');
  const btn = $('f-acc-export');
  const ym = ($('f-acc-month') || {}).value;
  if (!ym || !btn) return;
  const [y, m] = ym.split('-').map(Number);
  const from = monthStartIn(ym, tz);
  const to = monthStartIn(`${m === 12 ? y + 1 : y}-${String(m === 12 ? 1 : m + 1).padStart(2, '0')}`, tz);
  btn.disabled = true;
  if (status) { status.className = 'small muted'; status.textContent = 'Собираю данные за месяц…'; }
  try {
    const tcol = (name) => collection(state.db, 'tenants', tenantId, name);
    const inRange = (v) => { const d = v && typeof v.toDate === 'function' ? v.toDate() : null; return d && d >= from && d < to; };
    const fromTs = Timestamp.fromDate(from);
    const [sales, refunds, moves, shifts, adj, loyalty, menuSnap] = await Promise.all([
      getDocs(query(tcol('sessions'), where('status', '==', 'closed'), where('closedAt', '>=', fromTs))),
      getDocs(query(tcol('sessions'), where('refundedAt', '>=', fromTs))),
      getDocs(query(tcol('inventoryMovements'), where('createdAt', '>=', fromTs))),
      getDocs(query(tcol('staffShifts'), where('startedAt', '>=', fromTs))),
      getDocs(query(tcol('payrollAdjustments'), where('at', '>=', fromTs))),
      getDoc(doc(state.db, 'tenants', tenantId, 'settings', 'loyalty')).catch(() => null),
      getDocs(tcol('menuItems')).catch(() => null),
    ]);
    const menu = {};
    if (menuSnap) menuSnap.docs.forEach((d) => { menu[d.id] = d.data(); });
    const rows = (snap, field) => snap.docs.map((d) => ({ id: d.id, ...d.data() })).filter((x) => inRange(x[field]));
    const ex = loyalty && loyalty.data ? loyalty.data()?.excludeTobaccoFromPromo : undefined;
    const sheets = buildAccountingSheets({
      sessions: rows(sales, 'closedAt'), refunds: rows(refunds, 'refundedAt'), movements: rows(moves, 'createdAt'),
      shifts: rows(shifts, 'startedAt'), adjustments: rows(adj, 'at'), menu,
    }, { tz, excludeTobacco: typeof ex === 'boolean' ? ex : true, tobaccoRe: BILL_TOBACCO_RE });
    const blob = new Blob([buildXlsx(sheets)], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `${String(venueName || 'Заведение').replace(/[\\/:*?"<>|]/g, ' ').trim()} — ${ym} — для бухгалтера.xlsx`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 4000);
    const checks = sheets.find((x) => x.name === 'Чеки').rows.length - 2;
    if (status) { status.className = 'small'; status.textContent = `Готово, чеков в файле: ${checks}. Файл — в папке «Загрузки».`; }
  } catch (e) {
    if (status) { status.className = 'small error'; status.textContent = `Не удалось собрать выгрузку: ${e.message || e}`; }
  } finally {
    btn.disabled = false;
  }
}

/** Тейбл-тенты: столы и их секреты из базы → листы A4 → один PDF. */
// ---------- Бронь стола с сайта и карт (кабинет · «Брендинг») ----------
// Ссылка ведёт прямо на экран брони веб-версии гостя: гость выбирает дату,
// время и число гостей, бронь приходит на кассу, как из приложения.

/** Адрес экрана брони заведения (точка сети — по своему адресу). */
function bookingLinkOf(tenant, tenantId) {
  const host = String((tenant && tenant.slug) || tenantId || '').toLowerCase();
  return `https://${host}.zalpos.ru/app/#/booking`;
}

/** Готовый код кнопки для сайта: одна ссылка со встроенным стилем, без скриптов. */
function bookingButtonCode(link, color) {
  const bg = /^#[0-9a-f]{6}$/i.test(color || '') ? color : '#1f1b16';
  const fg = contrastRatio(bg, '#ffffff') >= contrastRatio(bg, '#111111') ? '#ffffff' : '#111111';
  return `<a href="${link}" target="_blank" rel="noopener" style="display:inline-block;padding:14px 28px;border-radius:12px;`
    + `background:${bg};color:${fg};font:600 16px/1.2 system-ui,-apple-system,'Segoe UI',sans-serif;text-decoration:none">`
    + 'Забронировать стол</a>';
}

function bookingLinkCardHtml(tenant, tenantId, color) {
  const link = bookingLinkOf(tenant, tenantId);
  const code = bookingButtonCode(link, color);
  return `
      <div class="card book-link-card" id="f-book-card">
        <h3 style="margin-top:0">Бронь стола с сайта и карт</h3>
        <p class="small muted">Ссылка открывает у гостя сразу экран брони: дата, время, сколько гостей.
        Заявка приходит на кассу, как из приложения, — подтверждаете там же. Поставьте её на свой сайт,
        в карточку заведения на картах, в соцсети и в шапку чата в мессенджере.</p>
        <div class="book-link-row">
          <input id="f-book-link" readonly value="${esc(link)}" aria-label="Ссылка на бронь стола">
          <button type="button" class="btn btn-secondary" id="f-book-copy" style="width:auto">Скопировать</button>
          <a class="btn btn-ghost" href="${esc(link)}" target="_blank" rel="noopener" style="width:auto">Открыть</a>
        </div>
        <div class="book-link-grid">
          <div class="book-qr">
            <div id="f-book-qr" class="book-qr-img" aria-label="QR-код брони"></div>
            <button type="button" class="btn btn-ghost small" id="f-book-qr-dl" style="width:auto">Скачать QR</button>
          </div>
          <div class="book-code">
            <div class="small muted" style="margin-bottom:6px">Кнопка для сайта — вставьте код на страницу:</div>
            <div class="book-preview">${code}</div>
            <textarea id="f-book-code" readonly rows="4" aria-label="Код кнопки для сайта">${esc(code)}</textarea>
            <button type="button" class="btn btn-secondary" id="f-book-code-copy" style="width:auto">Скопировать код</button>
          </div>
        </div>
        <details class="book-how">
          <summary>Как добавить бронь в Яндекс Карты и 2ГИС</summary>
          <ol class="small">
            <li><b>Яндекс Карты.</b> Откройте Яндекс Бизнес (business.yandex.ru) → карточку заведения → «Данные об организации».
            В поле «Сайт» или в кнопке действия на карточке (если она доступна для вашей рубрики) вставьте ссылку выше.
            После проверки Яндексом гость нажмёт кнопку на карте и сразу попадёт в бронь.</li>
            <li><b>2ГИС.</b> В личном кабинете 2ГИС для бизнеса, в контактах заведения, — поле «Сайт»: та же ссылка.</li>
            <li><b>Свой сайт.</b> Скопируйте код кнопки и вставьте его в страницу (в конструкторах сайтов — блок «HTML-код»).</li>
            <li><b>Печать.</b> QR-код — на афишу, визитку, витрину: гость наводит камеру и бронирует.</li>
          </ol>
          <p class="small muted">Ссылка постоянная: меняется, только если поменять адрес заведения.</p>
        </details>
      </div>`;
}

/** Предоплата брони: гость вносит её онлайн через банк заведения сразу
 *  после заявки, касса пробивает чек «аванс», при посадке сумма в счёте.
 *  Поля — meta/venueProfile (шлюз считает сумму по ним: guest-pay.js). */
function bookingPrepayCardHtml(v, canManage) {
  const p = v || {};
  const on = p.bookingPrepay === true;
  const dis = canManage ? '' : 'disabled';
  const bankOk = p.guestSbpPay === true && !!p.onlinePay;
  return `
      <div class="card" id="f-prepay-card">
        <h3 style="margin-top:0">Предоплата брони</h3>
        <p class="small muted">Гость оставил заявку — и сразу вносит предоплату онлайн через банк заведения.
        Касса сама пробьёт чек «аванс», а при посадке предоплата будет в счёте гостя.</p>
        ${bankOk ? '' : `<p class="small" style="color:var(--warning)">Сначала подключите онлайн-оплату гостей:
          касса → Админ → «Интеграции» → «Онлайн-оплата гостей». Без неё гость увидит «заведение свяжется с вами».</p>`}
        <label class="field-checkbox" style="display:flex;align-items:flex-start;gap:10px">
          <input type="checkbox" id="f-prepay-on" style="width:auto;margin-top:3px" ${on ? 'checked' : ''} ${dis}>
          <span><b>Брать предоплату за бронь</b></span></label>
        <div class="prepay-grid">
          <label class="field"><span>За гостя, ₽</span>
            <input id="f-prepay-guest" type="number" min="0" step="50" value="${esc(String(p.bookingPrepayPerGuest || ''))}" placeholder="500" ${dis}></label>
          <label class="field"><span>или за всю бронь, ₽</span>
            <input id="f-prepay-amount" type="number" min="0" step="100" value="${esc(String(p.bookingPrepayAmount || ''))}" placeholder="2000" ${dis}></label>
          <label class="field"><span>Начиная от гостей</span>
            <input id="f-prepay-from" type="number" min="1" step="1" value="${esc(String(p.bookingPrepayFrom || 1))}" ${dis}></label>
        </div>
        <p class="small muted">Если указана сумма за гостя — берётся она (гостей × сумма). Банкеты — своя предоплата в карточке банкета.</p>
        ${canManage ? '<button class="btn btn-primary" id="f-prepay-save" style="width:auto">Сохранить</button>' : ''}
      </div>`;
}

function bindBookingPrepayCard(tenantId) {
  const btn = $('f-prepay-save');
  if (!btn) return;
  btn.onclick = async () => {
    const num = (id) => Math.max(0, Math.round(Number($(id).value) || 0));
    const data = {
      bookingPrepay: $('f-prepay-on').checked,
      bookingPrepayPerGuest: num('f-prepay-guest'),
      bookingPrepayAmount: num('f-prepay-amount'),
      bookingPrepayFrom: Math.max(1, num('f-prepay-from')),
    };
    if (data.bookingPrepay && !data.bookingPrepayPerGuest && !data.bookingPrepayAmount) {
      toast('Укажите сумму предоплаты — за гостя или за бронь');
      return;
    }
    btn.disabled = true;
    try {
      await setDoc(doc(state.db, 'tenants', tenantId, 'meta', 'venueProfile'), data, { merge: true });
      toast('Сохранено');
    } catch (e) {
      toast(`Не сохранилось: ${e?.message || e}`);
    } finally {
      btn.disabled = false;
    }
  };
}

/** График смен: неделя по сотрудникам, ввод «10-22», рядом — факт по
 *  отметкам на кассе (опоздал, не вышел, ушёл раньше). Неделю помним. */
const schedState = { week: 0 };
async function bindStaffSchedule(tenantId, employees, canManage, nameOf) {
  const box = $('f-sched');
  if (!box) return;
  const monday = weekStart(new Date(), schedState.week);
  const days = weekDays(monday);
  const keys = days.map(dayKey);
  const col = (k) => doc(state.db, 'tenants', tenantId, 'staffSchedule', k);
  let plan = {};
  let facts = [];
  try {
    const snaps = await Promise.all(keys.map((k) => getDoc(col(k))));
    snaps.forEach((d, i) => { plan[keys[i]] = (d.exists() && d.data().shifts) || {}; });
    const from = Timestamp.fromDate(new Date(monday.getTime() - 12 * 3600e3));
    const to = Timestamp.fromDate(new Date(monday.getTime() + 8 * 86400e3));
    const q = await getDocs(query(collection(state.db, 'tenants', tenantId, 'staffShifts'),
      where('startedAt', '>=', from), where('startedAt', '<', to)));
    facts = q.docs.map((d) => d.data()).filter((f) => f.startedAt).map((f) => ({
      emp: f.employeeId, start: f.startedAt.toDate(), end: f.endedAt ? f.endedAt.toDate() : null,
    }));
  } catch (e) {
    box.innerHTML = `<div class="small" style="color:var(--danger)">Не загрузилось: ${esc(e?.message || e)}</div>`;
    return;
  }
  if ($('f-sched') !== box) return;
  const staff = employees.filter((e) => e.active !== false).slice().sort((a, b) => nameOf(a).localeCompare(nameOf(b)));
  const today = dayKey(new Date());
  const WD = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];
  const dm = (d) => `${String(d.getDate()).padStart(2, '0')}.${String(d.getMonth() + 1).padStart(2, '0')}`;
  const factLine = (emp, d, raw) => {
    if (!raw) return '';
    const r = planVsFact(d, raw, facts.filter((f) => f.emp === emp));
    if (!r || r.status === 'future') return '';
    const t = {
      ok: ['ok', `✓ ${r.fact}`], working: ['ok', `на смене с ${r.fact.split('–')[0]}`],
      late: ['bad', `опоздал на ${r.lateMin} мин`], absent: ['bad', 'не вышел'], early: ['warn', `ушёл раньше на ${r.earlyMin} мин`],
    }[r.status];
    return t ? `<div class="sched-fact ${t[0]}" title="${esc(r.fact ? 'Факт: ' + r.fact : '')}">${esc(t[1])}</div>` : '';
  };
  const totHtml = (tot) => (tot.shifts ? `${tot.shifts} см.<br><span>${tot.hours} ч</span>` : '—');
  const range = `${dm(days[0])} — ${dm(days[6])}`;
  box.innerHTML = `
    <div class="sched-head">
      <button class="btn btn-ghost" id="f-sched-prev" style="width:auto" aria-label="Прошлая неделя">←</button>
      <b>${esc(range)}${schedState.week === 0 ? ' · эта неделя' : ''}</b>
      <button class="btn btn-ghost" id="f-sched-next" style="width:auto" aria-label="Следующая неделя">→</button>
      ${canManage ? '<button class="btn btn-secondary" id="f-sched-copy" style="width:auto">Как на прошлой неделе</button>' : ''}
    </div>
    <p class="small muted">Впишите время смены: «10-22», «18-02» (через полночь). Пусто — выходной.
    Под временем — как было на деле по отметкам «Начать смену» на кассе. Не вышел по графику — бот сразу напишет вам.</p>
    ${staff.length === 0 ? '<div class="small muted">Сначала добавьте сотрудников кассы ниже.</div>' : `
    <div class="sched-scroll"><table class="sched-table">
      <thead><tr><th>Сотрудник</th>${days.map((d, i) => `<th class="${keys[i] === today ? 'today' : ''}">${WD[i]}<br><span>${dm(d)}</span></th>`).join('')}<th>Итого</th></tr></thead>
      <tbody>${staff.map((e) => {
        const tot = weekTotals(days, plan, e.id);
        return `<tr><td class="sched-name">${esc(nameOf(e) || '—')}</td>${days.map((d, i) => {
          const raw = (plan[keys[i]] || {})[e.id] || '';
          const shown = (parseShift(raw) || {}).text || raw;
          return `<td class="${keys[i] === today ? 'today' : ''}">
            <input class="sched-cell" data-emp="${esc(e.id)}" data-day="${keys[i]}" value="${esc(shown)}" placeholder="—"
              inputmode="text" aria-label="${esc(nameOf(e))}, ${WD[i]} ${dm(d)}" ${canManage ? '' : 'disabled'}>
            ${factLine(e.id, d, raw)}</td>`;
        }).join('')}<td class="sched-tot" data-tot="${esc(e.id)}">${totHtml(tot)}</td></tr>`;
      }).join('')}</tbody>
    </table></div>`}`;
  $('f-sched-prev').onclick = () => { schedState.week--; bindStaffSchedule(tenantId, employees, canManage, nameOf); };
  $('f-sched-next').onclick = () => { schedState.week++; bindStaffSchedule(tenantId, employees, canManage, nameOf); };
  if (!canManage) return;
  box.querySelectorAll('.sched-cell').forEach((el) => {
    el.onchange = async () => {
      const raw = el.value.trim();
      const parsed = raw ? parseShift(raw) : null;
      if (raw && !parsed) {
        el.classList.add('bad');
        toast('Не понял время. Пишите так: 10-22 или 9:30-18');
        return;
      }
      el.classList.remove('bad');
      const text = parsed ? parsed.text : '';
      el.value = text;
      try {
        await setDoc(col(el.dataset.day), { shifts: { [el.dataset.emp]: text || deleteField() } }, { merge: true });
        plan[el.dataset.day] = { ...(plan[el.dataset.day] || {}), [el.dataset.emp]: text };
        const td = el.parentElement;
        const fact = td && td.querySelector('.sched-fact');
        if (fact) fact.remove();
        const day = days[keys.indexOf(el.dataset.day)];
        if (td && day) td.insertAdjacentHTML('beforeend', factLine(el.dataset.emp, day, text));
        const totEl = [...box.querySelectorAll('.sched-tot')].find((x) => x.dataset.tot === el.dataset.emp);
        if (totEl) totEl.innerHTML = totHtml(weekTotals(days, plan, el.dataset.emp));
      } catch (e) {
        toast(`Не сохранилось: ${e?.message || e}`);
      }
    };
  });
  const copy = $('f-sched-copy');
  if (copy) copy.onclick = async () => {
    const prevDays = weekDays(weekStart(new Date(), schedState.week - 1)).map(dayKey);
    copy.disabled = true;
    try {
      const prev = await Promise.all(prevDays.map((k) => getDoc(col(k))));
      const hasAny = prev.some((d) => d.exists() && Object.keys(d.data().shifts || {}).length);
      if (!hasAny) { toast('На прошлой неделе графика нет'); return; }
      if (keys.some((k) => Object.values(plan[k] || {}).some(Boolean))
        && !(await uiConfirm('На этой неделе уже есть смены. Заменить их сменами прошлой недели?'))) return;
      await Promise.all(prev.map((d, i) => setDoc(col(keys[i]), { shifts: (d.exists() && d.data().shifts) || {} })));
      toast('Скопировано');
      bindStaffSchedule(tenantId, employees, canManage, nameOf);
    } catch (e) {
      toast(`Не получилось: ${e?.message || e}`);
    } finally {
      copy.disabled = false;
    }
  };
}

function bindBookingLinkCard(tenant, tenantId, color) {
  const box = $('f-book-card');
  if (!box) return;
  const link = bookingLinkOf(tenant, tenantId);
  const copy = async (text, field) => {
    try { await navigator.clipboard.writeText(text); toast('Скопировано'); }
    catch (_) { if (field) { field.focus(); field.select(); } toast('Выделено — скопируйте вручную'); }
  };
  $('f-book-copy').onclick = () => copy(link, $('f-book-link'));
  $('f-book-code-copy').onclick = () => copy(bookingButtonCode(link, color), $('f-book-code'));
  import('./vendor/qr.js').then(() => {
    const svg = window.ZQR.svg(link).replace('QR-код для оплаты', 'QR-код брони стола');
    const el = $('f-book-qr');
    if (el) el.innerHTML = svg;
    $('f-book-qr-dl').onclick = () => {
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob([svg], { type: 'image/svg+xml' }));
      a.download = `bron-${String(tenant.slug || tenantId)}.svg`;
      document.body.appendChild(a);
      a.click();
      setTimeout(() => { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
    };
  }).catch(() => { const el = $('f-book-qr'); if (el) el.textContent = 'QR не загрузился — обновите страницу.'; });
}

async function downloadTableTents(tenantId, tenant, branding) {
  const btn = $('f-tents');
  const status = $('f-tents-status');
  const say = (text, cls = 'small muted') => { if (status) { status.className = cls; status.textContent = text; } };
  if (!btn) return;
  btn.disabled = true;
  say('Собираю столы…');
  try {
    const [tSnap, kSnap] = await Promise.all([
      getDocs(collection(state.db, 'tenants', tenantId, 'tables')),
      getDocs(collection(state.db, 'tenants', tenantId, 'tableKeys')),
    ]);
    const keys = {};
    kSnap.docs.forEach((d) => { const k = d.data().key; if (typeof k === 'string' && k) keys[d.id] = k; });
    const { tables, missing } = tentTables(tSnap.docs.map((d) => ({ id: d.id, ...d.data() })), keys);
    if (!tables.length) {
      say(tSnap.empty
        ? 'Столов пока нет: добавьте их на кассе (Админ → «Зал»), и здесь появятся тейбл-тенты.'
        : 'Касса ещё не выпустила коды столов: откройте на кассе Админ → «QR-коды столов» — коды появятся сами, потом скачайте PDF.', 'small error');
      return;
    }
    await import('./vendor/qr.js');
    let logo = null;
    if (branding && branding.logoUrl) {
      logo = await new Promise((resolve) => {
        const img = new Image();
        img.crossOrigin = 'anonymous';
        img.onload = () => resolve(img);
        img.onerror = () => resolve(null);
        // Логотип сети лежит под id сети: берём его из адреса /branding/<id>/logo.*.
        const owner = (/\/branding\/([A-Za-z0-9_-]{1,64})\/logo\./.exec(branding.logoUrl) || [])[1] || tenantId;
        img.src = `${SAAS_GATEWAY_URL}/brandingLogoFile?tenantId=${encodeURIComponent(owner)}&v=${Date.now()}`;
      });
    }
    const accent = (branding && branding.primaryColor) || '#B5652C';
    const pages = [];
    for (let i = 0; i < tables.length; i++) {
      say(`Рисую стол ${i + 1} из ${tables.length}…`);
      const t = tables[i];
      const url = tableTentUrl({ slug: tenant.slug, tenantId }, t.id, t.key);
      pages.push(await renderTentPage({ venue: tenant.name || 'Заведение', table: { name: t.name, url }, qr: window.ZQR.matrix(url), logo, accent }));
    }
    const pdf = buildImagePdf(pages, A4_MM, 'Table tents');
    const blobUrl = URL.createObjectURL(new Blob([pdf], { type: 'application/pdf' }));
    const a = document.createElement('a');
    a.href = blobUrl;
    a.download = `${String(tenant.name || 'Заведение').replace(/[\\/:*?"<>|]/g, ' ').trim()} — тейбл-тенты.pdf`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(blobUrl), 4000);
    const notes = [];
    if (branding && branding.logoUrl && !logo) notes.push('логотип не загрузился — листы без него');
    if (missing.length) notes.push(`без кода на кассе: ${missing.join(', ')} — откройте на кассе «QR-коды столов» и скачайте ещё раз`);
    say(`Готово: ${tables.length} ${tables.length === 1 ? 'лист' : tables.length < 5 ? 'листа' : 'листов'}. Файл — в папке «Загрузки».${notes.length ? ` Внимание: ${notes.join('; ')}.` : ''}`, notes.length ? 'small' : 'small');
  } catch (e) {
    say(`Не удалось собрать PDF: ${e.message || e}`, 'small error');
  } finally {
    btn.disabled = false;
  }
}

const BILL_TOBACCO_RE = /кальян|табак|никотин|hookah|shisha|снюс|вейп|сигар/i;
function sessionBill(session, excludeTobacco = true) {
  const items = Array.isArray(session.orderItems) ? session.orderItems : [];
  let total = 0;
  let promoBase = 0;
  for (const i of items) {
    const sum = (Number(i.price) || 0) * (Number(i.qty) || 0);
    total += sum;
    const restricted = i.menuItemId === 'zalpos_service' || (excludeTobacco && (i.noPromo === true || BILL_TOBACCO_RE.test(String(i.name || ''))));
    if (!restricted) promoBase += sum;
  }
  const discount = Number(session.discountPercent) || 0;
  return Math.round((total - (promoBase * discount) / 100) * 100) / 100;
}

// draw() кабинета перерисовывает вкладку на любой снапшот, а живые цифры
// «Обзора» меняются весь день. Без переноса введённого и фокуса формы
// (сотрудник, приглашение, согласие на автопродление) стирались бы посреди
// набора.
function renderKeepingInputs(root, html) {
  const saved = new Map();
  root.querySelectorAll('input[id], textarea[id], select[id]').forEach((el) => {
    if (el.type === 'file' || el.type === 'radio') return;
    saved.set(el.id, el.type === 'checkbox' ? el.checked : el.value);
  });
  const active = document.activeElement;
  const focusId = active && active.id && root.contains(active) ? active.id : '';
  let caret = null;
  try { caret = focusId ? [active.selectionStart, active.selectionEnd] : null; } catch (_) { /* select, checkbox */ }

  root.innerHTML = html;

  saved.forEach((value, id) => {
    const el = document.getElementById(id);
    if (!el || !root.contains(el)) return;
    if (el.type === 'checkbox') el.checked = value;
    else if (el.tagName === 'SELECT') {
      if (Array.from(el.options).some((o) => o.value === value)) el.value = value;
    } else el.value = value;
  });
  const focusEl = focusId ? document.getElementById(focusId) : null;
  if (focusEl && root.contains(focusEl)) {
    focusEl.focus();
    if (caret && caret[0] !== null) {
      try { focusEl.setSelectionRange(caret[0], caret[1]); } catch (_) { /* type=email/number */ }
    }
  }
}

async function rotateInviteCode(tenantId) {
  if (!(await uiConfirm('Обновить код приглашения? Прежний код перестанет работать на новых устройствах.'))) return;
  try {
    await setDoc(doc(state.db, 'tenants', tenantId, 'settings', 'deviceInvite'), {
      code: randomInviteCode(),
      rotatedAt: Timestamp.fromDate(new Date()),
    }, { merge: true });
    toast('Код обновлён');
  } catch (e) {
    toast(`Не удалось обновить код: ${e?.message || e}`);
  }
}

async function toggleAutorenew(tenantId, cancel, chainId) {
  // Отмену подтверждаем через prompt() и заодно спрашиваем причину:
  // null — нажали «Отмена», пустая строка — причину не написали.
  let reason = '';
  if (cancel) {
    const input = (await uiPrompt(
      'Отключить автопродление? Заведение продолжит работать до конца уже оплаченного периода, ' +
      'дальше касса будет заблокирована, если не оплатить вручную.\n\n' +
      'Подскажите, пожалуйста, почему уходите (необязательно) — это поможет нам стать лучше:'
    ));
    if (input === null) return;
    reason = input.trim();
  } else if (!(await uiConfirm('Возобновить автопродление? В конце периода спишется оплата сохранённым способом.'))) {
    return;
  }
  const btn = $('f-toggle-autorenew');
  const errEl = $('f-toggle-autorenew-error');
  if (errEl) errEl.textContent = '';
  if (btn) btn.disabled = true;
  try {
    // В subscriptions клиенту писать нельзя — только через saas-gateway.
    await callSaasGateway(
      cancel ? 'cancelSubscription' : 'resumeSubscription',
      cancel ? { tenantId, chainId, reason } : { tenantId, chainId }
    );
    toast(cancel ? 'Автопродление отключено' : 'Автопродление возобновлено');
  } catch (e) {
    if (errEl) errEl.textContent = `Не удалось изменить автопродление: ${e?.message || e}`;
    if (btn) btn.disabled = false;
  }
}

async function changeMemberRole(tenantId, memberUid, role) {
  try {
    // Правила пускают эту запись, только если и старая, и новая роль —
    // manager/employee: до admin/owner отсюда не повысить.
    await updateDoc(doc(state.db, 'tenantMembers', `${tenantId}_${memberUid}`), { role });
    toast('Роль изменена');
  } catch (e) {
    toast(`Не удалось изменить роль: ${e?.message || e}`);
  }
}

// Зеркало членства в сети (chainMembers): по нему правила пускают к общей
// лояльности сети — гостям и бонусам всех точек. Без синхронизации
// отключённый или удалённый из точки сотрудник (или планшет) продолжал
// видеть гостей сети. Если у человека есть активное членство в другой
// точке этой сети, доступ к сети не трогаем.
async function syncChainMember(chainId, tenantId, memberUid, status) {
  if (!chainId) return;
  const ref = doc(state.db, 'chainMembers', `${chainId}_${memberUid}`);
  try {
    if (status !== 'active') {
      for (const t of state.tenants.filter((x) => x.chainId === chainId && x.id !== tenantId)) {
        try {
          const m = await getDoc(doc(state.db, 'tenantMembers', `${t.id}_${memberUid}`));
          if (m.exists() && m.data().status === 'active') return;
        } catch (_) {
          // Нет записи в этой точке — правила не отдают несуществующий документ.
        }
      }
    }
    if (status === null) await deleteDoc(ref);
    else await updateDoc(ref, { status });
  } catch (e) {
    // Записи в сети нет (планшет заведёт её сам при запуске) — нечего менять.
    console.warn('chainMembers sync:', e?.message || e);
  }
}

async function toggleMemberStatus(tenantId, memberUid, isActive, chainId) {
  try {
    const status = isActive ? 'inactive' : 'active';
    await updateDoc(doc(state.db, 'tenantMembers', `${tenantId}_${memberUid}`), { status });
    await syncChainMember(chainId, tenantId, memberUid, status);
    toast(isActive ? 'Доступ отключён' : 'Доступ включён');
  } catch (e) {
    toast(`Не удалось изменить доступ: ${e?.message || e}`);
  }
}

// «Отключить» оставляет запись в списке, а через заведение проходит много
// планшетов — «Удалить» убирает её совсем.
async function deleteMember(tenantId, memberUid, isDevice, label, chainId) {
  if (!(await uiConfirm(`Удалить «${label}» из команды безвозвратно? Отменить нельзя — для устройства понадобится заново присоединяться по коду приглашения.`))) return;
  try {
    await deleteDoc(doc(state.db, 'tenantMembers', `${tenantId}_${memberUid}`));
    if (isDevice) {
      // Без удаления devices/{uid} планшет при следующем запуске сам вернёт
      // себе членство: правила пускают самоприсоединение, пока он есть.
      await deleteDoc(doc(state.db, 'tenants', tenantId, 'devices', memberUid));
    }
    await syncChainMember(chainId, tenantId, memberUid, null);
    toast('Удалено');
  } catch (e) {
    toast(`Не удалось удалить: ${e?.message || e}`);
  }
}

// У точки сети брендинг пишется в сеть: гости читают chains/{chainId}/branding.
async function writeBrandingConfig(tenantId, payload, chainId) {
  const ref = chainId
    ? doc(state.db, 'chains', chainId, 'branding', 'config')
    : doc(state.db, 'tenants', tenantId, 'branding', 'config');
  await setDoc(ref, payload, { merge: true });
}

// Поля цветов одинаковые в онбординге и во вкладке «Брендинг».
const BRANDING_COLOR_FIELD_IDS = ['f-color-primary', 'f-color-secondary', 'f-color-button', 'f-color-bg', 'f-color-text'];

function applyPaletteToColorInputs(palette) {
  const fields = {
    'f-color-primary': palette.primaryColor,
    'f-color-secondary': palette.secondaryColor,
    'f-color-button': palette.buttonColor,
    'f-color-bg': palette.backgroundColor,
    'f-color-text': palette.textColor,
  };
  Object.entries(fields).forEach(([id, value]) => {
    const input = $(id);
    if (!input) return;
    input.value = value;
    const hexEl = $(`${id}-hex`);
    if (hexEl) hexEl.textContent = value;
  });
  updateBrandPreview();
}

// Предпросмотр меняется вместе с пикерами, чтобы нечитаемое сочетание было
// видно до сохранения.
function updateBrandPreview() {
  const preview = $('f-brand-preview');
  const title = $('f-preview-title');
  const btn = $('f-preview-btn');
  const warning = $('f-contrast-warning');
  if (!preview || !title || !btn) return;

  const bg = $('f-color-bg')?.value || PREMIUM_PALETTES[0].backgroundColor;
  const text = $('f-color-text')?.value || PREMIUM_PALETTES[0].textColor;
  const button = $('f-color-button')?.value || PREMIUM_PALETTES[0].buttonColor;
  const name = $('f-brand-name')?.value || 'ZalPOS';

  preview.style.background = bg;
  title.style.color = text;
  title.textContent = name;
  btn.style.background = button;
  btn.style.color = text;

  // Порог 3:1, как в lib/theme/app_theme.dart: приложение само откатится на
  // цвета по умолчанию, здесь просто предупреждаем до сохранения.
  if (warning) {
    warning.textContent = contrastRatio(bg, text) < 3.0
      ? 'Фон и текст слишком похожи — на планшете в зале приложение применит цвета темы по умолчанию вместо этой пары.'
      : '';
  }
}

// ---------- ПАРТНЁРСКАЯ ПРОГРАММА (кабинет менеджера) ----------
//
// Менеджер приводит заведения: личная ссылка zalpos.ru/?p=КОД или
// приглашение по почте (с согласием получателя — ст. 18 38-ФЗ). Новый
// владелец закрепляется за ним, а с оплат подписки начисляется процент
// после налога и комиссии платёжной системы (saas-gateway/partners.js).

// Код ссылки и приглашение запоминаем на 30 дней: человек может
// зарегистрироваться не сразу после перехода.
const PARTNER_REF_KEY = 'zalpos-partner-ref';
const PARTNER_REF_TTL_MS = 30 * 24 * 3600 * 1000;

/** Кабинет · «Оплата» → «Приведи коллегу»: ссылка и итоги. */
async function loadVenueReferral(tenantId) {
  const box = $('f-vref');
  if (!box) return;
  let d;
  try {
    d = (await callSaasGateway('venueReferral', { tenantId })).data;
  } catch (e) {
    box.innerHTML = '';
    return;
  }
  const el = $('f-vref');
  if (!el) return;
  el.innerHTML = `
    <h2>Приведи коллегу</h2>
    <div class="card">
      <p style="margin-top:0">Пригласите знакомое заведение: после его первой оплаты подписки вы получите <b>${d.bonusDays} бесплатных дней</b>. До ${d.maxMonths} месяцев.</p>
      <div class="row" style="gap:8px;align-items:center;flex-wrap:wrap">
        <input id="f-vref-link" readonly value="${esc(d.link)}" style="flex:1;min-width:220px">
        <button class="btn btn-primary" id="f-vref-copy" style="width:auto">Скопировать ссылку</button>
      </div>
      <p class="small muted" style="margin:10px 0 0">Пришли по ссылке: ${d.invited} · оплатили: ${d.paid} · получено месяцев: ${d.monthsEarned} из ${d.maxMonths}.
      <a href="#/referral-terms" target="_blank" rel="noopener">Условия</a></p>
    </div>`;
  const copy = el.querySelector('#f-vref-copy');
  if (copy) copy.onclick = async () => {
    try { await navigator.clipboard.writeText(d.link); toast('Ссылка скопирована'); } catch (_) { $('f-vref-link').select(); }
  };
}

// «Приведи коллегу»: zalpos.ru/?v=КОД — заведение пригласило заведение.
// Запоминаем на 30 дней, отдаём серверу при создании заведения или сети.
const VENUE_REF_KEY = 'zalpos-venue-ref';
function captureVenueRef(params) {
  const v = (params.get('v') || '').toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 12);
  if (!/^[A-Z2-9]{8}$/.test(v)) return false;
  try { localStorage.setItem(VENUE_REF_KEY, JSON.stringify({ code: v, at: Date.now() })); } catch (_) {}
  return true;
}
function venueRefBody() {
  try {
    const r = JSON.parse(localStorage.getItem(VENUE_REF_KEY) || 'null');
    return r && r.code && Date.now() - (r.at || 0) <= PARTNER_REF_TTL_MS ? { venueRef: r.code } : {};
  } catch (_) {
    return {};
  }
}

function capturePartnerRef() {
  let params;
  try { params = new URLSearchParams(location.search); } catch (_) { return; }
  if (captureVenueRef(params)) {
    params.delete('v');
    const rest = params.toString();
    history.replaceState(null, '', `${location.pathname}${rest ? `?${rest}` : ''}${location.hash}`);
  }
  const code = (params.get('p') || '').replace(/[^A-Za-z0-9]/g, '').slice(0, 20);
  const invite = /^[a-f0-9]{32}$/.test(params.get('invite') || '') ? params.get('invite') : '';
  if (!code && !invite) return;
  try {
    const prev = JSON.parse(localStorage.getItem(PARTNER_REF_KEY) || 'null') || {};
    localStorage.setItem(PARTNER_REF_KEY, JSON.stringify({ code: code || prev.code || '', invite: invite || prev.invite || '', at: Date.now() }));
  } catch (_) { /* приватный режим — без закрепления */ }
  // Чистый адрес: код не уходит дальше в пересылаемые ссылки и закладки.
  params.delete('p');
  params.delete('invite');
  const rest = params.toString();
  history.replaceState(null, '', `${location.pathname}${rest ? `?${rest}` : ''}${location.hash}`);
  if (invite) {
    callSaasGateway('partnerInviteInfo', { invite }).then((r) => {
      if (!r.data.ok) return;
      try {
        const ref = JSON.parse(localStorage.getItem(PARTNER_REF_KEY) || 'null') || {};
        localStorage.setItem(PARTNER_REF_KEY, JSON.stringify({ ...ref, code: ref.code || r.data.code || '', email: r.data.email, at: Date.now() }));
      } catch (_) {}
      const el = document.getElementById('f-email');
      if (el && !el.value) el.value = r.data.email;
    }).catch(() => {});
  }
}

// ---------- МИНИ-ПРИЛОЖЕНИЕ TELEGRAM ----------
// Бот менеджеров открывает https://zalpos.ru/?tgapp=1; Telegram кладёт
// подписанные данные в адрес (#tgWebAppData=…). Сервер проверяет подпись и
// выдаёт вход для менеджера, к которому привязан этот Telegram.
const TG_INIT_KEY = 'zalpos-tg-init';

function captureTelegramApp() {
  let init = '';
  try { init = new URLSearchParams(location.hash.slice(1)).get('tgWebAppData') || ''; } catch (_) {}
  if (!init) init = window.Telegram?.WebApp?.initData || '';
  if (init) { try { sessionStorage.setItem(TG_INIT_KEY, init); } catch (_) {} } else {
    try { init = sessionStorage.getItem(TG_INIT_KEY) || ''; } catch (_) {}
  }
  let params;
  try { params = new URLSearchParams(location.search); } catch (_) { params = new URLSearchParams(); }
  const fromBot = params.get('tgapp') === '1';
  if (!init && !fromBot) return;
  state.tgInit = init;
  document.documentElement.classList.add('tg-app');
  params.delete('tgapp');
  const rest = params.toString();
  const hash = location.hash.includes('tgWebApp') || !location.hash || location.hash === '#/' ? '#/partner' : location.hash;
  history.replaceState(null, '', `${location.pathname}${rest ? `?${rest}` : ''}${hash}`);
}

async function telegramLogin() {
  try {
    const r = await callSaasGateway('partnerTgAuth', { initData: state.tgInit });
    await signInWithCustomToken(state.auth, r.data.token);
  } catch (e) {
    state.tgError = e?.message || String(e);
    toast(`${state.tgError}`);
    route();
  }
}

/** Для createTenant/createChain: кто привёл владельца (если не старше 30 дней). */
function partnerRefBody() {
  try {
    const ref = JSON.parse(localStorage.getItem(PARTNER_REF_KEY) || 'null');
    if (!ref || Date.now() - (ref.at || 0) > PARTNER_REF_TTL_MS) return venueRefBody();
    return { ...(ref.code ? { partnerCode: ref.code } : {}), ...(ref.invite ? { partnerInvite: ref.invite } : {}), ...venueRefBody() };
  } catch (_) {
    return venueRefBody();
  }
}

function partnerRefEmail() {
  try {
    const ref = JSON.parse(localStorage.getItem(PARTNER_REF_KEY) || 'null');
    return ref && Date.now() - (ref.at || 0) <= PARTNER_REF_TTL_MS ? ref.email || '' : '';
  } catch (_) {
    return '';
  }
}

function forgetPartnerRef() {
  try { localStorage.removeItem(PARTNER_REF_KEY); localStorage.removeItem(VENUE_REF_KEY); } catch (_) {}
}

/** Вошедший — менеджер программы? (фоном после входа) */
// partnerMe — один запрос на вход: его ждут и checkPartner, и кабинет
// менеджера (в Telegram через VPN каждый лишний запрос — заметная пауза).
let partnerMeShared = null;
function partnerMeOnce() {
  if (!partnerMeShared || partnerMeShared.uid !== state.uid || Date.now() - partnerMeShared.at > 30000) {
    const p = callSaasGateway('partnerMe', {});
    partnerMeShared = { uid: state.uid, at: Date.now(), p };
    p.catch(() => { partnerMeShared = null; });
  }
  return partnerMeShared.p;
}

async function checkPartner() {
  const uid = state.uid;
  try {
    const r = await partnerMeOnce();
    if (state.uid !== uid) return;
    const was = !!state.partner;
    state.partner = r.data.partner || null;
    if (!!state.partner !== was && (location.hash === '#/partner' || !state.tenants.length)) route();
  } catch (_) { /* сервер недоступен — кабинет менеджера откроется позже */ }
}

const fmtMoney = (n) => {
  const v = Math.round((Number(n) || 0) * 100) / 100;
  const digits = Number.isInteger(v) ? 0 : 2;
  return `${v.toLocaleString('ru-RU', { minimumFractionDigits: digits, maximumFractionDigits: digits })} ₽`;
};
const fmtDay = (ms) => (ms ? new Date(ms).toLocaleDateString('ru-RU') : '—');

const PARTNER_INVITE_STATUS = {
  sent: ['Отправлено', 'var(--muted)'],
  registered: ['Зарегистрировано', 'var(--success)'],
  expired: ['Срок истёк', 'var(--muted)'],
  optedOut: ['Отказ от писем', 'var(--danger)'],
};

function screenPartner() {
  markScreen();
  screenEl().innerHTML = `<div class="brand">ZalPOS</div><div class="spinner"></div>`;
  let data = null;
  let error = '';
  let sending = false;

  const load = async () => {
    try {
      // Сводка и настройки — параллельно, partnerMe — тот же, что при входе.
      // Повторная загрузка (после действий) — свежий partnerMe.
      const [dash, meRes] = await Promise.all([callSaasGateway('partnerDashboard', {}), data ? callSaasGateway('partnerMe', {}) : partnerMeOnce()]);
      data = dash.data;
      const me = meRes.data;
      data.settings = me.settings;
      data.bot = me.bot;
      error = '';
    } catch (e) {
      error = e?.message || String(e);
    }
    draw();
  };

  let tab = 'invite';
  let editDetails = false;
  // Поддержка менеджеров: один диалог со специалистом (saas-gateway/support-bot.js).
  const sup = { loaded: false, started: false, messages: [], waiting: false, closed: false, error: '' };
  let supTimer = null;
  const loadSupport = async () => {
    try {
      const r = (await callSaasGateway('supportPartnerMessages', {})).data;
      Object.assign(sup, { loaded: true, started: !!r.started, messages: r.messages || [], waiting: !!r.waitingHuman, closed: !!r.closed, error: '' });
    } catch (e) {
      Object.assign(sup, { loaded: true, error: e?.message || String(e) });
    }
    if (tab === 'support' && location.hash === '#/partner') draw();
  };
  const openSupport = () => {
    tab = 'support';
    draw();
    loadSupport();
    if (!supTimer) {
      supTimer = setInterval(() => { if (tab === 'support' && document.visibilityState === 'visible') loadSupport(); }, 10000);
      sub(() => { clearInterval(supTimer); supTimer = null; });
    }
    setTimeout(() => document.querySelector('.pt-tabs')?.scrollIntoView({ behavior: 'smooth', block: 'start' }), 50);
  };

  const greeting = () => {
    const h = new Date().getHours();
    return h < 5 ? 'Доброй ночи' : h < 12 ? 'Доброе утро' : h < 18 ? 'Добрый день' : 'Добрый вечер';
  };

  const shell = (p, inner) => `
    <header class="pt-top">
      <div class="pt-brand"><span class="pt-mark">◆</span> ZalPOS <span class="pt-brand-sub">для партнёров</span></div>
      <div class="pt-top-right">
        ${state.tenants.length ? '<a href="#/" class="pt-top-link">Кабинет заведения</a>' : ''}
        ${p ? `<button type="button" class="btn btn-ghost pt-out pt-help" id="f-partner-help">${navIconHtml('chat')}<span>Поддержка</span></button>` : ''}
        <button type="button" class="btn btn-ghost pt-out" id="f-partner-signout">${navIconHtml('logout')}<span>Выйти</span></button>
      </div>
    </header>
    ${inner}
    <footer class="site-footer pt-site-foot">${siteFooterHtml({
      top: `<span class="small muted">${p ? esc(p.termsEdition) : ''}</span>`,
      extraDocs: '<a href="#/partner-terms" target="_blank" rel="noopener">Правила партнёрской программы</a>',
    })}</footer>`;

  const draw = () => {
    if (location.hash !== '#/partner' && state.tenants.length) return;
    screenEl().classList.add('partner-page');
    if (error && !data) {
      screenEl().innerHTML = shell(null, `<div class="card pt-empty"><p class="small" style="margin:0">${esc(error)}</p>
        <button class="btn btn-ghost" id="f-partner-retry" style="width:auto;margin-top:12px">Обновить</button></div>`);
      bind();
      return;
    }
    if (!data) return;
    const p = data.partner;
    const s = data.summary;
    const st = data.settings || {};
    const firstName = (p.name || '').trim().split(/\s+/)[0] || '';
    const hello = `
      <div class="dash-hero">
        <div class="dash-date">${esc(new Date().toLocaleDateString('ru-RU', { weekday: 'long', day: 'numeric', month: 'long' }))}</div>
        <div class="dash-greeting">${greeting()}${firstName ? `, <em>${esc(firstName)}</em>` : ''}</div>
      </div>`;
    if (!p.termsAcceptedAt) {
      screenEl().innerHTML = shell(p, `${hello}
        <div class="card pt-terms">
          <div class="pt-kicker">Шаг 1 из 1</div>
          <h2 class="pt-h">Правила партнёрской программы</h2>
          <p class="small">Вы приводите в ZalPOS новые заведения и получаете <b>${esc(String(p.percent))}%</b> с их оплат подписки после налога и комиссии платёжной системы${p.months ? ` в течение ${p.months} мес. после регистрации клиента` : ''}.</p>
          <ul class="pt-list small">
            <li>Приглашение по почте — только тем, кто согласился его получить (закон о рекламе). В письме будут ваше имя и ссылка для отказа.</li>
            <li>Не обещайте клиентам условий, которых нет в тарифах ZalPOS.</li>
            <li>Данные клиентов не передавайте третьим лицам: после регистрации вы видите только название заведения, тариф и суммы.</li>
            <li>Клиент закрепляется за тем, кто пригласил первым; уже работающих клиентов закрепить нельзя.</li>
          </ul>
          <p class="small"><a href="#/partner-terms" target="_blank" rel="noopener">Полный текст правил</a> · ${esc(p.termsEdition)}</p>
          <label class="row small pt-check"><input type="checkbox" id="f-partner-terms"> <span>Принимаю правила партнёрской программы ZalPOS</span></label>
          <button class="btn btn-primary" id="f-partner-accept">Начать работу</button>
        </div>`);
      bind();
      return;
    }

    const live = data.accruals.filter((a) => a.status !== 'reversed');
    const monthStart = new Date(new Date().getFullYear(), new Date().getMonth(), 1).getTime();
    const thisMonth = live.filter((a) => a.paidAt >= monthStart).reduce((sum, a) => sum + a.amount, 0);
    const activeInvites = data.invites.filter((x) => x.status === 'sent').length;
    const termText = p.months ? `${p.months} мес. с регистрации клиента` : 'пока клиент платит';
    const stopped = p.status !== 'active';

    const hero = `
      <div class="card venue-card pt-hero">
        <div class="venue-kicker">Доступно к выплате</div>
        <div class="pt-hero-sum">${fmtMoney(s.available || 0)}</div>
        <div class="pt-hero-sub">${[
          s.hold > 0 ? `ждут ${s.holdDays} дн. после оплаты: ${fmtMoney(s.hold)}` : '',
          s.requested > 0 ? `в запросе: ${fmtMoney(s.requested)}` : '',
          `начислено всего ${fmtMoney(s.total)}`, `выплачено ${fmtMoney(s.paid)}`,
        ].filter(Boolean).join(' · ')}</div>
        ${payoutAction()}
        <div class="venue-chips">
          <span class="venue-chip ${stopped ? 'bad' : ''}"><i></i>${stopped ? 'Приостановлено' : 'Активно'}</span>
          <span class="venue-chip">Ставка ${esc(String(p.percent))}%</span>
          <span class="venue-chip">${esc(termText)}</span>
          <span class="venue-chip">${esc(capitalize(p.taxStatusLabel || ''))}</span>
        </div>
        <div class="pt-hero-note">Процент — от каждой оплаты клиента после налога ${esc(String(st.taxPct ?? 6))}% и комиссии платёжной системы. Начисление можно запросить через ${esc(String(s.holdDays ?? 14))} дн. после оплаты (на случай возврата), от ${fmtMoney(s.payoutMin ?? 1000)}.</div>
      </div>`;
    function payoutAction() {
      const r = data.request;
      if (r) {
        return `<div class="pt-pay-req"><span>⏳ Запрос на ${fmtMoney(r.net)} отправлен ${fmtDay(r.requestedAt)} — деньги придут на ${esc(r.details)} до ${fmtDay(r.payBy)}</span>
          <button type="button" class="pt-link-renew" id="f-partner-pay-cancel">Отменить запрос</button></div>`;
      }
      if (stopped) return '';
      if (!p.payoutDetails) return `<button type="button" class="btn pt-pay-btn" data-ptab-go="pay">Указать реквизиты для выплат</button>`;
      if (s.statusOk === false) return '<div class="pt-hero-note" style="margin-top:12px">Выплаты — только самозанятым и ИП. Оформите самозанятость в «Мой налог» (5 минут) или ИП и напишите администратору ZalPOS: он сменит статус, и запросы откроются.</div>';
      if (!s.canRequest) return '';
      return `<button type="button" class="btn pt-pay-btn" id="f-partner-pay">Запросить ${fmtMoney(s.calc.net)}</button>`;
    }
    const stat = (icon, value, label, money = false) => `
      <div class="card live-stat"><div class="live-stat-head">${navIconHtml(icon)}</div>
        <div class="live-stat-value${money ? ' pt-money' : ''}">${value}</div><div class="live-stat-label">${label}</div></div>`;
    const stats = `
      <div class="live-stats-grid">
        ${stat('users', s.clients, 'Клиентов закреплено')}
        ${stat('bell', activeInvites, 'Приглашений ждут ответа')}
        ${stat('card', live.length, 'Оплат от клиентов')}
        ${stat('gem', fmtMoney(thisMonth), 'Доход в этом месяце', true)}
      </div>`;
    const linkCard = `
      <div class="card pt-link">
        <div class="pt-link-head">
          <div><div class="pt-kicker">Ваша ссылка</div><div class="small muted">Кто зарегистрируется по ней в течение 30 дней после перехода — ваш клиент. 30 дней считаются от последнего перехода: перешлите ссылку ещё раз — и отсчёт начнётся заново.</div></div>
        </div>
        <div class="pt-link-row">
          <input id="f-partner-link" readonly value="${esc(p.link)}" aria-label="Ваша ссылка">
          <button class="btn btn-primary" id="f-partner-copy">Скопировать</button>
          ${navigator.share ? '<button class="btn btn-ghost" id="f-partner-share">Поделиться</button>' : ''}
        </div>
        <button type="button" class="pt-link-renew" id="f-partner-renew">↻ Создать новую ссылку</button>
      </div>`;
    const steps = !s.clients ? `
      <div class="pt-steps">
        ${[['1', 'Отправьте ссылку или приглашение', 'Владельцу кафе, бара или кальянной — в мессенджере или по почте.'],
          ['2', 'Клиент регистрируется', 'По вашей ссылке или из письма-приглашения — и сразу закрепляется за вами.'],
          ['3', 'Вы получаете процент', `${esc(String(p.percent))}% с каждой его оплаты подписки — ${esc(termText)}.`]].map(([n, t, d]) => `
          <div class="pt-step"><span class="pt-step-n">${n}</span><div><b>${t}</b><span>${d}</span></div></div>`).join('')}
      </div>` : '';

    const tabs = [
      ['invite', 'Пригласить'],
      ['clients', `Клиенты${data.clients.length ? ` · ${data.clients.length}` : ''}`],
      ['money', 'Начисления'],
      ['pay', `Выплаты${data.payouts.some((x) => x.needReceipt) ? ' · нужен чек' : ''}`],
      ['invites', `Приглашения${data.invites.length ? ` · ${data.invites.length}` : ''}`],
      ['support', `Поддержка${sup.waiting ? ' · ждём ответ' : ''}`],
    ];
    const empty = (t) => `<p class="small muted pt-empty-text">${t}</p>`;
    const accrualBadge = (a) => {
      if (a.status === 'reversed') return '<span class="pt-badge off">снято — возврат</span>';
      if (a.clawback) return '<span class="pt-badge bad">удержание за возврат</span>';
      if (a.paidOut) return '<span class="pt-badge ok">выплачено</span>';
      if (a.requested) return '<span class="pt-badge wait">в запросе</span>';
      if (a.availableAt && a.availableAt > Date.now()) return `<span class="pt-badge off">доступно с ${fmtDay(a.availableAt)}</span>`;
      return '<span class="pt-badge wait">можно запросить</span>';
    };
    const actMonths = () => {
      const set = new Set(data.accruals.map((a) => { const d = new Date(a.paidAt); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}`; }));
      set.add(prevMonthIso());
      return [...set].sort().reverse().slice(0, 12);
    };
    const monthLabel = (m) => { const [y, mm] = m.split('-').map(Number); return new Date(y, mm - 1, 1).toLocaleDateString('ru-RU', { month: 'long', year: 'numeric' }); };
    const payPanel = () => `
      <div class="card">
        <div class="pt-kicker">Реквизиты для перевода</div>
        ${state.tgInit ? `${p.payoutDetails ? `<p class="small" style="margin:8px 0">${esc(p.payoutDetails)}</p>` : ''}<p class="small muted" style="margin:8px 0 0">Указать или изменить реквизиты можно только после входа по паролю — откройте zalpos.ru/#/partner в браузере. Так никто не перенаправит ваши выплаты, даже получив доступ к Telegram.</p>` : p.payoutDetails && !editDetails ? `<p class="small" style="margin:8px 0">${esc(p.payoutDetails)}</p><button type="button" class="pt-link-renew" id="f-partner-details-edit">Изменить реквизиты</button>` : `
          <p class="small muted" style="margin:6px 0 12px">Перевод по СБП на ваш номер. ФИО и ИНН — получателя (ваши): ${p.taxStatus === 'ip' ? 'ИНН вашего ИП.' : 'по ИНН проверяется статус самозанятого, на выплату вы оформляете чек в «Мой налог».'}</p>
          <label class="field"><span>Телефон для СБП</span><input id="f-pd-phone" type="tel" inputmode="tel" autocomplete="tel" placeholder="+7 900 123-45-67"></label>
          <label class="field"><span>Банк</span><input id="f-pd-bank" maxlength="60" placeholder="Сбербанк"></label>
          <label class="field"><span>ФИО полностью</span><input id="f-pd-name" maxlength="120" autocomplete="name" placeholder="Петрова Анна Сергеевна"></label>
          <label class="field"><span>ИНН (12 цифр)</span><input id="f-pd-inn" inputmode="numeric" maxlength="12" placeholder="500100732259"></label>
          <div class="row" style="gap:12px;flex-wrap:wrap;align-items:center"><button class="btn btn-primary" id="f-partner-details-save" style="width:auto">Сохранить</button>
          ${p.payoutDetails ? '<button type="button" class="pt-link-renew" id="f-partner-details-cancel" style="margin:0">Отмена</button>' : ''}</div>
          <p class="small muted" style="margin:10px 0 0">Реквизиты хранятся в зашифрованном виде на сервере в России и нужны только для перевода.</p>`}
      </div>
      <div class="card">
        <div class="pt-kicker">Акт за месяц</div>
        <p class="small muted" style="margin:6px 0 10px">По договору раз в месяц подписываем акт об оказанных услугах — в нём все оплаты ваших клиентов за месяц и вознаграждение.</p>
        <div class="row" style="gap:8px;flex-wrap:wrap"><select id="f-pa-month" style="width:auto;margin:0">${actMonths().map((m) => `<option value="${m}">${esc(monthLabel(m))}</option>`).join('')}</select>
          <button class="btn btn-ghost" id="f-partner-act" style="width:auto">Скачать акт</button></div>
      </div>
      <h2 class="pt-sub">История выплат</h2>
      <div class="card pt-rows">${data.payouts.length ? data.payouts.map((x) => `
        <div class="pt-pay-item">
          <div class="pt-row"><div class="pt-row-main"><b>${fmtDay(x.paidAt)}</b>
              <span class="small muted">${x.ndfl ? `начислено ${fmtMoney(x.amount)}, НДФЛ ${fmtMoney(x.ndfl)}` : ''}${x.ndfl && x.note ? ' · ' : ''}${x.note ? esc(x.note) : ''}</span></div>
            <div class="pt-row-side"><b>${fmtMoney(x.net)}</b>${x.receiptUrl ? `<span class="small"><a href="${esc(x.receiptUrl)}" target="_blank" rel="noopener">чек</a> ✓</span>` : ''}${x.receivedAt ? '<span class="small muted">получено ✓</span>' : ''}</div></div>
          ${!x.receivedAt ? `<div class="row small" style="gap:14px;padding:0 0 12px;flex-wrap:wrap;align-items:center">${x.notReceivedAt ? '<span style="color:var(--danger)">Вы сообщили, что деньги не пришли — администратор проверяет.</span>' : '<span class="muted">Деньги пришли?</span>'}
            <button type="button" class="pt-link-renew f-pc" data-id="${esc(x.id)}" data-got="1" style="margin:0">✅ Да, пришли</button>
            ${x.notReceivedAt ? '' : `<button type="button" class="pt-link-renew f-pc" data-id="${esc(x.id)}" style="margin:0">❌ Не пришли</button>`}</div>` : ''}
          ${x.needReceipt ? `<div class="pt-receipt"><span class="small" style="color:var(--warning)">Нужен чек в «Мой налог» на ${fmtMoney(x.amount)} — до ${fmtDay(x.receiptDue)}. В приложении: чек → «Поделиться» → скопируйте ссылку.</span>
            <div class="row" style="gap:8px;margin-top:6px"><input class="grow f-pr-url" data-id="${esc(x.id)}" placeholder="https://lknpd.nalog.ru/api/v1/receipt/…" style="margin:0;min-width:0"><button class="btn btn-ghost f-pr-save" data-id="${esc(x.id)}" style="width:auto">Прикрепить</button></div></div>` : ''}
        </div>`).join('') : empty('Выплат пока не было. Когда сумма к выплате достигнет минимальной, нажмите «Запросить» вверху страницы или в Telegram-боте.')}</div>`;
    const supportPanel = () => `
      <div class="card pt-sup">
        <div class="pt-kicker">Поддержка менеджеров</div>
        <p class="small muted" style="margin:6px 0 12px">Выплаты, договор, чеки, клиенты — отвечает специалист ZalPOS, обычно в течение рабочего дня. Ответ придёт сюда и в Telegram-бот.</p>
        ${!sup.loaded ? '<div class="spinner"></div>' : sup.error ? `<p class="small" style="color:var(--danger)">${esc(sup.error)}</p>` : `
          <div class="pt-sup-list" id="pt-sup-list">${sup.messages.length ? sup.messages.map((m) => `
            <div class="pt-sup-msg ${m.role === 'you' ? 'you' : 'staff'}"><div class="pt-sup-who">${m.role === 'you' ? 'Вы' : `Поддержка ZalPOS${m.name ? ` · ${esc(m.name)}` : ''}`} · ${m.at ? new Date(m.at).toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : ''}</div><div class="pt-sup-text">${esc(m.text)}</div></div>`).join('')
            : '<p class="small muted" style="margin:0">Сообщений пока нет — задайте вопрос ниже.</p>'}</div>
          ${sup.waiting ? '<p class="small muted" style="margin:8px 0 0">⏳ Вопрос у специалиста — ответ придёт сюда и в Telegram.</p>' : ''}`}
        <label class="field" style="margin-top:12px"><span>Ваш вопрос</span><textarea id="f-pt-sup-text" rows="3" maxlength="4000" placeholder="Например: когда придёт выплата по запросу от 24.10?"></textarea></label>
        ${sup.loaded && !sup.started ? `<label class="consent-row"><input type="checkbox" id="f-pt-sup-consent">
          <span class="consent-text"><span>Согласен на обработку данных обращения</span>
          <span class="small muted">Обращение хранится на сервере в России; в рабочий чат поддержки уходит без вашего имени и почты, телефоны, почты, ИНН и номера карт в тексте скрываются автоматически. Не пишите пароли и коды из СМС. <a href="#/legal/privacy" target="_blank" rel="noopener" class="nowrap">Политика конфиденциальности</a></span></span></label>` : ''}
        <button class="btn btn-primary" id="f-pt-sup-send" style="width:auto">Отправить</button>
      </div>`;
    const panels = {
      invite: `
        <div class="card">
          <label class="field"><span>Почта владельца заведения</span><input id="f-partner-email" type="email" placeholder="owner@cafe.ru" autocomplete="off"${stopped ? ' disabled' : ''}></label>
          <label class="field"><span>Название заведения (необязательно)</span><input id="f-partner-venue" maxlength="80" placeholder="Кафе «Лето»"${stopped ? ' disabled' : ''}></label>
          <label class="row small pt-check"><input type="checkbox" id="f-partner-consent"${stopped ? ' disabled' : ''}> <span>Владелец этой почты согласился получить от ZalPOS письмо-приглашение</span></label>
          <button class="btn btn-primary" id="f-partner-invite"${sending || stopped ? ' disabled' : ''}>${sending ? 'Отправляю…' : 'Отправить приглашение'}</button>
          <p class="small muted" style="margin:12px 0 0">Письмо придёт от ZalPOS с вашим именем и кнопкой регистрации, действует 30 дней. Если заведение уже пригласил другой менеджер или у почты есть аккаунт ZalPOS, письмо не отправится.</p>
        </div>`,
      clients: `<div class="card pt-rows">${data.clients.length ? data.clients.map((c) => `
          <div class="pt-row">
            <div class="pt-row-main"><b>${esc(c.venueName)}</b>
              <span class="small muted">${c.planName ? `${esc(c.planName)} · ` : ''}с ${fmtDay(c.attachedAt)} · ${c.source === 'invite' ? 'по приглашению' : 'по ссылке'}${c.paidUntil ? ` · оплачено до ${fmtDay(c.paidUntil)}` : ''}</span></div>
            <div class="pt-row-side"><b>${fmtMoney(c.income)}</b><span class="small muted">${c.payments ? `${c.payments} ${plural(c.payments, 'оплата', 'оплаты', 'оплат')} · ${fmtMoney(c.paid)}` : 'оплат ещё не было'}</span></div>
          </div>`).join('') : empty('Пока нет закреплённых клиентов. Отправьте ссылку или приглашение — клиент появится здесь сразу после регистрации.')}</div>`,
      money: `<div class="card pt-rows">${data.accruals.length ? data.accruals.slice(0, 100).map((a) => `
          <div class="pt-row${a.status === 'reversed' ? ' pt-row-off' : ''}">
            <div class="pt-row-main"><b>${esc(a.venueName || 'Клиент')}</b>
              <span class="small muted">${fmtDay(a.paidAt)} · оплата ${fmtMoney(a.gross)} − налог ${fmtMoney(a.tax)} − комиссия ${fmtMoney(a.fee)} = ${fmtMoney(a.base)} × ${a.percent}%</span></div>
            <div class="pt-row-side"><b>${fmtMoney(a.amount)}</b>${accrualBadge(a)}</div>
          </div>`).join('') : empty('Начислений пока нет: они появятся после первой оплаты подписки вашим клиентом.')}</div>`,
      pay: payPanel(),
      support: supportPanel(),
      invites: `<div class="card pt-rows">${data.invites.length ? data.invites.slice(0, 50).map((x) => {
          const [label, tone] = { sent: ['ждёт регистрации', 'wait'], registered: ['зарегистрировано', 'ok'], expired: ['срок истёк', 'off'], optedOut: ['отказ от писем', 'bad'] }[x.status] || [x.status, 'off'];
          return `<div class="pt-row"><div class="pt-row-main"><b>${esc(x.venueName || x.email)}</b>
              <span class="small muted">${x.venueName ? `${esc(x.email)} · ` : ''}отправлено ${fmtDay(x.sentAt)}${x.status === 'sent' ? ` · действует до ${fmtDay(x.expiresAt)}` : ''}</span></div>
            <div class="pt-row-side"><span class="pt-badge ${tone}">${label}</span></div></div>`;
        }).join('') : empty('Приглашений ещё не было.')}</div>`,
    };
    const tg = data.bot && data.bot.connected ? `
      <div class="card pt-tg">
        <div class="pt-tg-text"><b>${p.telegram ? 'Telegram подключён' : 'Уведомления в Telegram'}</b>
          <span class="small muted">${p.telegram ? 'Бот пишет о новых клиентах, оплатах и выплатах; кабинет открывается прямо из бота.' : `Бот @${esc(data.bot.username)} сообщит о новых клиентах и оплатах, а кабинет открывается прямо в Telegram.`}</span></div>
        <button class="btn btn-ghost" id="f-partner-tg">${p.telegram ? 'Переподключить' : 'Подключить'}</button>
      </div>` : '';

    renderKeepingInputs(screenEl(), shell(p, `
      ${hello}
      ${stopped ? '<div class="card sec-warn pt-warn"><p class="small" style="margin:0">Программа для вас приостановлена: новые клиенты не закрепляются и начисления не идут. Вопросы — администратору ZalPOS.</p></div>' : ''}
      ${hero}
      ${stats}
      ${linkCard}
      ${steps}
      <div class="pt-tabs" role="tablist">${tabs.map(([id, label]) => `<button type="button" role="tab" class="pt-tab${tab === id ? ' active' : ''}" data-ptab="${id}" aria-selected="${tab === id}">${label}</button>`).join('')}</div>
      <div class="pt-panel">${panels[tab]}</div>
      ${tg}
    `));
    bind();
  };

  const bind = () => {
    if ($('f-partner-signout')) $('f-partner-signout').onclick = (e) => { e.preventDefault(); signOut(state.auth); };
    if ($('f-partner-retry')) $('f-partner-retry').onclick = () => { error = ''; load(); };
    screenEl().querySelectorAll('[data-ptab]').forEach((b) => {
      b.onclick = () => { if (b.dataset.ptab === 'support') return openSupport(); tab = b.dataset.ptab; draw(); };
    });
    if ($('f-partner-help')) $('f-partner-help').onclick = openSupport;
    const supList = $('pt-sup-list');
    if (supList) supList.scrollTop = supList.scrollHeight;
    if ($('f-pt-sup-send')) {
      $('f-pt-sup-send').onclick = async () => {
        const text = $('f-pt-sup-text').value.trim();
        if (!text) { toast('Напишите вопрос'); return; }
        const consent = sup.started || !!$('f-pt-sup-consent')?.checked;
        if (!consent) { toast('Отметьте согласие на обработку данных обращения'); return; }
        const btn = $('f-pt-sup-send');
        btn.disabled = true;
        try {
          const r = (await callSaasGateway('supportPartnerSend', { text, consent: true, consentEdition: LEGAL_EDITION })).data;
          $('f-pt-sup-text').value = '';
          toast(r.masked ? 'Отправлено. Личные данные в тексте скрыты' : 'Отправлено специалисту');
          await loadSupport();
        } catch (e) {
          btn.disabled = false;
          toast(`Не отправилось: ${e?.message || e}`);
        }
      };
    }
    if ($('f-partner-accept')) {
      $('f-partner-accept').onclick = async () => {
        if (!$('f-partner-terms').checked) { toast('Отметьте, что принимаете правила'); return; }
        try {
          await callSaasGateway('partnerAcceptTerms', { accept: true });
          await load();
        } catch (e) { toast(`Не получилось: ${e?.message || e}`); }
      };
    }
    if ($('f-partner-copy')) $('f-partner-copy').onclick = () => copyToClipboard($('f-partner-link').value);
    screenEl().querySelectorAll('[data-ptab-go]').forEach((b) => { b.onclick = () => { tab = b.dataset.ptabGo; draw(); }; });
    const payCall = async (btn, fn, ok) => {
      if (btn) btn.disabled = true;
      try { await fn(); if (ok) toast(ok); await load(); } catch (e) { if (btn) btn.disabled = false; toast(`Не получилось: ${e?.message || e}`); }
    };
    if ($('f-partner-pay')) {
      $('f-partner-pay').onclick = async () => {
        const sm = data.summary;
        if (!(await uiConfirm(`Запросить выплату ${fmtMoney(sm.calc.net)} на ${data.partner.payoutDetails}?`))) return;
        payCall($('f-partner-pay'), () => callSaasGateway('partnerPayoutRequest', {}), 'Запрос отправлен — сообщим, когда деньги будут перечислены');
      };
    }
    if ($('f-partner-pay-cancel')) {
      $('f-partner-pay-cancel').onclick = async () => {
        if (!(await uiConfirm('Отменить запрос выплаты? Сумма снова станет доступной.'))) return;
        payCall($('f-partner-pay-cancel'), () => callSaasGateway('partnerPayoutRequest', { action: 'cancel' }), 'Запрос отменён');
      };
    }
    if ($('f-partner-details-edit')) $('f-partner-details-edit').onclick = () => { editDetails = true; draw(); };
    if ($('f-partner-details-cancel')) $('f-partner-details-cancel').onclick = () => { editDetails = false; draw(); };
    if ($('f-partner-details-save')) {
      $('f-partner-details-save').onclick = () => payCall($('f-partner-details-save'), async () => {
        await callSaasGateway('partnerPayoutDetails', { phone: $('f-pd-phone').value, bank: $('f-pd-bank').value, fullName: $('f-pd-name').value, inn: $('f-pd-inn').value });
        editDetails = false;
      }, 'Реквизиты сохранены');
    }
    screenEl().querySelectorAll('.f-pc').forEach((b) => {
      b.onclick = () => payCall(b, () => callSaasGateway('partnerPayoutConfirm', { payoutId: b.dataset.id, got: !!b.dataset.got }), b.dataset.got ? 'Спасибо, получение отмечено' : 'Передали администратору — он проверит перевод');
    });
    if ($('f-partner-act')) {
      $('f-partner-act').onclick = async () => {
        try { await downloadFromGateway('partnerAct', { month: $('f-pa-month').value }, 'Акт.docx'); toast('Акт скачан'); } catch (e) { toast(`Не получилось: ${e?.message || e}`); }
      };
    }
    screenEl().querySelectorAll('.f-pr-save').forEach((b) => {
      b.onclick = () => {
        const inp = screenEl().querySelector(`.f-pr-url[data-id="${CSS.escape(b.dataset.id)}"]`);
        payCall(b, () => callSaasGateway('partnerPayoutReceipt', { payoutId: b.dataset.id, url: inp ? inp.value : '' }), 'Чек прикреплён');
      };
    });
    if ($('f-partner-renew')) {
      $('f-partner-renew').onclick = async () => {
        if (!(await uiConfirm('Создать новую ссылку? Старые ссылки, которые вы уже отправили, продолжат работать — клиенты по ним тоже закрепятся за вами.'))) return;
        const btn = $('f-partner-renew');
        btn.disabled = true;
        try {
          const r = await callSaasGateway('partnerNewLink', {});
          data.partner.code = r.data.code;
          data.partner.link = r.data.link;
          draw();
          toast('Новая ссылка готова — отправьте её клиенту, 30 дней пойдут с его перехода');
        } catch (e) {
          btn.disabled = false;
          toast(`Не получилось: ${e?.message || e}`);
        }
      };
    }
    if ($('f-partner-share')) $('f-partner-share').onclick = () => navigator.share({ title: 'ZalPOS', text: 'Касса и управление заведением — попробуйте бесплатно', url: $('f-partner-link').value }).catch(() => {});
    if ($('f-partner-tg')) {
      $('f-partner-tg').onclick = async () => {
        // Окно — сразу по нажатию (иначе браузер считает его всплывающим).
        const w = window.open('', '_blank');
        try {
          const r = await callSaasGateway('partnerTgLink', {});
          if (w) w.location.href = r.data.url; else location.href = r.data.url;
        } catch (e) {
          if (w) w.close();
          toast(`Не получилось: ${e?.message || e}`);
        }
      };
    }
    if ($('f-partner-invite')) {
      $('f-partner-invite').onclick = async () => {
        const email = $('f-partner-email').value.trim();
        if (!email) { toast('Укажите почту владельца заведения'); return; }
        if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) { toast('Проверьте адрес почты'); return; }
        if (!$('f-partner-consent').checked) { toast('Отметьте, что владелец почты согласился получить приглашение'); return; }
        sending = true;
        draw();
        try {
          await callSaasGateway('partnerInvite', { email, venueName: $('f-partner-venue').value.trim(), consent: true });
          $('f-partner-email').value = '';
          $('f-partner-venue').value = '';
          $('f-partner-consent').checked = false;
          toast('Приглашение отправлено');
          sending = false;
          tab = 'invites';
          await load();
        } catch (e) {
          sending = false;
          draw();
          toast(`Не отправлено: ${e?.message || e}`);
        }
      };
    }
  };

  load();
}

function screenPartnerTerms() {
  screenEl().innerHTML = publicPageWrapHtml('Правила для менеджеров ZalPOS', `
    <p class="small muted">Редакция № 3 от 21 ноября 2026 г.</p>
    <div class="card">
      ${legalSection('1. Что это', [
        'Правила описывают, как менеджер оказывает правообладателю платформы ZalPOS информационно-консультационные услуги — рассказывает заинтересованным лицам о платформе, показывает её работу и консультирует по регистрации, — и как рассчитывается стоимость этих услуг. Правила дополняют договор возмездного оказания услуг, заключённый между менеджером и правообладателем платформы ZalPOS (<span id="legal-requisites" data-kind="privacy">реквизиты — в политике конфиденциальности</span>); при расхождении действует договор.',
        'Менеджер действует от своего имени, не является представителем, поверенным, комиссионером или агентом правообладателя, не ведёт переговоров об условиях, не заключает договоров и не принимает деньги. Решение о регистрации и оплате человек принимает сам и заключает договор-оферту напрямую с правообладателем.',
        'Менеджера добавляет администратор платформы. Принимая правила в кабинете менеджера, менеджер подтверждает, что ознакомился с ними; дата и редакция сохраняются.',
      ])}
      ${legalSection('2. Кто учитывается при расчёте', [
        'Пользователь по ссылке — владелец, впервые зарегистрировавший в ZalPOS заведение или сеть по ссылке менеджера в течение 30 дней после перехода или по приглашению на свою почту в течение 30 дней после его отправки.',
        'Если человек получил приглашения нескольких менеджеров, он учитывается у того, кто пригласил первым. Владельцы, у которых уже есть аккаунт или заведение в ZalPOS, не учитываются. Учёт действует, пока действует договор с менеджером; администратор вправе исправить учёт, если он сделан по ошибке или в нарушение правил.',
      ])}
      ${legalSection('3. Стоимость услуг', [
        'Стоимость услуг менеджера определяется расчётным путём: процент, установленный договором, от платежей пользователей по ссылке за подписку, продление и дополнительные точки сети. База — сумма платежа за вычетом налога правообладателя (ставка указана в кабинете менеджера) и комиссии платёжной системы. Тестовые оплаты и пробный период не учитываются. Если договором установлен срок, учитываются платежи только в течение этого срока после регистрации.',
        'Если платёж возвращён пользователю, он исключается из расчёта; если услуги по нему уже оплачены, сумма учитывается в следующей оплате.',
        'Расчёт виден в кабинете менеджера и в чат-боте менеджеров в мессенджере. Сумма по платежу становится доступной к оплате через срок ожидания (на случай возврата; срок и минимальная сумма к оплате указаны в кабинете менеджера).',
        'Оплату услуг менеджер запрашивает сам — в кабинете или в чат-боте в мессенджере; в запрос входят все доступные суммы. Перевод производится по Системе быстрых платежей по реквизитам, указанным менеджером в кабинете, в течение 10 рабочих дней после запроса; менеджер отвечает за правильность реквизитов. Запрос можно отменить до оплаты; если администратор отклонит запрос (например, из-за неверных реквизитов), сумма снова становится доступной. Получив деньги, менеджер подтверждает это в кабинете или в боте; если деньги не пришли — сообщает там же.',
      ])}
      ${legalSection('4. Налоги менеджера', [
        'Самозанятый менеджер уплачивает налог на профессиональный доход сам, формирует в «Мой налог» чек на каждую оплату (не позднее 9-го числа месяца, следующего за месяцем оплаты) и прикладывает ссылку на чек в кабинете или в боте. Статус самозанятого проверяется по открытому сервису ФНС при запросе и в день оплаты; если статус не подтверждён, оплата как самозанятому не производится. Пока не приложен просроченный чек, новые оплаты не производятся. Менеджер — индивидуальный предприниматель уплачивает налоги сам. Работать менеджером могут только самозанятые и индивидуальные предприниматели: физическим лицам без этих статусов услуги не оплачиваются; при утрате статуса оплаты приостанавливаются до его восстановления или регистрации ИП, рассчитанная стоимость услуг сохраняется.',
      ])}
      ${legalSection('5. Обязанности менеджера', [
        'Направлять приглашения по почте только лицам, которые дали предварительное согласие на их получение (ст. 18 Федерального закона № 38-ФЗ «О рекламе»), и отмечать это согласие при отправке. Отказ получателя от писем исполняется автоматически.',
        'Сообщать только достоверные сведения о ZalPOS и не обещать условий, которых нет в тарифах и договоре-оферте. Не представляться сотрудником или представителем правообладателя.',
        'Сохранять конфиденциальность сведений о пользователях, ставших известными в связи с договором, и не передавать их третьим лицам. Адрес почты передаётся ZalPOS только для отправки приглашения, с согласия его владельца.',
      ])}
      ${legalSection('6. Приостановка и прекращение', [
        'Администратор вправе приостановить работу менеджера при нарушении правил (в том числе рассылке без согласия получателей); на время приостановки новые пользователи по ссылке не учитываются и расчёт не ведётся. Услуги, оказанные до приостановки, оплачиваются по платежам, поступившим до неё, если нарушение их не касается.',
      ])}
      ${legalSection('7. Персональные данные', [
        'ZalPOS обрабатывает почту и имя менеджера, сведения о расчётах и оплатах, реквизиты для перевода (телефон, банк, ФИО, ИНН — хранятся в зашифрованном виде), а также почту приглашённых лиц и отметки о согласии — для исполнения договора с менеджером, отправки приглашений и учёта оплаты услуг. Данные хранятся на сервере в Российской Федерации. Подробнее — в <a href="#/legal/privacy">политике обработки персональных данных</a>.',
      ])}
    </div>
  `);
  fillLegalRequisites();
}

// ---------- ПАНЕЛЬ ПЛАТФОРМЫ: МЕНЕДЖЕРЫ ----------

/** Письмо менеджеру «задайте пароль и войдите» — через почту платформы, в
 *  оформлении ZalPOS (почты нет — запасным путём через Firebase): по ссылке
 *  менеджер задаёт пароль и попадает в кабинет менеджера. Возвращает текст
 *  для уведомления. */
async function sendPartnerLoginLetter(email) {
  try {
    await sendAuthEmail('passwordReset', email, async () => {
      try {
        await sendPasswordResetEmail(state.auth, email, { url: `${location.origin}/#/partner` });
      } catch (e) {
        // Адрес возврата не в списке разрешённых доменов Firebase — письмо без него.
        if (e?.code !== 'auth/unauthorized-continue-uri' && e?.code !== 'auth/invalid-continue-uri') throw e;
        await sendPasswordResetEmail(state.auth, email);
      }
    }, '#/partner');
    return `Письмо для входа отправлено на ${email} — тема «Новый пароль для ZalPOS». По ссылке менеджер задаст пароль и войдёт на zalpos.ru/#/partner. Не пришло за 5 минут — пусть проверит «Спам» и «Промоакции».`;
  } catch (e) {
    return `Письмо не отправилось: ${e?.message || e}. Менеджер может войти сам: zalpos.ru/#/partner → «Забыли пароль?».`;
  }
}

function watchAdminPartners() {
  const body = $('admin-partners');
  if (!body) return;
  let data = null;
  let openId = null;
  let detail = null;
  let editId = null;

  const load = async () => {
    try {
      data = (await callSaasGateway('partnerAdminList', {})).data;
      if (openId) detail = (await callSaasGateway('partnerAdminPartner', { id: openId })).data;
    } catch (e) {
      body.innerHTML = `<p class="small" style="color:var(--danger)">${esc(e?.status === 404 ? 'Сервер ещё не обновлён до версии с партнёрской программой — обновится сам после выкладки.' : e?.message || String(e))}</p>`;
      return;
    }
    draw();
  };

  // У старого «физлица» статус надо выбрать явно — по умолчанию не подставляем.
  const taxOptions = (cur) => `${data.taxStatuses && !data.taxStatuses[cur] ? '<option value="" selected disabled>физлицо — выберите статус</option>' : ''}${Object.entries(data.taxStatuses || {}).map(([k, v]) => `<option value="${k}"${k === cur ? ' selected' : ''}>${esc(v)}</option>`).join('')}`;

  const detailHtml = (p) => {
    if (!detail || detail.partner.id !== p.id) return '<div class="spinner"></div>';
    const d = detail;
    return `
      <div style="margin-top:10px">
        <div class="small muted">Клиенты (${d.clients.length})</div>
        ${d.clients.map((c) => `<div class="small" style="padding:4px 0">${esc(c.venueName)} · с ${fmtDay(c.attachedAt)} · ${c.source === 'invite' ? 'приглашение' : 'ссылка'} · оплачено ${fmtMoney(c.paid)} · доход ${fmtMoney(c.income)}</div>`).join('') || '<div class="small muted">—</div>'}
        <div class="small muted" style="margin-top:8px">Начисления</div>
        ${d.accruals.slice(0, 50).map((a) => `<div class="row small" style="justify-content:space-between;gap:8px;padding:4px 0;border-top:1px solid var(--border);flex-wrap:wrap">
          <span>${fmtDay(a.paidAt)} · ${esc(a.venueName)} · ${fmtMoney(a.gross)} → база ${fmtMoney(a.base)} × ${a.percent}%</span>
          <span><b style="${a.status === 'reversed' ? 'text-decoration:line-through' : ''}">${fmtMoney(a.amount)}</b> ${a.clawback ? '<span class="muted">удержание</span>'
            : a.paidOut ? `<span class="muted">выплачено</span> <button class="btn-link f-pa-reverse" data-id="${esc(a.id)}" data-paid="1">удержать (возврат)</button>`
              : a.requested ? '<span class="muted">в запросе</span>'
                : `<button class="btn-link f-pa-reverse" data-id="${esc(a.id)}" data-restore="${a.status === 'reversed' ? '1' : ''}">${a.status === 'reversed' ? 'вернуть' : 'снять (возврат)'}</button>`}</span>
        </div>`).join('') || '<div class="small muted">—</div>'}
        ${d.payouts.length ? `<div class="small muted" style="margin-top:8px">Выплаты</div>${d.payouts.map((x) => `<div class="small">${fmtDay(x.paidAt)} · перечислено ${fmtMoney(x.net)}${x.ndfl ? ` (начислено ${fmtMoney(x.amount)}, НДФЛ ${fmtMoney(x.ndfl)})` : ''}${x.note ? ` · ${esc(x.note)}` : ''}${x.receiptUrl ? ` · <a href="${esc(x.receiptUrl)}" target="_blank" rel="noopener">чек</a>` : x.needReceipt ? ` · <span style="color:var(--warning)">чека нет (до ${fmtDay(x.receiptDue)})</span>` : ''}${x.receivedAt ? ' · получение подтверждено' : x.notReceivedAt ? ' · <span style="color:var(--danger)">менеджер: деньги не пришли</span>' : ''}</div>`).join('')}` : ''}
        <div class="small muted" style="margin-top:8px">Приглашения: ${d.invites.length}</div>
      </div>`;
  };

  const editHtml = (p) => `
    <div class="card" style="margin-top:10px">
      <label class="field"><span>Имя</span><input id="f-pe-name" value="${esc(p.name)}" maxlength="80"></label>
      <div class="row" style="gap:8px;flex-wrap:wrap">
        <label class="field grow"><span>Процент</span><input id="f-pe-percent" type="number" min="0" max="100" step="0.1" value="${esc(String(p.percent))}"></label>
        <label class="field grow"><span>Срок, мес. (0 — бессрочно)</span><input id="f-pe-months" type="number" min="0" max="120" value="${esc(String(p.months || 0))}"></label>
      </div>
      <label class="field"><span>Код ссылки</span><input id="f-pe-code" value="${esc(p.code)}" maxlength="20"></label>
      <label class="field"><span>Налоговый статус</span><select id="f-pe-tax">${taxOptions(p.taxStatus)}</select></label>
      <div class="row" style="gap:8px"><button class="btn btn-primary f-pe-save" data-id="${esc(p.id)}" style="width:auto">Сохранить</button><button class="btn btn-ghost" id="f-pe-cancel" style="width:auto">Отмена</button></div>
    </div>`;

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    const s = data.settings || {};
    const bot = data.bot || {};
    renderKeepingInputs(body, `
      <div class="card">
        <b>Расчёт вознаграждения</b>
        <p class="small muted">Процент менеджера считается от оплаты клиента после вашего налога и комиссии платёжной системы. Robokassa обычно присылает комиссию в уведомлении — тогда берётся она, иначе ставка ниже.</p>
        <div class="row" style="gap:8px;flex-wrap:wrap;align-items:flex-end">
          <label class="field grow" style="margin:0"><span>Ваш налог, %</span><input id="f-pa-tax" type="number" min="0" max="50" step="0.1" value="${esc(String(s.taxPct ?? 6))}"></label>
          <label class="field grow" style="margin:0"><span>Комиссия платёжной системы, %</span><input id="f-pa-fee" type="number" min="0" max="20" step="0.1" value="${esc(String(s.feePct ?? 3.9))}"></label>
        </div>
        <p class="small muted" style="margin:12px 0 8px">Менеджер сам запрашивает выплату в кабинете или в боте. Начисление доступно к запросу через N дней после оплаты клиента — если за это время клиенту вернут деньги, начисление просто снимется. Возврат после выплаты удерживается из следующей.</p>
        <div class="row" style="gap:8px;flex-wrap:wrap;align-items:flex-end">
          <label class="field grow" style="margin:0"><span>Минимальная выплата, ₽</span><input id="f-pa-min" type="number" min="0" max="100000" step="100" value="${esc(String(s.payoutMin ?? 1000))}"></label>
          <label class="field grow" style="margin:0"><span>Ожидание после оплаты, дней</span><input id="f-pa-hold" type="number" min="0" max="60" step="1" value="${esc(String(s.holdDays ?? 14))}"></label>
          <button class="btn btn-ghost" id="f-pa-settings" style="width:auto">Сохранить</button>
        </div>
        <p class="small muted" style="margin:14px 0 6px">Для бухгалтера: все выплаты за год — суммы, проверка статуса в ФНС, чеки самозанятых, назначение платежа.</p>
        <button class="btn btn-ghost" id="f-pa-csv" style="width:auto">Реестр выплат за ${new Date().getFullYear()} (Excel)</button>
      </div>
      <div class="card">
        <b>Telegram-бот менеджеров</b>
        ${bot.connected ? `<p class="small">✓ Подключён: @${esc(bot.username)}. Менеджеры подключают его кнопкой в своём кабинете.</p><button class="btn btn-ghost" id="f-pa-bot-off" style="width:auto">Отключить</button>`
          : `<p class="small muted">Создайте бота в @BotFather (команда /newbot), вставьте токен. Бот сообщает менеджерам о новых клиентах, оплатах и выплатах; приглашения, доход, выплаты и чеки — кнопками. Описание и меню бот оформит сам; аватарку поставьте в @BotFather → /setuserpic.</p>
            <div class="row" style="gap:8px;flex-wrap:wrap"><input id="f-pa-bot-token" class="grow" placeholder="123456789:AA…" autocomplete="off" style="margin:0;min-width:220px"><button class="btn btn-ghost" id="f-pa-bot-on" style="width:auto">Подключить</button></div>`}
      </div>
      <div class="card">
        <b>Добавить менеджера</b>
        <p class="small muted">Менеджеру придёт письмо «задайте пароль и войдите» — кабинет откроется по адресу zalpos.ru/#/partner.</p>
        <label class="field"><span>Почта</span><input id="f-pa-email" type="email" placeholder="manager@example.com"></label>
        <label class="field"><span>Имя (будет в письмах клиентам)</span><input id="f-pa-name" maxlength="80" placeholder="Анна Петрова"></label>
        <div class="row" style="gap:8px;flex-wrap:wrap">
          <label class="field grow"><span>Процент</span><input id="f-pa-percent" type="number" min="0" max="100" step="0.1" value="20"></label>
          <label class="field grow"><span>Срок, мес. (0 — бессрочно)</span><input id="f-pa-months" type="number" min="0" max="120" value="0"></label>
        </div>
        <label class="field"><span>Налоговый статус менеджера</span><select id="f-pa-taxstatus">${taxOptions('npd')}</select></label>
        <button class="btn btn-primary" id="f-pa-add" style="width:auto">Добавить</button>
      </div>
      ${(data.partners || []).length ? data.partners.map((p) => `
        <div class="card">
          <div class="row" style="justify-content:space-between;gap:8px;flex-wrap:wrap;align-items:flex-start">
            <div style="min-width:0">
              <b>${esc(p.name || p.email)}</b>${p.status !== 'active' ? ' <span class="small" style="color:var(--warning)">приостановлен</span>' : ''}
              <div class="small muted">${esc(p.email)} · ${esc(String(p.percent))}%${p.months ? ` · ${p.months} мес.` : ' · бессрочно'} · ${esc(p.taxStatusLabel)}${p.telegram ? ' · Telegram ✓' : ''}${p.termsAcceptedAt ? '' : ' · правила ещё не приняты'}</div>
              <div class="small muted" style="word-break:break-all">${esc(p.link)}</div>
            </div>
            <div class="small" style="text-align:right">клиентов: <b>${p.summary.clients}</b><br>начислено: ${fmtMoney(p.summary.total)}<br>к выплате: <b>${fmtMoney(p.summary.unpaid)}</b><br>выплачено: ${fmtMoney(p.summary.paid)}</div>
          </div>
          ${p.request ? `<div class="sec-warn" style="margin-top:10px;padding:12px 14px;border-radius:12px">
            <b>💸 Запрос выплаты от ${fmtDay(p.request.requestedAt)}: перевести ${fmtMoney(p.request.net)}</b>
            ${p.request.fullDetails ? `<div class="small" style="margin-top:4px">СБП <b>${esc(p.request.fullDetails.phone)}</b> · ${esc(p.request.fullDetails.bank)} · ${esc(p.request.fullDetails.fullName)} · ИНН ${esc(p.request.fullDetails.inn)}</div>` : '<div class="small" style="color:var(--danger)">Реквизиты не расшифровались — попросите менеджера указать их заново и отклоните запрос.</div>'}
            ${p.request.taxStatus === 'npd' ? `<div class="small" style="margin-top:4px">${p.request.npdCheck?.ok ? `✅ ФНС подтвердила статус самозанятого на ${esc(p.request.npdCheck.date || '')}; перед отметкой выплаты проверим ещё раз` : '⚠️ ФНС не ответила при запросе — статус проверим при отметке выплаты'}</div>` : ''}
            <div class="small" style="margin-top:4px">Перевести по договору до <b>${fmtDay(p.request.payBy)}</b> · с расчётного счёта ИП, по СБП</div>
            ${p.request.purpose ? `<div class="small" style="margin-top:6px">Назначение платежа: <span class="muted">${esc(p.request.purpose)}</span> <button class="btn-link f-pa-copy" data-text="${esc(p.request.purpose)}">Скопировать</button></div>` : ''}
            <div class="row" style="gap:14px;flex-wrap:wrap;margin-top:8px">
              <button class="btn btn-primary f-pa-reqpay" data-id="${esc(p.id)}" data-req="${esc(p.request.id)}" data-net="${p.request.net}" style="width:auto">Перевёл — отметить выплату</button>
              <button class="btn-link f-pa-reqreject" data-req="${esc(p.request.id)}">Отклонить</button>
            </div>
          </div>` : ''}
          ${p.receiptsMissing ? `<p class="small" style="color:var(--warning)">🧾 Самозанятый ещё не прислал чек по ${p.receiptsMissing} ${plural(p.receiptsMissing, 'выплате', 'выплатам', 'выплатам')}. Чек обязателен (422-ФЗ, ст. 14) — бот напоминает менеджеру.</p>` : ''}
          ${p.taxStatus === 'person' ? '<p class="small" style="color:var(--warning)">Статус «физлицо» больше не поддерживается: выплаты закрыты. Когда менеджер оформит самозанятость или ИП, выберите статус в «Изменить».</p>' : ''}
          <div class="row" style="gap:14px;flex-wrap:wrap;margin-top:8px">
            <button class="btn-link f-pa-open" data-id="${esc(p.id)}">${openId === p.id ? 'Скрыть' : 'Подробнее'}</button>
            <button class="btn-link f-pa-edit" data-id="${esc(p.id)}">Изменить</button>
            <button class="btn-link f-pa-contract" data-id="${esc(p.id)}" data-code="${esc(p.code)}">Договор (Word)</button>
            <button class="btn-link f-pa-act" data-id="${esc(p.id)}">Акт за месяц</button>
            <button class="btn-link f-pa-letter" data-email="${esc(p.email)}">Письмо для входа</button>
            ${!p.request && p.summary.unpaid > 0 ? `<button class="btn-link f-pa-pay" data-id="${esc(p.id)}" data-amount="${p.summary.unpaid}">Выплатить без запроса ${fmtMoney(p.summary.unpaid)}</button>` : ''}
            <button class="btn-link f-pa-status" data-id="${esc(p.id)}" data-status="${p.status === 'active' ? 'stopped' : 'active'}">${p.status === 'active' ? 'Приостановить' : 'Возобновить'}</button>
            <button class="btn-link f-pa-remove" data-id="${esc(p.id)}" style="color:var(--danger)">Удалить</button>
          </div>
          ${editId === p.id ? editHtml(p) : ''}
          ${openId === p.id ? detailHtml(p) : ''}
        </div>`).join('') : '<p class="small muted">Менеджеров пока нет.</p>'}
    `);
    const partnerOf = (id) => data.partners.find((x) => x.id === id);
    const save = async (p, patch) => {
      await callSaasGateway('partnerAdminSave', { id: p.id, name: p.name, percent: p.percent, months: p.months, taxStatus: p.taxStatus, status: p.status, ...patch });
    };
    const act = (fn) => async (e) => {
      try {
        await fn(e.currentTarget);
        await load();
      } catch (err) {
        if (err?.message !== 'отменено') toast(`Не получилось: ${err?.message || err}`);
      }
    };
    if ($('f-pa-settings')) $('f-pa-settings').onclick = act(async () => {
      await callSaasGateway('partnerAdminSettings', { taxPct: Number($('f-pa-tax').value), feePct: Number($('f-pa-fee').value), payoutMin: Number($('f-pa-min').value), holdDays: Number($('f-pa-hold').value) });
      toast('Сохранено');
    });
    if ($('f-pa-bot-on')) $('f-pa-bot-on').onclick = act(async () => {
      await callSaasGateway('partnerAdminBot', { token: $('f-pa-bot-token').value.trim() });
      toast('Бот подключён');
    });
    if ($('f-pa-bot-off')) $('f-pa-bot-off').onclick = act(async () => {
      if (!(await uiConfirm('Отключить бота менеджеров?'))) throw new Error('отменено');
      await callSaasGateway('partnerAdminBot', { disconnect: true });
    });
    if ($('f-pa-add')) $('f-pa-add').onclick = act(async () => {
      const r = await callSaasGateway('partnerAdminSave', {
        email: $('f-pa-email').value.trim(), name: $('f-pa-name').value.trim(), percent: Number($('f-pa-percent').value),
        months: Number($('f-pa-months').value), taxStatus: $('f-pa-taxstatus').value,
      });
      const email = $('f-pa-email').value.trim();
      if (r.data.mailed) toast(r.data.restored ? 'Менеджер возвращён' : 'Менеджер добавлен, письмо отправлено');
      else toast(`Менеджер ${r.data.restored ? 'возвращён' : 'добавлен'}. ${await sendPartnerLoginLetter(email)}`);
      $('f-pa-email').value = '';
      $('f-pa-name').value = '';
    });
    document.querySelectorAll('.f-pa-letter').forEach((el) => {
      el.onclick = async () => {
        el.disabled = true;
        toast(await sendPartnerLoginLetter(el.dataset.email));
        el.disabled = false;
      };
    });
    document.querySelectorAll('.f-pa-open').forEach((el) => { el.onclick = act(async (b) => { openId = openId === b.dataset.id ? null : b.dataset.id; detail = null; }); });
    document.querySelectorAll('.f-pa-edit').forEach((el) => { el.onclick = () => { editId = editId === el.dataset.id ? null : el.dataset.id; draw(); }; });
    if ($('f-pe-cancel')) $('f-pe-cancel').onclick = () => { editId = null; draw(); };
    document.querySelectorAll('.f-pe-save').forEach((el) => {
      el.onclick = act(async (b) => {
        await save(partnerOf(b.dataset.id), {
          name: $('f-pe-name').value.trim(), percent: Number($('f-pe-percent').value), months: Number($('f-pe-months').value),
          code: $('f-pe-code').value.trim(), taxStatus: $('f-pe-tax').value,
        });
        editId = null;
        toast('Сохранено');
      });
    });
    document.querySelectorAll('.f-pa-contract').forEach((el) => {
      el.onclick = async () => {
        try {
          const idToken = await state.auth.currentUser.getIdToken();
          const res = await netFetch(`${SAAS_GATEWAY_URL}/partnerAdminContract`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${idToken}` },
            body: JSON.stringify({ id: el.dataset.id }),
          });
          if (!res.ok) {
            const json = await res.json().catch(() => null);
            throw new Error(json?.error || `Сервис ответил ошибкой (${res.status})`);
          }
          const url = URL.createObjectURL(await res.blob());
          const a = document.createElement('a');
          a.href = url;
          a.download = `Договор_${el.dataset.code}-${new Date().getFullYear()}.docx`;
          document.body.appendChild(a); a.click(); a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 5000);
          toast('Договор скачан. Ваши реквизиты — из «Безопасность → Платформа → Реквизиты»; паспорт, ИНН и счёт менеджера впишите вручную');
        } catch (e) {
          toast(`Не удалось скачать договор: ${e?.message || e}`);
        }
      };
    });
    document.querySelectorAll('.f-pa-status').forEach((el) => { el.onclick = act(async (b) => { await save(partnerOf(b.dataset.id), { status: b.dataset.status }); }); });
    // Удалить менеджера: вход в кабинет и бот закрываются, новые начисления
    // прекращаются; выплаты, акты и договор остаются в истории (бухгалтерия).
    // Добавить снова с той же почтой — вернётся с прежней ссылкой.
    document.querySelectorAll('.f-pa-remove').forEach((el) => {
      el.onclick = act(async (b) => {
        const p = partnerOf(b.dataset.id);
        const owe = p.summary.unpaid > 0 || p.request;
        const msg = `Удалить менеджера ${p.name || p.email}?\n\nВход в кабинет менеджера и бот закроются, новые начисления прекратятся. Выплаты, акты и договор останутся в истории — они нужны для налоговой.`
          + (owe ? `\n\n⚠ Менеджеру начислено к выплате ${fmtMoney(p.summary.unpaid)} — по договору их нужно выплатить.` : '');
        if (!(await uiConfirm(msg))) return;
        await save(p, { status: 'removed' });
        toast('Менеджер удалён');
      });
    });
    document.querySelectorAll('.f-pa-pay').forEach((el) => {
      el.onclick = act(async (b) => {
        const note = (await uiPrompt(`Отметить выплату ${fmtMoney(b.dataset.amount)}? Комментарий (например, «перевод на карту 24.10»):`, ''));
        if (note === null) throw new Error('отменено');
        paidToast(await payWithNpd({ partnerId: b.dataset.id, expected: Number(b.dataset.amount), note }));
      });
    });
    // Самозанятому: сервер сверяет статус с ФНС; если ФНС не ответила (428) —
    // только после подтверждения, что статус проверен вручную.
    const payWithNpd = async (payload) => {
      try {
        return (await callSaasGateway('partnerAdminPayout', payload)).data;
      } catch (e) {
        if (e.status !== 428) throw e;
        if (!(await uiConfirm(`${e.message}\n\nОткройте npd.nalog.ru/check-status, проверьте ИНН на сегодня. Статус действующий — нажмите ОК.`))) throw new Error('отменено');
        return (await callSaasGateway('partnerAdminPayout', { ...payload, npdManual: true })).data;
      }
    };
    const paidToast = () => toast('Выплата отмечена — менеджеру ушло уведомление');
    document.querySelectorAll('.f-pa-reqpay').forEach((el) => {
      el.onclick = act(async (b) => {
        const note = (await uiPrompt(`Вы перевели ${fmtMoney(b.dataset.net)}? Комментарий для менеджера (например, «СБП 24.10, Сбербанк»):`, ''));
        if (note === null) throw new Error('отменено');
        paidToast(await payWithNpd({ partnerId: b.dataset.id, requestId: b.dataset.req, note }));
      });
    });
    document.querySelectorAll('.f-pa-copy').forEach((el) => { el.onclick = () => copyToClipboard(el.dataset.text); });
    document.querySelectorAll('.f-pa-act').forEach((el) => {
      el.onclick = act(async (b) => {
        const month = (await uiPrompt('Акт за какой месяц? В виде ГГГГ-ММ:', prevMonthIso()));
        if (month === null) throw new Error('отменено');
        await downloadFromGateway('partnerAdminAct', { id: b.dataset.id, month: month.trim() }, `Акт_${month}.docx`);
        toast('Акт скачан — подпишите и обменяйтесь сканами с менеджером');
      });
    });
    if ($('f-pa-csv')) $('f-pa-csv').onclick = act(async () => {
      await downloadFromGateway('partnerAdminPayoutsCsv', { year: new Date().getFullYear() }, 'Реестр_выплат.csv');
      toast('Реестр скачан — откройте в Excel');
    });
    document.querySelectorAll('.f-pa-reqreject').forEach((el) => {
      el.onclick = act(async (b) => {
        const reason = (await uiPrompt('Почему отклоняете? Менеджер увидит это в Telegram (например, «проверьте номер телефона»):', ''));
        if (reason === null) throw new Error('отменено');
        await callSaasGateway('partnerAdminPayoutReject', { requestId: b.dataset.req, reason });
        toast('Запрос отклонён');
      });
    });
    document.querySelectorAll('.f-pa-reverse').forEach((el) => {
      el.onclick = act(async (b) => {
        if (b.dataset.paid && !(await uiConfirm('Начисление уже выплачено. Удержать его из следующей выплаты менеджера (клиенту вернули деньги)?'))) throw new Error('отменено');
        if (!b.dataset.paid && !b.dataset.restore && !(await uiConfirm('Снять начисление (клиенту вернули деньги)?'))) throw new Error('отменено');
        await callSaasGateway('partnerAdminReverse', { accrualId: b.dataset.id, restore: !!b.dataset.restore });
      });
    });
  };

  load();
}

// ---------- ПАНЕЛЬ ПЛАТФОРМЫ (СУПЕР-АДМИН) ----------

const ADMIN_NAV = [
  { id: 'overview', icon: 'home', color: '#2F6FED', label: 'Обзор' },
  { id: 'tenants', icon: 'building', color: '#6366F1', label: 'Заведения' },
  { id: 'plans', icon: 'gem', color: '#8B5CF6', label: 'Тарифы' },
  { id: 'builds', icon: 'device', color: '#0EA5E9', label: 'Сборки APK' },
  { id: 'broadcasts', icon: 'bell', color: '#FB923C', label: 'Объявления' },
  { id: 'support', icon: 'chat', color: '#22C55E', label: 'Поддержка' },
  { id: 'partners', icon: 'users', color: '#14B8A6', label: 'Менеджеры' },
  { id: 'staff', icon: 'badge', color: '#F97316', label: 'Сотрудники платформы' },
  { id: 'audit', icon: 'list', color: '#94A3B8', label: 'Журнал' },
  { id: 'security', icon: 'lock', color: '#DC2626', label: 'Безопасность' },
];

/**
 * Какой «большой» экран сейчас должен быть: панель платформы, кабинет
 * менеджера или кабинет заведения — с тем, от чего он зависит. Совпал с уже
 * открытым — route() его не пересобирает: при входе route() зовётся 2–3 раза
 * подряд (заведения, флаг платформы, проверка менеджера), и пересборка
 * сбрасывала вкладку и съедала нажатия.
 */
function screenKey() {
  if (!state.uid) return '';
  const h = location.hash;
  const home = h === '' || h === '#' || h === '#/';
  if (state.isSuperAdmin && (h === '#/admin' || (home && state.tenantsLoaded && !state.tenants.length))) return `admin:${state.uid}`;
  // Пункты меню зависят от того, админ ли платформы и менеджер ли, — это тоже в ключе.
  const who = `${state.isSuperAdmin ? 'A' : ''}${state.partner ? 'P' : ''}`;
  if (state.partner && h === '#/partner') return `partner:${state.uid}:${who}:${state.tenantsLoaded ? state.tenants.length : '?'}`;
  if (home && state.tenantsLoaded && state.tenants.length && state.activeTenantId) {
    return `dash:${state.uid}:${who}:${state.activeTenantId}:${state.tenants.map((t) => `${t.id}/${t.role}/${t.name}/${t.chainId || ''}/${t.chainName || ''}`).join('|')}`;
  }
  return '';
}
function markScreen() { screenEl().dataset.screenKey = screenKey(); }

function adminConsoleLinkHtml() {
  return state.tenants.length
    ? `<a href="#/" id="admin-console-link" class="nav-item" style="text-decoration:none">${navIconHtml('back', '#64748B')}<span>В консоль</span></a>`
    : `<a href="#/onboarding" id="admin-console-link" class="nav-item" style="text-decoration:none">${navIconHtml('plus', '#22C55E')}<span>Своё заведение</span></a>`;
}

function adminNavHtml(activeTab) {
  const activeMeta = ADMIN_NAV.find((t) => t.id === activeTab);
  // Без своего заведения «В консоль» вернуло бы сюда же — вместо неё
  // предлагаем завести заведение.
  const consoleLink = adminConsoleLinkHtml();
  return `
    <div class="dash-topbar">
      <button class="hamburger-btn" id="f-admin-nav-open" aria-label="Меню">
        <svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M4 7h16M4 12h16M4 17h10"/></svg>
      </button>
      <div class="dash-topbar-title">
        <div class="dash-topbar-tenant">ZalPOS · платформа</div>
        <div class="dash-topbar-tab">${esc(activeMeta?.label || '')}</div>
      </div>
      ${themeToggleHtml()}
      <span class="brand-gem" aria-hidden="true"></span>
    </div>
    <div class="nav-backdrop" id="admin-nav-backdrop"></div>
    <div class="nav-drawer" id="admin-nav-drawer">
      <div class="nav-drawer-brand"><span class="brand-gem" aria-hidden="true"></span>ZalPOS${themeToggleHtml()}</div>
      <div class="nav-drawer-tenant">Панель платформы</div>
      ${ADMIN_NAV.map((t) => `
        <button class="nav-item${t.id === activeTab ? ' active' : ''} f-admin-tab" data-tab="${t.id}">
          ${navIconHtml(t.icon, t.color)}
          <span>${esc(t.label)}</span>
        </button>
      `).join('')}
      <div class="nav-divider"></div>
      ${consoleLink}
      <div class="nav-divider"></div>
      <button class="nav-item" id="f-admin-signout">
        ${navIconHtml('logout', '#475569')}<span>Выйти</span>
      </button>
    </div>
  `;
}

function screenSuperAdmin() {
  screenEl().classList.add('has-tabbar');
  markScreen();
  // Панель уже открыта для этого же входа (route() зовётся несколько раз,
  // пока догружаются заведения и проверка менеджера) — не пересобираем её:
  // иначе само закрывается открытое меню и сбрасывается вкладка. Только
  // обновляем ссылку «В консоль» и заново подписываемся на данные.
  if ($('admin-root')?.dataset.uid === String(state.uid) && state.screenSubs.length) {
    const link = $('admin-console-link');
    if (link) link.outerHTML = adminConsoleLinkHtml();
    return;
  }
  screenEl().innerHTML = `
    <div id="admin-root" data-uid="${esc(String(state.uid))}">
      ${adminNavHtml('overview')}

      <div class="admin-tab-panel active" data-panel="overview">
        <h1>Обзор</h1>
        <h2>Требует внимания</h2>
        <div id="admin-attention"><div class="spinner"></div></div>

        <h2>Инфраструктура</h2>
        <div class="admin-stat-grid">
          <div class="card" style="text-align:center;padding:14px 8px">
            <div id="admin-infra-gateway-status" style="font-size:16px;font-weight:700">…</div>
            <div class="small muted">saas-gateway</div>
          </div>
          <div class="card" style="text-align:center;padding:14px 8px">
            <div id="admin-infra-stuck-count" style="font-size:22px;font-weight:700">—</div>
            <div class="small muted">Зависших сборок</div>
          </div>
        </div>
        <button class="btn btn-ghost" id="f-recalculate-usage" style="width:auto;margin:6px 0 14px">Пересчитать лимиты сейчас</button>

        <h2>Аналитика</h2>
        <div id="admin-analytics"><div class="spinner"></div></div>
        <button class="btn btn-ghost" id="f-export-payments-csv" style="width:auto;margin:10px 0 14px">Экспорт последних платежей в CSV</button>

        <h2>Счета ИП и организаций</h2>
        <p class="small muted" style="margin-top:-4px">ИП и организации платят переводом по счёту: Робокасса
        для самозанятых принимает только карты физических лиц, а чек при расчётах с ИП и организациями
        должен содержать ИНН покупателя (ст. 14 закона № 422-ФЗ, налог 6 %). Деньги пришли на расчётный
        счёт — нажмите «Оплата получена», подписка продлится. Затем в «Мой налог» сформируйте чек:
        покупатель — ИП или организация, ИНН из счёта, не позднее 9-го числа следующего месяца — и нажмите
        «Чек выдан», вставив ссылку на чек: владелец увидит её в кабинете.</p>
        <div id="admin-bank-invoices"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="tenants">
        <h1>Заведения</h1>
        <div class="row" style="margin-bottom:14px;flex-wrap:wrap">
          <input id="f-tenant-search" class="grow" placeholder="Название, код или email владельца" style="min-width:220px">
          <select id="f-tenant-status-filter" style="width:auto">
            <option value="">Все статусы</option>
            <option value="trial">Пробный период</option>
            <option value="active">Активно</option>
            <option value="past_due">Просрочена оплата</option>
            <option value="suspended">Приостановлено</option>
            <option value="cancelled">Отменено</option>
          </select>
          <button class="btn btn-ghost" id="f-export-tenants-csv" style="width:auto">Экспорт в CSV</button>
        </div>
        <div class="row" style="margin:-4px 0 14px;flex-wrap:wrap;gap:14px;align-items:center">
          <label class="row small" style="gap:6px;align-items:center;margin:0"><input type="checkbox" id="f-tenant-show-demo" style="width:auto"> <span>Показать демо <span id="f-tenant-demo-n" class="muted"></span></span></label>
          <label class="row small" style="gap:6px;align-items:center;margin:0"><input type="checkbox" id="f-tenant-show-deleted" style="width:auto"> <span>Показать удалённые <span id="f-tenant-deleted-n" class="muted"></span></span></label>
          <button class="btn btn-ghost" id="f-tenant-purge-demos" style="width:auto;color:var(--danger)">Удалить все демо</button>
        </div>
        <p class="small muted" style="margin:-6px 0 14px">Демо удаляются сами через 3 дня. Удалённые заведения — без данных: их можно убрать из списка совсем.</p>
        <div id="admin-body"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="plans">
        <h1>Тарифы</h1>
        <div class="card" style="margin-bottom:14px">
          <div style="font-weight:700;margin-bottom:4px">Рекомендованная сетка к запуску продаж</div>
          <p class="small muted">Одно заведение: «Старт» 1 790 ₽/мес (касса на 2 устройствах, приложение гостя, без ИИ),
          «Бизнес» 2 590 ₽ (до 5 устройств, приложение гостя и ИИ), «Про» 3 890 ₽ (устройства без ограничений,
          приоритетная поддержка). Сеть: «Сеть» 3 490 ₽ за первую точку + 1 490 ₽ за каждую следующую (до 5 устройств
          на точке), «Сеть Про» 4 990 ₽ + 1 790 ₽ (без ограничений, приоритетная поддержка). Сотрудники везде без
          ограничений. Год — выгода 20%, полгода — около 10%. Пробный период 7 дней. Тарифы вне сетки уходят в архив:
          с сайта пропадают, кто на них — остаётся на прежних условиях. Тем, кто уже платит, подорожание начнёт
          действовать через 30 дней (так в оферте) — разошлите им объявление.</p>
          <button class="btn btn-ghost" id="f-apply-plan-catalog" style="width:auto">Посмотреть изменения и применить</button>
        </div>
        <div id="admin-plans"><div class="spinner"></div></div>
        <button class="btn btn-ghost" id="f-new-plan" style="width:auto;margin-bottom:14px">Добавить тариф</button>
      </div>

      <div class="admin-tab-panel" data-panel="builds">
        <h1>Сборки APK</h1>
        <div id="admin-rollout"></div>
        <div id="admin-builds"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="broadcasts">
        <h1>Объявления</h1>
        <p class="small muted">Показываются баннером на «Обзоре» личного кабинета всем владельцам, пока объявление активно. ИИ-бот поддержки сразу видит активные объявления и отвечает по ним на вопросы об акциях и новостях; снятое объявление он забывает. Пишите условия акции полностью — сроки, кому, как получить: бот ничего сверх текста не додумывает.</p>
        <div class="card">
          <label class="field"><span>Заголовок</span>
            <input id="f-broadcast-title" placeholder="Например: Новая функция — учёт переработки">
          </label>
          <label class="field"><span>Текст</span>
            <textarea id="f-broadcast-body" rows="6" placeholder="Коротко, что изменилось и что нужно сделать. Каждая мысль — с новой строки, ссылки станут кликабельными"></textarea>
          </label>
          <button class="btn btn-primary" id="f-broadcast-publish">Опубликовать</button>
        </div>
        <div id="admin-broadcasts"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="support">
        <h1>Поддержка</h1>
        <div id="admin-support-bot"><div class="spinner"></div></div>
        <h2 style="margin-top:18px">Обращения</h2>
        <div id="admin-support"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="partners">
        <h1>Менеджеры</h1>
        <p class="small muted">Партнёрская программа: менеджеры приводят новые заведения по личной ссылке или приглашению на почту и получают процент с их оплат. Правила для менеджеров — <a href="#/partner-terms" target="_blank">zalpos.ru/#/partner-terms</a>.</p>
        <div id="admin-partners"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="staff">
        <h1>Сотрудники платформы</h1>
        <p class="small muted">Есть полный доступ к панели платформы — назначайте
        только тем, кому лично доверяете. Кандидат должен СНАЧАЛА сам
        зарегистрироваться в этой консоли и подтвердить почту —
        только тогда его можно найти по email и назначить.</p>
        <div id="admin-super-admins"><div class="spinner"></div></div>
        <div class="card">
          <label class="field"><span>Назначить супер-админом по email</span>
            <input id="f-super-admin-email" type="email" placeholder="coworker@example.com">
          </label>
          <button class="btn btn-ghost" id="f-super-admin-grant">Назначить</button>
          <div id="f-super-admin-error" class="small" style="color:var(--danger);margin-top:8px"></div>
        </div>
      </div>

      <div class="admin-tab-panel" data-panel="audit">
        <h1>Журнал платформы</h1>
        <div id="admin-audit"><div class="spinner"></div></div>
      </div>

      <div class="admin-tab-panel" data-panel="security">
        <h1>Безопасность</h1>
        <div class="sec-tabs">
          <button type="button" class="sec-tab active" data-sec="access">Доступ</button>
          <button type="button" class="sec-tab" data-sec="journal">Журнал</button>
          <button type="button" class="sec-tab" data-sec="platform">Платформа</button>
          <button type="button" class="sec-tab" data-sec="activity">Активность</button>
          <button type="button" class="sec-tab" data-sec="data">Данные</button>
        </div>

        <div class="sec-pane active" data-sec-pane="access">
          <p class="small muted">Кто имеет полный доступ к панели платформы и когда в неё
          входил. Назначить или снять супер-админа — в разделе «Сотрудники платформы».</p>
          <div id="sec-access-warnings"></div>
          <div id="sec-access-list"><div class="spinner"></div></div>
        </div>

        <div class="sec-pane" data-sec-pane="journal">
          <h2>Входы в панель</h2>
          <p class="small muted">Последние 30 входов супер-админов: когда, откуда и с какого
          устройства. Незнакомый вход — нажмите «Это был не я»: все сеансы этого
          аккаунта завершатся, а пароль стоит сменить.</p>
          <div id="sec-logins"><div class="spinner"></div></div>
          <h2>Опасные действия</h2>
          <p class="small muted">Действия, которыми можно навредить платформе: доступ
          супер-админов, блокировки и удаление заведений, ручные решения по деньгам
          (тарифы, подписки, бонусные дни). Запись нельзя изменить или удалить.</p>
          <div id="sec-events"><div class="spinner"></div></div>
        </div>

        <div class="sec-pane" data-sec-pane="platform">
          <div class="row" style="justify-content:space-between;align-items:center;margin-bottom:8px">
            <p class="small muted grow" style="margin:0">Проверки, которые видны только с сервера.
            Обновляется при открытии раздела.</p>
            <button type="button" class="btn btn-ghost" id="f-sec-platform-refresh" style="width:auto;flex:none">Обновить</button>
          </div>
          <div id="sec-platform"><div class="spinner"></div></div>
        </div>

        <div class="sec-pane" data-sec-pane="activity">
          <h2>Регистрации по IP</h2>
          <p class="small muted">Создание заведений, сетей и демо за 7 дней по IP-адресам. Подсвечены
          адреса с 3 и более регистрациями за сутки, упором в лимит демо или отказом по блокировке.</p>
          <div id="sec-signups"><div class="spinner"></div></div>

          <h2>Блокировки</h2>
          <p class="small muted">С этих IP-адресов и доменов почты нельзя создать заведение, сеть или
          демо. Уже зарегистрированные владельцы по-прежнему входят и работают.</p>
          <div class="card">
            <div class="row" style="flex-wrap:wrap;gap:8px">
              <select id="f-sec-block-type" style="width:auto;margin:0">
                <option value="ip">IP-адрес</option>
                <option value="emailDomain">Домен почты</option>
              </select>
              <input id="f-sec-block-value" class="grow" placeholder="203.0.113.7 или spam-mail.ru" style="margin:0;min-width:160px">
            </div>
            <input id="f-sec-block-reason" placeholder="Причина (необязательно)" style="margin-top:8px">
            <button type="button" class="btn btn-ghost" id="f-sec-block-add" style="width:auto">Заблокировать</button>
            <div id="f-sec-block-error" class="small" style="color:var(--danger);margin-top:6px"></div>
          </div>
          <div id="sec-blocklist"></div>

          <h2>Кассовые устройства</h2>
          <p class="small muted">Устройства, которые 30 дней и дольше не выходили на связь: планшет мог
          потеряться или уйти вместе с доступом к заведению. «Отключить» закрывает устройству доступ к
          данным сразу.</p>
          <label class="row" style="width:auto;gap:6px;margin-bottom:8px">
            <input type="checkbox" id="f-sec-devices-all" style="width:auto;margin:0"> Показать все устройства
          </label>
          <div id="sec-devices"><div class="spinner"></div></div>
        </div>

        <div class="sec-pane" data-sec-pane="data">
          <h2>Запросы о персональных данных</h2>
          <p class="small muted">Удалить, выдать копию или исправить данные. Гости удаляют свои данные
          сами кнопкой в профиле приложения — сразу, здесь такие запросы видны уже выполненными; письма
          и звонки заводите здесь. Срок ответа — 10 рабочих дней с получения запроса, на исправление —
          7 рабочих дней (ст. 20 и 21 152-ФЗ); просроченные подсвечены.</p>
          <div id="sec-requests"><div class="spinner"></div></div>
          <div class="card">
            <div style="font-weight:600;margin-bottom:8px">Новый запрос</div>
            <div class="row" style="flex-wrap:wrap;gap:8px">
              <select id="f-dr-subject" style="width:auto;margin:0">
                <option value="guest">Гость</option>
                <option value="owner">Владелец заведения</option>
                <option value="other">Другое лицо</option>
              </select>
              <select id="f-dr-kind" style="width:auto;margin:0">
                <option value="delete">Удалить данные</option>
                <option value="export">Выдать копию данных</option>
                <option value="correct">Исправить данные</option>
              </select>
            </div>
            <input id="f-dr-contact" placeholder="Телефон или email" style="margin-top:8px">
            <input id="f-dr-note" placeholder="Комментарий: откуда пришёл запрос, что именно просят">
            <button type="button" class="btn btn-ghost" id="f-dr-create" style="width:auto">Завести запрос</button>
            <div id="f-dr-error" class="small" style="color:var(--danger);margin-top:6px"></div>
          </div>

          <h2>Найти гостя по телефону</h2>
          <div class="card">
            <div class="row" style="gap:8px">
              <input id="f-guest-phone" class="grow" type="tel" placeholder="+7 999 123-45-67" style="margin:0">
              <button type="button" class="btn btn-ghost" id="f-guest-find" style="width:auto">Найти</button>
            </div>
            <div id="sec-guest-found" style="margin-top:8px"></div>
          </div>

          <h2>Журнал удалений данных</h2>
          <p class="small muted">Обезличенные гости, удалённые демо-заведения и заведения и сети, стёртые
          после окончания льготного периода неоплаты.</p>
          <div id="sec-deletions"><div class="spinner"></div></div>
        </div>
      </div>
    </div>
  `;

  document.querySelectorAll('.f-admin-tab').forEach((el) => {
    el.onclick = () => {
      const tab = el.dataset.tab;
      document.querySelectorAll('.f-admin-tab').forEach((b) => b.classList.toggle('active', b === el));
      document.querySelectorAll('.admin-tab-panel').forEach((p) => p.classList.toggle('active', p.dataset.panel === tab));
      const topbarTab = document.querySelector('.dash-topbar-tab');
      if (topbarTab) topbarTab.textContent = ADMIN_NAV.find((t) => t.id === tab)?.label || '';
      closeAdminNav();
    };
  });
  const adminNavDrawer = $('admin-nav-drawer');
  const adminNavBackdrop = $('admin-nav-backdrop');
  function closeAdminNav() {
    adminNavDrawer?.classList.remove('open');
    adminNavBackdrop?.classList.remove('open');
  }
  if ($('f-admin-nav-open')) {
    $('f-admin-nav-open').onclick = () => {
      adminNavDrawer?.classList.add('open');
      adminNavBackdrop?.classList.add('open');
    };
  }
  if (adminNavBackdrop) adminNavBackdrop.onclick = closeAdminNav;
  if ($('f-admin-signout')) $('f-admin-signout').onclick = () => signOut(state.auth);

  watchAdminData();
  // Отметка входа в панель (IP, браузер) — см. handleRecordAdminLogin в
  // saas-gateway. Сбой не мешает работе панели.
  callSaasGateway('recordAdminLogin', {}).catch(() => {});
}

function watchAdminData() {
  watchAllTenants();
  watchAuditLog();
  watchPlans();
  watchAnalytics();
  watchBankInvoicesAdmin();
  watchSuperAdmins();
  watchAllBuildJobs();
  watchAdminInfra();
  watchAdminBroadcasts();
  watchAdminSupportTickets();
  watchSupportBotAdmin();
  watchAdminPartners();
  watchSecurity();
}

// ИИ-бот поддержки в Telegram (saas-gateway/support-bot.js): токен, рабочая
// группа с «Темами», сотрудники, провайдер ИИ, база знаний. Токен и ключ ИИ
// уходят только на сервер и хранятся там зашифрованными — обратно в панель
// не возвращаются.
function watchSupportBotAdmin() {
  const body = $('admin-support-bot');
  let st = null;
  let loadError = '';
  let groupCode = null;
  let knowledge = null;
  let saving = false;
  let checking = false;
  // Черновик списка ключей ИИ: правки живут здесь до «Сохранить».
  let provDraft = null;
  const SB_VENDORS_FALLBACK = [
    { id: 'tooken', title: 'Tooken Club', baseUrl: 'https://tooken.club/v1', light: 'gpt-4o-mini', heavy: 'gpt-4o', hint: 'Ключ из кабинета tooken.club' },
    { id: 'custom', title: 'Свой шлюз', baseUrl: '', light: '', heavy: '', hint: 'OpenAI-совместимый адрес …/v1' },
  ];
  const sbVendors = () => (st && st.ai && st.ai.vendors) || SB_VENDORS_FALLBACK;
  const sbVendor = (id) => sbVendors().find((v) => v.id === id) || sbVendors()[sbVendors().length - 1];
  const draftFrom = (s) => {
    const list = (s && s.ai && s.ai.providers) || [];
    return list.length ? list.map((p) => ({ ...p, apiKey: '' }))
      : [{ id: '', vendor: 'tooken', baseUrl: '', light: '', heavy: '', apiKey: '', enabled: true, hasKey: false, status: null, usage: null }];
  };
  const provStatus = (p) => {
    if (!p.enabled) return '<span class="muted">⏸ выключен</span>';
    if (!p.hasKey && !p.apiKey) return '<span style="color:var(--danger)">нет ключа</span>';
    const x = p.status;
    const used = p.usage && p.usage.calls ? ` · сегодня ${p.usage.calls} отв.` : '';
    if (!x) return `<span class="muted">ещё не отвечал${used}</span>`;
    if (x.state === 'ok') return `<span style="color:var(--success)">✓ работает${used}</span>`;
    const until = x.until && x.until > Date.now() ? ` до ${new Date(x.until).toLocaleTimeString('ru-RU', { hour: '2-digit', minute: '2-digit' })}` : '';
    return `<span style="color:${x.state === 'exhausted' ? 'var(--warning)' : 'var(--danger)'}">${x.state === 'exhausted' ? '🪫' : '⚠️'} ${esc(x.text || x.state)}${until}</span>`;
  };

  const load = async () => {
    try {
      st = (await callSaasGateway('supportBotStatus', {})).data;
      loadError = '';
      if (!provDraft) provDraft = draftFrom(st);
    } catch (e) {
      loadError = e?.status === 404 ? 'Сервер ещё не обновлён до версии с ботом поддержки — обновится сам после выкладки.' : (e?.message || String(e));
    }
    draw();
  };
  const loadKnowledge = async () => {
    try {
      knowledge = fromWire((await callSaasGateway('supportKnowledge', {})).data.knowledge || []);
    } catch (e) {
      knowledge = [];
    }
    draw();
  };

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    if (!st && !loadError) { body.innerHTML = '<div class="spinner"></div>'; return; }
    const s = st || {};
    if (!provDraft) provDraft = draftFrom(s);
    const g = s.group;
    const groupLine = !s.groupChatId ? '<span style="color:var(--warning)">не подключена</span>'
      : g && g.admin && g.canManageTopics ? `✓ ${esc(g.title || String(s.groupChatId))}`
        : `<span style="color:var(--danger)">${esc(g?.title || String(s.groupChatId))}: ${g?.error ? esc(g.error) : 'боту нужны права администратора с «Управлением темами»'}</span>`;
    const usage = s.usage || {};
    renderKeepingInputs(body, `
      <div class="card">
        <div class="row" style="justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap">
          <b>🤖 ИИ-бот поддержки в Telegram</b>
          <span class="small" style="font-weight:700;color:${s.connected ? 'var(--success)' : 'var(--warning)'}">
            ${s.connected ? `Работает · <a href="https://t.me/${esc(s.username)}" target="_blank" rel="noopener">@${esc(s.username)}</a>` : 'Не подключён'}
          </span>
        </div>
        ${loadError ? `<p class="small" style="color:var(--danger)">${esc(loadError)}</p>` : ''}
        <p class="small muted" style="margin-top:6px">Клиенты пишут боту — ИИ отвечает сразу, видя подписку, кассы, сборки и ошибки заведения.
          Каждое обращение — отдельная тема в вашей группе. Ответили в теме сами — ИИ замолкает. Слова «оператор», «верните деньги», жалобы — сразу к вам.</p>
        <details style="margin:8px 0">
          <summary class="small" style="cursor:pointer;font-weight:600">Как подключить — 6 шагов</summary>
          <ol class="small" style="margin:8px 0 0 18px;line-height:1.6">
            <li>В Telegram откройте <a href="https://t.me/BotFather" target="_blank" rel="noopener">@BotFather</a> → <b>/newbot</b> → придумайте имя (например «ZalPOS Поддержка») → скопируйте токен. Отдельный бот, не бот заведения.</li>
            <li>Создайте группу для сотрудников поддержки → настройки группы → <b>«Темы»</b> → включить.</li>
            <li>Добавьте бота в группу → сделайте <b>администратором</b> с правами <b>«Управление темами»</b>, <b>«Блокировка участников»</b> и <b>«Удаление сообщений»</b>.</li>
            <li>Вставьте токен ниже и нажмите «Сохранить». Затем впишите ID группы или нажмите «Код для группы» и отправьте код в группу.</li>
            <li>Впишите Telegram ID сотрудников (узнать: написать <a href="https://t.me/userinfobot" target="_blank" rel="noopener">@userinfobot</a>) — им придёт сигнал «🔴 Нужен человек». Каждый один раз жмёт у бота «Старт».</li>
            <li>Закройте группу: настройки → <b>«Тип группы» → «Частная»</b>, в ссылке-приглашении включите <b>«Заявки на вступление»</b>. Бот сам примет сотрудников из списка, остальным откажет, а вошедших по старой ссылке уберёт.</li>
          </ol>
        </details>
        <label class="field"><span>Токен бота</span>
          <input type="password" autocomplete="off" id="f-sb-token" placeholder="${s.connected ? '✓ сохранён · пусто — не менять' : '123456789:AA…  из @BotFather'}">
        </label>
        <label class="field"><span>ID группы поддержки</span>
          <input id="f-sb-group" inputmode="numeric" value="${esc(s.groupChatId ? String(s.groupChatId) : '')}" placeholder="-1001234567890">
        </label>
        <div class="row" style="gap:8px;align-items:center;flex-wrap:wrap;margin:-4px 0 8px">
          <span class="small muted">Группа: ${groupLine}</span>
          ${s.connected ? '<button class="btn-link" id="f-sb-code" style="width:auto">Код для группы</button>' : ''}
        </div>
        ${groupCode ? `
          <div class="card" style="background:var(--surface-2)">
            <div class="small">Отправьте в группу (действует 30 минут):</div>
            <div class="row" style="gap:8px;align-items:center;margin-top:6px">
              <code style="font-size:16px;font-weight:700">${esc(groupCode)}</code>
              <button class="btn-link" id="f-sb-code-copy" style="width:auto">Скопировать</button>
            </div>
          </div>` : ''}
        <label class="field"><span>Telegram ID сотрудников поддержки</span>
          <textarea id="f-sb-staff" rows="3" placeholder="123456789 Константин&#10;987654321 Мария">${esc(s.staff || '')}</textarea>
        </label>

        <label class="field"><span>Администраторы бота — кнопка «⚙️ Админка» в Telegram</span>
          <textarea id="f-sb-admins" rows="2" placeholder="123456789 Константин">${esc(s.admins || '')}</textarea>
        </label>

        <div style="margin-top:12px;font-weight:700">ИИ</div>
        <label class="row" style="gap:8px;align-items:center;margin:6px 0">
          <input type="checkbox" id="f-sb-ai-on" style="width:auto" ${s.aiEnabled === false ? '' : 'checked'}>
          <span class="small">ИИ отвечает первым (выключите — все обращения сразу к людям)</span>
        </label>
        <label class="row" style="gap:8px;align-items:center;margin:6px 0">
          <input type="checkbox" id="f-sb-autolearn" style="width:auto" ${s.autoLearn === false ? '' : 'checked'}>
          <span class="small">Автообучение: бот сам запоминает решения из диалогов — прежде всего ваши ответы и ответы сотрудников</span>
        </label>
        <label class="row" style="gap:8px;align-items:center;margin:6px 0">
          <input type="checkbox" id="f-sb-ru-only" style="width:auto" ${s.ruOnly === false ? '' : 'checked'}>
          <span class="small"><b>Данные только в России</b>: обращения — в кабинете, текст обезличивается на сервере в РФ до облака, Telegram и ИИ, файлы остаются в РФ, клиентам в личке Telegram бот отвечает ссылкой на кабинет. Уведомлять Роскомнадзор о передаче за рубеж не нужно. Выключайте, только если такое уведомление подано</span>
        </label>
        <label class="row" style="gap:8px;align-items:center;margin:6px 0">
          <input type="checkbox" id="f-sb-ai-ru" style="width:auto" ${s.aiRu ? 'checked' : ''}>
          <span class="small">ИИ-провайдер с серверами в России (например, GigaChat или YandexGPT) — тогда ИИ смотрит и сами скриншоты. Без этого ИИ получает текст скриншота, распознанный на сервере в России и очищенный от личных данных</span>
        </label>
        <label class="row" style="gap:8px;align-items:center;margin:6px 0">
          <input type="checkbox" id="f-sb-web-on" style="width:auto" ${s.web && s.web.enabled === false ? '' : 'checked'}>
          <span class="small">Поиск в интернете: по внешним вопросам (законы, банки, ОФД, оборудование, где купить) бот сам ищет, читает страницы и отвечает со ссылкой на источник</span>
        </label>
        <div class="row" style="gap:8px;flex-wrap:wrap;margin:0 0 6px">
          <label class="field" style="flex:1 1 200px;margin:0"><span>Поисковик</span>
            <select id="f-sb-web-provider">
              ${((s.web && s.web.providers) || [{ id: 'auto', title: 'Без ключа (DuckDuckGo)' }]).map((p) => `<option value="${esc(p.id)}" ${((s.web && s.web.provider) || 'auto') === p.id ? 'selected' : ''}>${esc(p.title)}</option>`).join('')}
            </select>
          </label>
          <label class="field" style="flex:1 1 200px;margin:0"><span>Ключ поисковика${s.web && s.web.hasKey ? ' · ✓ сохранён' : ''}</span>
            <input type="password" id="f-sb-web-key" autocomplete="off" placeholder="${s.web && s.web.hasKey ? 'сохранён — оставьте пустым' : 'не нужен для «Без ключа»'}">
          </label>
        </div>
        ${s.web && s.web.lastError ? `<p class="small" style="color:var(--danger);margin:0 0 6px">Поиск: ${esc(s.web.lastError)}</p>` : ''}
        ${s.web ? `<p class="small muted" style="margin:0 0 8px">Сегодня поисков: ${Number(s.web.today) || 0}. Brave, Tavily и Serper надёжнее бесплатного варианта — ключ берётся на их сайтах.</p>` : ''}
        <label class="field"><span>Какой моделью отвечать</span>
          <select id="f-sb-routing">
            ${[['auto', 'Авто — сам выбирает (рекомендуем)'], ['light', 'Всегда лёгкая — дешевле'], ['heavy', 'Всегда сильная — точнее']]
              .map(([k, t]) => `<option value="${k}" ${((s.ai && s.ai.routing) || 'auto') === k ? 'selected' : ''}>${esc(t)}</option>`).join('')}
          </select>
        </label>
        <p class="small muted" style="margin:-4px 0 8px">Авто: простые вопросы — лёгкая модель (в 10–20 раз дешевле), юридические, расчёты и долгие диалоги — сильная. Ключи — по порядку: бот пишет через верхний, а когда у него кончились токены или он не отвечает — сам переходит к следующему и пишет админам. Модели можно не указывать — бот выберет сам.</p>
        ${(provDraft || []).map((p, i) => {
          const v = sbVendor(p.vendor);
          return `
          <div class="card" style="background:var(--surface-2);padding:12px">
            <div class="row" style="justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
              <b class="small">${i + 1}. ${esc(v.title)}</b>
              <span class="small">${provStatus(p)}</span>
            </div>
            <label class="field"><span>Провайдер</span>
              <select class="f-sb-p" data-i="${i}" data-f="vendor">${sbVendors().map((x) => `<option value="${esc(x.id)}" ${x.id === p.vendor ? 'selected' : ''}>${esc(x.title)}</option>`).join('')}</select>
            </label>
            <label class="field"><span>API-ключ</span>
              <input type="password" autocomplete="off" class="f-sb-p" data-i="${i}" data-f="apiKey" value="${esc(p.apiKey || '')}" placeholder="${esc(p.hasKey ? '✓ сохранён · пусто — не менять' : v.hint || '')}">
            </label>
            <div class="row" style="gap:8px;flex-wrap:wrap">
              <label class="field grow"><span>Лёгкая модель</span>
                <input class="f-sb-p" data-i="${i}" data-f="light" value="${esc(p.light || '')}" placeholder="${esc(v.light ? `авто: ${v.light}` : 'авто — выберет бот')}">
              </label>
              <label class="field grow"><span>Сильная модель</span>
                <input class="f-sb-p" data-i="${i}" data-f="heavy" value="${esc(p.heavy || '')}" placeholder="${esc(v.heavy ? `авто: ${v.heavy}` : 'авто — выберет бот')}">
              </label>
            </div>
            ${p.medium || p.max ? `<p class="small muted" style="margin:-4px 0 10px">Бот переключает модели по сложности вопроса: лёгкая — <b>${esc(p.light || '—')}</b>, обычная — <b>${esc(p.medium || '—')}</b>, сильная — <b>${esc(p.heavy || '—')}</b>, если не помогло — <b>${esc(p.max || '—')}</b>${p.vision ? `, скриншоты — <b>${esc(p.vision)}</b>` : ''}. Оставьте поля пустыми — бот подберёт лучшие по цене и качеству.</p>` : ''}
            <label class="field"><span>Адрес API${v.id === 'custom' ? '' : ' (необязательно)'}</span>
              <input class="f-sb-p" data-i="${i}" data-f="baseUrl" value="${esc(p.baseUrl && p.baseUrl !== v.baseUrl ? p.baseUrl : '')}" placeholder="${esc(v.baseUrl || 'https://ваш-шлюз/v1')}">
            </label>
            <div class="row" style="justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap">
              <label class="row" style="gap:6px;align-items:center"><input type="checkbox" class="f-sb-p" data-i="${i}" data-f="enabled" style="width:auto" ${p.enabled !== false ? 'checked' : ''}><span class="small">Включён</span></label>
              <span class="row" style="gap:10px">
                ${i > 0 ? `<button class="btn-link f-sb-pm" data-i="${i}" data-d="-1" style="width:auto">↑ выше</button>` : ''}
                <button class="btn-link f-sb-pdel" data-i="${i}" style="width:auto;color:var(--danger)">Удалить</button>
              </span>
            </div>
            ${p.status && p.status.detail && p.status.state !== 'ok' ? `<p class="small muted" style="margin:6px 0 0">${esc(p.status.detail)}</p>` : ''}
          </div>`;
        }).join('')}
        <div class="row" style="gap:10px;flex-wrap:wrap;margin:4px 0 10px">
          ${(provDraft || []).length < 8 ? '<button class="btn" id="f-sb-padd" style="width:auto">➕ Добавить ключ</button>' : ''}
          ${s.connected ? `<button class="btn" id="f-sb-check" style="width:auto" ${checking ? 'disabled' : ''}>${checking ? 'Проверяю…' : '🧪 Проверить ключи'}</button>` : ''}
        </div>
        <div class="row" style="gap:10px;flex-wrap:wrap">
          <label class="field grow"><span>Пауза ИИ после ответа человека, ч</span>
            <input id="f-sb-pause" type="number" min="1" max="72" value="${esc(String(s.humanPauseHours || 12))}">
          </label>
          <label class="field grow"><span>Ответов ИИ в сутки, не больше</span>
            <input id="f-sb-limit" type="number" min="10" max="5000" value="${esc(String(s.dailyAiLimit || 300))}">
          </label>
        </div>
        <label class="field"><span>Часы работы людей (видит клиент)</span>
          <input id="f-sb-hours" value="${esc(s.workHours || '')}" placeholder="ежедневно с 10:00 до 22:00 МСК">
        </label>
        <button class="btn btn-primary" id="f-sb-save" ${saving ? 'disabled' : ''}>${saving ? 'Сохраняю…' : (s.connected ? 'Сохранить' : 'Подключить бота')}</button>
        ${s.connected ? `
          <p class="small muted" style="margin-top:10px">
            Сегодня ИИ ответил ${Number(usage.calls) || 0} раз (${(Number(usage.tokens) || 0).toLocaleString('ru-RU')} токенов${usage.balance ? `, с баланса ≈ ${Math.round(Number(usage.balance)).toLocaleString('ru-RU')}` : ''})${usage.byTier ? ` · ${['light', 'medium', 'heavy', 'max'].filter((k) => usage.byTier[k]).map((k) => `${{ light: 'лёгкая', medium: 'обычная', heavy: 'сильная', max: 'максимум' }[k]} ${usage.byTier[k]}`).join(', ')}` : ''} ·
            база решений: ${Number(s.knowledge) || 0} · статей в знаниях: ${Number(s.guideArticles) || 0} · файлов кода: ${Number(s.codeFiles) || 0}
          </p>` : ''}
        ${s.lastError ? `<p class="small" style="color:var(--danger)">Последняя ошибка: ${esc(s.lastError)}</p>` : ''}
        <div style="margin-top:14px;padding-top:12px;border-top:1px solid var(--border)">
          <b class="small">Старые данные поддержки</b>
          <p class="small muted" style="margin:4px 0 8px">Удалить обращения, пришедшие в Telegram (с сообщениями, файлами и памятью бота), обезличить обращения из кабинета, записанные до обезличивания, и удалить старые темы в группе сотрудников. Новые темы появятся сами.</p>
          <button type="button" class="btn btn-ghost" id="f-sb-purge" style="width:auto;color:var(--danger)">Удалить и обезличить…</button>
        </div>
        ${s.connected ? `
          <details id="f-sb-kb-details" style="margin-top:8px" ${knowledge ? 'open' : ''}>
            <summary class="small" style="cursor:pointer;font-weight:600">📚 Чему научился бот</summary>
            ${knowledge === null ? '<p class="small muted">Откройте, чтобы загрузить.</p>' : (knowledge.length ? knowledge.map((k) => `
              <div style="padding:8px 0;border-bottom:1px solid var(--border)">
                <div class="row" style="justify-content:space-between;gap:8px;align-items:flex-start">
                  <div class="small grow" style="min-width:0"><b>${esc(k.q || '')}</b>
                    <div class="muted rich-text" style="margin-top:2px">${esc(k.a || '')}</div>
                    <div class="muted" style="margin-top:2px">использован ${Number(k.uses) || 0} · помог ${Number(k.helpful) || 0}${k.createdBy ? ` · ${esc(k.createdBy)}` : ''}</div>
                  </div>
                  <button class="btn-link f-sb-kb-del" data-id="${esc(k.id)}" style="width:auto;color:var(--danger)">Удалить</button>
                </div>
              </div>`).join('') : '<p class="small muted">Пока пусто. Бот сам запоминает решения, когда вы или сотрудник ответили клиенту и вопрос решён, — обобщённо, без персональных данных. Можно и вручную: в теме обращения «📚 Запомнить».</p>')}
          </details>` : ''}
      </div>
    `);

    document.querySelectorAll('.f-sb-p').forEach((el) => {
      const apply = () => {
        const p = provDraft[Number(el.dataset.i)];
        if (!p) return;
        const f = el.dataset.f;
        if (f === 'enabled') p.enabled = el.checked;
        else if (f === 'vendor') {
          p.vendor = el.value;
          p.baseUrl = '';
          p.light = '';
          p.heavy = '';
          draw();
        } else p[f] = el.value;
      };
      el.oninput = apply;
      el.onchange = apply;
    });
    document.querySelectorAll('.f-sb-pm').forEach((el) => {
      el.onclick = () => {
        const i = Number(el.dataset.i);
        [provDraft[i - 1], provDraft[i]] = [provDraft[i], provDraft[i - 1]];
        draw();
      };
    });
    document.querySelectorAll('.f-sb-pdel').forEach((el) => {
      el.onclick = async () => {
        const p = provDraft[Number(el.dataset.i)];
        if (p && p.hasKey && !(await uiConfirm('Удалить этот ключ из бота? Он сотрётся после «Сохранить».'))) return;
        provDraft.splice(Number(el.dataset.i), 1);
        draw();
      };
    });
    if ($('f-sb-padd')) {
      $('f-sb-padd').onclick = () => {
        provDraft.push({ id: '', vendor: 'tooken', baseUrl: '', light: '', heavy: '', apiKey: '', enabled: true, hasKey: false, status: null, usage: null });
        draw();
      };
    }
    if ($('f-sb-check')) {
      $('f-sb-check').onclick = async () => {
        checking = true;
        draw();
        try {
          st = (await callSaasGateway('supportBotAiCheck', {})).data;
          const keep = provDraft;
          provDraft = draftFrom(st).map((p, i) => ({ ...p, apiKey: (keep.find((k) => k.id && k.id === p.id) || keep[i] || {}).apiKey || '' }));
          const bad = (st.ai.providers || []).filter((p) => p.enabled && p.status && p.status.state !== 'ok');
          toast(bad.length ? `Не работают: ${bad.map((p) => p.title).join(', ')}` : 'Все ключи работают');
        } catch (e) {
          toast(e?.message || String(e));
        } finally {
          checking = false;
          draw();
        }
      };
    }
    if ($('f-sb-purge')) $('f-sb-purge').onclick = async () => {
      const btn = $('f-sb-purge');
      btn.disabled = true;
      try {
        const n = (await callSaasGateway('supportBotPurgeForeign', { dryRun: true })).data;
        if (!n.telegramTickets && !n.cabinetTickets && !n.topics) { toast('Удалять нечего — старых данных нет'); return; }
        if (!(await uiConfirm(`Удалить обращений из Telegram: ${n.telegramTickets}, обезличить обращений из кабинета: ${n.cabinetTickets}, удалить тем в группе сотрудников: ${n.topics}?\n\nОтменить это нельзя.`))) return;
        const r = (await callSaasGateway('supportBotPurgeForeign', {})).data;
        toast(`Готово: удалено ${r.telegramTickets}, обезличено ${r.cabinetTickets}, тем удалено ${r.removedTopics}`);
      } catch (e) {
        toast(`Не удалось: ${e?.message || e}`);
      } finally {
        btn.disabled = false;
      }
    };
    $('f-sb-save').onclick = async () => {
      const payload = {
        token: $('f-sb-token').value.trim(),
        groupChatId: $('f-sb-group').value.trim(),
        staff: $('f-sb-staff').value,
        admins: $('f-sb-admins').value,
        aiEnabled: $('f-sb-ai-on').checked,
        autoLearn: $('f-sb-autolearn').checked,
        ruOnly: $('f-sb-ru-only').checked,
        aiRu: $('f-sb-ai-ru').checked,
        web: { enabled: $('f-sb-web-on').checked, provider: $('f-sb-web-provider').value, key: $('f-sb-web-key').value.trim() },
        ai: {
          routing: $('f-sb-routing').value,
          providers: provDraft.map((p) => ({
            id: p.id || undefined, vendor: p.vendor, apiKey: (p.apiKey || '').trim(), enabled: p.enabled !== false,
            light: (p.light || '').trim(), heavy: (p.heavy || '').trim(),
            baseUrl: (p.baseUrl || '').trim() || sbVendor(p.vendor).baseUrl,
          })),
        },
        humanPauseHours: Number($('f-sb-pause').value) || 12,
        dailyAiLimit: Number($('f-sb-limit').value) || 300,
        workHours: $('f-sb-hours').value.trim(),
      };
      if (!payload.token && !(st && st.connected)) { toast('Вставьте токен бота из @BotFather'); return; }
      if (String(payload.groupChatId) === String(st?.groupChatId || '')) delete payload.groupChatId;
      saving = true;
      draw();
      try {
        st = (await callSaasGateway('supportBotSetup', payload)).data;
        loadError = '';
        provDraft = draftFrom(st);
        if ($('f-sb-token')) $('f-sb-token').value = '';
        toast(st.connected ? 'Бот поддержки сохранён' : 'Сохранено');
      } catch (e) {
        toast(e?.message || String(e));
      } finally {
        saving = false;
        draw();
      }
    };
    if ($('f-sb-code')) {
      $('f-sb-code').onclick = async () => {
        try {
          groupCode = (await callSaasGateway('supportBotGroupCode', {})).data.command;
          draw();
        } catch (e) {
          toast(e?.message || String(e));
        }
      };
    }
    if ($('f-sb-code-copy')) $('f-sb-code-copy').onclick = () => copyToClipboard(groupCode);
    const kbDetails = $('f-sb-kb-details');
    if (kbDetails) kbDetails.ontoggle = () => { if (kbDetails.open && knowledge === null) loadKnowledge(); };
    document.querySelectorAll('.f-sb-kb-del').forEach((el) => {
      el.onclick = async () => {
        if (!(await uiConfirm('Удалить запись из базы знаний бота?'))) return;
        try {
          await callSaasGateway('supportKnowledge', { deleteId: el.dataset.id });
          knowledge = (knowledge || []).filter((k) => k.id !== el.dataset.id);
          draw();
        } catch (e) {
          toast(`Не удалось удалить: ${e?.message || e}`);
        }
      };
    });
  };

  draw();
  load();
}

// Обращения всех заведений. Переписку грузим только для раскрытого тикета,
// как selectTicket() в кабинете владельца.
function watchAdminSupportTickets() {
  const body = $('admin-support');
  let tickets = [];
  let tenantNames = new Map();
  // Приоритетная поддержка — по тарифу заведения (у точки сети — тариф сети).
  const tenantPlan = new Map();
  const chainPlan = new Map();
  let planPriority = new Map();
  const isPriority = (t) => planPriority.get(tenantPlan.get(t.tenantId)) === true;
  let expandedId = null;
  let messages = null;
  let messagesTimer = null;
  const adminDraftFiles = [];
  // Папки: вопросы клиентов из кабинета, посетителей лендинга и из Telegram.
  const FOLDERS = [
    ['platform', '🏪 Вопросы с платформы'],
    ['site', '🌐 Вопросы с лендинга'],
    ['partner', '🤝 Менеджеры'],
    ['telegram', '✈️ Telegram'],
  ];
  const folderOf = (t) => (t.channel === 'site' ? 'site' : t.channel === 'partner' ? 'partner' : t.tenantId || t.channel !== 'telegram' ? 'platform' : 'telegram');
  let folder = 'platform';
  // «Гость 4821» — постоянный номер браузера посетителя (не имя).
  const ticketWho = (t) => (t.channel === 'partner' ? `Менеджер ${t.partnerTag || ''}`.trim() : t.channel === 'site'
    ? `Сайт · ${t.visitorTag ? `Гость ${t.visitorTag}` : 'посетитель'}${t.siteUid ? ' · вошёл в аккаунт' : ''}`
    : t.tenantId ? (tenantNames.get(t.tenantId) || t.tenantId)
      : t.channel === 'telegram' ? `Telegram${t.tgName ? ` · ${t.tgName}` : ''}` : 'Заведение не указано');

  // Переписка открытого обращения — с сервера поддержки, раз в 10 с.
  const loadMessages = async (id) => {
    try {
      const r = fromWire((await callSaasGateway('supportTicketMessages', { ticketId: id })).data);
      if (expandedId !== id) return;
      const list = r.messages || [];
      if (messages && list.length === messages.length) return;
      messages = list;
    } catch (e) {
      if (expandedId !== id || messages) return;
      messages = [];
      toast(`Не удалось загрузить переписку: ${e?.message || e}`);
    }
    draw();
  };
  const selectTicket = (ticketId) => {
    clearInterval(messagesTimer);
    messagesTimer = null;
    expandedId = expandedId === ticketId ? null : ticketId;
    messages = null;
    adminDraftFiles.splice(0);
    if (expandedId) {
      const id = expandedId;
      loadMessages(id);
      messagesTimer = setInterval(() => { if (document.visibilityState === 'visible') loadMessages(id); }, 10000);
    }
    draw();
  };
  sub(() => clearInterval(messagesTimer));

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    if (!tickets.length) {
      body.innerHTML = '<p class="small muted">Обращений пока не было.</p>';
      return;
    }
    // Открытые наверх, среди них — с приоритетной поддержкой по тарифу;
    // sort стабильный, так что внутри групп остаётся порядок запроса —
    // новые сверху.
    const sorted = tickets.filter((t) => folderOf(t) === folder).sort((a, b) => {
      const rank = (t) => (t.status === 'closed' ? 2 : isPriority(t) ? 0 : 1);
      return rank(a) - rank(b);
    });
    const openIn = (f) => tickets.filter((t) => folderOf(t) === f && t.status !== 'closed').length;
    const folders = FOLDERS.filter(([f]) => f !== 'telegram' || tickets.some((t) => folderOf(t) === f));
    const foldersHtml = `<div class="sec-tabs" role="tablist" style="margin-bottom:10px">${folders.map(([f, label]) => `
      <button type="button" class="sec-tab f-admin-folder${f === folder ? ' active' : ''}" role="tab" aria-selected="${f === folder}" data-folder="${f}">${label}${openIn(f) ? ` <span class="muted">(${openIn(f)})</span>` : ''}</button>`).join('')}</div>`;
    renderKeepingInputs(body, `${foldersHtml}<div class="card">${sorted.length ? '' : '<p class="small muted" style="margin:0">В этой папке обращений нет.</p>'}${sorted.map((t) => `
      <div style="padding:8px 0;border-bottom:1px solid var(--border)">
        <div class="row f-admin-ticket-open" data-id="${esc(t.id)}" style="justify-content:space-between;align-items:center;cursor:pointer">
          <div class="small grow" style="min-width:0">
            ${isPriority(t) ? '<span class="cab-plan-badge" style="margin-right:6px">Приоритет</span>' : ''}${t.no ? `<span class="muted">#${esc(String(t.no))}</span> ` : ''}<b>${esc(t.subject || '')}</b> · ${esc(ticketWho(t))}
            <div class="muted">${fmtDateTime(t.updatedAt || t.createdAt)}${t.channel === 'telegram' && t.tenantId ? ' · через Telegram' : t.channel === 'site' && t.tenantId ? ' · с сайта' : ''}</div>
          </div>
          ${t.status === 'closed' ? '<div class="small muted">Решено</div>'
            : t.escalated ? '<div class="small" style="color:var(--danger);font-weight:700;white-space:nowrap">🔴 Нужен человек</div>'
              : t.lastAuthorRole === 'owner' ? '<div class="small" style="color:var(--warning);font-weight:700;white-space:nowrap">Ждёт ответа</div>'
                : `<div class="small muted">${t.lastAuthorRole === 'ai' ? '🤖 Ответил ИИ' : 'Ответили'}</div>`}
        </div>
        ${expandedId === t.id ? `
          <div style="margin-top:10px">
            ${messages === null ? '<div class="spinner"></div>' : (messages.length ? messages.map((m) => `
              <div style="margin:6px 0;padding:8px 10px;border-radius:10px;background:${m.authorRole === 'super_admin' || m.authorRole === 'ai' ? 'var(--surface-2)' : 'transparent'};border:1px solid var(--border)">
                <div class="small muted">${esc(m.authorRole === 'ai' ? '🤖 ИИ-ассистент' : m.authorRole === 'super_admin' ? (m.authorName ? `${m.authorName} · платформа` : 'Платформа') : (m.authorName ? `${m.authorName} · клиент` : t.channel === 'site' ? 'Посетитель сайта' : t.channel === 'partner' ? 'Менеджер' : 'Владелец'))} · ${fmtDateTime(m.createdAt)}</div>
                ${m.text ? `<div class="small rich-text" style="margin-top:2px">${richText(m.text, { bold: m.authorRole !== 'owner' })}</div>` : ''}
                ${attachmentsHtml(t.id, m.attachments)}
              </div>
            `).join('') : '<p class="small muted">Сообщений пока нет.</p>')}
            <textarea class="f-admin-ticket-reply" id="f-admin-reply-${esc(t.id)}" data-id="${esc(t.id)}" rows="2" placeholder="Ответ владельцу… Скриншот — Ctrl+V" style="width:100%;resize:vertical;margin-top:6px"></textarea>
            ${pendingFilesHtml(adminDraftFiles, 'f-admin-rm')}
            <div class="row att-actions">
              <button class="btn btn-primary f-admin-ticket-send" data-id="${esc(t.id)}" style="width:auto">Отправить</button>
              <button type="button" class="btn btn-ghost att-add" id="f-admin-attach" style="width:auto">📎 Прикрепить</button>
              <input type="file" id="f-admin-files" accept="${SUPPORT_ACCEPT}" multiple hidden>
            </div>
            <button class="btn-link f-admin-ticket-toggle" data-id="${esc(t.id)}" data-status="${esc(t.status)}" style="width:auto;margin-top:6px">
              ${t.status === 'closed' ? 'Переоткрыть' : 'Отметить решённым'}
            </button>
          </div>
        ` : ''}
      </div>
    `).join('')}</div>`);

    document.querySelectorAll('.f-admin-ticket-open').forEach((el) => {
      el.onclick = () => selectTicket(el.dataset.id);
    });
    document.querySelectorAll('.f-admin-folder').forEach((el) => {
      el.onclick = () => { folder = el.dataset.folder; if (expandedId) selectTicket(expandedId); else draw(); };
    });
    bindAttachments(body);
    bindAttachPicker({ button: $('f-admin-attach'), input: $('f-admin-files'), pasteInto: expandedId ? $(`f-admin-reply-${expandedId}`) : null, list: adminDraftFiles, redraw: draw });
    document.querySelectorAll('.f-admin-rm').forEach((el) => {
      el.onclick = () => {
        const [gone] = adminDraftFiles.splice(Number(el.dataset.i), 1);
        if (gone && gone.preview) URL.revokeObjectURL(gone.preview);
        draw();
      };
    });
    document.querySelectorAll('.f-admin-ticket-send').forEach((el) => {
      el.onclick = async () => {
        const ticketId = el.dataset.id;
        const textEl = document.querySelector(`.f-admin-ticket-reply[data-id="${ticketId}"]`);
        const text = textEl.value.trim();
        if (!text && !adminDraftFiles.length) return;
        el.disabled = true;
        const files = adminDraftFiles.splice(0);
        textEl.value = '';
        try {
          const attachments = files.length ? await uploadSupportFiles(ticketId, files) : [];
          await callSaasGateway('supportAdminSend', { ticketId, text, attachments });
          dropPreviews(files);
          loadMessages(ticketId);
          loadTickets();
        } catch (e) {
          adminDraftFiles.unshift(...files);
          const back = document.getElementById(`f-admin-reply-${ticketId}`);
          if (back && !back.value.trim()) back.value = text;
          toast(`Не удалось отправить: ${e?.message || e}`);
        } finally {
          el.disabled = false;
          draw();
        }
      };
    });
    document.querySelectorAll('.f-admin-ticket-toggle').forEach((el) => {
      el.onclick = async () => {
        try {
          await callSaasGateway('supportTicketStatus', { ticketId: el.dataset.id, status: el.dataset.status === 'closed' ? 'open' : 'closed' });
          loadTickets();
        } catch (e) {
          toast(`Не удалось изменить статус: ${e?.message || e}`);
        }
      };
    });
  };

  // Обращения — с сервера поддержки (не из Firestore), раз в 20 с.
  let plansLoaded = false;
  let ticketsShown = false;
  let ticketsAlive = true;
  const loadTickets = async () => {
    let list;
    try {
      list = fromWire((await callSaasGateway('supportAdminTickets', {})).data.tickets || []);
    } catch (_) {
      if (!ticketsShown) body.innerHTML = '<p class="small muted">Обращения недоступны.</p>';
      return;
    }
    if (!ticketsAlive) return;
    ticketsShown = true;
    tickets = list;
    await Promise.all([...new Set(tickets.map((t) => t.tenantId))].filter((id) => id && !tenantNames.has(id)).map(async (id) => {
      try {
        const tSnap = await getDoc(doc(state.db, 'tenants', id));
        const t = tSnap.exists() ? tSnap.data() : {};
        tenantNames.set(id, t.name || id);
        let planId = t.planId || null;
        if (t.chainId) {
          if (!chainPlan.has(t.chainId)) {
            const cSnap = await getDoc(doc(state.db, 'chains', t.chainId)).catch(() => null);
            chainPlan.set(t.chainId, cSnap?.exists() ? cSnap.data().planId || null : null);
          }
          planId = chainPlan.get(t.chainId) || planId;
        }
        tenantPlan.set(id, planId);
      } catch (_) {
        tenantNames.set(id, id);
      }
    }));
    if (!plansLoaded) {
      try {
        const plansSnap = await getDocs(collection(state.db, 'plans'));
        planPriority = new Map(plansSnap.docs.map((d) => [d.id, d.data().prioritySupport === true]));
        plansLoaded = true;
      } catch (_) {}
    }
    // Поле ответа набирают — не перерисовываем под рукой.
    const typing = document.activeElement && document.activeElement.classList && document.activeElement.classList.contains('f-admin-ticket-reply');
    if (!typing) draw();
  };
  loadTickets();
  const ticketsTimer = setInterval(() => { if (document.visibilityState === 'visible') loadTickets(); }, 20000);
  sub(() => { ticketsAlive = false; clearInterval(ticketsTimer); });
}

// Объявления пишутся прямо в Firestore: проверять сверх правил
// (isSuperAdmin) нечего.
function watchAdminBroadcasts() {
  const body = $('admin-broadcasts');
  let items = [];
  let editingId = null; // объявление, которое сейчас правят на месте

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    body.innerHTML = items.length ? `<div class="card">${items.map((b) => editingId === b.id ? `
      <div style="padding:10px 0;border-bottom:1px solid var(--border)">
        <label class="field"><span>Заголовок</span>
          <input id="f-bc-edit-title" value="${esc(b.title || '')}">
        </label>
        <label class="field"><span>Текст</span>
          <textarea id="f-bc-edit-body" rows="6">${esc(b.body || '')}</textarea>
        </label>
        <div class="row" style="gap:10px;flex-wrap:wrap">
          <button class="btn btn-primary f-bc-save" data-id="${esc(b.id)}" style="width:auto">Сохранить</button>
          <button class="btn f-bc-cancel" style="width:auto">Отмена</button>
        </div>
      </div>` : `
      <div style="padding:10px 0;border-bottom:1px solid var(--border)">
        <div class="small" style="min-width:0">
          <b>${esc(b.title || '')}</b>${b.active ? '' : ' <span class="muted">(снято)</span>'}
          <div class="muted rich-text">${richText(b.body || '')}</div>
          <div class="muted">${fmtDateTime(b.createdAt)}${b.editedAt ? ` · изменено ${fmtDateTime(b.editedAt)}` : ''}</div>
        </div>
        <div class="row" style="gap:16px;flex-wrap:wrap;margin-top:6px">
          <button class="btn-link f-bc-edit" data-id="${esc(b.id)}" style="width:auto">Изменить</button>
          <button class="btn-link f-broadcast-toggle" data-id="${esc(b.id)}" data-active="${b.active ? '1' : '0'}" style="width:auto">${b.active ? 'Снять' : 'Вернуть'}</button>
          <button class="btn-link f-bc-delete" data-id="${esc(b.id)}" style="width:auto;color:var(--danger)">Удалить</button>
        </div>
      </div>
    `).join('')}</div>` : '<p class="small muted">Объявлений пока не было.</p>';

    document.querySelectorAll('.f-broadcast-toggle').forEach((el) => {
      el.onclick = async () => {
        el.disabled = true;
        try {
          await setDoc(doc(state.db, 'broadcasts', el.dataset.id), { active: el.dataset.active !== '1' }, { merge: true });
        } catch (e) {
          toast(`Не удалось изменить объявление: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
    document.querySelectorAll('.f-bc-edit').forEach((el) => {
      el.onclick = () => { editingId = el.dataset.id; draw(); };
    });
    document.querySelectorAll('.f-bc-cancel').forEach((el) => {
      el.onclick = () => { editingId = null; draw(); };
    });
    document.querySelectorAll('.f-bc-save').forEach((el) => {
      el.onclick = async () => {
        const title = $('f-bc-edit-title').value.trim();
        const text = $('f-bc-edit-body').value.trim();
        if (!title || !text) {
          toast('Заполните заголовок и текст');
          return;
        }
        el.disabled = true;
        try {
          await setDoc(doc(state.db, 'broadcasts', el.dataset.id), { title, body: text, editedAt: Timestamp.fromDate(new Date()) }, { merge: true });
          editingId = null;
          draw();
          toast('Объявление сохранено');
        } catch (e) {
          toast(`Не удалось сохранить: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
    document.querySelectorAll('.f-bc-delete').forEach((el) => {
      el.onclick = async () => {
        if (!(await uiConfirm('Удалить объявление совсем? Владельцы перестанут его видеть, вернуть нельзя.'))) return;
        el.disabled = true;
        try {
          await deleteDoc(doc(state.db, 'broadcasts', el.dataset.id));
          toast('Объявление удалено');
        } catch (e) {
          toast(`Не удалось удалить: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
  };

  sub(onSnapshot(query(collection(state.db, 'broadcasts'), orderBy('createdAt', 'desc'), limit(30)), (snap) => {
    items = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    // Пока правят — не перерисовываем поверх ввода (кроме удаления правимого).
    if (editingId && items.some((b) => b.id === editingId) && document.getElementById('f-bc-edit-title')) return;
    draw();
  }, () => {
    body.innerHTML = '<p class="small muted">Объявления недоступны.</p>';
  }));

  if ($('f-broadcast-publish')) {
    $('f-broadcast-publish').onclick = async () => {
      const titleEl = $('f-broadcast-title');
      const bodyEl = $('f-broadcast-body');
      const title = titleEl.value.trim();
      const text = bodyEl.value.trim();
      if (!title || !text) {
        toast('Заполните заголовок и текст');
        return;
      }
      const btn = $('f-broadcast-publish');
      btn.disabled = true;
      try {
        await addDoc(collection(state.db, 'broadcasts'), {
          title, body: text, active: true, createdAt: Timestamp.fromDate(new Date()), createdBy: state.uid,
        });
        titleEl.value = '';
        bodyEl.value = '';
        toast('Объявление опубликовано');
      } catch (e) {
        toast(`Не удалось опубликовать: ${e?.message || e}`);
      } finally {
        btn.disabled = false;
      }
    };
  }
}

// Воркер забирает сборку за секунды; полчаса в очереди — повод заглянуть.
const STUCK_BUILD_MINUTES = 30;

// Жив ли saas-gateway, сколько сборок зависло и ручной пересчёт лимитов
// (сервер и так пересчитывает их раз в сутки). Зависшие считаем отдельным
// запросом: watchAllBuildJobs видит только последние 50 сборок.
function watchAdminInfra() {
  const statusEl = $('admin-infra-gateway-status');
  netFetch(`${SAAS_GATEWAY_URL}/health`, {}, 15000)
    .then((r) => {
      if (!statusEl) return;
      statusEl.innerHTML = r.ok
        ? '<span style="color:var(--primary)">● жив</span>'
        : `<span style="color:var(--danger)">● ошибка ${r.status}</span>`;
    })
    .catch(() => {
      if (statusEl) statusEl.innerHTML = '<span style="color:var(--danger)">● недоступен</span>';
    });

  const stuckEl = $('admin-infra-stuck-count');
  sub(onSnapshot(query(collection(state.db, 'buildJobs'), where('status', '==', 'queued')), (snap) => {
    if (!stuckEl) return;
    const threshold = Date.now() - STUCK_BUILD_MINUTES * 60 * 1000;
    const stuck = snap.docs.filter((d) => {
      const createdAt = d.data().createdAt;
      const ms = createdAt && typeof createdAt.toDate === 'function' ? createdAt.toDate().getTime() : 0;
      return ms && ms < threshold;
    }).length;
    stuckEl.textContent = String(stuck);
    stuckEl.style.color = stuck > 0 ? 'var(--danger)' : '';
  }, () => {
    if (stuckEl) stuckEl.textContent = '—';
  }));

  if ($('f-recalculate-usage')) {
    $('f-recalculate-usage').onclick = async (e) => {
      const btn = e.currentTarget;
      btn.disabled = true;
      const original = btn.textContent;
      btn.textContent = 'Пересчитываем…';
      try {
        await callSaasGateway('recalculateUsage', {});
        toast('Лимиты пересчитаны');
      } catch (err) {
        toast(err.message || 'Не удалось пересчитать');
      } finally {
        btn.disabled = false;
        btn.textContent = original;
      }
    };
  }
}

function watchAllTenants() {
  const body = $('admin-body');
  const attentionBody = $('admin-attention');
  // 200 последних без пагинации, поиск — по загруженному списку. Когда
  // заведений станет больше, понадобится курсор.
  const q = query(collection(state.db, 'tenants'), orderBy('createdAt', 'desc'), limit(200));
  let allTenants = [];
  let plans = [];
  // «Подробнее»: команду, код, заметки и историю грузим только для раскрытых
  // карточек — для всех 200 сразу это дорого.
  const expandedIds = new Set();
  const detailsCache = new Map();

  const ensureDetailsLoaded = async (tenantId) => {
    try {
      const [membersSnap, inviteSnap, notesSnap, historySnap] = await Promise.all([
        getDocs(query(collection(state.db, 'tenantMembers'), where('tenantId', '==', tenantId))),
        getDoc(doc(state.db, 'tenants', tenantId, 'settings', 'deviceInvite')),
        getDoc(doc(state.db, 'tenants', tenantId, 'internal', 'adminNotes')),
        getDocs(query(collection(state.db, 'auditLogs'), where('tenantId', '==', tenantId), orderBy('createdAt', 'desc'), limit(20))),
      ]);
      detailsCache.set(tenantId, {
        members: membersSnap.docs.map((d) => d.data()),
        invite: inviteSnap.exists() ? inviteSnap.data() : null,
        notes: notesSnap.exists() ? (notesSnap.data().text || '') : '',
        history: historySnap.docs.map((d) => d.data()),
      });
    } catch (_) {
      detailsCache.set(tenantId, { members: [], invite: null, notes: '', history: [] });
    }
    draw();
  };

  // Хранение персональных данных (saas-gateway, pii-migrate.js): состояние
  // грузим вместе с деталями, а пока идёт перенос или очистка — опрашиваем.
  const piiState = new Map(); // tenantId → ответ status | { error }
  const piiPolls = new Set();
  const loadPiiState = async (tenantId) => {
    try {
      piiState.set(tenantId, (await callSaasGateway('piiMigration', { tenantId, action: 'status' })).data);
    } catch (e) {
      piiState.set(tenantId, { error: e?.message || String(e) });
    }
    draw();
    const st = piiState.get(tenantId);
    if (st && st.running && expandedIds.has(tenantId) && !piiPolls.has(tenantId)) {
      piiPolls.add(tenantId);
      setTimeout(() => { piiPolls.delete(tenantId); if (expandedIds.has(tenantId)) loadPiiState(tenantId); }, 4000);
    }
  };

  const piiStep = async (tenantId, step) => {
    const st = piiState.get(tenantId) || {};
    const opts = { tenantId, action: step === 'scrubCheck' ? 'scrub' : step, dryRun: step === 'scrubCheck' };
    let fresh = false;
    if (step === 'switch') {
      const notReady = (st.devices || []).filter((d) => !d.ready);
      const text = 'Перевести заведение на хранение данных только в РФ? Кассы, приложение и сервер перестанут '
        + 'писать имена и телефоны в Firestore.';
      if (notReady.length) {
        if (!(await uiConfirm(`${text}\n\nНе обновлены: ${notReady.map((d) => d.name).join(', ')}. Если эти устройства `
          + 'больше не используются — продолжить. Если используются — сначала обновите их, иначе на них пропадут имена.'))) return;
        if (!(await reauthenticate('переключить заведение с необновлёнными кассами'))) return;
        opts.force = true;
        fresh = true;
      } else if (!(await uiConfirm(text))) {
        return;
      }
    } else if (step === 'scrub') {
      if (!(await uiConfirm('Очистить Firestore? Имена и телефоны, которые уже есть в справочнике в РФ, будут удалены '
        + 'из базы за рубежом. Сначала сделайте пробный проход. Отменить нельзя (копия остаётся в РФ).'))) return;
      if (!(await reauthenticate('очистить персональные данные в Firestore'))) return;
      fresh = true;
    }
    try {
      await callSaasGateway('piiMigration', opts, { forceRefresh: fresh });
      toast(step === 'switch' ? 'Старые записи перенесены — отметка поставлена' : 'Запущено — ход виден в карточке');
    } catch (e) {
      toast(`Не удалось: ${e?.message || e}`);
    }
    loadPiiState(tenantId);
  };

  const piiJobLine = (label, job) => {
    if (!job) return '';
    if (job.state === 'running') return `<div class="small">${label}: идёт…</div>`;
    if (job.state === 'failed') return `<div class="small" style="color:var(--danger)">${label}: ошибка — ${esc(job.error || '')}</div>`;
    const sum = (o) => Object.values(o || {}).reduce((a, b) => a + (Number(b) || 0), 0);
    const extra = job.removed !== undefined
      ? ` · убрано из записей: ${sum(job.removed)}, не сверено: ${sum(job.unverified)}${job.guests === 'skipped' ? ' · общие профили сети — после перевода всех точек' : ''}`
      : job.filled !== undefined ? ` · дописано в РФ: ${job.filled}` : '';
    return `<div class="small">${label}: ${job.finishedAt ? fmtDateTime(Timestamp.fromMillis(job.finishedAt)) : 'готово'}${extra}</div>`;
  };

  const renderPiiBlock = (t) => {
    const st = piiState.get(t.id);
    if (!st) return '<div class="small muted">Загрузка…</div>';
    if (st.error) return `<div class="small" style="color:var(--danger)">${esc(st.error)}</div>`;
    const rf = st.mode === 'rf';
    const ready = (st.devices || []).filter((d) => d.ready).length;
    const total = (st.devices || []).length;
    const notReady = (st.devices || []).filter((d) => !d.ready);
    const scrubOpen = rf && st.scrubAfter && Date.now() >= st.scrubAfter;
    const btn = (step, label) => `<button class="btn-link f-pii-step" data-id="${esc(t.id)}" data-step="${step}" style="width:auto"${st.running ? ' disabled' : ''}>${label}</button>`;
    return `
      <div class="small" style="font-weight:600">${rf ? '✓ Старые записи перенесены в РФ' : 'Старые записи ещё не перенесены в РФ — перенос идёт сам, по заведению в час'}</div>
      <div class="small muted">Новые имена и телефоны у всех заведений пишутся только в РФ. Очистка Firestore — сама, ночью, через сутки после переноса, когда кассы обновлены (но не позже чем через неделю).</div>
      <div class="small muted">Кассы на новой сборке: ${ready} из ${total}${notReady.length ? ` · не обновлены: ${esc(notReady.map((d) => d.name).join(', '))}` : ''}</div>
      ${piiJobLine('Перенос в РФ', st.copy)}
      ${piiJobLine('Пробная очистка', st.scrubCheck)}
      ${piiJobLine('Очистка Firestore', st.scrub)}
      ${rf && !scrubOpen && st.scrubAfter ? `<div class="small muted">Очистка доступна с ${fmtDateTime(Timestamp.fromMillis(st.scrubAfter))}</div>` : ''}
      <div class="row" style="gap:12px;flex-wrap:wrap;margin-top:6px">
        ${btn('copy', rf ? 'Дописать в РФ ещё раз' : '1. Перенести в РФ')}
        ${rf ? '' : btn('switch', '2. Переключить')}
        ${rf ? btn('scrubCheck', 'Пробная очистка') : ''}
        ${scrubOpen ? btn('scrub', '3. Очистить Firestore') : ''}
        ${btn('refresh', 'Обновить')}
      </div>`;
  };

  const toggleTenantDetail = (tenantId) => {
    if (expandedIds.has(tenantId)) {
      expandedIds.delete(tenantId);
      draw();
    } else {
      expandedIds.add(tenantId);
      draw();
      if (!detailsCache.has(tenantId)) ensureDetailsLoaded(tenantId);
      loadPiiState(tenantId);
    }
  };

  const saveTenantNotes = async (tenantId) => {
    const el = document.querySelector(`.f-tenant-notes[data-id="${tenantId}"]`);
    const btn = document.querySelector(`.f-tenant-notes-save[data-id="${tenantId}"]`);
    if (!el) return;
    if (btn) btn.disabled = true;
    try {
      await setDoc(doc(state.db, 'tenants', tenantId, 'internal', 'adminNotes'), {
        text: el.value, updatedAt: Timestamp.fromDate(new Date()), updatedBy: state.uid,
      }, { merge: true });
      const cached = detailsCache.get(tenantId) || { members: [], invite: null };
      cached.notes = el.value;
      detailsCache.set(tenantId, cached);
      toast('Заметка сохранена');
    } catch (e) {
      toast(`Не удалось сохранить заметку: ${e?.message || e}`);
    } finally {
      if (btn) btn.disabled = false;
    }
  };

  const saveSubscriptionOverride = async (tenantId) => {
    const statusEl = document.querySelector(`.f-sub-status[data-id="${tenantId}"]`);
    const periodEl = document.querySelector(`.f-sub-period-end[data-id="${tenantId}"]`);
    const trialEl = document.querySelector(`.f-sub-trial-end[data-id="${tenantId}"]`);
    const btn = document.querySelector(`.f-sub-save[data-id="${tenantId}"]`);
    if (!statusEl) return;
    if (btn) btn.disabled = true;
    try {
      // Через сервер: это выдача доступа без оплаты, он пишет «было → стало»
      // в журнал безопасности и сам выбирает подписку сети для её точки.
      await callSaasGateway('overrideSubscription', {
        tenantId,
        status: statusEl.value,
        currentPeriodEnd: periodEl.value || null,
        trialEndsAt: trialEl.value || null,
      });
      toast('Подписка обновлена');
    } catch (e) {
      toast(`Не удалось обновить подписку: ${e?.message || e}`);
    } finally {
      if (btn) btn.disabled = false;
    }
  };

  const grantBonusPeriod = async (tenantId) => {
    // У точки сети продлевается общая подписка — бонус получат все точки,
    // об этом говорим прямо в вопросе.
    const t = allTenants.find((it) => it.id === tenantId) || {};
    const promptLabel = t.chainId
      ? `На сколько дней продлить доступ сети «${t.chainName || t.chainId}» (это затронет ВСЕ её точки)? (от 1 до 365)`
      : 'На сколько дней продлить доступ этому заведению? (от 1 до 365)';
    const input = (await uiPrompt(promptLabel));
    if (input === null) return;
    const days = Number(input);
    if (!Number.isFinite(days) || days <= 0 || days > 365) {
      toast('Введите число дней от 1 до 365');
      return;
    }
    const btn = document.querySelector(`.f-grant-bonus[data-id="${tenantId}"]`);
    if (btn) btn.disabled = true;
    try {
      // Через сервер: кто и сколько дней выдал, пишется в auditLogs, а туда
      // клиенту писать нельзя.
      await callSaasGateway('grantBonusPeriod', { tenantId, days });
      toast(`Выдано ${days} ${pluralDays(days)}${t.chainId ? ' (всей сети)' : ''}`);
    } catch (e) {
      toast(`Не удалось выдать бонус: ${e?.message || e}`);
    } finally {
      if (btn) btn.disabled = false;
    }
  };

  const renderTenantDetail = (t) => {
    const d = detailsCache.get(t.id);
    if (!d) return '<div class="small muted" style="margin-top:10px">Загрузка…</div>';
    const sortedMembers = (d.members || []).slice().sort((a, b) => (ROLE_ORDER[a.role] ?? 9) - (ROLE_ORDER[b.role] ?? 9));
    return `
      <div style="margin-top:14px;padding-top:14px;border-top:1px solid var(--border)">
        <div class="small muted" style="margin-bottom:8px">Владелец: ${esc(t.ownerEmail || t.ownerUserId || '—')}</div>

        <div class="small muted" style="margin-bottom:4px">Команда</div>
        ${sortedMembers.length ? sortedMembers.map((m) => `
          <div class="small" style="padding:2px 0">${esc(memberLabel(m, m.userId === t.ownerUserId ? t.ownerEmail : null))} — ${esc(ROLE_LABELS[m.role] || m.role)}${m.status !== 'active' ? ' · отключён' : ''}</div>
        `).join('') : '<div class="small muted">Пусто</div>'}

        <div class="row" style="justify-content:space-between;align-items:center;margin-top:12px">
          <div class="small muted">Код приглашения устройства: <code>${esc(d.invite?.code || '—')}</code></div>
          <button class="btn-link f-tenant-rotate-invite" data-id="${esc(t.id)}" style="width:auto">Обновить</button>
        </div>

        <div style="margin-top:12px">
          <div class="small muted" style="margin-bottom:6px">Заметки (видны только супер-админам)</div>
          <textarea class="f-tenant-notes" id="f-tenant-notes-${esc(t.id)}" data-id="${esc(t.id)}" rows="3" placeholder="Например: платит переводом, звонил по поводу…" style="width:100%;resize:vertical">${esc(d.notes || '')}</textarea>
          <button class="btn btn-ghost f-tenant-notes-save" data-id="${esc(t.id)}" style="margin-top:6px">Сохранить заметку</button>
        </div>

        <div style="margin-top:14px">
          <div class="small muted" style="margin-bottom:6px">Ручное управление подпиской (оплата мимо платёжного сервиса — перевод, наличные)</div>
          <select class="f-sub-status" id="f-sub-status-${esc(t.id)}" data-id="${esc(t.id)}">
            ${Object.keys(SUB_STATUS_LABELS).map((s) => `<option value="${s}" ${t.subscription?.status === s ? 'selected' : ''}>${esc(SUB_STATUS_LABELS[s])}</option>`).join('')}
          </select>
          <label class="field"><span>Оплачено до</span>
            <input type="date" class="f-sub-period-end" id="f-sub-period-end-${esc(t.id)}" data-id="${esc(t.id)}" value="${tsToDateInputValue(t.subscription?.currentPeriodEnd)}">
          </label>
          <label class="field"><span>Пробный период до</span>
            <input type="date" class="f-sub-trial-end" id="f-sub-trial-end-${esc(t.id)}" data-id="${esc(t.id)}" value="${tsToDateInputValue(t.subscription?.trialEndsAt)}">
          </label>
          <button class="btn btn-ghost f-sub-save" data-id="${esc(t.id)}">Сохранить подписку</button>
        </div>

        <div style="margin-top:14px">
          <button class="btn-link f-grant-bonus" data-id="${esc(t.id)}" style="width:auto">🎁 Выдать бонусный период</button>
        </div>

        <div style="margin-top:14px">
          <div class="small muted" style="margin-bottom:6px">Бэкап — все данные одним файлом, без ограничения по объёму
          (восстановление: saas-gateway/restore-backup.js). Каждый документ — одно чтение из дневной квоты базы (50 000).</div>
          <button class="btn btn-ghost f-tenant-backup" data-id="${esc(t.id)}">Скачать бэкап ${t.chainId ? 'точки' : 'заведения'}</button>
          ${t.chainId ? `<button class="btn btn-ghost f-chain-backup" data-chain="${esc(t.chainId)}" data-id="${esc(t.id)}" style="margin-top:8px">Скачать бэкап всей сети</button>` : ''}
        </div>

        <div style="margin-top:14px">
          <div class="small muted" style="margin-bottom:6px">Персональные данные: где хранятся. Порядок: перенести в РФ →
          переключить (когда все кассы обновлены) → через сутки пробная очистка и очистка Firestore. Каждый шаг читает
          все записи заведения, как бэкап, — крупные заведения переводите по одному в день.</div>
          ${renderPiiBlock(t)}
        </div>

        <div style="margin-top:14px">
          <div class="small muted" style="margin-bottom:6px">История тарифа и статуса (последние 20 записей)</div>
          ${(d.history || []).length ? (d.history || []).map((e) => `
            <div class="small" style="padding:2px 0">${fmtDateTime(e.createdAt)} — ${esc(AUDIT_ACTION_LABELS[e.action] || e.action)}</div>
          `).join('') : '<div class="small muted">Событий пока нет</div>'}
        </div>
      </div>
    `;
  };

  const drawAttention = () => {
    if (!attentionBody) return;
    const items = [];
    allTenants.forEach((t) => {
      if (t.daysLeft !== null && t.daysLeft !== undefined) {
        items.push({
          danger: true,
          text: `«${t.name || t.id}» — просрочена оплата, данные удалятся ${t.daysLeft > 0 ? `через ${t.daysLeft} ${pluralDays(t.daysLeft)}` : 'при ближайшей проверке'}`,
        });
      } else if (t.trialEndingSoonDays !== null && t.trialEndingSoonDays !== undefined) {
        items.push({
          danger: false,
          text: `«${t.name || t.id}» — пробный период заканчивается ${t.trialEndingSoonDays > 0 ? `через ${t.trialEndingSoonDays} ${pluralDays(t.trialEndingSoonDays)}` : 'сегодня'}`,
        });
      }
      const limitWarnings = planLimitWarnings(t, plans);
      if (limitWarnings.length) {
        items.push({
          danger: false,
          text: `«${t.name || t.id}» — превысило лимит тарифа: ${limitWarnings.join(', ')} — повод предложить тариф выше`,
        });
      }
    });
    attentionBody.innerHTML = items.length ? items.map((it) => `
      <div class="card${it.danger ? ' danger' : ''}" style="padding:12px 16px">
        <div class="small">${it.danger ? '⚠' : '⏳'} ${esc(it.text)}</div>
      </div>
    `).join('') : '<p class="small muted">Заведений, требующих внимания, сейчас нет.</p>';
  };

  const draw = () => {
    // Раздел уже закрыт (перешли на другую вкладку), а данные пришли — не рисуем.
    if (!body || !body.isConnected) return;
    const term = ($('f-tenant-search')?.value || '').trim().toLowerCase();
    const statusFilter = $('f-tenant-status-filter')?.value || '';
    // Демо и удалённые не захламляют список: показываются по галочке.
    const showDemo = !!$('f-tenant-show-demo')?.checked;
    const showDeleted = !!$('f-tenant-show-deleted')?.checked || statusFilter === 'deleted';
    const demoN = allTenants.filter((t) => t.demo).length;
    const deletedN = allTenants.filter((t) => !t.demo && t.status === 'deleted').length;
    if ($('f-tenant-demo-n')) $('f-tenant-demo-n').textContent = demoN ? `(${demoN})` : '';
    if ($('f-tenant-deleted-n')) $('f-tenant-deleted-n').textContent = deletedN ? `(${deletedN})` : '';
    if ($('f-tenant-purge-demos')) $('f-tenant-purge-demos').hidden = !demoN;
    let filtered = allTenants.filter((t) => (showDemo || !t.demo) && (showDeleted || t.status !== 'deleted' || t.demo)).filter((t) =>
      (!term || (t.name || '').toLowerCase().includes(term) || (t.slug || '').toLowerCase().includes(term) ||
        (t.ownerEmail || '').toLowerCase().includes(term)) &&
      (!statusFilter || t.status === statusFilter));
    // Проблемные заведения — наверх списка, чтобы не листать сотню
    // здоровых ради тех, что горят.
    filtered = filtered.slice().sort((a, b) => {
      const rank = (t) => {
        if (t.daysLeft !== null && t.daysLeft !== undefined) return 0;
        if (t.trialEndingSoonDays !== null && t.trialEndingSoonDays !== undefined) return 1;
        if (planLimitWarnings(t, plans).length) return 2;
        return 3;
      };
      return rank(a) - rank(b);
    });

    // Список перерисовывается на любое изменение любого заведения — не
    // теряем начатую заметку или ручную правку подписки.
    renderKeepingInputs(body, filtered.length ? filtered.map((t) => `
      <div class="card${t.daysLeft !== null && t.daysLeft !== undefined ? ' danger' : ''}">
        <div class="row" style="justify-content:space-between;align-items:flex-start">
          <div class="grow" style="min-width:0">
            <div style="font-weight:700">${esc(t.name || t.id)}</div>
            <div class="small muted">
              <code>${esc(t.slug || '')}</code> ·
              ${esc(TENANT_STATUS_LABELS[t.status] || t.status || '—')} ·
              создано ${fmtDate(t.createdAt)}
            </div>
            <div class="small muted">
              тариф: ${esc(planName(plans, t.subscription?.planId) || t.subscription?.planId || '—')} ·
              подписка: ${esc(SUB_STATUS_LABELS[t.subscription?.status] || t.subscription?.status || '—')}
              ${t.subscription?.status === 'trial' && t.subscription?.trialEndsAt ? ` · пробный период до ${fmtDate(t.subscription.trialEndsAt)}` : ''}
              ${t.subscription?.status === 'active' && t.subscription?.currentPeriodEnd ? ` · оплачено до ${fmtDate(t.subscription.currentPeriodEnd)}` : ''}
              ${t.subscription?.cancelAtPeriodEnd ? ' · автопродление отключено владельцем' : ''}
            </div>
            ${t.subscription?.cancelAtPeriodEnd && t.subscription?.cancelReason ? `
              <div class="small muted">Причина отмены: «${esc(t.subscription.cancelReason)}»</div>
            ` : ''}
            ${t.daysLeft !== null && t.daysLeft !== undefined ? `
              <div class="small" style="color:var(--danger);margin-top:4px">
                ⚠ Данные будут удалены ${t.daysLeft > 0 ? `через ${t.daysLeft} ${pluralDays(t.daysLeft)}` : 'при ближайшей проверке'}
              </div>
            ` : ''}
            ${t.usage ? `
              <div class="small muted">
                сотрудников: ${t.usage.employees ?? '—'} · устройств${t.chainId ? ' на точке' : ''}: ${t.usage.devices ?? '—'} ·
                столов: ${t.usage.tables ?? '—'} · гостей: ${t.usage.guests ?? '—'}
              </div>
            ` : ''}
            ${(() => {
              const limitWarnings = planLimitWarnings(t, plans);
              return limitWarnings.length ? `
                <div class="small" style="color:var(--warning);margin-top:4px">⚠ Превышен лимит тарифа: ${esc(limitWarnings.join(', '))}</div>
              ` : '';
            })()}
          </div>
          <div style="display:flex;flex-direction:column;gap:6px;align-items:flex-end">
            <button class="btn-ghost f-tenant-toggle" data-id="${esc(t.id)}"
              data-suspended="${t.status === 'suspended' ? '1' : '0'}" style="width:auto">
              ${t.status === 'suspended' ? 'Разблокировать' : 'Заблокировать'}
            </button>
            ${t.demo ? `
              <button class="btn-ghost f-tenant-delete-demo" data-id="${esc(t.id)}"
                style="width:auto;color:var(--danger)">Удалить</button>
            ` : `
              <button class="btn-ghost f-tenant-delete" data-id="${esc(t.id)}" data-slug="${esc(t.slug || t.id)}" data-name="${esc(t.name || t.id)}"
                data-gone="${t.status === 'deleted' ? '1' : ''}" style="width:auto;color:var(--danger)">${t.status === 'deleted' ? 'Убрать из списка' : 'Удалить'}</button>
            `}
          </div>
        </div>
        ${plans.length ? `
          <div class="row" style="margin-top:10px;align-items:center">
            <div class="small muted">Тариф:</div>
            <select class="f-tenant-plan grow" data-id="${esc(t.id)}">
              ${(() => {
                // Тариф точки сети — тариф всей сети (сервер меняет его у сети).
                const curId = t.subscription?.planId || t.planId;
                return plans
                  .filter((p) => !!p.isChainPlan === !!t.chainId && (p.archived !== true || p.id === curId))
                  .map((p) => `<option value="${esc(p.id)}" ${p.id === curId ? 'selected' : ''}>${esc(p.name || p.id)}${t.chainId ? ' (у всей сети)' : ''}${p.archived ? ' — архив' : ''}</option>`).join('');
              })()}
            </select>
          </div>
        ` : ''}
        <button class="btn-link f-tenant-detail-toggle" data-id="${esc(t.id)}" style="margin-top:8px">
          ${expandedIds.has(t.id) ? 'Свернуть ▲' : 'Подробнее ▾'}
        </button>
        ${expandedIds.has(t.id) ? renderTenantDetail(t) : ''}
      </div>
    `).join('') : `<p class="small muted">${term || statusFilter ? 'Ничего не найдено.' : 'Заведений пока нет.'}</p>`);

    document.querySelectorAll('.f-tenant-toggle').forEach((el) => {
      el.onclick = () => toggleTenantSuspension(el.dataset.id, el.dataset.suspended === '1');
    });
    document.querySelectorAll('.f-tenant-delete-demo').forEach((el) => {
      el.onclick = () => deleteDemoTenant(el.dataset.id);
    });
    document.querySelectorAll('.f-tenant-delete').forEach((el) => {
      el.onclick = () => deleteTenantForever(el.dataset.id, el.dataset.slug, el.dataset.name, el.dataset.gone === '1');
    });
    document.querySelectorAll('.f-tenant-plan').forEach((el) => {
      el.onchange = () => changeTenantPlan(el.dataset.id, el.value);
    });
    document.querySelectorAll('.f-tenant-detail-toggle').forEach((el) => {
      el.onclick = () => toggleTenantDetail(el.dataset.id);
    });
    document.querySelectorAll('.f-tenant-rotate-invite').forEach((el) => {
      el.onclick = async () => {
        await rotateInviteCode(el.dataset.id);
        ensureDetailsLoaded(el.dataset.id);
      };
    });
    document.querySelectorAll('.f-tenant-notes-save').forEach((el) => {
      el.onclick = () => saveTenantNotes(el.dataset.id);
    });
    document.querySelectorAll('.f-sub-save').forEach((el) => {
      el.onclick = () => saveSubscriptionOverride(el.dataset.id);
    });
    document.querySelectorAll('.f-grant-bonus').forEach((el) => {
      el.onclick = () => grantBonusPeriod(el.dataset.id);
    });
    document.querySelectorAll('.f-pii-step').forEach((el) => {
      el.onclick = () => (el.dataset.step === 'refresh' ? loadPiiState(el.dataset.id) : piiStep(el.dataset.id, el.dataset.step));
    });
    document.querySelectorAll('.f-tenant-backup, .f-chain-backup').forEach((el) => {
      el.onclick = () => {
        const t = allTenants.find((x) => x.id === el.dataset.id) || {};
        exportVenueBackup(el.dataset.chain
          ? { chainId: el.dataset.chain, fileKey: t.chainSlug || t.chainName || el.dataset.chain, label: t.chainName || 'сеть', asAdmin: true, unlimited: true }
          : { tenantId: t.id, fileKey: t.slug, label: t.name || t.id, asAdmin: true, unlimited: true });
      };
    });
  };

  // oninput, а не addEventListener: при повторной подписке панели старый
  // обработчик заменяется, а не копится.
  $('f-tenant-search').oninput = draw;
  $('f-tenant-status-filter').onchange = draw;
  $('f-tenant-show-demo').onchange = draw;
  $('f-tenant-show-deleted').onchange = draw;
  $('f-tenant-purge-demos').onclick = async () => {
    if (!(await uiConfirm('Удалить все демо-заведения сейчас? Демо, созданные за последний час, останутся — ими могут пользоваться прямо сейчас.'))) return;
    try {
      const r = await callSaasGateway('adminPurgeDemos', {});
      toast(`Удалено демо: ${r.data.deleted}${r.data.kept ? ` · оставлено свежих: ${r.data.kept}` : ''}`);
    } catch (e) {
      toast(`Не удалось удалить демо: ${e?.message || e}`);
    }
  };

  getDocs(collection(state.db, 'plans')).then((snap) => {
    plans = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    draw();
    drawAttention(); // лимиты тарифа в "Требует внимания" зависят от plans, а не только от tenants
  }).catch(() => {});

  sub(onSnapshot(q, async (snap) => {
    const tenants = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    // usage (сервер пересчитывает раз в сутки) и подписку читаем разово —
    // для карточек и «Требует внимания».
    await Promise.all(tenants.map(async (t) => {
      try {
        const uSnap = await getDoc(doc(state.db, 'tenants', t.id, 'usage', 'current'));
        t.usage = uSnap.exists() ? uSnap.data() : null;
      } catch (_) {
        t.usage = null;
      }
      try {
        // У точки сети подписка общая — subscriptions/{chainId}.
        const sSnap = await getDoc(doc(state.db, 'subscriptions', t.chainId || t.id));
        const subscription = sSnap.exists() ? sSnap.data() : null;
        t.subscription = subscription;
        t.daysLeft = daysUntilDataPurge(subscription);
        t.trialEndingSoonDays = null;
        if (t.daysLeft === null) {
          const trialDays = daysUntilTrialEnd(subscription);
          if (trialDays !== null && trialDays <= 3) t.trialEndingSoonDays = Math.max(0, trialDays);
        }
      } catch (_) {
        t.subscription = null;
        t.daysLeft = null;
        t.trialEndingSoonDays = null;
      }
      // Email владельца — для поиска и «Подробнее»; нет — не беда.
      try {
        if (t.ownerUserId) {
          const uSnap = await getDoc(doc(state.db, 'users', t.ownerUserId));
          t.ownerEmail = uSnap.exists() ? uSnap.data().email || null : null;
        } else {
          t.ownerEmail = null;
        }
      } catch (_) {
        t.ownerEmail = null;
      }
    }));
    allTenants = tenants;
    draw();
    drawAttention();
  }, () => {
    body.innerHTML = '<p class="small" style="color:var(--danger)">Нет доступа к списку заведений.</p>';
  }));

  if ($('f-export-tenants-csv')) {
    $('f-export-tenants-csv').onclick = () => {
      const rows = [[
        'Название', 'Код', 'Статус', 'Тариф', 'Статус подписки', 'Оплачено до', 'Пробный период до',
        'Владелец (email)', 'Сотрудников', 'Устройств', 'Столов', 'Гостей', 'Создано',
      ]];
      allTenants.forEach((t) => {
        rows.push([
          t.name || t.id, t.slug || '', TENANT_STATUS_LABELS[t.status] || t.status || '',
          planName(plans, t.subscription?.planId) || t.subscription?.planId || '',
          SUB_STATUS_LABELS[t.subscription?.status] || t.subscription?.status || '',
          t.subscription?.currentPeriodEnd ? fmtDate(t.subscription.currentPeriodEnd) : '',
          t.subscription?.trialEndsAt ? fmtDate(t.subscription.trialEndsAt) : '',
          t.ownerEmail || '', t.usage?.employees ?? '', t.usage?.devices ?? '', t.usage?.tables ?? '', t.usage?.guests ?? '',
          fmtDate(t.createdAt),
        ]);
      });
      downloadCsv(`zalpos-заведения-${new Date().toISOString().slice(0, 10)}.csv`, rows);
    };
  }
}

function watchAuditLog() {
  const body = $('admin-audit');
  const q = query(collection(state.db, 'auditLogs'), orderBy('createdAt', 'desc'), limit(50));
  sub(onSnapshot(q, (snap) => {
    const entries = snap.docs.map((d) => d.data());
    body.innerHTML = entries.length ? `<div class="card">${entries.map((e) => `
      <div class="row" style="justify-content:space-between;padding:6px 0;border-bottom:1px solid var(--border)">
        <div class="small">${esc(AUDIT_ACTION_LABELS[e.action] || e.action)}
          ${e.tenantId ? `· <code>${esc(e.tenantId)}</code>` : ''}
        </div>
        <div class="small muted">${fmtDateTime(e.createdAt)}</div>
      </div>
    `).join('')}</div>` : '<p class="small muted">Событий пока нет.</p>';
  }, () => {
    body.innerHTML = '<p class="small muted">Журнал недоступен.</p>';
  }));
}

/** Автообновление приложений всех заведений (runAppRolloutTick в
 *  saas-gateway/server.js): что раскатывается сейчас и кнопка «пересобрать
 *  всем» — она же снимает паузу после упавшей сборки. */
const ROLLOUT_STATE_LABELS = {
  waiting: 'ждёт запуска', running: 'идёт', done: 'все приложения обновлены', paused: 'на паузе',
};
function watchAppRollout() {
  const box = $('admin-rollout');
  if (!box) return;
  sub(onSnapshot(doc(state.db, 'platformStatus', 'appRollout'), (snap) => {
    const r = snap.exists() ? snap.data() : null;
    const version = r?.sha ? (r.sha.startsWith('manual-') ? 'запуск из панели' : `коммит ${r.sha.slice(0, 7)}`) : '';
    box.innerHTML = `
      <div class="card">
        <div class="small"><b>Автообновление приложений</b>${r ? ` · ${esc(ROLLOUT_STATE_LABELS[r.state] || r.state || '')}` : ''}</div>
        <p class="small muted">После каждого обновления кода приложений сервер сам пересобирает
        кассу и гостевое приложение всем заведениям, у которых приложения уже собирались
        (по два заведения одновременно), — приложения на устройствах скачивают новую версию сами.
        На сервере хранится только последняя сборка каждого приложения.</p>
        ${r ? `<div class="small muted">${esc(version)} · запрошено ${fmtDateTime(r.requestedAt)}${r.finishedAt ? ` · завершено ${fmtDateTime(r.finishedAt)}` : ''}</div>` : ''}
        ${r?.pausedReason ? `<div class="small" style="color:var(--danger);margin-top:6px">${esc(r.pausedReason)}</div>` : ''}
        ${r?.lastError && r.state !== 'done' ? `<div class="small" style="color:var(--warning);margin-top:6px">${esc(r.lastError)}</div>` : ''}
        <button class="btn btn-ghost" id="f-rollout-all" style="width:auto;margin-top:10px">Пересобрать приложения всем заведениям</button>
      </div>`;
    $('f-rollout-all').onclick = async (e) => {
      if (!(await uiConfirm('Пересобрать кассу и гостевое приложение всем заведениям, у которых они уже есть? Сборка идёт по очереди.'))) return;
      const btn = e.currentTarget;
      btn.disabled = true;
      try {
        await callSaasGateway('rolloutApps', {});
        toast('Пересборка запущена');
      } catch (err) {
        toast(err.message || 'Не удалось запустить');
        btn.disabled = false;
      }
    };
  }, () => { box.innerHTML = ''; }));
}

function watchAllBuildJobs() {
  watchAppRollout();
  const body = $('admin-builds');
  const q = query(collection(state.db, 'buildJobs'), orderBy('createdAt', 'desc'), limit(50));
  sub(onSnapshot(q, async (snap) => {
    const jobs = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    // В buildJobs нет названия заведения — дочитываем, это до 50 чтений.
    await Promise.all(jobs.map(async (j) => {
      try {
        const tSnap = await getDoc(doc(state.db, 'tenants', j.tenantId));
        j.tenantName = tSnap.exists() ? tSnap.data().name : j.tenantId;
      } catch (_) {
        j.tenantName = j.tenantId;
      }
    }));
    body.innerHTML = jobs.length ? `<div class="card">${jobs.map((j) => `
      <div class="row" style="justify-content:space-between;align-items:flex-start;padding:6px 0;border-bottom:1px solid var(--border)">
        <div class="small grow" style="min-width:0">
          <b>${esc(j.tenantName || j.tenantId)}</b> ·
          ${esc(buildJobLabel(j))} ·
          ${buildVersionOf(j.buildNumber) ? `версия ${buildVersionOf(j.buildNumber)} · ` : ''}
          <span style="${j.status === 'failed' ? 'color:var(--danger)' : ''}">${esc(BUILD_STATUS_LABELS[j.status] || j.status)}</span>
          ${j.status === 'failed' && j.errorMessage ? `<div class="muted">${esc(j.errorMessage)}</div>` : ''}
        </div>
        <div class="small" style="text-align:right;flex-shrink:0">
          <div class="muted">${fmtDateTime(j.createdAt)}</div>
          ${j.status === 'failed' ? `<button class="btn-link f-retry-build" data-tenant="${esc(j.tenantId)}" style="width:auto;padding:2px 0">Пересобрать</button>` : ''}
        </div>
      </div>
    `).join('')}</div>` : '<p class="small muted">Сборок пока не было.</p>';

    document.querySelectorAll('.f-retry-build').forEach((el) => {
      el.onclick = async () => {
        el.disabled = true;
        el.textContent = 'Запускаем…';
        try {
          await callSaasGateway('createBuildJob', { tenantId: el.dataset.tenant });
          toast('Пересборка запущена');
        } catch (err) {
          toast(err.message || 'Не удалось запустить пересборку');
          el.disabled = false;
          el.textContent = 'Пересобрать';
        }
      };
    });
  }, () => {
    body.innerHTML = '<p class="small muted">Сборки недоступны.</p>';
  }));
}

function watchPlans() {
  const body = $('admin-plans');
  sub(onSnapshot(collection(state.db, 'plans'), (snap) => {
    const plans = snap.docs.map((d) => ({ id: d.id, ...d.data() })).sort((a, b) => (a.priceRub || 0) - (b.priceRub || 0));
    body.innerHTML = plans.length ? plans.map((p) => `
      <div class="card">
        <div style="font-weight:700;margin-bottom:10px">${esc(p.id)}</div>
        <label class="field"><span>Название</span>
          <input class="f-plan-field" data-plan="${esc(p.id)}" data-field="name" value="${esc(p.name || '')}">
        </label>
        <label class="row" style="width:auto;gap:6px;margin-bottom:12px">
          <input type="checkbox" class="f-plan-checkbox f-plan-is-chain" data-plan="${esc(p.id)}" data-field="isChainPlan" ${p.isChainPlan ? 'checked' : ''} style="width:auto">
          Тариф для сети заведений (своя цена за первую точку и за каждую следующую)
        </label>
        <label class="field"><span>${p.isChainPlan ? 'Цена за ПЕРВУЮ точку, ₽/мес' : 'Цена, ₽/мес'} (0 — не продаётся напрямую, только вручную через смену тарифа заведению)</span>
          <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRub" value="${Number(p.priceRub) || 0}">
        </label>
        <label class="field"><span>Цена, ₽/6 мес (0 — оплата на полгода для этого тарифа недоступна)</span>
          <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRubSemiannual" value="${Number(p.priceRubSemiannual) || 0}">
        </label>
        <label class="field"><span>Цена, ₽/год (0 — годовая оплата для этого тарифа недоступна)</span>
          <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRubYearly" value="${Number(p.priceRubYearly) || 0}">
        </label>
        <div class="f-plan-chain-fields" data-plan="${esc(p.id)}" style="${p.isChainPlan ? '' : 'display:none'};border-top:1px solid var(--border);padding-top:12px;margin-bottom:4px">
          <label class="row" style="width:auto;gap:6px;margin-bottom:10px">
            <input type="checkbox" class="f-plan-checkbox f-plan-custom-additional" data-plan="${esc(p.id)}" data-field="customAdditionalPrice" ${p.customAdditionalPrice ? 'checked' : ''} style="width:auto">
            Своя цена за КАЖДУЮ ДОПОЛНИТЕЛЬНУЮ точку сети (без галочки — доп. точка стоит как первая)
          </label>
          <div class="f-plan-additional-price-fields" data-plan="${esc(p.id)}" style="${p.customAdditionalPrice ? '' : 'display:none'}">
            <label class="field"><span>Доп. точка, ₽/мес</span>
              <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRubAdditional" value="${Number(p.priceRubAdditional) || 0}">
            </label>
            <label class="field"><span>Доп. точка, ₽/6 мес</span>
              <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRubAdditionalSemiannual" value="${Number(p.priceRubAdditionalSemiannual) || 0}">
            </label>
            <label class="field"><span>Доп. точка, ₽/год</span>
              <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="priceRubAdditionalYearly" value="${Number(p.priceRubAdditionalYearly) || 0}">
            </label>
          </div>
        </div>
        <div class="row">
          <label class="field grow"><span>Устройств с кассой${p.isChainPlan ? ' на точке' : ''} (0 = без лимита)</span>
            <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="maxDevices" value="${Number(p.maxDevices) || 0}">
          </label>
          <label class="field grow"><span>Активных курьеров${p.isChainPlan ? ' на сеть' : ''} (-1 = без лимита)</span>
            <input type="number" min="-1" step="1" class="f-plan-field" data-plan="${esc(p.id)}" data-field="maxCouriers" value="${planCaps(p).maxCouriers}">
          </label>
        </div>
        <p class="small muted" style="margin:-4px 0 10px">${p.isChainPlan ? 'Лимит — на каждую точку сети: при 8 точках и лимите 5 у каждой точки до 5 своих устройств. ' : ''}Касса сверх лимита не откроется, пока владелец не удалит лишнее
        устройство в кабинете («Устройства») или не сменит тариф. Удалённые устройства в лимит не входят. Сотрудников тариф не ограничивает.</p>
        <div class="row">
          <label class="field grow"><span>Столов (0 = без лимита)</span>
            <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="maxTables" value="${Number(p.maxTables) || 0}">
          </label>
          <label class="field grow"><span>Хранилище, МБ (0 = без лимита)</span>
            <input type="number" min="0" class="f-plan-field" data-plan="${esc(p.id)}" data-field="maxStorageMb" value="${Number(p.maxStorageMb) || 0}">
          </label>
        </div>
        <label class="field"><span>Пробный период, дней (при создании заведения на этом тарифе)</span>
          <input type="number" min="1" class="f-plan-field" data-plan="${esc(p.id)}" data-field="trialDays" value="${Number(p.trialDays) || 7}">
        </label>
        <div class="row" style="flex-wrap:wrap;gap:14px;margin:10px 0 16px">
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="aiEnabled" ${p.aiEnabled ? 'checked' : ''}> ИИ
          </label>
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="customBranding" ${p.customBranding ? 'checked' : ''}> Свой брендинг
          </label>
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="customDomain" ${p.customDomain ? 'checked' : ''}> Свой домен
          </label>
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="prioritySupport" ${p.prioritySupport ? 'checked' : ''}> Приоритетная поддержка
          </label>
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="features.guestApp" ${planCaps(p).guestApp ? 'checked' : ''}> Приложение гостя и меню по QR
          </label>
          <label class="row" style="width:auto;gap:6px">
            <input type="checkbox" class="f-plan-checkbox" data-plan="${esc(p.id)}" data-field="archived" ${p.archived ? 'checked' : ''}> В архиве (не продаётся, скрыт с сайта)
          </label>
        </div>
        <div class="row">
          <button class="btn btn-primary f-plan-save" data-plan="${esc(p.id)}">Сохранить тариф</button>
          <button class="btn-link f-plan-delete" data-plan="${esc(p.id)}" style="width:auto;color:var(--danger)">Удалить</button>
        </div>
      </div>
    `).join('') : '<p class="small muted">Тарифов пока нет.</p>';

    document.querySelectorAll('.f-plan-save').forEach((el) => {
      el.onclick = () => savePlan(el.dataset.plan);
    });
    document.querySelectorAll('.f-plan-delete').forEach((el) => {
      el.onclick = () => deletePlan(el.dataset.plan);
    });
    document.querySelectorAll('.f-plan-is-chain').forEach((el) => {
      el.onchange = () => {
        const fields = document.querySelector(`.f-plan-chain-fields[data-plan="${el.dataset.plan}"]`);
        if (fields) fields.style.display = el.checked ? '' : 'none';
      };
    });
    document.querySelectorAll('.f-plan-custom-additional').forEach((el) => {
      el.onchange = () => {
        const fields = document.querySelector(`.f-plan-additional-price-fields[data-plan="${el.dataset.plan}"]`);
        if (fields) fields.style.display = el.checked ? '' : 'none';
      };
    });
  }, () => {
    body.innerHTML = '<p class="small muted">Тарифы недоступны.</p>';
  }));

  if ($('f-apply-plan-catalog')) $('f-apply-plan-catalog').onclick = () => applyPlanCatalog();
  $('f-new-plan').onclick = async () => {
    const id = (await uiPrompt('Код нового тарифа (латиница, цифры, дефис — например custom-vip; "chain" — для сети заведений):'));
    if (!id || !/^[a-z0-9-]+$/.test(id)) {
      if (id !== null) toast('Код тарифа: только латиница, цифры и дефис');
      return;
    }
    // «chain» — тариф сети по умолчанию в handleCreateChain, но сетевым можно
    // сделать любой.
    const isChainPlan = id === 'chain' || (await uiConfirm('Это тариф для сети заведений (своя цена за первую и доп. точки)?'));
    try {
      // Тарифы пишет только saas-gateway (handleSavePlan) — изменения цен
      // попадают в журнал безопасности.
      await callSaasGateway('savePlan', { planId: id, create: true, fields: {
        name: isChainPlan && id === 'chain' ? 'Сеть заведений' : id,
        priceRub: 0, priceRubSemiannual: 0, priceRubYearly: 0,
        ...(isChainPlan ? {
          isChainPlan: true, customAdditionalPrice: false,
          priceRubAdditional: 0, priceRubAdditionalSemiannual: 0, priceRubAdditionalYearly: 0,
        } : {}),
        maxEmployees: 0, maxDevices: 0, maxCouriers: 1, maxTables: 0, maxStorageMb: 0,
        trialDays: 7, aiEnabled: false, customBranding: false, customDomain: false,
        features: { reservations: true, loyalty: true, guestApp: true, advancedReports: false },
      } });
      toast('Тариф создан — заполните цену и лимиты ниже');
    } catch (e) {
      toast(`Не удалось создать тариф: ${e?.message || e}`);
    }
  };
}

// Рекомендованная сетка тарифов: сначала показываем, что изменится, и
// только после подтверждения записываем (handleApplyPlanCatalog).
async function applyPlanCatalog() {
  const btn = $('f-apply-plan-catalog');
  if (btn) btn.disabled = true;
  try {
    const { data } = await callSaasGateway('applyPlanCatalog', {});
    const line = (r) => {
      if (r.action === 'moveOrphans') return `• ${r.count} ${plural(r.count, 'заведение', 'заведения', 'заведений')} без выбранного тарифа (заглушка «start») перейдут на «${(data.diff || []).find((x) => x.planId === r.to)?.after?.name || r.to}» — у них сохранятся приложение гостя и ИИ`;
      if (r.action === 'archive') return `• «${r.before.name}» (${r.planId}) — в архив, цена ${r.before.priceRub} ₽ для тех, кто на нём, не меняется`;
      const from = r.before ? `«${r.before.name}» ${r.before.priceRub} ₽ → ` : 'новый: ';
      const extra = [
        r.after.priceRubAdditional ? `+${r.after.priceRubAdditional} ₽ за доп. точку` : '',
        r.after.maxDevices ? `до ${r.after.maxDevices} устр.` : 'без лимита устройств',
        r.after.maxCouriers === undefined ? '' : r.after.maxCouriers < 0 ? 'курьеры без лимита' : `до ${r.after.maxCouriers} ${couriersWord(r.after.maxCouriers)}`,
        r.after.guestApp ? 'приложение гостя' : 'без приложения гостя',
        r.after.ai ? 'ИИ' : 'без ИИ',
        r.after.prioritySupport ? 'приоритетная поддержка' : '',
      ].filter(Boolean).join(', ');
      return `• ${r.planId}: ${from}«${r.after.name}» ${r.after.priceRub} ₽/мес (${extra})`;
    };
    const ok = (await uiConfirm(`Применить сетку тарифов?\n\n${(data.diff || []).map(line).join('\n')}\n\nТем, кто уже платит, подорожание начнёт действовать через 30 дней. Отменить можно, поправив тарифы вручную.`));
    if (!ok) return;
    const res = await callSaasGateway('applyPlanCatalog', { confirm: true });
    toast(`Сетка тарифов применена${res.data?.priceLocked ? ` — у ${res.data.priceLocked} подписчиков прежняя цена до ${new Date(res.data.priceLockUntil).toLocaleDateString('ru-RU')}` : ''}`);
  } catch (e) {
    toast(`Не удалось применить сетку тарифов: ${e?.message || e}`);
  } finally {
    if (btn) btn.disabled = false;
  }
}

async function savePlan(planId) {
  const btn = document.querySelector(`.f-plan-save[data-plan="${planId}"]`);
  if (btn) btn.disabled = true;
  try {
    const payload = {};
    document.querySelectorAll(`.f-plan-field[data-plan="${planId}"]`).forEach((el) => {
      payload[el.dataset.field] = el.type === 'number' ? Number(el.value) || 0 : el.value;
    });
    document.querySelectorAll(`.f-plan-checkbox[data-plan="${planId}"]`).forEach((el) => {
      // features.* — вложенное поле: сервер сливает его с остальными возможностями.
      if (el.dataset.field.startsWith('features.')) {
        payload.features = { ...(payload.features || {}), [el.dataset.field.slice(9)]: el.checked };
      } else {
        payload[el.dataset.field] = el.checked;
      }
    });
    await callSaasGateway('savePlan', { planId, fields: payload });
    toast('Тариф сохранён');
  } catch (e) {
    toast(`Не удалось сохранить тариф: ${e?.message || e}`);
  } finally {
    if (btn) btn.disabled = false;
  }
}

async function deletePlan(planId) {
  const btn = document.querySelector(`.f-plan-delete[data-plan="${planId}"]`);
  if (btn) btn.disabled = true;
  try {
    // Заведения удаление не трогает, но их planId повиснет — предупреждаем.
    const inUse = await getDocs(query(collection(state.db, 'tenants'), where('planId', '==', planId), limit(1)));
    const warning = inUse.empty
      ? `Удалить тариф «${planId}»? Отменить нельзя.`
      : `Тариф «${planId}» сейчас назначен как минимум одному заведению — после удаления у него останется тариф без описания, назначьте другой вручную. Удалить всё равно?`;
    if (!(await uiConfirm(warning))) return;
    await callSaasGateway('deletePlan', { planId });
    toast('Тариф удалён');
  } catch (e) {
    toast(`Не удалось удалить тариф: ${e?.message || e}`);
  } finally {
    if (btn) btn.disabled = false;
  }
}

// Столбики на div'ах — библиотека ради двух графиков не нужна.
function barChartHtml(points, formatValue) {
  const max = Math.max(1, ...points.map((p) => p.value));
  return `
    <div style="display:flex;align-items:flex-end;gap:3px;height:90px;margin-top:8px">
      ${points.map((p) => `
        <div style="flex:1;display:flex;flex-direction:column;align-items:center;justify-content:flex-end;height:100%" title="${esc(p.label)}: ${esc(formatValue(p.value))}">
          <div style="width:100%;min-height:2px;height:${Math.round((p.value / max) * 100)}%;background:var(--primary);border-radius:3px 3px 0 0"></div>
        </div>
      `).join('')}
    </div>
    <div class="row small muted" style="justify-content:space-between;margin-top:4px">
      <span>${esc(points[0]?.label || '')}</span>
      <span>${esc(points[points.length - 1]?.label || '')}</span>
    </div>
  `;
}

/** Счета ИП и организаций в панели платформы: отметить оплату (продлить
 *  подписку) и выданный чек с ИНН покупателя. */
function watchBankInvoicesAdmin() {
  const body = $('admin-bank-invoices');
  if (!body) return;
  const isoToRu = (iso) => (iso ? iso.split('-').reverse().join('.') : '—');
  sub(onSnapshot(query(collection(state.db, 'bankInvoices'), orderBy('createdAt', 'desc'), limit(100)), async (snap) => {
    await loadPlatformLegal().catch(() => null);
    const list = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    if (!list.length) {
      body.innerHTML = '<p class="small muted">Счетов пока не было.</p>';
      return;
    }
    const today = new Date().toISOString().slice(0, 10);
    // Чек с ИНН покупателя нужен самозанятому; на УСН/ОСН безнал от ИП и
    // организаций идёт без кассового чека — документ для них акт.
    const npd = legalCache?.taxRegime === 'npd';
    body.innerHTML = `<div class="card">${list.map((b) => {
      const p = b.payer || {};
      const late = b.status === 'paid' && !b.receiptIssuedAt && b.receiptDueDate && b.receiptDueDate < today;
      return `
        <div class="row" style="justify-content:space-between;align-items:center;gap:8px;padding:8px 0;border-top:1px solid var(--border);flex-wrap:wrap">
          <div class="grow small">
            <b>№ ${esc(String(b.number))}</b> от ${fmtDate(b.createdAt)} · ${Number(b.amount || 0).toLocaleString('ru-RU')} ₽ · ${esc(BANK_INVOICE_STATUS_LABELS[b.status] || b.status)}
            <div class="muted">${p.type === 'org' ? 'Организация' : 'ИП'} ${esc(p.name || '')} · ИНН ${esc(p.inn || '—')}${p.kpp ? `, КПП ${esc(p.kpp)}` : ''} · ${esc(b.title || '')}${b.email ? ` · ${esc(b.email)}` : ''}</div>
            ${b.status === 'paid' ? `<div class="muted"><a href="#/act/${esc(b.id)}">Акт № ${esc(String(b.number))}</a></div>` : ''}
            ${b.status === 'paid' && npd ? (b.receiptIssuedAt
              ? `<div class="muted">Чек выдан ${fmtDate(b.receiptIssuedAt)}${b.receiptUrl ? ` · <a href="${esc(b.receiptUrl)}" target="_blank" rel="noopener">открыть чек</a>` : ''}</div>`
              : `<div style="color:${late ? 'var(--danger)' : 'var(--warning)'}">Нужен чек в «Мой налог» на ${p.type === 'org' ? 'организацию' : 'ИП'} с ИНН ${esc(p.inn || '')} — до ${isoToRu(b.receiptDueDate)}${late ? ' (срок прошёл)' : ''}</div>`) : ''}
          </div>
          ${b.status === 'pending' ? `
            <button class="btn btn-ghost f-bank-paid" data-id="${esc(b.id)}" data-label="№ ${esc(String(b.number))} на ${Number(b.amount || 0).toLocaleString('ru-RU')} ₽" style="width:auto">Оплата получена</button>
            <button class="btn-link f-bank-cancel-admin" data-id="${esc(b.id)}" style="width:auto">Отменить</button>
          ` : ''}
          ${b.status === 'paid' && npd && !b.receiptIssuedAt ? `<button class="btn btn-ghost f-bank-receipt" data-id="${esc(b.id)}" style="width:auto">Чек выдан</button>` : ''}
        </div>
      `;
    }).join('')}</div>`;
    const act = (sel, fn) => body.querySelectorAll(sel).forEach((el) => {
      el.onclick = async () => {
        const payload = await fn(el);
        if (!payload) return;
        el.disabled = true;
        try {
          await callSaasGateway(payload.endpoint, payload.body);
        } catch (e) {
          toast(`Не получилось: ${e?.message || e}`);
          el.disabled = false;
        }
      };
    });
    act('.f-bank-paid', async (el) => ((await uiConfirm(`Деньги по счёту ${el.dataset.label} поступили на расчётный счёт? Подписка продлится.`))
      ? { endpoint: 'markBankInvoicePaid', body: { id: el.dataset.id } } : null));
    act('.f-bank-cancel-admin', async (el) => ((await uiConfirm('Отменить неоплаченный счёт?'))
      ? { endpoint: 'cancelBankInvoice', body: { id: el.dataset.id } } : null));
    act('.f-bank-receipt', async (el) => {
      const url = (await uiPrompt('Ссылка на чек из «Мой налог» (Чеки → чек → «Поделиться»). Можно оставить пустой:', ''));
      return url === null ? null : { endpoint: 'markBankInvoiceReceipt', body: { id: el.dataset.id, receiptUrl: url.trim() } };
    });
  }, (e) => {
    body.innerHTML = `<p class="small" style="color:var(--danger)">Не удалось загрузить счета: ${esc(e?.message || e)}</p>`;
  }));
}

function watchAnalytics() {
  const body = $('admin-analytics');

  // Последние оплаты с отметкой «тестовая»: проверочные оплаты до запуска
  // (и любые, прошедшие в тестовом режиме Робокассы) супер-админ убирает
  // из выручки одним нажатием.
  const paymentsHtml = (events, tenants) => {
    const paid = events.filter((e) => e.status === 'succeeded').slice(0, 15);
    if (!paid.length) return '';
    const names = new Map(tenants.map((t) => [t.id, t.name]));
    return `
      <div class="card" style="margin-top:14px">
        <div class="small muted">Последние оплаты</div>
        ${paid.map((e) => `
          <div style="display:flex;gap:10px;align-items:center;flex-wrap:wrap;padding:8px 0;border-bottom:1px solid var(--border)">
            <div style="flex:1;min-width:160px">
              <b>${Number(e.amount || 0).toLocaleString('ru-RU')} ₽</b>
              ${e.test ? '<span style="margin-left:6px;padding:2px 8px;border-radius:999px;font-size:12px;color:var(--warning);border:1px solid currentColor">тестовая</span>' : ''}
              <div class="small muted">${esc(names.get(e.tenantId) || (e.chainId ? 'Сеть заведений' : e.tenantId || '—'))} · ${e.receivedAt?.toDate ? esc(e.receivedAt.toDate().toLocaleString('ru-RU')) : ''} · ${esc(e.provider || '')}</div>
            </div>
            <button class="btn-link f-pay-test" data-id="${esc(e.id)}" data-test="${e.test ? '0' : '1'}" style="width:auto">${e.test ? 'Это настоящая оплата' : 'Отметить тестовой'}</button>
          </div>
        `).join('')}
      </div>
    `;
  };
  // onclick, а не addEventListener: панель могут открыть повторно.
  body.onclick = async (ev) => {
    const btn = ev.target.closest?.('.f-pay-test');
    if (!btn) return;
    btn.disabled = true;
    try {
      await callSaasGateway('setBillingEventTest', { eventId: btn.dataset.id, test: btn.dataset.test === '1' });
      toast(btn.dataset.test === '1' ? 'Оплата отмечена тестовой — в выручку не идёт' : 'Оплата снова учитывается в выручке');
    } catch (e) {
      toast(`Не получилось: ${e?.message || e}`);
      btn.disabled = false;
    }
  };

  const draw = (allTenants, allEvents, metrics, allChains) => {
    const now = Date.now();
    const day = 86400000;
    // Демо-заведения (кнопка «Демо» на кассе) — не клиенты; подписка,
    // оплаченная тестовым платежом, — не выручка. Так же считает
    // runCalculatePlatformMetrics на сервере.
    const tenants = allTenants.filter((t) => t.demo !== true);
    const chains = (allChains || []).filter((c) => c.demo !== true);
    const revenueEvents = allEvents.filter((e) => e.test !== true);
    const testPaid = allEvents.filter((e) => e.test === true && e.status === 'succeeded');
    const byStatus = {};
    tenants.forEach((t) => { if (t.status !== 'deleted') byStatus[t.status] = (byStatus[t.status] || 0) + 1; });
    // status и planId точки сети биллинг не отражают (точка «active» даже на
    // триале сети), поэтому точки только считаем, а MRR сетей — ниже по
    // chains. Так же считает runCalculatePlatformMetrics на сервере.
    const locationCountByChain = new Map();
    let activeCount = 0;
    let mrr = tenants.reduce((sum, t) => {
      if (t.chainId) {
        // Как countChainLocations: приостановленные точки оплачиваются,
        // удалённые — нет.
        if (t.status !== 'deleted') locationCountByChain.set(t.chainId, (locationCountByChain.get(t.chainId) || 0) + 1);
        return sum;
      }
      if (t.status !== 'active' || t.testPayment === true) return sum;
      activeCount += 1;
      const plan = state.plansById?.[t.planId];
      return sum + (Number(plan?.priceRub) || 0);
    }, 0);
    chains.forEach((c) => {
      if (c.status !== 'active' || c.testPayment === true) return;
      const plan = state.plansById?.[c.planId];
      if (!plan) return;
      const locationCount = Math.max(1, locationCountByChain.get(c.id) || 0);
      activeCount += locationCount;
      const first = Number(plan.priceRub) || 0;
      const additional = plan.customAdditionalPrice ? (Number(plan.priceRubAdditional) || 0) : first;
      mrr += first + additional * Math.max(0, locationCount - 1);
    });
    // Регистрация — новый владелец, а не каждое заведение: точки, которые
    // владелец добавил в свою сеть, и второе заведение того же аккаунта
    // регистрациями не считаем.
    const firstByOwner = new Map();
    tenants.forEach((t) => {
      const at = t.createdAt?.toMillis ? t.createdAt.toMillis() : null;
      if (at == null) return;
      const owner = t.ownerUserId || t.id;
      if (!firstByOwner.has(owner) || at < firstByOwner.get(owner)) firstByOwner.set(owner, at);
    });
    const signupTimes = [...firstByOwner.values()];
    const signups7d = signupTimes.filter((at) => now - at <= 7 * day).length;
    const signups30d = signupTimes.filter((at) => now - at <= 30 * day).length;
    const liveTenants = tenants.filter((t) => t.status !== 'deleted').length;
    const succeeded = revenueEvents.filter((e) => e.status === 'succeeded');
    const totalRevenue = succeeded.reduce((sum, e) => sum + (Number(e.amount) || 0), 0);
    // Лимит НПД — 2,4 млн ₽ дохода за календарный год (ч. 2 ст. 4 закона
    // № 422-ФЗ): после превышения режим перестаёт действовать.
    const yearStart = new Date(new Date().getFullYear(), 0, 1).getTime();
    const yearRevenue = succeeded
      .filter((e) => e.receivedAt?.toMillis && e.receivedAt.toMillis() >= yearStart)
      .reduce((sum, e) => sum + (Number(e.amount) || 0), 0);
    const npd = legalCache?.taxRegime === 'npd';
    const NPD_LIMIT = 2400000;

    const tile = (label, value) => `
      <div class="card" style="text-align:center;padding:14px 8px">
        <div style="font-size:22px;font-weight:700">${value}</div>
        <div class="small muted">${esc(label)}</div>
      </div>
    `;

    // Регистрации восстанавливаются по createdAt, а MRR задним числом не
    // посчитать — только из суточных снимков platformMetrics.
    const REGS_TREND_DAYS = 14;
    const dayKey = (ms) => new Date(ms).toISOString().slice(5, 10);
    const regsByDay = new Map();
    signupTimes.forEach((at) => {
      const ageDays = Math.floor((now - at) / day);
      if (ageDays < 0 || ageDays >= REGS_TREND_DAYS) return;
      const key = dayKey(at);
      regsByDay.set(key, (regsByDay.get(key) || 0) + 1);
    });
    const regsTrendPoints = Array.from({ length: REGS_TREND_DAYS }, (_, i) => {
      const ms = now - (REGS_TREND_DAYS - 1 - i) * day;
      const key = dayKey(ms);
      return { label: key, value: regsByDay.get(key) || 0 };
    });
    const mrrTrendPoints = (metrics || []).map((m) => ({ label: (m.date || '').slice(5), value: Number(m.mrr) || 0 }));

    body.innerHTML = `
      <div class="admin-stat-grid">
        ${tile('Заведений', liveTenants)}
        ${tile('Активных подписок', activeCount)}
        ${tile('MRR (оценка)', `${mrr.toLocaleString('ru-RU')} ₽`)}
        ${tile('Выручка (последние платежи)', `${totalRevenue.toLocaleString('ru-RU')} ₽`)}
        ${tile(npd ? 'Доход с 1 января (лимит НПД 2,4 млн)' : 'Доход с 1 января', `${yearRevenue.toLocaleString('ru-RU')} ₽`)}
        ${tile('Регистраций за 7 дней', signups7d)}
        ${tile('Регистраций за 30 дней', signups30d)}
      </div>
      <p class="small muted" style="margin-top:10px">
        Разбивка по статусам: ${Object.entries(byStatus).map(([s, n]) => `${esc(TENANT_STATUS_LABELS[s] || s)} — ${n}`).join(', ') || '—'}.
        Выручка — сумма последних ${revenueEvents.length} обработанных платежей, не весь исторический архив.
        Не учитываются демо-заведения${testPaid.length ? ` и тестовые оплаты (${testPaid.length} на ${testPaid.reduce((a, e) => a + (Number(e.amount) || 0), 0).toLocaleString('ru-RU')} ₽)` : ' и тестовые оплаты'};
        регистрации — новые владельцы, а не каждая точка сети.
      </p>
      ${paymentsHtml(allEvents, allTenants)}
      ${npd && yearRevenue >= NPD_LIMIT * 0.8 ? `
        <p class="small" style="color:var(--danger);margin-top:6px">Доход за год — ${Math.round(yearRevenue / NPD_LIMIT * 100)} % лимита
        налога на профессиональный доход (2,4 млн ₽ в год). После превышения НПД не применяется — заранее
        выберите другой режим (например, УСН) и обновите реквизиты и порядок чеков.</p>
      ` : ''}
      <div class="card" style="margin-top:14px">
        <div class="small muted">Регистрации по дням (последние ${REGS_TREND_DAYS} дней)</div>
        ${barChartHtml(regsTrendPoints, (v) => String(v))}
      </div>
      <div class="card" style="margin-top:14px">
        <div class="small muted">MRR по дням</div>
        ${mrrTrendPoints.length ? barChartHtml(mrrTrendPoints, (v) => `${v.toLocaleString('ru-RU')} ₽`) : `
          <p class="small muted" style="margin-top:8px">Снимков пока нет — появятся начиная с сегодняшнего дня (суточный таймер saas-gateway) или сразу после нажатия «Пересчитать лимиты сейчас» в блоке «Инфраструктура».</p>
        `}
      </div>
    `;
  };

  let tenants = null;
  let revenueEvents = null;
  let metrics = null;
  let chains = null;
  const maybeDraw = () => { if (tenants && revenueEvents && metrics && chains) draw(tenants, revenueEvents, metrics, chains); };
  // Режим налога (НПД) — из реквизитов платформы: для подписи и
  // предупреждения о лимите дохода.
  loadPlatformLegal().then(maybeDraw).catch(() => {});

  getDocs(collection(state.db, 'plans')).then((snap) => {
    state.plansById = {};
    snap.docs.forEach((d) => { state.plansById[d.id] = d.data(); });
  }).catch(() => { state.plansById = {}; });

  sub(onSnapshot(query(collection(state.db, 'tenants'), orderBy('createdAt', 'desc'), limit(500)), (snap) => {
    tenants = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    maybeDraw();
  }, () => { tenants = []; maybeDraw(); }));

  sub(onSnapshot(collection(state.db, 'chains'), (snap) => {
    chains = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    maybeDraw();
  }, () => { chains = []; maybeDraw(); }));

  // Статус фильтруем на клиенте — без лишнего составного индекса.
  sub(onSnapshot(query(collection(state.db, 'billingEvents'), orderBy('receivedAt', 'desc'), limit(500)), (snap) => {
    revenueEvents = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    maybeDraw();
  }, () => { revenueEvents = []; maybeDraw(); }));

  // desc + reverse: с asc limit(30) взял бы самые старые снимки.
  sub(onSnapshot(query(collection(state.db, 'platformMetrics'), orderBy('date', 'desc'), limit(30)), (snap) => {
    metrics = snap.docs.map((d) => d.data()).reverse();
    maybeDraw();
  }, () => { metrics = []; maybeDraw(); }));

  if ($('f-export-payments-csv')) {
    $('f-export-payments-csv').onclick = () => exportPaymentsCsv();
  }
}

async function exportPaymentsCsv() {
  const btn = $('f-export-payments-csv');
  if (btn) btn.disabled = true;
  try {
    const snap = await getDocs(query(collection(state.db, 'billingEvents'), orderBy('receivedAt', 'desc'), limit(500)));
    const rows = [['Дата', 'Заведение (id)', 'Сеть (id)', 'Статус', 'Назначение', 'Сумма, ₽']];
    snap.docs.forEach((d) => {
      const e = d.data();
      rows.push([
        fmtDateTime(e.receivedAt), e.tenantId || '—', e.chainId || '',
        e.status === 'succeeded' ? 'оплачен' : (e.status || '—'),
        BILLING_PURPOSE_LABELS[e.purpose] || e.purpose || '—', Number(e.amount) || 0,
      ]);
    });
    downloadCsv(`zalpos-платежи-${new Date().toISOString().slice(0, 10)}.csv`, rows);
  } catch (e) {
    toast(`Не удалось выгрузить платежи: ${e?.message || e}`);
  } finally {
    if (btn) btn.disabled = false;
  }
}

async function toggleTenantSuspension(tenantId, isSuspended) {
  try {
    await callSaasGateway(isSuspended ? 'enableTenant' : 'disableTenant',
      isSuspended ? { tenantId } : { tenantId, reason: 'Заблокировано вручную из консоли платформы' });
    toast(isSuspended ? 'Заведение разблокировано' : 'Заведение заблокировано');
  } catch (e) {
    toast(`Не удалось изменить статус: ${e?.message || e}`);
  }
}

async function changeTenantPlan(tenantId, planId) {
  try {
    await callSaasGateway('changeTenantPlan', { tenantId, planId });
    toast('Тариф изменён');
  } catch (e) {
    toast(`Не удалось изменить тариф: ${e?.message || e}`);
  }
}

/**
 * Удалить настоящее заведение (или убрать из списка уже удалённое). Подтверждение —
 * адрес заведения и пароль. Сервер перед удалением сохраняет копию на 30 дней.
 */
async function deleteTenantForever(tenantId, slug, name, gone) {
  const r = await uiDialog({
    danger: true,
    icon: '<svg viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18M8 6V4h8v2M6 6l1 14h10l1-14M10 11v6M14 11v6"/></svg>',
    title: gone ? `Убрать «${name}» из списка?` : `Удалить «${name}»?`,
    text: gone
      ? 'Данных у этого заведения уже нет — останется только строка в списке. Её можно убрать совсем.'
      : 'Безвозвратно удалятся меню, чеки, гости, сотрудники и курьеры заведения. Копия данных сохранится на сервере 30 дней — по ней можно восстановить заведение, если удалили по ошибке.',
    fields: [
      { name: 'slug', label: 'Адрес заведения', placeholder: slug, match: slug, hint: `Чтобы подтвердить, введите <b>${esc(slug)}</b>` },
      { name: 'password', type: 'password', label: 'Ваш пароль', placeholder: 'Пароль от панели' },
    ],
    ok: gone ? 'Убрать из списка' : 'Удалить навсегда',
    onOk: async ({ password }) => checkPassword(password),
  });
  if (!r) return;
  try {
    const res = await callSaasGateway('adminDeleteTenant', { tenantId, confirm: r.slug.trim() });
    toast(gone ? 'Убрано из списка' : `Заведение удалено${res.data.backup ? ' · копия на сервере 30 дней' : ''}`);
  } catch (e) {
    toast(`Не удалось удалить: ${e?.message || e}`);
  }
}

async function deleteDemoTenant(tenantId) {
  if (!(await reauthenticate('удалить демо-заведение со всеми данными', { title: 'Удалить демо-заведение?' }))) return;
  try {
    await callSaasGateway('deleteDemoTenant', { tenantId });
    toast('Демо-заведение удалено');
  } catch (e) {
    toast(`Не удалось удалить: ${e?.message || e}`);
  }
}

// ---------- СОТРУДНИКИ ПЛАТФОРМЫ (СУПЕР-АДМИНЫ) ----------

function watchSuperAdmins() {
  const body = $('admin-super-admins');
  sub(onSnapshot(collection(state.db, 'superAdmins'), (snap) => {
    const admins = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    body.innerHTML = admins.length ? admins.map((a) => `
      <div class="row" style="justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid var(--border)">
        <div class="grow" style="min-width:0">
          <div class="ellipsis">${esc(a.email || `без email · ${a.id.slice(-6).toUpperCase()}`)}${a.id === state.uid ? ' <span class="muted small">(вы)</span>' : ''}</div>
          <div class="small muted">с ${a.grantedAt ? fmtDate(a.grantedAt) : (a.since || '—')}</div>
        </div>
        ${a.id !== state.uid ? `<button class="btn-link f-super-admin-revoke" data-id="${esc(a.id)}" style="width:auto;color:var(--danger)">Снять доступ</button>` : ''}
      </div>
    `).join('') : '<p class="small muted">Список пуст.</p>';

    document.querySelectorAll('.f-super-admin-revoke').forEach((el) => {
      el.onclick = () => revokeSuperAdmin(el.dataset.id);
    });
  }, () => {
    body.innerHTML = '<p class="small muted">Список недоступен.</p>';
  }));

  $('f-super-admin-grant').onclick = async () => {
    const email = $('f-super-admin-email').value.trim();
    const errEl = $('f-super-admin-error');
    errEl.textContent = '';
    if (!email) { errEl.textContent = 'Введите email'; return; }
    if (!(await reauthenticate(`назначить супер-админом ${email}`))) return;
    $('f-super-admin-grant').disabled = true;
    try {
      await promoteSuperAdmin(email);
      $('f-super-admin-email').value = '';
      toast('Назначен супер-админом');
    } catch (e) {
      errEl.textContent = e?.message || 'Не удалось назначить';
    } finally {
      $('f-super-admin-grant').disabled = false;
    }
  };
}

// Только через сервер: он проверяет свежий ввод пароля и подтверждённую
// почту кандидата и пишет журнал. forceRefresh — чтобы токен нёс новый
// auth_time после reauthenticate().
async function promoteSuperAdmin(email) {
  await callSaasGateway('grantSuperAdmin', { email }, { forceRefresh: true });
}

async function revokeSuperAdmin(uid) {
  if (uid === state.uid) {
    toast('Нельзя снять доступ у самого себя — попросите другого супер-админа');
    return;
  }
  if (!(await uiConfirm('Снять права супер-админа платформы у этого пользователя?'))) return;
  if (!(await reauthenticate('снять доступ супер-админа'))) return;
  try {
    await callSaasGateway('revokeSuperAdmin', { uid }, { forceRefresh: true });
    toast('Доступ снят');
  } catch (e) {
    toast(`Не удалось снять доступ: ${e?.message || e}`);
  }
}

// ---------- БЕЗОПАСНОСТЬ ----------

/** «Chrome · Windows» из User-Agent — чтобы в списке входов было видно, с
 *  какого устройства заходили, без простыни строки браузера. */
function describeUserAgent(ua) {
  const s = String(ua || '');
  if (!s) return 'неизвестное устройство';
  const browser = /YaBrowser/.test(s) ? 'Яндекс Браузер'
    : /Edg\//.test(s) ? 'Edge'
      : /OPR\//.test(s) ? 'Opera'
        : /Firefox\//.test(s) ? 'Firefox'
          : /Chrome\//.test(s) ? 'Chrome'
            : /Safari\//.test(s) ? 'Safari' : 'браузер';
  const os = /Windows/.test(s) ? 'Windows'
    : /Android/.test(s) ? 'Android'
      : /iPhone|iPad|iPod/.test(s) ? 'iOS'
        : /Mac OS X|Macintosh/.test(s) ? 'macOS'
          : /Linux/.test(s) ? 'Linux' : '';
  return os ? `${browser} · ${os}` : browser;
}

/** Секунды (sessionsValidAfter) → «дд.мм.гггг чч:мм». */
function fmtEpochSec(sec) {
  return typeof sec === 'number' ? fmtDateTime(Timestamp.fromMillis(sec * 1000)) : '—';
}

/** «Выйти на всех устройствах» для себя или другого супер-админа (см.
 *  handleRevokeAdminSessions в saas-gateway). Свои сеансы — без пароля
 *  (это защитное действие), чужие — только после ввода пароля. */
async function revokeAdminSessions(uid, label, reason) {
  const self = uid === state.uid;
  const question = self
    ? 'Завершить ВСЕ ваши сеансы панели на всех устройствах, включая этот? Потребуется войти заново.'
    : `Завершить все сеансы супер-админа ${label} на всех устройствах? Ему придётся войти заново.`;
  if (!(await uiConfirm(question))) return;
  if (!self && !(await reauthenticate(`завершить сеансы ${label}`))) return;
  try {
    await callSaasGateway('revokeAdminSessions', { uid, reason: reason || null }, { forceRefresh: !self });
    if (self) {
      toast('Все сеансы завершены — войдите заново');
      await signOut(state.auth);
    } else {
      toast('Сеансы завершены');
    }
  } catch (e) {
    toast(`Не удалось завершить сеансы: ${e?.message || e}`);
  }
}

/** Раздел «Безопасность» панели платформы: переключатель подразделов и их
 *  загрузка. */
function watchSecurity() {
  document.querySelectorAll('.sec-tab').forEach((el) => {
    el.onclick = () => {
      document.querySelectorAll('.sec-tab').forEach((b) => b.classList.toggle('active', b === el));
      document.querySelectorAll('.sec-pane').forEach((p) => p.classList.toggle('active', p.dataset.secPane === el.dataset.sec));
    };
  });
  watchSecurityAccess();
  watchSecurityJournal();
  let platformLoaded = false;
  document.querySelector('.sec-tab[data-sec="platform"]')?.addEventListener('click', () => {
    if (!platformLoaded) { platformLoaded = true; loadSecurityPlatform(); }
  });
  if ($('f-sec-platform-refresh')) $('f-sec-platform-refresh').onclick = () => loadSecurityPlatform();
  watchSecurityActivity();
  let devicesLoaded = false;
  document.querySelector('.sec-tab[data-sec="activity"]')?.addEventListener('click', () => {
    if (!devicesLoaded) { devicesLoaded = true; loadSecurityDevices(); }
  });
  if ($('f-sec-devices-all')) $('f-sec-devices-all').onchange = () => loadSecurityDevices();
  watchSecurityData();
}

const DATA_REQUEST_KIND_LABELS = { delete: 'Удалить данные', export: 'Выдать копию данных', correct: 'Исправить данные' };
const DATA_REQUEST_SUBJECT_LABELS = { guest: 'гость', owner: 'владелец заведения', other: 'другое лицо' };
const DATA_REQUEST_STATUS_LABELS = { new: 'новый', done: 'выполнен', rejected: 'отклонён' };

/** Название заведения/сети по id — для строк реестра и журнала удалений
 *  (одно чтение на id, дальше из кэша). */
const securityNameCache = new Map();
async function securityRootName(collectionName, id) {
  if (!id) return '';
  const key = `${collectionName}/${id}`;
  if (!securityNameCache.has(key)) {
    securityNameCache.set(key, getDoc(doc(state.db, collectionName, id))
      .then((d) => (d.exists() ? (d.data().name || d.data().slug || id) : id))
      .catch(() => id));
  }
  return securityNameCache.get(key);
}

/** Обезличить гостя (saas-gateway handleAnonymizeGuest) — только после
 *  ввода пароля. */
async function anonymizeGuest({ scope, id, clientUid, requestId, label }) {
  if (!(await uiConfirm(`Обезличить гостя ${label || ''}? Имя, телефон и день рождения будут удалены из профиля и из броней, заказов и отзывов, бонусы сгорят, аккаунт гостя удалится. Отменить нельзя.`))) return;
  if (!(await reauthenticate('обезличить гостя'))) return;
  try {
    const r = (await callSaasGateway('anonymizeGuest', { scope, id, clientUid, requestId: requestId || null }, { forceRefresh: true })).data;
    toast(`Гость обезличен · очищено записей: ${r.scrubbedRecords}`);
  } catch (e) {
    toast(`Не удалось: ${e?.message || e}`);
  }
}

/** «Данные»: реестр запросов (dataRequests), поиск гостя по телефону и
 *  журнал удалений. */
function watchSecurityData() {
  const reqBox = $('sec-requests');
  const delBox = $('sec-deletions');

  sub(onSnapshot(query(collection(state.db, 'dataRequests'), orderBy('createdAt', 'desc'), limit(100)), async (snap) => {
    const rows = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    const now = Date.now();
    const html = await Promise.all(rows.map(async (r) => {
      const venue = r.chainId ? await securityRootName('chains', r.chainId) : r.tenantId ? await securityRootName('tenants', r.tenantId) : '';
      const due = r.dueAt?.toMillis ? r.dueAt.toMillis() : null;
      const overdue = r.status === 'new' && due && due < now;
      const canAnonymize = r.status === 'new' && r.kind === 'delete' && r.subjectType === 'guest' && r.clientUid;
      return `
        <div class="card sec-row${overdue ? ' sec-bad' : r.status === 'new' ? ' sec-warn' : ''}">
          <div class="grow" style="min-width:0">
            <div style="font-weight:600">${esc(DATA_REQUEST_KIND_LABELS[r.kind] || r.kind)} · ${esc(DATA_REQUEST_SUBJECT_LABELS[r.subjectType] || r.subjectType)}</div>
            <div class="small">${esc(r.contact || '—')}${r.guestName ? ` · ${esc(r.guestName)}` : ''}${venue ? ` · ${esc(venue)}` : ''}</div>
            <div class="small muted">${r.source === 'guest-web' ? 'из профиля гостя' : `заведён вручную${r.createdByEmail ? ` (${esc(r.createdByEmail)})` : ''}`} · ${fmtDateTime(r.createdAt)}${r.note ? ` · ${esc(r.note)}` : ''}</div>
            <div class="small ${overdue ? '' : 'muted'}">${r.status === 'new'
              ? `${overdue ? '<b style="color:var(--danger)">Просрочен</b> · ' : ''}ответить до ${due ? fmtMs(due) : '—'}`
              : `${esc(DATA_REQUEST_STATUS_LABELS[r.status] || r.status)} ${fmtDateTime(r.resolvedAt)}${r.resolution ? ` · ${esc(r.resolution)}` : ''}`}</div>
          </div>
          ${r.status === 'new' ? `
            <div class="row" style="flex-wrap:wrap;gap:6px;flex:none">
              ${canAnonymize ? `<button type="button" class="btn btn-ghost f-dr-anon" data-id="${esc(r.id)}" data-scope="${r.chainId ? 'chain' : 'tenant'}" data-root="${esc(r.chainId || r.tenantId)}" data-uid="${esc(r.clientUid)}" data-label="${esc(r.contact || '')}" style="width:auto">Обезличить гостя</button>` : ''}
              <button type="button" class="btn-link f-dr-resolve" data-id="${esc(r.id)}" data-status="done" style="width:auto">Выполнен</button>
              <button type="button" class="btn-link f-dr-resolve" data-id="${esc(r.id)}" data-status="rejected" style="width:auto;color:var(--danger)">Отклонить</button>
            </div>` : ''}
        </div>`;
    }));
    reqBox.innerHTML = html.join('') || '<p class="small muted">Запросов пока не было.</p>';
    reqBox.querySelectorAll('.f-dr-anon').forEach((el) => {
      el.onclick = () => anonymizeGuest({ scope: el.dataset.scope, id: el.dataset.root, clientUid: el.dataset.uid, requestId: el.dataset.id, label: el.dataset.label });
    });
    reqBox.querySelectorAll('.f-dr-resolve').forEach((el) => {
      el.onclick = async () => {
        const done = el.dataset.status === 'done';
        const resolution = (await uiPrompt(done ? 'Что сделано (для истории):' : 'Причина отказа (для истории):', ''));
        if (resolution === null) return;
        try {
          await callSaasGateway('resolveDataRequest', { id: el.dataset.id, status: el.dataset.status, resolution });
          toast(done ? 'Запрос отмечен выполненным' : 'Запрос отклонён');
        } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
      };
    });
  }, () => { reqBox.innerHTML = '<p class="small muted">Реестр недоступен.</p>'; }));

  if ($('f-dr-create')) {
    $('f-dr-create').onclick = async () => {
      const errEl = $('f-dr-error');
      errEl.textContent = '';
      const contact = $('f-dr-contact').value.trim();
      if (!contact) { errEl.textContent = 'Укажите телефон или email'; return; }
      $('f-dr-create').disabled = true;
      try {
        await callSaasGateway('createDataRequest', {
          subjectType: $('f-dr-subject').value, kind: $('f-dr-kind').value, contact, note: $('f-dr-note').value.trim(),
        });
        $('f-dr-contact').value = ''; $('f-dr-note').value = '';
        toast('Запрос заведён');
      } catch (e) {
        errEl.textContent = e?.message || 'Не удалось';
      } finally {
        $('f-dr-create').disabled = false;
      }
    };
  }

  if ($('f-guest-find')) {
    $('f-guest-find').onclick = async () => {
      const box = $('sec-guest-found');
      box.innerHTML = '<div class="spinner"></div>';
      try {
        const r = (await callSaasGateway('findGuest', { phone: $('f-guest-phone').value })).data;
        box.innerHTML = r.matches.length ? r.matches.map((m) => `
          <div class="sec-row" style="padding:8px 0;border-top:1px solid var(--border)">
            <div class="grow" style="min-width:0">
              <div style="font-weight:600">${esc(m.guestName || 'Без имени')}${m.anonymized ? ' <span class="muted small">(уже обезличен)</span>' : ''}</div>
              <div class="small muted">${m.scope === 'chain' ? 'Сеть' : 'Заведение'} «${esc(m.name || m.id)}» · визитов: ${Number(m.visits) || 0}</div>
            </div>
            ${m.anonymized ? '' : `<button type="button" class="btn btn-ghost f-guest-anon" data-scope="${m.scope}" data-root="${esc(m.id)}" data-uid="${esc(m.clientUid)}" style="width:auto;flex:none">Обезличить</button>`}
          </div>`).join('') : `<p class="small muted">Гостя с номером ${esc(r.phone)} нет ни в одном заведении.</p>`;
        box.querySelectorAll('.f-guest-anon').forEach((el) => {
          el.onclick = () => anonymizeGuest({ scope: el.dataset.scope, id: el.dataset.root, clientUid: el.dataset.uid, label: r.phone });
        });
      } catch (e) {
        box.innerHTML = `<p class="small" style="color:var(--danger)">${esc(e?.message || String(e))}</p>`;
      }
    };
  }

  // Обезличивания, самоудаления гостей и удаления демо — из securityLog,
  // стирание заведений и сетей после льготного периода — из auditLogs
  // (их пишет ночная задача биллинга).
  let secDeletions = [];
  let auditDeletions = [];
  const drawDeletions = async () => {
    const rows = [
      ...secDeletions.map((e) => ({ at: e.createdAt, kind: e.action, e })),
      ...auditDeletions.map((e) => ({ at: e.createdAt, kind: e.action, e })),
    ].sort((a, b) => (b.at?.toMillis?.() || 0) - (a.at?.toMillis?.() || 0)).slice(0, 100);
    const html = await Promise.all(rows.map(async ({ at, kind, e }) => {
      const m = e.metadata || {};
      let title = '';
      let detail = '';
      if (kind === 'guestAnonymized') {
        title = 'Гость обезличен';
        detail = `${m.phone || ''}${m.guestName ? ` · ${m.guestName}` : ''} · ${m.scope === 'chain' ? 'сеть' : 'заведение'} «${m.rootName || m.rootId || ''}» · очищено записей: ${m.scrubbedRecords ?? 0}`;
      } else if (kind === 'guestSelfDeleted') {
        title = 'Гость удалил свои данные сам';
        detail = `${m.scope === 'chain' ? 'сеть' : 'заведение'} «${m.rootName || m.rootId || ''}» · очищено записей: ${m.scrubbedRecords ?? 0}`;
      } else if (kind === 'demoTenantDeletedBySuperAdmin') {
        title = 'Удалено демо-заведение';
        detail = m.tenantName || e.tenantId || '';
      } else if (kind === 'tenantDataPurged') {
        title = 'Стёрты данные заведения (льготный период истёк)';
        detail = await securityRootName('tenants', e.tenantId);
      } else if (kind === 'chainDataPurged') {
        title = 'Стёрты данные сети (льготный период истёк)';
        detail = await securityRootName('chains', m.chainId);
      }
      return `
        <div class="card">
          <div class="row" style="justify-content:space-between;gap:10px;align-items:flex-start">
            <div class="grow" style="min-width:0">
              <div style="font-weight:600">${esc(title)}</div>
              <div class="small">${esc(detail)}</div>
              <div class="small muted">${esc(e.actorEmail || (e.actorId ? e.actorId : 'автоматически'))}</div>
            </div>
            <div class="small muted" style="flex:none">${fmtDateTime(at)}</div>
          </div>
        </div>`;
    }));
    delBox.innerHTML = html.join('') || '<p class="small muted">Удалений пока не было.</p>';
  };
  sub(onSnapshot(query(collection(state.db, 'securityLog'), where('action', 'in', ['guestAnonymized', 'guestSelfDeleted', 'demoTenantDeletedBySuperAdmin']), limit(100)), (snap) => {
    secDeletions = snap.docs.map((d) => d.data());
    drawDeletions();
  }, () => {}));
  sub(onSnapshot(query(collection(state.db, 'auditLogs'), where('action', 'in', ['tenantDataPurged', 'chainDataPurged']), limit(100)), (snap) => {
    auditDeletions = snap.docs.map((d) => d.data());
    drawDeletions();
  }, () => {}));
}

const SIGNUP_TYPE_LABELS = {
  tenant: 'заведение', chain: 'сеть', demo: 'демо',
  rateLimited: 'упор в лимит демо', blocked: 'отказ по блокировке',
};

/** Заблокировать IP / домен почты (saas-gateway handleBlockEntry). */
async function addBlockEntry(type, value, reason) {
  await callSaasGateway('blockEntry', { type, value, reason: reason || null });
}

/** «Активность»: регистрации по IP (signupEvents) и блок-лист (blocklist). */
function watchSecurityActivity() {
  const signupsBox = $('sec-signups');
  const blockBox = $('sec-blocklist');
  let blocked = [];
  let events = [];

  const drawSignups = () => {
    const now = Date.now();
    const byIp = new Map();
    events.forEach((e) => {
      const at = e.createdAt?.toMillis ? e.createdAt.toMillis() : now;
      const g = byIp.get(e.ip) || { ip: e.ip, day: 0, week: 0, types: new Set(), who: new Set(), last: 0 };
      g.week += 1;
      if (now - at < 86400000) g.day += 1;
      g.types.add(e.type);
      if (e.email) g.who.add(e.email);
      g.last = Math.max(g.last, at);
      byIp.set(e.ip, g);
    });
    const blockedIps = new Set(blocked.filter((b) => b.type === 'ip').map((b) => b.value));
    const rows = [...byIp.values()].map((g) => ({
      ...g, flag: g.day >= 3 || g.types.has('rateLimited') || g.types.has('blocked'),
    })).sort((a, b) => (b.flag - a.flag) || (b.day - a.day) || (b.week - a.week)).slice(0, 30);
    signupsBox.innerHTML = rows.length ? rows.map((g) => `
      <div class="card sec-row${g.flag ? ' sec-warn' : ''}">
        <div class="grow" style="min-width:0">
          <div style="font-weight:600">${esc(g.ip)}${blockedIps.has(g.ip) ? ' <span class="small" style="color:var(--danger)">заблокирован</span>' : ''}</div>
          <div class="small muted">За сутки: ${g.day} · за неделю: ${g.week} · ${[...g.types].map((t) => esc(SIGNUP_TYPE_LABELS[t] || t)).join(', ')}</div>
          ${g.who.size ? `<div class="small muted ellipsis">${[...g.who].slice(0, 3).map(esc).join(', ')}${g.who.size > 3 ? ` и ещё ${g.who.size - 3}` : ''}</div>` : ''}
          <div class="small muted">Последняя: ${fmtMs(g.last)}</div>
        </div>
        ${blockedIps.has(g.ip) ? '' : `<button type="button" class="btn btn-ghost f-sec-block-ip" data-ip="${esc(g.ip)}" style="width:auto;flex:none">Заблокировать IP</button>`}
      </div>`).join('') : '<p class="small muted">За неделю регистраций не было.</p>';
    signupsBox.querySelectorAll('.f-sec-block-ip').forEach((el) => {
      el.onclick = async () => {
        const reason = (await uiPrompt(`Заблокировать регистрации с ${el.dataset.ip}? Причина (необязательно):`, 'массовые регистрации'));
        if (reason === null) return;
        try { await addBlockEntry('ip', el.dataset.ip, reason); toast('IP заблокирован'); } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
      };
    });
  };

  const since = Timestamp.fromMillis(Date.now() - 7 * 86400000);
  sub(onSnapshot(query(collection(state.db, 'signupEvents'), where('createdAt', '>=', since), orderBy('createdAt', 'desc'), limit(500)), (snap) => {
    events = snap.docs.map((d) => d.data());
    drawSignups();
  }, () => { signupsBox.innerHTML = '<p class="small muted">Недоступно.</p>'; }));

  sub(onSnapshot(collection(state.db, 'blocklist'), (snap) => {
    blocked = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    blockBox.innerHTML = blocked.length ? blocked.map((b) => `
      <div class="card sec-row">
        <div class="grow" style="min-width:0">
          <div style="font-weight:600">${b.type === 'ip' ? 'IP' : 'Почта @'}${esc(b.type === 'ip' ? ` ${b.value}` : b.value)}</div>
          <div class="small muted">${fmtDateTime(b.createdAt)} · ${esc(b.createdByEmail || '—')}${b.reason ? ` · ${esc(b.reason)}` : ''}</div>
        </div>
        <button type="button" class="btn-link f-sec-unblock" data-id="${esc(b.id)}" style="width:auto;flex:none">Снять</button>
      </div>`).join('') : '<p class="small muted">Блокировок нет.</p>';
    blockBox.querySelectorAll('.f-sec-unblock').forEach((el) => {
      el.onclick = async () => {
        if (!(await uiConfirm('Снять блокировку?'))) return;
        try { await callSaasGateway('unblockEntry', { id: el.dataset.id }); toast('Блокировка снята'); } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
      };
    });
    drawSignups();
  }, () => { blockBox.innerHTML = ''; }));

  if ($('f-sec-block-add')) {
    $('f-sec-block-add').onclick = async () => {
      const errEl = $('f-sec-block-error');
      errEl.textContent = '';
      const value = $('f-sec-block-value').value.trim();
      if (!value) { errEl.textContent = 'Укажите IP-адрес или домен почты'; return; }
      $('f-sec-block-add').disabled = true;
      try {
        await addBlockEntry($('f-sec-block-type').value, value, $('f-sec-block-reason').value.trim());
        $('f-sec-block-value').value = '';
        $('f-sec-block-reason').value = '';
        toast('Заблокировано');
      } catch (e) {
        errEl.textContent = e?.message || 'Не удалось заблокировать';
      } finally {
        $('f-sec-block-add').disabled = false;
      }
    };
  }
}

/** Кассовые устройства с последней активностью (saas-gateway
 *  handleSecurityDevices). По умолчанию — только те, что 30+ дней не на
 *  связи, и отключённые. */
async function loadSecurityDevices() {
  const box = $('sec-devices');
  if (!box) return;
  box.innerHTML = '<div class="spinner"></div>';
  let devices;
  try {
    devices = (await callSaasGateway('securityDevices', {})).data.devices || [];
  } catch (e) {
    box.innerHTML = `<p class="small muted">Не удалось загрузить: ${esc(e?.message || String(e))}</p>`;
    return;
  }
  const STALE_MS = 30 * 86400000;
  const now = Date.now();
  const showAll = $('f-sec-devices-all')?.checked;
  const withFlags = devices.filter((d) => !d.demo).map((d) => ({
    ...d,
    disabled: d.status === 'disabled' || d.authDisabled,
    stale: !d.lastActiveAt || now - d.lastActiveAt >= STALE_MS,
  }));
  const shown = withFlags
    .filter((d) => showAll || d.disabled || d.stale)
    .sort((a, b) => (a.lastActiveAt || 0) - (b.lastActiveAt || 0));
  const staleCount = withFlags.filter((d) => d.stale && !d.disabled).length;
  box.innerHTML = `<p class="small muted">Всего устройств: ${withFlags.length} · давно не на связи: ${staleCount}.</p>`
    + (shown.length ? shown.map((d) => `
      <div class="card sec-row${d.disabled ? '' : d.stale ? ' sec-warn' : ''}">
        <div class="grow" style="min-width:0">
          <div style="font-weight:600" class="ellipsis">${esc(d.tenantName || d.tenantId)}${d.tenantSlug ? ` <span class="muted small">(${esc(d.tenantSlug)})</span>` : ''}</div>
          <div class="small muted">${esc(d.deviceName || 'Касса')} · ${esc(d.platform || '—')} · подключено ${fmtMs(d.createdAt)}</div>
          <div class="small ${d.stale && !d.disabled ? '' : 'muted'}">Последняя активность: ${d.lastActiveAt ? fmtMs(d.lastActiveAt) : 'нет данных'}${d.disabled ? ' · <span style="color:var(--danger)">отключено</span>' : ''}</div>
        </div>
        <button type="button" class="btn btn-ghost f-sec-device" data-tenant="${esc(d.tenantId)}" data-uid="${esc(d.uid)}" data-enable="${d.disabled ? '1' : '0'}" style="width:auto;flex:none">
          ${d.disabled ? 'Включить' : 'Отключить'}</button>
      </div>`).join('') : '<p class="small muted">Все устройства на связи.</p>');
  box.querySelectorAll('.f-sec-device').forEach((el) => {
    el.onclick = async () => {
      const enable = el.dataset.enable === '1';
      let reason = null;
      if (!enable) {
        reason = (await uiPrompt('Отключить устройство? Оно сразу потеряет доступ к данным заведения. Причина (необязательно):', 'давно не на связи'));
        if (reason === null) return;
      } else if (!(await uiConfirm('Включить устройство обратно?'))) return;
      el.disabled = true;
      try {
        await callSaasGateway(enable ? 'enableDevice' : 'disableDevice', { tenantId: el.dataset.tenant, uid: el.dataset.uid, reason });
        toast(enable ? 'Устройство включено' : 'Устройство отключено');
      } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
      loadSecurityDevices();
    };
  });
}

function fmtMs(ms) {
  return typeof ms === 'number' ? fmtDateTime(Timestamp.fromMillis(ms)) : '—';
}
function fmtBytes(n) {
  if (!(n > 0)) return '0 Б';
  if (n < 1024) return `${n} Б`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(0)} КБ`;
  return `${(n / 1024 / 1024).toFixed(1)} МБ`;
}
/** Строка чек-листа: ok | warn | bad | unknown. */
function checkRowHtml(level, title, detail, actionsHtml = '') {
  const icon = { ok: '✅', warn: '⚠️', bad: '⛔', unknown: '❔' }[level] || '❔';
  const cls = level === 'warn' ? ' sec-warn' : level === 'bad' ? ' sec-bad' : '';
  return `
    <div class="card${cls}">
      <div class="row" style="align-items:flex-start;gap:10px">
        <div style="flex:none">${icon}</div>
        <div class="grow" style="min-width:0">
          <div style="font-weight:600">${esc(title)}</div>
          ${detail ? `<div class="small muted" style="margin-top:4px">${detail}</div>` : ''}
          ${actionsHtml ? `<div class="row" style="flex-wrap:wrap;gap:8px;margin-top:10px">${actionsHtml}</div>` : ''}
        </div>
      </div>
    </div>`;
}

/** «Платформа»: чек-лист состояния (см. handleSecurityStatus в
 *  saas-gateway). */
async function loadSecurityPlatform() {
  const box = $('sec-platform');
  if (!box) return;
  box.innerHTML = '<div class="spinner"></div>';
  let st;
  try {
    st = (await callSaasGateway('securityStatus', {})).data;
  } catch (e) {
    box.innerHTML = checkRowHtml('bad', 'Сервер платформы не ответил', esc(e?.message || String(e)));
    return;
  }
  const rows = [];
  const DAY = 86400000;

  // Правила базы
  if (st.rules?.status === 'ok') {
    rows.push(checkRowHtml('ok', 'Правила базы актуальны', `Включая защиту завершённых сеансов супер-админов${st.rules.updatedAt ? ` · опубликованы ${esc(new Date(st.rules.updatedAt).toLocaleString('ru-RU'))}` : ''}.`));
  } else if (st.rules?.status === 'outdated') {
    rows.push(checkRowHtml('bad', 'Сервер работает по старым правилам доступа', 'Обновите сервер (push в production) — правила лежат в saas/firestore.rules и подхватываются при перезапуске; без этого часть защит не действует.'));
  } else {
    rows.push(checkRowHtml('unknown', 'Не удалось проверить правила базы',
      `Сервер не смог прочитать файл правил saas/firestore.rules — проверьте, что обновление сервера прошло.${st.rules?.error ? `<br><span class="muted">${esc(st.rules.error.slice(0, 160))}</span>` : ''}`));
  }

  // Секреты
  const missing = (st.secrets || []).filter((x) => !x.set);
  rows.push(checkRowHtml(missing.length ? 'bad' : 'ok',
    missing.length ? `Не заданы настройки сервера: ${missing.length}` : 'Все ключи и секреты сервера заданы',
    (st.secrets || []).map((x) => `${x.set ? '✓' : '✗'} ${esc(x.label)} <span class="muted">(${esc(x.key)})</span>`).join('<br>')
      + '<br>Значения не показываются — только есть они или нет. Задаются в <code>/etc/saas-gateway.env</code>.'));

  // Настоящий IP
  rows.push(st.realIpHeader
    ? checkRowHtml('ok', 'Сервер видит настоящие IP посетителей', 'nginx передаёт заголовок X-Real-IP — журнал входов и лимиты по IP работают.')
    : checkRowHtml('warn', 'nginx не передаёт настоящий IP', 'В журнале входов будет 127.0.0.1, а лимиты по IP сработают на всех сразу. Добавьте в <code>location /saas/</code>: <code>proxy_set_header X-Real-IP $remote_addr;</code>'));

  // Платёжный сервис подписок — Робокасса (Result URL).
  const wh = st.billingWebhook || {};
  const whAge = wh.lastReceivedAt ? Date.now() - wh.lastReceivedAt : null;
  const rk = true;
  const payName = 'Робокассы';
  const payHint = 'Если оплаты есть, а уведомлений нет — проверьте в «Технических настройках» Робокассы Result URL: '
    + '<code>https://pii.zalpos.ru/saas/robokassaResult</code> (GET или POST; адрес <code>…/guestPayRobokassa</code> тоже подходит) '
    + 'и алгоритм подписи (ROBOKASSA_HASH на сервере).';
  rows.push(checkRowHtml(
    !wh.lastReceivedAt ? 'unknown' : whAge > 45 * DAY ? 'warn' : 'ok',
    !wh.lastReceivedAt ? `Уведомлений от ${payName} ещё не было` : whAge > 45 * DAY ? `От ${payName} давно не было уведомлений` : `Уведомления об оплатах от ${payName} доходят`,
    `${wh.lastReceivedAt ? `Последнее: ${fmtMs(wh.lastReceivedAt)}${wh.lastEvent ? ` (${esc(wh.lastEvent)})` : ''}. ` : ''}${wh.lastPaymentAt ? `Последний платёж: ${fmtMs(wh.lastPaymentAt)}. ` : ''}`
      + payHint + '<div id="f-sec-rk-out"></div>',
    '<button type="button" class="btn btn-ghost" id="f-sec-rk-check" style="width:auto">Проверить Робокассу</button>'));
  if (rk && st.robokassaTest) {
    rows.push(checkRowHtml('warn', 'Робокасса в тестовом режиме',
      'Платежи тестовые, деньги не списываются. После активации магазина уберите <code>ROBOKASSA_TEST=1</code> и впишите боевые пароли №1 и №2 в <code>/etc/saas-gateway.env</code>.'));
  }

  // Сертификаты
  const c = st.certificates;
  if (!c) {
    rows.push(checkRowHtml('unknown', 'Сертификаты HTTPS ещё не проверялись', 'Первая проверка идёт через 5 минут после запуска сервера и дальше раз в сутки.',
      '<button type="button" class="btn btn-ghost f-sec-certs" style="width:auto">Проверить сейчас</button>'));
  } else {
    const problems = c.problems || [];
    const soon = c.soonest;
    rows.push(checkRowHtml(problems.length ? (problems.some((p) => p.error || p.daysLeft < 3) ? 'bad' : 'warn') : 'ok',
      problems.length ? `Проблемы с сертификатами HTTPS: ${problems.length} из ${c.total}` : `Сертификаты HTTPS в порядке (${c.total})`,
      `Проверено: ${fmtMs(c.checkedAt)}.${soon ? ` Ближайший срок: ${esc(soon.host)} — через ${soon.daysLeft} ${pluralDays(soon.daysLeft)}.` : ''}`
        + (problems.length ? '<br>' + problems.map((p) => `${esc(p.host)} — ${p.error ? esc(p.error) : `истекает через ${p.daysLeft} ${pluralDays(p.daysLeft)}`}`
          + (!String(p.host).startsWith('pii.') ? ` <button type="button" class="btn-link sec-inline-link f-sec-reprovision" data-host="${esc(p.host)}">выпустить заново</button>` : '')).join('<br>') : '')
        + '<br>certbot продлевает сертификаты сам; предупреждение значит, что продление не сработало.',
      '<button type="button" class="btn btn-ghost f-sec-certs" style="width:auto">Проверить сейчас</button>'));
  }

  // Резервные копии
  const b = st.backup || {};
  const set = st.backupSettings || {};
  const okAge = b.lastOkAt ? Date.now() - b.lastOkAt : null;
  const level = b.status === 'too_large' ? 'warn' : b.status === 'error' ? 'bad' : !b.lastOkAt ? 'warn' : okAge > 3 * DAY ? 'warn' : 'ok';
  const title = b.status === 'too_large' ? 'База слишком большая для бесплатной резервной копии'
    : b.status === 'error' ? 'Последняя резервная копия не удалась'
      : !b.lastOkAt ? 'Резервных копий базы ещё нет'
        : okAge > 3 * DAY ? 'Резервная копия давно не обновлялась' : 'Резервные копии базы делаются';
  const files = st.backups || [];
  rows.push(checkRowHtml(level, title,
    `${b.lastOkAt ? `Последняя удачная: ${fmtMs(b.lastOkAt)} · ${b.docs ?? '—'} документов · ${fmtBytes(b.bytes)}. ` : ''}`
      + `${b.error ? `${esc(b.error)}. ` : ''}`
      + `Автоматически раз в ${set.intervalHours || 24} ч, хранятся последние ${set.keep || 14}, лимит — ${set.maxDocs || 20000} документов (бесплатная квота чтений Firebase).`
      + '<br>Копии лежат на этом же сервере: если сервер пропадёт, пропадут и они — раз в неделю скачивайте свежую к себе. Восстановление — скрипт <code>restore-backup.js</code> (см. README сервера).'
      + (files.length ? '<br>' + files.slice(0, 5).map((f) => `${esc(f.name)} · ${fmtBytes(f.bytes)} <button type="button" class="btn-link sec-inline-link f-sec-backup-dl" data-name="${esc(f.name)}">скачать</button>`).join('<br>') : ''),
    '<button type="button" class="btn btn-ghost" id="f-sec-backup-now" style="width:auto">Сделать копию сейчас</button>'));

  // Где хранятся данные: Firestore или собственный сервер (заполняется ниже).
  rows.push('<div id="sec-data-backend"></div>');

  // Супер-админы и сервер
  const n = st.superAdmins || 0;
  rows.push(checkRowHtml(n === 1 || n > 5 ? 'warn' : 'ok', `Супер-админов: ${n}`,
    n === 1 ? 'Назначьте второго доверенного человека, иначе при потере доступа восстановить панель будет некому.' : n > 5 ? 'Снимите тех, кому полный доступ больше не нужен.' : 'Подробности — в подразделе «Доступ».'));
  // Реквизиты для оферты/политики/подвала сайта
  const lg = st.legal || { missing: [], fields: {} };
  const lgMissing = (lg.missing || []).map((k) => (lg.fields || {})[k] || k);
  rows.push(checkRowHtml(lgMissing.length ? 'bad' : 'ok',
    lgMissing.length ? 'Не заполнены реквизиты для оферты и сайта' : 'Реквизиты платформы заполнены',
    lgMissing.length
      ? `Без них нельзя принимать оплату (модерация платёжного сервиса): в оферте и политике сейчас «[указать]». Не хватает: ${esc(lgMissing.join(', '))}.`
      : 'Подставляются в оферту, политику конфиденциальности и подвал сайта.',
    '<button type="button" class="btn btn-ghost" id="f-sec-legal-edit" style="width:auto">Реквизиты</button>'));
  rows.push('<div id="sec-legal-form" style="display:none"></div>');

  const g = st.gateway || {};
  rows.push(checkRowHtml('ok', 'Сервер платформы работает',
    `Без перезапуска: ${Math.floor((g.uptimeSec || 0) / 3600)} ч · Node ${esc(g.node || '—')} · сборки APK из ветки <code>${esc(st.githubRef || '—')}</code>.`));

  box.innerHTML = rows.join('');

  if ($('f-sec-legal-edit')) $('f-sec-legal-edit').onclick = async () => {
    const form = $('sec-legal-form');
    if (form.style.display !== 'none') { form.style.display = 'none'; return; }
    legalCache = null;
    const l = await loadPlatformLegal();
    const fields = lg.fields || {};
    form.innerHTML = `<div class="card">
      ${Object.entries(fields).map(([k, label]) => k === 'taxRegime' ? `
        <label class="field"><span>${esc(label)}</span>
          <select class="f-legal-input" data-key="taxRegime">
            <option value="" ${l.taxRegime !== 'npd' ? 'selected' : ''}>УСН / ОСН — кассовый чек по 54-ФЗ</option>
            <option value="npd" ${l.taxRegime === 'npd' ? 'selected' : ''}>Самозанятый (НПД) — чек из «Мой налог»</option>
          </select>
        </label>` : `
        <label class="field"><span>${esc(label)}${(['fullName', 'ogrnip', 'inn', 'address', 'email']).includes(k) ? ' *' : ''}</span>
          <input class="f-legal-input" data-key="${esc(k)}" value="${esc(l[k] || '')}" autocomplete="off">
        </label>`).join('')}
      <p class="small muted">Для ИП — ФИО полностью и ОГРНИП (15 цифр), для организации — название и ОГРН (13 цифр). Сохранение попросит пароль.</p>
      <button type="button" class="btn btn-primary" id="f-sec-legal-save" style="width:auto">Сохранить реквизиты</button>
    </div>`;
    form.style.display = '';
    $('f-sec-legal-save').onclick = async () => {
      if (!(await reauthenticate('изменить реквизиты платформы'))) return;
      const payload = {};
      form.querySelectorAll('.f-legal-input').forEach((el) => { payload[el.dataset.key] = el.value.trim(); });
      try {
        await callSaasGateway('savePlatformLegal', payload, { forceRefresh: true });
        legalCache = null;
        toast('Реквизиты сохранены');
        loadSecurityPlatform();
      } catch (e) {
        toast(`Не сохранено: ${e?.message || e}`);
      }
    };
  };

  // «Проверить Робокассу»: сервер спрашивает Робокассу подписями (пароли не уходят).
  if ($('f-sec-rk-check')) {
    $('f-sec-rk-check').onclick = async () => {
      const btn = $('f-sec-rk-check');
      const out = $('f-sec-rk-out');
      btn.disabled = true; btn.textContent = 'Проверяю…';
      try {
        const r = (await callSaasGateway('robokassaCheck', {})).data;
        const icon = { ok: '✅', warn: '⚠️', bad: '⛔' };
        out.innerHTML = `<div style="margin-top:10px;padding:10px 12px;border:1px solid var(--border);border-radius:12px">
          <div style="font-weight:600;margin-bottom:6px">${r.ok ? '✅ Робокасса настроена правильно' : '⛔ Есть ошибки — оплата картой не пройдёт'}</div>
          ${r.checks.map((c) => `<div style="margin:6px 0">${icon[c.level] || '•'} <b>${esc(c.title)}</b><br><span class="muted">${esc(c.text)}</span></div>`).join('')}
          ${r.payUrl ? `<div style="margin-top:6px"><a href="${esc(r.payUrl)}" target="_blank" rel="noopener">Открыть страницу оплаты на 1 ₽</a> <span class="muted">— только посмотреть, не оплачивайте</span></div>` : ''}
        </div>`;
      } catch (e) {
        out.innerHTML = `<p class="small" style="color:var(--danger)">Проверка не удалась: ${esc(e?.message || String(e))}</p>`;
      }
      btn.disabled = false; btn.textContent = 'Проверить ещё раз';
    };
  }
  box.querySelectorAll('.f-sec-certs').forEach((el) => {
    el.onclick = async () => {
      el.disabled = true; el.textContent = 'Проверяю…';
      try { await callSaasGateway('runCertificateCheck', {}); } catch (e) { toast(`Проверка не удалась: ${e?.message || e}`); }
      loadSecurityPlatform();
    };
  });
  box.querySelectorAll('.f-sec-reprovision').forEach((el) => {
    el.onclick = async () => {
      if (!(await uiConfirm(`Выпустить сертификат для ${el.dataset.host} заново?`))) return;
      el.disabled = true;
      try {
        const r = await callSaasGateway('reprovisionDomain', { host: el.dataset.host });
        toast(r.data?.check?.error ? `Не помогло: ${r.data.check.error}` : 'Сертификат выпущен');
      } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
      loadSecurityPlatform();
    };
  });
  if ($('f-sec-backup-now')) {
    $('f-sec-backup-now').onclick = async () => {
      const btn = $('f-sec-backup-now');
      btn.disabled = true; btn.textContent = 'Делаю копию…';
      try {
        const r = (await callSaasGateway('runBackup', {})).data;
        toast(r.status === 'ok' ? `Копия готова: ${r.docs} документов` : 'Копия не сделана — см. причину выше');
      } catch (e) { toast(`Копия не удалась: ${e?.message || e}`); }
      loadSecurityPlatform();
    };
  }
  box.querySelectorAll('.f-sec-backup-dl').forEach((el) => {
    el.onclick = () => downloadBackup(el.dataset.name);
  });
  loadDataBackend();
}

/** Хранилище данных: перенос из Firestore на свой сервер и возврат. */
async function loadDataBackend() {
  const box = $('sec-data-backend');
  if (!box) return;
  let st;
  try {
    st = (await callSaasGateway('dataMigrateStatus', {})).data;
  } catch (e) {
    box.innerHTML = checkRowHtml('unknown', 'Хранилище данных: нет ответа сервера', esc(e?.message || String(e)));
    return;
  }
  const m = st.migration;
  const running = m && m.state === 'running';
  if (st.backend === 'local') {
    const purge = st.purge;
    box.innerHTML = checkRowHtml('ok', 'Данные на собственном сервере',
      `Документов: ${st.docs ?? '—'} · подключено устройств и страниц: ${st.sessions || 0}. Лимиты Firebase на данные больше не тратятся.`
        + (purge ? '' : '<br>Вернуть данные в Firestore можно кнопкой справа: сервер перезапустится и снова будет работать с Firestore (изменения, сделанные после переноса, в Firestore не попадут).'),
      purge ? '' : '<button type="button" class="btn btn-ghost" id="f-data-rollback" style="width:auto">Вернуть в Firestore</button>')
      + '<div id="sec-auth-backend"></div>'
      + firestorePurgeRowHtml(purge, st.purgeRunning, st.oldClients);
    loadAuthBackend();
    if ($('f-fs-purge')) $('f-fs-purge').onclick = startFirestorePurge;
    box.querySelectorAll('.f-sec-backup-dl').forEach((el) => { el.onclick = () => downloadBackup(el.dataset.name); });
    if (st.purgeRunning || (purge && purge.phase !== 'done' && !purge.error)) setTimeout(loadDataBackend, 4000);
  } else {
    const last = st.lastBackup;
    box.innerHTML = checkRowHtml(m && m.state === 'error' ? 'bad' : 'warn',
      running ? `Перенос данных идёт… ${m.docs || ''}` : m && m.state === 'error' ? 'Перенос данных не удался' : 'Данные в Cloud Firestore',
      (m && m.state === 'error' ? `${esc(m.error || '')}<br>` : '')
        + 'Перенос на собственный сервер: все документы копируются в базу на этом сервере, сервер перезапускается (около минуты), кассы, кабинет и приложение гостя переходят на него сами — перезапустите кассы, чтобы они подхватили его сразу.'
        + `<br>Источник: Firestore (читает всю базу один раз) или последняя резервная копия${last ? ` (${esc(last.name)})` : ' (копий пока нет)'} — если лимит чтений Firebase на сегодня исчерпан.`,
      running ? '' : `<button type="button" class="btn btn-primary" id="f-data-migrate" style="width:auto">Перенести из Firestore</button>`
        + (last ? ' <button type="button" class="btn btn-ghost" id="f-data-migrate-backup" style="width:auto">Из резервной копии</button>' : ''));
  }
  const start = async (source) => {
    if (!(await uiConfirm(source === 'backup'
      ? 'Перенести данные из последней резервной копии на собственный сервер? Изменения после этой копии не перенесутся.'
      : 'Перенести все данные из Firestore на собственный сервер?'))) return;
    if (!(await reauthenticate('Перенос данных'))) return;
    try {
      await callSaasGateway('dataMigrate', { source }, { forceRefresh: true });
      toast('Перенос начался — сервер перезапустится сам');
    } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
    pollDataBackend();
  };
  if ($('f-data-migrate')) $('f-data-migrate').onclick = () => start('firestore');
  if ($('f-data-migrate-backup')) $('f-data-migrate-backup').onclick = () => start('backup');
  if ($('f-data-rollback')) $('f-data-rollback').onclick = async () => {
    if (!(await uiConfirm('Вернуть данные в Firestore? Изменения, сделанные на своём сервере, в Firestore не попадут.'))) return;
    if (!(await reauthenticate('Возврат данных в Firestore'))) return;
    try {
      await callSaasGateway('dataMigrate', { action: 'rollback' }, { forceRefresh: true });
      toast('Сервер перезапускается с Firestore');
    } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
    pollDataBackend();
  };
  if (running) setTimeout(loadDataBackend, 3000);
}

/** Старая копия данных в Google (Cloud Firestore): удалить после переноса. */
function firestorePurgeRowHtml(p, running, oldClients = null) {
  if (!p) {
    const wait = oldClients ? ` <b>Сейчас ${oldClients} — на старой версии приложения</b> (входили по-старому за 14 дней): лучше подождать, пока обновятся, — самые старые версии читают данные прямо из Firestore.` : '';
    return checkRowHtml('warn', 'В Cloud Firestore (Google) осталась копия данных',
      'Копия на момент переноса: кассы и кабинет её больше не используют.' + wait + ' Удаление: сначала полная резервная копия на этот сервер в РФ и её проверка, затем удаление в Google — только того, что попало в копию. На бесплатном тарифе Firebase большая база удаляется за несколько дней, задание продолжается само. Вернуть данные в Firestore после этого будет нельзя.',
      '<button type="button" class="btn btn-ghost" id="f-fs-purge" style="width:auto">Удалить копию в Google</button>');
  }
  const copies = (p.backups || []).map((b) => `<a href="#" class="f-sec-backup-dl" data-name="${esc(b.name)}">${esc(b.name)}</a> (${b.docs})`).join(', ');
  if (p.phase === 'done') {
    return checkRowHtml('ok', 'Копия в Google удалена',
      `${p.finishedAt ? `${esc(new Date(p.finishedAt).toLocaleString('ru-RU'))} · ` : ''}удалено документов: ${p.deleted || 0}. Резервная копия на этом сервере: ${copies || '—'}.`);
  }
  const step = p.phase === 'backup' ? 'делаю резервную копию' : p.phase === 'delete' ? `удаляю: ${p.deleted || 0} из ${p.backupDocs || '?'}` : 'проверяю, что в Google ничего не осталось';
  return checkRowHtml(p.error ? 'warn' : 'unknown', `Удаление копии в Google: ${step}${running ? '…' : ''}`,
    (p.error ? `${esc(p.error)}<br>` : '') + (copies ? `Резервная копия: ${copies}.` : ''),
    p.error && !running ? '<button type="button" class="btn btn-ghost" id="f-fs-purge" style="width:auto">Продолжить</button>' : '');
}

async function startFirestorePurge() {
  // Подтверждение — кнопкой и паролем панели: ввод слова в окне браузера
  // на телефоне легко сбить (автозамена, отмена окна).
  if (!(await uiConfirm('Удалить копию данных в Cloud Firestore (Google)?\n\nСначала будет сделана и проверена полная резервная копия на этом сервере. Вернуть данные в Firestore потом будет нельзя.'))) return;
  if (!(await reauthenticate('Удаление копии в Google'))) return;
  try {
    await callSaasGateway('dataMigrate', { action: 'purgeFirestore', confirm: 'УДАЛИТЬ' }, { forceRefresh: true });
    toast('Начато: резервная копия, затем удаление');
  } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
  loadDataBackend();
}

/** Вход: Firebase Authentication или свой вход платформы (сервер в РФ). */
async function loadAuthBackend() {
  const box = $('sec-auth-backend');
  if (!box) return;
  let st;
  try {
    st = (await callSaasGateway('authBackend', { action: 'status' })).data;
  } catch (e) {
    box.innerHTML = checkRowHtml('unknown', 'Вход: нет ответа сервера', esc(e?.message || String(e)));
    return;
  }
  const s = st.stats || {};
  if (st.backend !== 'own') {
    box.innerHTML = checkRowHtml('warn', 'Вход — через Firebase Authentication (Google)',
      'Свой вход: почта и пароли владельцев, входы устройств и гостей — на этом сервере в РФ. Пользователи переносятся с теми же учётными записями, пароль — при первом входе; кассы и приложения переходят сами (касса — в версии с поддержкой своего входа). Нужна почта платформы (SMTP): письма подтверждения и сброса пароля отправляет этот сервер.'
        + (st.mail ? '' : '<br><b>Почта платформы не настроена</b> — задайте SMTP_HOST, SMTP_USER, SMTP_PASS в /etc/saas-gateway.env и перезапустите сервис.'),
      `<button type="button" class="btn btn-primary" id="f-auth-own" style="width:auto"${st.mail ? '' : ' disabled'}>Включить свой вход</button>`);
  } else {
    box.innerHTML = checkRowHtml('ok', 'Вход — на собственном сервере',
      `Учётных записей: ${s.users ?? '—'} · уже входили сюда: ${s.signedInHere ?? '—'} · удалены из Firebase: ${s.firebaseDeleted ?? 0}`
        + ` · на старой версии (входили через Firebase за 14 дней): ${s.firebaseRecent ?? 0}. `
        + 'Раз в сутки сервер сам удаляет из Firebase тех, кто уже перешёл и 14 дней не входил по-старому; кассы и приложения на старой версии остаются там, пока не обновятся (обновления приходят сами).',
      '<button type="button" class="btn btn-ghost" id="f-auth-purge" style="width:auto">Удалить вошедших из Firebase</button>'
        + ' <button type="button" class="btn btn-ghost" id="f-auth-purge-all" style="width:auto">Удалить всех из Firebase</button>'
        );
  }
  const act = async (action, label, extra = {}) => {
    if (!(await reauthenticate(label))) return;
    try {
      const r = (await callSaasGateway('authBackend', { action, ...extra }, { forceRefresh: true })).data;
      toast(action === 'enable' ? `Свой вход включён: перенесено ${r.imported?.imported ?? 0} из ${r.imported?.total ?? 0}`
        : action === 'purgeFirebase' ? (r.kept ? `Удалено из Firebase: ${r.deleted}, оставлено до обновления: ${r.kept}` : `Удалено из Firebase: ${r.deleted}. В Firebase Authentication никого не осталось`) : 'Готово');
    } catch (e) { toast(`Не удалось: ${e?.message || e}`); }
    loadAuthBackend();
  };
  if ($('f-auth-own')) $('f-auth-own').onclick = async () => {
    if ((await uiConfirm('Включить свой вход платформы? Пользователи Firebase перенесутся с теми же учётными записями.'))) act('enable', 'Включение своего входа');
  };
  if ($('f-auth-purge')) $('f-auth-purge').onclick = async () => {
    if ((await uiConfirm('Удалить из Firebase Authentication тех, кто уже входил через свой вход? Вернуться на вход Firebase после этого будет нельзя.'))) act('purgeFirebase', 'Удаление пользователей из Firebase');
  };
  if ($('f-auth-purge-all')) $('f-auth-purge-all').onclick = async () => {
    if ((await uiConfirm('Удалить из Firebase Authentication всех пользователей?\n\n'
      + 'Кто ещё ни разу не входил через свой вход, один раз задаст пароль по ссылке «Забыли пароль» — аккаунт и данные те же. '
      + 'Кассы и приложения на старой версии войдут заново после обновления. Вернуться на вход Firebase будет нельзя.'))) {
      act('purgeFirebase', 'Удаление всех пользователей из Firebase', { includePending: true });
    }
  };
}

/** После переноса сервер перезапускается — ждём его и перезагружаем панель. */
function pollDataBackend() {
  let tries = 0;
  const tick = async () => {
    tries++;
    try {
      const st = (await callSaasGateway('dataMigrateStatus', {})).data;
      if (st.migration && st.migration.state === 'running') { loadDataBackend(); setTimeout(tick, 3000); return; }
      if (st.migration && st.migration.state === 'error') { loadDataBackend(); return; }
      if (tries > 2) { location.reload(); return; }
    } catch (_) { /* сервер перезапускается */ }
    if (tries < 60) setTimeout(tick, 3000);
  };
  setTimeout(tick, 3000);
}

/** Скачивание копии базы — только после ввода пароля (на сервере
 *  requireRecentAuth), событие пишется в журнал безопасности. */
async function downloadBackup(name) {
  if (!(await reauthenticate(`скачать резервную копию ${name}`))) return;
  try {
    const idToken = await state.auth.currentUser.getIdToken(true);
    const res = await netFetch(`${SAAS_GATEWAY_URL}/downloadBackup`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${idToken}` },
      body: JSON.stringify({ name }),
    });
    if (!res.ok) {
      const json = await res.json().catch(() => null);
      throw new Error(json?.error || `Сервис ответил ошибкой (${res.status})`);
    }
    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url; a.download = name;
    document.body.appendChild(a); a.click(); a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 5000);
  } catch (e) {
    toast(`Не удалось скачать: ${e?.message || e}`);
  }
}

/** Бэкап заведения или сети одним .json: все данные (меню, залы, чеки,
 *  гости, сотрудники, склад, настройки) в формате ночной копии базы —
 *  восстанавливается saas-gateway/restore-backup.js. Своё скачивает
 *  владелец; чужое — супер-админ, после ввода пароля. [unlimited] — из
 *  панели платформы, без предела числа документов. */
async function exportVenueBackup({ tenantId, chainId, fileKey, label, asAdmin = false, unlimited = false }) {
  if (asAdmin && !(await reauthenticate(`скачать бэкап «${label}»`))) return;
  toast('Собираем бэкап — это может занять до минуты…');
  try {
    const idToken = await state.auth.currentUser.getIdToken(asAdmin);
    const res = await netFetch(`${SAAS_GATEWAY_URL}/exportBackup`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${idToken}` },
      body: JSON.stringify({ ...(chainId ? { chainId } : { tenantId }), ...(unlimited ? { unlimited: true } : {}) }),
    });
    if (!res.ok) {
      const json = await res.json().catch(() => null);
      throw new Error(json?.error || `Сервис ответил ошибкой (${res.status})`);
    }
    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const key = slugify(fileKey) || (chainId || tenantId);
    a.href = url;
    a.download = `zalpos-backup-${chainId ? 'set-' : ''}${key}-${new Date().toISOString().slice(0, 10)}.json`;
    document.body.appendChild(a); a.click(); a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 5000);
    toast('Бэкап скачан');
  } catch (e) {
    toast(`Не удалось скачать бэкап: ${e?.message || e}`);
  }
}

/** Поля тарифа по-человечески — для записей «Изменён тариф» в журнале. */
const PLAN_FIELD_LABELS = {
  name: 'название', priceRub: 'цена в месяц', priceRubSemiannual: 'цена за 6 мес',
  priceRubYearly: 'цена за год', priceRubAdditional: 'доп. точка в месяц',
  priceRubAdditionalSemiannual: 'доп. точка за 6 мес', priceRubAdditionalYearly: 'доп. точка за год',
  maxEmployees: 'сотрудников', maxDevices: 'устройств', maxCouriers: 'курьеров', maxTables: 'столов', maxStorageMb: 'хранилище, МБ',
  trialDays: 'дней пробного периода', isChainPlan: 'тариф сети', customAdditionalPrice: 'своя цена доп. точки',
  aiEnabled: 'ИИ', customBranding: 'свой брендинг', customDomain: 'свой домен',
};

/** Подписи событий журнала безопасности (securityLog, см.
 *  writeSecurityEvent в saas-gateway) и одна строка подробностей. */
const SECURITY_EVENT_LABELS = {
  superAdminGranted: 'Назначен супер-админ',
  superAdminRevoked: 'Снят супер-админ',
  adminSessionsRevoked: 'Завершены все сеансы',
  tenantSuspended: 'Заведение заблокировано',
  tenantEnabled: 'Заведение разблокировано',
  planChangedBySuperAdmin: 'Заведению сменён тариф',
  bonusPeriodGranted: 'Выданы бонусные дни',
  demoTenantDeletedBySuperAdmin: 'Удалено демо-заведение',
  subscriptionOverridden: 'Подписка изменена вручную',
  planCreated: 'Создан тариф',
  planUpdated: 'Изменён тариф',
  planDeleted: 'Удалён тариф',
  backupCreated: 'Сделана резервная копия',
  backupDownloaded: 'Скачана резервная копия базы',
  tenantBackupExported: 'Скачан бэкап заведения',
  chainBackupExported: 'Скачан бэкап сети',
  platformLegalUpdated: 'Изменены реквизиты платформы',
  domainReprovisioned: 'Сертификат поддомена выпущен заново',
  ipBlocked: 'Заблокирован IP',
  ipUnblocked: 'Снята блокировка IP',
  emailDomainBlocked: 'Заблокирован домен почты',
  emailDomainUnblocked: 'Снята блокировка домена почты',
  deviceDisabled: 'Отключено кассовое устройство',
  deviceEnabled: 'Включено кассовое устройство',
  dataRequestCreated: 'Заведён запрос о персональных данных',
  dataRequestDone: 'Запрос о персональных данных выполнен',
  dataRequestRejected: 'Запрос о персональных данных отклонён',
  guestLookup: 'Поиск гостя по телефону',
  piiMigration: 'Хранение персональных данных в РФ',
  guestAnonymized: 'Гость обезличен',
  guestSelfDeleted: 'Гость удалил свои данные',
};
function securityEventDetails(e) {
  const m = e.metadata || {};
  const tenant = m.tenantName ? `«${m.tenantName}»${m.tenantSlug ? ` (${m.tenantSlug})` : ''}` : '';
  const subLine = (x) => (x ? `${SUB_STATUS_LABELS[x.status] || x.status || '—'}${x.currentPeriodEnd ? `, оплачено до ${x.currentPeriodEnd}` : ''}${x.trialEndsAt ? `, пробный период до ${x.trialEndsAt}` : ''}` : '—');
  switch (e.action) {
    case 'superAdminGranted':
    case 'superAdminRevoked':
      return e.targetEmail || e.targetUid || '';
    case 'adminSessionsRevoked':
      return `${e.targetEmail || e.targetUid || ''}${m.reason === 'not-me' ? ' · «Это был не я»' : ''}`;
    case 'tenantSuspended':
      return `${tenant}${m.reason ? ` · причина: ${m.reason}` : ''}`;
    case 'planChangedBySuperAdmin':
      return `${tenant} · ${m.fromPlanId || '—'} → ${m.planId || '—'}`;
    case 'bonusPeriodGranted':
      return `${tenant} · +${m.days} ${pluralDays(Number(m.days) || 0)}${m.chainId ? ' (вся сеть)' : ''}`;
    case 'subscriptionOverridden':
      return `${tenant} · ${subLine(m.from)} → ${subLine(m.to)}`;
    case 'planCreated':
      return `${m.planName || m.planId || ''} (${m.planId || ''})`;
    case 'planUpdated': {
      const val = (v) => (v === true ? 'да' : v === false ? 'нет' : v ?? '—');
      const ch = Object.entries(m.changes || {}).map(([k, [a, b]]) => `${PLAN_FIELD_LABELS[k] || k}: ${val(a)} → ${val(b)}`);
      return `${m.planName || m.planId || ''}${ch.length ? ` · ${ch.slice(0, 6).join(', ')}${ch.length > 6 ? '…' : ''}` : ''}`;
    }
    case 'planDeleted':
      return `${m.planName || m.planId || ''}${m.wasInUse ? ' · был назначен заведениям' : ''}`;
    case 'backupCreated':
      return m.status === 'ok' ? `${m.file || ''} · ${m.docs ?? '—'} документов` : 'не сделана (база больше лимита)';
    case 'backupDownloaded':
      return m.file || '';
    case 'tenantBackupExported':
    case 'chainBackupExported':
      return `${m.name || ''} · ${m.docs ?? '—'} документов${m.bySuperAdmin ? ' · супер-админ' : ''}`;
    case 'domainReprovisioned':
      return m.host || '';
    case 'ipBlocked':
    case 'emailDomainBlocked':
      return `${m.value || ''}${m.reason ? ` · ${m.reason}` : ''}`;
    case 'ipUnblocked':
    case 'emailDomainUnblocked':
      return m.value || '';
    case 'dataRequestCreated':
    case 'dataRequestDone':
    case 'dataRequestRejected':
      return `${DATA_REQUEST_KIND_LABELS[m.kind] || m.kind || ''} · ${m.contact || ''}`;
    case 'guestLookup':
      return `${m.phone || ''} · найдено: ${m.found ?? 0}`;
    case 'piiMigration':
      return [tenant || e.tenantId || '',
        ({ copy: 'перенос в РФ', switch: 'переключение', scrub: m.dryRun ? 'пробная очистка' : 'очистка Firestore', rollback: 'откат' })[m.step] || m.step || '',
        m.force ? 'принудительно' : ''].filter(Boolean).join(' · ');
    case 'guestAnonymized':
      return `${m.phone || ''}${m.guestName ? ` · ${m.guestName}` : ''} · «${m.rootName || m.rootId || ''}»`;
    case 'guestSelfDeleted':
      return `«${m.rootName || m.rootId || ''}» · очищено записей: ${m.scrubbedRecords ?? 0}`;
    case 'deviceDisabled':
    case 'deviceEnabled':
      return `${tenant}${m.deviceName ? ` · ${m.deviceName}` : ''}${m.reason ? ` · ${m.reason}` : ''}`;
    default:
      return tenant;
  }
}

/** «Журнал»: входы в панель (adminLogins) и опасные действия
 *  (securityLog). Оба пишет только saas-gateway, читает только супер-админ. */
function watchSecurityJournal() {
  const loginsBox = $('sec-logins');
  const eventsBox = $('sec-events');
  let myAuthTime = null;
  state.auth.currentUser?.getIdTokenResult().then((t) => {
    myAuthTime = Math.floor(new Date(t.authTime).getTime() / 1000);
  }).catch(() => {});

  sub(onSnapshot(query(collection(state.db, 'adminLogins'), orderBy('firstSeenAt', 'desc'), limit(30)), (snap) => {
    const rows = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    loginsBox.innerHTML = rows.length ? rows.map((l) => {
      const mine = l.uid === state.uid;
      const current = mine && myAuthTime && l.authTime && Math.floor(l.authTime.toMillis() / 1000) === myAuthTime;
      const ips = (l.ips || [l.ip]).filter(Boolean);
      return `
        <div class="card sec-row${ips.length > 1 ? ' sec-warn' : ''}">
          <div class="grow" style="min-width:0">
            <div class="ellipsis" style="font-weight:600">${esc(l.email || l.uid)}${current ? ' <span class="muted small">(этот сеанс)</span>' : ''}</div>
            <div class="small muted">${fmtDateTime(l.firstSeenAt)} · ${esc(describeUserAgent(l.userAgent))} · ${l.signInProvider === 'password' ? 'по паролю' : l.signInProvider === 'emailLink' ? 'по ссылке из письма' : esc(l.signInProvider || '—')}</div>
            <div class="small muted">IP: ${esc(ips.join(', ') || '—')}${ips.length > 1 ? ' — IP менялся в течение сеанса' : ''} · активность до ${fmtDateTime(l.lastSeenAt)}</div>
          </div>
          ${current ? '' : `<button type="button" class="btn btn-ghost f-sec-not-me" data-uid="${esc(l.uid)}" data-label="${esc(l.email || l.uid)}" style="width:auto;flex:none">
            ${mine ? 'Это был не я' : 'Завершить сеансы'}</button>`}
        </div>`;
    }).join('') : '<p class="small muted">Входов пока не записано.</p>';
    loginsBox.querySelectorAll('.f-sec-not-me').forEach((el) => {
      el.onclick = () => revokeAdminSessions(el.dataset.uid, el.dataset.label, el.dataset.uid === state.uid ? 'not-me' : null);
    });
  }, () => { loginsBox.innerHTML = '<p class="small muted">Журнал входов недоступен.</p>'; }));

  sub(onSnapshot(query(collection(state.db, 'securityLog'), orderBy('createdAt', 'desc'), limit(50)), (snap) => {
    const rows = snap.docs.map((d) => ({ id: d.id, ...d.data() }));
    eventsBox.innerHTML = rows.length ? rows.map((e) => `
      <div class="card">
        <div class="row" style="justify-content:space-between;gap:10px;align-items:flex-start">
          <div class="grow" style="min-width:0">
            <div style="font-weight:600">${esc(SECURITY_EVENT_LABELS[e.action] || e.action)}</div>
            <div class="small">${esc(securityEventDetails(e))}</div>
            <div class="small muted">${esc(e.actorEmail || e.actorId || 'система')} · IP ${esc(e.ip || '—')}</div>
          </div>
          <div class="small muted" style="flex:none">${fmtDateTime(e.createdAt)}</div>
        </div>
      </div>`).join('') : '<p class="small muted">Опасных действий пока не было.</p>';
  }, () => { eventsBox.innerHTML = '<p class="small muted">Журнал недоступен.</p>'; }));
}

// «Доступ»: супер-админы, их последний вход и «Выйти на всех устройствах».
function watchSecurityAccess() {
  const list = $('sec-access-list');
  const warnings = $('sec-access-warnings');
  sub(onSnapshot(collection(state.db, 'superAdmins'), (snap) => {
    const admins = snap.docs.map((d) => ({ id: d.id, ...d.data() }))
      .sort((a, b) => (a.id === state.uid ? -1 : b.id === state.uid ? 1 : String(a.email || '').localeCompare(String(b.email || ''))));
    const warn = [];
    if (admins.length === 1) {
      warn.push('Супер-админ один. Если он потеряет доступ к почте или паролю, восстановить панель будет некому — назначьте второго доверенного человека.');
    }
    if (admins.length > 5) {
      warn.push(`Супер-админов ${admins.length}. У каждого полный доступ ко всем заведениям и деньгам платформы — снимите тех, кому он больше не нужен.`);
    }
    warnings.innerHTML = warn.map((w) => `<div class="card sec-warn"><div class="small">⚠️ ${esc(w)}</div></div>`).join('');

    list.innerHTML = admins.map((a) => {
      const label = a.email || `без email · ${a.id.slice(-6).toUpperCase()}`;
      const self = a.id === state.uid;
      return `
        <div class="card sec-row">
          <div class="grow" style="min-width:0">
            <div class="ellipsis" style="font-weight:600">${esc(label)}${self ? ' <span class="muted small">(вы)</span>' : ''}</div>
            <div class="small muted">Назначен: ${a.grantedAt ? fmtDate(a.grantedAt) : esc(a.since || '—')}${a.grantedByEmail ? ` · ${esc(a.grantedByEmail)}` : ''}</div>
            <div class="small muted">Последний вход в панель: ${a.lastLoginAt
              ? `${fmtDateTime(a.lastLoginAt)} · ${esc(a.lastLoginIp || '—')} · ${esc(describeUserAgent(a.lastLoginUserAgent))}`
              : 'не записан'}</div>
            ${typeof a.sessionsValidAfter === 'number' ? `<div class="small muted">Сеансы завершались: ${fmtEpochSec(a.sessionsValidAfter)}</div>` : ''}
          </div>
          <button type="button" class="btn btn-ghost f-sec-revoke-sessions" data-uid="${esc(a.id)}" data-label="${esc(label)}" style="width:auto;flex:none">
            ${self ? 'Выйти на всех устройствах' : 'Завершить сеансы'}
          </button>
        </div>`;
    }).join('') || '<p class="small muted">Список пуст.</p>';

    list.querySelectorAll('.f-sec-revoke-sessions').forEach((el) => {
      el.onclick = () => revokeAdminSessions(el.dataset.uid, el.dataset.label);
    });
  }, () => {
    list.innerHTML = '<p class="small muted">Список недоступен.</p>';
  }));
}

// ---------- ПОДПИСКА И СБОРКА APK ----------

// Возвращает true/false: на онбординге нет f-checkout-error, и вызывающий
// сам говорит, что оплата не открылась. С chainId платит сеть — цену за
// число точек считает сервер.
async function startCheckout(tenantId, planId, billingPeriod, chainId, autoRenew = false) {
  const errEl = $('f-checkout-error');
  if (errEl) errEl.textContent = '';
  try {
    const res = await callSaasGateway('createCheckoutSession', {
      tenantId, chainId, planId,
      billingPeriod: billingPeriod === 'yearly' ? 'yearly' : billingPeriod === 'semiannual' ? 'semiannual' : 'monthly',
      // Согласие на автосписания — только галочкой владельца (по умолчанию снята).
      autoRenew,
      // Просто «куда вернуться»: статус обновит уведомление об оплате, оно
      // может прийти и позже возврата.
      returnUrl: `${location.origin}${location.pathname}#/`,
    });
    if (res.data?.confirmationUrl) {
      location.href = res.data.confirmationUrl;
      return true;
    }
    throw new Error('Платёжный сервис не вернул ссылку на оплату');
  } catch (e) {
    if (errEl) errEl.textContent = `Не удалось начать оплату: ${e?.message || e}`;
    return false;
  }
}

const BANK_INVOICE_STATUS_LABELS = { pending: 'ожидает оплаты', paid: 'оплачен', cancelled: 'отменён' };

/** Счёт на оплату для ИП или организации (оплата переводом): чек с ИНН
 *  плательщика формирует владелец платформы в «Мой налог» — Робокасса для
 *  самозанятых принимает только карты физических лиц и чек без ИНН. */
async function startBankInvoice(tenantId, planId, billingPeriod, chainId, payer, btn) {
  const errEl = $('f-checkout-error');
  if (errEl) errEl.textContent = '';
  if (btn) btn.disabled = true;
  try {
    const res = await callSaasGateway('createBankInvoice', {
      tenantId, chainId, planId,
      billingPeriod: billingPeriod === 'yearly' ? 'yearly' : billingPeriod === 'semiannual' ? 'semiannual' : 'monthly',
      payer,
    });
    if (!res.data?.id) throw new Error('сервер не вернул номер счёта');
    location.hash = `#/invoice/${res.data.id}`;
  } catch (e) {
    if (errEl) errEl.textContent = `Не удалось выставить счёт: ${e?.message || e}`;
    if (btn) btn.disabled = false;
  }
}

/** Счёт на оплату — печатная форма (кнопка «Печать / сохранить в PDF»). */
async function screenBankInvoice(id) {
  const el = screenEl();
  el.innerHTML = '<div class="spinner"></div>';
  let inv;
  let l;
  try {
    const [snap, legal] = await Promise.all([getDoc(doc(state.db, 'bankInvoices', id)), loadPlatformLegal()]);
    if (!snap.exists()) throw new Error('счёт не найден');
    inv = snap.data();
    l = legal || {};
  } catch (e) {
    el.innerHTML = `<p class="small" style="color:var(--danger)">Не удалось открыть счёт: ${esc(e?.message || e)}</p><p class="small"><a href="#/">← В личный кабинет</a></p>`;
    return;
  }
  const party = legalParty(l);
  const created = inv.createdAt?.toDate ? inv.createdAt.toDate() : new Date();
  const longDate = created.toLocaleDateString('ru-RU', { day: 'numeric', month: 'long', year: 'numeric' });
  const sum = Number(inv.amount || 0).toLocaleString('ru-RU', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const payer = inv.payer || {};
  const v = (x) => esc(x || '—');
  const npd = l.taxRegime === 'npd';
  const missing = !l.fullName || !l.bankAccount || !l.bik;
  el.innerHTML = `
    <div class="no-print row" style="gap:8px;margin-bottom:14px;flex-wrap:wrap">
      <a class="btn btn-ghost" href="#/" style="width:auto">← В личный кабинет</a>
      <button class="btn btn-primary" id="f-invoice-print" style="width:auto" ${inv.status === 'cancelled' ? 'disabled' : ''}>Печать / сохранить в PDF</button>
    </div>
    ${inv.status === 'cancelled' ? '<p class="small no-print" style="color:var(--danger)">Счёт отменён — не оплачивайте его.</p>' : ''}
    ${inv.status === 'paid' ? `<p class="small no-print" style="color:var(--success)">Счёт оплачен, подписка продлена. <a href="#/act/${esc(id)}">Акт для бухгалтерии →</a></p>` : ''}
    ${missing ? '<p class="small no-print" style="color:var(--danger)">Реквизиты получателя ещё не заполнены — напишите в поддержку, прежде чем платить.</p>' : ''}
    <div class="invoice-doc">
      <h1>Счёт на оплату № ${esc(String(inv.number))} от ${esc(longDate)}</h1>
      <table>
        <tr><td>Получатель</td><td>${esc(party.full || '—')}${npd ? ', плательщик налога на профессиональный доход' : ''}<br>ИНН ${v(l.inn)}, ${party.isOrg ? 'ОГРН' : 'ОГРНИП'} ${v(l.ogrnip)}</td></tr>
        <tr><td>Банк получателя</td><td>${v(l.bankName)}<br>БИК ${v(l.bik)}, корр. счёт ${v(l.corrAccount)}</td></tr>
        <tr><td>Расчётный счёт</td><td>${v(l.bankAccount)}</td></tr>
        <tr><td>Плательщик</td><td>${v(payer.name)}<br>ИНН ${v(payer.inn)}${payer.kpp ? `, КПП ${esc(payer.kpp)}` : ''}</td></tr>
      </table>
      <table>
        <thead><tr><th>№</th><th>Наименование</th><th>Кол-во</th><th>Цена, ₽</th><th>Сумма, ₽</th></tr></thead>
        <tbody><tr><td>1</td><td>${esc(inv.title || '')}</td><td>1</td><td>${sum}</td><td>${sum}</td></tr></tbody>
      </table>
      <p class="invoice-total">Итого к оплате: ${sum} ₽. Без НДС${npd ? ' — получатель применяет налог на профессиональный доход и не является плательщиком НДС (ч. 8 ст. 2 Федерального закона № 422-ФЗ)' : ''}.</p>
      <p>Основание: публичная оферта — лицензионный договор на предоставление права использования программного комплекса ZalPOS (${esc(LEGAL_EDITION.replace(/^Редакция/, 'редакция'))}), https://zalpos.ru/#/legal/offer. Оплата счёта — акцепт оферты (п. 3 ст. 438 ГК РФ), отдельный договор не требуется.</p>
      <p>Назначение платежа: <b>Оплата по счёту № ${esc(String(inv.number))} от ${esc(created.toLocaleDateString('ru-RU'))} за право использования ZalPOS. Без НДС.</b></p>
      <p class="invoice-note">Оплата по счёту означает согласие с публичной офертой https://zalpos.ru/#/legal/offer.
      Подписка продлевается после поступления денег на расчётный счёт получателя.
      ${npd ? `Чек с ИНН плательщика формируется в приложении «Мой налог» и направляется на email ${esc(inv.email || 'владельца кабинета')}; он же доступен в личном кабинете.` : 'После поступления оплаты в личном кабинете формируется акт о предоставлении права использования.'}
      Счёт действителен 10 банковских дней.</p>
    </div>
  `;
  $('f-invoice-print').onclick = () => window.print();
}

/** Акт о предоставлении права использования — по оплаченному счёту.
 *  Безнал между ИП и организациями идёт без кассового чека (п. 9 ст. 2
 *  54-ФЗ), и бухгалтерии заказчика нужен первичный документ (ст. 9 402-ФЗ). */
async function screenBankAct(id) {
  const el = screenEl();
  el.innerHTML = '<div class="spinner"></div>';
  let inv;
  let l;
  try {
    const [snap, legal] = await Promise.all([getDoc(doc(state.db, 'bankInvoices', id)), loadPlatformLegal()]);
    if (!snap.exists()) throw new Error('счёт не найден');
    inv = snap.data();
    l = legal || {};
  } catch (e) {
    el.innerHTML = `<p class="small" style="color:var(--danger)">Не удалось открыть акт: ${esc(e?.message || e)}</p><p class="small"><a href="#/">← В личный кабинет</a></p>`;
    return;
  }
  if (inv.status !== 'paid') {
    el.innerHTML = '<p class="small">Акт появится, когда оплата по счёту поступит на расчётный счёт.</p><p class="small"><a href="#/">← В личный кабинет</a></p>';
    return;
  }
  const party = legalParty(l);
  const toDate = (x) => (x?.toDate ? x.toDate() : null);
  const actDate = toDate(inv.paidAt) || new Date();
  const invDate = toDate(inv.createdAt) || actDate;
  const sum = Number(inv.amount || 0).toLocaleString('ru-RU', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  const payer = inv.payer || {};
  const v = (x) => esc(x || '—');
  const npd = l.taxRegime === 'npd';
  const signer = party.isOrg ? '' : party.short;
  el.innerHTML = `
    <div class="no-print row" style="gap:8px;margin-bottom:14px;flex-wrap:wrap">
      <a class="btn btn-ghost" href="#/" style="width:auto">← В личный кабинет</a>
      <button class="btn btn-primary" id="f-act-print" style="width:auto">Печать / сохранить в PDF</button>
    </div>
    <div class="invoice-doc">
      <h1>Акт № ${esc(String(inv.number))} от ${esc(actDate.toLocaleDateString('ru-RU', { day: 'numeric', month: 'long', year: 'numeric' }))}</h1>
      <p style="margin-top:-6px">о предоставлении права использования программного комплекса ZalPOS</p>
      <table>
        <tr><td>Исполнитель (лицензиар)</td><td>${esc(party.full || '—')}${npd ? ', плательщик налога на профессиональный доход' : ''}<br>ИНН ${v(l.inn)}, ${party.isOrg ? 'ОГРН' : 'ОГРНИП'} ${v(l.ogrnip)}<br>${v(l.address)}</td></tr>
        <tr><td>Заказчик (лицензиат)</td><td>${v(payer.name)}<br>ИНН ${v(payer.inn)}${payer.kpp ? `, КПП ${esc(payer.kpp)}` : ''}</td></tr>
        <tr><td>Основание</td><td>Публичная оферта — лицензионный договор, https://zalpos.ru/#/legal/offer; счёт № ${esc(String(inv.number))} от ${esc(invDate.toLocaleDateString('ru-RU'))}</td></tr>
      </table>
      <table>
        <thead><tr><th>№</th><th>Наименование</th><th>Кол-во</th><th>Цена, ₽</th><th>Сумма, ₽</th></tr></thead>
        <tbody><tr><td>1</td><td>${esc(inv.title || '')}. Простая (неисключительная) лицензия, удалённый доступ через интернет, на срок оплаченного периода с ${esc(actDate.toLocaleDateString('ru-RU'))}</td><td>1</td><td>${sum}</td><td>${sum}</td></tr></tbody>
      </table>
      <p class="invoice-total">Итого: ${sum} ₽. Без НДС${npd ? ' — исполнитель применяет налог на профессиональный доход (ч. 8 ст. 2 Федерального закона № 422-ФЗ)' : ''}.</p>
      <p>Право использования предоставлено в полном объёме: доступ к программному комплексу открыт в личном кабинете ${esc(actDate.toLocaleDateString('ru-RU'))}. Заказчик претензий по объёму и срокам не имеет.</p>
      <table class="act-sign">
        <tr><td>Исполнитель<br><br>_____________________ ${esc(signer)}</td><td>Заказчик<br><br>_____________________ ${v(payer.name)}</td></tr>
      </table>
      <p class="invoice-note">Акт сформирован в личном кабинете ZalPOS. По оферте он считается принятым, если в течение 5 рабочих дней не поступили мотивированные возражения.${npd ? ' Документ об оплате — чек из «Мой налог» с ИНН заказчика (он в личном кабинете у счёта).' : ''}</p>
    </div>
  `;
  $('f-act-print').onclick = () => window.print();
}

// Дата из миллисекунд (ответы сервера) — как fmtDate.
function fmtDayMs(ms) {
  const d = new Date(Number(ms) || 0);
  return Number(ms) ? `${pad(d.getDate())}.${pad(d.getMonth() + 1)}.${d.getFullYear()}` : '—';
}

/** Каким станет срок после смены тарифа (сервер: planSwitchQuote). */
async function planSwitchPreview(tenantId, planId) {
  try {
    return (await callSaasGateway('planSwitchQuote', { tenantId, planId })).data;
  } catch (e) {
    toast(`Не удалось посчитать срок: ${e?.message || e}`);
    return null;
  }
}

/** «Оплачено до A → станет до B»: дороже — дней меньше, дешевле — больше. */
function planSwitchText(q) {
  if (q.status === 'trial') return `Пробный период продолжится до ${fmtDayMs(q.endAt)}, платить сейчас не нужно.`;
  if (q.status !== 'active' || !q.newEndAt) return 'Подписка сейчас не действует — после перехода оплатите тариф.';
  const daysLeft = (ms) => Math.max(0, Math.round((ms - Date.now()) / 86400000));
  if (Math.abs(q.newEndAt - q.endAt) < 86400000) return `Оплаченный срок не меняется: до ${fmtDayMs(q.newEndAt)}. Доплачивать ничего не нужно.`;
  return `Оплаченные дни пересчитаются по цене нового тарифа: сейчас оплачено до ${fmtDayMs(q.endAt)} (${daysLeft(q.endAt)} дн.), `
    + `станет до ${fmtDayMs(q.newEndAt)} (${daysLeft(q.newEndAt)} дн.). Тариф ${q.nextMonthly > q.wasMonthly ? 'дороже — дней меньше' : 'дешевле — дней больше'}, `
    + 'доплачивать ничего не нужно.';
}

/** Предупреждение, если на новом тарифе меньше касс или курьеров. */
function planShrinkNote(plans, fromId, toId) {
  const a = planCaps((plans || []).find((p) => p.id === fromId));
  const b = planCaps((plans || []).find((p) => p.id === toId));
  const less = [];
  if (b.maxDevices && (!a.maxDevices || b.maxDevices < a.maxDevices)) less.push(`касс — до ${b.maxDevices}`);
  if (b.maxCouriers >= 0 && (a.maxCouriers < 0 || b.maxCouriers < a.maxCouriers)) less.push(`курьеров — до ${b.maxCouriers}`);
  return less.length ? `На этом тарифе ${less.join(', ')}: лишние устройства и курьеры перестанут работать, пока их не отключите или не вернёте тариф.` : '';
}

/** Код сети: свободен ли и какой свободный предложить (сервер: slugAvailable). */
async function pickFreeSlug(text, initial) {
  let value = slugify(initial || '');
  try {
    const r = (await callSaasGateway('slugAvailable', { slug: value.length >= 3 ? value : `${value}set` })).data;
    if (r.suggestion) value = r.suggestion;
  } catch (_) {}
  for (;;) {
    let slug = await uiPrompt(text, value);
    if (slug === null) return null;
    slug = slugify(slug);
    if (slug.length < 3) { toast('Код — от 3 символов латиницей или цифрами, например «leto»'); value = slug; continue; }
    try {
      const r = (await callSaasGateway('slugAvailable', { slug })).data;
      if (r.free) return slug;
      text = `Код «${slug}» уже занят — вот свободный, можно поменять:`;
      value = r.suggestion || `${slug}-2`;
    } catch (_) {
      return slug;
    }
  }
}

// Работающее заведение становится первой точкой новой сети вместе с гостями
// и бонусами. Обратно не разделить — об этом прямо спрашиваем.
async function convertTenantToChain(tenantId, tenant, planId) {
  const name = (await uiPrompt('Название сети:', tenant?.name || ''));
  if (!name || !name.trim()) return;
  const trimmedName = name.trim();
  const slug = await pickFreeSlug('Код сети (латиница, цифры, дефис) — для адреса сайта и приложения сети:', trimmedName);
  if (!slug) return;
  const q = await planSwitchPreview(tenantId, planId);
  if (!q) return;
  if (!(await uiConfirm(`Перевести «${tenant?.name || tenantId}» в сеть «${trimmedName}»?\n\n${planSwitchText(q)} Заведение станет первой точкой сети со всеми гостями и бонусами. Вернуть обычный тариф можно, пока в сети одна точка.`, { ok: 'Перевести', danger: false }))) return;
  try {
    const res = await callSaasGateway('convertTenantToChain', { tenantId, name: trimmedName, slug, planId });
    // Членства не менялись, watchMemberships сам state.tenants не обновит.
    const entry = state.tenants.find((t) => t.id === tenantId);
    if (entry) {
      entry.chainId = res.data.chainId;
      entry.chainName = trimmedName;
    }
    toast(`Заведение переведено в сеть${q.newEndAt ? `, оплачено до ${fmtDayMs(q.newEndAt)}` : ''}`);
    route();
  } catch (e) {
    toast(`Не удалось перевести в сеть: ${e?.message || e}`);
  }
}

// Новая точка сети. Подписка сети оплачена вперёд за точки на момент
// оплаты — за новую доплачивают цену доп. точки до конца оплаченного
// периода (сервер считает сумму сам: chainLocationQuote). В пробный период
// и для первой точки — бесплатно. Точку создаёт сервер после оплаты.
async function addChainLocation(chainId) {
  const name = (await uiPrompt('Название новой точки сети:'));
  if (!name || !name.trim()) return;
  const trimmedName = name.trim();
  const slug = await pickFreeSlug('Код точки (латиница, цифры, дефис) — используется в ссылках и как основа имени Android-приложения. Можно по-русски — переведу в латиницу:', trimmedName);
  if (!slug) return;
  let quote;
  try {
    quote = (await callSaasGateway('chainLocationQuote', { chainId })).data;
  } catch (e) {
    toast(`Не удалось добавить точку сети: ${e?.message || e}`);
    return;
  }
  const rub = (v) => `${Number(v || 0).toLocaleString('ru-RU')} ₽`;
  const monthly = Number(quote.monthlyAdditional) || 0;
  const next = monthly > 0 ? ` Дальше точка входит в цену тарифа сети: +${rub(monthly)} в месяц.` : '';
  let question;
  if (quote.free) {
    question = {
      trial: `Точка «${trimmedName}» добавится бесплатно — идёт пробный период.${next}`,
      firstLocation: `Точка «${trimmedName}» — первая в сети, она входит в цену тарифа.`,
      periodEnds: `Точка «${trimmedName}» добавится без доплаты — оплаченный период заканчивается.${next}`,
      demo: `Точка «${trimmedName}» добавится в демо-сеть.`,
    }[quote.reason] || `Добавить точку «${trimmedName}»?`;
  } else {
    const until = quote.periodEnd ? new Date(quote.periodEnd).toLocaleDateString('ru-RU') : '';
    question = `Новая точка «${trimmedName}»: доплата ${rub(quote.amount)} — цена доп. точки за ${quote.remainingDays} дн. до конца оплаченного периода${until ? ` (до ${until})` : ''}.${next}\n\nТочка появится сразу после оплаты. Перейти к оплате?`;
  }
  if (!(await uiConfirm(question))) return;
  try {
    const res = await callSaasGateway('chainLocationCheckout', {
      chainId, name: trimmedName, slug,
      returnUrl: `${location.origin}${location.pathname}#/`,
    });
    if (res.data?.created) {
      toast('Точка сети добавлена');
      state.activeTenantId = res.data.tenantId;
      route();
      return;
    }
    if (res.data?.confirmationUrl) {
      location.href = res.data.confirmationUrl;
      return;
    }
    throw new Error('Платёжный сервис не вернул ссылку на оплату');
  } catch (e) {
    toast(`Не удалось добавить точку сети: ${e?.message || e}`);
  }
}

async function requestBuild(tenantId) {
  const errEl = $('f-build-error');
  if (errEl) errEl.textContent = '';
  const btn = $('f-request-build');
  if (btn) btn.disabled = true;
  try {
    await callSaasGateway('createBuildJob', { tenantId });
    toast('Сборка запущена — обычно занимает 5–10 минут');
  } catch (e) {
    if (errEl) errEl.textContent = `Не удалось запустить сборку: ${e?.message || e}`;
    toast(`Не удалось запустить сборку: ${e?.message || e}`);
  } finally {
    if (btn) btn.disabled = false;
  }
}

// Общая касса для «Скачать» на лендинге — статика nginx на нашем сервере.
// Storage требует Blaze, а с GitHub Releases у части пользователей в России
// скачивание зависало.
const PUBLIC_APK_URL = 'https://pii.zalpos.ru/downloads/zalpos.apk';

function downloadPublicApk() {
  window.open(PUBLIC_APK_URL, '_blank', 'noopener');
}

// Демо приложения гостя — тот же сервер, отдаёт saas-gateway через nginx.
const GUEST_DEMO_APK_URL = 'https://pii.zalpos.ru/saas/guestDemoApk';

function downloadGuestDemoApk() {
  window.open(GUEST_DEMO_APK_URL, '_blank', 'noopener');
}

// Демо-касса для Windows — установщик setup.exe, тот же сервер.
const WINDOWS_DEMO_URL = 'https://pii.zalpos.ru/saas/windowsDemo';

function downloadWindowsDemo() {
  window.open(WINDOWS_DEMO_URL, '_blank', 'noopener');
}

/// Устройство посетителя — чтобы первой показать подходящую кассу.
function visitorPlatform() {
  const ua = navigator.userAgent || '';
  if (/Android/i.test(ua)) return 'android';
  if (/iPhone|iPad|iPod/i.test(ua) || (/Macintosh/i.test(ua) && navigator.maxTouchPoints > 1)) return 'ios';
  if (/Windows/i.test(ua)) return 'windows';
  if (/Macintosh|Mac OS X/i.test(ua)) return 'mac';
  return 'other';
}

/// Кнопка «Скачать демо-кассу» внизу страницы: сразу файл для этого
/// устройства, а с iPhone или Mac — к выбору платформы в блоке «Демо».
function downloadDemoForThisDevice() {
  const p = visitorPlatform();
  if (p === 'windows') return downloadWindowsDemo();
  if (p === 'android') return downloadPublicApk();
  $('landing-demo')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
}

/// В блоке «Демо» касса для устройства посетителя идёт первой с пометкой,
/// а с iPhone и Mac — честная подсказка, где касса работает.
function suggestDemoPlatform() {
  const p = visitorPlatform();
  const card = document.querySelector(`.demo-dl[data-platform="${p}"]`);
  if (card) card.classList.add('is-suggested');
  const hint = $('landing-demo-hint');
  if (hint && (p === 'ios' || p === 'mac')) {
    hint.textContent = 'Касса работает на Android и Windows. Откройте эту страницу на планшете или компьютере, '
      + 'чтобы скачать её, а с iPhone гость пользуется веб-версией приложения по QR-коду на столе.';
    hint.hidden = false;
  }
}

// Сборку заведения отдаёт сервер по одноразовой ссылке на 60 секунд, её
// выдают только участнику заведения. Скачивание через fetch с заголовком
// Authorization на телефонах молча не срабатывало — поэтому новая вкладка.
// Открываем её сразу по нажатию: window.open после ожидания ссылки
// мобильные браузеры молча блокируют. Не открылась (встроенный браузер
// мессенджера) — скачиваем в этой же вкладке: сервер отдаёт файл как
// вложение, страница кабинета остаётся на месте.
async function downloadBuild(jobId) {
  let tab = null;
  try {
    tab = window.open('', '_blank');
    if (tab) {
      tab.opener = null;
      tab.document.title = 'ZalPOS';
      tab.document.body.textContent = 'Готовим файл…';
    }
  } catch (_) {}
  try {
    const { data } = await callSaasGateway('getDownloadUrl', { jobId });
    const url = `${SAAS_GATEWAY_URL}${data.url}`;
    if (tab && !tab.closed) tab.location.href = url;
    else window.location.href = url;
    toast('Скачивание началось — файл появится в «Загрузках»');
  } catch (e) {
    if (tab && !tab.closed) tab.close();
    toast(`Не удалось получить файл: ${e?.message || e}`);
  }
}
