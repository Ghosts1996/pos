"use strict";
// Чек гостю на почту (guest-receipt.js): кассовым чеком называем только
// пробитый (ФН, ФД, ФПД, QR), суммы сходятся до копейки, письмо одно, почта
// из справочника, вредный текст не выполняется.
const fs = require("fs");
const os = require("os");
const path = require("path");
const zlib = require("zlib");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "receipt-"));
Object.assign(process.env, {
  PORT: "8093", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "s.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "", TELEGRAM_SECRET_KEY: "receipt-secret-key-0123456789abcd",
});
const assert = require("assert/strict");
const server = require("./server.js");
const admin = require("firebase-admin");
const { createGuestReceipts, receiptsOf, receiptLetter } = require("./guest-receipt");
const store = server.localDataStore();
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const doc = (p) => store.doc(p);
const NB = (s) => s.replace(/\u00a0/g, " ");
const AT = Date.UTC(2026, 11, 26, 18, 7);

const FISCAL = {
  receiptId: "s1", cashier: "Мария", items: [
    { name: "Стейк рибай", price: 2890, quantity: 1, vat: "vat22", paymentObject: "commodity" },
    { name: "Сыр <b>весовой</b>", price: 1234.5, quantity: 0.35, vat: "vat10", unit: "kg", paymentObject: "commodity" },
    { name: "Лимонад", price: 99.99, quantity: 3, vat: "none", paymentObject: "commodity", markingCode: "0104" },
  ], payments: [{ type: "cash", amount: 1000 }, { type: "card", amount: 2622.05 }],
};
const PROFILE = { name: "Веранда", sellerName: "ООО «Ромашка»", sellerInn: "7700000001", address: "Санкт-Петербург, Невский 28" };
const base = { status: "closed", tableName: "Стол 4", closedAt: T(AT), orderItems: [{ name: "Борщ", price: 390, qty: 2, mods: ["Сметана"] }, { name: "Чай", price: 200, qty: 1 }] };

const tests = [];
const test = (n, f) => tests.push([n, f]);

test("пробитый чек: реквизиты, НДС, мера, строка QR для ФНС, сумма строк = итог", () => {
  const [r] = receiptsOf({ ...base, fiscalReceiptPrinted: true, fiscalReceipt: FISCAL, fiscalResult: { main: { fn: "7380440800000001", fd: "125", fp: "1234567890", at: AT } } },
    { profile: PROFILE, integrations: { kassaSno: "usn_income", kassaPaymentAddress: "kafe.ru" } });
  assert.equal(r.fiscal, true);
  const [k] = receiptsOf({ ...base, fiscalReceiptPrinted: true, fiscalReceipt: FISCAL, fiscalResult: { main: { fn: "1", fd: "2", fp: "3", at: AT, t: "20261226T2059" } } }, {});
  assert.deepEqual([k.qr.slice(0, 15), k.at.time], ["t=20261226T2059", "20:59"], "время — по часам кассы");
  assert.equal(r.total, 3622.05);
  assert.equal(r.total, r.payments.reduce((a, [, v]) => a + v, 0));
  assert.deepEqual(r.vat, [["НДС 22%", 521.15], ["НДС 10%", 39.28], ["Без НДС", 299.97]]);
  assert.equal(r.qr, "t=20261226T2107&s=3622.05&fn=7380440800000001&i=125&fp=1234567890&n=1");
  const l = receiptLetter("Веранда", "Стол 4", [r]);
  const text = NB(l.text);
  assert.equal(NB(l.subject), "Кассовый чек на 3 622,05 ₽, Веранда");
  for (const x of ["ООО «Ромашка»", "ИНН 7700000001", "Невский 28", "0,35 кг × 1 234,50 = 432,08", "ФН 7380440800000001, ФД 125, ФПД 1234567890", "26.12.2026 21:07"]) assert.ok(text.includes(x), x);
  for (const x of ["Мария", "УСН доход", "[М+]", "cid:qr1@zalpos.ru", "Кассовый чек. Приход"]) assert.ok(l.html.includes(x), x);
  assert.ok(!l.html.includes("<b>весовой"), "чужая разметка не выполняется");
  assert.ok(!/не кассовый чек/i.test(l.html));
  const png = l.attachments[0].content;
  assert.equal(png.subarray(1, 4).toString(), "PNG");
  const w = png.readUInt32BE(16), data = zlib.inflateSync(png.subarray(41, 41 + png.readUInt32BE(33)));
  assert.equal(data.length, (w + 1) * w, "картинка целая");
});

test("чека на кассе нет — «Счёт», а не кассовый чек; скидка и оплаты сходятся", () => {
  const [r] = receiptsOf({ ...base, discountPercent: 10, paymentCash: 500, paymentTerminal: 382 }, { profile: PROFILE });
  assert.equal(r.fiscal, false);
  assert.deepEqual([r.total, r.discount], [882, 98]);
  assert.equal(r.payments.reduce((a, [, v]) => a + v, 0), 882);
  const l = receiptLetter("Веранда", "Стол 4", [r]);
  assert.match(NB(l.subject), /^Счёт на 882,00 ₽/);
  assert.ok(l.html.includes("Это не кассовый чек") && l.html.includes("Борщ, Сметана") && !l.attachments.length);
  const [p] = receiptsOf({ ...base, guestPaidTotal: 980 }, {});
  assert.deepEqual(p.payments, [["Оплачено раньше", 980]]);
});

test("два юрлица: два чека, у каждого свой продавец и QR", () => {
  const rs = receiptsOf({ ...base, fiscalReceiptPrinted: true, fiscalReceipt: FISCAL, fiscalReceiptMore: [{ ...FISCAL, entity: "2" }],
    fiscalResult: { main: { fn: "1", fd: "2", fp: "3" }, second: { fn: "4", fd: "5", fp: "6" } } }, { profile: PROFILE, integrations: { kassa2: { name: "ИП Второй", kassaInn: "151200000001", kassaSno: "patent" } } });
  assert.deepEqual(rs.map((r) => [r.seller.inn, r.fn, r.seller.sno]), [["7700000001", "1", ""], ["151200000001", "4", "Патент"]]);
  assert.equal(receiptLetter("В", "1", rs).attachments.length, 2);
});

test("вредный текст в названии, ссылке и теме письма", () => {
  const [r] = receiptsOf({ ...base, fiscalReceiptPrinted: true, fiscalReceipt: FISCAL, fiscalResult: { main: { fn: "1", fd: "2", fp: "3", url: "javascript:alert(1)" } } }, {});
  assert.equal(r.url, "");
  const l = receiptLetter('<script>x</script>\r\nBcc: a@b.ru', '"><img onerror=1>', [r]);
  assert.ok(!/[\r\n]/.test(l.subject) && !l.html.includes("<script>") && !l.html.includes("<img onerror"));
});

let clock = Date.now();
const people = new Map();
const outbox = [];
let mail = async (m) => { outbox.push(m); };
const api = createGuestReceipts({ db: () => store, admin, now: () => clock, mailerOf: async (t) => (t === "nomail" ? null : { key: `t_${t}`, send: (m) => mail(m) }),
  isOperational: async (t) => t !== "debt", pii: { lookup: async (tid, refs) => new Map(refs.map((r) => [`${r.k}:${r.id}`, people.get(`${tid}/${r.k}/${r.id}`)]).filter(([, v]) => v)) } });
const ask = async (tid, sid, session, more = {}) => {
  await doc(`tenants/${tid}`).set({ name: "Веранда", timezone: "Europe/Moscow" });
  await doc(`tenants/${tid}/sessions/${sid}`).set({ ...base, closedAt: T(clock), paymentCash: 980, ...session });
  await doc(`tenants/${tid}/receiptMails/${sid}`).set({ status: "new", at: T(clock), ...more });
};
const job = async (tid, sid) => (await doc(`tenants/${tid}/receiptMails/${sid}`).get()).data();

test("почта из профиля гостя; одно письмо; адреса в базе нет; названная кассиру — главнее", async () => {
  people.set("a/guest/g1", { email: "anna@mail.ru" });
  await ask("a", "s1", { loyaltyClientUid: "g1" });
  assert.deepEqual(await api.sweep(), ["sent"]);
  assert.deepEqual(await api.sweep(), [], "второй раз не уходит");
  assert.deepEqual([outbox.length, outbox[0].to, outbox[0].fromName], [1, "anna@mail.ru", "Веранда"]);
  assert.ok(!JSON.stringify(await job("a", "s1")).includes("@"));
  people.set("a/session/s2", { extra: { guestContact: "work@firma.ru" } });
  await ask("a", "s2", { loyaltyClientUid: "g1" });
  await api.sweep();
  assert.equal(outbox[1].to, "work@firma.ru");
  people.set("a/session/s3", { extra: { guestContact: "+7 900 000-00-00" } });
  await ask("a", "s3", {});
  assert.deepEqual(await api.sweep(), ["wait"], "адрес может доехать чуть позже");
  clock += 4 * 60000;
  assert.deepEqual([await api.sweep(), (await job("a", "s3")).status], [["none"], "none"], "вместо почты телефон — не шлём");
});

test("касса ещё пробивает чек — ждём; пробила — уходит кассовый; не дождались — без слов «кассовый чек»", async () => {
  outbox.length = 0;
  await ask("a", "f1", { loyaltyClientUid: "g1", fiscalReceiptPrinted: true, fiscalReceipt: FISCAL });
  assert.deepEqual(await api.sweep(), ["wait"]);
  await doc("tenants/a/sessions/f1").update({ fiscalResult: { main: { fn: "1", fd: "2", fp: "3" } } });
  assert.deepEqual(await api.sweep(), ["sent"]);
  assert.match(outbox[0].subject, /^Кассовый чек/);
  await ask("a", "f2", { loyaltyClientUid: "g1", fiscalReceiptPrinted: true, fiscalReceipt: FISCAL });
  clock += 11 * 60000;
  assert.deepEqual(await api.sweep(), ["sent"]);
  assert.match(outbox[1].subject, /^Счёт/);
});

test("учебный, без оплаты, отменённый, выключено, подписка не оплачена — писем нет", async () => {
  outbox.length = 0;
  await ask("a", "n1", { loyaltyClientUid: "g1", training: true });
  await ask("a", "n2", { loyaltyClientUid: "g1", closedWithoutPayment: true });
  await ask("a", "n3", { loyaltyClientUid: "g1", status: "cancelled" });
  people.set("debt/guest/g1", { email: "anna@mail.ru" });
  await ask("debt", "n4", { loyaltyClientUid: "g1" });
  people.set("off/guest/g1", { email: "anna@mail.ru" });
  await doc("tenants/off/meta/venueProfile").set({ receiptByEmail: false });
  await ask("off", "n5", { loyaltyClientUid: "g1" });
  people.set("nomail/guest/g1", { email: "anna@mail.ru" });
  await ask("nomail", "n6", { loyaltyClientUid: "g1" });
  assert.deepEqual(await api.sweep(), ["none", "none", "none", "none", "none", "none"]);
  assert.equal((await job("nomail", "n6")).reason, "Почта заведения не подключена");
  assert.equal(outbox.length, 0);
});

test("почта молчит — повтор позже, не вечно; ящика нет — сразу стоп; счёт ещё не доехал — ждём", async () => {
  outbox.length = 0;
  mail = async () => { throw Object.assign(new Error("t"), { code: "ETIMEDOUT" }); };
  await ask("a", "r1", { loyaltyClientUid: "g1" });
  assert.deepEqual(await api.sweep(), ["wait"]);
  assert.deepEqual(await api.sweep(), ["wait"], "раньше срока не дёргаем");
  assert.equal((await job("a", "r1")).tries, 1);
  for (let i = 0; i < 6; i++) { clock += 3700000; await api.sweep(); }
  assert.deepEqual([(await job("a", "r1")).status, (await job("a", "r1")).tries], ["failed", 5]);
  mail = async () => { throw Object.assign(new Error("no user"), { responseCode: 550 }); };
  await ask("a", "r2", { loyaltyClientUid: "g1" });
  assert.deepEqual(await api.sweep(), ["failed"]);
  await doc("tenants/a/receiptMails/r3").set({ status: "new", at: T(clock) });
  assert.deepEqual(await api.sweep(), ["wait"]);
  clock += 4 * 86400000;
  assert.deepEqual(await api.sweep(), ["failed"]);
});

test("почта просит притормозить — пауза для чеков этого заведения, письмо не теряется; дневной предел и повторы одного чека", async () => {
  outbox.length = 0;
  const said = [];
  const own = createGuestReceipts({ db: () => store, admin, now: () => clock, mailerOf: async (t) => (t === "nomail" ? null : { key: `t_${t}`, send: (m) => mail(m) }), pii: { lookup: async () => new Map([["guest:g1", { email: "anna@mail.ru" }]]) }, dayLimit: 4, alarm: (tid, t) => said.push(`${tid}: ${t}`) });
  mail = async () => { throw Object.assign(new Error("x"), { responseCode: 550, response: "550 5.7.1 looks like spam" }); };
  await ask("a", "p1", { loyaltyClientUid: "g1" });
  assert.deepEqual(await own.sweep(), ["wait"]);
  assert.equal((await job("a", "p1")).tries, undefined, "это не вина письма — попытка не сгорает");
  mail = async (m) => { outbox.push(m); };
  await ask("a", "p2", { loyaltyClientUid: "g1" });
  assert.deepEqual([...new Set(await own.sweep())], ["wait"], "пауза — для всех чеков");
  clock += 6 * 3600000 + 1000;
  await own.sweep();
  assert.equal(outbox.length, 2);
  assert.ok(said[0].startsWith("a: "), "владельцу этого заведения, а не администраторам платформы");
  for (let i = 0; i < 4; i++) { await doc("tenants/a/receiptMails/p1").set({ status: "new", at: T(clock) }); await own.sweep(); }
  assert.equal(outbox.length, 4, "один чек — три раза в день, а всего — не больше предела");
  await ask("a", "p3", { loyaltyClientUid: "g1" });
  assert.deepEqual((await own.sweep()).slice(-1), ["wait"], "сверх предела — завтра");
  assert.equal(said.length, 2, said.join(" | "));
});

(async () => {
  for (const [n, f] of tests) { await f(); console.log("✓", n); }
  console.log(`guest-receipt: ${tests.length} из ${tests.length}`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
