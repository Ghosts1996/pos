// Меню по времени суток: часы раздела, настройка и вопрос официанту.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show FieldValue, Timestamp;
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
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/serve_hours.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/screens/admin/category_hours_screen.dart';
import 'package:hookah_pos/screens/employee/menu_selection_screen.dart';
import 'package:hookah_pos/utils/happy_price.dart';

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
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('hours'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    await AppScope.col('menuCategories').doc('mh-b').set({'name': 'Завтраки особые', 'order': 1});
    await AppScope.col('menuItems').doc('mh-k').set(MenuItem(id: 'mh-k', categoryId: 'mh-b', name: 'Каша овсяная', price: 200).toMap());
    await AppScope.col('sessions').doc('mh-s').set({'tableId': 't', 'tableName': 'Стол 1', 'status': 'active', 'startTime': Timestamp.fromDate(DateTime.now()), 'orderItems': []});
    await AppScope.col('tables').snapshots().first;
  });
  tearDownAll(() {
    HappyPrices.stop();
    engine.dispose();
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  test('часы раздела: подкатегория — по разделу, без часов — всегда', () {
    final cats = [
      MenuCategory(id: 'b', name: 'Завтраки', serve: const ServeHours(from: 480, to: 720, days: [1, 2, 3, 4, 5])),
      MenuCategory(id: 'k', name: 'Каши', parentId: 'b'),
      MenuCategory(id: 'd', name: 'Супы'),
    ];
    HappyPrices.apply(const [], categories: cats);
    bool on(String cat, DateTime at) => HappyPrices.served(MenuItem(id: 'x', categoryId: cat, name: 'x', price: 1), at: at);
    expect(on('k', DateTime(2026, 12, 24, 9)), isTrue);
    expect(on('k', DateTime(2026, 12, 24, 12)), isFalse);
    expect(on('b', DateTime(2026, 12, 26, 9)), isFalse, reason: 'суббота');
    expect(on('d', DateTime(2026, 12, 26, 23)), isTrue);
    expect(cats.first.serve!.label, '08:00–12:00, Пн–Пт');
    expect(MenuCategory.fromMap({'id': 'b', ...cats.first.toMap()}).serve!.to, 720);
    expect(ServeHours.fromMap({'from': 5, 'to': 5, 'days': [1]}), isNull, reason: 'испорченное поле меню не прячет');
  });

  for (final (scale, dark) in [(1.0, false), (1.6, true)]) {
    testWidgets('настройка часов и вопрос официанту, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      final dir = Platform.environment['SHOTS'] ?? '';
      Future<void> shot(String n) async {
        if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/hours_${n}_$scale.png'));
      }

      Future<void> open(Widget home) => t.pumpWidget(MaterialApp(
            key: UniqueKey(),
            debugShowCheckedModeBanner: false,
            theme: AppTheme.current,
            builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
            home: home,
          ));
      Future<Map<String, dynamic>> cat() async => (await t.runAsync(() => AppScope.col('menuCategories').doc('mh-b').get()))!.data()!;

      await open(CategoryHoursScreen(category: MenuCategory(id: 'mh-b', name: 'Завтраки особые')));
      await t.tap(find.text('По времени'));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byKey(const Key('serve-day-7')));
      await t.pump();
      await shot('edit');
      await t.tap(find.text('Сохранить'));
      await wait(t, () => engine.pending.isEmpty && find.text('Сохранить').evaluate().isEmpty || engine.pending.isEmpty, 'сохранение');
      await wait(t, () => engine.pending.isEmpty, 'запись');
      expect((await cat())['serve'], {'from': 480, 'to': 720, 'days': [1, 2, 3, 4, 5, 6]});
      await closeScreen(t);

      // Касса вне часов: раздел с часами на плитке, официанта переспрашиваем один раз.
      final now = HappyPrices.clock(), m = now.hour * 60 + now.minute;
      final off = ServeHours(from: (m + 120) % 1440, to: (m + 240) % 1440);
      await t.runAsync(() => AppScope.col('menuCategories').doc('mh-b').update({'serve': off.toMap()}));
      HappyPrices.apply(const [], categories: [MenuCategory(id: 'mh-b', name: 'Завтраки особые', serve: off)]);
      await open(MenuSelectionScreen(session: SessionModel(id: 'mh-s', tableId: 't', tableName: 'Стол 1', startTime: now, plannedEnd: now, employeeName: 'А'), employeeId: 'e'));
      await wait(t, () => find.textContaining(off.window).evaluate().isNotEmpty, 'часы на плитке');
      await shot('menu');
      await t.tap(find.textContaining(off.window).first);
      await wait(t, () => find.text('Каша овсяная').evaluate().isNotEmpty, 'раздел');
      Future<int> qty() async => ((((await t.runAsync(() => AppScope.col('sessions').doc('mh-s').get()))!.data()!)['orderItems']) as List)
          .fold<int>(0, (n, x) => n + ((x as Map)['qty'] as num).toInt());
      final was = await qty();
      await t.tap(find.text('Каша овсяная'));
      await wait(t, () => find.text('Сейчас не подают').evaluate().isNotEmpty, 'вопрос');
      await shot('ask');
      await t.tap(find.text('Не добавлять'));
      await t.pump(const Duration(milliseconds: 500));
      expect(await qty(), was);
      await t.tap(find.text('Каша овсяная'));
      await wait(t, () => find.text('Добавить').evaluate().isNotEmpty, 'вопрос снова');
      await t.tap(find.text('Добавить'));
      for (var i = 0; i < 40; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 40));
      }
      expect(await qty(), was + 1);
      await t.tap(find.text('Каша овсяная'));
      for (var i = 0; i < 40; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await t.pump(const Duration(milliseconds: 40));
      }
      expect(find.text('Сейчас не подают'), findsNothing, reason: 'второй раз не спрашиваем');
      expect(await qty(), was + 2);
      await closeScreen(t);
      await t.runAsync(() => AppScope.col('menuCategories').doc('mh-b').update({'serve': FieldValue.delete()}));
    });
  }
}
