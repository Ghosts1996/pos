// Редактор меню: «открыл и сохранил» ничего не меняет (копейки, выход порции),
// опечатка в цене — понятная ошибка, а не 0 ₽, снятая галочка снимается.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/menu_item_edit_test.dart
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
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/discount_card.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/screens/admin/discount_cards_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/screens/admin/menu_editor_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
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

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('edt'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    await AppScope.col('menuCategories').doc('edt-hot').set({'name': 'Горячие блюда и закуски', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('edt-bar').set({'name': 'Напитки у бара', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'edt-k', categoryId: 'edt-bar', name: 'Эспрессо с копейками', price: 99.5, weight: 40, weightUnit: InventoryUnit.ml),
      MenuItem(
          id: 'edt-c',
          categoryId: 'edt-bar',
          name: 'Боул с техкартой',
          price: 450,
          weight: 180,
          components: [MenuItemComponent(inventoryItemId: 'x', weight: 50, weightUnit: InventoryUnit.g)]),
      MenuItem(id: 'edt-h', categoryId: 'edt-bar', name: 'Приставка на час', price: 500, hourly: true),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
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

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(hours: 2)); // таймеры служб — дождаться
  }

  Future<void> wait(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<Map<String, dynamic>> stored(WidgetTester t, String id) async =>
      (await t.runAsync(() async => (await AppScope.col('menuItems').doc(id).get()).data()))!;

  Future<void> edit(WidgetTester t, String name) async {
    if (find.text(name).evaluate().isEmpty) {
      await t.tap(find.text('Напитки у бара'));
      await wait(t);
    }
    await t.ensureVisible(find.text(name));
    await t.tap(find.text(name));
    await wait(t);
    expect(find.text('Редактировать'), findsOneWidget);
  }

  Finder field(String label) => find.byWidgetPredicate((w) => w is TextField && (w.decoration?.labelText ?? '').startsWith(label));

  testWidgets('открыл и сохранил — цена с копейками, выход и почасовая на месте', (t) async {
    await show(t, const MenuEditorScreen(), 1);
    for (final name in ['Эспрессо с копейками', 'Боул с техкартой', 'Приставка на час']) {
      await edit(t, name);
      await t.tap(find.text('Сохранить'));
      await wait(t);
      expect(find.text('Редактировать'), findsNothing);
    }
    final k = await stored(t, 'edt-k'), c = await stored(t, 'edt-c'), h = await stored(t, 'edt-h');
    expect([k['price'], k['weight']], [99.5, 40]);
    expect([c['price'], c['weight'], (c['components'] as List).length], [450, 180, 1]);
    expect([h['price'], h['hourly']], [500, true]);
    await close(t);
  });

  testWidgets('опечатка в цене и минус — ошибка, цена прежняя; потом исправили', (t) async {
    await show(t, const MenuEditorScreen(), 1);
    await edit(t, 'Эспрессо с копейками');
    for (final bad in ['350р', '-350', '1.200,50']) {
      await t.enterText(field('Цена'), bad);
      await t.tap(find.text('Сохранить'));
      await wait(t);
      expect(find.textContaining('Только число'), findsOneWidget, reason: bad);
    }
    expect((await stored(t, 'edt-k'))['price'], 99.5);
    await t.enterText(field('Цена'), '120,90');
    await t.tap(find.text('Сохранить'));
    await wait(t);
    expect((await stored(t, 'edt-k'))['price'], 120.9);
    await close(t);
  });

  test('рецепт из склада не стирает граммовку, которую видит гость', () async {
    final fs = FirestoreService();
    Future<Map<String, dynamic>> item(String id) async => (await AppScope.col('menuItems').doc(id).get()).data()!;
    // Составное блюдо: 180 г в меню у гостя.
    await fs.updateMenuItemRecipe('edt-c', [MenuItemComponent(inventoryItemId: 'x', weight: 70, weightUnit: InventoryUnit.g)], 2);
    var m = await item('edt-c');
    expect([m['weight'], m['recipePortions'], (m['components'] as List).single['weight']], [180, 2, 70]);
    // Привязка к одному продукту стала рецептом: списывает только рецепт.
    final ref = AppScope.col('menuItems').doc('edt-link');
    await ref.set(MenuItem(id: 'edt-link', categoryId: 'edt-bar', name: 'Джин 50 мл', price: 350, inventoryItemId: 'gin', weight: 50, weightUnit: InventoryUnit.ml).toMap());
    await fs.updateMenuItemRecipe('edt-link', [MenuItemComponent(inventoryItemId: 'gin', weight: 40, weightUnit: InventoryUnit.ml)], 1);
    m = await item('edt-link');
    expect([m['weight'], m['inventoryItemId']], [50, '']);
    expect(MenuItem.fromMap({'id': 'edt-link', ...m}).perPortion.single.weight, 40);
    await fs.updateMenuItemRecipe('edt-link', const [], 1);
    expect(MenuItem.fromMap({'id': 'edt-link', ...await item('edt-link')}).hasAnyInventoryLink, isFalse, reason: 'пустой рецепт — склад не списывает');
    await ref.delete();
    await fs.updateMenuItemRecipe('edt-c', [MenuItemComponent(inventoryItemId: 'x', weight: 50, weightUnit: InventoryUnit.g)], 1);
  });

  test('сняли «Почасовая оплата» — в базе её больше нет', () async {
    final ref = AppScope.col('menuItems').doc('edt-h');
    final item = MenuItem.fromDoc(await ref.get());
    await FirestoreService().updateMenuItem(item.copyWith(hourly: false));
    expect((await ref.get()).data()!.containsKey('hourly'), isFalse);
  });

  testWidgets('склад: опечатка в цене закупки — ошибка, а не ноль', (t) async {
    await show(t, InventoryScreen(employee: Employee(id: 'edt-a', name: 'Анна', pinCode: '1111', role: 'admin')), 1);
    await t.tap(find.byType(FloatingActionButton).first);
    await wait(t);
    expect(find.text('Новая позиция склада'), findsOneWidget);
    await t.tap(find.text('Сохранить'));
    await wait(t);
    expect(find.text('Укажите название'), findsOneWidget);
    // Своё название на каждый прогон: сервер данных живёт дольше одного теста.
    final milk = 'Молоко edt ${DateTime.now().microsecondsSinceEpoch}';
    await t.enterText(field('Название'), milk);
    await t.enterText(field('Цена закупки'), '120р');
    await t.tap(find.text('Сохранить'));
    await wait(t);
    expect(find.textContaining('Только число'), findsOneWidget);
    await t.enterText(field('Цена закупки'), '120,5');
    await t.tap(find.text('Сохранить'));
    await wait(t);
    expect(find.text('Новая позиция склада'), findsNothing);
    final q = await t.runAsync(() => AppScope.col('inventoryItems').where('name', isEqualTo: milk).get());
    expect(q!.docs.single.data()['costPrice'], 120.5);
    await close(t);
  });

  testWidgets('карта гостя: 7,5 % не округляется, 150 % не принимается', (t) async {
    final no = 'edt-${DateTime.now().microsecondsSinceEpoch}';
    await t.runAsync(() => FirestoreService().addDiscountCard(
        DiscountCard(id: '', cardNumber: no, guestName: 'Гость', discountPercent: 7.5)));
    await show(t, const DiscountCardsScreen(), 1);
    await t.tap(find.textContaining(no).first);
    await wait(t);
    await t.enterText(field('Скидка'), '150');
    await t.tap(find.text('Сохранить'));
    await wait(t);
    expect(find.text('Число от 0 до 100'), findsOneWidget);
    await t.tap(find.text('Отмена'));
    await wait(t);
    await t.tap(find.textContaining(no).first);
    await wait(t);
    await t.tap(find.text('Сохранить'));
    await wait(t);
    final q = await t.runAsync(() => AppScope.col('discountCards').where('cardNumber', isEqualTo: no).get());
    expect(q!.docs.single.data()['discountPercent'], 7.5);
    await close(t);
  });
}
