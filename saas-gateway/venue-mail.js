"use strict";
/**
 * Почта заведения для чеков гостям.
 *
 * Чеки гостям отправляет само заведение со своего ящика: владелец один раз
 * вписывает в кабинете адрес и пароль для внешних приложений. Почта ZalPOS в
 * этом не участвует — ни её лимиты, ни её репутация. Ящик не подключён —
 * чеков на почту нет.
 *
 * Адрес гостя — персональные данные, поэтому почта должна быть российской
 * (ч. 5 ст. 18 и ст. 12 152-ФЗ): Gmail, Outlook, iCloud и другие зарубежные
 * не принимаем — ни по адресу, ни по серверу, который обслуживает домен.
 *
 * Хранится venueMail/t_{заведение} (или c_{сеть} — для всех точек), пароль —
 * шифром ключом сервера, наружу не отдаётся. Клиентам коллекция закрыта.
 * Касса и гость видят только meta/venueProfile.receiptMailReady.
 */
const dnsp = require("dns").promises;
const { resolvePublic } = require("./net-guard");

const PROVIDERS = {
  mailru: { name: "Mail.ru", host: "smtp.mail.ru", domains: ["mail.ru", "inbox.ru", "list.ru", "bk.ru", "internet.ru", "xmail.ru"], mx: /(^|\.)mail\.ru$/ },
  yandex: { name: "Яндекс", host: "smtp.yandex.ru", domains: ["yandex.ru", "ya.ru", "narod.ru", "yandex.com"], mx: /(^|\.)yandex\.(net|ru)$/ },
  rambler: { name: "Рамблер", host: "smtp.rambler.ru", domains: ["rambler.ru", "lenta.ru", "autorambler.ru", "myrambler.ru", "ro.ru"], mx: /(^|\.)rambler\.ru$/ },
  beget: { name: "Beget", host: "smtp.beget.com", domains: [], mx: /(^|\.)beget\.(com|ru)$/ },
  timeweb: { name: "Timeweb", host: "smtp.timeweb.ru", domains: [], mx: /(^|\.)timeweb\.(ru|com)$/ },
  regru: { name: "REG.RU", host: "mail.hosting.reg.ru", domains: [], mx: /(^|\.)reg\.ru$/ },
};
const FOREIGN = /(^|\.)(gmail|googlemail|google|outlook|hotmail|live|msn|office365|microsoft|icloud|me|mac|apple|yahoo|ymail|aol|proton|protonmail|pm|gmx|zoho|zohomail|fastmail|tutanota|mailgun|sendgrid|amazonaws|amazonses|hey)\.(com|net|org|me|de|eu|co\.uk|io|ch|fr|us)$/i;
const RU_LAW = "Нужна российская почта: адреса гостей — персональные данные, и по закону № 152-ФЗ их нельзя отправлять через зарубежные серверы. Подойдёт Mail.ru, Яндекс или почта на вашем домене у российского провайдера.";
const EMAIL = /^[a-z0-9][a-z0-9._+-]{0,63}@([a-z0-9-]+\.)+[a-z0-9-]{2,}$/i;
const HOST = /^([a-z0-9-]+\.)+[a-z0-9-]{2,}$/i;

/** Ответ почты — понятными словами. */
function mailError(e) {
  const code = Number(e && e.responseCode) || 0, text = String((e && (e.response || e.message)) || "");
  if ((e && e.code) === "EAUTH" || code === 535 || code === 534) return "Почта не приняла пароль. Нужен отдельный пароль для внешних приложений, а не тот, с которым вы входите в почту: как его получить — ниже, по шагам.";
  if (["ETIMEDOUT", "ECONNREFUSED", "ESOCKET", "ECONNRESET", "ECONNECTION", "ENOTFOUND", "EDNS"].includes(e && e.code)) return "Почтовый сервер не отвечает. Проверьте адрес сервера и порт или попробуйте позже.";
  if (/spam|5\.7\.|blocked|policy/i.test(text)) return "Почта приняла пароль, но отказалась отправлять письмо: ящик новый или ограничен. Отправьте с него одно письмо вручную и попробуйте снова.";
  if (code >= 500) return "Почта отказалась отправлять письмо. Проверьте, что ящик работает и отправка из программ в нём разрешена.";
  return "Не получилось отправить письмо. Попробуйте ещё раз через минуту.";
}

function createVenueMail(deps) {
  const { db, admin, HttpError, verifyAuth, parseJsonBody, requireTenantRole, sendJson, encrypt, decrypt, ownerAlert = async () => {}, clientIp = () => "",
    now = Date.now, nodemailer = null, resolveMx = (d) => dnsp.resolveMx(d), resolveHost = resolvePublic, allowPrivate = process.env.VENUE_MAIL_ALLOW_PRIVATE === "1", log = console } = deps;
  const col = () => db().collection("venueMail");
  const cache = new Map(); // ключ → { at, rev, transport }
  const tried = new Map(); // кто подключал → времена попыток: не проверять чужие пароли

  const tenantOf = async (tid) => { const s = await db().doc(`tenants/${tid}`).get(); return s.exists ? s.data() : null; };
  /** Свой ящик точки, иначе — общий ящик сети. */
  async function find(tid) {
    const own = await col().doc(`t_${tid}`).get();
    if (own.exists) return { key: `t_${tid}`, ...own.data() };
    const chainId = String(((await tenantOf(tid)) || {}).chainId || "");
    if (!chainId) return null;
    const c = await col().doc(`c_${chainId}`).get();
    return c.exists ? { key: `c_${chainId}`, ...c.data() } : null;
  }

  /** Кто обслуживает домен: известная почта, чужая страна или «не знаю». */
  async function providerOf(email) {
    const domain = email.split("@")[1].toLowerCase();
    if (FOREIGN.test(domain)) throw new HttpError(400, RU_LAW);
    for (const [id, p] of Object.entries(PROVIDERS)) if (p.domains.includes(domain)) return id;
    let mx = [];
    try { mx = (await Promise.race([resolveMx(domain), new Promise((_, no) => setTimeout(() => no(new Error("dns")), 5000))])).map((m) => String(m.exchange || "").replace(/\.$/, "").toLowerCase()); } catch (_) { /* не ответил — спросим у владельца */ }
    if (mx.some((h) => FOREIGN.test(h))) throw new HttpError(400, `Почта домена ${domain} работает на зарубежном сервере. ${RU_LAW}`);
    for (const [id, p] of Object.entries(PROVIDERS)) if (mx.some((h) => p.mx.test(h))) return id;
    return "";
  }

  async function transportOf(cfg, pass) {
    // Соединение — на проверенный внешний адрес: сервер вписал владелец.
    const addr = await resolveHost(cfg.host, { allowPrivate });
    return (nodemailer || require("nodemailer")).createTransport({
      host: addr.address, port: cfg.port, secure: cfg.port === 465, requireTLS: cfg.port !== 465 && !allowPrivate, tls: { servername: cfg.host },
      auth: { user: cfg.login || cfg.email, pass }, connectionTimeout: 15000, greetingTimeout: 15000, socketTimeout: 30000,
    });
  }

  /** Отправитель чеков заведения или null, если ящик не подключён. */
  async function mailerFor(tid) {
    const cfg = await find(tid);
    if (!cfg || !cfg.passwordEnc) return null;
    const rev = `${cfg.key}:${cfg.passwordEnc}:${cfg.host}:${cfg.port}:${cfg.email}`;
    let c = cache.get(cfg.key);
    if (!c || c.rev !== rev || now() - c.at > 600000) {
      const transport = await transportOf(cfg, decrypt(cfg.passwordEnc));
      c = { at: now(), rev, transport };
      cache.set(cfg.key, c);
    }
    return {
      key: cfg.key,
      send: async ({ to, subject, text, html, attachments, fromName }) => {
        try {
          const out = await c.transport.sendMail({ from: { name: String(fromName || ""), address: cfg.email }, to, subject, text, html, headers: { "Auto-Submitted": "auto-generated" }, ...(attachments ? { attachments } : {}) });
          if (cfg.brokenAt) await col().doc(cfg.key).set({ brokenAt: 0 }, { merge: true }).catch(() => {});
          return out;
        } catch (e) {
          cache.delete(cfg.key);
          // Пароль сменили или отозвали: владельцу — один раз, чеки подождут.
          if ((e.code === "EAUTH" || [534, 535].includes(e.responseCode)) && !cfg.brokenAt) {
            await col().doc(cfg.key).set({ brokenAt: now() }, { merge: true }).catch(() => {});
            await Promise.resolve(ownerAlert(tid, "📧 Почта заведения больше не принимает пароль — чеки гостям не уходят. Откройте кабинет → «Настройки» → «Почта для чеков» и впишите новый пароль.")).catch(() => {});
          }
          throw e;
        }
      },
    };
  }

  /** Касса и приложение гостя: предлагать ли «Чек на почту». */
  async function mark(tid) {
    const cfg = await find(tid);
    await db().doc(`tenants/${tid}/meta/venueProfile`).set({ receiptMailReady: !!cfg }, { merge: true });
  }
  async function markAll(tid, chainId) {
    if (!chainId) return mark(tid);
    const points = await db().collection("tenants").where("chainId", "==", chainId).get();
    for (const p of points.docs) await mark(p.id);
  }

  async function view(tid) {
    const cfg = await find(tid), chainId = String(((await tenantOf(tid)) || {}).chainId || "");
    const list = Object.entries(PROVIDERS).map(([id, p]) => ({ id, name: p.name }));
    if (!cfg) return { connected: false, inChain: !!chainId, providers: list };
    return { connected: true, inChain: !!chainId, wholeChain: cfg.key.startsWith("c_"), email: cfg.email, provider: (PROVIDERS[cfg.provider] || {}).name || cfg.host, broken: !!cfg.brokenAt, at: cfg.at || 0, providers: list };
  }

  const letter = (name) => ({
    subject: "Почта для чеков подключена",
    text: `Это проверочное письмо. Чеки гостям «${name}» теперь будут приходить с этого адреса. Отвечать не нужно.`,
    html: `<p style="font:16px/1.5 Arial,sans-serif;color:#1B1713">Это проверочное письмо.</p><p style="font:16px/1.5 Arial,sans-serif;color:#1B1713">Чеки гостям «${String(name).replace(/[<>&"]/g, "")}» теперь будут приходить с этого адреса. Отвечать не нужно.</p>`,
  });

  async function connect(tid, uid, req, body) {
    const email = String(body.email || "").trim().toLowerCase(), pass = String(body.password || "").trim();
    if (email.length > 120 || !EMAIL.test(email)) throw new HttpError(400, "Проверьте адрес почты");
    if (body.accepted !== true) throw new HttpError(400, "Подтвердите, что почта принадлежит заведению и работает на серверах в России");
    let provider = await providerOf(email), host, port = 465;
    if (body.host) {
      host = String(body.host).trim().toLowerCase();
      port = Number(body.port) || 465;
      if (!HOST.test(host)) throw new HttpError(400, "Проверьте адрес почтового сервера, например smtp.mail.ru");
      if (FOREIGN.test(host)) throw new HttpError(400, RU_LAW);
      if (![465, 587].includes(port)) throw new HttpError(400, "Порт почтового сервера — 465 или 587");
      provider = "other";
    } else {
      if (!provider && Object.hasOwn(PROVIDERS, String(body.provider || ""))) provider = body.provider;
      if (!provider) { const e = new HttpError(400, "Не узнали, где работает эта почта. Выберите службу или впишите адрес почтового сервера."); e.code = "PROVIDER"; throw e; }
      host = PROVIDERS[provider].host;
    }
    if (!pass || pass.length > 200) throw new HttpError(400, "Впишите пароль для внешних приложений");
    const tenant = (await tenantOf(tid)) || {}, chainId = body.wholeChain === true ? String(tenant.chainId || "") : "";
    if (body.wholeChain === true) {
      if (!chainId) throw new HttpError(400, "Это заведение не в сети");
      await deps.requireChainRole(chainId, uid, ["owner", "admin"]);
    }
    const at = now(), last = (tried.get(uid) || []).filter((t) => at - t < 3600000);
    if (last.length >= 10) throw new HttpError(429, "Слишком много попыток. Подождите час и проверьте пароль в настройках почты.");
    if (tried.size > 5000) tried.clear();
    tried.set(uid, [...last, at]);
    const cfg = { email, login: "", host, port, provider };
    let transport;
    try { transport = await transportOf(cfg, pass); } catch (_) { throw new HttpError(400, "Такого почтового сервера нет. Проверьте адрес."); }
    // Письмо самому себе: пароль верный и отправка разрешена — видно сразу.
    try {
      await transport.sendMail({ from: { name: String(tenant.name || "ZalPOS").slice(0, 80), address: email }, to: email, ...letter(tenant.name || "вашего заведения") });
    } catch (e) {
      log.warn(`почта заведения ${tid}: ${(e && (e.responseCode || e.code)) || "сбой"}`);
      throw new HttpError(422, mailError(e));
    } finally { transport.close(); }
    const key = chainId ? `c_${chainId}` : `t_${tid}`;
    await col().doc(key).set({ ...cfg, passwordEnc: encrypt(pass), at: now(), acceptedAt: admin.firestore.FieldValue.serverTimestamp(), acceptedBy: uid, acceptedIp: clientIp(req) });
    // Подключили на всю сеть — отдельный ящик этой точки больше не нужен.
    if (chainId) await col().doc(`t_${tid}`).delete();
    cache.clear();
    await markAll(tid, chainId);
    return view(tid);
  }

  async function disconnect(tid, uid) {
    const cfg = await find(tid);
    if (!cfg) return view(tid);
    const chainId = cfg.key.startsWith("c_") ? cfg.key.slice(2) : "";
    if (chainId) await deps.requireChainRole(chainId, uid, ["owner", "admin"]);
    await col().doc(cfg.key).delete();
    cache.clear();
    await markAll(tid, chainId);
    return view(tid);
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin"]);
    const action = String(body.action || "status");
    if (action === "status") return sendJson(res, 200, await view(tid));
    if (action === "connect") return sendJson(res, 200, await connect(tid, decoded.uid, req, body));
    if (action === "disconnect") return sendJson(res, 200, await disconnect(tid, decoded.uid));
    throw new HttpError(400, "Неизвестное действие");
  }

  return { handle, mailerFor, find, providerOf };
}

module.exports = { createVenueMail, mailError, PROVIDERS, FOREIGN };
