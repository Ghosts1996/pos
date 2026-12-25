import '../services/birthday_service.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../services/app_scope.dart';
import '../utils/constants.dart';
import '../utils/promo_policy.dart';
import 'session_model.dart';
import 'table_model.dart';
import '../utils/parse.dart';
import '../services/people_directory.dart';

/// Профиль гостя в приложении заведения.
/// Документ clients/{uid}, где uid — Firebase Auth UID клиентского приложения.
class ClientProfile {
  final String uid;
  final String _name;
  String get name => Pd.guestName(uid, _name);
  final String _phone;
  String get phone => Pd.guestPhone(uid, _phone);

  /// Почта для чеков, если гость её вписал.
  String get email => Pd.guestEmail(uid);

  /// Бонусный баланс в рублях (1 бонус = 1 ₽ при списании).
  final double bonusBalance;

  /// Сумма всех закрытых чеков гостя — база для уровня лояльности.
  final double totalSpent;
  final int visits;

  /// Привязанная дисконтная карта из POS (discountCards/{id}).
  final String discountCardId;
  final double discountPercent;

  /// Чек, за которым гость сидит прямо сейчас. Пусто — гость не в зале.
  final String activeSessionId;
  final String activeTableId;

  /// Последний закрытый чек гостя и чек, за который он уже поставил оценку —
  /// на них держится «Спасибо за визит»: activeSessionId касса обнуляет при
  /// оплате.
  final String lastVisitId;
  final String ratedVisitId;

  final List<String> favoriteItemIds;

  /// Токен push-уведомлений (FCM) клиентского устройства.
  final String pushToken;

  /// Портрет гостя, который пополняет ИИ-помощник:
  /// вкусовые предпочтения, крепость кальяна, аллергии, средний чек.
  final String aiProfile;

  final DateTime createdAt;
  final DateTime? lastVisitAt;

  /// Редакция согласий на обработку и трансграничную передачу, которые
  /// гость отметил (GuestConsent). Ставит сервер в РФ, где хранится сама
  /// отметка; пусто — гость ещё не соглашался.
  final String consentEdition;

  /// Гость сам согласился получать подарки и предложения заведения
  /// (галочка в профиле приложения). Ставит только сервер в РФ вместе с
  /// записью-доказательством — правила базы не дают записать её из
  /// приложения (saas-gateway/guest-marketing.js). В [toMap] не входит.
  final bool adsConsent;

  /// День и месяц рождения (без года); 0 — не указан. В [toMap] не входит.
  final int birthdayDay, birthdayMonth;

  /// Когда сгорят все бонусы, если гость не придёт (ставит сервер за неделю),
  /// и до какого дня действует подарок ко дню рождения.
  final DateTime? bonusBurnAt, giftUntil;

  /// Подарок «Вернуть гостя» от сервера. Null — подарка нет или срок
  /// показа прошёл. В [toMap] не входит.
  final GuestPromo? promo;

  /// Депозит гостя в рублях (SaaS): деньги, внесённые заранее, — ими гость
  /// платит за счёт. Пишет только касса (WalletService), не гость. В
  /// [toMap] не входит.
  final double depositBalance;

  /// Долг гостя в рублях (SaaS): счёт закрыли «в долг». В [toMap] не входит.
  final double debtBalance;

  /// Свой лимит долга гостя; null — лимит заведения.
  final double? debtLimit;

  /// С какого дня у гостя долг (первый неоплаченный).
  final DateTime? debtSince;

  ClientProfile({
    required this.uid,
    String name = '',
    String phone = '',
    this.bonusBalance = 0,
    this.totalSpent = 0,
    this.visits = 0,
    this.discountCardId = '',
    this.discountPercent = 0,
    this.activeSessionId = '',
    this.activeTableId = '',
    this.consentEdition = '',
    this.lastVisitId = '',
    this.ratedVisitId = '',
    this.favoriteItemIds = const [],
    this.pushToken = '',
    this.aiProfile = '',
    required this.createdAt,
    this.lastVisitAt,
    this.adsConsent = false,
    this.birthdayDay = 0,
    this.birthdayMonth = 0,
    this.bonusBurnAt,
    this.giftUntil,
    this.promo,
    this.depositBalance = 0,
    this.debtBalance = 0,
    this.debtLimit,
    this.debtSince,
  }) : _name = name, _phone = phone;

  /// Пороги уровней по сумме всех закрытых чеков — одно место для уровня,
  /// прогресса и ИИ-помощника. Не const: [applyTiers] подменяет их
  /// настройками заведения (loyalty_settings_screen) при старте.
  static const _defaultTiers = <({String name, double from, double cashback})>[
    (name: 'Бронза', from: 0, cashback: 3),
    (name: 'Серебро', from: 10000, cashback: 5),
    (name: 'Золото', from: 25000, cashback: 7),
    (name: 'Платина', from: 50000, cashback: 10),
    (name: 'Алмаз', from: 100000, cashback: 15),
  ];
  static List<({String name, double from, double cashback})> tiers = _defaultTiers;

  /// Подменяет [tiers] данными из settings/loyalty. Сортирует по [from] —
  /// [_currentTier]/[nextTier] ниже написаны в предположении, что список
  /// идёт по возрастанию порога, а порядок полей в самой Firestore-записи
  /// не гарантирован (владелец мог сохранить их в любом порядке). Битые
  /// или пустые данные — не трогаем то, что уже было (дефолт или прошлая
  /// успешная загрузка), а не откатываемся на пустой список.
  static void applyTiers(List<dynamic> raw) {
    try {
      final parsed = raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .map((m) => (
                name: asTextOrNull(m['name'])?.trim() ?? '',
                from: asNum(m['from'])?.toDouble() ?? 0,
                cashback: asNum(m['cashback'])?.toDouble() ?? 0,
              ))
          .where((t) => t.name.isNotEmpty)
          .toList()
        ..sort((a, b) => a.from.compareTo(b.from));
      if (parsed.isEmpty) return;
      tiers = parsed;
    } catch (_) {
      // Оставляем то, что уже было.
    }
  }

  /// Возврат к дефолтным порогам — используется тестами и на случай, если
  /// понадобится откатить кастомные настройки без перезапуска процесса.
  static void resetTiers() => tiers = _defaultTiers;

  /// Уровень лояльности — считается от суммы закрытых чеков.
  String get tier => _currentTier.name;

  ({String name, double from, double cashback}) get _currentTier {
    var result = tiers.first;
    for (final t in tiers) {
      if (totalSpent >= t.from) result = t;
    }
    return result;
  }

  /// Следующий уровень, если он есть. null — гость уже на «Алмазе».
  ({String name, double from, double cashback})? get nextTier {
    for (final t in tiers) {
      if (totalSpent < t.from) return t;
    }
    return null;
  }

  /// Сколько ещё потратить до следующего уровня. 0 — уровень максимальный.
  double get toNextTier {
    final next = nextTier;
    return next == null ? 0 : next.from - totalSpent;
  }

  /// Доля пройденного пути до следующего уровня (0..1) — для прогресс-бара.
  double get tierProgress {
    final next = nextTier;
    if (next == null) return 1;
    final from = _currentTier.from;
    final span = next.from - from;
    if (span <= 0) return 1;
    return ((totalSpent - from) / span).clamp(0.0, 1.0);
  }

  /// Процент кешбэка бонусами по уровню.
  double get cashbackPercent => accrualOff ? 0 : _currentTier.cashback;

  /// Заведение не начисляет бонусы за визит (settings/loyalty.accrualOff).
  /// Накопленное гость тратит как раньше.
  static bool accrualOff = false;

  /// Бонусов нет и не начисляют — карточку гостю не показываем.
  static bool hideBonuses(ClientProfile? p) => accrualOff && (p?.bonusBalance ?? 0) < 0.005;

  static DateTime? _ahead(Object? v) {
    final d = v is Timestamp ? v.toDate() : null;
    return d != null && d.isAfter(DateTime.now()) ? d : null;
  }

  factory ClientProfile.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final created = data['createdAt'];
    final last = data['lastVisitAt'];
    return ClientProfile(
      uid: doc.id,
      name: asText(data['name']),
      phone: asText(data['phone']),
      bonusBalance: (data['bonusBalance'] ?? 0).toDouble(),
      totalSpent: (data['totalSpent'] ?? 0).toDouble(),
      visits: asNum(data['visits'])?.toInt() ?? 0,
      discountCardId: asText(data['discountCardId']),
      discountPercent: clampPercent(data['discountPercent']),
      activeSessionId: asText(data['activeSessionId']),
      lastVisitId: asText(data['lastVisitId']),
      ratedVisitId: asText(data['ratedVisitId']),
      activeTableId: asText(data['activeTableId']),
      favoriteItemIds:
          asList(data['favoriteItemIds']).map((e) => e.toString()).toList(),
      pushToken: asText(data['pushToken']),
      aiProfile: asText(data['aiProfile']),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
      lastVisitAt: last is Timestamp ? last.toDate() : null,
      consentEdition: asText(data['consentEdition']),
      adsConsent: data['adsConsent'] == true,
      birthdayDay: (data['birthdayDay'] as num?)?.toInt() ?? 0,
      birthdayMonth: (data['birthdayMonth'] as num?)?.toInt() ?? 0,
      bonusBurnAt: _ahead(data['bonusBurnAt']),
      giftUntil: _ahead((data['birthdayGift'] as Map?)?['until']),
      promo: GuestPromo.fromMap(data['promo']),
      depositBalance: asNum(data['depositBalance'])?.toDouble() ?? 0,
      debtBalance: asNum(data['debtBalance'])?.toDouble() ?? 0,
      debtLimit: asNum(data['debtLimit'])?.toDouble(),
      debtSince: data['debtSince'] is Timestamp ? (data['debtSince'] as Timestamp).toDate() : null,
    );
  }

  Map<String, dynamic> toMap() => {
        if (Pd.mirror) 'name': name,
        if (Pd.mirror) 'phone': phone,
        'bonusBalance': bonusBalance,
        'totalSpent': totalSpent,
        'visits': visits,
        'discountCardId': discountCardId,
        'discountPercent': discountPercent,
        'activeSessionId': activeSessionId,
        'lastVisitId': lastVisitId,
        'ratedVisitId': ratedVisitId,
        'activeTableId': activeTableId,
        'favoriteItemIds': favoriteItemIds,
        'pushToken': pushToken,
        'aiProfile': aiProfile,
        'createdAt': Timestamp.fromDate(createdAt),
        'lastVisitAt': lastVisitAt != null ? Timestamp.fromDate(lastVisitAt!) : null,
      };
}

/// Чем закончилась попытка «сесть за стол» по QR-коду.
///
/// Четыре исхода: в профиле нет телефона, и его нужно указать перед
/// привязкой; за столом нет открытых чеков; привязались к единственному;
/// чеков несколько и гостю нужно выбрать свой.
class TableBindResult {
  final String? sessionId;
  final List<TableCheck> choices;
  final String tableName;
  final bool phoneRequired;

  const TableBindResult.empty()
      : sessionId = null,
        choices = const [],
        tableName = '',
        phoneRequired = false;

  const TableBindResult.bound(String this.sessionId)
      : choices = const [],
        tableName = '',
        phoneRequired = false;

  const TableBindResult.choose(this.choices, this.tableName)
      : sessionId = null,
        phoneRequired = false;

  const TableBindResult.needsPhone()
      : sessionId = null,
        choices = const [],
        tableName = '',
        phoneRequired = true;

  /// За столом нет ни одного открытого чека.
  bool get isEmpty => !phoneRequired && sessionId == null && choices.isEmpty;

  /// Нужно спросить гостя, какой чек его.
  bool get needsChoice => !phoneRequired && sessionId == null && choices.isNotEmpty;
}

/// Один визит гостя — документ clients/{uid}/visits/{sessionId}.
///
/// Отдельная «вечная» запись, а не ссылка на чек: коллекцию sessions гостю
/// читать нельзя (там чужие счета), а историю своих посещений он видеть
/// должен. Пишется кассой один раз при закрытии чека и больше не меняется.
class GuestVisit {
  final String id;
  final DateTime date;
  final String tableName;

  /// Сумма чека со скидкой — она же копится в totalSpent и двигает уровень.
  final double total;

  /// Сколько из неё получено живыми деньгами (с них считается кешбэк).
  final double paid;

  final double bonusEarned;
  final double bonusSpent;
  final List<GuestVisitItem> items;

  /// Чек вернули: сумма и бонусы этого визита отменены.
  final bool refunded;

  const GuestVisit({
    required this.id,
    required this.date,
    this.tableName = '',
    this.total = 0,
    this.paid = 0,
    this.bonusEarned = 0,
    this.bonusSpent = 0,
    this.items = const [],
    this.refunded = false,
  });

  factory GuestVisit.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final date = data['date'];
    return GuestVisit(
      id: doc.id,
      date: date is Timestamp ? date.toDate() : DateTime.now(),
      tableName: asText(data['tableName']),
      total: (data['total'] ?? 0).toDouble(),
      paid: (data['paid'] ?? 0).toDouble(),
      bonusEarned: (data['bonusEarned'] ?? 0).toDouble(),
      bonusSpent: (data['bonusSpent'] ?? 0).toDouble(),
      items: asList(data['items'])
          .whereType<Map>().map((e) => GuestVisitItem.fromMap(Map<String, dynamic>.from(e)))
          .toList(),
      refunded: data['refunded'] == true,
    );
  }
}

/// Строка истории бонусов гостя (bonusOperations) — как её показать.
///
/// У начисления за визит в amount лежит оплаченная сумма, а сами бонусы —
/// в bonus; у остальных операций бонусы в amount.
class BonusOpView {
  final bool plus;
  final double bonuses;
  final String title;
  const BonusOpView(this.plus, this.bonuses, this.title);

  factory BonusOpView.fromMap(Map<String, dynamic> m) {
    final type = asTextOrNull(m['type']) ?? '';
    final reason = asTextOrNull(m['reason']) ?? '';
    final plus = type == 'accrual' || type == 'redeem_cancelled';
    final bonuses = ((m['bonus'] ?? m['amount'] ?? 0) as num).toDouble();
    final note = asTextOrNull(m['note']) ?? '';
    final title = _title(type, reason, plus);
    return BonusOpView(plus, bonuses, reason == 'manual' && note.isNotEmpty ? '$title: $note' : title);
  }

  static String _title(String type, String reason, bool plus) {
    switch (reason) {
      case 'giftCard':
        return 'Сертификат активирован';
      case 'referral_invitee':
        return 'Бонус за код друга';
      case 'referral_inviter':
        return 'Друг дошёл до нас';
      case 'birthday':
        return 'Подарок ко дню рождения';
      case 'expired':
        return 'Бонусы сгорели';
      case 'winback':
        return 'Подарок: ждём вас снова';
      case 'manual':
        return plus ? 'Начислено заведением' : 'Списано заведением';
      case 'refund':
        return plus ? 'Возврат чека: бонусы вернулись' : 'Возврат чека: бонусы за визит отменены';
      case 'refund_undone':
        return plus ? 'Возврат отменён: бонусы за визит' : 'Возврат отменён: бонусы списаны снова';
    }
    if (type == 'redeem_cancelled') return 'Оплата бонусами отменена';
    return plus ? 'Начисление за визит' : 'Списание бонусов';
  }
}

/// Подарок «Вернуть гостя» в профиле гостя (поле promo). Пишет сервер:
/// гостю с согласием на предложения, который давно не приходил, — текст
/// заведения и, по желанию, бонусы (они уже начислены на счёт).
class GuestPromo {
  final String id;
  final String title;
  final String text;
  final int bonus;
  final String from;
  final DateTime? until;

  const GuestPromo({
    required this.id,
    required this.title,
    this.text = '',
    this.bonus = 0,
    this.from = '',
    this.until,
  });

  /// Null — поля нет, оно неполное или срок показа ([until]) прошёл.
  static GuestPromo? fromMap(Object? raw, {DateTime? now}) {
    if (raw is! Map) return null;
    final id = asText(raw['id']).trim();
    final title = asText(raw['title']).trim();
    if (id.isEmpty || title.isEmpty) return null;
    final u = raw['until'];
    final until = u is Timestamp ? u.toDate() : null;
    if (until != null && until.isBefore(now ?? DateTime.now())) return null;
    return GuestPromo(
      id: id,
      title: title,
      text: asText(raw['text']).trim(),
      bonus: asNum(raw['bonus'])?.toInt() ?? 0,
      from: asText(raw['from']).trim(),
      until: until,
    );
  }

  /// Текст уведомления: сообщение заведения и бонусы, если они есть.
  String get body {
    final gift = bonus > 0 ? '+$bonus бонусов уже на счету.' : '';
    return [text, gift].where((s) => s.isNotEmpty).join(' ');
  }
}

/// Строка заказа внутри визита — хранится копией, чтобы история не
/// «поехала», если позицию меню потом переименуют или удалят.
class GuestVisitItem {
  final String name;
  final int qty;
  final double price;

  const GuestVisitItem({required this.name, this.qty = 1, this.price = 0});

  factory GuestVisitItem.fromMap(Map<String, dynamic> m) => GuestVisitItem(
        name: m['name']?.toString() ?? '',
        qty: asNum(m['qty'])?.toInt() ?? 1,
        price: (m['price'] ?? 0).toDouble(),
      );
}

/// Тип обращения гостя из-за стола.
///
/// [waiter] исторически означает вызов КАЛЬЯНЩИКА (см. label) — так было с
/// самого начала, менять код/данные в уже созданных документах waiterCalls
/// ради переименования смысла не стали. [callWaiter] — новый, отдельный тип
/// для настоящего вызова ОФИЦИАНТА, добавлен позже, когда в заведении стало
/// много персонала разных специализаций и один пункт "Позвать" перестал
/// различать, кого именно нужно (см. AppConstants.position* и
/// [targetPosition] ниже — по нему фильтруется адресат вызова).
enum GuestCallType { waiter, coal, bill, refill, callWaiter, paid }

extension GuestCallTypeX on GuestCallType {
  String get code => name;

  String get label {
    switch (this) {
      case GuestCallType.waiter:
        return 'Позвать кальянщика';
      case GuestCallType.coal:
        return 'Поменять угли';
      case GuestCallType.bill:
        return 'Счёт, пожалуйста';
      case GuestCallType.refill:
        return 'Перезабивка';
      case GuestCallType.callWaiter:
        return 'Позвать официанта';
      case GuestCallType.paid:
        return 'Оплачено онлайн';
    }
  }

  /// Кому из персонала адресован этот вызов — см. AppConstants.position*.
  /// Сотрудник с [AppConstants.positionUniversal] (по умолчанию у всех, пока
  /// владелец не назначил специализацию — см. Employee.position) видит и
  /// получает ЛЮБОЙ вызов независимо от этого поля.
  String get targetPosition {
    switch (this) {
      case GuestCallType.coal:
      case GuestCallType.refill:
      case GuestCallType.waiter:
        return AppConstants.positionHookahMaster;
      case GuestCallType.bill:
      case GuestCallType.callWaiter:
      case GuestCallType.paid:
        return AppConstants.positionWaiter;
    }
  }

  static GuestCallType fromCode(String? c) => GuestCallType.values.firstWhere(
        (e) => e.name == c,
        orElse: () => GuestCallType.waiter,
      );
}

/// Вызов персонала гостем — документ waiterCalls/{id}.
/// Появляется на POS мгновенно (стрим) и подсвечивает стол на карте зала.
class WaiterCall {
  final String id;
  final String tableId;
  final String tableName;
  final String sessionId;
  final String clientUid;
  final String _guestName;
  String get guestName => Pd.guestName(clientUid, _guestName);
  final GuestCallType type;
  final String comment;

  /// 'new' | 'done'
  final String status;
  final DateTime createdAt;
  final DateTime? doneAt;
  final String _doneBy;
  String get doneBy => Pd.whoName(_doneBy);

  WaiterCall({
    required this.id,
    required this.tableId,
    this.tableName = '',
    this.sessionId = '',
    this.clientUid = '',
    String guestName = '',
    this.type = GuestCallType.waiter,
    this.comment = '',
    this.status = 'new',
    required this.createdAt,
    this.doneAt,
    String doneBy = '',
  }) : _doneBy = doneBy, _guestName = guestName;

  bool get isOpen => status == 'new';

  /// Сколько минут гость уже ждёт — для SLA-подсветки на POS.
  int get waitingMinutes => DateTime.now().difference(createdAt).inMinutes;

  factory WaiterCall.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final created = data['createdAt'];
    final done = data['doneAt'];
    return WaiterCall(
      id: doc.id,
      tableId: asText(data['tableId']),
      tableName: asText(data['tableName']),
      sessionId: asText(data['sessionId']),
      clientUid: asText(data['clientUid']),
      guestName: asText(data['guestName']),
      type: GuestCallTypeX.fromCode(asTextOrNull(data['type'])),
      comment: asText(data['comment']),
      status: asText(data['status'], 'new'),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
      doneAt: done is Timestamp ? done.toDate() : null,
      doneBy: asText(data['doneBy']),
    );
  }

  Map<String, dynamic> toMap() => {
        'tableId': tableId,
        'tableName': tableName,
        'sessionId': sessionId,
        'clientUid': clientUid,
        if (Pd.mirror) 'guestName': guestName,
        'type': type.code,
        'comment': comment,
        'status': status,
        'createdAt': Timestamp.fromDate(createdAt),
        'doneAt': doneAt != null ? Timestamp.fromDate(doneAt!) : null,
        'doneBy': Pd.who(_doneBy),
      };
}

/// Заказ, собранный гостем в приложении за своим столом — guestOrders/{id}.
/// Не попадает в чек автоматически: сотрудник подтверждает его на POS,
/// после чего позиции добавляются в сессию (списывается склад как обычно).
class GuestOrder {
  final String id;
  final String sessionId;
  final String tableId;
  final String tableName;
  final String clientUid;
  final String _guestName;
  String get guestName => Pd.guestName(clientUid, _guestName);
  final List<OrderItem> items;
  final String comment;

  /// Кому заказ (AppConstants.position*): кальян — кальянщику, блюда и
  /// напитки — официанту. Пусто — старый заказ, для всех.
  final String targetPosition;

  /// 'new' | 'preparing' | 'ready' | 'rejected'
  final String status;
  final String rejectReason;

  /// Заказ с собой ('takeaway') или доставка ('delivery') из приложения —
  /// пусто у заказа за столом.
  final String orderType;
  final DateTime createdAt;
  final DateTime? handledAt;
  final String _handledBy;
  String get handledBy => Pd.whoName(_handledBy);

  GuestOrder({
    required this.id,
    required this.sessionId,
    required this.tableId,
    this.tableName = '',
    this.clientUid = '',
    String guestName = '',
    this.items = const [],
    this.comment = '',
    this.targetPosition = '',
    this.status = 'new',
    this.rejectReason = '',
    this.orderType = '',
    required this.createdAt,
    this.handledAt,
    String handledBy = '',
  }) : _handledBy = handledBy, _guestName = guestName;

  /// Заказ ещё в работе у персонала.
  bool get isOpen => status == 'new' || status == 'preparing';

  /// Заказ адресован сотруднику этой специализации. Универсал и старые
  /// заказы без адресата — для всех.
  bool isFor(String position) =>
      targetPosition.isEmpty ||
      position == AppConstants.positionUniversal ||
      position == targetPosition;

  /// Подпись стадии для гостя.
  String get statusLabel {
    switch (status) {
      case 'preparing':
        return 'Готовим';
      case 'ready':
        return 'Готово, несём';
      case 'rejected':
        return 'Отклонён';
      default:
        return 'Ждёт подтверждения';
    }
  }

  double get total => items.fold(0.0, (s, i) => s + i.total);

  factory GuestOrder.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final created = data['createdAt'];
    final handled = data['handledAt'];
    return GuestOrder(
      id: doc.id,
      sessionId: asText(data['sessionId']),
      tableId: asText(data['tableId']),
      tableName: asText(data['tableName']),
      clientUid: asText(data['clientUid']),
      guestName: asText(data['guestName']),
      items: asList(data['items'])
          .whereType<Map>().map((e) => OrderItem.fromMap(Map<String, dynamic>.from(e)))
          .toList(),
      comment: asText(data['comment']),
      targetPosition: asText(data['targetPosition']),
      status: asText(data['status'], 'new'),
      rejectReason: asText(data['rejectReason']),
      orderType: asText(data['orderType']),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
      handledAt: handled is Timestamp ? handled.toDate() : null,
      handledBy: asText(data['handledBy']),
    );
  }

  Map<String, dynamic> toMap() => {
        'sessionId': sessionId,
        'tableId': tableId,
        'tableName': tableName,
        'clientUid': clientUid,
        if (Pd.mirror) 'guestName': guestName,
        'items': items.map((e) => e.toMap()).toList(),
        'comment': comment,
        if (targetPosition.isNotEmpty) 'targetPosition': targetPosition,
        'status': status,
        'rejectReason': rejectReason,
        'createdAt': Timestamp.fromDate(createdAt),
        'handledAt': handledAt != null ? Timestamp.fromDate(handledAt!) : null,
        'handledBy': Pd.who(_handledBy),
      };
}

/// Отзыв гостя о визите — reviews/{id}. Собирается после закрытия чека,
/// анализируется ИИ-агентом «Качество сервиса».
class GuestReview {
  final String id;
  final String sessionId;
  final String clientUid;
  final String _guestName;
  String get guestName => Pd.guestName(clientUid, _guestName);
  final int rating; // 1..5
  final String text;

  /// Разбор отзыва ИИ: тема, тональность, что починить.
  final String aiSummary;
  final DateTime createdAt;

  GuestReview({
    required this.id,
    required this.sessionId,
    this.clientUid = '',
    String guestName = '',
    required this.rating,
    this.text = '',
    this.aiSummary = '',
    required this.createdAt,
  }) : _guestName = guestName;

  factory GuestReview.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    final created = data['createdAt'];
    return GuestReview(
      id: doc.id,
      sessionId: asText(data['sessionId']),
      clientUid: asText(data['clientUid']),
      guestName: asText(data['guestName']),
      rating: asNum(data['rating'])?.toInt() ?? 5,
      text: asText(data['text']),
      aiSummary: asText(data['aiSummary']),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
    );
  }

  Map<String, dynamic> toMap() => {
        'sessionId': sessionId,
        'clientUid': clientUid,
        if (Pd.mirror) 'guestName': guestName,
        'rating': rating,
        'text': text,
        'aiSummary': aiSummary,
        'createdAt': Timestamp.fromDate(createdAt),
      };
}

/// Подтягивает пороги/кешбек программы лояльности из settings/loyalty (см.
/// lib/screens/admin/loyalty_settings_screen.dart), если владелец их
/// настроил — и подменяет [ClientProfile.tiers]. Вызывается один раз при
/// старте и кассы (lib/main.dart), и гостевого приложения (kolibri_main.dart):
/// именно в этих двух местах читаются/начисляются бонусы гостю, поэтому
/// обоим процессам нужны одни и те же цифры. Не блокирует старт — работает
/// в фоне, приложение продолжает жить по дефолтным порогам, пока не
/// подгрузится (доли секунды), а не показывает экран загрузки ради этого.
Future<void> loadLoyaltyTierSettings() async {
  try {
    final doc = await AppScope.col('settings').doc('loyalty').get();
    final raw = doc.data()?['tiers'];
    if (raw is List) ClientProfile.applyTiers(raw);
    PromoPolicy.apply(doc.data());
    BirthdayService.apply(doc.data());
    ClientProfile.accrualOff = doc.data()?['accrualOff'] == true;
  } catch (_) {
    // Нет сети/документа/прав — работаем с дефолтными порогами.
  }
}

/// Строки о сроке бонусов под балансом гостя: что и до какого дня сгорит.
List<String> bonusTermLines(ClientProfile? p) {
  String d(DateTime t) => '${'${t.day}'.padLeft(2, '0')}.${'${t.month}'.padLeft(2, '0')}.${t.year}';
  if (p == null || p.bonusBalance < 0.005) return const [];
  return [
    if (p.giftUntil != null) 'Подарок ко дню рождения действует до ${d(p.giftUntil!)}',
    if (p.bonusBurnAt != null) 'Бонусы сгорят ${d(p.bonusBurnAt!)}, если не зайдёте раньше',
  ];
}
