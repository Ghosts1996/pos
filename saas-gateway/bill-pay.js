"use strict";
// Счёт по QR: гость наводит камеру на QR с предчека (или с экрана официанта),
// видит свой счёт и платит весь или свою часть — со своего телефона, без
// приложения и регистрации. Деньги — через банк заведения (guest-pay.js).
//
// QR ведёт на https://pii.zalpos.ru/saas/pay/#<ключ>: ключ случайный, 24
// знака, один на счёт, работает, пока счёт открыт (и не дольше суток).
// Сумма в QR не зашита: дозаказали после предчека — на странице уже новая.
// Имён и телефонов гостей на странице нет.

const fs = require("fs");
const path = require("path");
const { randomKey, KEY_RE } = require("./board");

const WHO_RE = /^[A-Za-z0-9]{16,40}$/;
const LIVE_MS = 24 * 3600e3;
const FILES = { "": "index.html", "index.html": "index.html", "pay.js": "pay.js", "pay.css": "pay.css" };
const TYPES = { ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8" };
const CSP = "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

function createBillPay({ db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, guestPay, venueName, isOperational = async () => true,
  now = () => Date.now(), dir = path.join(__dirname, "pay-web"), publicUrl }) {
  const links = () => db().collection("billLinks");

  /** Касса печатает предчек или показывает QR: ключ счёта, один и тот же на все предчеки. */
  async function handleLink(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId, sessionId } = await parseJsonBody(req);
    if (typeof tenantId !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(tenantId)) throw new HttpError(400, "Не указано заведение");
    if (typeof sessionId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(sessionId)) throw new HttpError(400, "Не указан счёт");
    await requireTenantRole(tenantId, decoded.uid, ["owner", "admin", "manager", "employee"]);
    const info = await guestPay.billInfo(tenantId, sessionId, "");
    if (!info.open) return sendJson(res, 200, { ready: false, reason: "Счёт закрыт или оплачивается по-другому" });
    if (!info.ready) return sendJson(res, 200, { ready: false, reason: "Онлайн-оплата не подключена" });
    const old = (await links().where("sessionId", "==", sessionId).limit(5).get()).docs
      .find((d) => d.data().tenantId === tenantId && now() - d.data().createdAt.toMillis() < LIVE_MS / 2);
    const key = old ? old.id : randomKey();
    if (!old) await links().doc(key).set({ tenantId, sessionId, createdAt: admin.firestore.Timestamp.fromMillis(now()) });
    sendJson(res, 200, { ready: true, url: `${publicUrl}/pay/#${key}`, due: info.due });
  }

  async function resolve(req) {
    const key = String((req.headers || {})["x-bill-key"] || "").trim();
    const d = KEY_RE.test(key) ? (await links().doc(key).get()).data() : null;
    // Щиту не жалуемся: 24 случайных знака не подобрать, а гость со старой
    // вкладкой закрыл бы доступ всему Wi-Fi заведения вместе с кассой.
    if (!d) throw new HttpError(404, "Счёт не найден. Попросите официанта показать новый QR");
    const closed = now() - d.createdAt.toMillis() > LIVE_MS || !(await isOperational(d.tenantId));
    return { ...d, key, closed };
  }

  const whoOf = (v) => {
    if (typeof v !== "string" || !WHO_RE.test(v)) throw new HttpError(400, "Обновите страницу");
    return `bill_${v}`;
  };

  async function serve(req, res, sub) {
    if (["data", "start", "status", "cancel"].includes(sub)) {
      if (req.method !== (sub === "data" ? "GET" : "POST")) throw new HttpError(405, "Method not allowed");
      const link = await resolve(req);
      if (sub === "data") {
        const who = whoOf(String((req.headers || {})["x-bill-who"] || ""));
        const info = link.closed ? { open: false } : await guestPay.billInfo(link.tenantId, link.sessionId, who);
        return sendJson(res, 200, { venue: await venueName(link.tenantId), ...info });
      }
      const body = await parseJsonBody(req);
      const who = whoOf(body.who);
      if (sub === "start") {
        if (link.closed) throw new HttpError(409, "Счёт уже закрыт");
        return sendJson(res, 200, await guestPay.billPayStart(link.tenantId, link.sessionId, {
          who, amount: body.amount, tip: body.tip, backUrl: `${publicUrl}/pay/#${link.key}`,
        }));
      }
      const q = { who, paymentId: body.paymentId };
      return sendJson(res, 200, sub === "cancel"
        ? await guestPay.billPayCancel(link.tenantId, link.sessionId, q)
        : await guestPay.billPayStatus(link.tenantId, link.sessionId, q));
    }
    const file = Object.prototype.hasOwnProperty.call(FILES, sub) ? FILES[sub] : null;
    if (!file || !["GET", "HEAD"].includes(req.method)) {
      res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
      return res.end("не найдено");
    }
    const buf = fs.readFileSync(path.join(dir, file));
    res.writeHead(200, {
      "Content-Type": TYPES[path.extname(file)], "Cache-Control": "no-cache", "Content-Security-Policy": CSP,
      "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
    });
    return res.end(req.method === "HEAD" ? undefined : buf);
  }

  /** Ключи закрытых счетов не нужны: убираем через двое суток. */
  async function sweep() {
    const old = await links().where("createdAt", "<", admin.firestore.Timestamp.fromMillis(now() - 2 * LIVE_MS)).limit(400).get();
    for (const d of old.docs) await d.ref.delete();
    return old.size;
  }

  return { handleLink, serve, sweep };
}

module.exports = { createBillPay };
