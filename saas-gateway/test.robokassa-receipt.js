"use strict";
// Состав чека Робокассы (Receipt): без него Робокасса не регистрирует доход
// самозанятого в «Мой налог» и пишет «Вы не передали нам состав чека».
// Проверяем: чек передаётся всегда, сумма = OutSum, tax none, без sno,
// название без кавычек и не длиннее 128, подпись Login:OutSum:InvId:Receipt:Пароль1.
const fs = require("fs");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "rkreceipt-"));
Object.assign(process.env, {
  PORT: "8097", DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: "rkreceipt-secret-key-0123456789abcd",
  ROBOKASSA_LOGIN: "shop1", ROBOKASSA_PASSWORD1: "pass1", ROBOKASSA_PASSWORD2: "pass2",
});
delete process.env.ROBOKASSA_RECEIPTS; delete process.env.ROBOKASSA_SNO; delete process.env.ROBOKASSA_TAX;
const assert = require("assert/strict");
const { robokassaReceipt, robokassaPaymentUrl } = require("./server.js");

const enc = robokassaReceipt("Подписка на ПО ZalPOS — тариф «Старт» (1 месяц) \"<x>\"", 1790);
assert.ok(enc, "чек передаётся по умолчанию (самозанятому он нужен)");
const r = JSON.parse(decodeURIComponent(enc));
assert.equal(r.sno, undefined, "самозанятому sno не передаём");
assert.equal(r.items.length, 1);
const it = r.items[0];
assert.equal(it.sum, 1790); assert.equal(it.quantity, 1);
assert.equal(it.tax, "none"); assert.equal(it.payment_method, "full_payment"); assert.equal(it.payment_object, "service");
assert.ok(!/[«»"<>]/.test(it.name), "в названии нет кавычек и спецсимволов: " + it.name);
assert.ok(it.name.startsWith("Подписка на ПО ZalPOS — тариф Старт (1 месяц)"), it.name);
assert.ok(robokassaReceipt("x".repeat(300), 10).length > 0);
assert.ok(JSON.parse(decodeURIComponent(robokassaReceipt("я".repeat(300), 10))).items[0].name.length <= 128);
assert.equal(JSON.parse(decodeURIComponent(robokassaReceipt("Тариф", 1234.5))).items[0].sum, 1234.5, "копейки сохраняются");
assert.equal(robokassaReceipt("Тариф", 0), null, "нулевая сумма — без чека");
process.env.ROBOKASSA_RECEIPTS = "0";
assert.equal(robokassaReceipt("Тариф", 100), null, "ROBOKASSA_RECEIPTS=0 выключает");
delete process.env.ROBOKASSA_RECEIPTS;

// Ссылка: Receipt в подписи (закодирован один раз), в ссылке — дважды.
const receipt = robokassaReceipt("Подписка на ПО ZalPOS — тариф Бизнес (1 год)", 24790);
const url = new URL(robokassaPaymentUrl({ invId: 100025, outSum: "24790.00", description: "ZalPOS", email: "a@b.ru", recurring: false, receipt }));
assert.equal(url.searchParams.get("Receipt"), receipt, "после одного раскодирования — тот же Receipt, что в подписи");
const md5 = (s) => crypto.createHash("md5").update(s, "utf8").digest("hex");
assert.equal(url.searchParams.get("SignatureValue"), md5(`shop1:24790.00:100025:${receipt}:pass1`));
assert.equal(JSON.parse(decodeURIComponent(url.searchParams.get("Receipt"))).items[0].sum, Number(url.searchParams.get("OutSum")), "сумма чека = OutSum");
console.log("robokassa-receipt: все проверки прошли");
process.exit(0);
