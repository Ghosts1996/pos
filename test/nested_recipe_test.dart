import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/recipe_math.dart';

MenuItemComponent _c(String id, double w, [InventoryUnit u = InventoryUnit.g]) =>
    MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u);

void main() {
  // Наполеон: торт «под заказ» = тесто «под заказ» + крем «под заказ».
  final stock = {
    'flour': InventoryItem(id: 'flour', name: 'Мука', unit: InventoryUnit.kg, quantity: 10, costPrice: 60),
    'butter': InventoryItem(id: 'butter', name: 'Масло', unit: InventoryUnit.g, quantity: 5000, costPrice: 1000),
    'sugar': InventoryItem(id: 'sugar', name: 'Сахар', unit: InventoryUnit.g, quantity: 5000, costPrice: 90),
    'egg': InventoryItem(id: 'egg', name: 'Яйцо', unit: InventoryUnit.pcs, quantity: 30, costPrice: 12),
    'dough': InventoryItem(
        id: 'dough', name: 'Тесто', unit: InventoryUnit.g, madeToOrder: true, recipeOutput: 800,
        recipe: [_c('flour', 500), _c('butter', 200), _c('egg', 2, InventoryUnit.pcs)]),
    'cream': InventoryItem(
        id: 'cream', name: 'Крем', unit: InventoryUnit.g, madeToOrder: true, recipeOutput: 200,
        recipe: [_c('butter', 100), _c('sugar', 100)]),
    'cake': InventoryItem(
        id: 'cake', name: 'Корж с кремом', unit: InventoryUnit.g, madeToOrder: true, recipeOutput: 500,
        recipe: [_c('dough', 400), _c('cream', 100)]),
  };
  final napoleon = MenuItem(id: 'nap', categoryId: 'd', name: 'Наполеон', price: 350, components: [_c('cake', 125)]);
  final menu = {'nap': napoleon};
  final line = OrderItem(menuItemId: 'nap', name: 'Наполеон', price: 350, qty: 2, mods: const [], since: DateTime(2026));

  test('продажа раскрывает вложенные техкарты до продуктов (SaaS)', () {
    final d = saleDraws([line], menu, stock);
    if (!kSaasMode) {
      // hookah-pos — как раньше: списывается сама заготовка.
      expect(d.keys, ['cake']);
      expect(d['cake']!.qty, closeTo(250, 1e-9));
      return;
    }
    expect(d.keys.toSet(), {'flour', 'butter', 'egg', 'sugar'});
    expect(d['flour']!.qty, closeTo(0.125, 1e-9)); // кг
    expect(d['butter']!.qty, closeTo(75, 1e-9)); // 50 в тесте + 25 в креме
    expect(d['egg']!.qty, closeTo(0.5, 1e-9));
    expect(d['sugar']!.qty, closeTo(25, 1e-9));
    expect(d['butter']!.sources, ['Наполеон ×2']);
  });

  test('себестоимость порции — по всей цепочке рецептов (SaaS)', () {
    final cost = napoleon.costPrice(stock);
    if (!kSaasMode) {
      expect(cost, isNull);
      return;
    }
    // тесто 254 ₽ / 800 г, крем 109 ₽ / 200 г → торт 181,5 ₽ / 500 г → 125 г = 45,375 ₽
    expect(cost, closeTo(45.375, 1e-6));
  });

  test('сколько порций хватит — по продуктам вложенных заготовок (SaaS)', () {
    final n = portionsAvailable(napoleon, stock);
    if (!kSaasMode) {
      expect(n, 0); // самой заготовки на складе нет
      return;
    }
    // яиц 30, на порцию 0,25 → 120; масла 5000 / 37,5 → 133; мука 10 кг / 0,0625 → 160
    expect(n, 120);
  });

  test('петля в рецептах не зависает и списывает саму позицию', () {
    final loop = {
      'a': InventoryItem(id: 'a', name: 'A', unit: InventoryUnit.g, madeToOrder: true, recipeOutput: 100, recipe: [_c('b', 100)]),
      'b': InventoryItem(id: 'b', name: 'B', unit: InventoryUnit.g, madeToOrder: true, recipeOutput: 100, recipe: [_c('a', 100)]),
    };
    final out = flattenStock('a', 50, loop);
    expect(out.values.fold<double>(0, (a, b) => a + b), closeTo(50, 1e-9));
    expect(recipeContains(loop['a']!, 'a', loop), isTrue);
  });

  test('приготовление заготовки раскрывает вложенную «под заказ»', () {
    final pie = InventoryItem(
        id: 'pie', name: 'Пирог', unit: InventoryUnit.pcs, recipeOutput: 4,
        recipe: [_c('dough', 800), _c('egg', 1, InventoryUnit.pcs)]);
    final d = productionDraws(pie, 4, {...stock, 'pie': pie});
    if (!kSaasMode) {
      expect(d['dough'], closeTo(800, 1e-9));
      return;
    }
    expect(d.containsKey('dough'), isFalse);
    expect(d['flour'], closeTo(0.5, 1e-9));
    expect(d['egg'], closeTo(3, 1e-9));
  });

  test('догрузка вложенных позиций склада', () async {
    final start = {'cake': stock['cake']!};
    var calls = 0;
    final full = await withNestedStock(start, (ids) async {
      calls++;
      return {for (final id in ids) if (stock[id] != null) id: stock[id]!};
    });
    if (!kSaasMode) {
      expect(full.keys, ['cake']);
      return;
    }
    expect(full.keys.toSet(), stock.keys.toSet());
    expect(calls, 2);
  });

  test('потребность порции раскрывает заготовки «под заказ»', () {
    final need = portionNeeds(napoleon, stock)!;
    if (!kSaasMode) {
      expect(need, {'cake': closeTo(125, 1e-9)});
      return;
    }
    // 125 г коржа = 100 г теста + 25 г крема.
    expect(need['flour'], closeTo(0.0625, 1e-9));
    expect(need['egg'], closeTo(0.25, 1e-9));
    expect(need['butter'], closeTo(25 + 12.5, 1e-9));
    expect(need['sugar'], closeTo(12.5, 1e-9));
    expect(portionNeeds(MenuItem(id: 'x', categoryId: 'd', name: 'X', price: 1, components: [_c('nope', 10)]), stock), isNull);
  });

  test('средняя цена заготовки после «Приготовить»', () {
    expect(averagedCost(have: 0, oldCost: 0, output: 2, batchCost: 300), 300);
    expect(averagedCost(have: 2, oldCost: 100, output: 2, batchCost: 300), closeTo(200, 1e-9));
    // Минус на складе или без цены — берётся цена партии.
    expect(averagedCost(have: -1, oldCost: 100, output: 2, batchCost: 300), 300);
    expect(averagedCost(have: 5, oldCost: 0, output: 1, batchCost: 300), 300);
  });

  test('удалённые продукты рецепта заготовки видны до «Приготовить»', () {
    final p = InventoryItem(
        id: 'p', name: 'Соус', unit: InventoryUnit.g, recipeOutput: 100,
        recipe: [_c('butter', 50), _c('gone', 50)]);
    expect(missingRecipeLines(p, stock), 1);
  });
}
