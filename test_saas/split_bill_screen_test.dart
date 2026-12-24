// Экран «Разделить счёт» — вкладка «Объединить»: телефон и крупный шрифт.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/split_bill_screen_test.dart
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
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/split_bill_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';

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
  late SessionModel here, other;
  late TableModel table;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('splitui'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    final fs = FirestoreService();
    Future<SessionModel> open(String id, String name, String tag, double price) async {
      final t = TableModel(id: id, name: name, x: 0.1, y: 0.1);
      await fs.addTable(t);
      final s = await fs.openSession(table: t, employeeName: 'Анна', guestTag: tag);
      await fs.addOrderItem(s, MenuItem(id: 'sb-$id', categoryId: '', name: 'Стейк рибай с овощами гриль', price: price), qty: 2);
      return SessionModel.fromDoc(await AppScope.col('sessions').doc(s).get());
    }

    here = await open('sb1', 'Веранда 12', '', 1450);
    other = await open('sb2', 'VIP 1', 'День рождения Марии', 890);
    table = TableModel.fromDoc(await AppScope.col('tables').doc('sb1').get());
  });
  tearDownAll(() => engine.dispose());

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  for (final scale in [1.6, 1.0]) {
    testWidgets('объединить счета, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 700));
      addTearDown(() => t.binding.setSurfaceSize(null));
      String? result;
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async => result = await Navigator.of(c).push<String>(MaterialPageRoute(
                builder: (_) => SplitBillScreen(session: here, table: table, employee: Employee(id: 'e', name: 'Анна', pinCode: '', role: 'admin')))),
            child: const Text('открыть'),
          ),
        ),
      ));
      await t.tap(find.text('открыть'));
      await t.pumpAndSettle();
      await t.tap(find.text('По позициям'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.tap(find.text('Объединить'));
      final row = find.byKey(Key('merge-${other.id}'));
      await wait(t, () => row.evaluate().isNotEmpty, 'список счетов');
      expect(find.textContaining('День рождения Марии'), findsOneWidget);
      expect(t.takeException(), isNull);
      final dir = Platform.environment['SHOTS'] ?? '';
      if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/merge_$scale.png'));
      if (scale == 1.0) {
        await t.ensureVisible(row);
        await t.tap(row);
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('merge-ok')));
        await wait(t, () => result != null, 'объединили');
        expect(result, here.id);
      }
      // Касса дочитывает свои ответы: её таймеры должны успеть закончиться.
      for (var n = 0; n < 12; n++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 40));
      }
      await closeScreen(t);
    });
  }
}
