// Возврат отдельных блюд из закрытого чека — на сервере данных и на экране.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/part_refund_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/cash_op.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/screens/employee/receipts_history_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/service_charge.dart';

import 'support/close_screen.dart';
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
double r2(double v) => (v * 100).roundToDouble() / 100;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();
  var n = 0;
  final run = DateTime.now().millisecondsSinceEpoch % 1000000;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('part'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    await AppScope.col('tables').snapshots().first;
  });
  tearDownAll(() => engine.dispose());

  const live = GetOptions(source: Source.server);
  Future<SessionModel> check(String id) async => SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(live));
  OrderItem dish(String id, double price, int qty, {String name = ''}) =>
      OrderItem(menuItemId: id, name: name.isEmpty ? 'Блюдо $id' : name, price: price, qty: qty);

  /// Закрытый чек с гостем, визитом и кассовым чеком.
  Future<SessionModel> sold(List<OrderItem> items,
      {double discount = 0, double cash = 0, double card = 0, double comp = 0, double deposit = 0, double debt = 0,
      String uid = '', double bonus = 0, double earned = 0, bool fiscal = false, String table = 'Стол части'}) async {
    final id = 'part-$run-${++n}';
    final now = DateTime.now();
    final s = SessionModel(id: id, tableId: 'pt', tableName: table, employeeName: 'Анна', status: 'closed', discountPercent: discount,
        startTime: now.subtract(const Duration(hours: 1)), plannedEnd: now, closedAt: now, orderItems: items, guests: 2,
        paymentCash: cash, paymentCard: card, paymentComp: comp, paymentDeposit: deposit, paymentDebt: debt, fiscalReceiptPrinted: fiscal);
    await AppScope.col('sessions').doc(id).set({
      ...s.toMap(), 'stockDone': true, if (uid.isNotEmpty) 'loyaltyClientUid': uid, if (bonus > 0) 'bonusSpent': bonus,
      if (fiscal) 'fiscalReceipt': FiscalReceipt(receiptId: id, items: [
        for (final i in items) FiscalReceiptItem(name: i.name, price: i.price * (100 - discount) / 100, quantity: i.qty.toDouble(), src: i.lineId),
      ], payments: [if (cash > 0) FiscalPayment('cash', cash), if (card > 0) FiscalPayment('card', card)]).toJson(),
    });
    if (uid.isNotEmpty) {
      await AppScope.loyaltyCol('clients').doc(uid).collection('visits').doc(id).set({
        'date': Timestamp.fromDate(now), 'tableName': table, 'total': s.totalWithDiscount, 'paid': cash + card,
        'bonusEarned': earned, 'bonusSpent': bonus, 'items': const [],
      });
    }
    await engine.waitForPendingWrites();
    return check(id);
  }

  Future<Map<String, dynamic>> guest(String uid) async => (await AppScope.loyaltyCol('clients').doc(uid).get(live)).data()!;
  Future<List<CashOp>> ops(String id) async => [
        for (final d in (await AppScope.col('cashOps').where('sessionId', isEqualTo: id).get(live)).docs) CashOp.fromDoc(d),
      ];

  test('вернули одно блюдо: чек делится, деньги, бонусы, депозит и касса сходятся', () async {
    final uid = 'pg-$run';
    await AppScope.loyaltyCol('clients').doc(uid).set({'name': 'Гость', 'bonusBalance': 40, 'totalSpent': 5000, 'visits': 7, 'depositBalance': 0, 'debtBalance': 300});
    // 2 × 500 + 300 − 10 % = 1170: 100 бонусами, 270 с депозита, 500 наличными, 300 в долг.
    final a = await sold([dish('steak', 500, 2), dish('soup', 300, 1)],
        discount: 10, cash: 500, comp: 100, deposit: 270, debt: 300, uid: uid, bonus: 100, earned: 54, fiscal: false);
    final b = await fs.refundPart(a, {0: 1}, employeeName: 'Анна', employeeId: 'e');
    final left = await check(a.id);
    expect(left.orderItems.map((i) => '${i.menuItemId}×${i.qty}'), ['steak×1', 'soup×1']);
    expect(b.orderItems.single.qty, 1);
    expect(b.refundOf, a.id);
    expect(b.refunded && b.status == 'closed' && b.closedAt == a.closedAt && b.guests == 0, isTrue);
    expect(r2(left.totalWithDiscount + b.totalWithDiscount), a.totalWithDiscount);
    expect(b.totalWithDiscount, 450);
    for (final f in [(SessionModel s) => s.paymentCash, (SessionModel s) => s.paymentComp, (SessionModel s) => s.paymentDeposit, (SessionModel s) => s.paymentDebt]) {
      expect(r2(f(left) + f(b)), f(a));
    }
    expect(r2(left.paymentTotal), left.totalWithDiscount);
    expect(r2(b.paymentTotal), b.totalWithDiscount);
    // Долг уменьшился, визит остался, кешбэк — по доле, бонусы вернулись.
    final g = await guest(uid);
    expect(g['debtBalance'], 300 - b.paymentDebt);
    expect(g['depositBalance'], b.paymentDeposit);
    expect(g['visits'], 7);
    final v = (await AppScope.loyaltyCol('clients').doc(uid).collection('visits').doc(a.id).get(live)).data()!;
    final bv = (await AppScope.loyaltyCol('clients').doc(uid).collection('visits').doc(b.id).get(live)).data()!;
    expect(bv['refunded'], isTrue);
    expect((v['bonusEarned'] as num) + (bv['bonusEarned'] as num), 54);
    expect(g['bonusBalance'], 40 - (bv['bonusEarned'] as num) + (bv['bonusSpent'] as num));
    expect((await ops(b.id)).fold(0.0, (x, o) => x + o.amount), b.paymentCash);
    // Касса: продали столько же, вернули — расходом.
    final before = CashDrawerSummary.from(opening: 0, sessions: [a], ops: const []);
    final after = CashDrawerSummary.from(opening: 0, sessions: [left, b], ops: await ops(b.id));
    expect(r2(before.expected - after.expected), b.paymentCash);

    // Потом вернули остальное: гость — как будто этого чека не было.
    expect(await fs.refundSession(a.id, employeeName: 'Анна'), isTrue);
    final end = await guest(uid);
    expect([end['bonusBalance'], end['visits'], end['depositBalance'], end['debtBalance']], [40 - 54 + 100, 6, 270, 0]);
    expect(end['totalSpent'], closeTo(5000 - 1170, .01));
  });

  test('кассовый чек делится вместе со счётом; обслуживание возвращается в доле', () async {
    final service = OrderItem(menuItemId: ServiceCharge.lineId, name: 'Обслуживание 10 %', price: 100, qty: 1);
    final a = await sold([dish('pizza', 700, 1), dish('cola', 150, 2), service], card: 1100, fiscal: true);
    final b = await fs.refundPart(a, {1: 1});
    final left = await check(a.id);
    expect(r2(left.totalWithDiscount + b.totalWithDiscount), 1100);
    expect(b.totalWithDiscount, 165);
    final back = (await fs.fiscalReceiptsOf(b.id)).map(FiscalReceipt.fromJson).toList();
    final keep = (await fs.fiscalReceiptsOf(a.id)).map(FiscalReceipt.fromJson).toList();
    expect(back.single.items.fold(0.0, (x, i) => x + i.sum), closeTo(165, .001));
    expect(keep.single.items.fold(0.0, (x, i) => x + i.sum), closeTo(935, .001));
    expect(back.single.parentId, a.id);
    expect(back.single.asRefund().refund, isTrue);
  });

  test('две кассы возвращают одно и то же разом — деньги отдают один раз; старый экран — понятный отказ', () async {
    final a = await sold([dish('tea', 200, 3)], cash: 600);
    final r = await Future.wait([
      for (var i = 0; i < 2; i++) fs.refundPart(a, {0: 2}).then<Object>((b) => b, onError: (Object e) => e),
    ]);
    expect(r.whereType<SessionModel>().length, 1, reason: '$r');
    expect('${r.whereType<StateError>().single}', contains('уже изменили'));
    final left = await check(a.id);
    expect(left.paymentCash, 200);
    expect(left.partRefunds.length, 1);
    // Последнюю штуку частью не вернуть — это весь чек.
    await expectLater(fs.refundPart(left, {0: 1}), throwsA(isA<StateError>()));
  });

  test('случайные чеки: сколько ни возвращай частями, сумма та же', () async {
    final rnd = Random(int.tryParse(Platform.environment['SEED'] ?? '') ?? 5);
    for (var k = 0; k < (int.tryParse(Platform.environment['CHECKS'] ?? '') ?? 12); k++) {
      final items = [for (var i = 0; i < 2 + rnd.nextInt(3); i++) dish('r$i', (100 + rnd.nextInt(90000)) / 100, 1 + rnd.nextInt(3))];
      final pct = const [0.0, 7.5, 10.0, 33.0][rnd.nextInt(4)];
      final total = SessionModel(id: '', tableId: '', tableName: '', employeeName: '', startTime: DateTime.now(), plannedEnd: DateTime.now(), orderItems: items, discountPercent: pct).totalWithDiscount;
      final cash = r2(total * rnd.nextInt(3) / 2);
      var a = await sold(items, discount: pct, cash: cash, card: r2(total - cash), fiscal: rnd.nextBool());
      var got = 0.0, back = 0.0;
      for (var step = 0; step < 3; step++) {
        final i = rnd.nextInt(a.orderItems.length);
        if (a.orderItems.fold(0, (x, l) => x + l.qty) < 2) break;
        final take = {i: 1 + rnd.nextInt(a.orderItems[i].qty)};
        if (take[i] == a.orderItems.fold(0, (x, l) => x + l.qty)) break;
        final b = await fs.refundPart(a, take, cashFirst: rnd.nextBool());
        got += b.totalWithDiscount;
        back += (await ops(b.id)).fold(0.0, (x, o) => x + o.amount) + b.paymentCard;
        a = await check(a.id);
        expect(r2(a.totalWithDiscount + got), total, reason: 'чек $k, шаг $step');
        expect(r2(back), closeTo(got, .011));
      }
      expect(r2(a.paymentTotal), closeTo(a.totalWithDiscount, .011));
    }
  });

  for (final scale in [1.0, 1.5]) {
    testWidgets('экран: выбрать блюдо, увидеть сумму, вернуть (шрифт ×$scale)', (t) async {
      late SessionModel a;
      final table = 'Часть $run-$scale';
      await t.runAsync(() async => a = await sold([dish('st', 1500, 1, name: 'Стейк рибай на углях'), dish('co', 250, 2, name: 'Капучино')], cash: 1000, card: 1000, table: table));
      await t.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: ReceiptsHistoryScreen(employee: Employee(id: 'e', name: 'Анна', pinCode: '', role: 'admin')),
      ));
      Future<void> wait(bool Function() ok, String what) async {
        for (var i = 0; i < 200 && !ok(); i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
          await t.pump(const Duration(milliseconds: 40));
        }
        if (!ok()) fail('не дождались: $what; ${[for (final e in find.byType(Text).evaluate()) (e.widget as Text).data].take(20)}');
      }

      final row = find.textContaining(table);
      await wait(() => row.evaluate().isNotEmpty, 'чек');
      await t.tap(row.first);
      await t.pump(const Duration(seconds: 1));
      await t.ensureVisible(find.byKey(const Key('check-part')));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byKey(const Key('check-part')));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      await t.tap(find.byKey(const Key('part-line-1')));
      await t.pump(const Duration(milliseconds: 400));
      expect((t.widget(find.byKey(const Key('part-sum'))) as Text).data, contains('250'));
      await t.ensureVisible(find.text('Наличными'));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Наличными'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(t.takeException(), isNull);
      final dir = Platform.environment['SHOTS'] ?? '';
      if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/part$scale.png'));
      await t.ensureVisible(find.byKey(const Key('part-go')));
      await t.tap(find.byKey(const Key('part-go')));
      await t.pump();
      await wait(() => find.textContaining('Возврат оформлен').evaluate().isNotEmpty, 'возврат оформлен');
      late SessionModel left;
      await t.runAsync(() async => left = await check(a.id));
      expect([left.totalWithDiscount, left.paymentCash, left.paymentCard], [1750, 750, 1000]);
      await wait(() => find.textContaining('часть блюд вернули').evaluate().isNotEmpty, 'пометка в списке');
      expect(find.textContaining('возврат части чека'), findsWidgets);
      await closeScreen(t);
    });
  }
}
