// Экран стола: всплывающие сообщения не закрывают «Итого / Закрыть стол», а
// добавление блюда в меню не показывает плашек (скриншот владельца 23.12.2026).
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/table_snackbar_test.dart
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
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
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/screens/employee/menu_selection_screen.dart';
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/widgets/guest_requests_banner.dart';
import 'package:hookah_pos/widgets/table_tile.dart';
import 'package:http/http.dart' as http;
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
  late SessionModel session;
  late TableModel table;
  final emp = Employee(id: 'snk-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('snk'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    // Стенд общий: столы, меню и вызовы соседних файлов — не наш зал.
    for (final c in ['tables', 'menuItems', 'menuCategories', 'waiterCalls', 'guestOrders']) {
      for (final d in (await AppScope.col(c).get()).docs) {
        await d.reference.delete();
      }
    }
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('snk-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('snk-bar').set({'name': 'Напитки и коктейли', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'snk-1', categoryId: 'snk-hot', name: 'Стейк рибай из мраморной говядины с овощами гриль', price: 2890),
      MenuItem(id: 'snk-2', categoryId: 'snk-hot', name: 'Борщ', price: 390),
      MenuItem(id: 'snk-3', categoryId: 'snk-bar', name: 'Капучино 300 мл', price: 240),
      MenuItem(id: 'snk-4', categoryId: 'snk-bar', name: 'Лимонад домашний облепиха-маракуйя 1 л', price: 690),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    table = TableModel(id: 'snk-t', name: 'Веранда 12', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 4);
    for (final m in items) {
      await fs.addOrderItem(id, m, qty: 2);
    }
    session = await fs.sessionStream(id).where((s) => s != null && s.orderItems.length >= 4).map((s) => s!).first.timeout(const Duration(seconds: 15));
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

  for (final scale in [1.0, 1.3]) {
    testWidgets('стол: сообщение — над панелью итога, шрифт ×$scale', (t) async {
      await show(t, TableDetailScreen(table: table, employee: emp, sessionId: session.id), scale);
      final pay = find.text('Оплатить');
      expect(pay, findsOneWidget);
      ScaffoldMessenger.of(t.element(pay)).showSnackBar(const SnackBar(content: Text('проверка')));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final bar = t.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
      for (final x in [pay, find.text('Итого')]) {
        expect(bar.bottom, lessThanOrEqualTo(t.getRect(x).top), reason: 'плашка закрыла «${(x.evaluate().first.widget as Text).data}»');
      }
      await close(t);
    });
  }

  testWidgets('стол в две колонки: сообщение — под заказом, «Оплатить» не закрыта', (t) async {
    await show(t, TableDetailScreen(table: table, employee: emp, sessionId: session.id), 1, size: const Size(1280, 720));
    final pay = find.text('Оплатить');
    expect(pay, findsOneWidget);
    ScaffoldMessenger.of(t.element(pay)).showSnackBar(const SnackBar(content: Text('проверка')));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    final bar = t.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
    expect(bar.overlaps(t.getRect(pay)), isFalse);
    expect(bar.right, lessThan(t.getRect(find.text('Итого')).left));
    await close(t);
  });

  for (final size in const [Size(1280, 720), Size(390, 844)]) {
    testWidgets('зал ${size.width.toInt()}: сообщение не закрывает кнопки карточки стола', (t) async {
      await show(t, FloorPlanScreen(employee: emp), 1, size: size);
      await t.tap(find.byType(TableTile).first);
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 200));
      }
      final pay = find.text('Оплатить');
      expect(pay, findsOneWidget);
      ScaffoldMessenger.of(t.element(pay)).showSnackBar(const SnackBar(content: Text('проверка')));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final bar = t.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
      expect(bar.overlaps(t.getRect(pay)), isFalse);
      expect(t.takeException(), isNull);
      await close(t);
    });
  }

  testWidgets('зал: «назад» закрывает карточку стола и боковое меню, а не выходит', (t) async {
    await show(t, FloorPlanScreen(employee: emp), 1);
    expect(find.byKey(const Key('hall-summary')), findsOneWidget);
    await t.tap(find.byType(TableTile).first);
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('hall-panel-main')), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('hall-panel-main')), findsNothing);
    expect(find.byKey(const Key('hall-summary')), findsOneWidget);
    final scaffold = t.state<ScaffoldState>(find.byType(Scaffold).first);
    scaffold.openDrawer();
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(scaffold.isDrawerOpen, isTrue);
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(scaffold.isDrawerOpen, isFalse);
    expect(find.byKey(const Key('hall-summary')), findsOneWidget);
    await close(t);
  });

  // Видео владельца 26.12.2026: «Иду» закрывала вызов и сама открывала счёт.
  testWidgets('вызов гостя: «Иду» только отмечает, счёт сам не открывается', (tester) async {
    HttpOverrides.global = null;
    var opened = 0;
    final ref = AppScope.col('waiterCalls').doc('snk-call');
    // Вызов создаёт гость — касса только закрывает, поэтому кладём мимо правил.
    await tester.runAsync(() => http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
          'path': 'tenants/tenantA/waiterCalls/snk-call',
          'data': {'tableId': table.id, 'tableName': table.name, 'sessionId': session.id, 'type': 'waiter', 'status': 'new'},
        })));
    await tester.pumpWidget(MaterialApp(
        theme: AppTheme.current, home: Scaffold(body: Column(children: [GuestRequestsBanner(employee: emp, onOpenTable: (t, s) => opened++)]))));
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await settle();
    await tester.tap(find.text('Иду'));
    await settle();
    expect(opened, 0);
    expect(find.text('Иду'), findsNothing);
    expect(find.textContaining('отмечено, вы идёте'), findsOneWidget);
    final d = await tester.runAsync(ref.get);
    expect(d!.data()!['status'], 'done');
    expect(tester.takeException(), isNull);
    await closeScreen(tester);
  });

  testWidgets('редактор зала: корзинка удаляет стол после подтверждения, «назад» закрывает панель', (t) async {
    await t.runAsync(() => FirestoreService().addTable(TableModel(id: 'snk-del', name: 'Лишний', x: 0.1, y: 0.1)));
    await show(t, const FloorPlanEditorScreen(), 1);
    await t.tap(find.text('Лишний'));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Удалить стол'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.byTooltip('Удалить стол'), findsNothing);
    await t.tap(find.text('Лишний'));
    await t.pump(const Duration(milliseconds: 400));
    if (Platform.environment['SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/editor-delete.png'));
    }
    await t.tap(find.byTooltip('Удалить стол'));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Отмена'));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text('Лишний'), findsWidgets);
    await t.tap(find.byTooltip('Удалить стол'));
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.widgetWithText(FilledButton, 'Удалить'));
    for (var i = 0; i < 20; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('Лишний'), findsNothing);
    await close(t);
  });

  testWidgets('меню: добавили блюдо — плашки нет, количество на карточке растёт', (t) async {
    await show(t, MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name), 1);
    // Меню открывается карточками разделов: одно нажатие — и блюда.
    expect(find.byKey(const Key('menu-sections')), findsOneWidget);
    await t.scrollUntilVisible(find.text('Напитки и коктейли'), 200, scrollable: find.descendant(of: find.byKey(const Key('menu-sections')), matching: find.byType(Scrollable)));
    await t.pump();
    await t.tap(find.text('Напитки и коктейли'));
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('2'), findsWidgets);
    await t.tap(find.text('Капучино 300 мл'));
    for (var i = 0; i < 20; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(find.byType(SnackBar), findsNothing);
    expect(find.text('3'), findsWidgets);
    // «Назад» из блюд — снова разделы, из поиска — туда, откуда искали.
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.byKey(const Key('menu-sections')), findsOneWidget);
    await t.enterText(find.byType(TextField), 'капуч');
    await t.pump();
    expect(find.text('Капучино 300 мл'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pump();
    expect(find.byKey(const Key('menu-sections')), findsOneWidget);
    await close(t);
  });
}
