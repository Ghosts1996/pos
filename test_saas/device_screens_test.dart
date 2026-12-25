// Касса на телефонах, складных и планшетах с Android (от 320×568 до
// 13″, крупный шрифт, вырез камеры и полоска жестов): главные экраны без
// «переполнений». На настоящем сервере данных, со шрифтами кассы.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/device_screens_test.dart
// Снимки — TERM_SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/hall_wall.dart';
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
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/screens/admin/receiving_screen.dart';
import 'package:hookah_pos/screens/admin/receipts_journal_screen.dart';
import 'package:hookah_pos/screens/employee/reservations_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/widgets/system_bars_frame.dart';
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

/// Телефоны, складные и планшеты с Android: точки экрана, плотность, крупный шрифт.
const _devices = <(String, Size, double, List<double>)>[
  ('телефон 320×568', Size(320, 568), 2, [1.0]),
  ('телефон 360×640', Size(360, 640), 3, [1.0, 1.3]),
  ('телефон 360×800', Size(360, 800), 3, [1.0, 1.3]),
  ('телефон 393×873', Size(393, 873), 2.75, [1.0]),
  ('телефон 412×915', Size(412, 915), 2.625, [1.0, 1.6]),
  ('телефон 480×1040', Size(480, 1040), 2.25, [1.0]),
  ('складной закрыт 344×882', Size(344, 882), 2.625, [1.0]),
  ('складной открыт 673×841', Size(673, 841), 2.625, [1.0]),
  ('складной открыт 841×673', Size(841, 673), 2.625, [1.0]),
  ('планшет 7″ 600×960', Size(600, 960), 2, [1.0, 1.3]),
  ('планшет 7″ 960×600', Size(960, 600), 2, [1.0]),
  ('планшет 10″ 800×1280', Size(800, 1280), 1.5, [1.0]),
  ('планшет 10″ 1280×800', Size(1280, 800), 1.5, [1.0, 1.3]),
  ('планшет 768×1024', Size(768, 1024), 2, [1.0]),
  ('планшет 13″ 1376×1032', Size(1376, 1032), 2, [1.0]),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  late TableModel table;
  final emp = Employee(id: 'dev-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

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
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'), (_) async => true);
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('dev'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    // Есть в памяти — экран «Интеграции» открывается и с «ускоренными» часами теста.
    await AppScope.col('settings').doc('integrations').set({'printerType': 'network', 'printerIp': '192.168.0.50'});
    await AppScope.col('meta').doc('venueProfile').set({'name': 'Веранда'}, SetOptions(merge: true));
    await AppScope.col('menuCategories').doc('dev-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('dev-bar').set({'name': 'Напитки', 'kind': 'bar', 'order': 2});
    for (final (i, name) in ['Салаты', 'Супы', 'Паста и ризотто', 'Пицца', 'Десерты', 'Кофе', 'Чай'].indexed) {
      await AppScope.col('menuCategories').doc('dev-c$i').set({'name': name, 'kind': i > 4 ? 'bar' : 'kitchen', 'order': 3 + i});
      await AppScope.col('menuItems').doc('dev-ci$i').set(MenuItem(id: 'dev-ci$i', categoryId: 'dev-c$i', name: '$name дня', price: 350 + 40.0 * i).toMap());
    }
    for (final (i, name) in ['Мясо', 'Рыба и морепродукты', 'Гарниры'].indexed) {
      await AppScope.col('menuCategories').doc('dev-s$i').set({'name': name, 'kind': 'kitchen', 'order': i, 'parentId': 'dev-hot'});
      await AppScope.col('menuItems').doc('dev-si$i').set(MenuItem(id: 'dev-si$i', categoryId: 'dev-s$i', name: '$name на гриле', price: 890).toMap());
    }
    // Зал как в жизни: разные столы, стены, занятые, бронь.
    for (var i = 1; i <= 12; i++) {
      await fs.addTable(TableModel(
          id: 'dev-t$i', name: 'Стол $i', x: 0.05 + 0.11 * ((i - 1) % 5), y: 0.08 + 0.17 * ((i - 1) ~/ 5), seats: 2 + i % 6,
          shape: const ['rect', 'circle', 'long', 'oval', 'corner', 'bar'][i % 6]));
    }
    await fs.saveHallWall('dev-w', const HallWall(id: 'dev-w', zone: '', closed: true, points: [Offset(26, 26), Offset(1456, 26), Offset(1456, 1144), Offset(26, 1144)]));
    final items = [
      MenuItem(id: 'dev-1', categoryId: 'dev-hot', name: 'Стейк рибай из мраморной говядины с овощами гриль', price: 2890),
      MenuItem(id: 'dev-2', categoryId: 'dev-hot', name: 'Борщ', price: 390),
      MenuItem(id: 'dev-3', categoryId: 'dev-bar', name: 'Капучино 300 мл', price: 240),
      MenuItem(id: 'dev-4', categoryId: 'dev-bar', name: 'Лимонад домашний облепиха-маракуйя 1 л', price: 690),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    table = TableModel(id: 'dev-t', name: 'Веранда 12', x: 0.4, y: 0.4);
    await fs.addTable(table);
    for (final (i, tag) in [(1, 'Алина'), (4, 'День рождения'), (8, '')]) {
      final t = TableModel(id: 'dev-t$i', name: 'Стол $i', x: 0.1, y: 0.1, seats: 4);
      final sid = await fs.openSession(table: t, employeeName: emp.name, guests: i, guestTag: tag);
      await fs.addOrderItem(sid, items[i % 4], qty: 1 + i);
    }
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
    'зал списком': () => FloorPlanScreen(employee: emp),
    'редактор зала': () => const FloorPlanEditorScreen(),
    'приход': () => const ReceivingScreen(),
    'журнал поступлений': () => const ReceiptsJournalScreen(),
    'брони': () => ReservationsScreen(employee: emp),
    'кухня': () => KitchenScreen(employee: emp),
    'счёт стола': () => TableDetailScreen(table: table, employee: emp, sessionId: session.id),
    'меню': () => MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name),
    'меню, блюда': () => MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name),
    'управление': () => AdminHomeScreen(employee: emp),
    'склад': () => InventoryScreen(employee: emp),
    'интеграции': () => const IntegrationsSettingsScreen(),
    'меню в админке': () => const MenuEditorScreen(),
    'карточка блюда': () => MenuItemEditorScreen(
          item: MenuItem(
              id: 'dev-5x', categoryId: 'dev-bar', name: 'Лимонад домашний облепиха-маракуйя', price: 390, staffBonusPct: 5,
              description: 'Облепиха, маракуйя, мёд, тимьян', fiscalName: 'Лимонад 1 л'),
          category: MenuCategory(id: 'dev-bar', name: 'Напитки', kind: 'bar')),
    'отчёты': () => const ReportsScreen(),
    'оплата': () => PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name),
  };

  // Обычный прогон — по одному устройству каждого вида, DEVICES=all — все.
  const short = {'телефон 320×568', 'телефон 360×800', 'складной открыт 673×841', 'планшет 7″ 960×600', 'планшет 10″ 1280×800'};
  final every = Platform.environment['DEVICES'] == 'all' || Platform.environment['TERM_SHOTS'] != null;
  for (final (label, size, dpr, scales) in _devices) {
    if (!every && !short.contains(label)) continue;
    for (final scale in scales) {
      for (final e in screens.entries) {
        testWidgets('$label · ${e.key} · шрифт ×$scale', (t) async {
          t.view.physicalSize = size * dpr;
          t.view.devicePixelRatio = dpr;
          t.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(() {
            t.view.reset();
            t.platformDispatcher.clearTextScaleFactorTestValue();
          });
          // Вырез камеры сверху и кнопки «назад / домой» или полоска жестов снизу.
          t.view.padding = FakeViewPadding(top: 32 * dpr, bottom: (size.height > 900 ? 20 : 48) * dpr);
          t.view.viewPadding = FakeViewPadding(top: 32 * dpr, bottom: (size.height > 900 ? 20 : 48) * dpr);
          debugDefaultTargetPlatformOverride = TargetPlatform.android;
          final problems = <String>[];
          final old = FlutterError.onError;
          FlutterError.onError = (d) { problems.add(d.exceptionAsString().split('\n').first); if (Platform.environment['TERM_DEBUG'] != null) FlutterError.dumpErrorToConsole(d, forceReport: true); };
          addTearDown(() => FlutterError.onError = old);
          SharedPreferences.setMockInitialValues({'hall_view_mode_v1': e.key == 'зал списком' ? 'grid' : 'plan'});
          await t.pumpWidget(MaterialApp(
              theme: AppTheme.current,
              // Как в приложении: кнопки телефона экран не закрывают.
              builder: (_, child) => SystemBarsFrame(color: AppColors.background, child: child!),
              home: e.value()));
          for (var i = 0; i < 25; i++) {
            await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
            await t.pump(const Duration(milliseconds: 50));
          }
          if (e.key == 'меню, блюда' && find.byKey(const Key('menu-sections')).evaluate().isNotEmpty) {
            await t.tap(find.byWidgetPredicate((w) => '${w.key}'.contains('menu-section-')).first);
            await t.pump(const Duration(milliseconds: 400));
            expect(find.byKey(const Key('menu-grid')), findsOneWidget);
          }
          // Пусто — экран не дорисовался бы: проверяем, что что-то есть.
          expect(find.byType(Scaffold), findsWidgets);
          expect(find.text('Настройки не загрузились'), findsNothing);
          // TERM_SHOTS=<папка> и --update-goldens — снимки, чтобы посмотреть глазами.
          final shots = Platform.environment['TERM_SHOTS'];
          if (shots != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/$label ×$scale — ${e.key}.png'));
          await closeScreen(t); // таймеры служб (до часа) — дождаться
          FlutterError.onError = old;
          debugDefaultTargetPlatformOverride = null;
          expect(problems, isEmpty, reason: '$label, ${e.key}, ×$scale');
        });
      }
    }
  }
}
