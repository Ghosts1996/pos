// «Счастливые часы» на сервере данных: цена строки по времени заказа, настройка, меню кассы.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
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
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/screens/admin/happy_hours_screen.dart';
import 'package:hookah_pos/screens/employee/menu_selection_screen.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/happy_price.dart';
import 'package:hookah_pos/utils/promo_policy.dart';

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
  late final fs = FirestoreService();

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('happy'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final l = FontLoader('Onest');
    for (final n in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$n.ttf').readAsBytesSync())));
    }
    await l.load();
    await AppScope.col('menuCategories').doc('hh-bar').set({'name': 'Кофе и чай', 'order': 1, 'kind': 'bar'});
    await AppScope.col('menuCategories').doc('hh-food').set({'name': 'Горячее', 'order': 2, 'kind': 'kitchen'});
    await AppScope.col('menuItems').doc('hh-l').set(MenuItem(id: 'hh-l', categoryId: 'hh-bar', name: 'Латте', price: 230).toMap());
    // Запись прежней версии: включена, но в чек никогда не попадала.
    await AppScope.col('happyHours').doc('hh-old').set({
      'title': 'Счастливые часы', 'weekdays': [1, 2, 3, 4, 5, 6, 7], 'fromMinutes': 0, 'toMinutes': 1439, 'discountPercent': 20.0, 'categoryIds': ['hh-bar'], 'active': true,
    });
    await AppScope.col('tables').snapshots().first;
  });

  tearDownAll(() async {
    HappyPrices.stop();
    await AppScope.col('happyHours').doc('hh-old').delete();
    engine.dispose();
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  final rule = HappyHour(id: 'r', title: 'Счастливые часы', fromMinutes: 0, toMinutes: 1439, discountPercent: 20, categoryIds: const ['hh-bar'], confirmed: true);
  final latte = MenuItem(id: 'hh-l', categoryId: 'hh-bar', name: 'Латте', price: 230);

  test('заказ до, во время и после: у каждой строки своя цена, «+» — по цене на сейчас', () async {
    await AppScope.col('sessions').doc('hh-s').set({'tableId': 't', 'tableName': 'Стол 1', 'status': 'active', 'startTime': Timestamp.fromDate(DateTime.now()), 'orderItems': []});
    Future<List<OrderItem>> lines() async => [
          for (final m in (await AppScope.col('sessions').doc('hh-s').get()).data()!['orderItems'] as List) OrderItem.fromMap(Map<String, dynamic>.from(m as Map)),
        ];
    HappyPrices.apply(const []);
    await fs.addOrderItem('hh-s', latte);
    HappyPrices.apply([rule]);
    await fs.addOrderItem('hh-s', latte, qty: 2);
    var l = await lines();
    expect([for (final i in l) (i.price, i.qty)], [(230.0, 1), (184.0, 2)]);
    expect(l.last.displayName, 'Латте (Счастливые часы −20 %)');

    // «+» у обычной строки в счастливый час — штука дешевле.
    await fs.changeOrderItemQty('hh-s', l.first.lineId, 1);
    expect([for (final i in await lines()) (i.price, i.qty)], [(230.0, 1), (184.0, 3)]);
    // Час кончился: «+» у дешёвой строки — по обычной цене; заказанное не дорожает.
    HappyPrices.apply(const []);
    await fs.changeOrderItemQty('hh-s', l.last.lineId, 1);
    l = await lines();
    expect([for (final i in l) (i.price, i.qty)], [(230.0, 2), (184.0, 3)]);
    // «−» убирает именно свою строку.
    await fs.changeOrderItemQty('hh-s', l.last.lineId, -1);
    expect([for (final i in await lines()) (i.price, i.qty)], [(230.0, 2), (184.0, 2)]);
    expect(PromoPolicy.restricted(l.last), isFalse, reason: 'бонусы и карта гостя действуют');
  });

  for (final (scale, dark) in [(1.0, false), (1.6, true)]) {
    testWidgets('настройка и меню кассы, шрифт ×$scale', (t) async {
      await t.binding.setSurfaceSize(const Size(360, 780));
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      final dir = Platform.environment['SHOTS'] ?? '';
      Future<void> shot(String n) async {
        if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/happy_${n}_$scale.png'));
      }

      Future<void> open(Widget home) => t.pumpWidget(MaterialApp(
            key: UniqueKey(),
            debugShowCheckedModeBanner: false,
            theme: AppTheme.current,
            builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
            home: home,
          ));

      await t.runAsync(() => AppScope.col('happyHours').doc('hh-old').update({'confirmed': false}));
      await open(const HappyHoursScreen());
      final sw = find.byKey(const Key('happy-on-hh-old'));
      await wait(t, () => sw.evaluate().isNotEmpty && find.textContaining('Кофе и чай').evaluate().isNotEmpty, 'список акций');
      expect(t.widget<Switch>(sw).value, isFalse, reason: 'прежняя акция ждёт включения');
      expect(find.textContaining('в чек не попадала'), findsOneWidget);
      await shot('list');
      await t.tap(sw);
      await wait(t, () => t.widget<Switch>(sw).value, 'включение');
      final saved = (await t.runAsync(() => AppScope.col('happyHours').doc('hh-old').get()))!.data()!;
      expect((saved['confirmed'], saved['active']), (true, true));

      await t.tap(find.byKey(const Key('happy-hh-old')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 600));
      await shot('edit');
      await t.enterText(find.byKey(const Key('happy-percent')), '95');
      await t.tap(find.text('Сохранить и включить'));
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('От 1 до 90 %'), findsOneWidget);
      await closeScreen(t);

      HappyPrices.apply([rule]);
      await open(MenuSelectionScreen(session: SessionModel(id: 'hh-s', tableId: 't', tableName: 'Стол 1', startTime: DateTime.now(), plannedEnd: DateTime.now(), employeeName: 'А'), employeeId: 'e'));
      await wait(t, () => find.text('Кофе и чай').evaluate().isNotEmpty, 'меню');
      expect(find.byKey(const Key('happy-banner')), findsOneWidget);
      await t.tap(find.text('Кофе и чай'));
      await wait(t, () => find.text('Латте').evaluate().isNotEmpty, 'раздел');
      await t.pump(const Duration(milliseconds: 500));
      expect(find.bySemanticsLabel(RegExp('184.*вместо.*230')), findsOneWidget);
      await shot('menu');
      await closeScreen(t);
      HappyPrices.apply(const []);
    });
  }
}
