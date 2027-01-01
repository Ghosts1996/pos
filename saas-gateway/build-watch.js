"use strict";
/**
 * Сторож сборок приложений. Сборка идёт на машине GitHub и сама сообщает, чем
 * кончилось, — но машина бывает без связи с нашим сервером: ни файла, ни
 * отчёта, и сборка «висит», а касса заведения остаётся на старой версии
 * (27.12.2026). Поэтому сервер помнит номер запуска, спрашивает у GitHub сам и
 * упавшую часть перезапускает на другой машине.
 *
 * Пока повторы не кончились, сборка остаётся «в очереди»: одна оборванная
 * связь не должна ни пропускать заведение, ни останавливать обновление всем.
 */

const MIN = 60000;
const ASK_AFTER_MS = 4 * MIN; // раньше сборка закончиться не успевает
const HANDOFF_MS = 30 * MIN;
const RETRY_NET = 3; // не дошёл файл, пропала машина
const RETRY_CODE = 1; // упала проверка или сама сборка: вдруг случайность
const CODE_STEP = /test|build|analy|compile|сборк|провер/i;
const NET_STEP = /deploy|upload|report|set ?up|checkout|cache|download/i;
const LEGS = {
  "pos/android": /^Касса \(Android\)/i,
  "guest/android": /^Приложение гостя/i,
  "pos/windows": /^Касса \(Windows\)/i,
};
const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);

/** С какого момента сборка идёт: запуск, повтор или последнее «ещё идёт» от GitHub. */
const buildSince = (job) => Math.max(ms(job.createdAt), ms(job.restartedAt), ms(job.aliveAt));

/** Сколько раз повторять упавшую часть. */
function retriesFor(leg) {
  const step = ((leg && leg.steps) || []).find((s) => s.conclusion === "failure");
  if (!step) return RETRY_NET; // машина пропала, ни один шаг не упал
  return CODE_STEP.test(step.name) && !NET_STEP.test(step.name) ? RETRY_CODE : RETRY_NET;
}

/**
 * github(method, path) → { status, json }; finish(doc, итог) — finishBuildJob;
 * fileReady(job, id) — лежит ли готовый файл на сервере.
 */
function createBuildWatch({ db, admin, github, finish, fileReady, workflow, now = () => Date.now(), log = console }) {
  const T = (x) => admin.firestore.Timestamp.fromMillis(x);
  let busy = false;

  /** Запуск, которым собирается job: записан сразу или ближайший по времени. */
  async function runIdOf(doc, all, cache) {
    const job = doc.data();
    if (job.runId) return Number(job.runId);
    const at = ms(job.dispatchedAt) || ms(job.createdAt);
    const r = await github("GET", `/actions/workflows/${workflow}/runs?event=workflow_dispatch&per_page=50`);
    if (r.status !== 200) return 0;
    // Все части одного запуска созданы в одну секунду; чужие запуски не берём.
    const claimed = cache.get("claimed") || new Map(all.filter((d) => d.data().runId).map((d) => [Number(d.data().runId), d.data().tenantId]));
    cache.set("claimed", claimed);
    const near = ((r.json && r.json.workflow_runs) || [])
      .map((x) => ({ id: Number(x.id), gap: Date.parse(x.created_at) - at }))
      .filter((x) => x.gap > -5000 && x.gap < 90000 && (claimed.get(x.id) || job.tenantId) === job.tenantId)
      .sort((a, b) => Math.abs(a.gap) - Math.abs(b.gap))[0];
    if (!near) return 0;
    claimed.set(near.id, job.tenantId);
    await doc.ref.update({ runId: near.id });
    return near.id;
  }

  async function check(doc, all, cache) {
    const job = doc.data();
    const runId = await runIdOf(doc, all, cache);
    if (!runId) return "";
    if (!cache.has(runId)) cache.set(runId, await github("GET", `/actions/runs/${runId}`));
    const run = cache.get(runId);
    const fail = (errorMessage, extra = {}) => finish(doc, { status: "failed", errorMessage, runUrl: run.json && run.json.html_url, ...extra });
    if (run.status === 404) { await fail("Запуск сборки удалён"); return "failed"; }
    if (run.status !== 200) return "";
    if (run.json.status !== "completed") {
      if (now() - buildSince(job) > 10 * MIN) await doc.ref.update({ aliveAt: T(now()) });
      return "alive";
    }
    const jobsKey = `${runId}/jobs`;
    if (!cache.has(jobsKey)) cache.set(jobsKey, await github("GET", `/actions/runs/${runId}/jobs?per_page=50`));
    const legs = cache.get(jobsKey);
    if (legs.status !== 200) return "";
    const name = LEGS[`${job.type || "pos"}/${job.platform || "android"}`];
    const leg = ((legs.json && legs.json.jobs) || []).find((x) => name.test(String(x.name)));
    if (leg && leg.conclusion === "success") {
      // Собралась и доехала, потерялся только отчёт.
      if (await fileReady(job, doc.id)) {
        await finish(doc, { status: "success", buildNumber: run.json.run_number, downloadPath: `tenant-builds/${job.tenantId}/${doc.id}.apk`, runUrl: run.json.html_url });
        return "accepted";
      }
      // Машина не достучалась и оставила файл на GitHub: сервер забирает его
      // сам (pull-github.js) — даём на это время.
      if (now() - Date.parse(leg.completed_at || run.json.updated_at) < HANDOFF_MS) return "waiting";
      await fail("Сборка прошла, а файл до сервера не дошёл");
      return "failed";
    }
    // Заведению уже собирают или собрали новее — старую не повторяем.
    const newer = (await db().collection("buildJobs").where("tenantId", "==", job.tenantId).get()).docs.some((d) => {
      const x = d.data();
      return d.id !== doc.id && (x.type || "pos") === (job.type || "pos") && (x.platform || "android") === (job.platform || "android")
        && ms(x.createdAt) > ms(job.createdAt) && ["queued", "success"].includes(x.status);
    });
    if (newer) {
      // Без rolloutSha: иначе старая неудача пометила бы свежую сборку упавшей.
      await doc.ref.update({ rolloutSha: null, status: "failed", completedAt: T(now()), errorMessage: "Заменена более новой сборкой" });
      return "replaced";
    }
    const step = ((leg && leg.steps) || []).find((s) => s.conclusion === "failure");
    const why = step ? `шаг «${step.name}»` : (leg && leg.conclusion) || "машина GitHub пропала";
    const done = Number(job.attempts) || 0;
    if (run.json.conclusion === "cancelled" || done >= retriesFor(leg)) {
      await fail(`${job.lastError || "Сборка не удалась"} (${why}${done ? `, повторов: ${done}` : ""})`.slice(0, 300));
      return "failed";
    }
    // Один повтор — на все упавшие части запуска сразу.
    const againKey = `${runId}/again`;
    if (!cache.has(againKey)) cache.set(againKey, await github("POST", `/actions/runs/${runId}/rerun-failed-jobs`));
    const again = cache.get(againKey);
    if (again.status !== 201) {
      if (again.status >= 500 || again.status === 429 || !again.status) return "";
      await fail(`Сборка не удалась (${why}), GitHub не дал повторить: ${again.status}`);
      return "failed";
    }
    await doc.ref.update({ attempts: done + 1, restartedAt: T(now()), lastWhy: why });
    log.log(`saas-gateway: сборка ${doc.id} (${job.tenantId}) — ${why}, повтор ${done + 1}`);
    return "retried";
  }

  /** Раз в минуту. → { retried, accepted, failed, … } */
  async function tick() {
    if (busy) return {};
    busy = true;
    const out = {};
    try {
      const all = (await db().collection("buildJobs").where("status", "==", "queued").get()).docs;
      const cache = new Map();
      for (const doc of all) {
        const job = doc.data();
        const from = Math.max(ms(job.createdAt), ms(job.restartedAt));
        if (!job.tenantId || now() - from < ASK_AFTER_MS) continue;
        try {
          const r = await check(doc, all, cache);
          if (r) out[r] = (out[r] || 0) + 1;
        } catch (e) { log.error(`saas-gateway: сторож сборок, ${doc.id}: ${e.message || e}`); }
      }
    } finally { busy = false; }
    return out;
  }

  /** Сборка сообщила о сбое: true — повторим, отмечать упавшей рано. */
  async function keepForRetry(doc, { errorMessage, runUrl }) {
    const job = doc.data();
    const runId = Number(job.runId) || Number((/\/runs\/(\d+)/.exec(String(runUrl || "")) || [])[1]) || 0;
    if (job.status !== "queued" || !runId || (Number(job.attempts) || 0) >= RETRY_NET) return false;
    await doc.ref.update({ runId, lastError: String(errorMessage || "").slice(0, 200) });
    return true;
  }

  /**
   * «Вышла новая версия» GitHub сообщает серверу сам — и так же может не
   * достучаться (27.12.2026: 136 секунд без соединения, кассы остались без
   * срочного обновления). prev — о чём сервер уже знает: { sha, at }.
   * → { sha, urgent } — пропущенная версия, иначе null.
   */
  async function missedRelease(prev, notifyWorkflow) {
    const r = await github("GET", `/actions/workflows/${notifyWorkflow}/runs?branch=production&per_page=5`);
    const run = r.status === 200 && ((r.json && r.json.workflow_runs) || []).find((x) => x.conclusion !== "skipped" && x.conclusion !== "cancelled");
    // Дошло — prev записан позже запуска. Итог запуска не смотрим: не
    // достучавшись, он завершается без ошибки — ждёт, что спросим сами.
    const same = run && run.head_sha === prev.sha && run.event !== "workflow_dispatch";
    if (!run || same || !(Date.parse(run.created_at) > prev.at)) return null;
    // Ещё пробует — даём ей время.
    if (run.status !== "completed" && now() - Date.parse(run.created_at) < 6 * MIN) return null;
    let text = String((run.head_commit && run.head_commit.message) || "");
    const c = await github("GET", `/commits?sha=${run.head_sha}&per_page=15`);
    for (const x of c.status === 200 && Array.isArray(c.json) ? c.json : []) {
      if (x.sha === prev.sha || Date.parse(x.commit.committer.date) <= prev.at) break;
      text += `\n${x.commit.message}`;
    }
    return { sha: run.head_sha, urgent: run.event === "workflow_dispatch" || text.includes("[rollout now]") };
  }

  return { tick, keepForRetry, missedRelease };
}

module.exports = { createBuildWatch, buildSince, retriesFor };
