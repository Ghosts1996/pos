// Оплата при закрытой смене заведения: касса спрашивает и открывает её сама.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/shift_for_payment_test.dart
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
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/shift_for_payment.dart';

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
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('payshift'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    // Стенд общий: смены прошлых файлов закрываем.
    for (final d in (await AppScope.col('shifts').where('status', isEqualTo: 'open').get()).docs) {
      await d.reference.update({'status': 'closed'});
    }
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

  testWidgets('оплата без открытой смены: спросить, открыть — и больше не спрашивать', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 700));
    addTearDown(() => t.binding.setSurfaceSize(null));
    addTearDown(ShiftForPayment.reset);
    final answers = <bool>[];
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: const TextScaler.linear(1.6)), child: child!),
      home: Builder(
        builder: (c) => TextButton(
          onPressed: () async => answers.add(await ShiftForPayment.ensure(c, employeeId: '', employeeName: 'Анна')),
          child: const Text('платить'),
        ),
      ),
    ));
    final ask = find.text('Смена не открыта');
    // Передумал — оплаты нет.
    await t.tap(find.text('платить'));
    await wait(t, () => ask.evaluate().isNotEmpty, 'вопрос');
    expect(t.takeException(), isNull);
    await t.pump(const Duration(seconds: 1));
    final dir = Platform.environment['SHOTS'] ?? '';
    if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/pay_shift.png'));
    await t.tapAt(const Offset(5, 5));
    await wait(t, () => answers.length == 1, 'ответ');
    expect(answers.last, isFalse);
    await t.pumpAndSettle();
    // «Без смены» — на этой кассе больше не спрашиваем.
    await t.tap(find.text('платить'));
    await wait(t, () => ask.evaluate().isNotEmpty, 'вопрос');
    await t.tap(find.byKey(const Key('pay-no-shift')));
    await wait(t, () => answers.length == 2, 'ответ');
    await t.pumpAndSettle();
    await t.tap(find.text('платить'));
    await wait(t, () => answers.length == 3, 'ответ без вопроса');
    expect(answers.sublist(1), [true, true]);
    // Открыли — смена есть, вопроса больше нет.
    ShiftForPayment.reset();
    await t.tap(find.text('платить'));
    await wait(t, () => ask.evaluate().isNotEmpty, 'вопрос');
    await t.tap(find.byKey(const Key('pay-open-shift')));
    await wait(t, () => answers.length == 4, 'смена открыта');
    await t.pumpAndSettle();
    await t.tap(find.text('платить'));
    await wait(t, () => answers.length == 5, 'ответ без вопроса');
    expect(answers.sublist(3), [true, true]);
    final open = await t.runAsync(() => AppScope.col('shifts').where('status', isEqualTo: 'open').get());
    expect(open!.docs.single.data()['openedBy'], isNotEmpty);
    await closeScreen(t);
  });
}
