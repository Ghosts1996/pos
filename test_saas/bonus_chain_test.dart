// Бонусы гостя под случайной нагрузкой (SaaS): списать, передумать, оплатить,
// начислить, вернуть чек, отменить возврат, поправить вручную — вперемешку, по
// два действия разом, с потерянными ответами и без связи. В конце баланс =
// начисления − списания по истории, и он никогда не минус.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/bonus_chain_test.dart
// Больше: STEPS=600 SEED=5
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:http/http.dart' as http;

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
const _t = 'tenants/tenantA';
final _tag = '${DateTime.now().microsecondsSinceEpoch % 1000000}';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  final steps = int.tryParse(Platform.environment['STEPS'] ?? '') ?? 80;
  final seed = int.tryParse(Platform.environment['SEED'] ?? '') ?? 27;
  late LocalEngine engine;
  late LocalFirestore db;
  late FirestoreService fs;
  late GuestLinkService link;
  var tables = 0;

  Future<void> post(String path, Object body) => http.post(Uri.parse('$_url$path'), body: jsonEncode(body));
  Future<void> sent() async {
    for (var i = 0; i < 400 && engine.pending.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(engine.pending, isEmpty, reason: 'очередь записей ушла');
  }

  Future<void> net(bool on) async {
    await post('/__offline', {'on': !on});
    NetStatus.online.value = on;
    if (on) engine.reconnectNow();
  }

  Future<Map<String, dynamic>> doc(String path) async =>
      (await db.doc('$_t/$path').get(const GetOptions(source: Source.server))).data() ?? const {};
  Future<double> balance(String uid) async => ((await doc('clients/$uid'))['bonusBalance'] as num).toDouble();
  Future<double> byOps(String uid) async {
    final s = await db.collection('$_t/bonusOperations').where('clientUid', isEqualTo: uid).get(const GetOptions(source: Source.server));
    return s.docs.fold<double>(0, (a, d) {
      final m = d.data(), type = m['type'];
      final v = ((m['bonus'] ?? m['amount']) as num).toDouble();
      return type == 'accrual' || type == 'redeem_cancelled' ? a + v : a - v;
    });
  }

  Future<String> guest(String name, double bonus) async {
    final uid = '${name}_$_tag';
    await db.doc('$_t/clients/$uid').set({'name': name, 'bonusBalance': 0, 'totalSpent': 0, 'visits': 0, 'createdAt': Timestamp.now()});
    if (bonus > 0) await link.adjustBonuses(clientUid: uid, delta: bonus);
    return uid;
  }

  late MenuItem dish;
  Future<SessionModel> check([int qty = 1]) async {
    final t = TableModel(id: 'bon${_tag}_${tables++}', name: 'Б$tables', x: 0.1, y: 0.1);
    await fs.addTable(t);
    final id = await fs.openSession(table: t, employeeName: 'Анна');
    await fs.addOrderItem(id, dish, qty: qty);
    return (await fs.sessionStream(id).firstWhere((s) => s != null && s.orderItems.isNotEmpty))!;
  }

  Future<bool> pay(SessionModel s, String uid, double bonus) async {
    final ok = await fs.closeSessionWithPayment(s.id, s.tableId,
        cash: s.totalWithDiscount - bonus, card: 0, comp: bonus, bonusSpent: bonus, orderItems: s.orderItems, employeeName: 'Анна', //
        expectedTotal: s.totalWithDiscount, loyaltyClientUid: uid);
    if (ok) {
      await link.accrueBonuses(clientUid: uid, sessionId: s.id, paidAmount: s.totalWithDiscount - bonus, billTotal: s.totalWithDiscount, bonusSpent: bonus, items: s.orderItems);
    }
    return ok;
  }

  setUpAll(() async {
    HttpOverrides.global = null;
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('bchain'), auth: _TestAuth());
    db = LocalFirestore(engine);
    AppDb.debugUse(db, engine: engine);
    engine.start();
    AppScope.enterTenant('tenantA');
    fs = FirestoreService();
    link = GuestLinkService();
    final id = await fs.addMenuItem(MenuItem(id: '', categoryId: 'c', name: 'Ужин $_tag', price: 1000));
    dish = MenuItem.fromDoc(await db.doc('$_t/menuItems/$id').get());
  });
  tearDownAll(() async {
    await net(true);
    engine.dispose();
  });

  test('касса выключилась посреди оплаты: чек помнит бонусы, второй раз не списывает', () async {
    final uid = await guest('anna', 500);
    final s = await check();
    expect(await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 300), 300);
    // Другая касса (или эта после перезапуска) открывает оплату того же чека.
    final again = SessionModel.fromDoc(await db.doc('$_t/sessions/${s.id}').get());
    expect([again.bonusHold?.uid, again.bonusHold?.amount], [uid, 300]);
    expect(await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 500), 300, reason: 'уже списанное, а не ещё 500');
    expect(await balance(uid), 200);
    // Передумали: вернулось один раз, сколько ни жми.
    expect(await Future.wait([link.releaseBonuses(s.id), link.releaseBonuses(s.id)]), unorderedEquals([300, 0]));
    expect(await link.releaseBonuses(s.id), 0);
    expect(await balance(uid), 500);
    expect(await byOps(uid), 500);
  });

  test('чек оплатили бонусами на одной кассе — «назад» на другой их не возвращает', () async {
    final uid = await guest('boris', 400);
    final s = await check();
    await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 400);
    expect(await pay(s, uid, 400), isTrue);
    expect(await link.releaseBonuses(s.id), 0);
    // Касса повторила начисление по старому чеку уже после следующего визита.
    final next = await check();
    expect(await pay(next, uid, 0), isTrue);
    await link.accrueBonuses(clientUid: uid, sessionId: s.id, paidAmount: 600, billTotal: 1000, bonusSpent: 400, items: s.orderItems);
    expect((await doc('clients/$uid'))['visits'], 2);
    expect(await balance(uid), await byOps(uid));
    expect(await balance(uid), 18 + 30, reason: '3 % с 600 ₽ и с 1000 ₽, 400 бонусов потрачены');
  });

  test('чек закрыли мимо списанных бонусов — они возвращаются гостю', () async {
    final uid = await guest('vera', 400);
    final s = await check();
    await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 400);
    expect(await fs.closeSessionWithPayment(s.id, s.tableId, cash: 1000, card: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Анна', expectedTotal: 1000), isTrue);
    expect(await link.releaseBonuses(s.id), 400);
    expect(await balance(uid), 400);
  });

  test('касса выключилась сразу после закрытия: визита нет, но возврат отдаёт потраченные бонусы — один раз', () async {
    final uid = await guest('kira', 300);
    final s = await check();
    await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 300);
    expect(await fs.closeSessionWithPayment(s.id, s.tableId, cash: 700, card: 0, comp: 300, bonusSpent: 300, orderItems: s.orderItems, employeeName: 'Анна', //
        expectedTotal: 1000, loyaltyClientUid: uid), isTrue);
    expect(await Future.wait([fs.refundSession(s.id), fs.refundSession(s.id)]), unorderedEquals([true, false]));
    expect(await balance(uid), 300);
    await fs.undoRefundSession(s.id);
    expect([await balance(uid), await byOps(uid)], [0, 0], reason: 'отменили возврат — снова потрачены');
  });

  test('счёт влили в другой — бонусы, списанные в счёт него, вернулись', () async {
    final uid = await guest('gleb', 250);
    final a = await check(), b = await check();
    await link.redeemBonuses(clientUid: uid, sessionId: b.id, requested: 250);
    await fs.mergeSessions(intoId: a.id, fromId: b.id, employeeName: 'Анна');
    expect(await balance(uid), 250);
  });

  test('карточку привязали к приложению — возврат старого чека снимает кешбэк и отдаёт депозит уже ему', () async {
    final uid = await guest('ira', 100), app = 'app_$_tag';
    await db.doc('$_t/clients/$app').set({'name': '', 'bonusBalance': 0, 'visits': 0, 'totalSpent': 0, 'shortDeviceId': 'IRA$_tag', 'createdAt': Timestamp.now()});
    final s = await check(), waiting = await check();
    await link.redeemBonuses(clientUid: uid, sessionId: s.id, requested: 40);
    expect(await pay(s, uid, 40), isTrue);
    await link.redeemBonuses(clientUid: uid, sessionId: waiting.id, requested: 10);
    await link.linkApp(guest: (await link.profileOnce(uid))!, app: (await link.profileOnce(app))!);
    expect(await link.releaseBonuses(waiting.id), 10, reason: 'бонусы неоплаченного чека вернулись в приложение');
    expect(await fs.refundSession(s.id), isTrue);
    expect(await balance(app), 100, reason: 'кешбэк снят, 40 бонусов вернулись');
    expect(await byOps(app), 100);
  });

  test('чужие бонусы в один чек, закрытый чек, странные числа — отказ, баланс цел', () async {
    final a = await guest('dina', 100), b = await guest('egor', 100);
    final s = await check();
    for (final v in [0.0, -50.0, double.nan, double.infinity, double.negativeInfinity]) {
      expect(await link.redeemBonuses(clientUid: a, sessionId: s.id, requested: v), 0, reason: '$v');
      if (!v.isFinite) expect(await link.adjustBonuses(clientUid: a, delta: v), 0);
    }
    expect(await link.redeemBonuses(clientUid: a, sessionId: s.id, requested: 60), 60);
    await expectLater(link.redeemBonuses(clientUid: b, sessionId: s.id, requested: 60), throwsStateError);
    expect(await pay(s, a, 60), isTrue);
    await expectLater(link.redeemBonuses(clientUid: b, sessionId: s.id, requested: 60), throwsStateError);
    expect([await balance(b), await byOps(b)], [100, 100]);
  });

  test('гость уже за другим счётом — начисление за прежний его не «отсаживает»', () async {
    final uid = await guest('zoya', 0);
    final s = await check(), other = await check();
    await db.doc('$_t/clients/$uid').update({'activeSessionId': other.id, 'activeTableId': other.tableId});
    await pay(s, uid, 0);
    // Закрытие чека отвязывает только гостей этого чека.
    expect((await doc('clients/$uid'))['activeSessionId'], other.id);
  });

  test('случайные цепочки: баланс = история, не минус, ничего не задвоено', () async {
    final rnd = Random(seed);
    final uids = [await guest('g1', 800), await guest('g2', 150)];
    final open = <(SessionModel, String)>[];
    final paid = <String>[], refunded = <String>[];
    Future<void> act() async {
      final t = rnd.nextDouble();
      final uid = uids[rnd.nextInt(2)];
      if (t < 0.22 || open.isEmpty) {
        final s = await check(1 + rnd.nextInt(3));
        open.add((s, uid));
        return;
      }
      if (t < 0.42) {
        final (s, u) = open[rnd.nextInt(open.length)];
        try {
          await link.redeemBonuses(clientUid: u, sessionId: s.id, requested: (rnd.nextInt(700) + 1).toDouble());
        } on StateError {
          // Рядом в тот же миг этот чек оплатили — списывать уже некуда.
        }
        return;
      }
      if (t < 0.52) {
        final (s, _) = open[rnd.nextInt(open.length)];
        await link.releaseBonuses(s.id);
        return;
      }
      if (t < 0.75) {
        final (s, u) = open.removeAt(rnd.nextInt(open.length));
        final now = SessionModel.fromDoc(await db.doc('$_t/sessions/${s.id}').get());
        await pay(s, u, now.bonusHold?.amount ?? 0);
        paid.add(s.id);
        return;
      }
      if (t < 0.85 && paid.isNotEmpty && NetStatus.online.value) {
        final id = paid.removeAt(rnd.nextInt(paid.length));
        await sent();
        await Future.wait([fs.refundSession(id), fs.refundSession(id)]);
        refunded.add(id);
        return;
      }
      if (t < 0.92 && refunded.isNotEmpty && NetStatus.online.value) {
        final id = refunded.removeAt(rnd.nextInt(refunded.length));
        await fs.undoRefundSession(id);
        paid.add(id);
        return;
      }
      await link.adjustBonuses(clientUid: uid, delta: (rnd.nextInt(400) - 200).toDouble());
    }

    for (var i = 0; i < steps; i++) {
      final t = rnd.nextDouble();
      if (t < 0.1 && NetStatus.online.value) await post('/__dropReply', {'count': 1});
      if (t > 0.88 && NetStatus.online.value) {
        await sent();
        await net(false);
      } else if (!NetStatus.online.value && t < 0.5) {
        await net(true);
      }
      await Future.wait([act(), if (rnd.nextDouble() < 0.3) act()]);
    }
    await net(true);
    await sent();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await sent();
    for (final uid in uids) {
      final b = await balance(uid);
      expect(b, greaterThanOrEqualTo(0));
      expect(b, closeTo(await byOps(uid), 0.001), reason: '$uid, seed $seed');
    }
  });
}
