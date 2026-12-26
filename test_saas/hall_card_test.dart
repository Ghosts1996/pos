// Низ зала на кассе: сводка — невысокая полоса, карточка стола поднимается
// поверх схемы, схема не сжимается, а выбранный стол остаётся виден.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/hall_card_test.dart
// Снимки — SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member, invalid_use_of_protected_member
@Timeout(Duration(minutes: 5))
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
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/widgets/table_tile.dart';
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


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  final emp = Employee(id: 'hc-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('hc'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    // Высокий узкий зал: столы до самого низа схемы.
    for (final (id, x, y) in [('1', .15, .1), ('2', .55, .1), ('3', .15, .5), ('4', .55, .5), ('5', .15, .95), ('6', .55, .95)]) {
      final t = TableModel(id: 'hc-$id', name: 'Стол $id', x: x, y: y, seats: 4);
      await fs.addTable(t);
      if (id == '6') {
        final sid = await fs.openSession(table: t, employeeName: emp.name, guests: 3);
        await fs.addOrderItem(sid, MenuItem(id: 'hc-m', categoryId: 'c', name: 'Борщ', price: 390), qty: 2);
      }
    }
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
  });
  tearDownAll(() async {
    for (var i = 1; i <= 6; i++) {
      await AppScope.col('tables').doc('hc-$i').delete();
    }
    engine.dispose();
  });

  Future<void> show(WidgetTester t, Widget screen, double scale, {Size size = const Size(390, 844)}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.view.padding = const FakeViewPadding(bottom: 24);
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(() {
      t.view.reset();
      t.platformDispatcher.clearTextScaleFactorTestValue();
    });
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: screen));
    for (var i = 0; i < 25; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> close(WidgetTester t) async {
    await closeScreen(t); // таймеры служб — дождаться
  }

  final shots = Platform.environment['SHOTS'] ?? '';
  Future<void> shot(WidgetTester t, String n) async {
    if (shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/$n.png'));
  }

  for (final (size, scale) in const [(Size(390, 844), 1.0), (Size(360, 640), 1.3), (Size(1280, 800), 1.0)]) {
    testWidgets('зал ${size.width.toInt()}×${size.height.toInt()}: карточка поверх, стол под ней виден, «i» объясняет цвета', (t) async {
      final wide = size.width >= 900;
      await show(t, FloorPlanScreen(employee: emp), scale, size: size);
      final tag = '${size.width.toInt()}';
      await shot(t, 'hall_$tag');
      Finder tile(String id) => find.byWidgetPredicate((w) => w is TableTile && w.table.id == 'hc-$id');
      final top = t.getRect(tile('1')), low = tile('6'), at = t.getCenter(low);
      if (!wide) {
        final sum = t.getRect(find.byKey(const Key('hall-summary')));
        expect(sum.height, lessThan(size.height * 0.22), reason: 'нижняя панель не занимает пол-экрана');
      }
      await t.tapAt(at);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 120));
      }
      expect(find.byKey(const Key('hall-panel-main')), findsOneWidget);
      expect(t.getRect(tile('1')).width, closeTo(top.width, 0.01), reason: 'схема не сжалась');
      if (!wide) {
        expect(t.getRect(low).center.dy, lessThan(t.getRect(find.byKey(const Key('hall-panel-open'))).top), reason: 'выбранный стол виден');
      }
      await shot(t, 'hall_card_$tag');
      await t.binding.handlePopRoute();
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 120));
      }
      expect(t.getRect(tile('1')).top, closeTo(top.top, 0.01), reason: 'карточку закрыли — схема на прежнем месте');
      await t.tap(find.byKey(const Key('hall-legend')));
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(milliseconds: 120));
      }
      expect(find.text('Гость зовёт или время вышло'), findsOneWidget);
      await shot(t, 'hall_info_$tag');
      if (!wide) {
        await t.binding.handlePopRoute();
        await t.pump(const Duration(milliseconds: 600));
        await t.tap(find.byKey(const Key('hall-hide')));
        await t.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const Key('hall-summary')), findsNothing);
        await shot(t, 'hall_hidden_$tag');
        expect((await SharedPreferences.getInstance()).getBool('zal_hall_summary_hidden'), isTrue, reason: 'касса помнит');
        await t.tap(find.byKey(const Key('hall-show')));
        await t.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const Key('hall-summary')), findsOneWidget);
      }
      expect(t.takeException(), isNull);
      await close(t);
    });
  }
}
