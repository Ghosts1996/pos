// Жизнь гостя целиком — код приложения и кассы против настоящего сервера
// данных с правилами saas/firestore.rules, в одном заведении и в сети:
// первый запуск → профиль → стол → заказ → вызов → чаевые → бонусы → отзыв →
// код друга → сертификат → бронь → очередь → смена телефона.
// Повод: правило отказывало профилю нового гостя, и приложение не открывалось
// ни у кого, кто поставил его впервые, — а прежние гости ничего не замечали.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/new_guest_path_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/services/kolibri_auth_service.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/gift_card_service.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/services/referral_service.dart';
import 'package:hookah_pos/services/tips_service.dart';
import 'package:hookah_pos/utils/typed_code.dart';
import 'package:http/http.dart' as http;

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  final engines = <String, LocalEngine>{};
  late Directory tmp;

  setUpAll(() {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('newguest');
  });
  tearDownAll(() {
    for (final e in engines.values) {
      e.dispose();
    }
  });

  /// Дальше действует этот человек: гость со своим телефоном или касса.
  void act(String uid, (String, String?) at) {
    final e = engines[uid] ??= LocalEngine(baseUrl: _url, storageDir: Directory('${tmp.path}/$uid'), auth: _TestAuth(uid))..start();
    AppDb.debugUse(LocalFirestore(e), engine: e);
    AppScope.enterTenant(at.$1, chainId: at.$2);
  }

  /// То, что пишет сервер в РФ: отметка «номер записан», квитанция контакта.
  Future<void> server(String path, Map<String, dynamic> data) async {
    final r = await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({'path': path, 'data': data}));
    expect(r.statusCode, 200);
  }

  Future<Map<String, dynamic>> client(String uid) async =>
      (await AppScope.loyaltyCol('clients').doc(uid).get(const GetOptions(source: Source.server))).data()!;

  for (final (name, at) in [('одно заведение', ('tenantA', null)), ('сеть', ('tenantC', 'chainC'))]) {
    test('новый гость, $name: от первого запуска до смены телефона', () async {
      final n = DateTime.now().microsecondsSinceEpoch.toString();
      final guest = 'ng$n', friend = 'fr$n', table = 'nt$n', check = 'ns$n';
      // Служба держит базу того, кто её создал, — у каждого своя.
      GuestLinkService service() => GuestLinkService();

      // Касса: стол с открытым счётом, сертификат.
      act('ownerA', at);
      await AppScope.col('sessions').doc(check).set({
        'status': 'active', 'tableId': table, 'tableName': 'Стол Г', 'guestTag': '', //
        'orderItems': [{'name': 'Чай', 'price': 300, 'qty': 1}],
      });
      await AppScope.col('tables').doc(table).set({
        'name': 'Стол Г', 'x': 0.5, 'y': 0.5, 'status': 'occupied', //
        'activeSessionIds': [check], 'openChecks': [{'id': check, 'label': 'Счёт 1'}],
      });
      final gift = await GiftCardService.instance.issue(bonusAmount: 100, maxUses: 5);

      // Друг ставит приложение и получает код для приглашения.
      act(friend, at);
      await service().ensureProfile(friend);
      final friendCode = await ReferralService.instance.ensureCode(friend);

      // Первый запуск: профиля ещё нет.
      act(guest, at);
      expect((await service().ensureProfile(guest)).visits, 0);
      await service().markDevice(guest, 'TEEAH6');
      await service().toggleFavorite(guest, 'dish1', true);
      expect(await ReferralService.instance.ensureCode(guest), isNotEmpty);
      expect(await ReferralService.instance.applyCode(uid: guest, code: ' ${friendCode.toLowerCase()} '), startsWith('Код принят'));
      expect((await service().bindToTable(guest, table)).phoneRequired, isTrue, reason: 'без номера за стол не садимся — просим номер');

      // Номер записан в РФ — сервер отмечает это в профиле.
      act('ownerA', at);
      await AppScope.loyaltyCol('clients').doc(guest).set({'phoneOnFile': true}, SetOptions(merge: true));

      act(guest, at);
      expect((await service().bindToTable(guest, table)).sessionId, check, reason: 'сел за стол по QR');
      expect((await AppScope.col('sessions').doc(check).get()).data()!['tableName'], 'Стол Г', reason: 'видит свой счёт');
      expect(await service().placeGuestOrder(
        sessionId: check, tableId: table, tableName: 'Стол Г', clientUid: guest, comment: 'без сахара', targetPosition: 'waiter',
        items: [OrderItem(menuItemId: 'm1', name: 'Чай', price: 300, qty: 2)],
      ), isNotEmpty);
      final call = await service().callStaff(tableId: table, tableName: 'Стол Г', type: GuestCallType.waiter, sessionId: check, clientUid: guest);
      final tip = await TipsService.instance.leaveTip(amount: 100, sessionId: check, tableName: 'Стол Г', clientUid: guest);
      await TipsService.instance.cancel(tip);

      final booking = AppScope.col('reservations').doc();
      await server('tenants/${at.$1}/contactReceipts/reservation_${booking.id}', {'uid': guest});
      await booking.set(ReservationModel(
        id: booking.id, guestName: '', phone: '', clientUid: guest, guestsCount: 2, tableId: '', tableName: '', //
        startTime: DateTime.now().add(const Duration(hours: 5)), createdAt: DateTime.now(),
      ).toMap());
      final queue = AppScope.col('waitlist').doc();
      await server('tenants/${at.$1}/contactReceipts/waitlist_${queue.id}', {'uid': guest});
      await queue.set(WaitlistEntry(id: '', guestName: '', clientUid: guest, createdAt: DateTime.now(), source: 'kolibri').toMap());
      expect(await GiftCardService.instance.requestActivation(code: ' ${gift.code.toLowerCase()}', clientUid: guest), isNull, reason: 'заявка на сертификат принята');

      // Касса всё это видит, закрывает счёт и начисляет бонусы — один раз.
      act('ownerA', at);
      expect((await AppScope.col('waiterCalls').doc(call).get()).exists, isTrue, reason: 'вызов дошёл до кассы');
      for (var i = 0; i < 2; i++) {
        await service().accrueBonuses(clientUid: guest, sessionId: check, paidAmount: 1000, billTotal: 1000, tableName: 'Стол Г');
      }
      var d = await client(guest);
      expect([d['visits'], d['totalSpent'], d['bonusBalance']], [1, 1000, 30]);
      await ReferralService.instance.rewardIfFirstVisit(guest);
      d = await client(guest);
      expect(d['bonusBalance'], greaterThan(30), reason: 'подарок за код друга');
      expect((await client(friend))['bonusBalance'], greaterThan(0), reason: 'и другу');
      final had = (d['bonusBalance'] as num).toDouble();
      expect(await service().redeemBonuses(clientUid: guest, sessionId: 'x$n', requested: 20), 20);

      // Гость видит визит и ставит оценку.
      act(guest, at);
      expect((await service().visitById(guest, check).firstWhere((v) => v != null).timeout(const Duration(seconds: 10)))!.id, check);
      await service().addReview(GuestReview(id: '', sessionId: check, clientUid: guest, rating: 5, text: 'Вкусно', createdAt: DateTime.now()));
      await service().markVisitRated(guest, check);
      expect((await client(guest))['ratedVisitId'], check);

      // Новый телефон: приложение впервые, бонусы переносит касса по номеру и
      // ID с экрана — даже если ID набрали русскими буквами.
      final phone = '79${n.substring(n.length - 9)}';
      var fresh = 'np$n';
      act('ownerA', at);
      await AppScope.loyaltyCol('clients').doc(guest).set({'phone': phone}, SetOptions(merge: true));
      act(fresh, at);
      await service().ensureProfile(fresh);
      await service().markDevice(fresh, 'KA${n.substring(n.length - 4)}');
      // Гость вышел из аккаунта и вошёл снова: на том же телефоне новый профиль.
      final left = fresh;
      fresh = 'nq$n';
      act(fresh, at);
      await service().ensureProfile(fresh);
      await service().markDevice(fresh, 'KA${n.substring(n.length - 4)}');
      act('ownerA', at);
      await service().linkApp(guest: (await service().findByPhone(phone))!, app: (await service().findApp(' ка ${n.substring(n.length - 4)}'))!);
      d = await client(fresh);
      expect([d['visits'], d['bonusBalance']], [1, had - 20], reason: 'визиты и бонусы на новом телефоне');
      expect((await client(left))['bonusBalance'], 0, reason: 'а не в брошенном профиле');
      // Стол теста не мешает соседним файлам: их зал — тот же стенд.
      await AppScope.col('tables').doc(table).delete();
    });
  }

  test('поиск без связи: «нет связи», а не «такого нет»', () async {
    act('ownerA', ('tenantA', null));
    await AppScope.loyaltyCol('clients').limit(1).get();
    await http.post(Uri.parse('$_url/__offline'), body: '{"on":true}');
    try {
      final link = GuestLinkService();
      final offline = throwsA(isA<FirebaseException>().having((e) => e.code, 'код', 'unavailable'));
      await expectLater(link.findByPhone('79990001122'), offline);
      await expectLater(link.findByShortDeviceId('ZZZZZZ'), offline);
      await expectLater(GiftCardService.instance.find('KLB-ZZZZ-ZZZZ'), offline);
      await expectLater(FirestoreService().findCardByNumber('00777'), offline);
    } finally {
      await http.post(Uri.parse('$_url/__offline'), body: '{"on":false}');
    }
  });

  test('скидочная карта: номер находится в любой раскладке', () async {
    act('ownerA', ('tenantA', null));
    final n = DateTime.now().microsecondsSinceEpoch;
    await AppScope.col('discountCards').add({'cardNumber': 'BK$n', 'guestName': 'А', 'discountPercent': 5, 'active': true});
    await AppScope.col('discountCards').add({'cardNumber': 'Друг $n', 'guestName': 'Б', 'discountPercent': 7, 'active': true});
    expect((await FirestoreService().findCardByNumber('вк$n'))?.guestName, 'А');
    expect((await FirestoreService().findCardByNumber('Друг $n'))?.guestName, 'Б');
    expect(await FirestoreService().findCardByNumber('нет$n'), isNull);
  });

  test('коды с русской клавиатуры', () {
    expect(typedCode(' теЕАН6 '), 'TEEAH6');
    expect(typedCode('клв'), isNot('KLB'), reason: 'Л — не похожа ни на что, не угадываем');
    expect(typedSlug('Kаfe–Leto'), 'kafe-leto');
    expect(KolibriAuthService.shortCodeOf('к7qм 4хтr'), 'K7QM4XTR');
  });
}
