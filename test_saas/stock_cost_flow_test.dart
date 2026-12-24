// Цена закупки и ошибки склада в кассе (SaaS) на сервере данных: исправить
// цену без прихода, приход — по средней, отменить ошибочный приход, карточка
// продукта и рецепт на телефоне с крупным шрифтом.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_cost_flow_test.dart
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
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/screens/admin/inventory_item_detail_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/utils/recipe_math.dart';
import 'package:hookah_pos/widgets/cost_price.dart';
import 'package:hookah_pos/widgets/recipe_editor.dart';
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
  late final fs = FirestoreService();
  final emp = Employee(id: 'cost-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);

  void startEngine() {
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('cost'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
  }

  Future<InventoryItem> item(String id) async => InventoryItem.fromDoc(await AppScope.col('inventoryItems').doc(id).get());
  Future<List<InventoryMovement>> moves(String id) async =>
      (await AppScope.col('inventoryMovements').where('itemId', isEqualTo: id).orderBy('createdAt', descending: true).get())
          .docs
          .map(InventoryMovement.fromDoc)
          .toList();
  Future<String> add(String name, {InventoryUnit unit = InventoryUnit.kg, double qty = 10, double cost = 100}) =>
      fs.addInventoryItem(InventoryItem(id: '', name: name, unit: unit, quantity: qty, costPrice: cost));
  Future<void> receipt(InventoryItem i, double qty, double cost) => fs.adjustInventoryQuantity(
      itemId: i.id, itemName: i.name, unit: i.unit, delta: qty, type: 'receipt', employeeName: emp.name, unitCost: cost, averageCost: true);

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
  });
  tearDownAll(() => engine.dispose());

  test('приход: средняя цена той же записью, в журнале — цена партии и прежняя', () async {
    final id = await add('Молоко', unit: InventoryUnit.l, qty: 10, cost: 80);
    await receipt(await item(id), 10, 100);
    final i = await item(id);
    expect(i.quantity, 20);
    expect(i.costPrice, 90);
    final m = (await moves(id)).single;
    expect(m.unitCost, 100);
    expect((await AppScope.col('inventoryMovements').doc(m.id).get()).data()!['prevCost'], 80);
  });

  test('исправить цену: остаток цел, приход — по желанию, след в журнале', () async {
    final id = await add('Сахар', qty: 5, cost: 60);
    await receipt(await item(id), 5, 6000); // опечатка: 60,00
    expect((await item(id)).costPrice, 3030);
    final last = await fs.lastPricedReceipt(id);
    expect(last!.unitCost, 6000);
    await fs.setInventoryCost(await item(id), 60, receipt: last, employeeName: emp.name);
    final i = await item(id);
    expect(i.costPrice, 60);
    expect(i.quantity, 10);
    expect((await moves(id)).single.unitCost, 60);
    await fs.setInventoryCost(i, 61.557, employeeName: emp.name);
    expect((await item(id)).costPrice, 61.56);
    expect((await moves(id)).single.unitCost, 60, reason: 'приход не просили трогать');
    final log = (await AppScope.col('auditLog').where('action', isEqualTo: 'stock_price_changed').get())
        .docs
        .map((d) => d.data()['details'] as Map)
        .where((d) => d['itemId'] == id)
        .toList();
    expect(log.length, 2);
  });

  test('отменить приход: остаток и цена как были; второй раз и чужие строки — нет', () async {
    final id = await add('Чай', unit: InventoryUnit.g, qty: 1000, cost: 2000);
    await receipt(await item(id), 1000, 20000);
    expect((await item(id)).costPrice, 11000);
    final m = (await moves(id)).single;
    final r = await fs.cancelInventoryMovement(m, employeeName: emp.name);
    expect(r.after, 1000);
    expect(r.priceKept, isFalse);
    final i = await item(id);
    expect((i.quantity, i.costPrice), (1000, 2000));
    await expectLater(fs.cancelInventoryMovement(m, employeeName: emp.name), throwsStateError);
    expect((await item(id)).quantity, 1000);
    final list = await moves(id);
    expect(list.length, 2);
    expect(list.every((x) => !x.canCancel && !x.canFixPrice), isTrue);
    expect(list.firstWhere((x) => x.cancelOf.isNotEmpty).typeLabel, 'Отмена');
    // Цену после прихода меняли — отмена её не трогает.
    await receipt(i, 1000, 4000);
    await fs.setInventoryCost(await item(id), 2500, employeeName: emp.name);
    final again = await fs.cancelInventoryMovement((await moves(id)).firstWhere((x) => x.canCancel), employeeName: emp.name);
    expect(again.priceKept, isTrue);
    expect((await item(id)).costPrice, 2500);
  });

  test('две кассы отменяют один приход разом — остаток меняется один раз', () async {
    final id = await add('Лёд', qty: 0, cost: 10);
    await receipt(await item(id), 7, 10);
    final m = (await moves(id)).single;
    final res = await Future.wait([
      for (var i = 0; i < 4; i++) fs.cancelInventoryMovement(m, employeeName: emp.name).then((_) => true, onError: (Object _) => false),
    ]);
    expect(res.where((x) => x).length, 1);
    expect((await item(id)).quantity, 0);
  });

  test('карточка пишет только свои поля; смена единицы пересчитывает рецепт и цеха', () async {
    final flour = await add('Мука', cost: 50);
    final id = await fs.addInventoryItem(InventoryItem(
        id: '', name: 'Тесто', unit: InventoryUnit.kg, quantity: 2, costPrice: 90, recipeOutput: 10,
        recipe: [MenuItemComponent(inventoryItemId: flour, weight: 5, weightUnit: InventoryUnit.kg)]));
    await AppScope.col('inventoryItems').doc(id).update({'zones': {'kitchen': 0.5}});
    final opened = await item(id);
    // Пока форма открыта, другая касса поменяла цену.
    await fs.setInventoryCost(opened, 120, employeeName: emp.name);
    await fs.updateInventoryItem(opened.copyWith(name: 'Тесто дрожжевое', unit: InventoryUnit.g),
        only: const {'name', 'category', 'unit', 'minQuantity', 'note', 'gtin'});
    final i = await item(id);
    expect(i.name, 'Тесто дрожжевое');
    expect(i.costPrice, 120, reason: 'чужая правка цены не затёрта');
    expect((i.quantity, i.recipeOutput, i.zones['kitchen']), (2000, 10000, 500));
    expect(preparedCostPrice(i, {flour: await item(flour)}), 25, reason: 'себестоимость прежняя: 5 кг × 50 / 10 кг');
  });

  test('стоп-лист: пришёл один продукт, второго нет — блюдо ждёт', () async {
    final a = await add('Рис', qty: 0), b = await add('Лосось', qty: 0);
    MenuItemComponent c(String id) => MenuItemComponent(inventoryItemId: id, weight: 100, weightUnit: InventoryUnit.g);
    final dish = AppScope.col('menuItems').doc('cost-roll');
    await dish.set({...MenuItem(id: 'cost-roll', categoryId: 'c', name: 'Ролл', price: 500, components: [c(a), c(b)]).toMap(), 'available': false, 'autoStoppedBy': a});
    await receipt(await item(a), 5, 100);
    var d = (await dish.get()).data()!;
    expect((d['available'], d['autoStoppedBy']), (false, b));
    await receipt(await item(b), 5, 1500);
    d = (await dish.get()).data()!;
    expect((d['available'], d['autoStoppedBy']), (true, null));
  });

  test('чего не хватает для себестоимости: продукты внутри заготовки', () {
    final stock = {
      'm': InventoryItem(id: 'm', name: 'Молоко', unit: InventoryUnit.l, costPrice: 80),
      'z': InventoryItem(id: 'z', name: 'Соль', unit: InventoryUnit.kg),
      's': InventoryItem(id: 's', name: 'Соус', unit: InventoryUnit.l, recipeOutput: 1, recipe: [
        MenuItemComponent(inventoryItemId: 'm', weight: 1, weightUnit: InventoryUnit.l),
        MenuItemComponent(inventoryItemId: 'z', weight: 5, weightUnit: InventoryUnit.g),
      ]),
    };
    final lines = [MenuItemComponent(inventoryItemId: 's', weight: 50, weightUnit: InventoryUnit.ml)];
    expect(missingCostItems(lines, stock).map((i) => i.name), ['Соль']);
    expect(missingCostItems(lines, {...stock, 'z': stock['z']!.copyWith(costPrice: 40)}), isEmpty);
  });

  // ------------------------------------------------------------- экраны
  final shots = Platform.environment['SHOTS'] ?? '';

  Future<void> settle(WidgetTester t, [int n = 25]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> shot(WidgetTester t, String name) async {
    if (shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$shots/$name.png'));
  }

  Future<void> show(WidgetTester t, Widget child, {Size size = const Size(390, 844), double scale = 1}) async {
    await t.runAsync(() async {
      engine.dispose();
      startEngine();
      await AppScope.col('inventoryItems').get();
    });
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.current,
      builder: (c, w) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
      home: child,
    ));
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await settle(t, 6);
    await t.runAsync(() async => engine.dispose());
    await t.pump(const Duration(seconds: 30));
    t.view.reset();
  }

  /// База обновилась — экран пишет сам, ждём результата.
  Future<void> until(WidgetTester t, Future<bool> Function() ok, String what) async {
    for (var i = 0; i < 80; i++) {
      var done = false;
      await t.runAsync(() async => done = await ok());
      await t.pump(const Duration(milliseconds: 60));
      if (done) return;
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    }
    fail('не дождались: $what');
  }

  testWidgets('карточка продукта: цена видна и правится одним нажатием', (t) async {
    late String id;
    await t.runAsync(() async {
      startEngine();
      id = await add('Масло сливочное 82,5 %', qty: 4, cost: 0);
      await receipt(await item(id), 6, 900);
      await fs.adjustInventoryQuantity(
          itemId: id, itemName: 'Масло', unit: InventoryUnit.kg, delta: -0.2, type: 'writeoff', employeeName: emp.name, reason: 'Продажа: Стол 4');
    });
    await show(t, InventoryItemDetailScreen(itemId: id, employee: emp));
    Finder price(String v) => find.descendant(of: find.byKey(const Key('inv-cost-card')), matching: find.text(v));
    expect(price('900 ₽/кг'), findsOneWidget);
    expect(t.getSize(find.byKey(const Key('inv-cost-edit'))).height, inInclusiveRange(48, 56), reason: 'одной строкой, но палец попадает');
    expect(find.textContaining('Приход · +6 кг'), findsOneWidget);
    expect(find.textContaining('900 ₽/кг'), findsNWidgets(2), reason: 'в карточке и у прихода');
    expect(find.textContaining('Списание · '), findsNothing, reason: 'продажи скрыты');
    await shot(t, 'cost-card');
    await t.tap(find.byKey(const Key('inv-cost-edit')));
    await settle(t, 8);
    expect(find.textContaining('Ошибка была в приходе'), findsOneWidget);
    await shot(t, 'cost-dialog');
    await t.enterText(find.byKey(const Key('cost-price-field')), 'дорого');
    await t.tap(find.byKey(const Key('cost-price-save')));
    await t.pump();
    expect(find.text('Впишите цену числом'), findsOneWidget);
    await t.enterText(find.byKey(const Key('cost-price-field')), '950,5');
    await t.tap(find.byKey(const Key('cost-price-fix-receipt')));
    await t.tap(find.byKey(const Key('cost-price-save')));
    await until(t, () async => (await item(id)).costPrice == 950.5, 'цена в базе');
    await settle(t, 8);
    expect(price('950,5 ₽/кг'), findsOneWidget);
    await until(t, () async => (await moves(id)).firstWhere((m) => m.type == 'receipt').unitCost == 950.5, 'цена прихода');
    await close(t);
  });

  testWidgets('карточка продукта 360×640 ×1,6 — ничего не вылезает', (t) async {
    late String id;
    await t.runAsync(() async {
      startEngine();
      id = await add('Масло сливочное традиционное 82,5 % «Деревенское»', qty: 4, cost: 0);
      await receipt(await item(id), 6, 1234.56);
    });
    await show(t, InventoryItemDetailScreen(itemId: id, employee: emp), size: const Size(360, 640), scale: 1.6);
    expect(t.takeException(), isNull);
    await shot(t, 'cost-row-360');
    await t.scrollUntilVisible(find.byIcon(Icons.more_vert), 150, scrollable: find.byType(Scrollable).first);
    await t.ensureVisible(find.byIcon(Icons.more_vert));
    await settle(t, 3);
    await t.tap(find.byIcon(Icons.more_vert));
    await settle(t, 8);
    expect(find.text('Исправить цену прихода'), findsOneWidget);
    expect(find.text('Отменить'), findsOneWidget);
    await t.tap(find.text('Исправить цену прихода'));
    await settle(t, 8);
    expect(t.takeException(), isNull);
    expect(find.text('Поставить и текущей ценой закупки'), findsOneWidget);
    await shot(t, 'fix-360');
    await close(t);
  });

  for (final (size, scale) in [(const Size(360, 640), 1.3), (const Size(390, 844), 1.6), (const Size(1024, 600), 1.0)]) {
    testWidgets('рецепт ${size.width.toInt()}×${size.height.toInt()} ×$scale: цена продукта в строке, чего не хватает — кнопками', (t) async {
      late String salt, milk;
      await t.runAsync(() async {
        startEngine();
        salt = await add('Соль морская крупного помола', qty: 3, cost: 0);
        milk = await add('Молоко безлактозное 3,2 %', unit: InventoryUnit.l, cost: 82.5);
      });
      await show(
          t,
          Builder(
            builder: (c) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () => openRecipeEditor(c, title: 'Капучино', price: 250, lines: [
                    MenuItemComponent(inventoryItemId: milk, weight: 150, weightUnit: InventoryUnit.ml),
                    MenuItemComponent(inventoryItemId: salt, weight: 2, weightUnit: InventoryUnit.g),
                  ]),
                  child: const Text('открыть'),
                ),
              ),
            ),
          ),
          size: size,
          scale: scale);
      await t.tap(find.text('открыть'));
      await settle(t, 14);
      expect(t.takeException(), isNull);
      expect(find.text('82,5 ₽/л'), findsOneWidget);
      expect(find.widgetWithText(CostPriceButton, 'нет цены'), findsOneWidget);
      await shot(t, 'recipe-${size.width.toInt()}');
      final chip = find.widgetWithText(ActionChip, 'Соль морская крупного помола');
      await t.scrollUntilVisible(chip, 120, scrollable: find.byType(Scrollable).first);
      await t.ensureVisible(chip);
      await settle(t);
      await t.tap(chip);
      await settle(t, 8);
      expect(t.takeException(), isNull);
      await t.enterText(find.byKey(const Key('cost-price-field')), '40');
      await t.tap(find.byKey(const Key('cost-price-save')));
      await until(t, () async => (await item(salt)).costPrice == 40, 'цена соли');
      await settle(t, 10);
      expect(find.text('Себестоимость'), findsOneWidget, reason: 'посчиталась сразу');
      expect(find.text('Прибыль'), findsOneWidget);
      expect(t.takeException(), isNull);
      await close(t);
    });
  }
}
