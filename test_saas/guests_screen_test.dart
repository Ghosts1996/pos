// Касса, «Гости»: список, поиск номера в любом виде, карточка гостя и
// «Привязать приложение» от нажатия до бонусов в новом профиле.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/guests_screen_test.dart
// Снимки — SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/screens/admin/guests_screen.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';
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

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    await (FontLoader('CormorantGaramond')..addFont(Future.value(ByteData.sublistView(File('assets/fonts/CormorantGaramond-SemiBold.ttf').readAsBytesSync())))).load();
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('gs'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final now = DateTime.now();
    for (final (id, name, phone, spent, visits, bonus, extra) in [
      ('gs-1', 'Анна Королёва', '79216048211', 128400.0, 41, 3260.0, <String, dynamic>{'activeSessionId': 'x'}),
      ('gs-2', 'Андрей', '79043330985', 61650.0, 23, 1189.0, {'depositBalance': 1500}),
      ('gs-3', 'Булат Каримов', '79675551203', 31200.0, 12, 533.0, {'debtBalance': 740}),
      ('gs-4', 'Владислава Константинопольская', '79534441717', 14900.0, 5, 38.0, {}),
      ('gs-5', '', '79110102030', 5160.0, 3, 155.0, {}),
      ('gs-6', 'Роман', '', 0.0, 0, 0.0, {}),
    ]) {
      await AppScope.loyaltyCol('clients').doc(id).set({
        'name': name, 'phone': phone, 'totalSpent': spent, 'visits': visits, 'bonusBalance': bonus, 'createdAt': Timestamp.fromDate(now),
        if (visits > 0) 'lastVisitAt': Timestamp.fromDate(now.subtract(Duration(days: 9 * visits ~/ 5))), ...extra,
      });
    }
    await AppScope.loyaltyCol('clients').doc('gs-app').set({
      'name': '', 'phone': '', 'totalSpent': 0, 'visits': 0, 'bonusBalance': 0, 'shortDeviceId': 'TEKAH7', 'shortDeviceAt': Timestamp.now(), 'createdAt': Timestamp.now(),
    });
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
  });
  tearDownAll(() => engine.dispose());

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

  Future<void> wait(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 80));
    }
  }

  for (final (size, scale, light) in const [(Size(390, 844), 1.0, false), (Size(360, 640), 1.5, true), (Size(1280, 800), 1.0, true)]) {
    testWidgets('гости ${size.width.toInt()}, шрифт ×$scale: список, поиск, карточка', (t) async {
      AppColors.palette = light ? AppPalette.light : AppPalette.dark;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await show(t, const GuestsScreen(), scale, size: size);
      final tag = '${size.width.toInt()}';
      expect(find.text('Анна Королёва'), findsOneWidget);
      await shot(t, 'guests_$tag');
      for (final (q, name) in [('8 (921) 604', 'Анна Королёва'), ('королева', 'Анна Королёва'), ('0985', 'Андрей')]) {
        await t.enterText(find.byType(TextField), q);
        await wait(t, 2);
        expect(find.text(name), findsOneWidget, reason: 'по «$q»');
        expect(find.text('Нашли 1'), findsOneWidget);
      }
      await t.enterText(find.byType(TextField), 'такого нет');
      await wait(t, 2);
      expect(find.text('Никого не нашли'), findsOneWidget);
      await t.enterText(find.byType(TextField), '');
      FocusManager.instance.primaryFocus?.unfocus();
      await wait(t, 2);
      await t.tap(find.text('Андрей'));
      await wait(t, 6);
      expect(find.text('Привязать приложение'), findsOneWidget);
      await shot(t, 'guest_card_$tag');
      expect(t.takeException(), isNull);
      await close(t);
    });
  }

  testWidgets('из карточки гостя: ID с его экрана → бонусы в новом телефоне', (t) async {
    await show(t, const GuestsScreen(), 1);
    await t.enterText(find.byType(TextField), 'булат');
    await wait(t, 2);
    await t.tap(find.text('Булат Каримов'));
    await wait(t, 6);
    await t.tap(find.text('Привязать приложение'));
    await wait(t, 6);
    await shot(t, 'link_1');
    await t.enterText(find.byType(TextField).last, 'текан7'); // «к» и «н» — русские
    await t.tap(find.text('Найти'));
    await wait(t);
    expect(find.text('ID TEKAH7'), findsOneWidget);
    await shot(t, 'link_2');
    await t.tap(find.text('Привязать'));
    await wait(t, 30);
    expect(find.textContaining('Приложение привязано'), findsOneWidget);
    await shot(t, 'link_3');
    final d = await t.runAsync(() => AppScope.loyaltyCol('clients').doc('gs-app').get(const GetOptions(source: Source.server)));
    expect([d!.data()!['bonusBalance'], d.data()!['debtBalance'], d.data()!['name']], [533, 740, 'Булат Каримов']);
    expect((await t.runAsync(() => AppScope.loyaltyCol('clients').doc('gs-3').get(const GetOptions(source: Source.server))))!.exists, isFalse);
    expect(t.takeException(), isNull);
    await close(t);
  });
}
