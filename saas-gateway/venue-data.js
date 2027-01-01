"use strict";
/**
 * Данные заведения, которые лежат не под его документом: имена и телефоны в
 * справочнике в РФ (pii-gateway), курьеры и их ставки, кампания «Вернуть
 * гостя», боты, ключи и состояния подключений. Два случая:
 *
 *  • заведение перевели в сеть или обратно — корень общих данных сменился
 *    (tenants/{t} ↔ chains/{c}, в справочнике t ↔ chain:c, у курьеров
 *    t_t ↔ c_c): профили, бонусы и всё остальное переносит move();
 *  • данные заведения стёрты (срок хранения вышел, удалено владельцем
 *    платформы) — purge() убирает и то, что вне документа.
 *
 * Задание сначала записывается в venueDataJobs, потом выполняется: справочник
 * не ответил или сервер перезапустился — runAll() доделает через час.
 * heal() один раз доводит до конца переводы, сделанные прежними версиями.
 */

/** Документы с номером заведения вместо имени: состояния и настройки подключений. */
const STATE_DOCS = [
  "advisorState", "mercury", "mercuryState", "edo", "edoState", "onec", "onecState", "foodcostState", "expiryState",
  "taxState", "staffScheduleState", "journalState", "supplierDebtState", "visionTenants", "webhookState", "connectorState", "pinPeppers",
];
/** Коллекции, где заведение — в поле tenantId: ключи и адреса подключений. */
const KEY_COLS = ["aggregatorKeys", "apiKeys", "boardKeys", "kioskKeys", "telephonyKeys", "visionKeys", "webhooks", "connectors",
  "webhookQueue", "connectorQueue", "billLinks"];
/** Переводы меню гостя: menuTranslations/{заведение}_{язык}. */
const TRANSLATED = ["en", "zh", "tr", "de", "ar", "es", "os"];
/** Настройки «одного корня»: t_<заведение> или c_<сеть>. */
const ROOT_DOCS = ["guestCampaigns", "deliveryServices", "walletState", "courierSettings", "venueMail"];
/** Поля «Приведи коллегу»: переезжают вместе с подпиской. */
const REFERRAL_FIELDS = ["vrefCode", "referralMonths", "referredBy", "referralRewardedAt", "referralRewardSkipped"];

function createVenueData({ db, admin, pii, courier, bots = null, migrate = async () => {}, now = () => Date.now(), log = console }) {
  const jobs = () => db().collection("venueDataJobs");
  const ts = () => admin.firestore.Timestamp.fromMillis(now());
  const tenantRef = (t) => db().collection("tenants").doc(t);
  const chainRef = (c) => db().collection("chains").doc(c);

  /** Поля «Приведи коллегу» из прежнего корня — в документ нового; из прежнего
   *  убрать, иначе приглашённый считался бы дважды. */
  const referralOf = (d) => Object.fromEntries(REFERRAL_FIELDS.filter((k) => d && d[k] !== undefined).map((k) => [k, d[k]]));
  const referralOff = (d) => Object.fromEntries(Object.keys(referralOf(d)).map((k) => [k, admin.firestore.FieldValue.delete()]));

  /** Код приглашения указывает на подписку — теперь на новую. */
  async function repointReferral(code, billingId, isChain) {
    if (!code) return;
    const ref = db().collection("venueReferralCodes").doc(String(code));
    if ((await ref.get()).exists) await ref.set({ billingId, isChain }, { merge: true });
  }

  // ------------------------------------------------------------- переезд

  /** Шаги не ждут друг друга: справочник не ответил — курьеры и подарки всё
   *  равно на месте. Каждый шаг можно повторить, повтор ничего не портит. */
  async function steps(list) {
    let first = null;
    for (const f of list) {
      try {
        await f();
      } catch (e) {
        first = first || e;
      }
    }
    if (first) throw first;
  }

  /**
   * keep — перевод прошлых версий: копируем, прежнее не удаляем; gentle — то,
   * что на новом месте уже есть, главнее. Профили гостей переезжают один раз
   * (migrated): к повтору задания ими уже пользуются на новом месте.
   */
  async function doMove({ id = "", tenantId, chainId, to, keep = false, gentle = false, migrated = false }) {
    const t = (await tenantRef(tenantId).get()).data();
    if (!t || t.status === "deleted") return;
    const live = t.chainId ? String(t.chainId) : "";
    // Пока задание ждало, заведение вышло из этой сети: вернёт данные обратный
    // перевод, а этот увёз бы их в чужое место.
    if (to === "chain" && live !== chainId) return;
    const from = to === "chain" ? `t_${tenantId}` : `c_${chainId}`;
    const dest = to === "chain" ? `c_${chainId}` : `t_${tenantId}`;
    // Настройки — только при самом переводе. Давним переводам их не
    // возвращаем: владелец не ждёт, что у него снова пойдут подарки гостям.
    const settings = !keep && !gentle;
    await steps([
      // Гости, бонусы, их история: копия в новое место, потом удаление прежнего —
      // прерванный перенос продолжается с того же места.
      async () => {
        if (keep || migrated) return;
        await migrate({ tenantId, chainId, to, onlyMissing: gentle });
        if (id) await jobs().doc(id).set({ migrated: true }, { merge: true });
      },
      async () => {
        if (!pii.enabled()) return;
        // Кто просил удалить свои данные — в новом месте тоже без имени и телефона.
        const root = to === "chain" ? chainRef(chainId) : tenantRef(tenantId);
        const erased = (await root.collection("clients").where("anonymized", "==", true).get()).docs.map((d) => d.id);
        const base = { tenantId, kind: "pii_rekey", chainId, to };
        for (let i = 0; i < erased.length; i += 1000) await pii.call({ ...base, erased: erased.slice(i, i + 1000), move: false });
        await pii.call({ ...base, ...(keep ? { keep: true } : {}) });
      },
      () => courier.moveRoot(from, dest, tenantId),
      async () => { if (settings) await moveRootDoc("guestCampaigns", from, dest, campaignRoot(dest)); }, // «Вернуть гостя»
      // Ключ службы доставки, подключённый сетью. Свой ключ точки и в сети
      // работает по прежнему адресу — его не трогаем.
      async () => { if (settings && to === "tenant") await moveRootDoc("deliveryServices", from, dest); },
      // Почта для чеков, подключённая на всю сеть, — так же.
      async () => { if (settings && to === "tenant") await moveRootDoc("venueMail", from, dest); },
      async () => { if (settings && to === "tenant") await moveAi(tenantId, chainId); },
      () => moveConsents(from, dest),
      async () => { if (keep) await copyMissing(tenantRef(tenantId).collection("walletOps"), chainRef(chainId).collection("walletOps")); },
    ]);
    // Заведение уже в другой сети — данные нужны там.
    if (to === "tenant" && live) await doMove({ tenantId, chainId: live, to: "chain", gentle: true });
  }

  /** Документ настроек одного корня: в новом месте — если своего там нет. */
  async function moveRootDoc(col, from, dest, fields = {}) {
    const src = await db().collection(col).doc(from).get();
    if (!src.exists) return;
    const dst = db().collection(col).doc(dest);
    if (!(await dst.get()).exists) await dst.set({ ...src.data(), ...fields });
    await src.ref.delete();
  }

  /** Настройки и ключ ИИ у сети общие и важнее прежних настроек точки — она
   *  снова одна и продолжает работать с ними же. (В сеть не переносим: пока у
   *  сети своих нет, действуют настройки точки.) */
  async function moveAi(tenantId, chainId) {
    const [src, dst] = [chainRef(chainId), tenantRef(tenantId)].map((r) => r.collection("meta"));
    if (!(await src.doc("aiSettings").get()).exists) return;
    for (const id of ["aiSecrets", "aiSettings"]) {
      const d = await src.doc(id).get();
      if (d.exists) await dst.doc(id).set(d.data());
      else await dst.doc(id).delete();
    }
    for (const id of ["aiSettings", "aiSecrets"]) await src.doc(id).delete();
  }

  /** Кампания и согласия помнят свой корень полями. */
  function campaignRoot(key) {
    return { scope: key.startsWith("c_") ? "chain" : "tenant", rootId: key.slice(2) };
  }

  /** Согласия гостей на подарки и предложения — доказательство: переезжают
   *  с номером гостя, иначе «Вернуть гостя» считал бы, что согласия нет. */
  async function moveConsents(from, dest) {
    const col = db().collection("adsConsents");
    const docs = (await col.where("rootKey", "==", from).get()).docs;
    for (let i = 0; i < docs.length; i += 200) {
      const batch = db().batch();
      let n = 0;
      for (const d of docs.slice(i, i + 200)) {
        const ref = col.doc(`${dest}__${d.id.slice(from.length + 2)}`);
        if ((await ref.get()).exists) continue; // там своё согласие — прежнее остаётся доказательством
        batch.set(ref, { ...d.data(), rootKey: dest, ...campaignRoot(dest), movedFrom: from });
        batch.delete(d.ref);
        n++;
      }
      if (n) await batch.commit();
    }
  }

  /** Документы, которых в новом месте нет: копия, прежние остаются. */
  async function copyMissing(src, dst) {
    const docs = (await src.get()).docs;
    for (let i = 0; i < docs.length; i += 200) {
      const part = docs.slice(i, i + 200);
      const have = await Promise.all(part.map((d) => dst.doc(d.id).get()));
      const batch = db().batch();
      let n = 0;
      part.forEach((d, k) => { if (!have[k].exists) { batch.set(dst.doc(d.id), d.data()); n++; } });
      if (n) await batch.commit();
    }
  }

  // ------------------------------------------------------------ удаление

  async function doPurge({ tenantId, chainId, lastPoint }) {
    const roots = [`t_${tenantId}`, ...(lastPoint && chainId ? [`c_${chainId}`] : [])];
    await steps([
      async () => {
        if (pii.enabled()) await pii.call({ tenantId, kind: "pii_purge", ...(chainId ? { chainId } : {}), ...(lastPoint ? { chain: true } : {}) });
      },
      ...roots.map((root) => async () => {
        await courier.purgeRoot(root);
        for (const col of ROOT_DOCS) await db().collection(col).doc(root).delete();
      }),
      async () => {
        for (const col of STATE_DOCS) {
          const ref = db().collection(col).doc(tenantId);
          for (const sub of await ref.listCollections()) for (const d of (await sub.get()).docs) await d.ref.delete();
          await ref.delete();
        }
        for (const lang of TRANSLATED) await db().collection("menuTranslations").doc(`${tenantId}_${lang}`).delete();
      },
      async () => {
        for (const col of KEY_COLS) {
          for (const d of (await db().collection(col).where("tenantId", "==", tenantId).get()).docs) await d.ref.delete();
        }
      },
      async () => { if (bots) await bots.forget(tenantId, { chainAlive: !!chainId && !lastPoint }); },
    ]);
  }

  // -------------------------------------------------------------- очередь

  const RUN = { move: doMove, purge: doPurge };
  const running = new Set();
  const QUICK_TRIES = 5; // справочник перезапускается при обновлении — минуту, не час

  async function runJob(id, job) {
    if (running.has(id) || !RUN[job.op]) return false;
    running.add(id);
    try {
      await RUN[job.op]({ ...job, id });
      await jobs().doc(id).delete();
      return true;
    } catch (e) {
      const text = String((e && e.message) || e).slice(0, 300);
      const tries = (Number(job.tries) || 0) + 1;
      log.error(`venue-data: ${job.op} ${job.tenantId} не закончено, повторим: ${text}`);
      await jobs().doc(id).set({ tries, lastError: text, lastTryAt: ts() }, { merge: true }).catch(() => {});
      if (tries < QUICK_TRIES) {
        const timer = setTimeout(() => runPending().catch(() => {}), tries * 60000);
        if (timer.unref) timer.unref();
      }
      return false;
    } finally {
      running.delete(id);
    }
  }

  async function add(job) {
    const ref = jobs().doc();
    const doc = { tries: 0, ...job, createdAt: ts() };
    await ref.set(doc);
    return runJob(ref.id, doc);
  }

  /** Заведение стало точкой сети (to: "chain") или снова само по себе ("tenant"). */
  const move = ({ tenantId, chainId, to, keep = false }) => add({ op: "move", tenantId, chainId, to, keep });

  /** Данные заведения стёрты — убрать и всё, что вне его документа. */
  const purge = ({ tenantId, chainId = null, lastPoint = false }) => add({ op: "purge", tenantId, chainId, lastPoint });

  /**
   * Переводы, сделанные до этого модуля: справочник, курьеры и история
   * депозитов остались у заведения. Копируем в сеть, прежнее не удаляем.
   */
  async function heal() {
    const mark = db().collection("meta").doc("venueDataHeal");
    if (((await mark.get()).data() || {}).done === true) return 0;
    let ok = true;
    let n = 0;
    const once = async (job) => {
      try {
        await doMove(job);
        n++;
      } catch (e) {
        ok = false;
        log.error(`venue-data: перевод ${job.tenantId} не доведён: ${(e && e.message) || e}`);
      }
    };
    // Сначала сети, которые снова стали одним заведением, потом — точки сетей.
    for (const c of (await db().collection("chains").where("status", "==", "dissolved").get()).docs) {
      const sub = (await db().collection("subscriptions").doc(c.id).get()).data() || {};
      if (sub.supersededByTenantId) await once({ tenantId: String(sub.supersededByTenantId), chainId: c.id, to: "tenant", gentle: true });
    }
    for (const t of (await db().collection("tenants").get()).docs) {
      const d = t.data() || {};
      if (!d.chainId || d.demo === true || d.status === "deleted") continue;
      await once({ tenantId: t.id, chainId: String(d.chainId), to: "chain", keep: true });
    }
    if (ok) await mark.set({ done: true, at: ts(), n });
    if (n) log.log(`venue-data: проверено переводов между заведением и сетью — ${n}${ok ? "" : ", не все: повторим через час"}`);
    return n;
  }

  /** По очереди создания: заведение могли перевести в сеть и тут же обратно. */
  async function runPending() {
    const docs = (await jobs().get()).docs;
    const at = (d) => { const c = d.data().createdAt; return c && c.toMillis ? c.toMillis() : 0; };
    for (const d of docs.sort((a, b) => at(a) - at(b))) await runJob(d.id, d.data());
  }

  async function runAll() {
    await runPending();
    await heal();
  }

  return { move, purge, heal, runAll, referralOf, referralOff, repointReferral };
}

module.exports = { createVenueData, REFERRAL_FIELDS, STATE_DOCS, KEY_COLS, ROOT_DOCS };
