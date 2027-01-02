// ignore_for_file: invalid_use_of_visible_for_testing_member
// Оплата прошла, а онлайн-касса отклонила чек: счёт закрыт, чек остаётся на
// виду, «Пробить снова» пробивает его и снимает отметку в счёте.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/fiscal_failed_flow_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/fiscal_failed.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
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

/// Онлайн-касса, которая сначала отклоняет чек.
class _Kassa extends NoKassaService {
  bool ok = false;
  final ids = <String>[];
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    ids.add(receipt.receiptId);
    return ok ? const FiscalReceiptResult.success() : const FiscalReceiptResult.failure('смена истекла');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  final emp = Employee(id: 'ff-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('ffail'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('ff-hk').set({'name': 'Кальяны', 'kind': 'hookah', 'order': 1});
    await AppScope.col('menuCategories').doc('ff-bar').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'ff-1', categoryId: 'ff-hk', name: 'Кальян классический', price: 1100),
      MenuItem(id: 'ff-2', categoryId: 'ff-bar', name: 'Чай', price: 230),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    final table = TableModel(id: 'ff-t', name: 'Стол 1', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
    for (final m in items) {
      await fs.addOrderItem(id, m);
    }
    session = await fs
        .sessionStream(id)
        .where((s) => s != null && s.orderItems.length >= 2)
        .map((s) => s!)
        .first
        .timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());
  tearDown(() => kassaService = NoKassaService());

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(420, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        theme: AppTheme.current, home: PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name)));
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('касса отклонила чек — не теряется и пробивается снова', (t) async {
    final kassa = _Kassa();
    kassaService = kassa;
    await open(t);
    Future<void> wait(bool Function() ok, String what) async {
      for (var i = 0; i < 200 && !ok(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue, reason: what);
    }

    final pay = find.byKey(const ValueKey('pay-button'));
    await t.ensureVisible(pay);
    await t.tap(pay);
    await wait(() => find.text('Без смены').evaluate().isNotEmpty || kassa.ids.isNotEmpty, 'вопрос о смене');
    if (find.text('Без смены').evaluate().isNotEmpty) await t.tap(find.text('Без смены'));
    // Отказ виден ещё до денег; приняли оплату — чек пробуем снова.
    await wait(() => find.text('Кассовый чек не пробит').evaluate().isNotEmpty, 'чек до оплаты');
    await t.tap(find.text('Принять оплату'));
    await wait(() => find.text('Фискальный чек не пробит').evaluate().isNotEmpty, 'предупреждение');
    expect(find.textContaining('красной строке'), findsOneWidget);
    expect(kassa.ids, ['${session.id}-b1', session.id]);
    final f = FiscalFailed.list.value.single;
    expect([f.sessionId, f.table, f.sum, f.error], [session.id, 'Стол 1', 1330.0, 'смена истекла']);
    await t.tap(find.text('Понятно'));
    await t.pump(const Duration(seconds: 1));
    await closeScreen(t);

    // Очередь записей началась под часами теста — ждём, прокручивая их.
    Future<T> done<T>(Future<T> f) async {
      T? out;
      var ready = false;
      f.then((v) {
        out = v;
        ready = true;
      });
      await wait(() => ready, 'запись');
      return out as T;
    }

    final doc = AppScope.col('sessions').doc(session.id);
    Future<Map<String, dynamic>> bill() async => (await done(doc.get())).data()!;
    await done(FiscalFailed.start());
    expect(FiscalFailed.list.value, hasLength(1), reason: 'ответ кассы был — второго напоминания нет');
    var d = await bill();
    expect([d['status'], d['fiscalReceiptPrinted']], ['closed', false]);
    kassa.ok = true;
    await done(FiscalFailed.retry(FiscalFailed.list.value.single));
    d = await bill();
    expect([d['fiscalReceiptPrinted'], d['fiscalError'], (d['fiscalReceipt'] as Map)['receiptId']],
        [true, null, '${session.id}-r1']);
    expect(FiscalFailed.list.value, isEmpty);
    await t.pump(const Duration(seconds: 70)); // пределы ожидания записи
  });
}
