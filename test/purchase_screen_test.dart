// «Что заказать»: экран.
//   flutter test --dart-define=SAAS_MODE=true test/purchase_screen_test.dart
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/purchase_order.dart';
import 'package:hookah_pos/screens/admin/purchase_screen.dart';
import 'package:hookah_pos/services/purchase_service.dart';
import 'package:hookah_pos/utils/purchase_plan.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';

InventoryItem _i(String id, String name, InventoryUnit u, double q, {double min = 0, double cost = 0, List<MenuItemComponent> recipe = const []}) =>
    InventoryItem(id: id, name: name, category: '', unit: u, quantity: q, minQuantity: min, costPrice: cost, recipe: recipe, recipeOutput: recipe.isEmpty ? 0 : 1);
MenuItemComponent _c(String id, double w, InventoryUnit u) => MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u);

void main() {
  setUpAll(() async {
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
  });
  final data = PurchaseData(
    stock: {
      for (final i in [
        _i('cream', 'Сливки 33 % 1 л', InventoryUnit.l, 0, cost: 520),
        _i('pasta', 'Паста тальятелле', InventoryUnit.kg, 0.05, cost: 310),
        _i('beef', 'Говядина, вырезка зерновая', InventoryUnit.kg, 1.2, min: 2, cost: 1450),
        _i('gin', 'Джин лондонский сухой 0,7 л', InventoryUnit.l, 0.4, cost: 2100),
        _i('cola', 'Кола 0,33', InventoryUnit.pcs, 5, cost: 62),
        _i('tom', 'Томаты в собственном соку', InventoryUnit.kg, 0),
        _i('sauce', 'Соус томатный', InventoryUnit.l, 0, recipe: [_c('tom', 1.2, InventoryUnit.kg)]),
      ])
        i.id: i,
    },
    menu: [
      MenuItem(id: '1', categoryId: '', name: 'Карбонара', price: 590, available: false, stoppedByStock: true, components: [_c('cream', 100, InventoryUnit.ml), _c('pasta', 120, InventoryUnit.g)]),
      MenuItem(id: '2', categoryId: '', name: 'Паста с креветками в сливочном соусе', price: 790, components: [_c('cream', 80, InventoryUnit.ml), _c('pasta', 120, InventoryUnit.g)]),
      MenuItem(id: '3', categoryId: '', name: 'Паста помодоро', price: 490, components: [_c('sauce', 100, InventoryUnit.ml)]),
    ],
    perDay: {'beef': 0.8, 'gin': 0.35, 'cola': 9},
    orders: [
      PurchaseOrder(id: 'o1', supplier: 'ООО «Молочная база»', createdAt: DateTime.now().subtract(const Duration(days: 1)), lines: const [
        PurchaseOrderLine(itemId: 'cola', name: 'Кола 0,33', unit: InventoryUnit.pcs, qty: 12),
      ]),
      PurchaseOrder(id: 'o2', createdAt: DateTime.now().subtract(const Duration(days: 12)), lines: const [
        PurchaseOrderLine(itemId: 'gin', name: 'Джин', unit: InventoryUnit.l, qty: 0.7, pack: 0.7),
      ]),
    ],
    suppliers: {'cream': 'Молочная база', 'beef': 'ИП Мясников', 'gin': 'Винный склад', 'cola': 'Винный склад'},
  );

  for (final (name, size, scale, dark) in [
    ('телефон', const Size(390, 844), 1.0, true),
    ('светлая', const Size(390, 844), 1.0, false),
    ('крупный шрифт', const Size(360, 740), 1.6, true),
    ('моноблок', const Size(1366, 768), 1.0, true),
  ]) {
    testWidgets('экран: $name', (t) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      AppColors.palette = dark ? AppPalette.dark : AppPalette.light;
      addTearDown(() => AppColors.palette = AppPalette.dark);
      await t.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: AppTheme.current,
        builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
        home: PurchaseScreen(load: () async => data),
      ));
      await t.pumpAndSettle();
      expect(find.textContaining('3 блюда не продать'), findsOneWidget);
      expect(t.takeException(), isNull);
      final dir = Platform.environment['SHOTS'] ?? '';
      if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/purchase_${size.width.toInt()}_${scale}_$dark.png'));
      final scroll = find.byType(Scrollable).first;
      await t.scrollUntilVisible(find.text('Томаты в собственном соку'), 200, scrollable: scroll);
      await t.scrollUntilVisible(find.text('Соус томатный'), 200, scrollable: scroll);
      if (dir.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/purchase2_${size.width.toInt()}_${scale}_$dark.png'));
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('галочка, своё количество, запас на неделю, заказ — в буфер', (t) async {
    await t.binding.setSurfaceSize(const Size(500, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    String? copied;
    var placed = <PurchaseLine>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
      if (c.method == 'Clipboard.setData') copied = (c.arguments as Map)['text'] as String;
      return null;
    });
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: PurchaseScreen(load: () async => data, place: (l) {
      placed = l;
      return ['n1', 'n2', 'n3', 'n4', 'n5'];
    })));
    await t.pumpAndSettle();
    expect(find.text('Отправить заказ · 6'), findsOneWidget);
    await t.tap(find.bySemanticsLabel('Заказать Кола 0,33'));
    await t.tap(find.byKey(const Key('purchase-beef')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('purchase-qty')), '7,5');
    await t.tap(find.byKey(const Key('purchase-qty-ok')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('purchase-send')));
    await t.pumpAndSettle();
    expect(copied, contains('Говядина, вырезка зерновая — 7,5 кг'));
    expect(copied, contains('Джин лондонский сухой 0,7 л — 1 уп. по 0,7 л'));
    expect(copied, isNot(contains('Кола')));
    expect(copied, isNot(contains('Соус')), reason: 'заготовку не покупают');
    // Отправленное ушло из заявки: ждём поставку. «Не отправили» — вернулось.
    expect(placed.length, 5);
    expect(find.byKey(const Key('order-n1')), findsOneWidget);
    expect(find.byKey(const Key('purchase-beef')), findsNothing);
    expect(find.text('Отправить заказ · 1'), findsNothing, reason: 'Колу сняли с заказа сами');
    await t.tap(find.text('Не отправили'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('order-n1')), findsNothing);
    expect(find.byKey(const Key('purchase-beef')), findsOneWidget);
    await t.tap(find.byKey(const Key('purchase-days-14')));
    await t.pumpAndSettle();
    expect(find.text('7 уп. по 0,7 л'), findsOneWidget, reason: '0,35 × 14 − 0,4');
    debugDefaultTargetPlatformOverride = null;
  });
}
