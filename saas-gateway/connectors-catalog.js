"use strict";
// Каталог готовых шаблонов подключений (Кабинет · «Настройки» → «Коннекторы»).
//
// Шаблон — это заготовка универсального коннектора: что ZalPOS отправляет
// (события) и что принимает (проходы СКУД, номера отеля, расходы, проводки),
// как подписывается запрос. Адрес и ключ берутся в кабинете той системы.
// Поля API у разных систем разные — при подключении их сверяют один раз
// (шаблон тела запроса можно поправить). Сотни других сервисов подключаются
// через российские платформы интеграций Albato и ApiX-Drive: им ZalPOS
// отдаёт события и от них принимает данные теми же адресами.
//
// mode: out — только отправка; in — только приём; both — оба; api — система
// сама читает открытый API ZalPOS (ключ — «Настройки» → «Открытый API»).
// accepts: что принимаем — skud (проходы), pms (номера отеля), expense
// (расходы), entry (бухгалтерские проводки).

const CATEGORIES = {
  pms: "Отели (PMS)",
  skud: "СКУД и учёт рабочего времени",
  budget: "Бюджетирование и управленческий учёт",
  accounting: "Бухгалтерия",
  crm: "CRM и задачи",
  marketing: "Маркетинг и сквозная аналитика",
  bi: "BI и отчёты",
  stock: "Склад и закупки",
  platform: "Платформы интеграций (сотни сервисов)",
  custom: "Свой сервис",
};

const TIPS = {
  pms: "Отель получает закрытые чеки ресторана (если стол назван «Номер 214» — в событии будет поле room) и может сам забрать начисления на номер: GET …/charges?room=214. Отель присылает заезд и выезд — касса знает занятые номера. Имена гостей отеля ZalPOS не принимает.",
  skud: "Контроллер или сервер СКУД вызывает адрес ZalPOS при проходе (HTTP-уведомление / «вызов URL»). Карту или код сопоставляете с сотрудником в кабинете — приход и уход видно рядом с графиком смен. Фото и биометрию ZalPOS не принимает.",
  budget: "Система бюджетирования получает выручку за день (finance.daily), итоги месяца по счетам (ledger.month) и закрытые чеки; обратно присылает расходы (аренда, услуги) и проводки — они попадают в «Прибыль и деньги» и «Бухгалтерию». Поля API сверьте с документацией системы.",
  accounting: "Бухгалтерия получает итоги дня и месяца, может присылать проводки (оплаты поставщикам, налоги). Для 1С есть отдельный обмен «1С по сети» (OData) в «Бухгалтерия» → «Для бухгалтера».",
  crm: "CRM получает закрытые чеки, брони и отзывы (без имён и телефонов гостей) — для задач менеджерам и сделок.",
  marketing: "Сервис получает события чеков и броней без персональных данных — для сквозной аналитики выручки по каналам.",
  bi: "BI-система сама читает данные по открытому API ZalPOS (продажи, смены, склад, бухгалтерия) по ключу из «Настройки» → «Открытый API».",
  stock: "Складская система получает закрытые чеки и сигналы о низком остатке; накладные удобнее загружать через ЭДО или фото.",
  platform: "Платформа интеграций подключается к сотням сервисов: ZalPOS отдаёт ей события, а она пересылает их куда нужно (таблицы, CRM, мессенджеры, бухгалтерия) и может присылать расходы и проводки обратно.",
  custom: "Свой сервер: ZalPOS отправляет события JSON с подписью HMAC-SHA256 и принимает данные по секретному адресу.",
};

const OUT_SALES = ["order.closed", "order.refunded", "shift.closed"];
const OUT_FIN = ["finance.daily", "ledger.month", "order.closed", "order.refunded"];
const OUT_CRM = ["order.closed", "reservation.created", "reservation.updated", "review.created"];

// [id, название, категория, mode, accepts, события, авторизация]
const RAW = [
  // Отели
  ["bnovo", "Bnovo", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["travelline", "TravelLine", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["kontur-hotel", "Контур.Отель", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["shelter", "Shelter", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["logus", "Logus HMS", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["edelweiss", "Эдельвейс", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["otelms", "OtelMS", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["1c-hotel", "1С:Отель", "pms", "both", ["pms"], ["order.closed"], "basic"],
  ["opera", "Opera PMS (через интегратора)", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["fidelio", "Fidelio Suite8 (через интегратора)", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["protel", "protel (через интегратора)", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  ["pms-any", "Любая PMS по HTTP", "pms", "both", ["pms"], ["order.closed"], "bearer"],
  // СКУД
  ["perco", "PERCo", "skud", "in", ["skud"], [], "sign"],
  ["sigur", "Sigur", "skud", "in", ["skud"], [], "sign"],
  ["parsec", "Parsec", "skud", "in", ["skud"], [], "sign"],
  ["bolid", "Болид «Орион»", "skud", "in", ["skud"], [], "sign"],
  ["rusguard", "RusGuard", "skud", "in", ["skud"], [], "sign"],
  ["ironlogic", "Iron Logic", "skud", "in", ["skud"], [], "sign"],
  ["zkteco", "ZKTeco", "skud", "in", ["skud"], [], "sign"],
  ["hik-access", "Hikvision (контроллеры доступа)", "skud", "in", ["skud"], [], "sign"],
  ["dahua-access", "Dahua (контроллеры доступа)", "skud", "in", ["skud"], [], "sign"],
  ["biosmart", "BioSmart (без передачи биометрии)", "skud", "in", ["skud"], [], "sign"],
  ["skud-any", "Любой СКУД с «вызовом URL»", "skud", "in", ["skud"], [], "sign"],
  // Бюджетирование
  ["planfact", "ПланФакт", "budget", "both", ["expense", "entry"], OUT_FIN, "header"],
  ["fintablo", "Финтабло", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["adesk", "Adesk", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["seeneco", "Seeneco", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["finansist", "Финансист", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["1c-uh", "1С:Управление холдингом", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["1c-erp", "1С:ERP", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["intalev", "ИНТАЛЕВ: Корпоративные финансы", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["budget-any", "Любая система бюджетирования", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  // Бухгалтерия
  ["1c-buh", "1С:Бухгалтерия (HTTP-сервис)", "accounting", "both", ["entry", "expense"], OUT_FIN, "basic"],
  ["elba", "Контур.Эльба", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["kontur-buh", "Контур.Бухгалтерия", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["moedelo", "Моё дело", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["sbis-buh", "СБИС Бухгалтерия", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  // CRM и задачи
  ["amocrm", "amoCRM", "crm", "out", [], OUT_CRM, "bearer"],
  ["bitrix24", "Битрикс24", "crm", "out", [], OUT_CRM, "none"],
  ["retailcrm", "RetailCRM", "crm", "out", [], OUT_CRM, "header"],
  ["megaplan", "Мегаплан", "crm", "out", [], OUT_CRM, "bearer"],
  ["yandex-tracker", "Яндекс Трекер", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["kaiten", "Kaiten", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["pyrus", "Pyrus", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  // Маркетинг
  ["roistat", "Roistat", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["calltouch", "Calltouch", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["comagic", "UIS / CoMagic", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["mindbox", "Mindbox", "marketing", "out", [], ["order.closed"], "header"],
  ["unisender", "Unisender", "marketing", "out", [], ["reservation.created"], "header"],
  ["dashamail", "DashaMail", "marketing", "out", [], ["reservation.created"], "header"],
  // BI
  ["datalens", "Yandex DataLens", "bi", "api", [], [], "none"],
  ["visiology", "Visiology", "bi", "api", [], [], "none"],
  ["modus", "Modus BI", "bi", "api", [], [], "none"],
  ["excel-pq", "Excel (Power Query)", "bi", "api", [], [], "none"],
  // Склад
  ["moysklad", "МойСклад", "stock", "out", [], ["order.closed", "stock.low"], "bearer"],
  // Платформы интеграций
  ["albato", "Albato (сотни сервисов)", "platform", "both", ["expense", "entry"], [...new Set([...OUT_SALES, ...OUT_FIN, ...OUT_CRM, "stock.low", "stoplist.changed", "delivery.status"])], "none"],
  ["apix-drive", "ApiX-Drive (сотни сервисов)", "platform", "both", ["expense", "entry"], [...new Set([...OUT_SALES, ...OUT_FIN, ...OUT_CRM, "stock.low", "stoplist.changed", "delivery.status"])], "none"],
  ["n8n", "n8n (свой сервер)", "platform", "both", ["expense", "entry", "skud", "pms"], [...OUT_SALES, ...OUT_FIN], "header"],
  ["node-red", "Node-RED (свой сервер)", "platform", "both", ["expense", "entry", "skud", "pms"], [...OUT_SALES, ...OUT_FIN], "header"],
  // Своё
  ["custom", "Свой сервер (JSON + подпись)", "custom", "both", ["expense", "entry", "skud", "pms"], OUT_SALES, "sign"],
];

const CATALOG = RAW.map(([id, name, cat, mode, accepts, events, auth]) => ({
  id, name, cat, catName: CATEGORIES[cat], mode, accepts, events, auth, tip: TIPS[cat],
}));
const byId = new Map(CATALOG.map((p) => [p.id, p]));

module.exports = { CATALOG, CATEGORIES, TIPS, presetOf: (id) => byId.get(String(id || "")) || null };
