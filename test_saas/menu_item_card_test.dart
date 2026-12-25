// Карточка блюда в кассе: цена за порцию, килограмм и час, привязка к складу с
// подсказкой, «В чеке это», бонус в рублях и процентах, название в чеке.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/menu_item_card_test.dart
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
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/screens/admin/menu_item_editor.dart';
import 'package:hookah_pos/services/ai/ai_agents.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/hourly.dart';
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

const _snacks = 'crd-snacks', _pub = 'crd-pub', _lounge = 'crd-lounge';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  final cats = {
    _snacks: MenuCategory(id: _snacks, name: 'Закуски к пиву', order: 1, kind: 'kitchen'),
    _pub: MenuCategory(id: _pub, name: 'Напитки', order: 2, kind: 'bar'),
    _lounge: MenuCategory(id: _lounge, name: 'Лаунж', order: 3, kind: 'hookah'),
  };

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    for (final (family, files) in const [
      ('Onest', ['Onest-Regular', 'Onest-Medium', 'Onest-SemiBold', 'Onest-Bold']),
    ]) {
      final l = FontLoader(family);
      for (final w in files) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$w.ttf').readAsBytesSync())));
      }
      await l.load();
    }
    final icons = File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('crd'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    HourlySettings.apply({'enabled': true});
    for (final c in cats.values) {
      await AppScope.col('menuCategories').doc(c.id).set(c.toMap());
    }
    final stock = [
      InventoryItem(id: 'crd-nuts', name: 'Орешки солёные в панировке', category: 'Снеки', unit: InventoryUnit.kg, quantity: 2.4, costPrice: 640),
      InventoryItem(id: 'crd-cola', name: 'Coca-Cola 0,33 ж/б', category: 'Напитки', unit: InventoryUnit.pcs, quantity: 24, costPrice: 58, isMarked: true),
      InventoryItem(id: 'crd-cola1', name: 'Coca-Cola 1 л', category: 'Напитки', unit: InventoryUnit.l, quantity: 12),
      InventoryItem(id: 'crd-beef', name: 'Говядина', category: 'Мясо', unit: InventoryUnit.kg, quantity: 6, costPrice: 900),
    ];
    for (final i in stock) {
      await AppScope.col('inventoryItems').doc(i.id).set(i.toMap());
    }
    final items = [
      MenuItem(id: 'crd-1', categoryId: _snacks, name: 'Орешки', price: 150, description: 'орешки в панировке'),
      MenuItem(id: 'crd-2', categoryId: _snacks, name: 'Стейк', price: 1200.5, weight: 300, staffBonus: 50, components: [
        MenuItemComponent(inventoryItemId: 'crd-beef', weight: 350, weightUnit: InventoryUnit.g),
      ]),
      MenuItem(id: 'crd-3', categoryId: _snacks, name: 'Сыр на вес', price: 1800, byWeight: true),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
  });
  tearDownAll(() => engine.dispose());

  Future<void> wait(WidgetTester t, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// Экран открывается поверх пустого — как из списка меню.
  Future<void> open(WidgetTester t, MenuItemEditorScreen screen, {Size size = const Size(390, 844), double scale = 1}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(() {
      t.view.reset();
      t.platformDispatcher.clearTextScaleFactorTestValue();
    });
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.current,
      home: Builder(
        builder: (c) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.of(c).push(MaterialPageRoute<bool>(builder: (_) => screen)),
              child: const Text('меню'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('меню'));
    await wait(t, 18);
  }

  Future<void> close(WidgetTester t) async {
    await closeScreen(t);
  }

  Future<MenuItem> item(WidgetTester t, String id) async =>
      (await t.runAsync(() async => MenuItem.fromDoc(await AppScope.col('menuItems').doc(id).get())))!;
  Future<MenuItem> byName(WidgetTester t, String name) async => (await t.runAsync(() async => MenuItem.fromDoc(
      (await AppScope.col('menuItems').where('name', isEqualTo: name).get()).docs.single)))!;

  Finder field(String label) => find.byWidgetPredicate((w) => w is TextField && (w.decoration?.labelText ?? '').startsWith(label));
  Finder choice(String label) => find.byKey(ValueKey('choice-$label'));

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(f);
    await wait(t, 8);
  }

  /// Нажали «Сохранить» — ждём, пока карточка закроется сама.
  Future<void> save(WidgetTester t, {String button = 'Сохранить'}) async {
    await tap(t, find.text(button));
    for (var i = 0; i < 60 && find.byType(MenuItemEditorScreen).evaluate().isNotEmpty; i++) {
      await wait(t, 2);
    }
    expect(find.byType(MenuItemEditorScreen), findsNothing, reason: 'карточка сохранилась и закрылась');
  }

  Future<void> type(WidgetTester t, Finder f, String text) async {
    await t.ensureVisible(f);
    await t.enterText(f, text);
    await wait(t, 3);
  }

  Future<void> shot(WidgetTester t, String name) async {
    final dir = Platform.environment['SHOTS'];
    if (dir != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/$name.png'));
  }

  testWidgets('склад сам подсказал продукт: привязали, вписали граммы, фудкост посчитан', (t) async {
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-1'), category: cats[_snacks]!));
    await shot(t, 'card-1');
    expect(find.textContaining('На складе есть «Орешки солёные в панировке»'), findsOneWidget);
    await tap(t, find.text('Привязать'));
    // Продукт в килограммах — порцию пишем в граммах.
    await type(t, field('Списывать за порцию'), '50');
    expect(find.text('Остатка хватит на 48 порций'), findsOneWidget);
    expect(find.textContaining('фудкост 21 %', findRichText: true), findsOneWidget);
    await shot(t, 'card-1-linked');
    await save(t);
    final m = await item(t, 'crd-1');
    expect([m.inventoryItemId, m.weight, m.weightUnit], ['crd-nuts', 50, InventoryUnit.g]);
    expect(m.description, 'орешки в панировке');
    await close(t);
  });

  testWidgets('бонус: рубли и проценты — что-то одно, пример суммы на экране', (t) async {
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-2'), category: cats[_snacks]!));
    expect(find.textContaining('За каждую порцию — 50 ₽'), findsOneWidget);
    await tap(t, choice('В процентах'));
    await type(t, field('Процент от продажи'), '150');
    await tap(t, find.text('Сохранить'));
    expect(find.text('Не больше 100 %'), findsOneWidget);
    await type(t, field('Процент от продажи'), '5');
    expect(find.textContaining('С продажи за 1 200,50 ₽ — 60,03 ₽'), findsOneWidget);
    await shot(t, 'card-2-bonus');
    await save(t);
    var m = await item(t, 'crd-2');
    expect([m.staffBonus, m.staffBonusPct], [0, 5]);
    // Рецепт и выход порции правка бонуса не задела.
    expect([m.components.single.weight, m.weight, m.price], [350, 300, 1200.5]);
    // Убрали бонус — из базы стёрт и процент.
    await open(t, MenuItemEditorScreen(item: m, category: cats[_snacks]!));
    await tap(t, choice('Нет'));
    await save(t);
    m = await item(t, 'crd-2');
    expect([m.staffBonus, m.staffBonusPct], [0, 0]);
    final raw = await t.runAsync(() async => (await AppScope.col('menuItems').doc('crd-2').get()).data());
    expect(raw!.containsKey('staffBonusPct'), isFalse);
    await close(t);
  });

  testWidgets('новый напиток: объём из названия, штуки сами, «В чеке это» и название в чеке', (t) async {
    // «Кола» из соседних тестов на том же сервере — не наша подсказка.
    await t.runAsync(() async {
      final all = await AppScope.col('inventoryItems').get();
      for (final d in all.docs) {
        if (!d.id.startsWith('crd-') && '${d.data()['name']}'.startsWith('Кола')) await d.reference.delete();
      }
    });
    final name = 'Кола 0,33 ${DateTime.now().microsecondsSinceEpoch}';
    await open(t, MenuItemEditorScreen(category: cats[_pub]!));
    await tap(t, find.text('Добавить в меню'));
    expect(find.text('Укажите название'), findsOneWidget);
    await type(t, field('Название'), name);
    await type(t, field('Цена'), '220');
    await tap(t, choice('Продукт'));
    // Похожие — по звучанию и объёму: банка выше литровой бутылки.
    await tap(t, find.byKey(const ValueKey('stock-like-crd-cola')));
    expect((t.widget(field('Списывать за порцию')) as TextField).controller!.text, '1');
    // Продукт с маркировкой — касса подсказывает признак для чека.
    expect(find.text('Продукт с маркировкой'), findsOneWidget);
    await tap(t, find.byKey(const Key('item-receipt')));
    await shot(t, 'card-3-receipt');
    await tap(t, find.text('Сладкий напиток с акцизом'));
    expect(find.text('Продукт с маркировкой'), findsNothing, reason: 'выбрали руками — не спорим');
    await tap(t, find.byKey(const Key('item-fiscal-name')));
    await t.enterText(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)), 'Напиток газированный 0,33 л');
    await tap(t, find.text('Готово'));
    await shot(t, 'card-3');
    await save(t, button: 'Добавить в меню');
    final m = await byName(t, name);
    expect([m.inventoryItemId, m.weight, m.weightUnit], ['crd-cola', 1, InventoryUnit.pcs]);
    expect([m.fiscalSubject, m.exciseKind, m.fiscalName, m.tobacco], ['excise', 'soft', 'Напиток газированный 0,33 л', false]);
    await t.runAsync(() => AppScope.col('menuItems').doc(m.id).delete());
    await close(t);
  });

  testWidgets('на вес и по часам: лишних вопросов нет, время — услуга', (t) async {
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-3'), category: cats[_snacks]!));
    await tap(t, choice('Продукт'));
    await tap(t, find.byKey(const Key('stock-pick')));
    await t.enterText(find.byKey(const Key('stock-pick-search')), 'орешки');
    await wait(t, 3);
    await shot(t, 'card-pick');
    await tap(t, find.byKey(const ValueKey('stock-pick-crd-nuts')));
    expect(find.text('Спишется ровно столько, сколько взвесили.'), findsOneWidget);
    expect(field('Списывать'), findsNothing);
    await save(t);
    var m = await item(t, 'crd-3');
    expect([m.byWeight, m.weight, m.weightUnit, m.inventoryItemId], [true, 1, InventoryUnit.kg, 'crd-nuts']);

    await open(t, MenuItemEditorScreen(item: m, category: cats[_snacks]!));
    await tap(t, choice('Не списывать'));
    await tap(t, choice('За час'));
    expect(find.text('Услуга'), findsOneWidget);
    expect(find.textContaining('абинк'), findsNothing, reason: 'плата за стол — в карточке стола');
    await save(t);
    m = await item(t, 'crd-3');
    expect([m.byWeight, m.hourly, m.fiscalSubject, m.inventoryItemId], [false, true, 'service', '']);
    await close(t);
  });

  testWidgets('продукт выбран, а количество пустое — понятная ошибка; уйти без сохранения — спросит', (t) async {
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-1'), category: cats[_snacks]!));
    await type(t, field('Списывать за порцию'), '');
    await tap(t, find.text('Сохранить'));
    expect(find.text('Впишите, сколько списывать'), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await wait(t);
    expect(find.text('Сохранить изменения?'), findsOneWidget);
    await tap(t, find.text('Не сохранять'));
    await wait(t);
    expect(find.text('Позиция меню'), findsNothing);
    expect((await item(t, 'crd-1')).weight, 50, reason: 'ничего не поменялось');
    // Ничего не трогали — выходим без вопросов.
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-1'), category: cats[_snacks]!));
    await t.tap(find.byType(BackButton));
    await wait(t);
    expect(find.text('Сохранить изменения?'), findsNothing);
    expect(find.text('Позиция меню'), findsNothing);
    await close(t);
  });

  testWidgets('блюдо сняла касса: привязали продукт, которого хватает, — снова в продаже', (t) async {
    final ref = AppScope.col('menuItems').doc('crd-stop');
    Future<void> set(Map<String, dynamic> extra) => t.runAsync(() => ref.set({
          ...MenuItem(id: 'crd-stop', categoryId: _snacks, name: 'Орешки в банке', price: 200, available: false,
              inventoryItemId: 'crd-gone', weight: 50, weightUnit: InventoryUnit.g).toMap(),
          ...extra,
        }));
    Future<Map<String, dynamic>> raw() async => (await t.runAsync(() async => (await ref.get()).data()!))!;
    Future<void> relink() async {
      await open(t, MenuItemEditorScreen(item: await item(t, 'crd-stop'), category: cats[_snacks]!));
      await tap(t, find.text('Продукт удалён — выберите другой'));
      expect(find.textContaining('Похоже на «Орешки в банке»'), findsOneWidget);
      expect(find.byKey(const ValueKey('stock-pick-crd-nuts')), findsOneWidget, reason: 'в списке один раз');
      await t.enterText(find.byKey(const Key('stock-pick-search')), 'солёные');
      await wait(t, 3);
      await tap(t, find.byKey(const ValueKey('stock-pick-crd-nuts')));
      await save(t);
      await wait(t);
    }

    await set({'autoStoppedBy': 'crd-gone'});
    await relink();
    var d = await raw();
    expect([d['available'], d.containsKey('autoStoppedBy'), d['inventoryItemId']], [true, false, 'crd-nuts']);
    // Выключил человек — правка склада его решение не отменяет.
    await set({});
    await relink();
    d = await raw();
    expect([d['available'], d['inventoryItemId']], [false, 'crd-nuts']);
    await t.runAsync(ref.delete);
    await close(t);
  });

  testWidgets('чужую правку не затираем: цену поменяли на другой кассе, здесь — описание', (t) async {
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-1'), category: cats[_snacks]!));
    await t.runAsync(() => AppScope.col('menuItems').doc('crd-1').update({'price': 175}));
    await type(t, field('Состав'), 'солёные орешки');
    await save(t);
    final m = await item(t, 'crd-1');
    expect([m.price, m.description], [175, 'солёные орешки']);
    await t.runAsync(() => AppScope.col('menuItems').doc('crd-1').update({'price': 150}));
    await close(t);
  });

  testWidgets('кальян — сразу услуга; табак в банке касса узнаёт по названию', (t) async {
    await open(t, MenuItemEditorScreen(category: cats[_lounge]!));
    expect(find.text('Услуга'), findsOneWidget);
    await close(t);
    await open(t, MenuItemEditorScreen(category: cats[_snacks]!));
    await type(t, field('Название'), 'Табак 100 г');
    expect(find.text('Похоже на табак'), findsOneWidget);
    await tap(t, find.text('Табак').last);
    expect(find.text('Табак и никотин'), findsOneWidget);
    final sw = t.widget<SwitchListTile>(find.byKey(const Key('item-tobacco')));
    expect([sw.value, sw.onChanged], [true, null], reason: 'ограничения включены вместе с признаком');
    await close(t);
  });

  for (final (name, size, scale) in const [
    ('телефон 360', Size(360, 640), 1.3),
    ('телефон 390', Size(390, 844), 1.6),
    ('планшет', Size(800, 1280), 1.0),
    ('моноблок', Size(1366, 768), 1.0),
  ]) {
    testWidgets('карточка помещается: $name, шрифт ×$scale', (t) async {
      for (final id in ['crd-1', 'crd-2']) {
        await open(t, MenuItemEditorScreen(item: await item(t, id), category: cats[_snacks]!), size: size, scale: scale);
        await shot(t, 'card-$id-${size.width.toInt()}');
        final list = find.byType(Scrollable).first;
        for (var i = 0; i < 6; i++) {
          await t.drag(list, const Offset(0, -420));
          await wait(t, 2);
        }
        await shot(t, 'card-$id-${size.width.toInt()}-end');
        expect(t.takeException(), isNull);
      }
      await close(t);
    });
  }

  testWidgets('светлая тема', (t) async {
    AppColors.palette = AppPalette.light;
    addTearDown(() => AppColors.palette = AppPalette.dark);
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-2'), category: cats[_snacks]!), size: const Size(390, 1900));
    await shot(t, 'card-light');
    await close(t);
    AppColors.palette = AppPalette.dark;
    await open(t, MenuItemEditorScreen(item: await item(t, 'crd-1'), category: cats[_snacks]!), size: const Size(390, 1900));
    await shot(t, 'card-dark');
    await close(t);
  });

  testWidgets('описание от ИИ: состав из рецепта, выбор варианта, сбой не портит карточку', (t) async {
    addTearDown(() => MenuItemEditorScreen.describeWith = null);
    final steak = MenuItem.fromDoc((await t.runAsync(() => AppScope.col('menuItems').doc('crd-2').get()))!);
    (String, List<String>)? asked;
    MenuItemEditorScreen.describeWith = (n, i) async {
      asked = (n, i);
      return ['Говядина на гриле с корочкой', 'Сочный стейк средней прожарки'];
    };
    await open(t, MenuItemEditorScreen(item: steak, category: cats[_snacks]!), scale: 1.6);
    final b = find.byKey(const Key('item-describe'));
    await t.ensureVisible(b);
    await t.tap(b);
    await wait(t);
    expect(asked!.$1, 'Стейк');
    expect(asked!.$2, ['Говядина'], reason: 'состав — из рецепта, а не выдуманный');
    await t.tap(find.text('Сочный стейк средней прожарки').last);
    await wait(t);
    expect(find.widgetWithText(TextField, 'Сочный стейк средней прожарки'), findsOneWidget);

    MenuItemEditorScreen.describeWith = (_, __) async => throw StateError('нет связи');
    await t.ensureVisible(b);
    await t.tap(b);
    await wait(t);
    expect(find.textContaining('Описание не получилось'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Сочный стейк средней прожарки'), findsOneWidget);
    await close(t);
  });

  test('варианты из ответа ИИ: без номеров, кавычек и повторов', () {
    expect(AiService.variantsOf({'variants': ['1. «Нежный суп»', 'Нежный суп', '', 5, 'Суп с гренками']}), ['Нежный суп', 'Суп с гренками']);
    expect(AiService.variantsOf(const {}), isEmpty);
  });
}
