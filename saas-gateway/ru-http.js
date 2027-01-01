"use strict";
/**
 * Запросы к сервисам с сертификатом Минцифры (Russian Trusted Root CA): его
 * нет ни в Node, ни в системе, и обычный fetch к ним не соединяется. Так
 * работают банки (guest-pay.js) и API ботов MAX — platform-api2.max.ru.
 * Корню доверяем только здесь, а не во всём сервере.
 */
const fs = require("fs");
const path = require("path");
const tls = require("tls");
const https = require("https");

let RU_ROOT = "";
try {
  RU_ROOT = fs.readFileSync(path.join(__dirname, "certs", "russian_trusted_root_ca.pem"), "utf8");
} catch (_) { /* без файла — только стандартные корни */ }
const RU_CA = RU_ROOT ? [...tls.rootCertificates, RU_ROOT] : undefined;
const MAX_REPLY = 2 * 1024 * 1024;

/** Как fetch, но доверяет и корню Минцифры: { status, ok, text(), json() }. http — обычным fetch. */
function ruFetch(url, { method = "GET", headers = {}, body, signal, timeoutMs = 15000 } = {}) {
  const u = new URL(url);
  if (u.protocol !== "https:") return fetch(url, { method, headers, body, signal });
  return new Promise((resolve, reject) => {
    const payload = body == null ? null : Buffer.from(body, "utf8");
    const req = https.request({
      hostname: u.hostname, port: u.port || 443, path: u.pathname + u.search, method, ca: RU_CA, signal,
      headers: { ...headers, ...(payload ? { "Content-Length": payload.length } : {}) },
    }, (res) => {
      const chunks = [];
      let size = 0;
      res.on("data", (c) => {
        size += c.length;
        if (size > MAX_REPLY) return req.destroy(new Error("слишком длинный ответ"));
        chunks.push(c);
      });
      res.on("error", reject);
      res.on("end", () => {
        const text = Buffer.concat(chunks).toString("utf8");
        const status = res.statusCode || 0;
        resolve({ status, ok: status >= 200 && status < 300, text: async () => text, json: async () => JSON.parse(text) });
      });
    });
    const hard = setTimeout(() => req.destroy(new Error("timeout")), timeoutMs); // «капающий» ответ — не вечно
    req.on("close", () => clearTimeout(hard));
    req.on("error", reject);
    if (payload) req.write(payload);
    req.end();
  });
}

module.exports = { ruFetch, RU_CA };
