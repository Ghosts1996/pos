"use strict";
/**
 * «Аренда без связи» с подписью сервера. Касса работает без интернета до
 * даты, которую подписал сервер: поправить её в памяти планшета нельзя —
 * подпись не сойдётся (lib/data/offline_lease.dart проверяет открытым ключом).
 *
 * Закрытый ключ нигде не хранится: он выводится из секрета сервера
 * (TELEGRAM_SECRET_KEY в /etc/saas-gateway.env) и поэтому переживает
 * переустановку. Открытый ключ — GET /kassaLeaseKey, он вписан в кассу.
 */

const crypto = require("crypto");

const DAY = 86400000;
const OFFLINE_DAYS = 14; // без связи — не дольше
const AFTER_PAID_DAYS = 3; // после конца оплаченного срока без связи
const ORDER = BigInt("0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");

function keysFrom(secret) {
  const seed = Buffer.from(crypto.hkdfSync("sha256", Buffer.from(String(secret)), "zalpos", "kassa-lease-v1", 40));
  const d = (BigInt(`0x${seed.toString("hex")}`) % (ORDER - 1n)) + 1n;
  const priv = Buffer.from(d.toString(16).padStart(64, "0"), "hex");
  const ec = crypto.createECDH("prime256v1");
  ec.setPrivateKey(priv);
  const pub = ec.getPublicKey(); // 04 || x || y
  const b64 = (b) => b.toString("base64url");
  const key = crypto.createPrivateKey({ format: "jwk", key: { kty: "EC", crv: "P-256", d: b64(priv), x: b64(pub.subarray(1, 33)), y: b64(pub.subarray(33)) } });
  return { key, publicHex: pub.toString("hex") };
}

/** До какого момента касса может работать без связи. */
function leaseUntil(nowMs, paidUntilMs) {
  const byContact = nowMs + OFFLINE_DAYS * DAY;
  return paidUntilMs ? Math.max(nowMs, Math.min(byContact, paidUntilMs + AFTER_PAID_DAYS * DAY)) : byContact;
}

function createKassaLease({ db, secret, verifyAuth, parseJsonBody, sendJson, HttpError, isOperational, now = () => Date.now() }) {
  let keys = null;
  const pair = () => (keys = keys || keysFrom(secret()));
  const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);

  /** POST /kassaLease {tenantId} — подписанная аренда для этой кассы. */
  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const { tenantId } = await parseJsonBody(req);
    if (!tenantId) throw new HttpError(400, "Не указано заведение");
    const member = (await db().collection("tenantMembers").doc(`${tenantId}_${decoded.uid}`).get()).data();
    if (!member || member.status !== "active") throw new HttpError(403, "Эта касса не подключена к заведению");
    const tenant = (await db().collection("tenants").doc(tenantId).get()).data();
    if (!tenant) throw new HttpError(404, "Заведение не найдено");
    const sub = (await db().collection("subscriptions").doc(String(tenant.chainId || tenantId)).get()).data() || {};
    const paid = sub.status === "trial" ? ms(sub.trialEndsAt) || ms(sub.currentPeriodEnd) : ms(sub.currentPeriodEnd) || ms(sub.trialEndsAt);
    const at = now();
    // Не оплачено — аренды нет: касса узнаёт об этом и из самой базы.
    const until = await isOperational(tenantId) ? leaseUntil(at, paid) : at;
    const body = Buffer.from(JSON.stringify({ v: 1, t: tenantId, u: decoded.uid, at, paid, until }));
    const sig = crypto.sign("sha256", body, { key: pair().key, dsaEncoding: "ieee-p1363" });
    sendJson(res, 200, { lease: `${body.toString("base64")}.${sig.toString("base64")}` });
  }

  const handleKey = (req, res) => sendJson(res, 200, { alg: "ES256", key: pair().publicHex });
  return { handle, handleKey };
}

module.exports = { createKassaLease, keysFrom, leaseUntil, OFFLINE_DAYS, AFTER_PAID_DAYS };
