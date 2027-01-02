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
  loyalty: "Лояльность и бонусы",
  booking: "Бронирование столов",
  reviews: "Отзывы и репутация",
  chat: "Корпоративные мессенджеры",
  hr: "Персонал и зарплата",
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
  loyalty: "Программа лояльности получает закрытые чеки (сумма, позиции, способ оплаты) — для начисления и аналитики. Номер карты гостя в событии не передаётся: свои бонусы ZalPOS уже встроены, внешняя программа — по желанию сети. Поля API сверьте с документацией системы.",
  booking: "Сервис бронирования получает брони и их изменения (дата, время, стол, гостей — без имени и телефона гостя) — чтобы загрузка зала совпадала. Поля API сверьте с документацией сервиса.",
  reviews: "Сервис отзывов получает оценки гостей после визита (без имени) — для сводной репутации по точкам.",
  chat: "Корпоративный мессенджер в России получает уведомления: закрытая смена, низкий остаток, стоп-лист, отзывы — во входящий вебхук канала.",
  hr: "Кадровая или зарплатная система получает закрытые смены (Z-отчёт) и итоги дня; отработанные часы сотрудников видно в кабинете ZalPOS.",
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
  ["elsys", "ЭЛСИС", "skud", "in", ["skud"], [], "sign"],
  ["gate", "Gate (Позитрон)", "skud", "in", ["skud"], [], "sign"],
  ["skud-any", "Любой СКУД с «вызовом URL»", "skud", "in", ["skud"], [], "sign"],
  // Бюджетирование
  ["planfact", "ПланФакт", "budget", "both", ["expense", "entry"], OUT_FIN, "header"],
  ["fintablo", "Финтабло", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["adesk", "Adesk", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["seeneco", "Seeneco", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["finansist", "Финансист", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["1c-uh", "1С:Управление холдингом", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["1c-erp", "1С:ERP", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["finolog", "Финолог", "budget", "both", ["expense", "entry"], OUT_FIN, "header"],
  ["optimacros", "Optimacros", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  ["intalev", "ИНТАЛЕВ: Корпоративные финансы", "budget", "both", ["expense", "entry"], OUT_FIN, "basic"],
  ["budget-any", "Любая система бюджетирования", "budget", "both", ["expense", "entry"], OUT_FIN, "bearer"],
  // Лояльность
  ["uds", "UDS", "loyalty", "out", [], ["order.closed", "order.refunded"], "bearer"],
  ["premiumbonus", "Premium Bonus", "loyalty", "out", [], ["order.closed", "order.refunded"], "header"],
  ["loymax", "Loymax", "loyalty", "out", [], ["order.closed", "order.refunded"], "bearer"],
  ["manzana", "Manzana Loyalty", "loyalty", "out", [], ["order.closed", "order.refunded"], "bearer"],
  ["loyalty-any", "Любая программа лояльности", "loyalty", "out", [], ["order.closed", "order.refunded"], "bearer"],
  // Бронирование
  ["restoplace", "Restoplace", "booking", "out", [], ["reservation.created", "reservation.updated"], "bearer"],
  ["remarked", "ReMarked", "booking", "out", [], ["reservation.created", "reservation.updated"], "bearer"],
  ["guestme", "GuestMe", "booking", "out", [], ["reservation.created", "reservation.updated"], "bearer"],
  ["leclick", "Leclick", "booking", "out", [], ["reservation.created", "reservation.updated"], "bearer"],
  ["booking-any", "Любой сервис бронирования", "booking", "out", [], ["reservation.created", "reservation.updated"], "bearer"],
  // Отзывы
  ["rocketdata", "Rocketdata", "reviews", "out", [], ["review.created"], "bearer"],
  ["reviews-any", "Любой сервис отзывов", "reviews", "out", [], ["review.created"], "bearer"],
  // Корпоративные мессенджеры
  ["vk-teams", "VK Teams", "chat", "out", [], ["shift.closed", "stock.low", "stoplist.changed", "review.created"], "none"],
  ["pachca", "Пачка", "chat", "out", [], ["shift.closed", "stock.low", "stoplist.changed", "review.created"], "none"],
  ["express", "eXpress", "chat", "out", [], ["shift.closed", "stock.low", "stoplist.changed", "review.created"], "none"],
  ["mattermost", "Mattermost (свой сервер)", "chat", "out", [], ["shift.closed", "stock.low", "stoplist.changed", "review.created"], "none"],
  ["rocketchat", "Rocket.Chat (свой сервер)", "chat", "out", [], ["shift.closed", "stock.low", "stoplist.changed", "review.created"], "none"],
  // Персонал и зарплата
  ["1c-zup", "1С:Зарплата и управление персоналом", "hr", "out", [], ["shift.closed", "finance.daily"], "basic"],
  ["kontur-personal", "Контур.Персонал", "hr", "out", [], ["shift.closed", "finance.daily"], "bearer"],
  ["hr-any", "Любая кадровая система", "hr", "out", [], ["shift.closed", "finance.daily"], "bearer"],
  // Бухгалтерия
  ["1c-buh", "1С:Бухгалтерия (HTTP-сервис)", "accounting", "both", ["entry", "expense"], OUT_FIN, "basic"],
  ["elba", "Контур.Эльба", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["kontur-buh", "Контур.Бухгалтерия", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["moedelo", "Моё дело", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["sbis-buh", "СБИС Бухгалтерия", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  ["1c-fresh", "1С:Фреш (облачная 1С)", "accounting", "both", ["entry", "expense"], OUT_FIN, "basic"],
  ["1c-obshchepit", "1С:Общепит", "accounting", "both", ["entry", "expense"], OUT_FIN, "basic"],
  ["1c-unf", "1С:Управление нашей фирмой", "accounting", "both", ["entry", "expense"], OUT_FIN, "basic"],
  ["buhsoft", "БухСофт", "accounting", "both", ["entry", "expense"], OUT_FIN, "bearer"],
  // CRM и задачи
  ["amocrm", "amoCRM", "crm", "out", [], OUT_CRM, "bearer"],
  ["bitrix24", "Битрикс24", "crm", "out", [], OUT_CRM, "none"],
  ["retailcrm", "RetailCRM", "crm", "out", [], OUT_CRM, "header"],
  ["megaplan", "Мегаплан", "crm", "out", [], OUT_CRM, "bearer"],
  ["yandex-tracker", "Яндекс Трекер", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["kaiten", "Kaiten", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["planfix", "ПланФикс", "crm", "out", [], OUT_CRM, "none"],
  ["saby-crm", "Saby CRM", "crm", "out", [], OUT_CRM, "bearer"],
  ["prostoy-biznes", "Простой бизнес", "crm", "out", [], OUT_CRM, "bearer"],
  ["klientskaya-baza", "Клиентская база", "crm", "out", [], OUT_CRM, "bearer"],
  ["envycrm", "EnvyCRM", "crm", "out", [], OUT_CRM, "bearer"],
  ["aspro-cloud", "Аспро.Cloud", "crm", "out", [], OUT_CRM, "bearer"],
  ["weeek", "WEEEK", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["yougile", "YouGile", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  ["pyrus", "Pyrus", "crm", "out", [], ["review.created", "stock.low", "shift.closed"], "bearer"],
  // Маркетинг
  ["roistat", "Roistat", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["calltouch", "Calltouch", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["comagic", "UIS / CoMagic", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["mindbox", "Mindbox", "marketing", "out", [], ["order.closed"], "header"],
  ["unisender", "Unisender", "marketing", "out", [], ["reservation.created"], "header"],
  ["sendsay", "Sendsay", "marketing", "out", [], ["reservation.created"], "header"],
  ["notisend", "Notisend", "marketing", "out", [], ["reservation.created"], "header"],
  ["carrotquest", "Carrot quest", "marketing", "out", [], ["order.closed", "reservation.created"], "header"],
  ["dashamail", "DashaMail", "marketing", "out", [], ["reservation.created"], "header"],
  // BI
  ["datalens", "Yandex DataLens", "bi", "api", [], [], "none"],
  ["visiology", "Visiology", "bi", "api", [], [], "none"],
  ["modus", "Modus BI", "bi", "api", [], [], "none"],
  ["luxms", "Luxms BI", "bi", "api", [], [], "none"],
  ["polymatica", "Polymatica", "bi", "api", [], [], "none"],
  ["foresight", "Форсайт. Аналитическая платформа", "bi", "api", [], [], "none"],
  ["pixbi", "PIX BI", "bi", "api", [], [], "none"],
  ["alphabi", "Alpha BI", "bi", "api", [], [], "none"],
  ["superset", "Apache Superset (свой сервер)", "bi", "api", [], [], "none"],
  ["metabase", "Metabase (свой сервер)", "bi", "api", [], [], "none"],
  ["grafana", "Grafana (свой сервер)", "bi", "api", [], [], "none"],
  ["excel-pq", "Excel (Power Query)", "bi", "api", [], [], "none"],
  // Склад
  ["moysklad", "МойСклад", "stock", "out", [], ["order.closed", "stock.low"], "bearer"],
  ["1c-roznica", "1С:Розница", "stock", "out", [], ["order.closed", "stock.low"], "basic"],
  ["biznes-ru", "Бизнес.Ру", "stock", "out", [], ["order.closed", "stock.low"], "bearer"],
  ["class365", "Класс365", "stock", "out", [], ["order.closed", "stock.low"], "bearer"],
  ["kontur-market", "Контур.Маркет", "stock", "out", [], ["order.closed", "stock.low"], "bearer"],
  // Платформы интеграций
  ["albato", "Albato (сотни сервисов)", "platform", "both", ["expense", "entry"], [...new Set([...OUT_SALES, ...OUT_FIN, ...OUT_CRM, "stock.low", "stoplist.changed", "delivery.status"])], "none"],
  ["apix-drive", "ApiX-Drive (сотни сервисов)", "platform", "both", ["expense", "entry"], [...new Set([...OUT_SALES, ...OUT_FIN, ...OUT_CRM, "stock.low", "stoplist.changed", "delivery.status"])], "none"],
  ["n8n", "n8n (свой сервер)", "platform", "both", ["expense", "entry", "skud", "pms"], [...OUT_SALES, ...OUT_FIN], "header"],
  ["1c-bus", "1С:Шина", "platform", "both", ["expense", "entry"], [...OUT_SALES, ...OUT_FIN], "basic"],
  ["yc-functions", "Yandex Cloud Functions (свой код)", "platform", "both", ["expense", "entry", "skud", "pms"], [...OUT_SALES, ...OUT_FIN], "header"],
  ["node-red", "Node-RED (свой сервер)", "platform", "both", ["expense", "entry", "skud", "pms"], [...OUT_SALES, ...OUT_FIN], "header"],
  // Своё
  ["custom", "Свой сервер (JSON + подпись)", "custom", "both", ["expense", "entry", "skud", "pms"], OUT_SALES, "sign"],
];

const CATALOG = RAW.map(([id, name, cat, mode, accepts, events, auth]) => ({
  id, name, cat, catName: CATEGORIES[cat], mode, accepts, events: [...new Set(events)], auth, tip: TIPS[cat],
}));
const byId = new Map(CATALOG.map((p) => [p.id, p]));

/** Сколько шаблонов всего и в каждой категории — единственный источник числа для сайта, бота и фактов для ИИ. */
const COUNTS = { total: CATALOG.length };
for (const c of CATALOG) COUNTS[c.cat] = (COUNTS[c.cat] || 0) + 1;

module.exports = { COUNTS, CATALOG, CATEGORIES, TIPS, presetOf: (id) => byId.get(String(id || "")) || null };
