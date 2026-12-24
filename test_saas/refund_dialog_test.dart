// «История чеков» → возврат: окно называет каждый способ оплаты.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/refund_dialog_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/screens/employee/receipts_history_screen.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('refundui'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    final now = DateTime.now();
    await AppScope.col('sessions').doc('rf-1').set({
      ...SessionModel(id: 'rf-1', tableId: 'rf', tableName: 'Стол возврата', employeeName: 'Анна', status: 'closed',
          startTime: now.subtract(const Duration(hours: 1)), plannedEnd: now, closedAt: now,
          orderItems: [OrderItem(menuItemId: 'm', name: 'Стейк', price: 1500, qty: 1)],
          paymentCash: 300, paymentTerminal: 1200).toMap(),
      'guestPaidTotal': 500, // пишет сервер после оплаты со стола
    });
    // Поток данных открываем здесь, с настоящими часами: открытый внутри
    // testWidgets, он оставил бы после теста свои таймеры.
    await AppScope.col('tables').snapshots().first;
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
  });
  tearDownAll(() => engine.dispose());

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  testWidgets('возврат: окно говорит, как вернуть деньги по каждому способу', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(1.3)), child: child!),
      home: ReceiptsHistoryScreen(employee: Employee(id: 'e', name: 'Анна', pinCode: '', role: 'admin')),
    ));
    final row = find.textContaining('Стол возврата');
    await wait(t, () => row.evaluate().isNotEmpty, 'чек в истории');
    await t.tap(row.first);
    await t.pump(const Duration(seconds: 1));
    final refund = find.textContaining('озврат');
    await t.ensureVisible(refund.last);
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(refund.last);
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(find.text('Возврат чека'), findsOneWidget);
    expect(find.textContaining('на терминале'), findsOneWidget);
    expect(find.textContaining('в кабинете банка'), findsOneWidget);
    expect(t.takeException(), isNull);
    final dir = Platform.environment['SHOTS'] ?? '';
    if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/refund.png'));
    await closeScreen(t);
  });
}
