// «Журналы и чек-листы» на сервере данных: отметки, пределы, настройка.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/journals_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/close_screen.dart';
import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/screens/employee/journals_screen.dart';
import 'package:hookah_pos/services/journal_service.dart';
import 'package:hookah_pos/models/journal_day.dart';
import 'package:hookah_pos/models/menu_models.dart';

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
  late String key;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('journal'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    // Стенд общий: сегодняшний лист начинаем с чистого.
    key = JournalDay.keyOf(JournalService.now());
    await AppScope.col('journalDays').doc(key).set({'day': key});
    await AppScope.col('settings').doc('journals').set(const JournalSetup(units: [
      JournalUnit(id: 'cold1', name: 'Холодильник кухни у раздачи', min: 2, max: 6),
      JournalUnit(id: 'cold2', name: 'Морозильник', max: -18),
      JournalUnit(id: 'st', name: 'Сухой склад', kind: JournalUnitKind.store, max: 25),
      JournalUnit(id: 'fry', name: 'Фритюрница', kind: JournalUnitKind.fryer),
    ], open: [JournalTask('o1', 'Проверить сроки годности в холодильниках')], close: [JournalTask('c1', 'Выключить плиты, гриль и фритюр')]).toMap());
    for (final (id, name) in [('jr-a', 'Анна Иванова'), ('jr-b', 'Борис Кузнецов')]) {
      await AppScope.col('employees').doc(id).set({'name': name, 'role': 'employee', 'position': 'waiter'});
    }
    // Смену пишем мимо правил: их создаёт «Начать смену», а она здесь ни при чём.
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': 'tenants/tenantA/staffShifts/jr-s',
      'data': {'employeeId': 'jr-a', 'employeeName': 'Анна Иванова', 'status': 'open'},
      'times': {'startedAt': DateTime.now().millisecondsSinceEpoch},
    }));
    await AppScope.col('menuItems').doc('jr-m').set(MenuItem(id: 'jr-m', categoryId: '', name: 'Солянка мясная', price: 420).toMap());
    // Поток данных открываем здесь, с настоящими часами: открытый внутри
    // testWidgets, он оставил бы после теста свои таймеры.
    await AppScope.col('tables').snapshots().first;
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
  });
  tearDownAll(() async {
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({'path': 'tenants/tenantA/staffShifts/jr-s', 'delete': true}));
    engine.dispose();
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  Future<Map<String, dynamic>> day(WidgetTester t) async =>
      (await t.runAsync(() => AppScope.col('journalDays').doc(key).get()))!.data()!;

  for (final (scale, dark) in [(1.0, false), (1.6, true)]) {
    testWidgets('журналы смены: отметки в одно нажатие, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: JournalsScreen(employee: Employee(id: 'jr-a', name: 'Анна Иванова', pinCode: '', role: 'admin')),
      ));
      await wait(t, () => find.byKey(const Key('task-open-o1')).evaluate().isNotEmpty, 'журнал');
      final dir = Platform.environment['SHOTS'] ?? '';
      Future<void> shot(String n) async {
        if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/journal_${n}_$scale.png'));
      }

      final scroll = find.byType(Scrollable).first;
      Future<void> show(Finder f) async {
        await t.scrollUntilVisible(f, 150, scrollable: scroll);
        await Scrollable.ensureVisible(t.element(f), alignment: .4);
        await t.pump(const Duration(milliseconds: 300));
      }

      if (scale == 1.0) {
        final row = find.byKey(const Key('task-open-o1')), before = t.getSize(row).height;
        await t.tap(row);
        await wait(t, () => find.textContaining('Отмечено 1 из').evaluate().isNotEmpty, 'счёт отметок');
        expect(t.getSize(row).height, closeTo(before, 1), reason: 'список не съезжает: следующий быстрый тап попадает в свою строку');
        // Смены и сотрудники приходят своей подпиской — чуть позже журнала.
        for (var n = 0; n < 30; n++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
          await t.pump(const Duration(milliseconds: 40));
        }
        await show(find.byKey(const Key('health-jr-a-true')));
        expect(find.text('Борис Кузнецов'), findsNothing, reason: 'не на смене');
        await t.tap(find.byKey(const Key('health-jr-a-true')));
        await show(find.byKey(const Key('journal-everyone')));
        await t.tap(find.byKey(const Key('journal-everyone')));
        await t.pump(const Duration(milliseconds: 300));
        await show(find.byKey(const Key('health-jr-b-false')));
        await t.tap(find.byKey(const Key('health-jr-b-false')));
        await show(find.byKey(const Key('unit-cold2')));
        await t.tap(find.byKey(const Key('unit-cold2')));
        await t.pumpAndSettle();
        expect(find.text('−'), findsOneWidget, reason: 'у морозильника минус уже стоит');
        await t.enterText(find.byKey(const Key('measure-temp')), '12');
        await t.tap(find.byKey(const Key('measure-ok')));
        await t.pumpAndSettle();
        expect(find.textContaining('Проверьте продукты'), findsOneWidget, reason: 'теплее нормы');
        await show(find.byKey(const Key('unit-st')));
        await t.tap(find.byKey(const Key('unit-st')));
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const Key('measure-temp')), '19,5');
        await t.tap(find.byKey(const Key('measure-ok')));
        await t.pump();
        expect(find.text('От 0 до 100'), findsOneWidget);
        await t.enterText(find.byKey(const Key('measure-humidity')), '60');
        await t.tap(find.byKey(const Key('measure-ok')));
        await t.pumpAndSettle();
        await show(find.byKey(const Key('fryer-fry-changed')));
        await t.tap(find.byKey(const Key('fryer-fry-changed')));
        await show(find.byKey(const Key('journal-dish')));
        await t.tap(find.byKey(const Key('journal-dish')));
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const Key('dish-name')), 'солян');
        await wait(t, () => find.widgetWithText(ActionChip, 'Солянка мясная').evaluate().isNotEmpty, 'подсказка из меню');
        await shot('dish');
        await t.tap(find.widgetWithText(ActionChip, 'Солянка мясная'));
        await t.tap(find.byKey(const Key('dish-good')));
        await wait(t, () => find.text('Можно подавать').evaluate().isNotEmpty, 'проба в списке');
        await wait(t, () => engine.pending.isEmpty, 'записи ушли на сервер');
        final d = await day(t);
        expect([d['health']['jr-a']['ok'], d['health']['jr-b']['ok'], d['health']['jr-a']['by']], [true, false, 'jr-a']);
        expect([d['temps']['cold2']['t'], d['temps']['st']['t'], d['temps']['st']['h']], [-12, 19.5, 60]);
        expect([d['fryer']['fry']['s'], (d['dishes'] as Map).length], ['changed', 1]);
        expect('$d', isNot(contains('Анна')), reason: 'имён в журнале нет — только номера');
      }
      await t.drag(scroll, const Offset(0, 5000));
      await t.pump(const Duration(milliseconds: 600));
      await shot('1');
      await t.drag(scroll, const Offset(0, -620));
      await t.pump(const Duration(milliseconds: 600));
      await shot('2');
      await t.drag(scroll, const Offset(0, -5000));
      await t.pump(const Duration(milliseconds: 600));
      expect(t.takeException(), isNull);
      await t.drag(scroll, const Offset(0, 9000));
      await t.pump(const Duration(milliseconds: 600));
      await t.tap(find.byKey(const Key('journal-setup')));
      await t.pumpAndSettle();
      await shot('setup');
      await t.tap(find.byKey(const Key('setup-unit-cold2')));
      await t.pumpAndSettle();
      await shot('unit');
      expect(t.takeException(), isNull);
      await t.enterText(find.byKey(const Key('unit-min')), '5');
      await t.tap(find.byKey(const Key('unit-ok')));
      await t.pump();
      expect(find.textContaining('Наоборот'), findsOneWidget);
      await t.enterText(find.byKey(const Key('unit-min')), '-24');
      await t.tap(find.byKey(const Key('unit-ok')));
      await t.pumpAndSettle();
      expect(find.textContaining('от −24 до −18'), findsOneWidget);
      expect(t.takeException(), isNull);
      await closeScreen(t);
    });
  }
}
