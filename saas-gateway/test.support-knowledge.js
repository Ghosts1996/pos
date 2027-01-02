"use strict";
// Знает ли бот поддержки ответ, как бы ни спросили.
//   node test.support-knowledge.js
//   N=100000 node test.support-knowledge.js   — большая проверка (≈ полчаса на 4 ядрах)
//
// Ответ «сразу» — без ИИ; «по списку» — ИИ называет номер темы (сотни токенов);
// «мимо» — бот сразу ответил не о том: это хуже, чем спросить.
const assert = require("assert");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { Worker, isMainThread, parentPort, workerData } = require("worker_threads");
const K = require("./support-knowledge");
const S = require("./support-sense");
const V = require("./tools/support-train/variants");

const MODEL = path.join(__dirname, "support-sense.bin");
const read = (f) => fs.readFileSync(path.join(__dirname, "test-fixtures", f), "utf8").split("\n").filter((l) => l && l[0] !== "#");
const pairs = (f) => read(f).map((l) => { const i = l.indexOf("|"); return [l.slice(0, i).split(","), l.slice(i + 1)]; });

async function knowledgeBase() {
  const { guideTemplates, faqDocs } = require("./support-bot");
  const src = fs.readFileSync(path.join(__dirname, "..", "saas", "console", "guide.js"), "utf8");
  const { GUIDE } = await import(`data:text/javascript;base64,${Buffer.from(src).toString("base64")}`);
  const faq = faqDocs(fs.readFileSync(path.join(__dirname, "..", "saas", "console", "console.js"), "utf8")).items || [];
  const own = K.builtinTemplates().map((t) => ({ ...t, id: `b_${t.id}`, source: "builtin", status: "active" }));
  return K.buildKnowledge([...own, ...guideTemplates(GUIDE, faq)]);
}

/** Что бот сделает с каждым вопросом. */
async function grade(list, index, sense) {
  const r = { all: list.length, right: 0, ask: 0, lost: [], wrong: [], other: 0 };
  for (const [ids, q] of list) {
    const f = await K.find(q, index, { sense });
    const same = (t) => ids.some((id) => K.sameTopic(t.id, id));
    if (f.other) r.other++;
    if (f.top && same(f.top)) r.right++;
    else if (f.top) r.wrong.push([q, ids[0], K.key(f.top.id)]);
    else if (f.list.some((x) => same(x.t))) r.ask++;
    else r.lost.push(q);
  }
  return r;
}

const TASKS = {
  // 207 частых вопросов владельцев и кассиров.
  often: async (ix, s) => {
    const r = await grade(pairs("support-questions-0.txt"), ix, s);
    assert.deepStrictEqual([r.wrong, r.lost], [[], []]);
    assert.ok(r.right >= r.all * 0.95, `сразу ${r.right} из ${r.all}`);
    return `частые вопросы: сразу ${r.right} из ${r.all}, остальное — по списку`;
  },
  // 290 живых вопросов из обращений.
  live: async (ix, s) => {
    const r = await grade(Object.entries(require("./test-fixtures/support-questions.json")).map(([q, id]) => [[id], q]), ix, s);
    assert.ok(r.wrong.length <= 4, JSON.stringify(r.wrong));
    assert.ok(r.right >= r.all * 0.93, `сразу ${r.right} из ${r.all}`);
    return `живые вопросы: сразу ${r.right} из ${r.all}`;
  },
  // Вопросы, которых модель не видела: намеренно «вокруг да около».
  unseen: async (ix, s) => {
    const r = await grade(pairs("support-questions-3.txt").filter(([id]) => id[0] !== "_other"), ix, s);
    assert.ok(r.wrong.length <= 2, JSON.stringify(r.wrong));
    assert.ok(r.right + r.ask >= r.all * 0.94, `нашли ${r.right + r.ask} из ${r.all}: ${r.lost.join("; ")}`);
    return `незнакомые формулировки: сразу ${r.right}, по списку ${r.ask}, мимо ${r.wrong.length}, не нашли ${r.lost.length} из ${r.all}`;
  },
  // Посторонние разговоры, жалобы и сбои — не готовым текстом.
  other: async (ix, s) => {
    const list = read("support-other.txt").map((q) => [["_other"], q]);
    const r = await grade(list, ix, s);
    assert.ok(r.wrong.length <= 2, JSON.stringify(r.wrong));
    for (const q of ["касса вылетает при оплате картой что делать", "ошибка 231 при печати чека атол", "у меня пропали все чеки за вчера срочно",
      "бот в максе прислал чужие данные", "весы показывают неправильный вес и списали лишнее"]) {
      const f = await K.find(q, ix, { sense: s });
      assert.strictEqual(f.direct, null, `«${q}» не должен уйти готовым ответом (${f.direct && f.direct.id})`);
    }
    return `посторонние и жалобы: готовым ответом ушло ${r.wrong.length} из ${r.all}`;
  },
};

function report(r) {
  const p = (x) => `${(100 * x / r.n).toFixed(2)} %`;
  return `${r.n} случайных вопросов: сразу верно ${p(r.right)}, по списку ${p(r.ask)}, мимо ${p(r.wrong)}, не нашли ${p(r.lost)}`;
}

if (!isMainThread) {
  (async () => {
    const ix = await knowledgeBase();
    const model = S.load(MODEL);
    const sense = { ask: async (q) => S.classify(q, model) };
    const { task, n, seed } = workerData;
    parentPort.postMessage(task ? { text: await TASKS[task](ix, sense) } : { run: await V.run({ n, seed, sense, index: ix }) });
  })().catch((e) => { parentPort.postMessage({ error: e.stack || String(e) }); });
} else {
  const go = (data) => new Promise((done) => {
    const w = new Worker(__filename, { workerData: data });
    w.on("message", (m) => { done(m); w.terminate(); });
    w.on("error", (e) => done({ error: e.stack }));
  });
  (async () => {
    // Сам файл модели: слова раскладываются, ответ повторяется, чужое не роняет.
    const m = S.load(MODEL);
    const a = S.classify("как закрыть смену", m), b = S.classify("как закрыть смену", m);
    assert.deepStrictEqual(a, b);
    for (const q of ["", "   ", "😀😀😀", "я".repeat(5000), "<script>", "\u0000\u0001", "ВСЁ КАПСОМ!!!"]) S.classify(q, m);
    const names = new Set(Object.keys(a));
    assert.deepStrictEqual(K.builtinTemplates().map((t) => t.id).filter((id) => !names.has(id) && id !== "iphone-pos"), [],
      "есть ответы, которых модель не знает: переобучите её (tools/support-train/README.md)");
    // Живые фразы и правила — только к существующим ответам.
    const ids = new Set(K.builtinTemplates().map((t) => t.id));
    assert.deepStrictEqual(Object.keys(K.phrases()).filter((id) => !ids.has(id)), [], "фразы к несуществующему ответу");
    assert.deepStrictEqual(Object.keys(require("./support-intents").INTENTS).filter((id) => !ids.has(id)), [], "правило к несуществующему ответу");

    const big = Number(process.env.N) || 0;
    const cores = Math.max(2, Math.min(4, os.cpus().length));
    const n = big || 600;
    const jobs = big ? [] : Object.keys(TASKS).map((task) => ({ task }));
    for (let i = 0; i < cores; i++) jobs.push({ n: Math.ceil(n / cores), seed: (Number(process.env.SEED) || 1) * 100 + i });
    const sum = { n: 0, right: 0, ask: 0, lost: 0, wrong: 0, samples: [] };
    let bad = 0;
    await Promise.all(Array.from({ length: cores }, async () => {
      for (let j; (j = jobs.shift());) {
        const r = await go(j);
        if (r.error) { bad++; console.error(`✗ ${j.task || "варианты"}: ${r.error}`); } else if (r.text) console.log(`✓ ${r.text}`);
        else { for (const k of ["n", "right", "ask", "lost", "wrong"]) sum[k] += r.run[k]; sum.samples.push(...r.run.samples); }
      }
    }));
    console.log(`✓ ${report(sum)}`);
    if (process.env.SHOW || big) for (const x of sum.samples.slice(0, 60)) console.log(`   ${x.join(" | ")}`);
    assert.ok(sum.wrong <= sum.n * 0.015, "много ответов мимо");
    assert.ok(sum.right + sum.ask >= sum.n * 0.98, "много вопросов без ответа");
    assert.strictEqual(bad, 0, "есть упавшие проверки");
    console.log("support-knowledge: все проверки пройдены");
  })().catch((e) => { console.error(e); process.exit(1); });
}
