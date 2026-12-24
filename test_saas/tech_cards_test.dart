// Склад → «Техкарты» (SaaS): сводка, фильтры, готовые товары привязываются
// одной кнопкой, редактор с итогом внизу и «Скопировать из другого блюда».
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/tech_cards_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member, invalid_use_of_protected_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/screens/admin/recipes_tab.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _shots = Platform.environment['SHOTS'] ?? '';


void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late LocalFirestore db;
  final ids = <String, String>{};

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('shome'), auth: _TestAuth());
    engine.start();
    db = LocalFirestore(engine);
    AppDb.debugUse(db, engine: engine);
    AppScope.enterTenant('tenantA');
    for (final (f, files) in [
      ('Onest', ['Onest-Regular', 'Onest-Medium', 'Onest-SemiBold', 'Onest-Bold']),
      ('CormorantGaramond', ['CormorantGaramond-SemiBold']),
    ]) {
      final l = FontLoader(f);
      for (final n in files) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$n.ttf').readAsBytesSync())));
      }
      await l.load();
    }
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    // Чистый склад: стенд общий с другими файлами.
    for (final c in ['inventoryItems', 'inventoryMovements', 'menuItems']) {
      for (final d in (await db.collection('tenants/tenantA/$c').get(const GetOptions(source: Source.server))).docs) {
        await d.reference.delete();
      }
    }
    final fs = FirestoreService();
    Future<String> put(String name, InventoryUnit u, double q, double cost) =>
        fs.addInventoryItem(InventoryItem(id: '', name: name, category: '', unit: u, quantity: q, costPrice: cost));
    final beans = await put('Кофе в зёрнах', InventoryUnit.kg, 2, 1890);
    final milk = await put('Молоко 3,2 %', InventoryUnit.l, 6, 89);
    ids['cola'] = await put('Coca-Cola 0,33', InventoryUnit.pcs, 48, 62);
    await put('Вода без газа 0,5 л', InventoryUnit.pcs, 24, 28);
    final beef = await put('Говядина вырезка', InventoryUnit.kg, 0.1, 1450);
    for (final d in (await db.collection('tenants/tenantA/menuCategories').get(const GetOptions(source: Source.server))).docs) {
      await d.reference.delete();
    }
    for (final (n, id, name) in [(1, 'tc-c', 'Кофе'), (2, 'tc-k', 'Кухня'), (3, 'tc-b', 'Напитки')]) {
      await AppScope.col('menuCategories').doc(id).set({'name': name, 'order': n});
    }
    MenuItemComponent l(String id, double w, InventoryUnit u, [double loss = 0]) =>
        MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u, lossPercent: loss);
    for (final m in [
      MenuItem(id: 'tc-1', categoryId: 'tc-c', name: 'Капучино', price: 250, components: [l(beans, 18, InventoryUnit.g), l(milk, 150, InventoryUnit.ml)]),
      MenuItem(id: 'tc-2', categoryId: 'tc-c', name: 'Латте на овсяном молоке с сиропом', price: 320),
      MenuItem(id: 'tc-3', categoryId: 'tc-k', name: 'Стейк', price: 690, components: [l(beef, 220, InventoryUnit.g, 12)]),
      MenuItem(id: 'tc-4', categoryId: 'tc-b', name: 'Кола 0,33', price: 180),
      MenuItem(id: 'tc-5', categoryId: 'tc-b', name: 'Вода без газа', price: 120),
      MenuItem(id: 'tc-6', categoryId: 'tc-b', name: 'Кола 0,5', price: 240),
    ]) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
  });
  tearDownAll(() => engine.dispose());

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what');
  }

  Future<void> show(WidgetTester t, Widget w, {Size size = const Size(390, 844), double scale = 1, bool dark = true}) async {
    await t.binding.setSurfaceSize(size);
    addTearDown(() => t.binding.setSurfaceSize(null));
    AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
    addTearDown(() => AppColors.palette = AppPalette.dark);
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: w,
    ));
    await t.pump();
  }

  /// Экран закрыт: подписки отпускают базу через несколько секунд.
  Future<void> close(WidgetTester t) async {
    expect(t.takeException(), isNull);
    await closeScreen(t);
  }

  Future<void> shot(WidgetTester t, String name) async {
    await t.pump(const Duration(milliseconds: 500));
    if (_shots.isEmpty) return;
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
  }


  Widget tab() => Scaffold(appBar: AppBar(title: const Text('Склад')), body: const RecipesTab());
  Future<Map<String, dynamic>> dish(WidgetTester t, String id) async => (await t.runAsync(() async =>
      (await db.doc('tenants/tenantA/menuItems/$id').get(const GetOptions(source: Source.server))).data()!))!;
  Future<void> calm(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('сводка, привязка товаров, новая техкарта копией', (t) async {
    await show(t, tab());
    await wait(t, () => find.text('Капучино').evaluate().isNotEmpty, 'меню');
    expect(find.textContaining('2 из 6', findRichText: true), findsOneWidget);
    expect(find.text('Готовые товары: касса узнала 2'), findsOneWidget, reason: 'Кола 0,5 — другой объём, не предлагаем');
    expect(find.text('Без техкарты · 4'), findsOneWidget);
    await shot(t, 'tech-list');

    await t.tap(find.text('Привязать'));
    await calm(t);
    await shot(t, 'tech-guess');
    await t.tap(find.text('Привязать 2'));
    await wait(t, () => find.textContaining('4 из 6', findRichText: true).evaluate().isNotEmpty, 'привязались');
    final cola = await dish(t, 'tc-4');
    expect([(cola['components'] as List).single['inventoryItemId'], (cola['components'] as List).single['weight']], [ids['cola'], 1]);

    await t.ensureVisible(find.text('Латте на овсяном молоке с сиропом'));
    await calm(t);
    await t.tap(find.text('Латте на овсяном молоке с сиропом'));
    await calm(t);
    await shot(t, 'tech-empty');
    await t.tap(find.text('Скопировать из другого блюда'));
    await wait(t, () => find.text('Скопировать техкарту').evaluate().isNotEmpty, 'список блюд');
    await calm(t);
    await t.tap(find.text('Капучино').last);
    await calm(t);
    expect(find.text('Фудкост'), findsOneWidget);
    await shot(t, 'tech-edit');
    // «Назад» с несохранённым — спрашиваем.
    await t.tap(find.byType(CloseButton).evaluate().isNotEmpty ? find.byType(CloseButton) : find.byType(BackButton));
    await calm(t);
    expect(find.text('Выйти без сохранения?'), findsOneWidget);
    await t.tap(find.text('Остаться'));
    await calm(t);
    // Убрали строку — «Вернуть».
    await t.tap(find.byTooltip('Убрать из техкарты').first);
    await calm(t);
    expect(find.byTooltip('Убрать из техкарты'), findsOneWidget);
    await t.tap(find.text('Вернуть'));
    await calm(t);
    expect(find.byTooltip('Убрать из техкарты'), findsNWidgets(2));
    await t.tap(find.text('Сохранить'));
    await wait(t, () => find.text('Техкарта «Латте на овсяном молоке с сиропом» сохранена').evaluate().isNotEmpty, 'сохранилась');
    expect(((await dish(t, 'tc-2'))['components'] as List).length, 2);
    await close(t);
  });

  for (final (name, size, scale, dark) in [
    ('узкий', const Size(360, 640), 1.6, true),
    ('светлая', const Size(390, 844), 1.0, false),
    ('моноблок', const Size(1366, 768), 1.0, true),
  ]) {
    testWidgets('без переполнений: $name', (t) async {
      await show(t, tab(), size: size, scale: scale, dark: dark);
      await wait(t, () => find.byType(LinearProgressIndicator).evaluate().isNotEmpty, 'меню');
      expect(t.takeException(), isNull);
      await shot(t, 'tech-$name');
      await t.scrollUntilVisible(find.text('Капучино'), 150,
          scrollable: find.descendant(of: find.byKey(const PageStorageKey('tech-cards')), matching: find.byType(Scrollable)).first);
      await t.ensureVisible(find.text('Капучино'));
      await calm(t);
      await t.tap(find.text('Капучино'));
      await calm(t);
      expect(t.takeException(), isNull);
      await shot(t, 'tech-edit-$name');
      await close(t);
    });
  }
}
