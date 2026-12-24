"use strict";
// Когда подают раздел меню («Завтраки», «Бизнес-ланч»): поле категории
// serve {from, to, days} — минуты от полуночи и дни недели 1..7; нет поля —
// всегда. У подкатегории без своих часов — часы раздела. Те же правила в
// кассе (lib/models/serve_hours.dart) и в веб-версии гостя (app.js).

const DAYS = ["Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"];

/** Часы из категории или null (подают всегда; испорченное поле меню не прячет). */
function parseServe(raw) {
  if (!raw || typeof raw !== "object") return null;
  const { from, to } = raw;
  const days = (Array.isArray(raw.days) ? raw.days : []).filter((d) => Number.isInteger(d) && d >= 1 && d <= 7);
  const ok = (v) => Number.isInteger(v) && v >= 0 && v <= 1440;
  if (!days.length || !ok(from) || !ok(to) || from === to) return null;
  return { from, to, days };
}

/** Часы категории id: свои или раздела. cats — объект id → данные. */
function serveOf(id, cats) {
  const c = (cats || {})[id];
  if (!c) return null;
  return parseServe(c.serve) || (c.parentId && c.parentId !== id ? parseServe(((cats || {})[c.parentId] || {}).serve) : null);
}

/** Подают ли сейчас. local — {wd, h, min} по поясу заведения. */
function servedAt(serve, local) {
  if (!serve) return true;
  const { from, to, days } = serve;
  const m = local.h * 60 + local.min;
  const night = to < from && m < to;
  if (!days.includes(night ? ((local.wd + 5) % 7) + 1 : local.wd)) return false;
  return to > from ? m >= from && m < to : m >= from || m < to;
}

function serveLabel(serve) {
  const hm = (m) => `${String(Math.floor(m / 60) % 24).padStart(2, "0")}:${String(m % 60).padStart(2, "0")}`;
  const d = [...serve.days].sort((a, b) => a - b);
  const days = d.length === 7 ? "" : d.length > 2 && d[d.length - 1] - d[0] === d.length - 1 ? `${DAYS[d[0] - 1]}–${DAYS[d[d.length - 1] - 1]}` : d.map((x) => DAYS[x - 1]).join(", ");
  return `${hm(serve.from)}–${hm(serve.to)}${days ? `, ${days}` : ""}`;
}

module.exports = { parseServe, serveOf, servedAt, serveLabel };
