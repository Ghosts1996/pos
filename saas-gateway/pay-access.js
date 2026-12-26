"use strict";
/**
 * Кому сервер работает без оплаты, а кому нет — одно место для всех адресов.
 *
 * 1. ROUTE_ACCESS — у каждого адреса пометка. Новый адрес без пометки не
 *    пройдёт test.pay-access.js: молча бесплатным он не станет.
 * 2. cleanVenueId — номер заведения приводится к одному виду один раз, при
 *    разборе запроса: проверка оплаты и обработчик видят одну и ту же строку.
 * 3. Новые правила закрытия сначала только считают, кого закрыли бы
 *    (platformStatus/payGate.seen); включает их супер-админ в панели.
 */

const { AsyncLocalStorage } = require("node:async_hooks");

const OPERATIONAL = new Set(["trial", "active"]);
const ID_RE = /^[A-Za-z0-9_-]{1,128}$/;

/** paid — нужна оплата; new — станет платным, когда включат строгий режим;
 *  остальное открыто, и сказано почему. */
const GROUPS = {
  paid: `/telegramSetup /telegramLinkCode /telegramAccess /telegramNotify /telegramJoinChain
    /maxSetup /maxLinkCode /maxAccess /maxNotify /maxJoinChain
    /guestPayStart /guestBookingPay /kassaPayStart /guestDeliveryOrder /guestDeliveryQuote
    /courierAdminList /courierAdminSave /courierAdminWelcome /courierAdminEnable /courierAdminCash /courierAdminAssign
    /courierAdminRates /courierAdminReport /deliverySettings /deliverySettingsSave /deliveryVenuePos /deliveryMenuSave
    /deliveryServices /deliveryServicesSave /deliveryExtQuote /deliveryExtCall /deliveryExtApprove
    /createBuildJob /rolloutApps /dataMigrate /inviteTenantMember
    /apiKeys /webhooks /guestReviews /guestWallet /foodcost /stock /productHint /hallImport /tobaccoShelf /barShelf /aiReport
    /mercury /edo /onec /accountingMail /finance /taxes /bankStatement /ledger /connectors /antifraud /vision
    /advisor /chainOps /aggregatorLink /boardLink /kioskLink /telephonyLink /venueMail /guestSegments /guestCampaign
    /aiProxy /guestMenuTranslate /menuImportAi /invoiceImportAi
    /uploadMenuImage /uploadBrandingLogo /uploadBrandingIcon`,
  new: "/onlinePayCheck /aiKeyProbe /chainPointJoin /publicMenu",
  // Вход и свой аккаунт.
  auth: `/auth/login /auth/signup /auth/anonymous /auth/refresh /auth/logout /auth/exchange /auth/custom /auth/apply /auth/reauth
    /auth/password /auth/me /sendAuthEmail /revokeAdminSessions /recordAdminLogin`,
  // Оплата и тариф: неоплативший должен иметь возможность заплатить.
  billing: `/createCheckoutSession /createBankInvoice /cancelBankInvoice /cancelSubscription /resumeSubscription /changeTrialPlan
    /changePlan /planSwitchQuote /convertTenantToChain /convertChainToSingle /chainPoints /chainLocationQuote /chainLocationCheckout
    /createTenant /createChain /checkSeller /slugAvailable /venueReferral /venueShowcase /robokassaResult /robokassaSuccess /robokassaFail`,
  // Уже начатое: деньги гостя, заказ в пути, отключение подключений.
  finish: `/guestPayStatus /guestPayNotify /guestPayRobokassa /kassaPayStatus /kassaPayCancel /guestDeliveryCancel /guestDeliveryInfo
    /deliveryExtCancel /telegramStatus /telegramUnlink /maxStatus /maxUnlink /dataMigrateStatus`,
  // Свои данные, права гостя и закон о персональных данных.
  data: `/exportBackup /createDataRequest /requestGuestDataDeletion /resolveDataRequest /findGuest /anonymizeGuest /deleteGuestData
    /courierAdminForget /recordImportConsent /guestAdsConsent /registerGuestRecovery /restoreGuestSession /guestLoginCode`,
  // Касса и приложения: узнать заведение, подключиться, обновиться, показать «оплатите».
  device: `/resolveTenantBySlug /findTableVenue /resolveChainBySlug /getDownloadUrl /appUpdate /deviceIdentify /removeDevice /restoreDevice
    /purgeDevice /disableDevice /enableDevice /disableTenant /enableTenant /pinPepper /kassaLease /invalidateTenantCache /createDemoTenant /deleteDemoTenant`,
  // Запись в базу закрывает dataWriteGate; читать свои данные можно всегда.
  // GET-страницы и файлы: подписанные ссылки, ключи (их проверяет модуль), публичное.
  get: `/health /kassaLeaseKey /publicPlans /publicShowcase /clientError /downloadBuild /publicGuestApk /guestDemoApk /courierApk /zcApk /windowsDemo
    /brandingLogoFile /guestManifest /deliveryAddress /bookingGuest /courierTrack /courierPing /staffWho /staffMoment /vcPost /vcPost/font/
    /supportDoc /supportFile /tenantStaticData /partnerOptOut /db/status /auth/status /guestPayDone /guestPayDemo /vision/sign /vision/sign.svg
    /courier /courier/ /board /kiosk /map/`,
  // Ключ заведения вместо входа: оплату проверяет сам модуль (isOperational).
  key: `/tgHook/ /maxHook/ /api/v1/vision/inbound/ /api/v1/connect/ /api/v1 /api/v1/ /courier/api/ /board/ /kiosk/ /agg/ /tel/`,
  db: "/db/get /db/query /db/commit /db/session /db/listen",
  support: `/supportUpload /supportBotLink /supportSend /supportSiteSend /supportSiteMessages /supportCabinetMessages /supportTicketList
    /supportTicketMessages /supportTicketStatus /supportPartnerSend /supportPartnerMessages`,
  // Платформа: супер-админ, дилеры и менеджеры, сборщик, свои службы.
  platform: `/supportBotSetup /supportBotStatus /supportBotGroupCode /supportBotPurgeForeign /supportBotAiCheck /supportAdminTickets /supportAdminSend /supportKnowledge
    /partnerMe /partnerAcceptTerms /partnerInvite /partnerDashboard /partnerInviteInfo /partnerTgLink /partnerNewLink /partnerPayoutDetails
    /partnerPayoutRequest /partnerPayoutReceipt /partnerPayoutConfirm /partnerTgAuth /partnerAct /partnerAdminPayoutReject /partnerAdminAct
    /partnerAdminPayoutsCsv /partnerAdminList /partnerAdminPartner /partnerAdminSave /partnerAdminSettings /partnerAdminPayout
    /partnerAdminReverse /partnerAdminBot /partnerAdminContract /dealer /dealerDoc /dealerAdmin /dealerAdminDoc
    /adminShowcase /adminInbox /adminPayGate /setBillingEventTest /completeBuildJob /authBackend /internal/platform /changeTenantPlan
    /grantBonusPeriod /adminDeleteTenant /adminPurgeDemos /markBankInvoicePaid /markBankInvoiceReceipt /savePlatformLegal /recalculateUsage
    /overrideSubscription /savePlan /applyPlanCatalog /deletePlan /securityStatus /runCertificateCheck /robokassaCheck /runBackup
    /downloadBackup /reprovisionDomain /blockEntry /unblockEntry /securityDevices /piiMigration /grantSuperAdmin /revokeSuperAdmin`,
};
const ROUTE_ACCESS = new Map();
for (const [group, list] of Object.entries(GROUPS)) for (const r of list.split(/\s+/).filter(Boolean)) ROUTE_ACCESS.set(r, group);

/** Номер заведения или сети: обрезанный; "" — не прислали; null — не номер. */
function cleanVenueId(v) {
  if (v === undefined || v === null) return "";
  if (typeof v !== "string") return null;
  const id = v.trim();
  return id === "" || ID_RE.test(id) ? id : null;
}

/** Почему заведение (или сеть) не работает: "" — работает; «!» в начале — это
 *  новое правило, до строгого режима только записываем. */
function statusProblem(d) {
  if (!d) return "";
  if (typeof d.status === "string" && d.status !== "") return OPERATIONAL.has(d.status) ? "" : "unpaid";
  return "!no-status";
}

/** Заведение вместе с его сетью. */
function venueProblem(tenant, chain) {
  const own = statusProblem(tenant);
  if (own === "unpaid") return own;
  if (tenant && tenant.chainId) {
    const c = chain ? statusProblem(chain) : "!no-chain";
    if (c === "unpaid") return c;
    return own || c;
  }
  return own;
}

function createPayAccess({ db, admin, now = () => Date.now(), log = console }) {
  const ctx = new AsyncLocalStorage();
  const stateRef = () => db().collection("platformStatus").doc("payGate");
  let state = { at: 0, strict: false };
  const seen = new Map(); // `${reason}|${route}|${id}` → раз
  let saved = 0;

  async function isStrict() {
    if (now() - state.at > 30000) {
      const d = (await stateRef().get().catch(() => null))?.data() || {};
      state = { at: now(), strict: d.strict === true };
    }
    return state.strict;
  }

  /** Записать, кого закрыло бы новое правило. Только номера и счётчики. */
  function note(reason, route, id) {
    const key = `${reason}|${route}|${id}`;
    if (seen.size < 5000 || seen.has(key)) seen.set(key, (seen.get(key) || 0) + 1);
    if (now() - saved > 60000) { saved = now(); flush().catch((e) => log.error(`pay-access: ${e.message || e}`)); }
  }

  async function flush() {
    if (!seen.size) return;
    const list = [...seen.entries()];
    seen.clear();
    await db().runTransaction(async (tx) => {
      const d = (await tx.get(stateRef())).data() || {};
      const venues = { ...(d.venues || {}) };
      const routes = { ...(d.routes || {}) };
      for (const [key, n] of list) {
        const [reason, route, id] = key.split("|");
        const v = venues[id] || { n: 0, reasons: [] };
        venues[id] = { n: v.n + n, reasons: [...new Set([...v.reasons, reason])].slice(0, 6), at: now() };
        routes[`${reason} ${route}`] = (routes[`${reason} ${route}`] || 0) + n;
      }
      const keep = Object.entries(venues).sort((a, b) => b[1].at - a[1].at).slice(0, 500);
      tx.set(stateRef(), { ...d, venues: Object.fromEntries(keep), routes, since: d.since || admin.firestore.Timestamp.fromMillis(now()) });
    });
  }

  /** Закрыть ли: обычная неоплата — сразу; новое правило — только в строгом режиме. */
  async function closed(problem, route, id) {
    if (!problem) return false;
    if (problem[0] !== "!") return true;
    if (await isStrict()) return true;
    note(problem.slice(1), route, id);
    return false;
  }

  /**
   * Сколько живых заведений работают без понятной оплаты. Подписку смотрим
   * тоже: без неё или без даты окончания заведение не закроется никогда.
   */
  async function report() {
    const [ts, cs, ss] = await Promise.all(["tenants", "chains", "subscriptions"].map((c) => db().collection(c).get()));
    const chains = new Map(cs.docs.map((d) => [d.id, d.data()]));
    const subs = new Map(ss.docs.map((d) => [d.id, d.data()]));
    const out = { venues: 0, working: 0, noStatus: 0, fromSubscription: 0, willClose: 0, noChain: 0, noSubscription: 0, noEndDate: 0, subscriptionEnded: 0 };
    const list = [];
    for (const doc of ts.docs) {
      const t = doc.data();
      if (t.status === "deleted" || t.demo === true || t.isDemo === true) continue;
      const chain = t.chainId ? chains.get(t.chainId) : null;
      if (chain && (chain.demo === true || chain.isDemo === true)) continue;
      out.venues += 1;
      const p = venueProblem(t, chain);
      if (p === "unpaid") continue;
      out.working += 1;
      const why = [];
      const sub = subs.get(t.chainId || doc.id);
      if (p === "!no-status") {
        out.noStatus += 1; why.push("нет статуса");
        const next = statusFrom(t, chain, sub);
        if (next) out.fromSubscription += 1;
        if (!OPERATIONAL.has(next)) out.willClose += 1;
      }
      if (p === "!no-chain") { out.noChain += 1; out.willClose += 1; why.push("сеть не найдена"); }
      if (!sub) { out.noSubscription += 1; why.push("нет подписки"); } else if (!OPERATIONAL.has(sub.status)) {
        out.subscriptionEnded += 1; why.push("подписка закончилась, а заведение открыто");
      } else if (!(sub.status === "trial" ? sub.trialEndsAt : sub.currentPeriodEnd)) { out.noEndDate += 1; why.push("нет даты окончания"); }
      if (why.length) list.push({ id: doc.id, name: String(t.name || "").slice(0, 80), why: why.join(", ") });
    }
    await flush();
    const st = (await stateRef().get()).data() || {};
    return { ...out, list: list.slice(0, 200), strict: st.strict === true, routes: st.routes || {}, seenVenues: Object.keys(st.venues || {}).length };
  }

  /** Статус заведения без статуса — по его подписке; не из чего — "". */
  function statusFrom(t, chain, sub) {
    if (t.chainId) return chain && statusProblem(chain) === "" ? "active" : "";
    return sub && typeof sub.status === "string" ? sub.status : "";
  }

  /** Строгий режим. Перед включением — статус из подписки тем, у кого его нет:
   *  кто оплатил, работает дальше без перерыва. */
  async function setStrict(on, uid) {
    let filled = 0;
    if (on) {
      const ts = await db().collection("tenants").get();
      for (const doc of ts.docs) {
        const t = doc.data();
        if (statusProblem(t) !== "!no-status") continue;
        const chain = t.chainId ? (await db().collection("chains").doc(t.chainId).get()).data() : null;
        const sub = (await db().collection("subscriptions").doc(doc.id).get()).data();
        const status = statusFrom(t, chain, sub);
        if (!status) continue;
        await doc.ref.update({ status, statusFilledAt: admin.firestore.Timestamp.fromMillis(now()) });
        filled += 1;
      }
    }
    await stateRef().set({ strict: on === true, strictAt: admin.firestore.Timestamp.fromMillis(now()), strictBy: uid || "" }, { merge: true });
    state = { at: 0, strict: false };
    return filled;
  }

  /** Один раз — владельцу платформы: только числа, без названий и номеров. */
  async function digestOnce(send) {
    const d = (await stateRef().get()).data() || {};
    if (d.strict === true || d.digestAt) return "";
    const r = await report();
    const line = (n, text) => (n ? `\n• ${n} — ${text}` : "");
    const text = `🧮 <b>Работа без оплаты</b>\nЖивых заведений: ${r.venues}, работают: ${r.working}.`
      + (line(r.noStatus, `без отметки об оплате${r.fromSubscription ? ` (у ${r.fromSubscription} она возьмётся из подписки)` : ""}`)
        + line(r.noChain, "числятся в сети, которой нет") + line(r.noSubscription, "без подписки")
        + line(r.subscriptionEnded, "подписка закончилась, а заведение открыто") + line(r.noEndDate, "подписка без даты окончания")
        || "\nЗаведений с непонятной оплатой нет.")
      + `\nЕсли включить строгий режим, закроется: <b>${r.willClose}</b>. Включаете вы: Панель → «Заведения» → «Работа без оплаты», там же видно, какие.`;
    if (!(await send(text))) return ""; // бот не подключён — пришлём в другой раз
    await stateRef().set({ digestAt: admin.firestore.Timestamp.fromMillis(now()) }, { merge: true });
    return text;
  }

  return { ctx, isStrict, closed, note, flush, report, setStrict, digestOnce };
}

module.exports = { createPayAccess, ROUTE_ACCESS, OPERATIONAL, cleanVenueId, statusProblem, venueProblem };
