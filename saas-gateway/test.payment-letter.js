"use strict";
// Письмо «Оплата получена» (auth-email.paymentReceiptLetter): поля, реквизиты, экранирование.
const assert = require("node:assert");
const { paymentReceiptLetter } = require("./auth-email");

const l = paymentReceiptLetter({
  venueName: "Кафе <script>", planName: "Старт", periodLabel: "1 месяц", amount: 1790.5,
  paidAt: "20 декабря 2026, 15:36 (МСК)", paidUntil: "20 января 2027", invoiceNo: "100024",
  method: "Банковская карта или СБП (Робокасса)",
  seller: { fullName: "ИП Тестов Т. Т.", inn: "151211052290", ogrnip: "326150000028364", address: "г. Город", email: "a@b.ru", taxRegime: "npd" },
});
assert.match(l.subject, /Оплата получена: 1\s790,5 ₽/);
for (const s of ["Старт", "1 месяц", "20 января 2027", "100024", "151211052290", "ОГРНИП", "Налог на профессиональный доход", "a@b.ru", "не кассовый чек"]) {
  assert.ok(l.html.includes(s), `в письме: ${s}`);
  assert.ok(l.text.includes(s), `в тексте: ${s}`);
}
assert.ok(!l.html.includes("<script>"), "название заведения экранировано");
assert.ok(l.html.includes("&lt;script&gt;"));
// Без реквизитов и периода — письмо всё равно собирается, без пустых строк.
const m = paymentReceiptLetter({ planName: "Сеть", amount: 7070, paidAt: "сегодня" });
assert.ok(!m.html.includes("Реквизиты продавца"));
assert.ok(!m.text.includes("ИНН"));
assert.ok(m.html.includes("7 070") || m.html.includes("7\u00a0070"));
console.log("payment-letter: ok");
