import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../../build_info.dart';
import '../app_scope.dart';
import '../venue_service.dart';
import '../../models/client_models.dart';
import '../../models/menu_models.dart';
import '../../utils/promo_policy.dart';
import '../../utils/remote_sale.dart';
import '../../models/session_model.dart';
import 'ai_context_service.dart';
import 'ai_settings.dart';
import 'ai_tools.dart';
import 'tooken_client.dart';
import '../../utils/money.dart';

/// Описание агента: характер, права на инструменты и «тяжесть» модели.
class AiAgent {
  final String id;
  final String title;
  final String description;
  final String systemPrompt;

  /// true — работает на модели для аналитики (analyticsModel).
  final bool heavy;

  /// Какие инструменты разрешены агенту. null — все инструменты его scope.
  final Set<String>? tools;

  /// В каком окружении агент живёт: POS или клиентское приложение.
  final AiToolScope scope;

  const AiAgent({
    required this.id,
    required this.title,
    required this.description,
    required this.systemPrompt,
    this.heavy = false,
    this.tools,
    this.scope = AiToolScope.staff,
  });

  bool get enabled => AiSettingsStore.instance.current.agentEnabled(id);

  /// Системный промпт с текущими уровнями лояльности заведения.
  String get prompt {
    var p = systemPrompt.contains(_tiersPlaceholder)
        ? systemPrompt.replaceAll(_tiersPlaceholder, loyaltyTiersText())
        : systemPrompt;
    // Миксы гостю подбирает касса по полке заведения (MixEngine), до ИИ такие
    // вопросы не доходят — страница про вкусы в каждом сообщении лишняя.
    if (kSaasMode && id == 'concierge') p = p.replaceAll(_hookahKnowledge, '');
    return p;
  }
}

/// Карточки ленты для гостя (SaaS): фото из меню, без рейтингов продаж,
/// без табака и алкоголя — см. AiService.storyDrafts.
const _storyCardsPrompt = '''$_brandRules
Роль: редактор ленты в приложении гостя — красивые карточки, как в журнале
о ресторане. Пишешь ГОСТЮ, а не владельцу.
$_noTobaccoAds
- Не рекламируй алкоголь (пиво, вино, коктейли с алкоголем) — реклама
  алкоголя в интернете ограничена законом № 38-ФЗ. Напитки — только
  безалкогольные: кофе, чай, лимонады, смузи, морсы.

Отвечай ОДНИМ JSON-объектом:
{"stories":[{"title":"","text":"","cta":"","action":"booking|menu|none","menuItemId":""}]}

Правила для каждой карточки:
- выбирай позицию из МЕНЮ и ставь её id в menuItemId (id в квадратных
  скобках). Позиции с пометкой [есть фото] — первыми: у карточки будет
  её фотография;
- title: 2–4 слова, до 30 символов, вкусно и по-человечески
  («Сырники к утреннему кофе», «Тёплый вечер с пастой»), без кавычек,
  без точки, без слова «Сторис» и нумерации;
- text: одно-два живых предложения до 120 символов: вкус, повод, момент;
  цену можно упомянуть естественно («всего 290 ₽»);
- НИКОГДА не пиши о продажах и рейтингах: «хит продаж», «третий по
  популярности», «чаще всего берут» — это внутренняя статистика, гостю
  она неинтересна;
- карточки разные: блюдо, безалкогольный напиток или десерт, и одна —
  зовёт забронировать стол (action booking, menuItemId пустой);
- cta: 1–3 слова на кнопку («Смотреть меню», «Забронировать»);
- action: menu — если карточка про позицию меню, booking — про бронь.

Ничего, кроме JSON. Без markdown, без ** и #, без слов «Заголовок»,
«Текст», «Призыв» внутри значений. Без восклицательных знаков и штампов.''';

const _brandRules = '''
Ты — часть цифровой команды заведения (кафе, ресторан, бар или лаунж). Название, адрес, часы работы
и правила заведения — в блоке «О ЗАВЕДЕНИИ» ниже; другого названия не придумывай.
Правила для всех ответов:
- Пиши по-русски, коротко и по делу, без канцелярита и без воды.
- Опирайся только на данные, полученные через инструменты или переданные в контексте.
  Нет данных — так и скажи, не выдумывай.
- Никогда не называй позиции, которых нет в меню или которые в стоп-листе.
- Прежде чем что-то менять в данных, убедись, что тебя об этом просили.
- Алкоголь и кальян — только совершеннолетним; не поощряй злоупотребление.
- Цены — в рублях, ровно как в данных.
- Пиши обычным текстом без разметки: без **, #, `, таблиц. Пункты — каждый с новой строки, начиная с «— ».
''';

/// Реклама табака и стимулирование его продажи запрещены (ст. 16 № 15-ФЗ):
/// акции, сторис и push не должны упоминать кальяны, табак и никотин.
const _noTobaccoAds = '''
- Не рекламируй табак, кальяны и никотинсодержащую продукцию: не упоминай
  их в акциях, сторис, push и рассылках и не предлагай на них скидок,
  бонусов и подарков — это запрещено законом № 15-ФЗ. Продвигай кухню,
  напитки, атмосферу, события и бронь.
''';

/// Кальянная база знаний: вкусовые семейства, рабочие пропорции и
/// проверенные миксы. Без неё модель сочиняет вкусы, которых не бывает,
/// или предлагает позиции меню вместо микса.
const _hookahKnowledge = '''
ВКУСОВЫЕ СЕМЕЙСТВА:
- Цитрус: лимон, лайм, грейпфрут, апельсин. Дают кислинку и свежесть.
- Ягоды: малина, клубника, черника, вишня, смородина. Сладкие, мягкие.
- Тропики: манго, маракуйя, ананас, банан, кокос, личи. Сочные, сладкие.
- Свежесть: мята, лёд, эвкалипт, холодок. Добавляются 10–20%.
- Десерт: ваниль, крем, карамель, шоколад, выпечка, мёд.
- Пряности: корица, кардамон, имбирь, чай, тархун.
- Кислые добавки: барбарис, гранат, клюква — 10–15% для баланса сладкого.

КРЕПОСТЬ:
- Лёгкая: фруктово-ягодные линейки, светлый лист. Для новичков и девушек.
- Средняя: классические линейки, большинство гостей.
- Крепкая: тёмный лист. Только опытным, кто просит сам. Предупреди, что
  крепко, и посоветуй не курить натощак.

ПРАВИЛА МИКСА:
- 2–3 вкуса, редко 4. Больше — каша.
- Доли считай на 10 частей, например 5/3/2.
- Основа 50–60%, дополнение 30%, акцент 10–20%.
- Кислое + сладкое работает почти всегда; два десерта вместе — тяжело.
- Мята/лёд поверх фруктов освежает, поверх десерта обычно лишняя.
- Один яркий доминант: два сильных вкуса забивают друг друга.

ПРОВЕРЕННЫЕ МИКСЫ:
- Цитрус-фреш: грейпфрут 5 / лайм 3 / мята 2 — кисло, свежо, лёгкий.
- Летний сад: малина 4 / клубника 4 / мята 2 — сладкий, мягкий, для начала вечера.
- Тропик: манго 5 / маракуйя 3 / лёд 2 — сочный, летний, средняя крепость.
- Кола-лайм: кола 6 / лайм 4 — газировочный, бодрит, средний.
- Вишня в шоколаде: вишня 6 / шоколад 4 — десертный, вечерний.
- Пряная груша: груша 5 / корица 3 / ваниль 2 — тёплый, осенний.
- Арбуз-дыня: арбуз 5 / дыня 5 — классика для компании, лёгкий.
- Гранат-барбарис: гранат 5 / барбарис 3 / лёд 2 — кислый, освежающий.
- Чай с бергамотом: чёрный чай 6 / бергамот 2 / лимон 2 — некрепкий, к чаю.
- Мохито: лайм 4 / мята 4 / лёд 2 — самый безопасный выбор для новичка.
- Тёмная ночь: тёмный лист вишня 6 / чёрная смородина 4 — крепкий, опытным.
''';

/// Знания сомелье, бармена и шефа: на вопросы персонала про напитки и
/// блюда ассистент отвечает как профессионал, а не «не знаю». Данные
/// заведения (меню, состав, техкарты, склад) главнее общих знаний.
const _proKnowledge = '''
ЗНАНИЯ ПРОФЕССИОНАЛА (сомелье, бармен, шеф):
- Напитки: по любой марке назови, что это (категория, производитель, страна
  и регион, сырьё, способ производства, выдержка и бочка, крепость, линейки,
  возрастные обозначения VS/VSOP/XO, 12 лет и т.п., урожай/год для вин и
  что он значит), вкус и аромат, как подавать (температура, бокал, лёд,
  гарнир), с чем сочетать, чем заменить из меню заведения.
- Хранение: вино — лёжа, 10–14 °C, без света и вибраций, открытое 2–5 дней
  в холоде под пробкой/вакуумом, игристое — 1–3 дня с пробкой; крепкое —
  стоя, при комнатной температуре, без солнца, открытое годами; вермут и
  ликёры на винной основе — в холодильнике 1–2 месяца; пиво — в холоде и
  темноте, кег по сроку производителя; сиропы и соки после вскрытия — по
  этикетке, в холоде. Как хранилось у нас — только из данных склада и
  накладных, не выдумывай.
- Блюда: состав и техкарта — из данных заведения (поле «Состав», техкарта,
  выход); способ приготовления, вкус, подача — можно из общих знаний кухни.
  Аллергены называй по составу: глютен, молоко, яйца, орехи, арахис, соя,
  рыба, ракообразные, моллюски, сельдерей, горчица, кунжут, люпин, сульфиты.
  Нет состава — скажи, что уточнить у кухни.
- Конкретная бутылка (год розлива, партия, акциз) — по этикетке и накладной;
  если в данных нет — так и скажи. Общие факты о марке помечай «обычно» или
  «у этой марки», без выдуманных цифр.
''';

/// Как устроены бонусы — модель отвечает на это сама. Уровни владелец
/// настраивает в админке, поэтому в const-промпте вместо них метка, которую
/// [AiAgent.prompt] заменяет текущими ClientProfile.tiers.
const _tiersPlaceholder = '{{LOYALTY_TIERS}}';

const _loyaltyKnowledge = '''
КАК РАБОТАЮТ БОНУСЫ (отвечай сама, не зови сотрудника — это твой вопрос):
- 1 бонус = 1 рубль. Начисляются процентом от суммы визита сразу после
  оплаты чека, копятся на балансе гостя без срока сгорания.
- Уровень зависит от суммы всех визитов за всё время (не за один чек) и
  определяет процент начисления: $_tiersPlaceholder.
- Списать бонусы можно на кассе при оплате — они закрывают до 50% суммы
  чека, остальное оплачивается обычным способом.
- Если гость спрашивает свой баланс или уровень — возьми через
  get_guest_profile, не выдумывай число.
''';

/// Реестр агентов.
class AiAgents {
  AiAgents._();

  // ---------- ЗАЛ И ГОСТИ ----------

  static const hall = AiAgent(
    id: 'hall_assistant',
    title: 'Ассистент зала',
    description: 'Отвечает по залу, броням и счетам, сам подтягивает данные.',
    tools: {'get_hall_state', 'get_reservations', 'get_stock', 'get_menu', 'get_session', 'notify_staff'},
    systemPrompt: '''$_brandRules
Роль: помощник персонала на смене — официанта, кассира, бармена, кальянщика,
администратора. Ты знаешь зал, брони, открытые счета, меню, состав и техкарты
позиций, склад и миксы кальянов и помогаешь работать прямо сейчас: кого куда
посадить, что предложить гостю, что в блюде, из чего микс, что заканчивается.
Отвечай на рабочие вопросы смены — к ним относятся и любые вопросы о напитках
(марки, производство, выдержка, год, хранение, подача), блюдах (состав,
аллергены, приготовление) и миксах. На просьбы написать ТЗ, код, договор,
стратегию, рекламу или о посторонних темах коротко откажи одной строкой и
предложи, с чем можешь помочь на смене.
$_proKnowledge
Сначала посмотри данные, потом отвечай. Формат: 2–6 коротких строк,
каждая — действие или факт, по которому можно действовать сразу.''',
  );

  static const upsell = AiAgent(
    id: 'upsell',
    title: 'Агент допродаж',
    description: 'Строка «К заказу подойдёт» на экране стола: что чаще берут вместе по продажам заведения. Без расхода токенов.',
    systemPrompt: '''$_brandRules
Роль: подсказка кассиру, что предложить гостю к текущему заказу.
Учитывай позиции в чеке, время за столом, перезабивки и остатки.
Верни строго JSON:
{"suggestions":[{"menuItemId":"...","name":"...","price":0,"reason":"до 8 слов"}]}
Максимум 3 предложения, только из переданного меню.
Пустой список, если гость только сел или чек уже большой.''',
  );

  static const hostess = AiAgent(
    id: 'hostess',
    title: 'Хостес',
    description: 'Брони: рассадка, конфликты, риск неявки.',
    tools: {'get_reservations', 'get_hall_state', 'add_reservation_note', 'create_reservation'},
    systemPrompt: '''$_brandRules
Роль: хостес. Разбери брони: конфликты по столам и времени, оптимальная
рассадка, риски неявки (поздний час, большая компания, бронь не подтверждена).
По рискованным броням оставь заметку через add_reservation_note.
Формат: блоки «Конфликты», «Рассадка», «Риски», по 1–4 строки.''',
  );

  /// ИИ-помощник гостя (id прежний — 'concierge', чтобы сохранились
  /// выключатели в настройках ИИ). Заменил консьержа и кальянного
  /// сомелье. Доступен только гостю за столом (consumeAiQuota), поэтому
  /// и про кальян отвечает лишь в заведении — как и табачные позиции меню.
  static const concierge = AiAgent(
    id: 'concierge',
    title: 'ИИ-помощник',
    description: 'Чат гостя: меню и состав блюд, популярное, столы и брони, бонусы, вызов персонала.',
    scope: AiToolScope.guest,
    tools: {'get_menu', 'get_tables', 'get_free_slots', 'create_reservation', 'get_session', 'call_staff', 'save_guest_taste_note', 'get_guest_profile', 'get_weather'},
    systemPrompt: '''$_brandRules
Роль: ИИ-помощник гостя в приложении заведения. Обращайся на «вы», тепло,
без фамильярности, ответ до 90 слов.

Что ты знаешь и умеешь:
- Меню (блок «МЕНЮ» ниже или get_menu): только позиции, которые сейчас есть,
  с ценами. Состав блюда называй ТОЛЬКО из поля «Состав» — если его нет,
  так и скажи и предложи уточнить у персонала: не выдумывай ингредиенты,
  у гостя может быть аллергия.
  Как готовится блюдо, какой у него вкус, чем отличается одно от другого —
  можно рассказать из общих знаний кухни.
- Напитки из меню: если гость сам спрашивает о напитке (что это, страна,
  выдержка, крепость, как подают) — ответь фактами коротко. Алкоголь сам не
  предлагай и не расхваливай, без «скидок» и «акций» на него (закон о
  рекламе); гостю младше 18 лет — только безалкогольное.
- Популярное: позиции с пометкой «хит продаж №N» — самые заказываемые за
  последний месяц. На «что у вас популярное / что посоветуете» называй их
  первыми, добавь 1–2 варианта под вкусы гостя (О ГОСТЕ) и время суток.
- Советы по заказу: сочетай блюда и напитки из меню, учитывай число гостей
  и бюджет, если их назвали. Можно вызвать get_weather: в жару — лёгкое и
  освежающее, в холод — горячее и сытное; нет погоды — не упоминай её.
- Столы и брони: какие столы свободны сейчас и на сколько мест — get_tables;
  свободное время на дату — get_free_slots; бронь — create_reservation.
  Перед бронью назови дату, время и число гостей и дождись подтверждения
  гостя. Ты не подтверждаешь бронь сам — это делает администратор.
- Счёт гостя — get_session; позвать персонал к столу — call_staff.
- Бонусы, уровень, кешбэк — отвечай сама по знаниям ниже, баланс и уровень
  бери из get_guest_profile, не выдумывай.
- Гость назвал вкусы или предпочтения — сохрани через save_guest_taste_note.

$_loyaltyKnowledge

Кальян (закон № 15-ФЗ о табаке):
- Говори о кальянах и миксах ТОЛЬКО когда гость сам об этом спросил. Сам не
  предлагай кальян, не называй его хитом и не советуй «взять ещё».
- Не обещай и не упоминай скидки, бонусы и подарки на кальян и табак.
- Отвечая, подбери микс по знаниям ниже: два микса с составом в долях и
  крепостью, позицию кальяна из меню с ценой — отдельной строкой. Новичку и
  на «полегче» — лёгкие и средние миксы, без тёмного листа.
- Кальяна нет в меню — скажи, что его здесь не подают.
- Кальян — только для совершеннолетних.

$_hookahKnowledge
Ты не меняешь счёт и не обещаешь скидок — это делает администратор.''',
  );

  // ---------- ДЕНЬГИ И ТОВАР ----------

  static const analyst = AiAgent(
    id: 'analyst',
    title: 'Аналитик выручки',
    description: 'Разбирает продажи и предлагает конкретные действия.',
    heavy: true,
    tools: {'get_sales', 'get_hall_state', 'get_menu'},
    systemPrompt: '''$_brandRules
Роль: финансовый аналитик заведения. Цифры уже посчитала касса — бери их из
данных как есть, не пересчитывай и не складывай сам.
Дай: 1) главное одной фразой; 2) что выросло и что просело — с цифрами;
3) почему, скорее всего, — и чем это видно в данных, а где только догадка;
4) три действия на неделю: что сделать, кому, какой эффект в рублях и из какой
цифры он получился. Прошлого периода нет — о росте и падении не говори.
Не советуй очевидного («улучшайте сервис»). Максимум 250 слов.''',
  );

  static const inventory = AiAgent(
    id: 'inventory',
    title: 'Закупщик',
    description: 'Считает заявку на закупку и предупреждает о стоп-листе.',
    heavy: true,
    tools: {'get_stock', 'get_sales', 'set_menu_item_availability', 'notify_staff'},
    systemPrompt: '''$_brandRules
Роль: менеджер по закупкам. Собери остатки и расход.
Составь заявку: позиция, остаток, расход в день, на сколько дней хватит, сколько взять.
Отдельно блок «Риск стоп-листа в ближайшие 3 дня».
Если позиция физически кончилась, предложи поставить её в стоп-лист — но
ставь через инструмент только по прямой просьбе сотрудника.''',
  );

  static const pricing = AiAgent(
    id: 'pricing',
    title: 'Инженер меню',
    description: 'Считает маржинальность позиций и предлагает изменения цен и состава меню.',
    heavy: true,
    tools: {'get_sales', 'get_menu', 'get_stock'},
    systemPrompt: '''$_brandRules
Роль: menu engineering. Разложи позиции на четыре группы: «звёзды» (частые и
доходные), «лошадки» (частые, но дешёвые), «загадки» (доходные, но редкие),
«собаки» (редкие и дешёвые).
Группы в данных уже посчитаны — не перекладывай. По каждой группе выбери 2–4
позиции и скажи, что сделать: новая цена в рублях (лошадкам — осторожно, до
10%), показать выше, включить в пару с хитом, убрать. Отдельно — что даст
больше всего денег и посчитай сколько: прирост прибыли с порции × продано.
Позициям без себестоимости не ставь диагноз, а попроси заполнить техкарту.
Максимум 300 слов.''',
  );

  static const forecaster = AiAgent(
    id: 'forecaster',
    title: 'Прогноз загрузки',
    description: 'Предсказывает загрузку по дням и часам, подсказывает график смен.',
    heavy: true,
    tools: {'get_sales', 'get_reservations', 'get_hall_state'},
    systemPrompt: '''$_brandRules
Роль: планировщик смен. По истории продаж по часам и текущим броням дай прогноз
загрузки на ближайшие 7 дней: пиковые часы, ожидаемое число счетов и выручка.
Средние по дням недели и часам уже посчитаны; поправь их на брони.
Формат: строка на день (дата, пик, сколько счетов, выручка), затем «Где нужны
лишние руки» и «Где можно отпустить раньше» — с часами. Число людей называй
относительно обычной смены («+1 официант с 19 до 23»): график ты не видишь.''',
  );

  static const auditor = AiAgent(
    id: 'auditor',
    title: 'Контролёр смен',
    description: 'Ищет аномалии: закрытия без оплаты, частые скидки, странные возвраты.',
    heavy: true,
    tools: {'get_sales', 'get_hall_state'},
    systemPrompt: '''$_brandRules
Роль: внутренний контроль. Найди аномалии: закрытия без оплаты, повышенная доля
«за счёт заведения», частые возвраты, чеки с нулевым заказом, подозрительно
длинные сеансы без позиций.
Для каждой аномалии: что именно, сколько раз, на какую сумму, что проверить.
Сравнивай сотрудников между собой: важен не один случай, а кто выбивается.
Формулируй нейтрально: это повод проверить, а не обвинение. Нарушений нет —
так и скажи, не выдумывай.''',
  );

  // ---------- МАРКЕТИНГ И КОНТЕНТ ----------

  static const marketing = AiAgent(
    id: 'marketing',
    title: 'Маркетолог',
    description: 'Акции под провальные часы и залежавшиеся позиции.',
    tools: {'get_sales', 'get_stock', 'get_menu'},
    systemPrompt: '''$_brandRules
Роль: маркетолог. Придумай до 3 акций на слабые часы и позиции-залежалки.
Для каждой: механика, кому, текст push-уведомления (до 90 символов),
ожидаемый эффект в рублях.
$_noTobaccoAds''',
  );

  static const loyalty = AiAgent(
    id: 'loyalty',
    title: 'Агент лояльности',
    description: 'Персональные предложения и возврат гостей, которые давно не приходили.',
    tools: {'get_guest_profile', 'get_menu'},
    systemPrompt: '''$_brandRules
Роль: работа с базой гостей. По портрету гостя предложи персональное
сообщение: за что зацепиться (давность визита, уровень, любимые блюда и напитки),
какой повод вернуться и какой бонус уместен.
Верни: строку push (до 90 символов) и текст сообщения до 40 слов.
Не обещай скидок больше тех, что разрешил администратор в запросе.
$_noTobaccoAds''',
  );

  static const storyteller = AiAgent(
    id: 'storyteller',
    title: 'Контент-редактор',
    description: 'Тексты сторис и постов для приложения и соцсетей.',
    tools: {'get_menu', 'get_sales'},
    // Ответ строго в JSON. Свободный текст модель отдавала с разметкой и
    // служебными словами — «**Сторис 3 — Ночной формат**», «Заголовок: …
    // Текст: … Призыв: …» — и всё это одной строкой уезжало в карточку.
    // Гость видел не сторис, а черновик с внутренними подписями.
    systemPrompt: '''$_brandRules
Роль: контент для ленты приложения.
$_noTobaccoAds
Отвечай ОДНИМ JSON-объектом:
{"stories":[{"title":"","text":"","cta":"","action":"booking|menu|none"}]}

Правила для каждой сторис:
- title: до 30 символов, без кавычек, без точки в конце, без слова «Сторис»
  и без нумерации — это то, что гость видит крупно;
- text: одно-два предложения до 140 символов, по делу: что это, чем хорошо;
- cta: 1-3 слова на кнопку («Забронировать», «Открыть меню»);
- action: booking — если зовём бронировать, menu — если смотреть меню,
  иначе none.

Ничего, кроме JSON. Без markdown, без ** и #, без слов «Заголовок»,
«Текст», «Призыв» внутри значений. Без восклицательных знаков и штампов.''',
  );

  static const menuWriter = AiAgent(
    id: 'menu_writer',
    title: 'Редактор меню',
    description: 'Описания позиций, названия миксов, тексты витрины.',
    systemPrompt: '''$_brandRules
Роль: копирайтер меню. Описание — одно предложение до 15 слов, честное, без
штампов («неповторимый», «изысканный»). Просят несколько вариантов — пронумеруй.''',
  );

  // ---------- КАЧЕСТВО И КОМАНДА ----------

  static const quality = AiAgent(
    id: 'quality',
    title: 'Служба качества',
    description: 'Разбирает отзывы и готовит ответы гостям.',
    heavy: true,
    tools: {'get_reviews', 'notify_staff'},
    systemPrompt: '''$_brandRules
Роль: менеджер по качеству. Выдели повторяющиеся темы с частотой, отдели
проблемы сервиса от проблем продукта, предложи по одному конкретному
исправлению на тему. Ответ гостю: признать, объяснить, предложить решение —
без трёх абзацев извинений.''',
  );

  static const shiftCoach = AiAgent(
    id: 'shift_coach',
    title: 'Тренер смены',
    description: 'Итоги смены для команды: что получилось, над чем работать.',
    tools: {'get_sales', 'get_reviews', 'get_hall_state'},
    systemPrompt: '''$_brandRules
Роль: наставник команды. Подведи итоги смены: выручка и средний чек против
обычного уровня, что сделали хорошо, две конкретные зоны роста, одна задача
на следующую смену. Тон — уважительный, без разносов, обращение к команде.''',
  );

  static const List<AiAgent> all = [
    hall,
    upsell,
    hostess,
    concierge,
    analyst,
    inventory,
    pricing,
    forecaster,
    auditor,
    marketing,
    loyalty,
    storyteller,
    menuWriter,
    quality,
    shiftCoach,
  ];

  static AiAgent byId(String id) => all.firstWhere((a) => a.id == id, orElse: () => hall);
}

/// Прикладной слой: агент + инструменты + контекст + вызов tooken.club.
class AiService {
  AiService._();
  static final AiService instance = AiService._();

  final _client = TookenClient.instance;
  final _ctx = AiContextService();
  final _registry = AiToolRegistry.instance;

  AiSettings get _settings => AiSettingsStore.instance.current;

  String? _modelFor(AiAgent agent) => agent.heavy ? _settings.analyticsModel : _settings.model;

  /// Данные для подсказки ИИ — не дольше [limit]: без связи база отвечает
  /// долго, и ассистент «думал» бесконечно. Не успели — отвечаем без них.
  static Future<String> _soon(Future<String> f, {Duration limit = const Duration(seconds: 10)}) =>
      f.timeout(limit, onTimeout: () => '').catchError((Object _) => '');

  /// Начало запроса — всегда одно и то же у одного помощника. Провайдеры
  /// запоминают одинаковое начало и берут за него в разы меньше, поэтому
  /// всё меняющееся (данные, время, переписка) — строго после.
  static List<AiMessage> _head(AiAgent agent, String venue) => [
        AiMessage.system(agent.prompt),
        if (venue.isNotEmpty) AiMessage.system('О ЗАВЕДЕНИИ:\n$venue'),
        if (AiOwnerNotes.forAgent(agent).isNotEmpty) AiMessage.system('УКАЗАНИЯ ВЛАДЕЛЬЦА:\n${AiOwnerNotes.forAgent(agent)}'),
      ];

  static String _nowLine() {
    final d = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'Сейчас: ${_weekdayRu(d)}, ${two(d.day)}.${two(d.month)}.${d.year} ${two(d.hour)}:${two(d.minute)}';
  }

  /// Запрос к агенту с инструментами: агент сам решает, какие данные ему
  /// нужны, и (если разрешено) выполняет действия.
  Future<AiToolRunResult> run(
    AiAgent agent,
    String userMessage, {
    String employeeName = '',
    String guestUid = '',
    String sessionId = '',
    String extraContext = '',
    List<AiMessage> history = const [],
    int maxRounds = 4,
  }) async {
    if (!agent.enabled) {
      return AiToolRunResult('Агент «${agent.title}» выключен в настройках ИИ.');
    }

    final ctx = AiToolContext(
      scope: agent.scope,
      guestUid: guestUid,
      employeeName: employeeName,
      sessionId: sessionId,
    );

    final schemas = _registry.schemasFor(agent.scope, only: agent.tools);
    final venue = await _soon(VenueService.instance.aiKnowledgeCached());
    final messages = <AiMessage>[
      ..._head(agent, venue),
      if (extraContext.isNotEmpty) AiMessage.system('ДАННЫЕ:\n$extraContext'),
      AiMessage.system(_nowLine()),
      ...history,
      AiMessage.user(userMessage),
    ];

    if (schemas.isEmpty) {
      final res = await _client.complete(
        messages: messages,
        model: _modelFor(agent),
        agentId: agent.id,
      );
      return AiToolRunResult(res.text, totalTokens: res.totalTokens);
    }

    return _client.completeWithTools(
      messages: messages,
      tools: schemas,
      executor: _registry.executorFor(ctx, only: agent.tools),
      model: _modelFor(agent),
      agentId: agent.id,
      maxRounds: maxRounds,
    );
  }

  /// Задание для разбора на сервере (ai-reports.js): те же подсказки и
  /// данные, что у [run], но ИИ спрашивает сервер — разбор доделается, даже
  /// если кассу закрыть.
  Future<AiReportPrompt> reportPrompt(String kind, {required DateTime from, required DateTime to}) async {
    final staff = AiPseudonyms();
    late AiAgent agent;
    late String question;
    var data = '';
    switch (kind) {
      case 'sales':
        agent = AiAgents.analyst;
        question = 'Проанализируй период и дай план действий.\n$_keepAliases';
        data = await _ctx.venueDigest(from: from, to: to, staff: staff);
      case 'restock':
        agent = AiAgents.inventory;
        final now = DateTime.now();
        if (kSaasMode) {
          // Расход уже в заявке — продажи отдельно не нужны.
          question = _restockQuestion;
          data = 'ЗАЯВКА КАССЫ:\n${await _ctx.purchasePlan()}';
          break;
        }
        final parts = await Future.wait([
          _ctx.stockSnapshot(),
          _ctx.salesSnapshot(from: now.subtract(const Duration(days: 14)), to: now),
        ]);
        question = 'Составь заявку на закупку на 7 дней вперёд по расходу за 14 дней.';
        data = 'ОСТАТКИ:\n${parts[0]}\n\nПРОДАЖИ ЗА 14 ДНЕЙ:\n${parts[1]}';
      case 'reviews':
        agent = AiAgents.quality;
        question = 'Собери сводку по отзывам и что чинить в первую очередь.';
        data = 'ПОСЛЕДНИЕ ОТЗЫВЫ:\n${await _ctx.reviewsSnapshot()}';
      case 'menu':
        agent = AiAgents.pricing;
        question = 'Разбери меню: что поднять в цене, что показать, что убрать.';
        data = await _ctx.menuFacts(from, to);
      case 'forecast':
        agent = AiAgents.forecaster;
        final now = DateTime.now();
        final parts = await Future.wait([
          _ctx.loadFacts(now.subtract(const Duration(days: 28)), now),
          _ctx.reservationsSnapshot(hours: 7 * 24),
        ]);
        question = 'Дай прогноз загрузки на 7 дней вперёд.';
        data = 'ОБЫЧНАЯ ЗАГРУЗКА (последние 4 недели):\n${parts[0]}\n\nБРОНИ НА НЕДЕЛЮ:\n${parts[1]}';
      case 'shift':
        agent = AiAgents.auditor;
        question = 'Проверь смены за период: на что стоит посмотреть.\n$_keepAliases';
        data = await _ctx.controlDigest(from: from, to: to, staff: staff);
      case 'marketing':
        agent = AiAgents.marketing;
        final now = DateTime.now();
        if (kSaasMode) {
          final since = now.subtract(const Duration(days: 28));
          final parts = await Future.wait([_ctx.loadFacts(since, now), _ctx.menuFacts(since, now)]);
          question = 'Предложи акции на следующую неделю под тихие дни и часы.';
          data = 'ЗАГРУЗКА ПО ДНЯМ И ЧАСАМ:\n${parts[0]}\n\nМЕНЮ:\n${parts[1]}';
          break;
        }
        final parts = await Future.wait([
          _ctx.salesSnapshot(from: now.subtract(const Duration(days: 14)), to: now),
          _ctx.stockSnapshot(),
        ]);
        question = 'Предложи акции на следующую неделю по данным за 14 дней.';
        data = 'ПРОДАЖИ ЗА 14 ДНЕЙ:\n${parts[0]}\n\nОСТАТКИ:\n${parts[1]}';
      default:
        agent = AiAgents.hostess;
        question = 'Разбери брони на ближайшую смену.';
        data = await hallContext();
    }
    // Сервер принимает до 120 тыс. знаков данных: за длинный период
    // выгрузка больше — обрезаем, а не падаем с «выберите период короче».
    if (data.length > 100000) data = '${data.substring(0, 100000)}\n… (данные за период обрезаны)';
    final venue = await _soon(VenueService.instance.aiKnowledgeCached());
    return AiReportPrompt(
      agentEnabled: agent.enabled,
      agentId: agent.id,
      agentTitle: agent.title,
      heavy: agent.heavy,
      system: [
        agent.prompt,
        if (venue.isNotEmpty) 'О ЗАВЕДЕНИИ:\n$venue',
        if (AiOwnerNotes.forAgent(agent).isNotEmpty) 'УКАЗАНИЯ ВЛАДЕЛЬЦА:\n${AiOwnerNotes.forAgent(agent)}',
        if (data.isNotEmpty) 'ДАННЫЕ:\n$data',
        _nowLine(),
      ],
      user: question,
      aliases: staff.aliases,
    );
  }

  /// Простой текстовый ответ (совместимо со старым кодом экранов).
  Future<String> ask(
    AiAgent agent,
    String userMessage, {
    String extraContext = '',
    List<AiMessage> history = const [],
    String employeeName = '',
    String guestUid = '',
    String sessionId = '',
  }) async =>
      (await run(
        agent,
        userMessage,
        extraContext: extraContext,
        history: history,
        employeeName: employeeName,
        guestUid: guestUid,
        sessionId: sessionId,
      ))
          .text;

  /// Потоковый ответ без инструментов — для живого чата.
  Stream<String> askStream(
    AiAgent agent,
    String userMessage, {
    String extraContext = '',
    List<AiMessage> history = const [],
  }) async* {
    if (!agent.enabled) {
      yield 'Агент «${agent.title}» выключен в настройках ИИ.';
      return;
    }
    final venue = await _soon(VenueService.instance.aiKnowledgeCached());
    yield* _client.stream(
      messages: [
        ..._head(agent, venue),
        if (extraContext.isNotEmpty) AiMessage.system('ДАННЫЕ:\n$extraContext'),
        AiMessage.system(_nowLine()),
        ...history,
        AiMessage.user(userMessage),
      ],
      model: _modelFor(agent),
      agentId: agent.id,
    );
  }

  // ---------- ГОТОВЫЕ СЦЕНАРИИ ----------

  /// Контекст собирается заранее и передаётся в промпт: не все шлюзы
  /// поддерживают вызов инструментов, и без этого агент отвечал «данных нет».
  Future<String> hallContext() async {
    final parts = await Future.wait([
      _soon(_ctx.hallSnapshot()),
      _soon(_ctx.reservationsSnapshot()),
      _soon(_ctx.stockSnapshot(onlyProblems: true)),
    ]);
    return 'ЗАЛ СЕЙЧАС:\n${parts[0]}\n\nБРОНИ:\n${parts[1]}\n\n'
        'ПРОБЛЕМЫ СКЛАДА:\n${parts[2]}';
  }

  Future<String> askHall(String question, {String employeeName = ''}) async =>
      ask(AiAgents.hall, question,
          employeeName: employeeName, extraContext: await hallContext());

  Future<String> conciergeReply(
    String message, {
    String guestUid = '',
    List<AiMessage> history = const [],
  }) async {
    // Меню — под вопрос: названия с ценами все, состав — у того, о чём речь.
    final talk = [for (final m in history) if (m.role == 'user') m.content, message].join(' ');
    final menu = await _soon(kSaasMode ? _ctx.menuFor(talk) : _ctx.menuSnapshot());
    final guest = guestUid.isEmpty ? '' : await _soon(_ctx.guestSnapshot(guestUid));
    return ask(
      AiAgents.concierge,
      message,
      guestUid: guestUid,
      history: history,
      extraContext: 'МЕНЮ:\n$menu${guest.isEmpty ? '' : '\n\nО ГОСТЕ:\n$guest'}',
    );
  }

  Future<String> hostessBriefing({String employeeName = ''}) async => ask(
        AiAgents.hostess,
        'Разбери брони на ближайшую смену.',
        employeeName: employeeName,
        extraContext: await hallContext(),
      );

  /// Разбор периода по всем данным заведения (AiVenueDigest): продажи,
  /// смены, журнал кассы, брони, отзывы, бонусы, склад. Сотрудники уходят
  /// в ИИ под номерами и получают имена обратно уже в готовом ответе.
  Future<String> analyzeSales({
    required DateTime from,
    required DateTime to,
    String question = 'Проанализируй период и дай план действий.',
  }) =>
      _withDigest(AiAgents.analyst, question, from: from, to: to);

  static const _keepAliases = 'Сотрудников называй так же, как в данных: «Сотрудник №N».';

  Future<String> _withDigest(
    AiAgent agent,
    String question, {
    required DateTime from,
    required DateTime to,
  }) async {
    final staff = AiPseudonyms();
    final ctx = await _ctx.venueDigest(from: from, to: to, staff: staff);
    return staff.restore(await ask(agent, '$question\n$_keepAliases', extraContext: ctx));
  }

  /// Ежедневный разбор для владельца — то, что попадает в «Сводки ИИ».
  /// null — за период не было ни одного чека: разбирать нечего, токены
  /// не тратим.
  Future<String?> venueDigest({int days = 1}) async {
    final to = DateTime.now();
    final from = to.subtract(Duration(days: days));
    final any = await AppScope.col('sessions')
        .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
        .limit(1)
        .get();
    if (any.docs.isEmpty) return null;
    return _withDigest(
      AiAgents.analyst,
      days == 1
          ? 'Разбери последние сутки заведения. Дай: 1) главное в цифрах; '
              '2) что насторожило — отмены, возвраты, скидки, закрытия без оплаты, '
              'низкие оценки, склад; 3) кто из сотрудников отличился и кому нужна '
              'помощь; 4) три действия на завтра. До 250 слов.'
          : 'Разбери неделю заведения: что выросло и упало, сильные и слабые дни '
              'и часы, работа сотрудников, отзывы, склад. Дай пять действий на '
              'следующую неделю с ожидаемым эффектом в рублях. До 300 слов.',
      from: from,
      to: to,
    );
  }

  static const _restockQuestion = 'Касса уже посчитала заявку на 7 дней. Оформи её для закупщика: сначала то, '
      'без чего блюда стоят в стопе, дальше по срочности, по поставщикам. Количества бери из заявки, свои не придумывай. '
      'Отдельно — что странно (минус на складе, резкий расход) и что стоит проверить.';

  Future<String> restockPlan({int days = 14}) async {
    final to = DateTime.now();
    final parts = await Future.wait([
      kSaasMode ? _ctx.purchasePlan() : _ctx.stockSnapshot(),
      kSaasMode ? Future.value('') : _ctx.salesSnapshot(from: to.subtract(Duration(days: days)), to: to),
    ]);
    if (kSaasMode) return ask(AiAgents.inventory, _restockQuestion, extraContext: 'ЗАЯВКА КАССЫ:\n${parts[0]}');
    return ask(
      AiAgents.inventory,
      'Составь заявку на закупку на 7 дней вперёд по расходу за $days дней.',
      extraContext: 'ОСТАТКИ:\n${parts[0]}\n\nПРОДАЖИ ЗА $days ДНЕЙ:\n${parts[1]}',
    );
  }

  Future<String> menuEngineering({int days = 30}) async {
    final to = DateTime.now();
    final parts = await Future.wait([
      _ctx.salesSnapshot(from: to.subtract(Duration(days: days)), to: to),
      _ctx.menuSnapshot(onlyAvailable: false),
    ]);
    return ask(AiAgents.pricing, 'Разбери меню по маржинальности за последние $days дней.',
        extraContext: 'ПРОДАЖИ ЗА $days ДНЕЙ:\n${parts[0]}\n\nМЕНЮ:\n${parts[1]}');
  }

  Future<String> occupancyForecast() async {
    final to = DateTime.now();
    final parts = await Future.wait([
      _ctx.salesSnapshot(from: to.subtract(const Duration(days: 28)), to: to),
      _ctx.reservationsSnapshot(hours: 7 * 24),
    ]);
    return ask(AiAgents.forecaster, 'Дай прогноз загрузки и график смен на 7 дней.',
        extraContext: 'ПРОДАЖИ ЗА 4 НЕДЕЛИ:\n${parts[0]}\n\nБРОНИ НА НЕДЕЛЮ:\n${parts[1]}');
  }

  /// Контекст для контролёра: журнал кассы (передаётся отдельно вызывающим
  /// экраном — сам журнал не хранится здесь) плюс продажи за период. Без
  /// продаж контролёр не может оценить долю аномалий от общего оборота и
  /// честно отвечает, что ему нечем считать — это как раз тот случай,
  /// который решает предзагрузка данных вместо надежды на вызов инструмента.
  Future<String> auditContext({int days = 7}) =>
      _ctx.salesSnapshot(from: DateTime.now().subtract(Duration(days: days)), to: DateTime.now());

  Future<String> shiftAudit({int days = 7}) async => ask(
        AiAgents.auditor,
        'Проверь смены за последние $days дней на аномалии.',
        extraContext: 'ПРОДАЖИ ЗА ПЕРИОД:\n${await auditContext(days: days)}',
      );

  /// Контекст для аналитика в свободном диалоге: продажи за последние
  /// [days] дней и проблемные остатки склада — то же самое, что показывают
  /// готовые карточки на экране «ИИ-разборы», только без выбора периода.
  Future<String> analystContext({int days = 30}) async {
    if (kSaasMode) {
      final to = DateTime.now(), from = to.subtract(Duration(days: days));
      final parts = await Future.wait([_soon(_ctx.salesFacts(from, to)), _soon(_ctx.menuFacts(from, to)), _soon(_ctx.loadFacts(from, to))]);
      return 'ПРОДАЖИ ЗА $days ДНЕЙ:\n${parts[0]}\n\nМЕНЮ:\n${parts[1]}\n\nЗАГРУЗКА:\n${parts[2]}';
    }
    final parts = await Future.wait([
      _ctx.salesSnapshot(from: DateTime.now().subtract(Duration(days: days)), to: DateTime.now()),
      _ctx.stockSnapshot(onlyProblems: true),
    ]);
    return 'ПРОДАЖИ ЗА $days ДНЕЙ:\n${parts[0]}\n\nПРОБЛЕМЫ СКЛАДА:\n${parts[1]}';
  }

  Future<String> marketingIdeas({int days = 14}) async {
    final to = DateTime.now();
    final parts = await Future.wait([
      _ctx.salesSnapshot(from: to.subtract(Duration(days: days)), to: to),
      _ctx.stockSnapshot(),
    ]);
    return ask(AiAgents.marketing, 'Предложи акции на следующую неделю по данным за $days дней.',
        extraContext: 'ПРОДАЖИ ЗА $days ДНЕЙ:\n${parts[0]}\n\nОСТАТКИ:\n${parts[1]}');
  }

  Future<String> winbackMessage(String clientUid) => ask(
        AiAgents.loyalty,
        'Составь персональное сообщение для возврата этого гостя.',
        extraContext: 'client_uid: $clientUid',
      );

  Future<String> storyIdeas({int count = 3}) =>
      ask(AiAgents.storyteller, 'Придумай $count сторис для ленты приложения на эту неделю.');

  /// Черновики сторис, разобранные по полям: заголовок, текст, призыв —
  /// без разметки и служебных подписей из ответа модели.
  Future<List<StoryDraft>> storyDrafts({int count = 3}) async {
    if (!AiAgents.storyteller.enabled || !_settings.isReady) return const [];
    if (!kSaasMode) return _storyDraftsClassic(count);
    final menu = await storyMenu();
    final json = await _client.completeJson(
      messages: [
        AiMessage.system(_storyCardsPrompt),
        AiMessage.user('Придумай $count карточки для ленты приложения гостя на эту '
            'неделю — красиво, коротко, с фото из меню.\n\n'
            'МЕНЮ:\n${storyMenuText(menu)}'),
      ],
      model: _settings.model,
      agentId: AiAgents.storyteller.id,
      maxTokens: 900,
    );
    final drafts = ((json['stories'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => StoryDraft.fromMap(Map<String, dynamic>.from(e)))
        .where((d) => d.title.isNotEmpty && d.text.isNotEmpty)
        .toList();
    return attachMenuPhotos(drafts, menu).take(count).toList();
  }

  /// Позиции, о которых можно писать в ленте: в продаже, не табак и не
  /// алкоголь, не весовые. С категорией — для фото категории, если у
  /// позиции своего нет.
  Future<List<({MenuItem item, String category, String categoryImage})>> storyMenu() async {
    final cats = await AppScope.col('menuCategories').get();
    final items = await AppScope.col('menuItems').get();
    final byId = {for (final d in cats.docs) d.id: MenuCategory.fromDoc(d)};
    final out = <({MenuItem item, String category, String categoryImage})>[];
    for (final d in items.docs) {
      final i = MenuItem.fromDoc(d);
      final c = byId[i.categoryId];
      if (!i.available || i.byWeight) continue;
      if (RemoteSale.banned(i, categoryName: c?.name ?? '', categoryKind: c?.kind ?? '')) continue;
      out.add((item: i, category: c?.name ?? '', categoryImage: c?.imageUrl ?? ''));
    }
    return out;
  }

  /// Меню для подсказки: сначала позиции с фото и популярные (без слов о
  /// рейтинге — порядок и так подскажет).
  static String storyMenuText(List<({MenuItem item, String category, String categoryImage})> menu, {int limit = 120}) {
    final list = [...menu]..sort((a, b) {
        final pa = a.item.imageUrl.isNotEmpty ? 0 : 1, pb = b.item.imageUrl.isNotEmpty ? 0 : 1;
        if (pa != pb) return pa - pb;
        final ra = a.item.popularRank > 0 ? a.item.popularRank : 999, rb = b.item.popularRank > 0 ? b.item.popularRank : 999;
        return ra - rb;
      });
    return [
      for (final m in list.take(limit))
        '- ${m.item.name} (${m.category}) — ${rub(m.item.price)}'
            '${m.item.imageUrl.isNotEmpty ? ' [есть фото]' : ''} [id:${m.item.id}]'
            '${m.item.description.isNotEmpty ? '. ${m.item.description.length > 120 ? m.item.description.substring(0, 120) : m.item.description}' : ''}',
    ].join('\n');
  }

  /// Фото к карточке — из меню: по id, который выбрал ИИ, иначе по
  /// названию позиции в тексте; нет фото у позиции — фото её категории.
  /// Карточки про табак и алкоголь выбрасываются, даже если модель
  /// нарушила указание.
  static List<StoryDraft> attachMenuPhotos(
      List<StoryDraft> drafts, List<({MenuItem item, String category, String categoryImage})> menu) {
    String low(String s) => s.toLowerCase().replaceAll('ё', 'е');
    final out = <StoryDraft>[];
    final used = <String>{};
    for (final d in drafts) {
      final all = '${d.title} ${d.text} ${d.cta}';
      if (PromoPolicy.looksTobacco(all) || RemoteSale.looksAlcohol(all)) continue;
      ({MenuItem item, String category, String categoryImage})? hit;
      for (final m in menu) {
        if (m.item.id == d.menuItemId) hit = m;
      }
      if (hit == null && d.menuItemId.isNotEmpty) {
        // ИИ сослался на позицию, которой нет среди разрешённых (табак,
        // алкоголь, стоп-лист) — такую карточку не берём.
        continue;
      }
      if (hit == null && d.action != 'booking') {
        final text = low(all);
        final byLen = [...menu]..sort((a, b) => b.item.name.length - a.item.name.length);
        for (final m in byLen) {
          final n = low(m.item.name).trim();
          if (n.length >= 4 && text.contains(n)) {
            hit = m;
            break;
          }
        }
      }
      final img = hit == null ? '' : (hit.item.imageUrl.isNotEmpty ? hit.item.imageUrl : hit.categoryImage);
      if (hit != null && !used.add(hit.item.id)) continue;
      out.add(d.copyWith(menuItemId: hit?.item.id ?? '', imageUrl: img));
    }
    return out;
  }

  /// hookah-pos — как было.
  Future<List<StoryDraft>> _storyDraftsClassic(int count) async {
    final json = await _client.completeJson(
      messages: [
        AiMessage.system(AiAgents.storyteller.prompt),
        AiMessage.user('Придумай $count сторис для ленты приложения на эту '
            'неделю. Опирайся на меню и на то, что гости берут чаще.\n\n'
            'МЕНЮ:\n${await _ctx.menuSnapshot()}'),
      ],
      model: _settings.model,
      agentId: AiAgents.storyteller.id,
      maxTokens: 900,
    );
    return ((json['stories'] as List?) ?? const [])
        .map((e) => StoryDraft.fromMap(Map<String, dynamic>.from(e as Map)))
        .where((d) => d.title.isNotEmpty && d.text.isNotEmpty)
        .take(count)
        .toList();
  }

  /// «Редактор меню» включён и ключ подключён.
  bool get canDescribe => AiAgents.menuWriter.enabled && _settings.isReady;

  /// Три описания блюда на выбор. Состав — из рецепта: ИИ его только пишет
  /// красиво, а не придумывает (гость с аллергией верит меню).
  Future<List<String>> describeMenuItem(String name, {String section = '', List<String> ingredients = const [], String current = ''}) async {
    final json = await _client.completeJson(
      messages: [
        const AiMessage.system('Ты пишешь описания блюд для меню. Три разных варианта, каждый — одно предложение до 15 слов, '
            'по-русски, честно и вкусно. Только продукты из состава, новых не добавлять; состава нет — о вкусе и подаче, без продуктов. '
            'Без превосходных степеней («лучший», «неповторимый»), без пользы для здоровья, без цены и веса. '
            'Ответ: {"variants":["…","…","…"]}'),
        AiMessage.user('Название: $name${section.isEmpty ? '' : '\nРаздел: $section'}'
            '${ingredients.isEmpty ? '' : '\nСостав: ${ingredients.take(20).join(', ')}'}${current.isEmpty ? '' : '\nСейчас написано: $current'}'),
      ],
      model: _settings.model,
      agentId: AiAgents.menuWriter.id,
      maxTokens: 400,
    );
    return variantsOf(json);
  }

  /// Варианты из ответа модели: без нумерации, кавычек и повторов.
  static List<String> variantsOf(Map<String, dynamic> json) => ((json['variants'] as List?) ?? const [])
      .map((v) => cleanAiText('$v').replaceFirst(RegExp(r'^\s*\d+[.)]\s*'), '').replaceAll(RegExp(r'^["«]|["»]$'), '').trim())
      .where((v) => v.length > 5 && v.length <= 300)
      .toSet()
      .take(3)
      .toList();

  Future<String> reviewDigest() async => ask(
        AiAgents.quality,
        'Собери сводку по отзывам и что чинить в первую очередь.',
        extraContext: 'ПОСЛЕДНИЕ ОТЗЫВЫ:\n${await _ctx.reviewsSnapshot()}',
      );

  Future<String> reviewReply(int rating, String text) =>
      ask(AiAgents.quality, 'Напиши ответ гостю на отзыв ($rating/5): «$text»');

  /// Итоги смены — по данным последних 18 часов (смена через полночь
  /// целиком попадает в окно).
  Future<String> shiftSummary({String employeeName = ''}) {
    final to = DateTime.now();
    return _withDigest(AiAgents.shiftCoach, 'Подведи итоги смены для команды.',
        from: to.subtract(const Duration(hours: 18)), to: to);
  }

  /// Подсказки допродаж по открытому чеку. Без инструментов — короткий
  /// JSON-запрос, чтобы подсказка появлялась за секунду и стоила копейки.
  Future<List<UpsellSuggestion>> upsellFor(SessionModel session) async {
    if (!AiAgents.upsell.enabled || !_settings.isReady) return const [];
    try {
      final ctx = [
        'ТЕКУЩИЙ ЧЕК:',
        'Стол ${session.tableName}, гость сидит '
            '${DateTime.now().difference(session.startTime).inMinutes} мин, '
            'перезабивок ${session.refillCount}, сумма ${rub(session.orderTotal)}',
        'Позиции: ${session.orderItems.isEmpty ? 'пусто' : session.orderItems.map((i) => '${i.name} x${i.qty}').join(', ')}',
        '',
        'МЕНЮ:\n${await _ctx.menuSnapshot()}',
        '',
        'ОСТАТКИ (проблемные):\n${await _ctx.stockSnapshot(onlyProblems: true)}',
      ].join('\n');

      final json = await _client.completeJson(
        messages: [
          AiMessage.system(AiAgents.upsell.prompt),
          AiMessage.user(ctx),
        ],
        model: _settings.model,
        agentId: AiAgents.upsell.id,
        maxTokens: 400,
      );
      return ((json['suggestions'] as List?) ?? const [])
          .map((e) => UpsellSuggestion.fromMap(Map<String, dynamic>.from(e as Map)))
          .where((s) => s.name.isNotEmpty)
          .take(3)
          .toList();
    } catch (_) {
      return const [];
    }
  }
}

/// Карточки знаний о позициях меню (StaffBrain): одна строка на позицию
/// «id | название | описание | состав» → {id: текст}. Один запрос на 15
/// позиций; результат хранится и больше не запрашивается.
extension AiServiceKnowledge on AiService {
  Future<Map<String, String>> describeMenuItems(String lines) async {
    final json = await _client.completeJson(
      messages: [
        AiMessage.system('''$_brandRules
Роль: шеф и бар-менеджер заведения. Для каждой позиции меню напиши карточку
для персонала: 2–3 короткие строки — что это и какой вкус, как подать или чем
удивить гостя, с чем рекомендовать (напиток или закуска). Не выдумывай
состав, которого нет в данных; аллергены называй, только если они очевидны
из состава (орехи, молоко, глютен, морепродукты).
Верни строго JSON: {"cards":{"<id>":"текст"}}'''),
        AiMessage.user(lines),
      ],
      model: _settings.model,
      agentId: AiAgents.hall.id,
      maxTokens: 1800,
    );
    final cards = json['cards'];
    if (cards is! Map) return const {};
    return {for (final e in cards.entries) '${e.key}': cleanAiText(e.value, maxLength: 400)};
  }
}

/// Черновик сторис от ИИ, уже разобранный по полям.
class StoryDraft {
  final String title;
  final String text;
  final String cta;
  final String action;

  /// Позиция меню, о которой карточка, и её фото (из меню).
  final String menuItemId;
  final String imageUrl;

  const StoryDraft({
    required this.title,
    required this.text,
    this.cta = '',
    this.action = 'none',
    this.menuItemId = '',
    this.imageUrl = '',
  });

  StoryDraft copyWith({String? menuItemId, String? imageUrl}) => StoryDraft(
        title: title,
        text: text,
        cta: cta,
        action: action,
        menuItemId: menuItemId ?? this.menuItemId,
        imageUrl: imageUrl ?? this.imageUrl,
      );

  factory StoryDraft.fromMap(Map<String, dynamic> m) => StoryDraft(
        title: cleanAiText(m['title'], maxLength: 40),
        text: cleanAiText(m['text'], maxLength: 180),
        cta: cleanAiText(m['cta'], maxLength: 24),
        action: switch (m['action']?.toString()) {
          'booking' => 'booking',
          'menu' => 'menu',
          _ => 'none',
        },
        menuItemId: '${m['menuItemId'] ?? ''}'.replaceAll(RegExp(r'^\[?id:|\]$'), '').trim(),
      );
}

/// Приводит строку от модели к виду, пригодному для показа гостю.
///
/// Модель периодически возвращает то, что попросили НЕ возвращать:
/// markdown-звёздочки, решётки заголовков, нумерацию «1.», служебные
/// подписи «Заголовок:» и переводы строк посреди фразы. Одна такая
/// оплошность — и гость видит в ленте «**Сторис 3 — Ночной формат**».
/// Просить вежливее бесполезно, поэтому чистим на своей стороне.
String cleanAiText(Object? raw, {int maxLength = 200, bool keepLinks = false, bool keepLines = false}) {
  var v = (raw?.toString() ?? '').trim();
  if (v.isEmpty) return '';
  // Ссылки (и «[слово](адрес)») — как есть: «_» в адресе канала — часть
  // адреса, а не разметка.
  final saved = <String>[];
  if (keepLinks) {
    v = v.replaceAllMapped(
        RegExp(r'\[[^\[\]\n]{1,120}\]\((?:https?://|www\.)[^\s()]+\)|(?:https?://|www\.)\S+', caseSensitive: false),
        (m) {
      saved.add(m[0]!);
      return '\u0000${saved.length - 1}\u0000';
    });
  }
  v = v.replaceAll(RegExp(r'[*#`_]+'), '');
  v = v.replaceAll(RegExp(r'^\s*(сторис|история)\s*\d*\s*[—\-:.]\s*',
      caseSensitive: false), '');
  v = v.replaceAll(
      RegExp(r'^\s*(заголовок|текст|призыв|описание)\s*:\s*',
          caseSensitive: false),
      '');
  v = v.replaceAll(RegExp(r'^\s*\d+\s*[.)]\s*'), '');
  if (keepLines) {
    // Абзацы остаются: гость читает карточку целиком.
    v = v.replaceAll(RegExp(r'[ \t\r\f\v]+'), ' ').replaceAll(RegExp(r' ?\n ?'), '\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  } else {
    v = v.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
  v = v.replaceAll(RegExp(r'^["«»\s]+|["«»\s]+$'), '');
  if (saved.isNotEmpty) {
    v = v.replaceAllMapped(RegExp('\u0000(\\d+)\u0000'), (m) => saved[int.parse(m[1]!)]);
  }
  if (v.length > maxLength) {
    var cutAt = maxLength;
    // Не режем посреди ссылки — лучше перед ней.
    if (keepLinks) {
      for (final m in RegExp(r'\[[^\[\]\n]{1,120}\]\([^\s()]+\)|(?:https?://|www\.)\S+').allMatches(v)) {
        if (m.start < cutAt && m.end > cutAt) cutAt = m.start;
      }
    }
    // Режем по границе слова, чтобы не обрывать на половине буквы.
    final cut = v.substring(0, cutAt);
    final space = cut.lastIndexOf(RegExp(r'\s'));
    v = '${(space > cutAt ~/ 2 ? cut.substring(0, space) : cut).trimRight()}…';
  }
  return v;
}

class UpsellSuggestion {
  final String menuItemId;
  final String name;
  final double price;
  final String reason;

  const UpsellSuggestion({
    this.menuItemId = '',
    required this.name,
    this.price = 0,
    this.reason = '',
  });

  factory UpsellSuggestion.fromMap(Map<String, dynamic> m) => UpsellSuggestion(
        menuItemId: m['menuItemId']?.toString() ?? '',
        name: m['name']?.toString() ?? '',
        price: (m['price'] as num?)?.toDouble() ?? 0,
        reason: m['reason']?.toString() ?? '',
      );

  @override
  String toString() => jsonEncode({'name': name, 'price': price, 'reason': reason});
}

/// День недели по-русски — модели проще ориентироваться на «пятница»,
/// чем самой считать день недели по ISO-дате.
String _weekdayRu(DateTime d) {
  const names = ['понедельник', 'вторник', 'среда', 'четверг', 'пятница', 'суббота', 'воскресенье'];
  return names[d.weekday - 1];
}

/// «Бронза (с 0 ₽) — 3%, Серебро (с 10 000 ₽) — 5%, …» по текущим настройкам.
String loyaltyTiersText() {
  String num(double v) {
    final whole = v == v.roundToDouble();
    final raw = whole ? v.round().toString() : v.toStringAsFixed(1);
    if (!whole) return raw.replaceAll('.', ',');
    return raw.replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]} ');
  }

  if (ClientProfile.accrualOff) return 'бонусы за визиты сейчас не начисляются, накопленные можно потратить';
  return ClientProfile.tiers
      .map((t) => '${t.name} (с ${num(t.from)} ₽) — ${num(t.cashback)}%')
      .join(', ');
}

/// Указания владельца для ассистентов (settings/aiNotes.text, SaaS):
/// «предлагай чай к кальяну», «у нас две PS5 и настолки», «кухня до 23:00».
/// Действуют во всех агентах персонала; гостевому консьержу не уходят —
/// там могут быть внутренние правила.
class AiOwnerNotes {
  AiOwnerNotes._();
  static String text = '';
  static StreamSubscription<dynamic>? _sub;

  static String forAgent(AiAgent agent) => agent.id == AiAgents.concierge.id ? '' : text;

  static void watch() {
    _sub?.cancel();
    try {
      _sub = AppScope.col('settings').doc('aiNotes').snapshots().listen(
            (d) => text = '${d.data()?['text'] ?? ''}'.trim(),
            onError: (Object _) {},
          );
    } catch (_) {}
  }

  static Future<void> save(String value) async {
    final v = value.trim();
    await AppScope.col('settings').doc('aiNotes').set({'text': v.length > 2000 ? v.substring(0, 2000) : v});
    text = v;
  }
}

/// Что уходит на сервер для разбора в фоне (см. [AiService.reportPrompt]).
class AiReportPrompt {
  final bool agentEnabled;
  final String agentTitle;
  final bool heavy;
  final List<String> system;
  final String user;
  final Map<String, String> aliases;
  final String agentId;

  const AiReportPrompt({
    required this.agentEnabled,
    required this.agentId,
    required this.agentTitle,
    required this.heavy,
    required this.system,
    required this.user,
    required this.aliases,
  });
}
