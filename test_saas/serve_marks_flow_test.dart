// «Подано» прямо в счёте стола на сервере данных: официант нажимает кружок у
// блюда — строка зелёная, запись ушла, с экрана кухни позиция пропала.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/serve_marks_flow_test.dart
// Снимки посмотреть глазами: SHOTS=<папка> … --update-goldens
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
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/venue_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/widgets/serve_mark.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  late (TableModel, SessionModel) plain, kitchen, partly;
  late final fs = FirestoreService();
  final emp = Employee(id: 'srv-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);
  final menu = [
    MenuItem(id: 'srv-1', categoryId: 'srv-hot', name: 'Стейк рибай из мраморной говядины с овощами гриль', price: 2890),
    MenuItem(id: 'srv-2', categoryId: 'srv-hot', name: 'Картофель фри 150 гр.', price: 230),
    MenuItem(id: 'srv-3', categoryId: 'srv-bar', name: 'Капучино 300 мл', price: 240),
    MenuItem(id: 'srv-4', categoryId: 'srv-bar', name: 'Лимонад облепиха-маракуйя 1 л', price: 690),
  ];

  Future<SessionModel> waitFor(String id, bool Function(SessionModel) ok) =>
      fs.sessionStream(id).where((s) => s != null && ok(s)).map((s) => s!).first.timeout(const Duration(seconds: 15));

  Future<(TableModel, SessionModel)> open(String tableId) async {
    final table = TableModel(id: tableId, name: 'Веранда 12', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
    for (final m in menu) {
      await fs.addOrderItem(id, m, qty: m.id == 'srv-3' ? 2 : 1);
    }
    return (table, await waitFor(id, (s) => s.orderItems.length >= menu.length));
  }

  OrderItem line(SessionModel s, String id) => s.orderItems.firstWhere((i) => i.menuItemId == id);

  /// У каждого теста экрана свой движок базы: запись из теста экрана живёт в
  /// его «остановленных часах» и после теста уже никому не нужна.
  void startEngine() {
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('srv'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    final icons = File('${Platform.resolvedExecutable.split('/bin/cache/').first}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    FieldValueRecorder.install();
    startEngine();
    AppScope.enterTenant('tenantA');
    await AppScope.col('menuCategories').doc('srv-hot').set({'name': 'Горячее', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('srv-bar').set({'name': 'Напитки', 'kind': 'bar', 'order': 2});
    for (final m in menu) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    // Счета готовим заранее: писать в базу изнутри теста экрана ненадёжно.
    plain = await open('srv-t1');
    kitchen = await open('srv-t2');
    await fs.markItemsAccepted(kitchen.$2.id, {'srv-1', 'srv-2'});
    await fs.markItemsReady(kitchen.$2.id, {'srv-2'});
    kitchen = (kitchen.$1, await waitFor(kitchen.$2.id, (x) => line(x, 'srv-2').toServe == 1));
    partly = await open('srv-t3');
    await fs.markItemsGiven(partly.$2.id, {'srv-1', 'srv-3'});
    await fs.changeOrderItemQty(partly.$2.id, 'srv-3', 1, employeeId: emp.id);
    partly = (partly.$1, await waitFor(partly.$2.id, (x) => line(x, 'srv-3').qty == 3 && line(x, 'srv-1').served == 1));
  });
  tearDownAll(() => engine.dispose());

  Future<void> settle(WidgetTester t, [int n = 25]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(WidgetTester t, TableModel table, SessionModel s, {Size size = const Size(390, 844), double scale = 1}) async {
    await t.runAsync(() async {
      engine.dispose();
      startEngine();
      await waitFor(s.id, (x) => x.orderItems.isNotEmpty);
    });
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(() {
      t.view.reset();
      t.platformDispatcher.clearTextScaleFactorTestValue();
    });
    await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false, theme: AppTheme.current, home: TableDetailScreen(table: table, employee: emp, sessionId: s.id)));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    engine.dispose();
    await t.pump(const Duration(hours: 2)); // таймеры служб — дождаться
  }

  /// Нажатие живёт в «остановленных часах» теста экрана: двигаем их и
  /// спрашиваем базу, пока запись не дойдёт.
  Future<SessionModel> until(WidgetTester t, String id, bool Function(SessionModel) ok) async {
    for (var i = 0; i < 150; i++) {
      await settle(t, 1);
      SessionModel? s;
      await t.runAsync(() async => s = await fs.sessionStream(id).first.timeout(const Duration(seconds: 5)));
      if (s != null && ok(s!)) return s!;
    }
    fail('запись не дошла до базы');
  }

  Finder mark(String id) => find.byKey(ValueKey('serve-$id'));

  Future<void> tapOn(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump(const Duration(milliseconds: 50));
    await t.tap(f);
  }

  Future<void> shot(WidgetTester t, String name) async {
    final dir = Platform.environment['SHOTS'];
    if (dir != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/$name.png'));
  }

  test('запись: отметка, снятие, «только готовое», дозаказ', () async {
    var (_, s) = await open('srv-d1');
    await fs.markItemsGiven(s.id, {'srv-1', 'srv-3'});
    s = await waitFor(s.id, (x) => line(x, 'srv-3').served == 2);
    expect([line(s, 'srv-1').served, line(s, 'srv-2').served], [1, 0]);
    expect(line(s, 'srv-1').pending, 0, reason: 'с экрана «Кухня и бар» ушло');
    expect(line(s, 'srv-1').seenByKitchen, isFalse);
    await fs.unmarkItemGiven(s.id, 'srv-1');
    s = await waitFor(s.id, (x) => line(x, 'srv-1').served == 0);
    expect([line(s, 'srv-1').ready, line(s, 'srv-1').readyAt, line(s, 'srv-1').pending], [0, null, 1]);
    // Кухня приготовила картофель, стейк ещё нет.
    await fs.markItemsAccepted(s.id, {'srv-1', 'srv-2'});
    await fs.markItemsReady(s.id, {'srv-2'});
    await fs.markItemsGiven(s.id, {'srv-1', 'srv-2'}, onlyReady: true);
    s = await waitFor(s.id, (x) => line(x, 'srv-2').served == 1);
    expect([line(s, 'srv-1').served, line(s, 'srv-1').cooking], [0, 1]);
    // Дозаказ к поданному: донести одну.
    await fs.changeOrderItemQty(s.id, 'srv-3', 1, employeeId: emp.id);
    s = await waitFor(s.id, (x) => line(x, 'srv-3').qty == 3);
    expect([line(s, 'srv-3').served, line(s, 'srv-3').toGive], [2, 1]);
  });

  testWidgets('кружок у блюда: подано видно сразу, ошиблись — сняли, «Подать всё»', (t) async {
    final (table, s) = plain;
    await show(t, table, s);
    expect(find.text('Подано 0 из 5'), findsOneWidget);
    await t.ensureVisible(mark('srv-4'));
    await t.pump(const Duration(milliseconds: 100));
    await shot(t, '390-0-start');

    await tapOn(t, mark('srv-2'));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Подано 1 из 5'), findsOneWidget, reason: 'не ждём ответа сервера');
    await until(t, s.id, (x) => line(x, 'srv-2').served == 1);
    await settle(t);
    expect(find.textContaining('подано в '), findsOneWidget);
    await shot(t, '390-1-one');

    // Нажали не ту строку — второе нажатие возвращает её как была.
    await tapOn(t, mark('srv-2'));
    final back = await until(t, s.id, (x) => line(x, 'srv-2').served == 0);
    expect([line(back, 'srv-2').ready, line(back, 'srv-2').readyAt], [0, null]);
    await settle(t, 25);
    expect(find.text('Подано 0 из 5'), findsOneWidget);

    await tapOn(t, find.byKey(const Key('serve-all')));
    await until(t, s.id, (x) => x.orderItems.every((i) => i.served == i.qty));
    await settle(t, 25);
    expect(find.text('Всё подано'), findsOneWidget);
    expect(find.byKey(const Key('serve-all')), findsNothing);
    await shot(t, '390-2-all');
    expect(t.takeException(), isNull);
    await close(t);
  });

  testWidgets('кухня работает на экране: «подано» раньше «Готово» — переспросим', (t) async {
    final (table, s) = kitchen;
    await show(t, table, s);
    expect(find.textContaining('готово — заберите'), findsOneWidget);
    await t.ensureVisible(mark('srv-4'));
    await t.pump(const Duration(milliseconds: 100));
    await shot(t, '390-4-kitchen');
    await tapOn(t, mark('srv-1'));
    await settle(t, 8);
    expect(find.text('Уже у гостя?'), findsOneWidget);
    await shot(t, '390-5-ask');
    await t.tap(find.text('Отмена'));
    await settle(t, 8);
    // Готовое и бар (экраном не пользуется) — без вопросов.
    await tapOn(t, mark('srv-2'));
    await until(t, s.id, (x) => line(x, 'srv-2').served == 1);
    await settle(t, 25);
    await tapOn(t, mark('srv-4'));
    await until(t, s.id, (x) => line(x, 'srv-4').served == 1);
    await settle(t, 25);
    // «Подать всё» → «Только готовое»: стейк остаётся на кухне.
    await tapOn(t, find.byKey(const Key('serve-all')));
    await settle(t, 8);
    await t.tap(find.text('Только готовое'));
    final now = await until(t, s.id, (x) => line(x, 'srv-3').served == 2);
    expect([line(now, 'srv-1').served, line(now, 'srv-1').cooking], [0, 1]);
    await settle(t, 25);
    expect(t.takeException(), isNull);
    await close(t);
  });

  for (final (size, scale) in [(const Size(360, 640), 1.3), (const Size(390, 844), 1.0), (const Size(1024, 600), 1.0), (const Size(1366, 768), 1.3)]) {
    testWidgets('экран ${size.width.toInt()}×${size.height.toInt()}, шрифт ×$scale — ничего не вылезает', (t) async {
      final (table, s) = partly;
      await show(t, table, s, size: size, scale: scale);
      // Низкий экран: счёт ниже края — докручиваем, как официант.
      await t.scrollUntilVisible(mark('srv-4'), 120, scrollable: find.byType(Scrollable).first);
      await t.pump(const Duration(milliseconds: 100));
      expect(find.text('подано 2 из 3'), findsOneWidget);
      await shot(t, '${size.width.toInt()}x${size.height.toInt()}');
      expect(t.takeException(), isNull);
      await close(t);
    });
  }

  testWidgets('выключили в «Профиле заведения» — кружков нет', (t) async {
    final (table, s) = partly;
    final before = VenueService.instance.notifier.value;
    VenueService.instance.notifier.value = VenueProfile.fromMap({'serveMarksEnabled': false});
    addTearDown(() => VenueService.instance.notifier.value = before);
    await show(t, table, s);
    expect(find.byType(ServeMark), findsNothing);
    expect(find.textContaining('Подано '), findsNothing);
    await close(t);
  });
}
