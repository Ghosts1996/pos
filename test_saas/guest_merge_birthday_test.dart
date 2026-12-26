// Гость сменил телефон: вместе с бонусами переезжают депозит, долг и день
// рождения, повтор ничего не удваивает. Начисление бонусов выключается сразу
// на всех кассах. Подарки и сгорание — сервер, saas-gateway/test.guest-bonuses.js.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/guest_merge_birthday_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/birthday_service.dart';
import 'package:hookah_pos/services/guest_link_service.dart';

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final service = GuestLinkService();

  setUpAll(() {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('gmb'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<void> put(String uid, Map<String, dynamic> d) => AppScope.loyaltyCol('clients').doc(uid).set(d);
  Future<Map<String, dynamic>?> get(String uid) async => (await AppScope.loyaltyCol('clients').doc(uid).get()).data();

  test('новый телефон: деньги и дата рождения переезжают', () async {
    await put('gm-old', {
      'name': 'Анна', 'phone': '79005550011', 'bonusBalance': 300, 'totalSpent': 12000, 'visits': 7, //
      'depositBalance': 1500.5, 'debtBalance': 0, 'debtLimit': 3000, 'birthdayDay': 5, 'birthdayMonth': 3, //
    });
    await AppScope.loyaltyCol('phoneIndex').doc('79005550011').set({'uid': 'gm-old'});
    await put('gm-new-device-000000000000', {'name': '', 'bonusBalance': 50, 'totalSpent': 500, 'visits': 1, 'shortDeviceId': 'GMNEW1'});
    await AppScope.loyaltyCol('walletOps').doc('gm-op').set({'clientUid': 'gm-old', 'type': 'deposit_in', 'amount': 1500.5});

    await service.linkApp(guest: (await service.findByPhone('79005550011'))!, app: (await service.findApp('GMNEW1'))!);
    final d = (await get('gm-new-device-000000000000'))!;
    expect([d['bonusBalance'], d['totalSpent'], d['visits'], d['depositBalance'], d['debtLimit']], [350, 12500, 8, 1500.5, 3000]);
    expect([d['birthdayDay'], d['birthdayMonth']], [5, 3]);
    expect(await get('gm-old'), isNull);
    expect((await AppScope.loyaltyCol('walletOps').doc('gm-op').get()).data()!['clientUid'], 'gm-new-device-000000000000');
  });

  test('«Привязать приложение» из карточки: гость без номера, стол, бронь, код друга, избранное', () async {
    await put('ln-old', {
      'name': 'Роман', 'phone': '', 'bonusBalance': 86, 'totalSpent': 5895, 'visits': 3, 'referralCode': 'LNCODE', //
      'activeSessionId': 'ln-check', 'activeTableId': 'ln-table', 'favoriteItemIds': ['a'],
      'lastVisitAt': Timestamp.fromMillisecondsSinceEpoch(1000000), 'lastVisitId': 'ln-v',
    });
    await AppScope.loyaltyCol('clients').doc('ln-old').collection('visits').doc('ln-v').set({'total': 100, 'date': Timestamp.now()});
    await AppScope.col('reservations').doc('ln-new').set({'clientUid': 'ln-old', 'status': 'confirmed'});
    await AppScope.col('reservations').doc('ln-past').set({'clientUid': 'ln-old', 'status': 'done'});
    await put('ln-app', {'name': '', 'phone': '79005550099', 'visits': 0, 'shortDeviceId': 'LNAPP7', 'lastVisitAt': null, 'activeSessionId': '', 'favoriteItemIds': ['b']});

    final guest = (await service.profileOnce('ln-old'))!, app = (await service.findApp('lnapp7'))!;
    // Обе кассы нажали «Привязать» разом — деньги переходят один раз.
    final both = await Future.wait([
      for (var i = 0; i < 2; i++)
        service.linkApp(guest: guest, app: app).then((_) => true, onError: (_) => false),
    ]);
    expect(both, contains(true));
    final d = (await get('ln-app'))!;
    expect([d['bonusBalance'], d['totalSpent'], d['visits'], d['name'], d['phone']], [86, 5895, 3, 'Роман', '79005550099']);
    expect([d['activeSessionId'], d['activeTableId'], d['lastVisitId'], d['referralCode']], ['ln-check', 'ln-table', 'ln-v', 'LNCODE']);
    expect(d['favoriteItemIds'], unorderedEquals(['a', 'b']));
    expect((await AppScope.loyaltyCol('referralCodes').doc('LNCODE').get()).data()!['uid'], 'ln-app');
    expect((await AppScope.col('reservations').doc('ln-new').get()).data()!['clientUid'], 'ln-app');
    expect((await AppScope.col('reservations').doc('ln-past').get()).data()!['clientUid'], 'ln-old', reason: 'прошлое — отчёты заведения');
    expect((await AppScope.loyaltyCol('clients').doc('ln-app').collection('visits').doc('ln-v').get()).exists, isTrue);
    expect(await get('ln-old'), isNull);
    await expectLater(service.linkApp(guest: guest, app: app), throwsStateError, reason: 'повтор не удваивает');
    expect((await get('ln-app'))!['bonusBalance'], 86);
  });

  test('бонусы за визит: выключили на другой кассе — эта тоже не начисляет', () async {
    final loyalty = AppScope.col('settings').doc('loyalty');
    Future<void> visit(String check) =>
        service.accrueBonuses(clientUid: 'acc', sessionId: check, paidAmount: 1000, billTotal: 1000);
    await put('acc', {'name': 'Пётр', 'bonusBalance': 100, 'visits': 1, 'bonusBurnAt': Timestamp.now()});
    await loyalty.set({'accrualOff': true});
    await visit('c1');
    var d = (await get('acc'))!;
    expect([d['bonusBalance'], d['visits'], d['totalSpent']], [100, 2, 1000], reason: 'визит засчитан, бонусов нет');
    expect(d.containsKey('bonusBurnAt'), isFalse, reason: 'пришёл — срок сгорания снят');
    await loyalty.set({'accrualOff': false});
    await visit('c2');
    d = (await get('acc'))!;
    expect(d['bonusBalance'], 130, reason: 'снова 3 %');
  });

  test('дни в месяце', () {
    expect(BirthdayService.valid(29, 2), isTrue);
    expect(BirthdayService.valid(31, 4), isFalse);
    expect(BirthdayService.valid(1, 13), isFalse);
  });
}
