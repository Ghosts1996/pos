"use strict";
/**
 * Дошло ли обновление до касс. Собрать приложение мало: его ещё должны
 * скачать и поставить. Касса при каждом запуске пишет свою сборку
 * (tenants/{t}/devices/{uid}.appBuild) — сверяем её с последней готовой.
 * Считаем только кассы, которые выходили на связь после сборки: выключенный
 * планшет обновиться не мог.
 */

const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : typeof v === "number" ? v : 0);

/**
 * venues — [{ id, name, builds: { android: {n, at}, windows: {n, at} },
 *             devices: [{ platform, appBuild, seen }] }]
 */
function countReach(venues) {
  const out = { total: 0, updated: 0, behind: [], version: 0 };
  for (const v of venues) {
    let left = 0;
    for (const d of v.devices || []) {
      if (d.platform === "web") continue; // касса на айфоне обновляется сама, без сборок
      const b = (v.builds || {})[d.platform === "windows" ? "windows" : "android"];
      if (!b || !(b.n > 0) || !(d.seen > b.at)) continue;
      out.version = Math.max(out.version, b.n);
      out.total += 1;
      if (Number(d.appBuild) >= b.n) out.updated += 1; else left += 1;
    }
    if (left) out.behind.push({ id: v.id, name: v.name, left });
  }
  out.behind.sort((a, b) => b.left - a.left);
  return out;
}

/** «Обновление дошло до 12 из 15 касс. На прежней версии: «Берег» — 2, «Маяк»». */
function reachText(r) {
  if (!r || !r.total) return "";
  const venues = r.behind.slice(0, 5).map((v) => `«${v.name}»${v.left > 1 ? ` — ${v.left}` : ""}`).join(", ");
  const more = r.behind.length > 5 ? ` и ещё ${r.behind.length - 5}` : "";
  return r.updated === r.total ? `Обновление стоит на всех кассах, что были на связи: ${r.total}.`
    : `Обновление дошло до ${r.updated} из ${r.total} касс. На прежней версии: ${venues}${more}.`;
}

function createUpdateReach({ db, users, now = () => Date.now() }) {
  let cache = null;

  /** null — раскатки нет или она ещё идёт. */
  async function reach(rollout) {
    if (!rollout || !rollout.sha || rollout.state !== "done") return null;
    if (cache && cache.sha === rollout.sha && now() - cache.at < 10 * 60000) return cache.r;
    const list = await db().collection("tenants").where("appBuild.sha", "==", rollout.sha).get();
    const venues = [];
    for (const t of list.docs) {
      const x = t.data();
      if (x.demo === true || x.status === "deleted" || (x.appBuild || {}).skipped) continue;
      const jobs = await db().collection("buildJobs").where("tenantId", "==", t.id).where("rolloutSha", "==", rollout.sha).get();
      const builds = {};
      for (const j of jobs.docs.map((d) => d.data())) {
        const p = j.platform || "android";
        if (j.type !== "pos" || !["success", "superseded"].includes(j.status) || !Number.isInteger(j.buildNumber)) continue;
        if (!builds[p] || builds[p].n < j.buildNumber) builds[p] = { n: j.buildNumber, at: ms(j.completedAt) || ms(j.updatedAt) || ms(j.createdAt) };
      }
      const devs = (await t.ref.collection("devices").get()).docs.filter((d) => !["removed", "disabled"].includes(d.data().status));
      const seen = await users(devs.map((d) => d.id));
      venues.push({ id: t.id, name: x.name || t.id, builds, devices: devs.map((d) => ({
        platform: String(d.data().platform || "").toLowerCase(), appBuild: d.data().appBuild,
        seen: Math.max(ms(d.data().seenAt), ms(d.data().lastSeenAt), seen.get(d.id) || 0),
      })) });
    }
    const r = { ...countReach(venues), sha: rollout.sha, doneAt: Math.max(0, ...venues.flatMap((v) => Object.values(v.builds).map((b) => b.at))) };
    cache = { sha: rollout.sha, at: now(), r };
    return r;
  }

  return { reach };
}

module.exports = { createUpdateReach, countReach, reachText };
