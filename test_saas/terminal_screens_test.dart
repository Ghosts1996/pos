// Касса на кассовых терминалах (Эвотор 5 и 7.2, Sunmi V2/T2, АТОЛ Сигма,
// MSPOS, aQsi): главные экраны на их размерах и с крупным шрифтом — без
// «переполнений» (обрезанный текст, кнопки за краем). На настоящем сервере
// данных, с настоящим шрифтом Onest.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/terminal_screens_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/menu_item_editor.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/screens/employee/kitchen_screen.dart';
import 'package:hookah_pos/screens/login_screen.dart';
import 'package:hookah_pos/screens/employee/menu_selection_screen.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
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

/// Экраны терминалов в логических точках (dp) и плотность.
const _terminals = <(String, Size, double)>[
  ('Эвотор 5 / Sunmi V2', Size(360, 640), 2),
  ('Эвотор 7.2 (tvdpi)', Size(450, 768), 4 / 3),
  ('Эвотор 7.2 (mdpi)', Size(600, 1024), 1),
  ('АТОЛ Сигма 7 альбом', Size(1024, 600), 1),
  ('Sunmi T2 15,6″', Size(1366, 768), 1),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  late TableModel table;
  final emp = Employee(id: 'term-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('term'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('term-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('term-bar').set({'name': 'Напитки', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'term-1', categoryId: 'term-hot', name: 'Стейк рибай из мраморной говядины с овощами гриль', price: 2890),
      MenuItem(id: 'term-2', categoryId: 'term-hot', name: 'Борщ', price: 390),
      MenuItem(id: 'term-3', categoryId: 'term-bar', name: 'Капучино 300 мл', price: 240),
      MenuItem(id: 'term-4', categoryId: 'term-bar', name: 'Лимонад домашний облепиха-маракуйя 1 л', price: 690),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    table = TableModel(id: 'term-t', name: 'Веранда 12', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 4);
    for (final m in items) {
      await fs.addOrderItem(id, m, qty: 2);
    }
    session = await fs.sessionStream(id).where((s) => s != null && s.orderItems.length >= 4).map((s) => s!).first.timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());

  final screens = <String, Widget Function()>{
    'вход по PIN': () => const LoginScreen(),
    'зал': () => FloorPlanScreen(employee: emp),
    'кухня': () => KitchenScreen(employee: emp),
    'счёт стола': () => TableDetailScreen(table: table, employee: emp, sessionId: session.id),
    'меню': () => MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name),
    'карточка блюда': () => MenuItemEditorScreen(
          item: MenuItem(
              id: 'term-5x', categoryId: 'term-bar', name: 'Лимонад домашний облепиха-маракуйя', price: 390, staffBonusPct: 5,
              description: 'Облепиха, маракуйя, мёд, тимьян', fiscalName: 'Лимонад 1 л'),
          category: MenuCategory(id: 'term-bar', name: 'Напитки', kind: 'bar')),
    'оплата': () => PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name),
  };

  for (final (label, size, dpr) in _terminals) {
    for (final scale in [1.0, 1.3]) {
      for (final e in screens.entries) {
        testWidgets('$label · ${e.key} · шрифт ×$scale', (t) async {
          t.view.physicalSize = size * dpr;
          t.view.devicePixelRatio = dpr;
          t.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(() {
            t.view.reset();
            t.platformDispatcher.clearTextScaleFactorTestValue();
          });
          final problems = <String>[];
          final old = FlutterError.onError;
          FlutterError.onError = (d) { problems.add(d.exceptionAsString().split('\n').first); if (Platform.environment['TERM_DEBUG'] != null) FlutterError.dumpErrorToConsole(d, forceReport: true); };
          addTearDown(() => FlutterError.onError = old);
          await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: e.value()));
          for (var i = 0; i < 25; i++) {
            await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
            await t.pump(const Duration(milliseconds: 50));
          }
          // Пусто — экран не дорисовался бы: проверяем, что что-то есть.
          expect(find.byType(Scaffold), findsWidgets);
          // TERM_SHOTS=<папка> и --update-goldens — снимки, чтобы посмотреть глазами.
          final shots = Platform.environment['TERM_SHOTS'];
          if (shots != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/$label ${e.key} $scale.png'));
          await closeScreen(t); // таймеры служб (до часа) — дождаться
          FlutterError.onError = old;
          expect(problems, isEmpty, reason: '$label, ${e.key}, ×$scale');
        });
      }
    }
  }
}
