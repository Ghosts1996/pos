// ignore_for_file: invalid_use_of_visible_for_testing_member
// Предоплата отменённой брони: деньги, запись в кассу и чек возврата — один
// раз. «Честный знак» в оплате: код бутылки, которую добавили пальцем.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/prepay_marks_flow_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/reservation_service.dart';
import 'package:hookah_pos/services/scanner_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/widgets/mark_scan_card.dart';
import 'package:hookah_pos/widgets/prepay_back.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// Что и в каком порядке случилось: касса и терминал вместе.
final _log = <String>[];

class _Kassa extends NoKassaService {
  final printed = <String, FiscalReceipt>{};
  String refuse = '';

  /// Чек пробит, а ответ потерялся.
  bool deaf = false;
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (refuse.isNotEmpty) return FiscalReceiptResult.failure(refuse);
    if (!printed.containsKey(receipt.receiptId)) {
      printed[receipt.receiptId] = receipt;
      final tail = RegExp(r'(-b\d+)?(-refund|-pay)?$').stringMatch(receipt.receiptId);
      _log.add('чек $tail');
    }
    return deaf ? const FiscalReceiptResult.unreachable('тишина') : const FiscalReceiptResult.success();
  }

  /// Деньги по чекам: возвраты с минусом; «credit» — сколько ещё должен гость.
  Map<String, double> get money {
    final m = <String, double>{};
    for (final r in printed.values) {
      for (final p in r.payments) {
        m[p.type] = (m[p.type] ?? 0) + (r.refund ? -p.amount : p.amount);
      }
      if (r.creditPayment) m['credit'] = (m['credit'] ?? 0) - r.total;
    }
    return m..removeWhere((_, v) => v.abs() < 0.005);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late FirestoreService fs;
  final emp = Employee(id: 'pm-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);
  final tag = DateTime.now().millisecondsSinceEpoch % 1000000;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('prepm'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    fs = FirestoreService();
  });
  tearDownAll(() => engine.dispose());
  tearDown(() {
    kassaService = NoKassaService();
    czHoreca = true;
  });

  Future<void> settle(WidgetTester t, [int k = 12]) async {
    for (var i = 0; i < k; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester t, Widget child) async {
    _log.clear();
    await t.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(key: UniqueKey(), theme: AppTheme.current, home: Scaffold(body: child)));
    await settle(t);
  }

  Future<Map<String, dynamic>> raw(WidgetTester t, String path) async =>
      (await t.runAsync(() async => (await AppScope.col(path.split('/').first).doc(path.split('/').last).get(const GetOptions(source: Source.server))).data()!))!;

  testWidgets('отменили банкет: наличные из кассы, чек возврата аванса — один раз', (t) async {
    final k = _Kassa();
    kassaService = k;
    final id = 'pm-bq$tag';
    final r = (await t.runAsync(() async {
      await AppScope.col('meta').doc('shiftState').set({'openShiftId': 'pm-sh$tag'});
      await AppScope.col('reservations').doc(id).set({
        'guestsCount': 10, 'tableId': 't', 'tableName': 'Зал', 'status': 'cancelled', 'kind': 'banquet', 'banquetPrepay': 5000,
        'startTime': Timestamp.fromDate(DateTime.now().add(const Duration(days: 2))), 'durationMinutes': 240,
        'prepaidTotal': 3000, 'depositKassa': 3000,
        'deposits': [{'amount': 3000, 'method': 'cash', 'at': Timestamp.now()}],
        'fiscalAuto': {'advance': {'amount': 3000, 'ok': true}},
        'createdAt': Timestamp.now(),
      });
      return ReservationModel.fromDoc(await AppScope.col('reservations').doc(id).get());
    }))!;
    expect([r.prepayWaits, r.depositCash, r.advanceFiscalized], [true, 3000, 3000]);
    await show(t, Builder(builder: (ctx) => TextButton(onPressed: () => PrepayBack.run(ctx, r, employee: emp), child: const Text('Решить'))));
    Future<void> press() async {
      await t.tap(find.text('Решить'));
      await settle(t, 8);
      expect(find.textContaining('Наличными'), findsOneWidget);
      await t.tap(find.byKey(const Key('prepay-return')));
      await settle(t, 50);
    }

    await press();
    final d = await raw(t, 'reservations/$id');
    expect([d['prepayBack']['kind'], d['prepayBack']['amount'], d['fiscalNeed']], ['returned', 3000, false]);
    expect(k.printed.values.single.refund, isTrue);
    expect(k.money, {'cash': -3000});
    Future<List<Map<String, dynamic>>> ops() async => (await t.runAsync(() async => [
          for (final o in (await AppScope.col('cashOps').where('shiftId', isEqualTo: 'pm-sh$tag').get(const GetOptions(source: Source.server))).docs) o.data()
        ]))!;
    expect([for (final o in await ops()) (o['type'], o['amount'])], [('payout', 3000)]);

    // Та же бронь на второй кассе ещё «ждёт» — второй раз деньги не уйдут.
    await t.pump(const Duration(seconds: 7)); // прошлое сообщение ушло
    await settle(t);
    await press();
    expect(find.textContaining('уже решили на другой кассе'), findsOneWidget);
    expect([(await ops()).length, k.printed.length], [1, 1]);
    final left = (await t.runAsync(() => ReservationService().prepayWaiting().first.timeout(const Duration(seconds: 10))))!;
    expect(left.where((x) => x.id == id), isEmpty, reason: 'из списка ушла');
    await closeScreen(t);
  });

  /// Сканер: код приходит на экран, как с настоящего «пистолета».
  Future<void> scan(WidgetTester t, String code) async {
    t.widget<HidScannerListener>(find.byType(HidScannerListener).last).onCode(code);
    await settle(t, 25);
  }

  String ean(int n) {
    final b = '46${'$tag'.padLeft(7, '0')}${'$n'.padLeft(3, '0')}';
    var s = 0;
    for (var i = 0; i < 12; i++) {
      s += int.parse(b[i]) * (i.isOdd ? 3 : 1);
    }
    return '$b${(10 - s % 10) % 10}';
  }

  Future<SessionModel> order(WidgetTester t, String name, int qty, {String gtin = ''}) async => (await t.runAsync(() async {
        final stock = AppScope.col('inventoryItems').doc();
        await stock.set({'name': name, 'unit': 'pcs', 'quantity': 20, 'isMarked': true, 'active': true, if (gtin.isNotEmpty) 'gtin': gtin});
        final dish = AppScope.col('menuItems').doc();
        final m = MenuItem(id: dish.id, categoryId: 'c', name: name, price: 150, inventoryItemId: stock.id, weight: 1, weightUnit: InventoryUnit.pcs);
        await dish.set(m.toMap());
        final table = TableModel(id: 'pm-${stock.id}', name: 'Стол', x: 0.4, y: 0.4);
        await fs.addTable(table);
        final id = await fs.openSession(table: table, employeeName: emp.name, guests: 1);
        for (var i = 0; i < qty; i++) {
          await fs.addOrderItem(id, m);
        }
        return fs.sessionStream(id).where((s) => s != null && qty == s.orderItems.fold<int>(0, (a, i) => a + i.qty)).map((s) => s!).first.timeout(const Duration(seconds: 15));
      }))!;

  testWidgets('общепит: код нужен один раз на товар, хватает штрихкода', (t) async {
    final s = await order(t, 'Вода тихая', 3);
    await show(t, MarkScanCard(session: s));
    expect(find.byKey(const ValueKey('mark-scan')), findsOneWidget);
    await scan(t, ean(1));
    await t.tap(find.descendant(of: find.byType(SimpleDialog), matching: find.text('Вода тихая')));
    await settle(t, 40);
    expect(find.byKey(const ValueKey('mark-scan')), findsNothing, reason: 'три бутылки, код товара один');
    final g = (await t.runAsync(() => fs.gtinsOf(s)))!;
    expect(g.values.single, endsWith(ean(1)));
    await closeScreen(t);
    // Следующий заказ той же воды — уже без вопросов.
    final again = await order(t, 'Вода новая', 2, gtin: ean(2));
    await show(t, MarkScanCard(session: again));
    expect(find.byKey(const ValueKey('mark-scan')), findsNothing);
    await closeScreen(t);
  });

  testWidgets('магазин: каждая бутылка своим кодом, одну и ту же — один раз', (t) async {
    czHoreca = false;
    final s = await order(t, 'Сок яблочный', 2, gtin: ean(3));
    await show(t, MarkScanCard(session: s));
    expect(find.textContaining('Сок яблочный × 2'), findsOneWidget);
    await scan(t, ean(3));
    expect(find.textContaining('квадратный код'), findsOneWidget);
    String mark(String serial) => '010${ean(3)}21$serial';
    await scan(t, mark('a' * 13));
    await settle(t, 20);
    expect(find.textContaining('Сок яблочный × 1'), findsWidgets);
    await scan(t, mark('a' * 13));
    expect(find.byKey(const ValueKey('mark-scan')), findsOneWidget, reason: 'та же бутылка не считается второй');
    await scan(t, mark('b' * 13));
    await settle(t, 20);
    expect(find.byKey(const ValueKey('mark-scan')), findsNothing);
    await closeScreen(t);
  });
}
