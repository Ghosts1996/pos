"use strict";
// Банковская выписка (bank.js): разбор «1С: клиент-банк», виды операций,
// без повторов, права; суммы — в налоги и бухгалтерию без двойного счёта.
const assert = require("assert/strict");
const admin = require("firebase-admin");
const B = require("./bank");
const { createLocalDb } = require("./local-db");
const { HttpError } = require("./test-helpers");
const F = require("./finance");
const L = require("./ledger");

const ACC = "40702810900000012345";
const doc = (f) => ["СекцияДокумент=Платежное поручение", ...Object.entries(f).map(([k, v]) => `${k}=${v}`), "КонецДокумента"].join("\r\n");
const file = (docs) => ["1CClientBankExchange", "ВерсияФормата=1.03", "Кодировка=Windows", `РасчСчет=${ACC}`, ...docs, "КонецФайла"].join("\r\n");
const STATEMENT = file([
  doc({ Номер: "11", Дата: "05.12.2026", Сумма: "150000.00", ПлательщикСчет: ACC, ДатаСписано: "05.12.2026", Получатель1: "ООО Аренда-Плюс", ПолучательИНН: "7701234567", ПолучательСчет: "40702810000000000001", НазначениеПлатежа: "Оплата аренды помещения за декабрь" }),
  doc({ Номер: "12", Дата: "06.12.2026", Сумма: "80000.00", ПлательщикСчет: ACC, ДатаСписано: "06.12.2026", Получатель1: "ООО Ферма", ПолучательИНН: "7702222222", ПолучательСчет: "40702810000000000002", НазначениеПлатежа: "Оплата по счету 55 за продукты, НДС не облагается" }),
  doc({ Номер: "13", Дата: "07.12.2026", Сумма: "45000.00", ПлательщикСчет: ACC, ДатаСписано: "07.12.2026", Получатель1: "Казначейство России (ФНС России)", ПолучательИНН: "7727406020", ПолучательСчет: "03100643000000018500", НазначениеПлатежа: "Единый налоговый платеж" }),
  doc({ Номер: "901", Дата: "08.12.2026", Сумма: "250000.00", ПлательщикСчет: "30233810000000000001", ПолучательСчет: ACC, ДатаПоступило: "08.12.2026", Плательщик1: "ПАО Банк", ПлательщикИНН: "7707083893", НазначениеПлатежа: "Возмещение по операциям эквайринга за 07.12.2026" }),
  doc({ Номер: "902", Дата: "09.12.2026", Сумма: "30000.00", ПлательщикСчет: "40702810000000000003", ПолучательСчет: ACC, ДатаПоступило: "09.12.2026", Плательщик1: "ООО Субарендатор", ПлательщикИНН: "7703333333", НазначениеПлатежа: "Субаренда части помещения, декабрь" }),
  doc({ Номер: "14", Дата: "10.12.2026", Сумма: "990.00", ПлательщикСчет: ACC, ДатаСписано: "10.12.2026", Получатель1: "ПАО Банк", ПолучательИНН: "7707083893", ПолучательСчет: "70601810000000000001", НазначениеПлатежа: "Комиссия за ведение счета за ноябрь" }),
  doc({ Номер: "x", Сумма: "-5", ПлательщикСчет: ACC, ДатаСписано: "10.12.2026" }),
]);

(async () => {
  // Разбор и виды
  assert.throws(() => B.parse1C("Не выписка"), /клиент-банк/);
  const p = B.parse1C(STATEMENT);
  assert.equal(p.account, ACC);
  const rows = p.ops.map((d) => B.normalize(d, p.account)).filter(Boolean);
  assert.equal(rows.length, 6, "отрицательная сумма отброшена");
  const cats = rows.map((r) => B.guessCategory(r));
  // Субаренда — входящая: прочий доход; аренда — исходящая.
  assert.deepEqual(cats, ["rent", "supplier", "taxes", "card", "income", "bank_fee"]);
  assert.equal(B.guessCategory({ dir: "in", purpose: "Перевод собственных средств", who: "", inn: "" }), "own_in");
  // Выручка по картам и СБП уже в кассе: в «прочий доход» (и в налог второй раз) не идёт.
  for (const purpose of ["Перевод по Системе быстрых платежей", "Зачисление средств по операциям с банковскими картами", "Перевод средств по договору № 7000 от 01.02.2026 по Реестру Операций от 24.12.2026. Сумма комиссии 12 руб."]) {
    assert.equal(B.guessCategory({ dir: "in", purpose, who: "", inn: "" }), "card", purpose);
  }
  assert.equal(B.guessCategory({ dir: "out", purpose: "Заработная плата за ноябрь по реестру", who: "", inn: "1", amount: 100 }), "salary");
  assert.equal(B.guessCategory({ dir: "in", purpose: "Выплата по заказам Яндекс Еда", who: "", inn: "" }), "agg");

  // Налоги и бухгалтерия: аренда, уже вписанная вручную, второй раз не идёт.
  const m = B.bankMonth(rows.map((r, i) => ({ ...r, category: cats[i] })), [{ category: "Аренда", amount: 150000 }]);
  assert.equal(m.taxIncome, 30000, "в доход — только субаренда, не эквайринг");
  assert.equal(m.taxExpense, 80000 + 990, "поставщик и комиссия; аренда уже в «Прибыли и деньгах»");
  assert.ok(!m.postings.some((x) => x.debit === "44" && x.amount === 150000), "аренда не задвоена");
  assert.ok(m.postings.some((x) => x.debit === "68" && x.amount === 45000), "ЕНП Дт 68 Кт 51");
  assert.ok(m.postings.some((x) => x.debit === "60" && x.credit === "51"));
  assert.ok(!m.postings.some((x) => x.amount === 250000), "эквайринг уже в выручке кассы");

  // Сервер: права, импорт, повтор без дублей, смена вида, удаление.
  const store = createLocalDb({ admin });
  const roles = { t1_owner: "owner", t1_mgr: "manager" };
  const base = {
    db: () => store, admin, now: () => Date.UTC(2026, 11, 20), HttpError,
    verifyAuth: async (req) => ({ uid: req.uid }), parseJsonBody: async (req) => req.body || {},
    sendJson: (res, code, obj) => { res.code = code; res.body = obj; },
    requireTenantRole: async (tid, uid, r) => { if (!r.includes(roles[`${tid}_${uid}`])) throw new HttpError(403, "Недостаточно прав"); },
  };
  const bank = B.createBank(base);
  const call = async (uid, body, tid = "t1") => {
    const res = {};
    try { await bank.handle({ uid, body: { tenantId: tid, ...body } }, res); } catch (e) { res.code = e.status || 500; res.body = { error: e.message }; }
    return res;
  };
  await store.collection("tenants").doc("t1").set({ name: "Кафе", status: "active", timezone: "Europe/Moscow" });
  assert.equal((await call("mgr", { action: "import", text: STATEMENT })).code, 403);
  assert.equal((await call("owner", { action: "import", text: "мусор" })).code, 400);
  let r = await call("owner", { action: "import", text: STATEMENT });
  assert.equal(r.code, 200, JSON.stringify(r.body));
  assert.equal(r.body.added, 6);
  assert.equal(r.body.account, "…2345", "счёт — только последние цифры");
  r = await call("owner", { action: "import", text: STATEMENT });
  assert.equal(r.body.added, 0);
  assert.equal(r.body.same, 6, "повтор той же выписки не задваивает");
  r = await call("owner", { action: "list", month: "2026-12" });
  assert.equal(r.body.ops.length, 6);
  const sup = r.body.ops.find((o) => o.amount === 80000);
  assert.equal((await call("owner", { action: "category", id: sup.id, category: "income" })).code, 400, "вид прихода к расходу — нельзя");
  const rc = await call("owner", { action: "category", id: sup.id, category: "repair" });
  assert.equal(rc.code, 200, JSON.stringify(rc.body));
  r = await call("owner", { action: "list", month: "2026-12" });
  assert.equal(r.body.ops.find((o) => o.id === sup.id).category, "repair");

  // Бухгалтерия декабря с выпиской: баланс сходится, ЕНП и поставщик проведены.
  const fin = F.createFinance(base);
  const led = L.createLedger({ ...base, finance: fin });
  const lr = {};
  await led.handle({ uid: "owner", body: { tenantId: "t1", from: "2026-12", to: "2026-12" } }, lr);
  assert.equal(lr.code, 200, JSON.stringify(lr.body));
  assert.ok(lr.body.balance.ok, JSON.stringify(lr.body.balance));
  assert.ok(lr.body.journal.some((x) => x.debit === "68" && x.amount === 45000));
  const md = await fin.monthData("t1", "2026-12");
  assert.equal(md.bank.taxIncome, 30000);

  assert.equal((await call("owner", { action: "delete", month: "2026-12" })).code, 200);
  assert.equal((await call("owner", { action: "list", month: "2026-12" })).body.ops.length, 0);
  console.log("bank: все проверки прошли");
})().catch((e) => { console.error(e); process.exit(1); });
