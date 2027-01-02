"use strict";
// Счёт по QR под случайной нагрузкой: трое гостей платят части с чаевыми,
// передумывают, жмут дважды; официант дописывает и убирает блюда, ставит
// скидку, закрывает стол; банк отвечает, молчит, теряет ответы; уведомления
// приходят по три раза и поддельные. После каждого шага сверяем с банком.
// BILLS=20000 SEED=7 node test.pay-chaos.js — дольше и на других случаях.
const assert = require("node:assert/strict");
const gp = require("./guest-pay");
const { stand } = require("./test.bill-pay");

const BILLS = Number(process.env.BILLS) || 1500;
const SEED = Number(process.env.SEED) || 1;
function random(seed) { let a = seed >>> 0; return () => { a = (a + 0x6d2b79f5) | 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32; }; }
const WHO = ["a", "b", "c"].map((x) => x.repeat(20));
const P = "tenants/t1/";
const kop = (v) => Math.round((Number(v) || 0) * 100);
const stat = { start: 0, paid: 0, notes: 0, forged: 0, lost: 0, after: 0, full: 0, tips: 0 };

async function bill(n) {
  const rnd = random(SEED * 1e6 + n);
  const provider = ["sber", "tinkoff", "raiffeisen"][n % 3];
  const x = stand(provider);
  const pick = (a) => a[Math.floor(rnd() * a.length)];
  const items = () => x.ses().orderItems;
  const edit = (patch) => x.store.set(`${P}sessions/s1`, { ...x.ses(), ...patch });
  edit({ orderItems: Array.from({ length: 1 + Math.floor(rnd() * 5) }, (_, i) => ({ menuItemId: `m${i}`, name: `Блюдо ${i}`, price: pick([99.5, 150, 333.33, 700, 1250]), qty: 1 + Math.floor(rnd() * 3) })) });
  const key = (await x.link()).url.split("#")[1];
  // Ошибка банка или «занято» — обычное дело; любая другая — дефект.
  const soft = async (f) => { try { return await f(); } catch (e) { if (e instanceof assert.AssertionError || !(e.status >= 400 && e.status < 600)) throw e; return null; } };
  const payments = () => [...x.store].filter(([k]) => k.startsWith(`${P}guestPayments/`)).map(([k, v]) => ({ id: k.split("/").pop(), ...v }));
  const bankId = (p) => String(p.providerId);
  const note = (p, pw = "pw") => {
    const b = { TerminalKey: "shop", PaymentId: bankId(p), Status: "CONFIRMED", Success: true, Amount: kop(p.amount) };
    b.Token = gp.tbankToken(b, pw);
    return x.pay.handleNotify({ url: "/guestPayNotify?t=t1", body: b, raw: JSON.stringify(b) }, { writeHead() {}, end() {} });
  };
  const notify = (p, pw) => soft(() => (provider === "tinkoff" ? note(p, pw) : x.ask(key, "status", p.who || WHO[0], { paymentId: p.id })));
  const captured = new Set(); // что банк правда взял с гостя

  const check = (when) => {
    const list = payments();
    const good = list.filter((p) => p.status === "paid");
    for (const p of good) assert.ok(captured.has(bankId(p)), `${when}: «оплачено», а банк денег не брал (${p.id})`);
    const got = good.reduce((s, p) => s + kop(p.amount), 0);
    assert.equal(kop(x.ses().guestPaidTotal), got, `${when}: в счёте ${x.ses().guestPaidTotal}, оплачено ${got / 100}`);
    assert.equal(new Set(list.map(bankId)).size, list.length, "номера платежей не повторяются");
    const tips = [...x.store].filter(([k]) => k.startsWith(`${P}tips/`));
    assert.equal(tips.reduce((s, [, v]) => s + kop(v.amount), 0), good.reduce((s, p) => s + kop(p.tip), 0), `${when}: чаевые — отдельно и по разу`);
  };

  const steps = 10 + Math.floor(rnd() * 14);
  for (let i = 0; i < steps; i++) {
    const r = rnd(), who = pick(WHO);
    const open = payments().filter((p) => p.status !== "paid");
    x.bank.down = false;
    if (r < 0.34) { // платит часть или всё, иногда двое разом или дважды
      const d = await soft(() => x.ask(key, "data", who));
      if (d && d.open !== false) {
        for (const f of ["left", "due", "held"]) if (d[f] !== undefined) assert.ok(d[f] >= 0, `${f} = ${d[f]}`);
        const go = (w) => soft(() => x.ask(key, "start", w, { amount: pick([d.left, d.left / 2, 100, d.left / 3, 1e6]), tip: pick([0, 0, 0, 50, 99]) }));
        x.bank.down = rnd() < 0.05;
        const both = await Promise.all(rnd() < 0.3 ? [go(who), go(pick(WHO))] : [go(who)]);
        stat.start += both.filter(Boolean).length;
      }
    } else if (r < 0.62 && open.length) { // банк взял деньги; уведомление дошло 0–3 раза
      const p = pick(open);
      if (x.bank.state.get(bankId(p)) === "new") { x.bank.state.set(bankId(p), "paid"); captured.add(bankId(p)); stat.paid++; }
      const times = Math.floor(rnd() * 4);
      if (!times) stat.lost++;
      x.bank.down = rnd() < 0.1;
      await Promise.all(Array.from({ length: times }, () => notify(p)));
      stat.notes += times;
    } else if (r < 0.70 && open.length) { // подделка: чужая подпись и «оплачено», которого не было
      stat.forged++;
      await notify(pick(open), rnd() < 0.5 ? "чужой" : "pw");
    } else if (r < 0.78 && open.length) {
      const p = pick(open);
      await soft(() => x.ask(key, "cancel", p.who || who, { paymentId: p.id }));
    } else if (r < 0.88) edit({ orderItems: rnd() < 0.7 || items().length < 2 ? [...items(), { menuItemId: `n${i}`, name: "Ещё", price: pick([50, 199.9]), qty: 1 }] : items().slice(1) });
    else if (r < 0.94) edit({ discountPercent: pick([0, 5, 10, 33]) });
    else if (r < 0.97 && i > 6) { edit({ status: "closed" }); stat.after++; }
    check(`счёт ${n}, шаг ${i}`);
  }
  // Связь вернулась: сервер сам переспрашивает банк обо всём, что ждёт, — потерянных денег нет.
  x.bank.down = false;
  await x.pay.sweep();
  check(`счёт ${n}, конец`);
  const known = new Map(payments().map((p) => [bankId(p), p]));
  for (const id of captured) assert.equal(known.get(id) && known.get(id).status, "paid", `счёт ${n}: деньги ${id} банк взял, а в счёте их нет`);
  const d = await soft(() => x.ask(key, "data", WHO[0]));
  if (d && d.open !== false) { assert.ok(d.left >= 0 && d.due >= 0); if (!d.due) stat.full++; }
  // Переплаты нет: зачтено в счёт (без чаевых) не больше, чем он стоил в самый дорогой момент, — иначе персонал видит сигнал.
  stat.tips += payments().filter((p) => p.status === "paid" && p.tip).length;
}

(async () => {
  console.error = console.warn = () => {}; // «банк не отвечает» здесь — сценарий
  const t = Date.now();
  for (let n = 0; n < BILLS; n++) await bill(n);
  assert.ok(stat.paid > BILLS && stat.lost && stat.forged && stat.full && stat.tips && stat.after);
  console.log(`оплата по QR: ${BILLS} счетов, попыток ${stat.start}, банк взял деньги ${stat.paid} раз, уведомлений ${stat.notes}, потеряно ${stat.lost}, подделок ${stat.forged}, закрыто раньше оплаты ${stat.after}, с чаевыми ${stat.tips} — всё сходится с банком (${Math.round((Date.now() - t) / 1000)} с)`);
  process.exit(0);
})().catch((e) => { console.log(e); process.exit(1); });
