"use strict";
// Сверка «день целиком» (test_saas/full_day_simulation_test.dart): те же счета,
// журнал склада и кассовые операции считает код кабинета — «Прибыль и деньги»
// и «Партии и FIFO». node saas-gateway/tools/day-check.js <файл>
const fs = require("fs");
const path = require("path");
const { pathToFileURL } = require("url");
const { fifoReport, fifoItem } = require("../stock-fifo");
const { summarize } = require("../finance");

(async () => {
  const d = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
  const X = await import(pathToFileURL(path.join(__dirname, "..", "..", "saas", "console", "accounting-export.js")).href);
  const now = Date.now() + 60000, period = { now, from: now - 3 * 86400000, to: now };
  const rep = fifoReport(d.items, d.moves, period);
  const s = summarize({
    data: { sessions: d.sessions, refunds: d.refunds, adjustments: [] }, excludeTobacco: true, X, fifoRep: rep, cashOps: d.cashOps,
    expenses: [], settings: {}, receipts: 0,
  });
  const bad = [];
  for (const i of d.items) {
    const f = fifoItem(i, d.moves.filter((m) => m.itemId === i.id), period);
    const left = (f.batches || []).reduce((a, b) => a + b.left, 0);
    // Партии на экране — до третьего знака.
    if (Math.abs(left - i.quantity) > 0.0006 * Math.max(1, (f.batches || []).length)) bad.push(`${i.name}: партий ${left}, остаток ${i.quantity}`);
    if (!Number.isFinite(i.costPrice ?? 0)) bad.push(`${i.name}: цена ${i.costPrice}`);
  }
  for (const k of ["cogs", "losses", "profit"]) if (!Number.isFinite(s.pnl[k])) bad.push(`${k} ${s.pnl[k]}`);
  process.stdout.write(JSON.stringify({
    revenue: s.pnl.revenue, refunded: s.pnl.refunded, cogs: s.pnl.cogs, losses: s.pnl.losses,
    cash: s.cash.in.cash, card: s.cash.in.card, cashRefunds: s.cash.out.cashRefunds, bad,
  }));
})().catch((e) => { console.error(e); process.exit(1); });
