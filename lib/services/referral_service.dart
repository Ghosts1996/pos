import 'package:cloud_firestore/cloud_firestore.dart';
import '../build_info.dart';
import 'app_scope.dart';
import 'venue_service.dart';
import 'push_service.dart';
import '../data/app_db.dart';
import '../utils/typed_code.dart';

/// Реферальная программа «приведи друга».
///
/// У каждого гостя есть короткий код (KLB-XXXX). Новый гость вводит его при
/// первом визите; когда он закрывает первый чек, бонусы получают оба.
/// Начисление приглашающему происходит один раз на приглашённого.
class ReferralService {
  ReferralService._();
  static final ReferralService instance = ReferralService._();

  FirebaseFirestore get _db => AppDb.instance;

  /// Обезличенный указатель «код → uid».
  ///
  /// Как и phoneIndex, он нужен потому, что гость по firestore.rules может
  /// прочитать только свой документ в clients: запрос
  /// `where('referralCode', ...)` правила отклоняют. Из-за этого вся
  /// реферальная программа в приложении гостя молча не работала — код не
  /// выдавался, а чужой код не принимался. В указателе лежит только пара
  /// «код → uid», никаких персональных данных.
  CollectionReference<Map<String, dynamic>> get _codes =>
      AppScope.loyaltyCol('referralCodes');

  /// Сколько бонусов получает каждая сторона. В ZalPOS заведение задаёт
  /// свои в «Профиле заведения» (и может выключить приглашения).
  static double get inviterBonus => kSaasMode ? VenueService.instance.cached.referralInviterBonus : 300;
  static double get inviteeBonus => kSaasMode ? VenueService.instance.cached.referralInviteeBonus : 200;
  static bool get enabled => !kSaasMode || VenueService.instance.cached.referralEnabled;

  /// Код гостя. Генерируется один раз и живёт в профиле.
  Future<String> ensureCode(String uid) async {
    final ref = AppScope.loyaltyCol('clients').doc(uid);
    final snap = await ref.get();
    final existing = snap.data()?['referralCode'] as String?;
    if (existing != null && existing.isNotEmpty) return existing;

    // Код из uid: коротко, стабильно и без обращения к счётчикам.
    final tail = uid.replaceAll(RegExp(r'[^A-Za-z0-9]'), '').toUpperCase();
    final code = 'KLB-${tail.substring(0, tail.length.clamp(0, 4)).padRight(4, '0')}';

    // Коллизии редки, но проверим и добавим цифру, если код занят.
    var finalCode = code;
    var attempt = 0;
    while (await _codeTaken(finalCode, uid) && attempt < 5) {
      attempt++;
      finalCode = '$code$attempt';
    }

    // Сначала закрепляем код в указателе, потом пишем в профиль: если
    // закрепить не вышло, профиль не получит код, на который нельзя сослаться.
    await _codes.doc(finalCode).set({'uid': uid});
    await ref.set({'referralCode': finalCode}, SetOptions(merge: true));
    return finalCode;
  }

  Future<bool> _codeTaken(String code, String uid) async {
    final doc = await _codes.doc(code).get();
    if (!doc.exists) return false;
    final owner = (doc.data()?['uid'] as String?) ?? '';
    return owner.isNotEmpty && owner != uid;
  }

  /// Гость вводит код пригласившего. Начисление — не сразу, а после первого
  /// оплаченного визита, иначе код можно фармить без посещения.
  /// Возвращает текст результата для показа гостю.
  Future<String> applyCode({required String uid, required String code}) async {
    final normalized = typedCode(code);
    if (normalized.isEmpty) return 'Введите код.';
    if (!enabled) return 'Приглашения друзей здесь сейчас не действуют.';

    final me = await AppScope.loyaltyCol('clients').doc(uid).get();
    if ((me.data()?['referredBy'] as String?)?.isNotEmpty == true) {
      return 'Код уже применён раньше.';
    }
    if ((me.data()?['referralCode'] as String?) == normalized) {
      return 'Это ваш собственный код.';
    }
    if (((me.data()?['visits'] as num?)?.toInt() ?? 0) > 0) {
      return 'Код можно применить только до первого визита.';
    }

    final inviterDoc = await _codes.doc(normalized).getSure();
    final inviterId = (inviterDoc.data()?['uid'] as String?) ?? '';
    if (!inviterDoc.exists || inviterId.isEmpty) return 'Такого кода нет.';
    if (inviterId == uid) return 'Это ваш собственный код.';

    await AppScope.loyaltyCol('clients').doc(uid).set({
      'referredBy': inviterId,
      'referralCodeUsed': normalized,
    }, SetOptions(merge: true));

    return 'Код принят: после первого визита вам начислим '
        '${inviteeBonus.toStringAsFixed(0)} бонусов, другу — '
        '${inviterBonus.toStringAsFixed(0)}.';
  }

  /// Вызывается с POS после закрытия первого чека гостя.
  /// Идемпотентна: отметка referralRewarded проверяется и ставится в одной
  /// транзакции, поэтому два закрытия подряд не начислят бонусы дважды.
  Future<void> rewardIfFirstVisit(String uid) async {
    final ref = AppScope.loyaltyCol('clients').doc(uid);
    final inviterId = await _db.runTransaction<String?>((tx) async {
      final data = (await tx.get(ref)).data();
      if (data == null) return null;
      final inviterId = data['referredBy'] as String?;
      if (inviterId == null || inviterId.isEmpty) return null;
      if (data['referralRewarded'] == true) return null;
      if (((data['visits'] as num?)?.toInt() ?? 0) < 1) return null;

      final now = Timestamp.fromDate(DateTime.now());
      tx.set(ref, {
        'bonusBalance': FieldValue.increment(inviteeBonus),
        'referralRewarded': true,
      }, SetOptions(merge: true));
      tx.set(AppScope.loyaltyCol('clients').doc(inviterId), {
        'bonusBalance': FieldValue.increment(inviterBonus),
        'referralsCount': FieldValue.increment(1),
      }, SetOptions(merge: true));
      tx.set(AppScope.loyaltyCol('bonusOperations').doc(), {
        'clientUid': uid,
        'type': 'accrual',
        'amount': inviteeBonus,
        'reason': 'referral_invitee',
        'createdAt': now,
      });
      tx.set(AppScope.loyaltyCol('bonusOperations').doc(), {
        'clientUid': inviterId,
        'type': 'accrual',
        'amount': inviterBonus,
        'reason': 'referral_inviter',
        'createdAt': now,
      });
      return inviterId;
    });
    if (inviterId == null) return;

    // Без Cloud Functions push не уйдёт, но приглашающий увидит рост
    // баланса — его приложение уведомит об этом само.
    await PushService.instance.enqueue(
      clientUid: inviterId,
      title: 'Друг дошёл до нас',
      body: 'Вам начислено ${inviterBonus.toStringAsFixed(0)} бонусов. Спасибо!',
    );
  }

  /// Сколько приглашённых реально пришли и закрыли чек — по счётчику в
  /// профиле гостя ([rewardIfFirstVisit]): запрос по clients гостю закрыт.
  Stream<int> invitedCount(String uid) => AppScope.loyaltyCol('clients')
      .doc(uid)
      .snapshots()
      .map((d) => (d.data()?['referralsCount'] as num?)?.toInt() ?? 0);
}
