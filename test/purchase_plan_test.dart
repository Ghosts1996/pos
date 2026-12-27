import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/services/purchase_service.dart';
import 'package:hookah_pos/utils/purchase_plan.dart';

InventoryItem _i(String id, String name, InventoryUnit u, double q,
        {double min = 0, double cost = 0, List<MenuItemComponent> recipe = const [], double out = 0, bool order = false, Map<String, double> pack = const {}, bool active = true}) =>
    InventoryItem(id: id, name: name, category: '', unit: u, quantity: q, minQuantity: min, costPrice: cost, recipe: recipe, recipeOutput: out, madeToOrder: order, codeQty: pack, active: active);
MenuItemComponent _c(String id, double w, InventoryUnit u) => MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u);
MenuItem _m(String name, List<MenuItemComponent> c, {bool on = true, bool byStock = false}) =>
    MenuItem(id: name, categoryId: '', name: name, price: 500, components: c, available: on, stoppedByStock: byStock);

PurchasePlan _plan(List<InventoryItem> stock, List<MenuItem> menu, {Map<String, double> use = const {}, int days = 3}) =>
    PurchasePlan.build(stock: {for (final i in stock) i.id: i}, menu: menu, perDay: use, days: days);

void main() {
  test('порог «мало» никто не заполнял: кончилось — и это видно, со всеми продуктами блюда', () {
    final p = _plan([
      _i('milk', 'Сливки', InventoryUnit.l, 0),
      _i('pasta', 'Паста', InventoryUnit.kg, 0.05),
      _i('salt', 'Соль', InventoryUnit.kg, 3),
    ], [
      _m('Карбонара', [_c('milk', 100, InventoryUnit.ml), _c('pasta', 120, InventoryUnit.g), _c('salt', 2, InventoryUnit.g)], on: false, byStock: true),
    ]);
    expect(p.stopped, ['Карбонара']);
    expect({for (final l in p.lines) l.item.name: l.order}, {'Паста': 1.5, 'Сливки': 1}, reason: 'на 10 порций, вверх до 0,5');
    expect(p.lines.every((l) => l.dishes.contains('Карбонара')), isTrue);
  });

  test('осталось ровно столько, сколько вписали в «мало», — уже пора заказывать', () {
    final p = _plan([_i('milk', 'Сливки', InventoryUnit.l, 2, min: 2), _i('tea', 'Чай', InventoryUnit.kg, 2.1, min: 2)], const []);
    expect([for (final l in p.lines) l.item.name], ['Сливки']);
  });

  test('сняли с продажи сами — под это блюдо не докупаем', () {
    final p = _plan([_i('a', 'Устрицы', InventoryUnit.pcs, 0)], [_m('Устрицы на льду', [_c('a', 6, InventoryUnit.pcs)], on: false)]);
    expect([p.lines, p.stopped], [isEmpty, isEmpty]);
  });

  test('расход: на сколько дней, упаковки — целые', () {
    final stock = [
      _i('gin', 'Джин лондонский 0,7 л', InventoryUnit.l, 0.4, cost: 2100),
      _i('cola', 'Кола', InventoryUnit.pcs, 10, cost: 60),
      _i('water', 'Вода', InventoryUnit.l, 1, pack: {'x': 6}),
    ];
    final p = _plan(stock, const [], use: {'gin': 0.5, 'cola': 4, 'water': 1}, days: 7);
    final by = {for (final l in p.lines) l.item.id: l};
    expect(by['gin']!.order, 3.5, reason: '3,5 − 0,4 = 3,1 → 5 бутылок');
    expect(by['gin']!.amountText, '5 уп. по 0,7 л');
    expect(by['gin']!.cost, 7350);
    expect([by['cola']!.order, by['water']!.order], [18, 6]);
    expect(by['cola']!.daysLeft, 2);
    expect(_plan(stock, const [], use: {'cola': 1}, days: 7).lines, isEmpty, reason: 'хватает');
  });

  test('минус на складе — ошибка учёта, а не долг: считаем от нуля', () {
    final p = _plan([_i('a', 'Сироп', InventoryUnit.ml, -5000, min: 500)], const []);
    expect(p.lines.single.order, 1000);
  });

  test('заготовку не покупают: в заявке — её продукты, сама — в «Приготовить»', () {
    final p = _plan([
      _i('tom', 'Томаты', InventoryUnit.kg, 0),
      _i('sauce', 'Соус', InventoryUnit.l, 0, recipe: [_c('tom', 2, InventoryUnit.kg)], out: 1),
    ], [_m('Паста с соусом', [_c('sauce', 100, InventoryUnit.ml)])]);
    expect(p.cook.map((c) => (c.$1.name, c.$2)), [('Соус', 1.0)]);
    expect(p.lines.map((l) => (l.item.name, l.order)), [('Томаты', 2.0)]);
    expect(p.lines.single.dishes, ['Паста с соусом']);
  });

  test('заготовка «под заказ» и отключённый продукт', () {
    if (!kSaasMode) return; // «под заказ» есть только в SaaS
    final p = _plan([
      _i('milk', 'Молоко', InventoryUnit.l, 0),
      _i('foam', 'Пена', InventoryUnit.ml, 0, recipe: [_c('milk', 100, InventoryUnit.ml)], out: 100, order: true),
      _i('old', 'Старый стакан', InventoryUnit.pcs, 0, active: false, min: 5),
    ], [_m('Капучино', [_c('foam', 150, InventoryUnit.ml), _c('old', 1, InventoryUnit.pcs)])]);
    expect(p.lines.map((l) => (l.item.name, l.order)), [('Молоко', 1.5)]);
    expect(p.cook, isEmpty);
  });

  test('расход в день — по дням, за которые есть журнал; отменённое не считается', () {
    final now = DateTime(2026, 12, 24, 20);
    Map<String, dynamic> mv(double d, int daysAgo, {String type = 'writeoff', String unit = 'g', bool off = false}) => {
          'itemId': 'a', 'delta': d, 'type': type, 'unit': unit, if (off) 'cancelled': true,
          'createdAt': Timestamp.fromDate(now.subtract(Duration(days: daysAgo))),
        };
    final use = PurchaseData.usageOf(
        [mv(-2000, 4), mv(-2, 1, unit: 'kg'), mv(-900, 1, off: true), mv(5000, 2, type: 'receipt')], {'a': _i('a', 'Мука', InventoryUnit.kg, 1)}, now);
    expect(use['a'], 1, reason: '4 кг за 4 дня, а не за 14');
    // Чек открыли заново: продукт вернулся на склад и списался второй раз.
    final again = PurchaseData.usageOf([mv(-4000, 4), mv(4000, 3, type: 'refund'), mv(-4000, 3)], {'a': _i('a', 'Мука', InventoryUnit.kg, 1)}, now);
    expect(again['a'], 1);
  });

  test('поставщик — последний; текст заказа', () {
    final t = DateTime(2026, 12, 1);
    Map<String, dynamic> r(String who, int day) => {'itemId': 'a', 'supplier': who, 'createdAt': Timestamp.fromDate(t.add(Duration(days: day)))};
    expect(PurchaseData.suppliersOf([r('ООО Новый', 9), r('ИП Старый', 1), r('', 12)]), {'a': 'ООО Новый'});
    final p = _plan([_i('a', 'Кола', InventoryUnit.pcs, 0, min: 6)], const []);
    expect(PurchasePlan.text(p.lines, venue: 'Веранда'), 'Заказ — Веранда:\n1. Кола — 12 шт');
  });
}
