// Касса для Windows на моноблоках и компьютерах (от 800×600 до 2560×1440, с
// масштабом Windows 125–150 %): главные экраны и настройки — без
// «переполнений» (обрезанный текст, кнопки за краем). На настоящем сервере
// данных, с настоящим шрифтом Onest.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/windows_monoblock_screens_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;

import 'package:flutter/foundation.dart';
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
import 'package:hookah_pos/screens/admin/admin_home_screen.dart';
import 'package:hookah_pos/screens/admin/integrations_settings_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/screens/admin/menu_editor_screen.dart';
import 'package:hookah_pos/screens/admin/menu_item_editor.dart';
import 'package:hookah_pos/screens/admin/reports_screen.dart';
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

/// Моноблоки и компьютеры с Windows: точки экрана с учётом масштаба Windows.
const _monoblocks = <(String, Size, double)>[
  ('старый 800×600', Size(800, 600), 1),
  ('15″ 1024×768', Size(1024, 768), 1),
  ('15″ 1024×768, масштаб 125 %', Size(819, 614), 1.25),
  ('17″ 1280×1024', Size(1280, 1024), 1),
  ('1280×800, масштаб 150 %', Size(853, 533), 1.5),
  ('15,6″ 1366×768, масштаб 125 %', Size(1093, 614), 1.25),
  ('15,6″ 1366×768, масштаб 150 %', Size(911, 512), 1.5),
  ('1920×1080', Size(1920, 1080), 1),
  ('1920×1080, масштаб 150 %', Size(1280, 720), 1.5),
  ('вертикальный 1080×1920', Size(1080, 1920), 1),
  ('27″ 2560×1440', Size(2560, 1440), 1),
  ('4K 3840×2160', Size(3840, 2160), 1),
  ('вертикальный 1080×1920, масштаб 200 %', Size(540, 960), 2),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  late TableModel table;
  final emp = Employee(id: 'mono-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    // Все шрифты кассы, со значками, — как на настоящем экране.
    for (final f in jsonDecode(await rootBundle.loadString('FontManifest.json')) as List) {
      final l = FontLoader(f['family'] as String);
      for (final x in f['fonts'] as List) {
        l.addFont(rootBundle.load(x['asset'] as String));
      }
      await l.load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('mono'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    // Есть в памяти — экран «Интеграции» открывается и с «ускоренными» часами теста.
    await AppScope.col('settings').doc('integrations').set({'printerType': 'network', 'printerIp': '192.168.0.50'});
    await AppScope.col('meta').doc('venueProfile').set({'name': 'Веранда'}, SetOptions(merge: true));
    await AppScope.col('menuCategories').doc('mono-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('mono-bar').set({'name': 'Напитки', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'mono-1', categoryId: 'mono-hot', name: 'Стейк рибай из мраморной говядины с овощами гриль', price: 2890),
      MenuItem(id: 'mono-2', categoryId: 'mono-hot', name: 'Борщ', price: 390),
      MenuItem(id: 'mono-3', categoryId: 'mono-bar', name: 'Капучино 300 мл', price: 240),
      MenuItem(id: 'mono-4', categoryId: 'mono-bar', name: 'Лимонад домашний облепиха-маракуйя 1 л', price: 690),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    table = TableModel(id: 'mono-t', name: 'Веранда 12', x: 0.4, y: 0.4);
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
    'управление': () => AdminHomeScreen(employee: emp),
    'склад': () => InventoryScreen(employee: emp),
    'интеграции': () => const IntegrationsSettingsScreen(),
    'меню в админке': () => const MenuEditorScreen(),
    'карточка блюда': () => MenuItemEditorScreen(
          item: MenuItem(
              id: 'mono-5x', categoryId: 'mono-bar', name: 'Лимонад домашний облепиха-маракуйя', price: 390, staffBonusPct: 5,
              description: 'Облепиха, маракуйя, мёд, тимьян', fiscalName: 'Лимонад 1 л'),
          category: MenuCategory(id: 'mono-bar', name: 'Напитки', kind: 'bar')),
    'отчёты': () => const ReportsScreen(),
    'оплата': () => PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name),
  };

  for (final (label, size, dpr) in _monoblocks) {
    for (final scale in [1.0]) {
      for (final e in screens.entries) {
        testWidgets('$label · ${e.key} · шрифт ×$scale', (t) async {
          t.view.physicalSize = size * dpr;
          t.view.devicePixelRatio = dpr;
          t.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(() {
            t.view.reset();
            t.platformDispatcher.clearTextScaleFactorTestValue();
          });
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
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
          expect(find.text('Настройки не загрузились'), findsNothing);
          // TERM_SHOTS=<папка> и --update-goldens — снимки, чтобы посмотреть глазами.
          final shots = Platform.environment['TERM_SHOTS'];
          if (shots != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/${size.width.toInt()}x${size.height.toInt()} ${e.key}.png'));
          await closeScreen(t); // таймеры служб (до часа) — дождаться
          FlutterError.onError = old;
          debugDefaultTargetPlatformOverride = null;
          expect(problems, isEmpty, reason: '$label, ${e.key}, ×$scale');
        });
      }
    }
  }
}
