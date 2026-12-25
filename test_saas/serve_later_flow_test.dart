// «Подать позже» в счёте стола: отложили, подали; у кальяна кнопки нет.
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
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/kitchen_print.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/utils/kitchen_mode.dart';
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
  final emp = Employee(id: 'ltr-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('ltr'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('ltr-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('ltr-mix').set({'name': 'Миксы', 'kind': 'hookah', 'order': 2});
    final items = [
      MenuItem(id: 'ltr-1', categoryId: 'ltr-hot', name: 'Стейк рибай с овощами гриль', price: 2890),
      MenuItem(id: 'ltr-2', categoryId: 'ltr-hot', name: 'Чизкейк', price: 390),
      MenuItem(id: 'ltr-3', categoryId: 'ltr-mix', name: 'Кальян счастья', price: 1000),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    table = TableModel(id: 'ltr-t', name: 'Веранда 12', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 4);
    for (final m in items) {
      await fs.addOrderItem(id, m);
    }
    session = await fs.sessionStream(id).where((s) => s != null && s.orderItems.length >= 3).map((s) => s!).first.timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());

  Future<void> show(WidgetTester t, Widget screen, double scale) async {
    t.view.physicalSize = const Size(390, 844);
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

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 25; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
  }

  for (final (scale, dark) in [(1.0, true), (1.6, false)]) {
    testWidgets('подать позже, шрифт ×$scale', (t) async {
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      final dir = Platform.environment['SHOTS'] ?? '';
      Future<void> shot(String n) async {
        if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/later_${n}_$scale.png'));
      }

      Future<void> press(Finder f) async {
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 300));
        await t.tap(f);
        await settle(t);
      }

      await show(t, TableDetailScreen(table: table, employee: emp, sessionId: session.id), scale);
      await t.scrollUntilVisible(find.text('Кальян счастья'), 200, scrollable: find.byType(Scrollable).first);
      await settle(t);
      expect(find.textContaining(RegExp('[Кк]урс')), findsNothing);
      expect(find.text('подать позже'), findsNWidgets(2), reason: 'у двух блюд; у кальяна кнопки нет');
      await press(find.text('подать позже').first);
      expect(find.text('подадим позже'), findsOneWidget);
      expect(find.text('Подать позже · 1 шт.'), findsOneWidget);
      await press(find.text('подать позже'));
      await press(find.text('подадим позже').last);
      expect(find.text('3-я подача'), findsOneWidget);
      expect(find.text('потом: 3-я подача'), findsOneWidget);
      await t.ensureVisible(find.text('Готовить'));
      await t.pump(const Duration(milliseconds: 300));
      await shot('held');
      await press(find.text('Готовить'));
      expect(find.text('Отправлено — уже готовят'), findsOneWidget);
      expect(find.text('3-я подача · 1 шт.'), findsOneWidget);
      // Ещё не взяли в работу — можно отложить снова; возвращаем всё «сразу».
      await press(find.text('Готовить'));
      expect(find.text('подать позже'), findsNWidgets(2));
      expect(find.text('Готовить'), findsNothing);
      await closeScreen(t);
    });
  }

  testWidgets('«Готовить» печатает бегунок на отложенное, а новое ждёт кнопки', (t) async {
    final paper = <int>[];
    final printer = (await t.runAsync(() => ServerSocket.bind('127.0.0.1', 9100)))!;
    printer.listen((c) => c.listen(paper.addAll, onError: (_) {}));
    printKitchenTickets = true;
    kitchenByButton = true;
    kitchenPrinterIp = '127.0.0.1';
    addTearDown(() {
      printer.close();
      printKitchenTickets = false;
      kitchenPrinterIp = '';
    });
    final fs = FirestoreService();
    final id = (await t.runAsync(() async {
      final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
      for (final (i, n) in ['Борщ', 'Стейк'].indexed) {
        await fs.addOrderItem(id, MenuItem(id: 'ltr-${i + 1}', categoryId: 'ltr-hot', name: n, price: 500));
      }
      return id;
    }))!;
    await show(t, TableDetailScreen(table: table, employee: emp, sessionId: id), 1);
    await t.scrollUntilVisible(find.text('Стейк'), 200, scrollable: find.byType(Scrollable).first);
    await settle(t);
    Future<void> press(Finder f) async {
      await t.ensureVisible(f);
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(f);
      await settle(t);
    }

    await press(find.text('подать позже').last);
    expect(paper, isEmpty);
    await press(find.text('Готовить'));
    await settle(t);
    expect(paper, isNotEmpty, reason: 'кухня без экрана узнаёт о блюде только с бумаги');
    final s = (await t.runAsync(() => fs.sessionStream(id).firstWhere((s) => s!.orderItems.any((i) => i.sent > 0)).timeout(const Duration(seconds: 8))))!;
    expect(s.orderItems.firstWhere((i) => i.name == 'Стейк').unsent, 0, reason: 'бегунок напечатан');
    expect(s.orderItems.firstWhere((i) => i.name == 'Борщ').draft, 1, reason: 'новое ждёт «На кухню»');
    await closeScreen(t);
  });

  testWidgets('принтер кухни молчал: «Напечатать ещё раз» допечатывает один раз', (t) async {
    printKitchenTickets = true;
    kitchenByButton = true;
    kitchenPrinterIp = '127.0.0.1'; // принтера ещё нет — соединение не примут
    addTearDown(() {
      printKitchenTickets = false;
      kitchenPrinterIp = '';
    });
    final fs = FirestoreService();
    final other = TableModel(id: 'ltr-t2', name: 'Веранда 13', x: 0.6, y: 0.4);
    final id = (await t.runAsync(() async {
      await fs.addTable(other);
      final id = await fs.openSession(table: other, employeeName: emp.name, guests: 2);
      await fs.addOrderItem(id, MenuItem(id: 'ltr-1', categoryId: 'ltr-hot', name: 'Борщ', price: 500));
      return id;
    }))!;
    await show(t, TableDetailScreen(table: other, employee: emp, sessionId: id), 1);
    await t.scrollUntilVisible(find.text('На кухню'), 200, scrollable: find.byType(Scrollable).first);
    await settle(t);
    await t.tap(find.text('На кухню'));
    await settle(t);
    expect(find.textContaining('Не напечаталось'), findsWidgets);
    final paper = <int>[];
    var jobs = 0;
    final printer = (await t.runAsync(() => ServerSocket.bind('127.0.0.1', 9100)))!;
    addTearDown(printer.close);
    printer.listen((c) {
      jobs++;
      c.listen(paper.addAll, onError: (_) {});
    });
    await t.tap(find.text('Что делать'));
    await settle(t);
    await t.tap(find.text('Напечатать ещё раз'));
    await settle(t);
    await settle(t);
    expect(paper, isNotEmpty);
    expect(jobs, 1);
    await t.runAsync(() => reprintSlips(id));
    expect(jobs, 1, reason: 'напечатанное второй раз не выходит');
    await closeScreen(t);
  });
}
