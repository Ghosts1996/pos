"use strict";
/**
 * Слежение за данными (onSnapshot) в своей базе: выдача обновляется по
 * изменившимся документам, а не полным перебором коллекции. Сверяем с обычным
 * запросом на случайных правках — состав, порядок, данные и вид изменений.
 * Запуск: node test.local-db.js
 */
const assert = require("node:assert/strict");
const admin = require("firebase-admin");
const { createLocalDb } = require("./local-db");
const T = (ms) => admin.firestore.Timestamp.fromMillis(ms);
const tick = () => new Promise((r) => setImmediate(() => setImmediate(() => setImmediate(r))));

let passed = 0;
const test = async (name, fn) => { await fn(); passed++; console.log(`  ✓ ${name}`); };

// Повторяемые «случайные» числа: упало — та же последовательность и завтра.
let seed = 20261224;
const rnd = (n) => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n; };
const pick = (a) => a[rnd(a.length)];

(async () => {
  await test("случайные правки: выдача слежения = обычный запрос", async () => {
    const db = createLocalDb({ admin, flushMs: 1e9 });
    const col = (t) => db.collection(`tenants/${t}/sessions`);
    const specs = {
      "всё": col("a"),
      "равно": col("a").where("status", "==", "active"),
      "из списка": col("a").where("status", "in", ["active", "closed"]),
      "с даты": col("a").where("at", ">=", T(500)),
      "между": col("a").where("at", ">=", T(200)).where("at", "<", T(800)),
      "по убыванию": col("a").orderBy("at", "desc"),
      "два поля": col("a").where("status", "==", "closed").orderBy("n").orderBy("at", "desc"),
      "с пределом": col("a").orderBy("at").limit(5),
      "последние": col("a").orderBy("at").limitToLast(3),
      "с курсором": col("a").orderBy("n").startAfter(3),
      "метка": col("a").where("tags", "array-contains", "x"),
      "все точки": db.collectionGroup("sessions").where("status", "==", "active"),
    };
    const views = [];
    for (const [name, q] of Object.entries(specs)) {
      const v = { name, q, map: new Map(), fired: 0, last: null };
      v.off = q.onSnapshot((snap) => {
        v.fired++;
        v.last = snap;
        for (const ch of snap.docChanges()) {
          const key = ch.doc.ref.path;
          if (ch.type === "added") assert.ok(!v.map.has(key), `${name}: «added» для уже известного ${key}`);
          else assert.ok(v.map.has(key), `${name}: «${ch.type}» для неизвестного ${key}`);
          if (ch.type === "removed") v.map.delete(key); else v.map.set(key, ch.doc.data());
        }
        // Список — то, что даёт запрос в эту же минуту.
        v.list = snap.docs.map((d) => [d.ref.path, d.data()]);
        assert.equal(snap.size, v.list.length, `${name}: size`);
        assert.equal(snap.empty, v.list.length === 0, `${name}: empty`);
      });
      views.push(v);
    }
    await tick();
    for (const v of views) assert.equal(v.fired, 1, `${v.name}: первая выдача — и пустая тоже`);
    const doc = () => ({ status: pick(["active", "closed", "new"]), at: pick([T(rnd(1000)), T(rnd(1000)), null]), n: rnd(6), tags: pick([["x"], ["y"], []]) });
    for (let step = 0; step < 600; step++) {
      for (let k = 0; k <= rnd(4); k++) {
        const ref = col(pick(["a", "a", "a", "b"])).doc(`d${rnd(30)}`);
        const op = rnd(10);
        const d = doc();
        if (d.at === null) delete d.at; // нет поля — в выдачу с сортировкой не входит
        if (op < 4) await ref.set(d);
        else if (op < 7) await ref.set({ [pick(["status", "n"])]: pick(["active", "closed", 1, 2]) }, { merge: true });
        else if (op < 9) await ref.delete();
        else await db.collection("tenants/a/tables").doc("t1").set({ n: step });
      }
      await tick();
      for (const v of views) {
        const want = (await v.q.get()).docs.map((d) => [d.ref.path, d.data()]);
        assert.deepEqual([...v.map.entries()].sort(), [...want].sort(), `шаг ${step}, ${v.name}: состав`);
        assert.deepEqual(v.list, want, `шаг ${step}, ${v.name}: порядок и данные`);
      }
    }
    for (const v of views) v.off();
    const was = views.map((v) => v.fired);
    await col("a").doc("d1").set({ status: "active", at: T(1), n: 1, tags: [] });
    await tick();
    assert.deepEqual(views.map((v) => v.fired), was, "отписались — тишина");
  });

  await test("запись прямо перед подпиской: первая выдача — целиком и одна", async () => {
    const db = createLocalDb({ admin, flushMs: 1e9 });
    const col = db.collection("c");
    await col.doc("старый").set({ n: 1 });
    await tick();
    col.doc("новый").set({ n: 2 });
    const got = [];
    col.where("n", ">=", 1).onSnapshot((s) => got.push(s.docChanges().map((c) => `${c.type}:${c.doc.id}`)));
    db.doc("c/старый").onSnapshot((s) => got.push(s.data().n));
    await tick();
    assert.deepEqual(got, [["added:старый", "added:новый"], 1]);
  });

  await test("длинная история чеков не тормозит правку открытого", async () => {
    const db = createLocalDb({ admin, flushMs: 1e9 });
    const col = db.collection("tenants/a/sessions");
    for (let i = 0; i < 20000; i++) col.doc(`s${i}`).set({ status: "closed", closedAt: T(i * 1000), orderType: i % 7 ? "hall" : "delivery" });
    let fired = 0;
    const queries = [col.where("closedAt", ">=", T(1)), col.where("orderType", "==", "delivery"), col.where("status", "==", "active"), col.where("refundedAt", ">=", T(1))];
    for (const q of queries) q.onSnapshot(() => { fired++; });
    await tick();
    const t0 = process.hrtime.bigint();
    for (let i = 0; i < 200; i++) { col.doc("open").set({ status: "active", orderType: "hall", n: i }); await tick(); }
    const ms = Number(process.hrtime.bigint() - t0) / 1e6;
    assert.equal(fired, queries.length + 200, "сработал только слушатель открытых чеков");
    assert.ok(ms < 1500, `200 правок за ${ms.toFixed(0)} мс`);
  });

  console.log(`local-db: ${passed} проверки прошли`);
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
