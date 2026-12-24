// Склад кассы с открытой клавиатурой (23.12.2026, владелец: «при открытии
// клавиатуры половина экрана закрывается и невозможно ничего написать»):
// приход, списание, правка продукта, рецепт заготовки, выбор продукта,
// новый продукт, «Приготовить» — на телефоне и терминале, шрифт ×1 и ×1,3.
// Поле, в которое пишут, должно быть видно над клавиатурой, переполнений нет.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_keyboard_test.dart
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
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/widgets/list_search_field.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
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

const _screens = <(String, Size, double)>[
  ('телефон 360×640', Size(360, 640), 2),
  ('Эвотор 7.2', Size(450, 768), 4 / 3),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late String milkId, sauceId;
  final emp = Employee(id: 'kb-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('kbstock'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    milkId = await fs.addInventoryItem(
        InventoryItem(id: '', name: 'Молоко 3,2 % ультрапастеризованное', category: 'Молочка', unit: InventoryUnit.l, costPrice: 95, quantity: 12));
    final flour = await fs.addInventoryItem(
        InventoryItem(id: '', name: 'Мука пшеничная', category: 'Бакалея', unit: InventoryUnit.kg, costPrice: 60, quantity: 5));
    for (var i = 0; i < 25; i++) {
      await fs.addInventoryItem(InventoryItem(id: '', name: 'Продукт $i', category: 'Разное', unit: InventoryUnit.pcs, costPrice: 10, quantity: 3));
    }
    sauceId = await fs.addInventoryItem(InventoryItem(
      id: '',
      name: 'Соус бешамель',
      category: 'Заготовки',
      unit: InventoryUnit.kg,
      recipeOutput: 1,
      recipe: [
        MenuItemComponent(inventoryItemId: milkId, weight: 800, weightUnit: InventoryUnit.ml),
        MenuItemComponent(inventoryItemId: flour, weight: 60),
      ],
    ));
    // Позиции видны через поток (как на экране) — иначе экран крутится.
    await fs.inventoryItemStream(milkId).firstWhere((i) => i != null).timeout(const Duration(seconds: 15));
    await fs.inventoryItemStream(sauceId).firstWhere((i) => i != null).timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// Поле в фокусе — над клавиатурой, целиком на экране. Ошибки копим:
  /// expect здесь нельзя, пока подменён FlutterError.onError.
  void checkFocused(WidgetTester t, Size size, double kb, String where, List<String> problems) {
    final focused = find.byWidgetPredicate((w) => w is EditableText && w.focusNode.hasFocus);
    if (focused.evaluate().length != 1) {
      problems.add('$where: нет поля в фокусе');
      return;
    }
    final r = t.getRect(focused);
    if (r.top < 0) problems.add('$where: поле ушло вверх за край ($r)');
    if (r.bottom > size.height - kb + 1) problems.add('$where: поле под клавиатурой ($r)');
  }

  for (final (label, size, dpr) in _screens) {
    for (final scale in [1.0, 1.3]) {
      testWidgets('$label · шрифт ×$scale · окна склада с клавиатурой', (t) async {
        const kb = 290.0; // высота клавиатуры, dp
        t.view.physicalSize = size * dpr;
        t.view.devicePixelRatio = dpr;
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(() {
          t.view.reset();
          t.platformDispatcher.clearTextScaleFactorTestValue();
        });
        final problems = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) {
          problems.add(d.exceptionAsString().split('\n').first);
          if (Platform.environment['TERM_DEBUG'] != null) FlutterError.dumpErrorToConsole(d, forceReport: true);
        };
        addTearDown(() => FlutterError.onError = old);
        void keyboard(bool on) => t.view.viewInsets = on ? FakeViewPadding(bottom: kb * dpr) : FakeViewPadding.zero;

        Future<void> open(String id) async {
          keyboard(false);
          await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: InventoryItemDetailScreen(itemId: id, employee: emp)));
          for (var i = 0; i < 100 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty; i++) {
            await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
            await t.pump();
          }
          await settle(t);
        }

        Future<void> closeDialog() async {
          keyboard(false);
          await t.pump();
          final nav = t.state<NavigatorState>(find.byType(Navigator).first);
          if (nav.canPop()) nav.pop();
          await settle(t);
        }

        Object? failure;
        var step = 'начало';
        try {
          // Приход и списание продукта.
          await open(milkId);
          for (final b in ['Приход', 'Списание']) {
            step = 'find.text(b).first';
            await t.tap(find.text(b).first);
            await settle(t);
            keyboard(true);
            await settle(t);
            checkFocused(t, size, kb, b, problems);
            // Последнее поле окна — тоже можно заполнить.
            final fields = find.byType(TextField);
            await t.ensureVisible(fields.last);
            await settle(t);
            step = 'последнее поле';
            await t.tap(fields.last);
            await settle(t);
            checkFocused(t, size, kb, '$b (последнее поле)', problems);
            await closeDialog();
          }

          // Правка продукта.
          step = "find.byTooltip('Редактировать')";
          await t.tap(find.byTooltip('Редактировать'));
          await settle(t);
          step = 'find.byType(TextField).first';
          await t.tap(find.byType(TextField).first);
          keyboard(true);
          await settle(t);
          checkFocused(t, size, kb, 'Правка продукта', problems);
          await closeDialog();

          // Заготовка: рецепт, выбор продукта (поиск), новый продукт, «Приготовить».
          await open(sauceId);
          step = "find.text('Приготовить').first";
          await t.ensureVisible(find.text('Приготовить').first);
          await settle(t);
          await t.tap(find.text('Приготовить').first);
          await settle(t);
          keyboard(true);
          await settle(t);
          checkFocused(t, size, kb, 'Приготовить', problems);
          await closeDialog();

          step = "find.text('Техкарта').first";
          await t.ensureVisible(find.text('Техкарта').first);
          await settle(t);
          await t.tap(find.text('Техкарта').first);
          await settle(t);
          step = 'find.byType(TextField).first';
          await t.tap(find.byType(TextField).first);
          keyboard(true);
          await settle(t);
          checkFocused(t, size, kb, 'Рецепт: количество', problems);
          keyboard(false);
          await settle(t);
          step = "find.text('Добавить продукт').last";
          await t.ensureVisible(find.text('Добавить продукт').last);
          await settle(t);
          await t.tap(find.text('Добавить продукт').last);
          await settle(t);
          keyboard(true);
          await settle(t);
          checkFocused(t, size, kb, 'Выбор продукта: поиск', problems);
          step = "find.text('Новый продукт на склад')";
          await t.tap(find.text('Новый продукт на склад'));
          await settle(t);
          await t.tap(find.byKey(const Key('new-product-name')));
          await settle(t);
          checkFocused(t, size, kb, 'Новый продукт: название', problems);
          step = 'find.byType(TextField).last';
          await t.ensureVisible(find.byType(TextField).last);
          await settle(t);
          await t.tap(find.byType(TextField).last);
          await settle(t);
          checkFocused(t, size, kb, 'Новый продукт: последнее поле', problems);
        } catch (e, st) {
          failure = 'шаг: $step\nвиджеты: ${find.byWidgetPredicate((w) => true).evaluate().map((e) => e.widget.runtimeType.toString()).where((n) => !n.startsWith('_')).toSet().skip(38).take(60).join(',')}\nна экране: ${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().take(30).join(' | ')}\n$e\n${st.toString().split('\n').take(6).join('\n')}';
        }
        keyboard(false);
        await closeScreen(t);
        FlutterError.onError = old;
        expect(failure, isNull);
        expect(problems, isEmpty, reason: '$label ×$scale');
      });
    }
  }

  testWidgets('поиск на складе: «Остатки» и «Техкарты» — набрать слово, а не листать', (t) async {
    expect(searchMatches('мук пшен', ['Мука пшеничная', 'Бакалея']), isTrue);
    expect(searchMatches('ёж', ['Ежевика']), isTrue);
    expect(searchMatches('мука соль', ['Мука пшеничная']), isFalse);
    t.view.physicalSize = const Size(720, 1280);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: InventoryScreen(employee: emp)));
    await settle(t);
    await t.enterText(find.byType(TextField).first, 'мука');
    await settle(t);
    expect(find.text('Мука пшеничная'), findsWidgets);
    expect(find.text('Продукт 3'), findsNothing);
    await t.enterText(find.byType(TextField).first, 'ничегоподобного');
    await settle(t);
    expect(find.textContaining('ничего не нашлось'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    for (var i = 0; i < 3; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await t.pump(const Duration(hours: 2));
    }
  });
}
