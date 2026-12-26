"use strict";
/**
 * Чек гостю на почту после закрытия счёта.
 *
 * Касса закрыла чек и знает почту гостя (он вписал её в приложении или
 * назвал кассиру) — кладёт заявку tenants/{t}/receiptMails/{счёт}. Почты в
 * заявке нет: адрес лежит в справочнике персональных данных. Сервер собирает
 * письмо по данным счёта и отправляет один раз.
 *
 * Отправляет письмо почта самого заведения (venue-mail.js): её владелец
 * подключает в кабинете. Не подключил — чеков на почту нет.
 *
 * Кассовым чеком письмо называется, только когда онлайн-касса пробила чек и
 * вернула ФН, ФД и ФПД (ст. 4.7 54-ФЗ); QR — для проверки в приложении ФНС.
 * Чека на кассе не было — это «Счёт», и в письме так и написано.
 */
const { qrPng } = require("./receipt-qr");
const { sessionBill } = require("./guest-pay");

const r2 = (v) => Math.round((Number(v) || 0) * 100 + (Number(v) < 0 ? -1e-6 : 1e-6)) / 100;
const esc = (s) => String(s == null ? "" : s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const money = (v) => { const [a, b] = Math.abs(r2(v)).toFixed(2).split("."); return `${v < 0 ? "−" : ""}${a.replace(/\B(?=(\d{3})+$)/g, "\u00a0")},${b}`; };
const line = (s, n = 200) => String(s == null ? "" : s).replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, n);

const SNO = { osn: "ОСН", usn_income: "УСН доход", usn_income_outcome: "УСН доход − расход", esn: "ЕСХН", patent: "Патент", envd: "ЕНВД" };
const VAT = { vat22: ["НДС 22%", 22, 122], vat20: ["НДС 20%", 20, 120], vat10: ["НДС 10%", 10, 110], vat7: ["НДС 7%", 7, 107], vat5: ["НДС 5%", 5, 105], vat0: ["НДС 0%", 0, 100] };
const PAY = { cash: "Наличными", card: "Безналичными", prepayment: "Предоплата (аванс)", credit: "Последующая оплата (кредит)", other: "Встречное предоставление" };
const UNIT = { kg: "кг", l: "л" };
const EMAIL = /^[^\s@<>",;:\\]+@[^\s@<>",;:\\]+\.[a-zа-яё0-9-]{2,}$/iu;
const WAIT_FISCAL_MS = 10 * 60000; // касса ещё пробивает чек — подождём
const MAX_AGE_MS = 3 * 86400000;
const TRIES = 5;
const REPEATS = 3; // один чек — не больше трёх писем в день
/** Почта просит притормозить, считает письма рассылкой или не пускает. */
function slowDown(e) {
  const code = Number(e && e.responseCode) || 0, text = String((e && e.response) || "");
  // Пароль сменили: владельцу об этом пишет venue-mail.js, чеки ждут.
  if ((e && e.code === "EAUTH") || code === 534 || code === 535) return { ms: 3600000 };
  if (/5\.7\.|spam|спам|blocked|blacklist|policy/i.test(text)) return { ms: 6 * 3600000, text: "📧 Чеки гостям: почтовая служба приняла письма с почты заведения за рассылку. Чеки подождут 6 часов и уйдут сами. Повторится — напишите в поддержку вашей почты." };
  if ([421, 450, 451, 452, 454].includes(code) || /limit|too many|quota|rate|exceed/i.test(text)) return { ms: 3600000, text: "📧 Чеки гостям: почтовая служба просит притормозить. Чеки подождут час и уйдут сами." };
  return null;
}

const msOf = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : 0);

/** День и время по часам заведения: { date: 26.12.2026, time: 00:04, t: 20261226T0004 }. */
function clock(ms, tz) {
  let p;
  const get = (zone) => Object.fromEntries(new Intl.DateTimeFormat("ru-RU", { timeZone: zone, year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23" })
    .formatToParts(new Date(ms)).map((x) => [x.type, x.value]));
  try { p = get(tz || "Europe/Moscow"); } catch (_) { p = get("Europe/Moscow"); }
  return { date: `${p.day}.${p.month}.${p.year}`, time: `${p.hour}:${p.minute}`, t: `${p.year}${p.month}${p.day}T${p.hour}${p.minute}` };
}

/** НДС по ставкам, выделенный из сумм строк: [["НДС 22%", 180.33], …]. */
function vatOf(items) {
  const by = new Map();
  for (const i of items) {
    const v = VAT[i.vat];
    const k = v ? i.vat : "none";
    by.set(k, r2((by.get(k) || 0) + i.sum));
  }
  return [...by].map(([k, sum]) => (VAT[k] ? [VAT[k][0], r2((sum * VAT[k][1]) / VAT[k][2])] : ["Без НДС", sum]));
}

/**
 * Чеки счёта для письма: у двух юрлиц — два, у каждого свой продавец.
 * [{ fiscal, seller, items, total, payments, vat, fn, fd, fp, qr, url, … }]
 */
function receiptsOf(session, { profile = {}, integrations = {}, loyalty = {}, tz = "Europe/Moscow" } = {}) {
  const closed = msOf(session.closedAt) || Date.now();
  const k2 = integrations.kassa2 && typeof integrations.kassa2 === "object" ? integrations.kassa2 : {};
  const address = line(profile.address || profile.sellerAddress, 300);
  const main = { name: line(profile.sellerName, 160), inn: line(profile.sellerInn || integrations.kassaInn, 12), address, place: line(integrations.kassaPaymentAddress, 160), sno: SNO[integrations.kassaSno] || "" };
  const second = { name: line(k2.name, 160), inn: line(k2.inn || k2.kassaInn, 12), address, place: line(k2.paymentAddress || k2.kassaPaymentAddress, 160), sno: SNO[k2.sno || k2.kassaSno] || "" };
  const results = session.fiscalResult && typeof session.fiscalResult === "object" ? session.fiscalResult : {};
  const sent = [session.fiscalReceipt, ...(Array.isArray(session.fiscalReceiptMore) ? session.fiscalReceiptMore : [])].filter((r) => r && Array.isArray(r.items) && r.items.length);

  if (session.fiscalReceiptPrinted && sent.length) {
    return sent.map((r) => {
      const f = results[r.entity === "2" ? "second" : "main"] || {};
      const items = r.items.map((i) => ({ name: line(i.name), qty: Number(i.quantity) || 0, unit: UNIT[i.unit] || "", price: r2(i.price), sum: r2((Number(i.price) || 0) * (Number(i.quantity) || 0)), vat: i.vat, marked: !!i.markingCode }));
      const total = r2(items.reduce((a, i) => a + i.sum, 0));
      // Время — по часам кассы: другая минута в QR — и ФНС чек не найдёт.
      const own = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})$/.exec(f.t || "");
      const at = own ? { date: `${own[3]}.${own[2]}.${own[1]}`, time: `${own[4]}:${own[5]}`, t: own[0] } : clock(Number(f.at) || closed, tz);
      const [fn, fd, fp] = [line(f.fn, 20), line(f.fd, 12), line(f.fp, 12)];
      const full = !!(fn && fd && fp);
      return {
        fiscal: full, pending: !full, seller: r.entity === "2" ? second : main, items, total, at, cashier: line(r.cashier, 80),
        payments: (r.payments || []).filter((p) => Number(p.amount) > 0.004).map((p) => [PAY[p.type] || PAY.other, r2(p.amount)]),
        vat: vatOf(items), fn, fd, fp, url: /^https:\/\/[^\s"<>]+$/.test(f.url || "") ? f.url : "",
        qr: full ? `t=${at.t}&s=${total.toFixed(2)}&fn=${fn}&i=${fd}&fp=${fp}&n=1` : "",
      };
    });
  }

  // Кассового чека нет — счёт по позициям, со скидкой отдельной строкой.
  const items = (session.orderItems || []).filter((i) => i && Number(i.qty) > 0).map((i) => {
    const price = r2(i.price); // добавки уже в цене строки
    const mods = (Array.isArray(i.mods) ? i.mods : []).map((m) => line(m, 60)).filter(Boolean);
    return { name: line([i.name, ...mods].join(", ")), qty: Number(i.qty) || 0, unit: "", price, sum: r2(price * (Number(i.qty) || 0)) };
  });
  const full = r2(items.reduce((a, i) => a + i.sum, 0));
  const total = sessionBill(session, loyalty.excludeTobaccoFromPromo !== false);
  const paid = [["Наличными", session.paymentCash], ["Картой", r2((Number(session.paymentCard) || 0) + (Number(session.paymentTerminal) || 0))], ["Через агрегатор", session.paymentAggregator],
    ["С депозита", session.paymentDeposit], ["В долг", session.paymentDebt], ["Бонусы и за счёт заведения", session.paymentComp]]
    .filter(([, v]) => Number(v) > 0.004).map(([n, v]) => [n, r2(v)]);
  // Остальное гость внёс раньше: онлайн или предоплатой брони.
  const before = r2(total - paid.reduce((a, [, v]) => a + v, 0));
  if (before > 0.004 && Number(session.guestPaidTotal) > 0.004) paid.push(["Оплачено раньше", before]);
  return [{ fiscal: false, pending: !!session.fiscalReceiptPrinted, seller: main, items, total, discount: r2(full - total) > 0.004 ? r2(full - total) : 0,
    at: clock(closed, tz), cashier: "", payments: paid, vat: [], fn: "", fd: "", fp: "", url: "", qr: "" }];
}

const title = (r) => (r.fiscal ? "Кассовый чек" : r.pending ? "Счёт оплачен" : "Счёт");
const qtyText = (i) => `${String(Math.round(i.qty * 1000) / 1000).replace(".", ",")}${i.unit ? ` ${i.unit}` : ""}`;

/** Письмо: { subject, text, html, attachments }. */
function receiptLetter(venue, table, receipts) {
  const attachments = [];
  const name = line(venue, 80) || "Заведение";
  const sum = r2(receipts.reduce((a, r) => a + r.total, 0));
  const word = receipts.every((r) => r.fiscal) ? (receipts.length > 1 ? "Кассовые чеки" : "Кассовый чек") : "Счёт";
  const row = (l, v, o = "") => `<tr><td style="padding:3px 0;color:#6B6358;font-size:13px;${o}">${esc(l)}</td><td align="right" style="padding:3px 0 3px 12px;font-size:13px;white-space:nowrap;${o}">${esc(v)}</td></tr>`;
  const rule = '<tr><td colspan="2" style="padding:12px 0"><div style="border-top:1px dashed #CFC6B8;font-size:0;line-height:0">&nbsp;</div></td></tr>';
  const cards = receipts.map((r, n) => {
    if (r.qr) attachments.push({ filename: `qr-${n + 1}.png`, content: qrPng(r.qr), contentType: "image/png", cid: `qr${n + 1}@zalpos.ru`, contentDisposition: "inline" });
    const rows = r.items.map((i) => `<tr><td style="padding:7px 0 0;font-size:15px;line-height:1.35" colspan="2">${esc(i.name)}${i.marked ? ' <span style="color:#6B6358;font-size:12px">[М+]</span>' : ""}</td></tr>
<tr><td style="padding:1px 0 0;color:#6B6358;font-size:13px">${qtyText(i)} × ${money(i.price)}</td><td align="right" style="padding:1px 0 0 12px;font-size:15px;white-space:nowrap">${money(i.sum)}</td></tr>`).join("");
    const s = r.seller;
    const head = [s.name, s.inn ? `ИНН ${s.inn}` : "", s.address].filter(Boolean);
    const req = [["Дата и время", `${r.at.date} ${r.at.time}`], ["Стол", line(table, 60)], ["Кассир", r.cashier], ["Система налогообложения", r.fiscal || r.pending ? s.sno : ""], ["Место расчётов", r.fiscal ? s.place : ""],
      ["ФН №", r.fn], ["ФД №", r.fd], ["ФПД", r.fp]].filter(([, v]) => v);
    return `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#FFFFFF;border:1px solid #E6DED1;border-radius:18px;margin:0 0 16px"><tr><td style="padding:26px 24px">
<div style="text-align:center;font-size:20px;font-weight:700;line-height:1.25">${esc(name)}</div>
${head.length ? `<div style="text-align:center;color:#6B6358;font-size:13px;line-height:1.5;padding-top:6px">${head.map(esc).join("<br>")}</div>` : ""}
<div style="text-align:center;font-size:15px;font-weight:700;padding-top:16px">${title(r)}${r.fiscal ? ". Приход" : ""}</div>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin-top:8px">${rows}${rule}
${r.discount ? row("Скидка", `−${money(r.discount)}`) : ""}
<tr><td style="font-size:20px;font-weight:700">Итого</td><td align="right" style="font-size:24px;font-weight:700;white-space:nowrap;padding-left:12px">${money(r.total)}&nbsp;₽</td></tr>
<tr><td colspan="2" style="height:8px;font-size:0;line-height:0">&nbsp;</td></tr>
${r.payments.map(([l, v]) => row(l, money(v))).join("")}${r.vat.map(([l, v]) => row(l === "Без НДС" ? "Сумма без НДС" : `В том числе ${l}`, money(v))).join("")}${rule}
${req.map(([l, v]) => row(l, v)).join("")}</table>
${r.qr ? `<div style="text-align:center;padding-top:18px"><img src="cid:qr${n + 1}@zalpos.ru" width="168" height="168" alt="QR-код чека" style="display:inline-block;border:0"><div style="color:#6B6358;font-size:12px;line-height:1.5;padding-top:6px">Проверить чек: приложение ФНС «Проверка чеков»</div></div>` : ""}
${r.url ? `<div style="text-align:center;padding-top:12px"><a href="${esc(r.url)}" style="color:#7A5320;font-size:14px">Чек у оператора фискальных данных</a></div>` : ""}
${r.fiscal ? "" : `<div style="color:#6B6358;font-size:12px;line-height:1.5;padding-top:16px;text-align:center">${r.pending ? "Кассовый чек принят онлайн-кассой заведения. Его реквизиты появятся у оператора фискальных данных." : "Это не кассовый чек. Кассовый чек выдаёт заведение."}</div>`}
</td></tr></table>`;
  }).join("");
  const html = `<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light"><title>${esc(word)}</title></head>
<body style="margin:0;background:#F3EEE6;color:#1B1713;font-family:-apple-system,'Segoe UI',Roboto,Arial,sans-serif"><table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:440px"><tr><td>${cards}
<div style="color:#6B6358;font-size:12px;line-height:1.55;text-align:center;padding:4px 12px">Письмо пришло, потому что вы указали эту почту для чеков в заведении «${esc(name)}». Больше не присылать: уберите почту в профиле приложения или на странице заведения.</div>
</td></tr></table></td></tr></table></body></html>`;
  const text = receipts.map((r) => [name, r.seller.name, r.seller.inn && `ИНН ${r.seller.inn}`, r.seller.address, "", `${title(r)}${r.fiscal ? ". Приход" : ""}`,
    ...r.items.map((i) => `${i.name}: ${qtyText(i)} × ${money(i.price)} = ${money(i.sum)}`), r.discount ? `Скидка: −${money(r.discount)}` : "", `ИТОГО: ${money(r.total)} ₽`,
    ...r.payments.map(([l, v]) => `${l}: ${money(v)}`), ...r.vat.map(([l, v]) => `${l}: ${money(v)}`), `${r.at.date} ${r.at.time}`,
    r.fiscal ? `ФН ${r.fn}, ФД ${r.fd}, ФПД ${r.fp}` : r.pending ? "Кассовый чек принят онлайн-кассой заведения." : "Это не кассовый чек.", r.url].filter((x) => x !== "" && x != null && x !== false).join("\n")).join("\n\n");
  return { subject: `${word} на ${money(sum)} ₽, ${name}`, text, html, attachments };
}

function createGuestReceipts({ db, admin, pii, mailerOf, isOperational = async () => true, now = Date.now, dayLimit = Number(process.env.RECEIPT_MAILS_PER_DAY) || 250, gapMs = 0, alarm = async () => {} }) {
  const ts = () => admin.firestore.FieldValue.serverTimestamp();
  // Ящики независимы: { day, sent, checks, pausedUntil, line, told }.
  const boxes = new Map();
  const busy = new Set();
  let stop = null;

  /** Счётчик ящика за сегодня: у почтовых служб свои пределы на день. */
  function boxOf(key) {
    const day = new Date(now()).toISOString().slice(0, 10);
    let b = boxes.get(key);
    if (!b) boxes.set(key, b = { day, sent: 0, checks: new Map(), pausedUntil: 0, line: Promise.resolve(), told: "" });
    if (b.day !== day) Object.assign(b, { day, sent: 0, checks: new Map() });
    return b;
  }
  /** Письма по одному, с промежутком: пачка разом похожа на рассылку. */
  const inLine = (b, fn) => {
    const job = b.line.then(fn);
    b.line = job.catch(() => {}).then(() => gapMs && new Promise((ok) => setTimeout(ok, gapMs)));
    return job;
  };
  const tell = (tid, b, key, text) => { if (b.told !== key) { b.told = key; Promise.resolve(alarm(tid, text)).catch(() => {}); } };

  /** Куда: почта, которую назвали кассиру, иначе — из профиля гостя. */
  async function addressOf(tid, sid, session) {
    const uid = String(session.loyaltyClientUid || session.clientUid || "");
    const found = await pii.lookup(tid, [{ k: "session", id: sid }, ...(uid ? [{ k: "guest", id: uid }] : [])]);
    const typed = String(((found.get(`session:${sid}`) || {}).extra || {}).guestContact || session.guestContact || "").trim();
    const own = String((found.get(`guest:${uid}`) || {}).email || "").trim();
    return [typed, own].find((e) => e.length <= 120 && EMAIL.test(e)) || "";
  }

  /** Одна заявка. Возвращает итог: sent | wait | none | failed. */
  async function deliver(tid, sid, job) {
    const ref = db().doc(`tenants/${tid}/receiptMails/${sid}`);
    const done = async (status, extra = {}) => { await ref.set({ status, at: job.at || ts(), doneAt: ts(), ...extra }, { merge: true }); return status; };
    const age = now() - (msOf(job.at) || now());
    if (age > MAX_AGE_MS) return done("failed", { reason: "Не удалось отправить за трое суток" });
    if (Number(job.nextAt) > now()) return "wait";
    const [tenant, snap, profile, settings, loyalty, brand] = await Promise.all([
      db().doc(`tenants/${tid}`).get(), db().doc(`tenants/${tid}/sessions/${sid}`).get(), db().doc(`tenants/${tid}/meta/venueProfile`).get(),
      db().doc(`tenants/${tid}/settings/integrations`).get(), db().doc(`tenants/${tid}/settings/loyalty`).get(), db().doc(`tenants/${tid}/meta/branding`).get(),
    ]);
    const s = snap.exists ? snap.data() : null;
    // Счёт закрывала касса без связи — его запись приходит чуть позже заявки.
    if (!s || !msOf(s.closedAt)) return "wait";
    if (s.status !== "closed" || s.training === true || s.closedWithoutPayment === true) return done("none", { reason: "Счёт не оплачен" });
    const p = profile.exists ? profile.data() : {};
    if (p.receiptByEmail === false) return done("none", { reason: "Чеки на почту выключены" });
    if (!(await isOperational(tid))) return done("none", { reason: "Подписка не оплачена" });
    const data = receiptsOf(s, { profile: p, integrations: settings.exists ? settings.data() : {}, loyalty: loyalty.exists ? loyalty.data() : {}, tz: (tenant.exists && tenant.data().timezone) || "Europe/Moscow" });
    if (data.some((r) => r.pending) && age < WAIT_FISCAL_MS && now() - msOf(s.closedAt) < WAIT_FISCAL_MS) return "wait";
    const to = await addressOf(tid, sid, s);
    // Адрес, который назвали кассиру, касса пишет в справочник отдельно.
    if (!to) return age < 3 * 60000 ? "wait" : done("none", { reason: "Почта не указана" });
    const mailer = await mailerOf(tid);
    if (!mailer) return done("none", { reason: "Почта заведения не подключена" });
    const box = boxOf(mailer.key || tid);
    if (box.pausedUntil > now()) return "wait";
    if (box.sent >= dayLimit) {
      tell(tid, box, `limit:${box.day}`, `📧 Чеки гостям: за сегодня с почты заведения ушло ${box.sent} писем — это предел на день, остальные уйдут завтра.`);
      await ref.set({ nextAt: now() + 3600000 }, { merge: true });
      return "wait";
    }
    if ((box.checks.get(sid) || 0) >= REPEATS) return done("none", { reason: "Этот чек сегодня уже отправляли" });
    const b = brand.exists ? brand.data() : {};
    const venue = line(b.appName || p.name || (tenant.exists && tenant.data().name), 80);
    try {
      await inLine(box, () => mailer.send({ to, fromName: venue, ...receiptLetter(venue, s.tableName, data) }));
    } catch (e) {
      const tries = (Number(job.tries) || 0) + 1;
      console.error(`чек на почту: ${tid}: ${e && e.responseCode ? e.responseCode : (e && e.code) || "сбой"} (попытка ${tries})`);
      const rest = slowDown(e);
      if (rest) {
        // Не ошибка этого письма: ящик отдыхает, попытку не считаем.
        box.pausedUntil = now() + rest.ms;
        if (rest.text) tell(tid, box, `pause:${box.day}:${rest.ms}`, rest.text);
        await ref.set({ nextAt: box.pausedUntil }, { merge: true });
        return "wait";
      }
      // 5xx — такого ящика нет: повторять незачем.
      if (tries >= TRIES || (e && e.responseCode >= 500)) return done("failed", { reason: e && e.responseCode >= 500 ? "Почтовый сервер не принял адрес" : "Почта не ответила", tries });
      await ref.set({ tries, nextAt: now() + Math.min(3600000, 60000 * 4 ** tries) }, { merge: true });
      return "wait";
    }
    box.sent++;
    box.checks.set(sid, (box.checks.get(sid) || 0) + 1);
    return done("sent", { sentAt: ts(), fiscal: data.every((r) => r.fiscal) });
  }

  async function run(doc) {
    const [, tid, , sid] = doc.ref.path.split("/");
    const key = `${tid}/${sid}`;
    if (busy.has(key)) return "busy";
    busy.add(key);
    try {
      const fresh = await doc.ref.get();
      if (!fresh.exists || fresh.data().status !== "new") return "gone";
      return await deliver(tid, sid, fresh.data());
    } catch (e) {
      console.error(`чек на почту: ${tid}: ${(e && e.message) || e}`);
      return "error";
    } finally { busy.delete(key); }
  }

  const waiting = () => db().collectionGroup("receiptMails").where("status", "==", "new");
  async function sweep() {
    const snap = await waiting().get();
    const out = [];
    for (const d of snap.docs) out.push(await run(d));
    return out;
  }
  /** Новая заявка — сразу; ждущие касса или почта — раз в минуту. */
  function start() {
    if (stop) return;
    const off = waiting().onSnapshot((snap) => { for (const c of snap.docChanges()) if (c.type === "added") run(c.doc); }, (e) => console.error(`чек на почту: ${e && e.message}`));
    const timer = setInterval(() => sweep().catch((e) => console.error(`чек на почту: ${e && e.message}`)), 60000);
    timer.unref();
    stop = () => { off(); clearInterval(timer); stop = null; };
  }
  return { start, stop: () => stop && stop(), sweep, deliver };
}

module.exports = { createGuestReceipts, receiptsOf, receiptLetter, vatOf };
