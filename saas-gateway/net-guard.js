"use strict";
// Запросы сервера по адресам, которые вписал владелец заведения (вебхук, 1С,
// облако камер, свой провайдер ИИ, шлюз банка). Во внутреннюю сеть сервер по
// чужой указке не ходит, а чужой медленный или оборванный ответ не держит
// его задачи вечно.

const dns = require("dns").promises;
const http = require("http");
const https = require("https");
const net = require("net");

const inner = new net.BlockList();
for (const [ip, bits] of [
  ["0.0.0.0", 8], ["10.0.0.0", 8], ["100.64.0.0", 10], ["127.0.0.0", 8], ["169.254.0.0", 16], ["172.16.0.0", 12],
  ["192.0.0.0", 24], ["192.0.2.0", 24], ["192.168.0.0", 16], ["198.18.0.0", 15], ["198.51.100.0", 24], ["203.0.113.0", 24], ["224.0.0.0", 3],
]) inner.addSubnet(ip, bits, "ipv4");
for (const [ip, bits] of [
  // ::, ::1 и IPv4 внутри IPv6 (::a.b.c.d, NAT64, Teredo, 6to4) — туда же
  // можно спрятать 127.0.0.1; ::ffff:a.b.c.d BlockList сверяет с IPv4 сам.
  ["::", 96], ["64:ff9b::", 96], ["64:ff9b:1::", 48], ["2001::", 32], ["2002::", 16],
  ["100::", 64], ["2001:db8::", 32], ["fc00::", 7], ["fe80::", 9], ["ff00::", 8],
]) inner.addSubnet(ip, bits, "ipv6");

/** Внутренний, служебный или вовсе не IP. */
function privateIp(ip) {
  const v = String(ip || "").replace(/^\[|\]$/g, "").replace(/%.*$/, "");
  const family = net.isIP(v);
  return !family || inner.check(v, family === 4 ? "ipv4" : "ipv6");
}

/** Куда реально подключаться: все адреса имени должны быть внешними. */
async function resolvePublic(host, { allowPrivate = false } = {}) {
  const h = host.replace(/^\[|\]$/g, "");
  const list = net.isIP(h) ? [{ address: h, family: net.isIP(h) }] : await dns.lookup(h, { all: true, verbatim: true });
  if (!list.length) throw new Error("адрес не найден");
  if (!allowPrivate && list.some((a) => privateIp(a.address))) throw new Error("он ведёт во внутреннюю сеть");
  return list[0];
}

/**
 * Запрос: соединение — на проверенный IP (подмена DNS между проверкой и
 * запросом не поможет), переадресации не выполняются, срок — и на паузу, и на
 * весь ответ. Больше maxBody: cut — отдаём, что успели, иначе — ошибка.
 * → { status, headers, body: Buffer, ms }
 */
async function safeRequest(urlStr, {
  method = "GET", headers = {}, body = null, timeoutMs = 15000, totalMs = timeoutMs * 4, maxBody = 2e6, cut = false, allowPrivate = false, insecure = false,
} = {}) {
  const u = new URL(urlStr);
  const addr = await resolvePublic(u.hostname, { allowPrivate });
  const plain = u.protocol === "http:";
  const data = body == null ? null : Buffer.isBuffer(body) ? body : Buffer.from(String(body));
  const started = Date.now();
  return new Promise((resolve, reject) => {
    const late = () => Object.assign(new Error(`нет ответа за ${Math.round((Date.now() - started) / 1000)} с`), { timeout: true });
    const req = (plain ? http : https).request({
      method, hostname: u.hostname, port: u.port || (plain ? 80 : 443), path: `${u.pathname}${u.search}`,
      headers: { ...headers, ...(data ? { "Content-Length": data.length } : {}) },
      lookup: (_h, _o, cb) => cb(null, addr.address, addr.family),
      timeout: timeoutMs,
      ...(insecure ? { rejectUnauthorized: false } : {}),
    }, (res) => {
      const chunks = [];
      let size = 0;
      const answer = () => finish(resolve, { status: res.statusCode || 0, headers: res.headers, body: Buffer.concat(chunks), ms: Date.now() - started });
      res.on("data", (c) => {
        size += c.length;
        if (size <= maxBody) return chunks.push(c);
        if (cut) answer();
        else finish(reject, Object.assign(new Error("слишком большой ответ"), { tooBig: true }));
        return res.destroy();
      });
      res.on("end", answer);
      // Оборвали на полуслове: 'end' уже не придёт.
      res.on("error", (e) => finish(reject, e));
      res.on("close", () => finish(reject, new Error("ответ оборвался")));
    });
    const timer = setTimeout(() => req.destroy(late()), totalMs);
    function finish(f, v) {
      clearTimeout(timer);
      f(v);
    }
    req.on("timeout", () => req.destroy(late()));
    req.on("error", (e) => finish(reject, e));
    req.end(data || undefined);
  });
}

module.exports = { privateIp, resolvePublic, safeRequest };
