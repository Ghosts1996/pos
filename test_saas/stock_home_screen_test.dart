// Новый «Склад» кассы (SaaS) на сервере данных: сумма, фильтры, поиск,
// действия; «Списание» сканером — то, что отсканировали, одной записью, с
// причиной, и остаток меняется только после «Списать».
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_home_screen_test.dart
// Снимки посмотреть глазами: SHOTS=<папка> … --update-goldens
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
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/screens/admin/inventory_item_detail_screen.dart';
import 'package:hookah_pos/screens/admin/integrations_settings_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/screens/admin/receiving_screen.dart';
import 'package:hookah_pos/screens/admin/writeoff_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/product_hints.dart';
import 'package:hookah_pos/services/scanner_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/scan_code.dart';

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

String _ean(String d) => '$d${[for (var i = 0; i < 10; i++) i].firstWhere((i) => ScanCode.checkDigitOk('$d$i'))}';
final _cola = _ean('460755512345'), _gin = _ean('501155522233'), _milk = _ean('460755544455');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late LocalFirestore db;
  final emp = Employee(id: 'e1', name: 'Анна', pinCode: '1111', role: 'admin');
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
    Future<void> put(String key, InventoryItem i) async => ids[key] = await fs.addInventoryItem(i);
    await put('cola', InventoryItem(id: '', name: 'Кола 0,33', category: 'Бар', unit: InventoryUnit.pcs, quantity: 48, minQuantity: 12, costPrice: 62, codes: [ScanCode.parse(_cola).key]));
    await put('gin', InventoryItem(id: '', name: 'Джин лондонский сухой 0,7 л', category: 'Бар', unit: InventoryUnit.l, quantity: 1.4, minQuantity: 1.5, costPrice: 2100, codes: [ScanCode.parse(_gin).key]));
    await put('milk', InventoryItem(id: '', name: 'Молоко 3,2 %', category: 'Молочное', unit: InventoryUnit.l, quantity: 0.35, minQuantity: 3, costPrice: 89.5, codes: [ScanCode.parse(_milk).key], codeQty: {ScanCode.parse(_milk).key: 1}));
    await put('beans', InventoryItem(id: '', name: 'Кофе в зёрнах, смесь для эспрессо', category: 'Кофе и чай', unit: InventoryUnit.kg, quantity: 6.25, minQuantity: 2, costPrice: 1890));
    await put('syrup', InventoryItem(id: '', name: 'Сироп карамель', category: 'Кофе и чай', unit: InventoryUnit.ml, quantity: -120));
    await put('old', InventoryItem(id: '', name: 'Старый стакан', category: '', unit: InventoryUnit.pcs, active: false));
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

  Future<void> scan(WidgetTester t, String code) async {
    final hid = t.widgetList<HidScannerListener>(find.byType(HidScannerListener, skipOffstage: true)).last;
    hid.onCode(code);
    await t.pump();
  }

  Future<double> left(WidgetTester t, String key) async => (await t.runAsync(() async =>
      ((await db.doc('tenants/tenantA/inventoryItems/${ids[key]}').get(const GetOptions(source: Source.server))).data()!['quantity'] as num)
          .toDouble()))!;

  for (final (name, size, scale, dark) in [
    ('телефон', const Size(390, 844), 1.0, true),
    ('телефон, светлая', const Size(390, 844), 1.0, false),
    ('телефон, крупный шрифт', const Size(360, 740), 1.6, true),
    ('планшет', const Size(1024, 768), 1.0, false),
    ('моноблок', const Size(1366, 768), 1.3, true),
  ]) {
    testWidgets('главный экран: $name', (t) async {
      await show(t, InventoryScreen(employee: emp), size: size, scale: scale, dark: dark);
      await wait(t, () => find.byKey(const Key('stock-sum')).evaluate().isNotEmpty, 'склад');
      // 48×62 + 1,4×2100 + 0,35×89,5 + 6,25×1890 = 17 759,83; минус не считаем.
      expect(find.text('17 760 ₽'), findsOneWidget);
      for (final k in ['stock-receive', 'stock-writeoff', 'stock-count', 'stock-more']) {
        expect(find.byKey(Key(k)), findsOneWidget);
      }
      await shot(t, 'sklad_${size.width.toInt()}_${dark ? 'dark' : 'light'}_$scale');
      await t.dragUntilVisible(find.text('Сироп карамель'), find.byType(CustomScrollView).first, const Offset(0, -200));
      expect(find.text('Старый стакан'), findsNothing);
      await close(t);
    });
  }

  testWidgets('код у старого отключённого и у нового продукта — берём действующий', (t) async {
    await t.runAsync(() async {
      final fs = FirestoreService();
      final code = _ean('460700999111');
      final old = await fs.addInventoryItem(InventoryItem(id: '', name: 'Тоник старый', category: '', unit: InventoryUnit.pcs, active: false, gtin: code));
      final fresh = await fs.addInventoryItem(InventoryItem(id: '', name: 'Тоник', category: '', unit: InventoryUnit.pcs, codes: ['0$code']));
      expect((await fs.findInventoryItemByGtin(code))?.id, fresh);
      for (final id in [old, fresh]) {
        await db.doc('tenants/tenantA/inventoryItems/$id').delete();
      }
      await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    });
  });

  testWidgets('фильтры и поиск', (t) async {
    await show(t, InventoryScreen(employee: emp), size: const Size(700, 1600));
    await wait(t, () => find.byKey(const Key('stock-f-low')).evaluate().isNotEmpty, 'фильтры');
    Future<void> tap(String f) async {
      await t.ensureVisible(find.byKey(Key('stock-f-$f')));
      await t.tap(find.byKey(Key('stock-f-$f')));
      await t.pump(const Duration(milliseconds: 300));
    }

    await tap('low');
    expect(find.text('Молоко 3,2 %'), findsOneWidget);
    expect(find.text('Джин лондонский сухой 0,7 л'), findsOneWidget);
    expect(find.text('Кола 0,33'), findsNothing);
    await tap('minus');
    expect(find.text('Сироп карамель'), findsOneWidget);
    expect(find.text('−120 мл').evaluate().length + find.text('-120 мл').evaluate().length, 1);
    await tap('off');
    expect(find.text('Старый стакан'), findsOneWidget);
    await tap('all');
    await t.enterText(find.byType(TextField).first, 'кофе эспрессо');
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Кофе в зёрнах, смесь для эспрессо'), findsOneWidget);
    expect(find.text('Молоко 3,2 %'), findsNothing);
    await t.enterText(find.byType(TextField).first, 'ананас');
    await t.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('ничего не нашлось'), findsOneWidget);
    await close(t);
  });

  testWidgets('кнопки ведут куда написано', (t) async {
    await show(t, InventoryScreen(employee: emp));
    await wait(t, () => find.byKey(const Key('stock-receive')).evaluate().isNotEmpty, 'склад');
    await t.tap(find.byKey(const Key('stock-receive')));
    await t.pumpAndSettle();
    expect(find.byType(ReceivingScreen), findsOneWidget);
    await t.pageBack();
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('stock-more')));
    await t.pumpAndSettle();
    expect(find.text('Разделка и переработка'), findsOneWidget);
    await shot(t, 'sklad_more');
    await t.tapAt(const Offset(20, 60));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('stock-count')));
    await wait(t, () => find.text('Начать ревизию').evaluate().isNotEmpty, 'пересчёт');
    await close(t);
  });

  testWidgets('ЕГАИС не подключён: пункты видны и ведут в настройку', (t) async {
    await show(t, InventoryScreen(employee: emp), size: const Size(360, 740), scale: 1.6);
    await wait(t, () => find.byKey(const Key('stock-more')).evaluate().isNotEmpty, 'склад');
    await t.ensureVisible(find.byKey(const Key('stock-more')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('stock-more')));
    await t.pumpAndSettle();
    await shot(t, 'sklad_more_egais');
    await t.tap(find.byKey(const Key('stock-more-egais')));
    await t.pumpAndSettle();
    expect(find.text('ЕГАИС ещё не подключён'), findsOneWidget);
    await shot(t, 'egais_setup');
    await t.dragUntilVisible(find.byKey(const Key('egais-setup-open')), find.byType(ListView).last, const Offset(0, -120));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('egais-setup-open')));
    await wait(t, () => find.byType(IntegrationsSettingsScreen).evaluate().isNotEmpty, 'настройки открылись');
    expect(t.widget<IntegrationsSettingsScreen>(find.byType(IntegrationsSettingsScreen)).focus, 'egais', reason: 'сразу раздел ЕГАИС');
    engine.debugStop();
    await close(t);
    engine.debugResume();
  });

  testWidgets('новый продукт: отсканировали — название, раздел и единица на месте', (t) async {
    final juice = _ean('460700123456');
    ProductHints.gatewayPost = (path, body, _) async => {
          'items': {
            if ((body['codes'] as List).single == '0$juice') '0$juice': {'name': 'Сок яблочный 1 л', 'category': 'Бар', 'unit': 'pcs', 'from': 'base'},
          },
        };
    await show(t, InventoryScreen(employee: emp));
    await wait(t, () => find.byKey(const Key('stock-new')).evaluate().isNotEmpty, 'склад');
    Future<void> openNew() async {
      await t.ensureVisible(find.byKey(const Key('stock-new')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('stock-new')));
      await t.pumpAndSettle();
    }

    await openNew();
    await shot(t, 'novyy_start');
    // Код знакомого товара — не заводим двойника, а предлагаем его.
    await scan(t, _cola);
    await wait(t, () => find.byKey(const Key('new-product-owner')).evaluate().isNotEmpty, 'чей код');
    expect(find.text('Этот код уже у продукта «Кола 0,33»'), findsOneWidget);
    // QR чека — не товар.
    await scan(t, 't=20261224T1200&s=100.00&fn=9999078900004312&i=1&fp=1&n=1');
    await wait(t, () => find.textContaining('кассового чека').evaluate().isNotEmpty, 'это чек');
    await scan(t, juice);
    await wait(t, () => find.byKey(const Key('new-product-code')).evaluate().isNotEmpty, 'код принят');
    expect(find.text('Сок яблочный 1 л'), findsOneWidget);
    expect(find.text('Бар'), findsWidgets);
    expect(find.byKey(const Key('new-product-code-note')), findsNothing);
    await shot(t, 'novyy_scan');
    await t.enterText(find.byKey(const Key('new-product-qty')), '6');
    await t.tap(find.text('Создать'));
    await wait(t, () => find.byType(InventoryItemDetailScreen).evaluate().isNotEmpty, 'карточка продукта');
    Map<String, dynamic>? made;
    for (var n = 0; n < 60 && made == null; n++) {
      await t.pump(const Duration(milliseconds: 200));
      made = await t.runAsync<Map<String, dynamic>?>(() async => (await db.collection('tenants/tenantA/inventoryItems').get(const GetOptions(source: Source.server)))
          .docs
          .map((d) => d.data() as Map<String, dynamic>?)
          .firstWhere((d) => d!['name'] == 'Сок яблочный 1 л', orElse: () => null));
    }
    expect([made?['unit'], made?['category'], made?['quantity'], made?['gtin'], made?['codes']], ['pcs', 'Бар', 6, '0$juice', ['0$juice']]);
    await close(t);
  });

  testWidgets('списание: сканер узнаёт товар, остаток меняется только после «Списать»', (t) async {
    await show(t, InventoryScreen(employee: emp));
    await wait(t, () => find.byKey(const Key('stock-writeoff')).evaluate().isNotEmpty, 'склад');
    await t.tap(find.byKey(const Key('stock-writeoff')));
    await t.pumpAndSettle();
    await wait(t, () => find.byKey(const Key('writeoff-pick')).evaluate().isNotEmpty, 'списание');
    await shot(t, 'spisanie_start');
    await t.tap(find.byKey(const Key('writeoff-1')));
    final cola = Key('writeoff-line-${ids['cola']}');
    await scan(t, _cola);
    await wait(t, () => find.byKey(cola).evaluate().isNotEmpty, 'кола в списке');
    await scan(t, _cola);
    await wait(t, () => find.text('48 → 46 шт').evaluate().isNotEmpty, 'две банки');
    await scan(t, _gin);
    await wait(t, () => find.text('1,4 → 0,7 л').evaluate().isNotEmpty, 'бутылка 0,7 л');
    // Номер на марке у каждой банки свой — ту же второй раз не берём.
    final mark = '010${_cola}215aabb9311bb0193dGVz';
    await scan(t, mark);
    await wait(t, () => find.text('48 → 45 шт').evaluate().isNotEmpty, 'банка по марке');
    await scan(t, mark);
    await wait(t, () => find.text('Эта упаковка уже в списке').evaluate().isNotEmpty, 'повтор марки');
    expect(find.text('48 → 45 шт'), findsOneWidget);
    await shot(t, 'spisanie_list');
    expect([await left(t, 'cola'), await left(t, 'gin')], [48, 1.4], reason: 'пока не нажали — ничего не списано');

    await t.enterText(find.byKey(const Key('writeoff-comment')), 'уронили ящик');
    await t.tap(find.byKey(const Key('writeoff-post')));
    await wait(t, () => find.byType(WriteOffScreen).evaluate().isEmpty, 'экран закрылся');
    await t.runAsync(() => engine.waitForPendingWrites().timeout(const Duration(seconds: 10)));
    expect([await left(t, 'cola'), await left(t, 'gin')], [45, 0.7]);
    final moves = await t.runAsync(() async => [
          for (final d in (await db.collection('tenants/tenantA/inventoryMovements').get(const GetOptions(source: Source.server))).docs) d.data(),
        ]);
    final off = moves!.where((m) => m['type'] == 'writeoff').toList();
    expect({for (final m in off) m['itemId']: m['delta']}, {ids['cola']: -3, ids['gin']: -0.7});
    expect(off.map((m) => m['reason']).toSet(), {'Бой / брак: уронили ящик'});
    expect(off.map((m) => m['actId']).toSet().length, 1);
    await close(t);
  });

  testWidgets('списание блюда и заготовки «под заказ» — продуктами по рецепту', (t) async {
    final fs = FirestoreService();
    late String milk, sauce;
    await t.runAsync(() async {
      milk = await fs.addInventoryItem(InventoryItem(id: '', name: 'Сливки 20 %', category: 'Молочное', unit: InventoryUnit.l, quantity: 3, costPrice: 400));
      sauce = await fs.addInventoryItem(InventoryItem(
          id: '', name: 'Соус сливочный', category: 'Заготовки', unit: InventoryUnit.l, madeToOrder: true, recipeOutput: 1,
          recipe: [MenuItemComponent(inventoryItemId: milk, weight: 900, weightUnit: InventoryUnit.ml)]));
      await db.doc('tenants/tenantA/menuItems/wo-pasta').set(MenuItem(
          id: 'wo-pasta', categoryId: 'c', name: 'Паста сливочная', price: 590,
          components: [MenuItemComponent(inventoryItemId: sauce, weight: 200, weightUnit: InventoryUnit.ml)]).toMap());
      await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
    });
    await show(t, WriteOffScreen(employeeName: 'Анна'));
    await wait(t, () => find.byKey(const Key('writeoff-dish')).evaluate().isNotEmpty, 'списание');
    await t.ensureVisible(find.byKey(const Key('writeoff-dish')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('writeoff-dish')));
    await wait(t, () => find.byKey(const Key('dish-wo-pasta')).evaluate().isNotEmpty, 'меню');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('dish-wo-pasta')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('dish-portions')), '2');
    await t.tap(find.byKey(const Key('dish-ok')));
    // 2 порции × 200 мл соуса × 0,9 = 360 мл сливок.
    await wait(t, () => find.text('3 → 2,64 л').evaluate().isNotEmpty, 'сливки по рецепту соуса');
    expect(find.text('Паста сливочная ×2'), findsOneWidget, reason: 'в комментарии — что за блюдо');
    await shot(t, 'spisanie_dish');
    await t.ensureVisible(find.byKey(const Key('writeoff-post')));
    await t.tap(find.byKey(const Key('writeoff-post')));
    double? q;
    for (var n = 0; n < 60 && q != 2.64; n++) {
      await t.pump(const Duration(milliseconds: 200));
      q = await t.runAsync(() async =>
          ((await db.doc('tenants/tenantA/inventoryItems/$milk').get(const GetOptions(source: Source.server))).data()!['quantity'] as num).toDouble());
    }
    expect(q, 2.64);
    final s = await t.runAsync(() async => (await db.doc('tenants/tenantA/inventoryItems/$sauce').get(const GetOptions(source: Source.server))).data()!['quantity']);
    expect(s, 0, reason: 'у соуса минуса нет');
    // Касса дочитывает свои ответы: её таймеры должны успеть закончиться.
    for (var n = 0; n < 12; n++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    await close(t);
  });

  testWidgets('списание: вручную в граммах, в минус — с вопросом, выход — с вопросом', (t) async {
    await show(t, WriteOffScreen(employeeName: 'Анна'), size: const Size(360, 740), scale: 1.6);
    await wait(t, () => find.byKey(const Key('writeoff-pick')).evaluate().isNotEmpty, 'списание');
    await scan(t, _milk);
    await wait(t, () => find.byKey(Key('writeoff-line-${ids['milk']}')).evaluate().isNotEmpty, 'молоко');
    expect(find.textContaining('уйдёт в минус'), findsOneWidget);
    final qty = find.byKey(Key('writeoff-qty-${ids['milk']}'));
    await t.scrollUntilVisible(qty, 120, scrollable: find.byType(Scrollable).first);
    await t.ensureVisible(qty);
    await t.pumpAndSettle();
    await t.tap(qty);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('choice-мл')));
    await t.enterText(find.byKey(const Key('writeoff-ask')), '125');
    await t.pump();
    await t.ensureVisible(find.byKey(const Key('writeoff-ask-ok')));
    await t.tap(find.byKey(const Key('writeoff-ask-ok')));
    await t.pumpAndSettle();
    expect(find.text('0,35 → 0,225 л'), findsOneWidget);
    expect(t.takeException(), isNull);

    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Выйти без списания?'), findsOneWidget);
    await t.tap(find.text('Остаться'));
    await t.pumpAndSettle();
    expect(await left(t, 'milk'), 0.35);
    await close(t);
  });
}
