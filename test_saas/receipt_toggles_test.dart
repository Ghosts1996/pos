// ignore_for_file: invalid_use_of_visible_for_testing_member
// Тумблеры чека на экране оплаты (SaaS): бумажный чек — как кассир оставил,
// так и открылось после перезапуска кассы; кассовый — включён, пока касса
// подключена, выключают его на один счёт.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/receipt_toggles_test.dart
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
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/receipt_toggles.dart';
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

/// Подключённая онлайн-касса: здесь важно только, что она есть.
class _Kassa extends NoKassaService {
  @override
  bool get isAvailable => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  final emp = Employee(id: 'rt-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('rtog'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('rt-hk').set({'name': 'Кальяны', 'kind': 'hookah', 'order': 1});
    await AppScope.col('menuCategories').doc('rt-bar').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'rt-1', categoryId: 'rt-hk', name: 'Кальян классический', price: 1100),
      MenuItem(id: 'rt-2', categoryId: 'rt-bar', name: 'Чай', price: 230),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    final table = TableModel(id: 'rt-t', name: 'Стол 1', x: 0.4, y: 0.4);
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

  const paper = 'Распечатать чек', split = 'Кальяны — отдельным чеком', fiscal = 'Распечатать фискальный чек';

  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await closeScreen(t);
  }

  /// Касса запущена заново: всё, что она помнит, — в памяти устройства.
  Future<void> restart(WidgetTester t) async {
    await close(t);
    await ReceiptToggles.load();
    await t.binding.setSurfaceSize(const Size(420, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        theme: AppTheme.current, home: PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name)));
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Finder row(String label) => find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first;
  bool on(WidgetTester t, String label) =>
      t.widget<Switch>(find.descendant(of: row(label), matching: find.byType(Switch))).value;
  Future<void> tap(WidgetTester t, String label) async {
    await t.ensureVisible(find.text(label));
    await t.tap(find.text(label));
    await t.pump(const Duration(milliseconds: 300));
  }

  testWidgets('положение тумблеров бумажного чека переживает перезапуск', (t) async {
    await restart(t);
    expect(on(t, paper), isFalse, reason: 'первый запуск — как раньше');
    expect(find.text(fiscal), findsNothing);
    expect(find.byKey(const ValueKey('no-kassa')), findsOneWidget, reason: 'касса не подключена — так и сказано');
    await tap(t, paper);
    expect(on(t, split), isTrue);
    await tap(t, split);

    await restart(t);
    expect([on(t, paper), on(t, split)], [true, false]);
    await tap(t, paper);

    await restart(t);
    expect(on(t, paper), isFalse);
    expect(find.text(split), findsNothing);
    await tap(t, paper);
    expect(on(t, split), isFalse, reason: 'и этот выбор на месте');
    await close(t);
  });

  testWidgets('кассовый чек выключают на один счёт — следующий снова пробьётся', (t) async {
    kassaService = _Kassa();
    await restart(t);
    expect(on(t, fiscal), isTrue);
    expect(find.textContaining('без кассового чека'), findsNothing);
    await tap(t, fiscal);
    expect(on(t, fiscal), isFalse);
    expect(find.textContaining('без кассового чека'), findsOneWidget, reason: 'кнопка оплаты предупреждает');
    expect(find.text('Выключен только для этого счёта'), findsOneWidget);

    await restart(t);
    expect(on(t, fiscal), isTrue, reason: 'выбор не запоминается');

    // «Без оплаты» кассового чека не бывает — и тумблера тоже.
    await tap(t, 'Закрыть без оплаты');
    expect(find.text(fiscal), findsNothing);
    expect(find.textContaining('без кассового чека'), findsNothing);
    await close(t);
  });
}
