"use strict";
/**
 * Сторож платформы. Раз в минуту обходит проверки (watch-checks.js) и ведёт
 * себя как дежурный инженер:
 *   — одиночному сбою не верит, ждёт подтверждения;
 *   — ищет первопричину: кончилось место → не пишется база, не уходит копия.
 *     Это одно сообщение, а не три;
 *   — чинит сам, но только проверенными безопасными способами, и смотрит,
 *     помогло ли; кода и настроек сервера не меняет никогда;
 *   — зовёт человека, когда не справился: что случилось, что было перед
 *     этим, что он пробовал и что сделать;
 *   — говорит «снова в порядке», ведёт журнал и утром коротко отчитывается.
 *
 * Проверка: { id, title, every, run(mem), fix?, needs?, urgent?, causes?, advice? }
 *   run → null (в порядке) или текст беды; mem — её память между обходами;
 *   fix(текст, mem) → что сделал или null; не чаще fixEvery, до трёх раз;
 *   needs — сколько раз подряд плохо, прежде чем верить; urgent — писать и
 *   ночью; causes — беды, из-за которых эта бывает следствием.
 * Состояние — в базе: перезапуск сервера не повторяет уже сказанное.
 */

const MIN = 60000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const REMIND_MS = 12 * HOUR;
const FIX_TRIES = 3;
const BLIND_AFTER = 5; // сама проверка падает столько раз подряд — тоже беда
const JOURNAL_MAX = 80;
const REPORT_HOUR = 9; // по Москве

const lasted = (x) => (x < HOUR ? `${Math.max(1, Math.round(x / MIN))} мин` : x < 2 * DAY ? `${Math.round(x / HOUR)} ч` : `${Math.round(x / DAY)} дн.`);
const HTML = { "&": "&amp;", "<": "&lt;", ">": "&gt;" };
const esc = (x) => String(x).replace(/[&<>]/g, (c) => HTML[c]);
const msk = (at) => new Date(at + 3 * HOUR);

/** 23:00–08:00 по Москве: не срочное ждёт утра. */
function isNight(at) {
  const h = msk(at).getUTCHours();
  return h >= 23 || h < 8;
}

function createWatchman({
  ref, checks, alarm, explain = null, context = () => "", now = () => Date.now(), log = console, timeoutMs = 25000, night = isNight,
}) {
  let state = null;
  let busy = false;
  const due = new Map();
  const byId = new Map(checks.map((c) => [c.id, c]));

  async function load() {
    if (state) return;
    const d = (await ref().get()).data() || {};
    state = { checks: d.checks || {}, journal: Array.isArray(d.journal) ? d.journal : [], report: d.report || "", asked: d.asked || {} };
  }
  function within(p) {
    let timer;
    const late = new Promise((_, no) => { timer = setTimeout(() => no(new Error("не ответила вовремя")), timeoutMs); });
    return Promise.race([p, late]).finally(() => clearTimeout(timer));
  }
  function note(kind, c, text) {
    state.journal.push({ at: now(), kind, title: c.title, text: String(text).slice(0, 200) });
    if (state.journal.length > JOURNAL_MAX) state.journal.splice(0, state.journal.length - JOURNAL_MAX);
  }
  const isBad = (id) => { const s = state.checks[id]; return !!s && !!s.sure; };

  /** Обойти одну проверку: обновить состояние, при нужде — починить. */
  async function look(c, say) {
    const s = state.checks[c.id] || (state.checks[c.id] = {});
    s.mem = s.mem || {};
    let text = null;
    try {
      text = await within(Promise.resolve().then(() => c.run(s.mem)));
      s.blind = 0;
    } catch (e) {
      s.blind = (s.blind || 0) + 1;
      log.error(`сторож: проверка «${c.title}» — ${e.message || e}`);
      if (s.blind < BLIND_AFTER) return;
      text = `не могу проверить: ${String(e.message || e).slice(0, 150)}`;
    }
    if (!text) {
      if (s.sure) {
        const time = lasted(now() - s.since);
        note(s.fixes ? "fixed" : "ok", c, s.fixes ? `${s.text} — ${s.did}` : `${s.text} — прошло само за ${time}`);
        if (s.told) say.push(`✅ <b>${esc(c.title)}</b>: снова в порядке. Длилось ${time}${s.fixes ? `, помогло: ${esc(s.did)}` : ""}.`);
        log.log(`сторож: ${c.title} — в порядке, длилось ${time}${s.fixes ? `, починил: ${s.did}` : ""}`);
      }
      state.checks[c.id] = { mem: s.mem };
      return;
    }
    s.bad = (s.bad || 0) + 1;
    s.since = s.since || now();
    s.text = String(text).slice(0, 400);
    if (!s.blind && s.bad < (c.needs || 2)) return;
    if (!s.sure) { s.sure = true; log.warn(`сторож: ${c.title} — ${s.text}`); }
    // Следствие не чиним: уйдёт причина — уйдёт и оно.
    if (!c.fix || s.blind || cause(c) || (s.fixes || 0) >= FIX_TRIES || now() - (s.fixAt || 0) < (c.fixEvery || 10 * MIN)) return;
    s.fixAt = now();
    const did = await within(Promise.resolve().then(() => c.fix(s.text, s.mem)))
      .catch((e) => { log.error(`сторож: починка «${c.title}» — ${e.message || e}`); return null; });
    if (!did) return;
    s.fixes = (s.fixes || 0) + 1;
    s.did = String(did).slice(0, 200);
    s.wait = now() + (c.fixEvery || 10 * MIN); // столько ждём, подействует ли
    log.log(`сторож: ${c.title}: ${s.text} — ${s.did}`);
  }

  /** Беда, следствием которой эта, скорее всего, и является. */
  const cause = (c) => (c.causes || []).find(isBad) || "";

  /** О чём пора сказать человеку. Следствия — строкой у первопричины. */
  async function speak(say) {
    const roots = [];
    for (const c of checks) {
      const s = state.checks[c.id];
      if (!s || !s.sure || cause(c)) continue;
      if (now() < (s.wait || 0) && !s.told) continue;
      // Первопричина ещё под вопросом — дождёмся ответа, минуту-другую.
      if (!s.told && (c.causes || []).some((id) => (state.checks[id] || {}).bad)) continue;
      if (now() - (s.told || 0) < REMIND_MS || (!c.urgent && night(now()))) continue;
      roots.push([c, s]);
    }
    for (const [c, s] of roots) {
      const also = checks.filter((x) => (x.causes || []).includes(c.id) && (state.checks[x.id] || {}).bad);
      const before = s.told ? "" : context(s.since);
      const lines = [`${c.urgent ? "🚨" : "⚠️"} <b>${esc(c.title)}</b>${s.told ? ` — всё ещё, уже ${lasted(now() - s.since)}` : ""}`, esc(s.text)];
      if (also.length) lines.push(`Из-за этого ещё: ${also.map((x) => esc(x.title.toLowerCase())).join(", ")}.`);
      if (before) lines.push(esc(before));
      if (s.fixes) lines.push(`Пробовал сам: ${esc(s.did)} — не помогло${s.fixes > 1 ? ` (${s.fixes} раза)` : ""}.`);
      if (c.advice) lines.push(`Что сделать: ${esc(c.advice)}`);
      const idea = s.told || s.blind ? "" : await think(c, s, also, before);
      if (idea) lines.push(`🧠 Предположение ИИ: ${esc(idea)}`);
      say.push(lines.join("\n"));
      if (!s.told) note("bad", c, s.text);
      s.told = now();
    }
  }

  /** ИИ помогает сформулировать причину. Решений не принимает, ничего не
   *  выполняет; не ответил — сообщение уходит без него. До 6 раз в сутки. */
  async function think(c, s, also, before) {
    if (!explain) return "";
    const day = msk(now()).toISOString().slice(0, 10);
    if (state.asked.day !== day) state.asked = { day, n: 0 };
    if (state.asked.n >= 6) return "";
    state.asked.n += 1;
    try {
      const t = await within(explain({ title: c.title, text: s.text, also: also.map((x) => `${x.title}: ${state.checks[x.id].text}`), before, tried: s.did || "" }));
      return String(t || "").replace(/[*_`#<>]/g, "").replace(/\s+/g, " ").trim().slice(0, 400);
    } catch (e) {
      log.warn(`сторож: ИИ не помог — ${e.message || e}`);
      return "";
    }
  }

  /** Утром — что было за сутки; по понедельникам — даже если всё спокойно. */
  function morning(say) {
    const d = msk(now());
    const day = d.toISOString().slice(0, 10);
    if (d.getUTCHours() < REPORT_HOUR || state.report === day) return;
    const first = !state.report;
    state.report = day;
    if (first) return; // только включили — отчитываться не о чем
    const monday = d.getUTCDay() === 1;
    const list = state.journal.filter((x) => now() - x.at < (monday ? 7 * DAY : DAY));
    const fixed = list.filter((x) => x.kind === "fixed");
    const other = list.filter((x) => x.kind === "ok");
    const open = checks.filter((c) => isBad(c.id));
    if (!list.length && !open.length && !monday) return;
    const lines = [`☀️ <b>Сторож: ${monday ? "итоги недели" : "за сутки"}</b>`];
    if (!list.length && !open.length) lines.push(`Всё спокойно, проверок — ${checks.length}, чинить ничего не пришлось.`);
    if (fixed.length) lines.push(`Починил сам — ${fixed.length}:`, ...fixed.slice(-6).map((x) => `• ${esc(x.title)}: ${esc(x.text)}`));
    if (other.length) lines.push(`Прошло само — ${other.length}: ${[...new Set(other.map((x) => esc(x.title.toLowerCase())))].join(", ")}.`);
    if (open.length) lines.push(`Сейчас не в порядке: ${open.map((c) => esc(c.title.toLowerCase())).join(", ")}.`);
    say.push(lines.join("\n"));
  }

  async function tick() {
    if (busy) return [];
    busy = true;
    const say = [];
    try {
      await load();
      const before = JSON.stringify(state);
      const seen = new Set();
      const visit = async (c) => {
        if (seen.has(c.id)) return;
        seen.add(c.id);
        await look(c, say);
        // Что-то не так — смотрим чаще, чтобы не ждать следующего часа.
        const s = state.checks[c.id];
        due.set(c.id, now() + (s.bad ? Math.min(c.every, 2 * MIN) : c.every) - 1000);
        // Заметил следствие — сразу смотрит, жива ли его возможная причина.
        if (s.bad && !s.told) for (const id of c.causes || []) await visit(byId.get(id));
      };
      for (const c of checks) if (now() >= (due.get(c.id) || 0)) await visit(c);
      for (const id of Object.keys(state.checks)) if (!byId.has(id)) delete state.checks[id];
      await speak(say);
      morning(say);
      if (JSON.stringify(state) !== before) await ref().set({ ...state, at: now() });
      if (say.length) await alarm(say.join("\n\n"));
    } catch (e) {
      log.error(`сторож: ${e.message || e}`);
    } finally {
      busy = false;
    }
    return say;
  }

  /** Что не так сейчас и что было за сутки — панели и боту. */
  function status() {
    const st = state || { checks: {}, journal: [] };
    return {
      watching: checks.length,
      problems: checks.filter((c) => (st.checks[c.id] || {}).sure).map((c) => ({ id: c.id, title: c.title, text: st.checks[c.id].text, since: st.checks[c.id].since })),
      journal: st.journal.filter((x) => now() - x.at < DAY),
    };
  }
  return { tick, status };
}

/** Счётчик событий за последние минуты: сколько раз и у скольких разных. */
function createBurst(windowMs, now = () => Date.now()) {
  let list = [];
  const fresh = () => { const at = now(); list = list.filter((x) => at - x.at < windowMs).slice(-2000); return list; };
  return {
    add(key, who) { fresh().push({ key, who, at: now() }); },
    count: () => fresh().length,
    top() {
      const m = new Map();
      for (const x of fresh()) {
        const e = m.get(x.key) || { key: x.key, n: 0, who: new Set() };
        e.n += 1;
        e.who.add(x.who);
        m.set(x.key, e);
      }
      return [...m.values()].map((e) => ({ key: e.key, n: e.n, who: e.who.size })).sort((a, b) => b.who - a.who || b.n - a.n)[0] || null;
    },
  };
}

module.exports = { createWatchman, createBurst, isNight, lasted };
