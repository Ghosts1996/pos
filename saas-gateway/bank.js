"use strict";
// Банковская выписка: файл «1С: клиент-банк» (1CClientBankExchange) из любого
// банка → операции по расчётному счёту с видом (сам по назначению платежа и
// получателю; владелец может поменять). Операции идут:
//  • в «Налоги и календарь» (taxes.js): прочие доходы на счёт — в доход УСН,
//    оплаты поставщикам, аренда, коммунальные и др. — в расходы УСН 15 %;
//  • в «Бухгалтерию» (ledger.js): Дт 60 Кт 51 поставщикам, Дт 68 Кт 51 налоги,
//    Дт 44 Кт 51 аренда и прочее (если тот же расход уже вписан вручную в
//    «Прибыль и деньги» — второй раз не проводится), Дт 51 Кт 91.01 прочий доход…
// Деньги от эквайринга и агрегаторов уже в выручке кассы — второй раз не считаются.
//
// POST /bankStatement {tenantId, action: import|list|category|delete} — owner/admin.
// Хранится tenants/{t}/bankOps/{sha1} (повторная загрузка той же выписки не
// задваивает), коллекция закрыта правилами — пишет и читает только сервер.

const crypto = require("crypto");

const num = (x) => (Number.isFinite(Number(x)) ? Number(x) : 0);
const r2 = (x) => Math.round(num(x) * 100) / 100;
const MAX_TEXT = 6 * 1024 * 1024;
const MAX_OPS = 5000;

// Виды операций: направление, проводка (Дт/Кт), учитывать ли в налоге УСН.
const CATS = {
  card: { dir: "in", name: "Оплаты картой (эквайринг)", note: "уже в выручке кассы" },
  agg: { dir: "in", name: "Агрегаторы доставки", note: "уже в выручке кассы" },
  cash_in: { dir: "in", name: "Внесение наличных из кассы", note: "свои деньги" },
  own_in: { dir: "in", name: "Свои переводы", note: "между своими счетами" },
  income: { dir: "in", name: "Прочий доход", debit: "51", credit: "91.01", taxIncome: true },
  b2b_in: { dir: "in", name: "Оплата по счёту (банкет, организация)", debit: "51", credit: "90.01", taxIncome: true },
  refund_in: { dir: "in", name: "Возврат от поставщика", debit: "51", credit: "60", taxRefund: true },
  loan_in: { dir: "in", name: "Заём или кредит", debit: "51", credit: "66" },
  supplier: { dir: "out", name: "Поставщикам", debit: "60", credit: "51", taxExpense: true },
  rent: { dir: "out", name: "Аренда", debit: "44", credit: "51", taxExpense: true, fin: "Аренда" },
  utilities: { dir: "out", name: "Коммунальные", debit: "44", credit: "51", taxExpense: true, fin: "Коммунальные" },
  ads: { dir: "out", name: "Реклама", debit: "44", credit: "51", taxExpense: true, fin: "Реклама" },
  repair: { dir: "out", name: "Ремонт и оборудование", debit: "44", credit: "51", taxExpense: true, fin: "Ремонт и оборудование" },
  services: { dir: "out", name: "Связь и сервисы", debit: "44", credit: "51", taxExpense: true, fin: "Связь и сервисы" },
  salary: { dir: "out", name: "Зарплата", debit: "70", credit: "51", taxExpense: true },
  taxes: { dir: "out", name: "Налоги и взносы (ЕНП)", debit: "68", credit: "51" },
  bank_fee: { dir: "out", name: "Комиссия банка", debit: "91.02", credit: "51", taxExpense: true, fin: "Банк" },
  cash_out: { dir: "out", name: "Снятие наличных в кассу", debit: "50", credit: "51" },
  own_out: { dir: "out", name: "Свои переводы", note: "между своими счетами" },
  owner: { dir: "out", name: "Владельцу (на личные нужды, дивиденды)", debit: "75", credit: "51" },
  loan_out: { dir: "out", name: "Возврат займа или кредита", debit: "66", credit: "51" },
  other_out: { dir: "out", name: "Прочий расход", debit: "91.02", credit: "51" },
};

/** Разбор файла «1С: клиент-банк». Возвращает { account, inn, ops: [...] }. */
function parse1C(text) {
  const src = String(text || "");
  if (!/^\uFEFF?\s*1CClientBankExchange/.test(src)) throw new Error("Это не выписка в формате «1С: клиент-банк». В интернет-банке выберите «Экспорт в 1С» (файл .txt).");
  if (src.length > MAX_TEXT) throw new Error("Файл выписки слишком большой — выгрузите месяц или квартал");
  const lines = src.split(/\r?\n/);
  const head = {};
  const ops = [];
  let cur = null;
  for (const raw of lines) {
    const line = raw.trim();
    if (!line) continue;
    if (/^СекцияДокумент=/.test(line)) { cur = { kind: line.slice(line.indexOf("=") + 1) }; continue; }
    if (line === "КонецДокумента") { if (cur) ops.push(cur); cur = null; if (ops.length > MAX_OPS) throw new Error(`В выписке больше ${MAX_OPS} операций — выгрузите период короче`); continue; }
    const i = line.indexOf("=");
    if (i <= 0) continue;
    const k = line.slice(0, i).trim();
    const v = line.slice(i + 1).trim().slice(0, 600);
    if (cur) { if (!(k in cur)) cur[k] = v; } else if (!(k in head)) head[k] = v;
  }
  return { account: head.РасчСчет || "", ops };
}

const ruDate = (s) => { const m = /^(\d{2})\.(\d{2})\.(\d{4})$/.exec(String(s || "")); return m ? `${m[3]}-${m[2]}-${m[1]}` : ""; };
const money = (s) => r2(String(s || "").replace(/\s/g, "").replace(",", "."));

/** Операция выписки → наш вид (без ПДн гостей: здесь только организации и ИП). */
function normalize(doc, ownAccount) {
  const payerAcc = doc.ПлательщикСчет || doc.ПлательщикРасчСчет || "";
  const payeeAcc = doc.ПолучательСчет || doc.ПолучательРасчСчет || "";
  const amount = money(doc.Сумма);
  if (!(amount > 0) || amount > 1e10) return null;
  let dir;
  if (ownAccount && payeeAcc === ownAccount && payerAcc !== ownAccount) dir = "in";
  else if (ownAccount && payerAcc === ownAccount) dir = "out";
  else if (doc.ДатаПоступило) dir = "in";
  else if (doc.ДатаСписано) dir = "out";
  else return null;
  const date = ruDate(dir === "in" ? doc.ДатаПоступило || doc.Дата : doc.ДатаСписано || doc.Дата);
  if (!date) return null;
  const who = dir === "in" ? doc.Плательщик1 || doc.Плательщик || "" : doc.Получатель1 || doc.Получатель || "";
  const inn = String(dir === "in" ? doc.ПлательщикИНН || "" : doc.ПолучательИНН || "").replace(/\D/g, "").slice(0, 12);
  const purpose = String(doc.НазначениеПлатежа || "").replace(/\s+/g, " ").slice(0, 300);
  const counterAcc = dir === "in" ? payerAcc : payeeAcc;
  const id = crypto.createHash("sha1").update([date, doc.Номер || "", amount, inn, dir, counterAcc, purpose].join("|")).digest("hex").slice(0, 32);
  return { id, date, ym: date.slice(0, 7), dir, amount, who: String(who).replace(/[<>]/g, "").slice(0, 160), inn, purpose: purpose.replace(/[<>]/g, ""), number: String(doc.Номер || "").slice(0, 20), own: !!ownAccount && counterAcc === ownAccount };
}

const FNS_INN = /^(7727406020)$/; // Казначейство России (ФНС России) — единый налоговый платёж
/** Вид операции по назначению платежа и получателю. ownInn — ИНН заведения. */
function guessCategory(op, ownInn = "") {
  const p = `${op.purpose} ${op.who}`.toLowerCase();
  const own = op.own || (ownInn && op.inn === ownInn);
  if (op.dir === "in") {
    if (own || /перевод собственных|между своими счетами|перевод средств со счета/.test(p)) return "own_in";
    if (/эквайр|возмещение по операциям|по операциям с (использованием )?(карт|пк)|реестр[а-яё]* операци|по операциям с банковск|зачисление .*по карт|сбп|систем[а-яё]* быстрых платеж/.test(p)) return "card";
    if (/яндекс\.?\s*еда|яндекс еда|delivery club|деливери|купер|kuper|сбермаркет|самокат|агрегатор/.test(p)) return "agg";
    if (/взнос наличн|внесение наличн|инкассац|сдача выручки|сдано наличн/.test(p)) return "cash_in";
    if (/кредит|заем|заём|займ/.test(p) && !/процент/.test(p)) return "loan_in";
    if (/возврат/.test(p)) return "refund_in";
    if (/банкет|по счету|по счёту|за услуги общественного питания|по договору/.test(p)) return "b2b_in";
    return "income";
  }
  if (own || /перевод собственных|между своими счетами/.test(p)) return "own_out";
  if (FNS_INN.test(op.inn) || /единый налоговый платеж|енп|уфк по|казначейство россии \(фнс/.test(p)) return "taxes";
  if (/комисси|обслуживание сч|плата за ведение|ведение счета|тариф(ный план)? .*банк|абонентская плата .*банк/.test(p) && op.amount < 50000) return "bank_fee";
  if (/заработн|зарплат|зар\.\s*плат|аванс сотрудник|выплата сотрудник|реестр .*зарплат|отпускн/.test(p)) return "salary";
  if (/снятие наличн|выдача наличн|получение наличн|на хоз.*нужд/.test(p)) return "cash_out";
  if (/личные нужды|дивиденд|перевод на карту .*владел|собственные средства ип|на личн/.test(p)) return "owner";
  if (/погашение (кредит|займ)|возврат займа|основной долг|проценты по кредит/.test(p)) return "loan_out";
  if (/аренд|субаренд/.test(p)) return "rent";
  if (/электроэнерг|водоснаб|водоотвед|тепло|газоснаб|коммунал|вывоз (тко|мусор)|отходов/.test(p)) return "utilities";
  if (/реклам|продвижени|яндекс директ|таргет|маркетинг/.test(p)) return "ads";
  if (/ремонт|оборудован|мебел|монтаж/.test(p)) return "repair";
  if (/интернет|связь|телефон|хостинг|подписк|лицензи|программ|по облачн|zalpos|офд|сопровожден/.test(p)) return "services";
  return op.inn ? "supplier" : "other_out";
}

function createBank(deps) {
  const { db, admin, verifyAuth, parseJsonBody, sendJson, HttpError, requireTenantRole, now = () => Date.now(), onChange = null } = deps;
  const { Timestamp } = admin.firestore;
  const col = (tid) => db().collection("tenants").doc(tid).collection("bankOps");
  // Налоги и бухгалтерия держат расчёт месяцев в памяти — после изменений выписки сбрасываем.
  const changed = (tid) => { try { if (typeof onChange === "function") onChange(tid); } catch (_) { /* не мешаем ответу */ } };

  async function ownInnOf(tid) {
    const t = (await db().collection("tenants").doc(tid).get()).data() || {};
    return String(t.inn || (t.requisites && t.requisites.inn) || "").replace(/\D/g, "");
  }

  async function importText(tid, text, uid) {
    let parsed;
    try { parsed = parse1C(text); } catch (e) { throw new HttpError(400, e.message); }
    const ownInn = await ownInnOf(tid);
    const rows = parsed.ops.map((d) => normalize(d, parsed.account)).filter(Boolean);
    if (!rows.length) throw new HttpError(400, "В выписке нет операций по расчётному счёту");
    let added = 0, same = 0;
    for (let i = 0; i < rows.length; i += 200) {
      const part = rows.slice(i, i + 200);
      const snaps = await Promise.all(part.map((r) => col(tid).doc(r.id).get()));
      const batch = db().batch();
      part.forEach((r, k) => {
        if (snaps[k].exists) { same++; return; }
        added++;
        batch.set(col(tid).doc(r.id), { ...r, account: parsed.account.slice(0, 24), category: guessCategory(r, ownInn), auto: true, importedAt: Timestamp.fromMillis(now()), by: uid });
      });
      await batch.commit();
    }
    changed(tid);
    const months = [...new Set(rows.map((r) => r.ym))].sort();
    return { added, same, total: rows.length, months, account: parsed.account ? `…${parsed.account.slice(-4)}` : "" };
  }

  async function opsOf(tid, ym) {
    const snap = await col(tid).where("ym", "==", ym).get();
    return snap.docs.map((d) => ({ id: d.id, ...d.data() }));
  }

  async function handle(req, res) {
    const decoded = await verifyAuth(req);
    const body = await parseJsonBody(req, MAX_TEXT * 2);
    const tid = typeof body.tenantId === "string" ? body.tenantId.trim() : "";
    if (!/^[A-Za-z0-9_-]{1,64}$/.test(tid)) throw new HttpError(400, "Не указано заведение");
    await requireTenantRole(tid, decoded.uid, ["owner", "admin", "accountant"]);
    const action = String(body.action || "list");
    const ym = /^\d{4}-(0[1-9]|1[0-2])$/.test(String(body.month || "")) ? String(body.month) : null;
    if (action === "import") {
      if (typeof body.text !== "string") throw new HttpError(400, "Нет файла выписки");
      return sendJson(res, 200, await importText(tid, body.text, decoded.uid));
    }
    if (action === "category") {
      const id = String(body.id || "");
      if (!/^[a-f0-9]{32}$/.test(id)) throw new HttpError(400, "Нет такой операции");
      const cat = CATS[body.category] ? String(body.category) : null;
      const ref = col(tid).doc(id);
      const snap = await ref.get();
      if (!snap.exists) throw new HttpError(404, "Нет такой операции");
      if (!cat || CATS[cat].dir !== snap.data().dir) throw new HttpError(400, "Этот вид не подходит к операции");
      await ref.set({ category: cat, auto: false, updatedAt: Timestamp.fromMillis(now()) }, { merge: true });
      changed(tid);
      if (!ym) return sendJson(res, 200, { ok: true });
    } else if (action === "delete") {
      if (!ym) throw new HttpError(400, "Укажите месяц");
      const list = await opsOf(tid, ym);
      for (let i = 0; i < list.length; i += 400) {
        const b = db().batch();
        list.slice(i, i + 400).forEach((o) => b.delete(col(tid).doc(o.id)));
        await b.commit();
      }
      changed(tid);
    } else if (action !== "list") throw new HttpError(400, "Неизвестное действие");
    if (!ym) throw new HttpError(400, "Укажите месяц");
    const ops = (await opsOf(tid, ym)).sort((a, b) => (a.date < b.date ? -1 : a.date > b.date ? 1 : 0));
    const sum = (f) => r2(ops.filter(f).reduce((s, o) => s + o.amount, 0));
    sendJson(res, 200, {
      month: ym,
      ops: ops.slice(0, 1000).map((o) => ({ id: o.id, date: o.date, dir: o.dir, amount: o.amount, who: o.who, inn: o.inn, purpose: o.purpose, category: o.category, auto: o.auto !== false })),
      totals: { in: sum((o) => o.dir === "in"), out: sum((o) => o.dir === "out"), count: ops.length },
      categories: Object.entries(CATS).map(([id, c]) => ({ id, dir: c.dir, name: c.name, note: c.note || "" })),
    });
  }

  return { handle, importText, opsOf };
}

/**
 * Операции месяца → для налога и бухгалтерии.
 * finList — расходы «Прибыли и денег» месяца: такой же расход в выписке
 * (та же статья, сумма ±1 ₽) второй раз не проводится.
 */
function bankMonth(ops, finList = []) {
  const used = new Set();
  const postings = [];
  let taxIncome = 0, taxExpense = 0, taxRefund = 0, salary = 0;
  for (const o of ops || []) {
    const c = CATS[o.category];
    if (!c || c.dir !== o.dir) continue;
    let dup = false;
    if (c.fin) {
      const k = (finList || []).findIndex((e, i) => !used.has(i) && (e.category || "Прочее") === c.fin && Math.abs(num(e.amount) - o.amount) <= 1);
      if (k >= 0) { used.add(k); dup = true; }
    }
    if (c.taxIncome) taxIncome += o.amount;
    if (c.taxExpense && !dup) taxExpense += o.amount;
    if (o.category === "salary") salary += o.amount;
    if (c.taxRefund) taxRefund += o.amount;
    if (c.debit && !dup) postings.push({ date: o.date, debit: c.debit, credit: c.credit, amount: o.amount, text: `${c.name}: ${o.who || o.purpose}`.slice(0, 120), cat: c.fin || c.name });
  }
  return { postings, taxIncome: r2(taxIncome), taxExpense: r2(taxExpense - taxRefund), salary: r2(salary), loaded: (ops || []).length > 0 };
}

module.exports = { createBank, parse1C, normalize, guessCategory, bankMonth, CATS };
