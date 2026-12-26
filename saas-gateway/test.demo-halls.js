"use strict";
// Залы демо: заведения разные, столы не наезжают друг на друга, на стены и
// лестницы, двери стоят в стенах, всё — внутри площадки кассы.
const assert = require("assert");
const { DEMO_HALLS, tableSize } = require("./demo-halls");

(async () => {
  const { hallFixtureOf, hallFixtureParts } = await import("../saas/guest-web/app/hall-art.js");
  const { center, river } = DEMO_HALLS;
  assert.deepEqual([...new Set(center.tables.map((t) => t.zone))], ["1 этаж", "2 этаж", "Терраса"]);
  assert.equal(center.tables.filter((t) => river.tables.some((r) => r.name === t.name)).length, 0, "у заведений одинаковые столы");
  const names = new Set(river.tables.map((t) => t.name));
  for (const [from, to] of Object.entries(river.alias)) {
    assert.ok(center.tables.some((t) => t.name === from) && names.has(to), `${from} → ${to}`);
  }
  assert.equal(new Set(Object.values(river.alias)).size, Object.keys(river.alias).length, "два стола — в один");
  for (const [key, hall] of Object.entries(DEMO_HALLS)) {
    assert.equal(new Set(hall.tables.map((t) => t.name)).size, hall.tables.length);
    for (const zone of new Set(hall.tables.map((t) => t.zone))) {
      const boxes = hall.tables.filter((t) => t.zone === zone).map((t) => ({ name: t.name, l: t.left, t: t.top, r: t.left + tableSize(t).w, b: t.top + tableSize(t).h }));
      const segs = hall.walls.filter((w) => w.zone === zone).flatMap((w) => w.points.map((p, i) => [p, w.points[i + 1] || (w.closed ? w.points[0] : null)]).filter((s) => s[1]));
      const where = `${key}, ${zone}`;
      const near = (b, [x, y], pad) => x > b.l - pad && x < b.r + pad && y > b.t - pad && y < b.b + pad;
      const along = ([a, b], step = 8) => { const n = Math.max(1, Math.ceil(Math.hypot(b[0] - a[0], b[1] - a[1]) / step)); return Array.from({ length: n + 1 }, (_, i) => [a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n]); };
      for (const [i, a] of boxes.entries()) {
        assert.ok(a.r <= 2496 && a.b <= 2080 && a.l % 13 === 0 && a.t % 13 === 0, `${where}: ${a.name} не по сетке`);
        for (const b of boxes.slice(i + 1)) assert.ok(a.r <= b.l || b.r <= a.l || a.b <= b.t || b.b <= a.t, `${where}: ${a.name} на ${b.name}`);
        for (const s of segs) assert.ok(!along(s).some((p) => near(a, p, 8)), `${where}: ${a.name} на стене`);
      }
      for (const l of hall.labels.filter((x) => x.zone === zone)) {
        const f = hallFixtureOf(l);
        if (!f) { assert.ok(!boxes.some((b) => near(b, [l.x, l.y], 14)), `${where}: «${l.text}» на столе`); continue; }
        const pts = hallFixtureParts(f).filter((p) => p.role !== "glow").flatMap((p) => p.pts).map(([x, y]) => [x + l.x, y + l.y]);
        for (const b of boxes) assert.ok(!pts.some((p) => near(b, p, 0)), `${where}: ${b.name} на ${l.kind} «${l.text}»`);
        if (l.kind === "door") {
          const hit = segs.some(([a, b]) => { const len = Math.hypot(b[0] - a[0], b[1] - a[1]); return Math.abs((l.x - a[0]) * (b[1] - a[1]) - (l.y - a[1]) * (b[0] - a[0])) / len < 1 && Math.min(a[0], b[0]) - 1 <= l.x && l.x <= Math.max(a[0], b[0]) + 1 && Math.min(a[1], b[1]) - 1 <= l.y && l.y <= Math.max(a[1], b[1]) + 1; });
          assert.ok(hit || l.shape === "arch", `${where}: дверь «${l.text}» не в стене`);
        } else {
          for (const s of segs) assert.ok(!along(s).some(([x, y]) => pts.some((p) => Math.hypot(p[0] - x, p[1] - y) < 5)) || l.text === "Сад", `${where}: лестница «${l.text}» в стене`);
        }
      }
    }
  }
  console.log("demo-halls: залы демо в порядке");
})().catch((e) => { console.error(e.message); process.exit(1); });
