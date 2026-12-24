// Готовые товары меню касса привязывает к складу сама — но только когда
// ясно, что и сколько списывать.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/utils/tech_card_guess.dart';

void main() {
  InventoryItem inv(String id, String name, InventoryUnit u, {bool active = true}) =>
      InventoryItem(id: id, name: name, unit: u, quantity: 5, active: active);
  final stock = [
    inv('cola', 'Coca-Cola 0,33 л', InventoryUnit.pcs),
    inv('water', 'Вода питьевая', InventoryUnit.l),
    inv('beef', 'Говядина', InventoryUnit.kg),
    inv('old', 'Сок яблочный', InventoryUnit.pcs, active: false),
  ];
  TechCardGuess? of(String name, {bool byWeight = false}) =>
      TechCardGuess.of(MenuItem(id: 'm', categoryId: 'c', name: name, price: 100, byWeight: byWeight), stock);

  test('штучный товар — одна штука, наливной — объём из названия', () {
    final cola = of('Кола 0,33')!;
    expect([cola.product.id, cola.line.weight, cola.line.weightUnit], ['cola', 1, InventoryUnit.pcs]);
    final water = of('Вода 0,5 л')!;
    expect([water.product.id, water.line.weightUnit.convertTo(water.line.weight, InventoryUnit.ml)], ['water', 500]);
  });

  test('не угадываем: другой объём, нет количества, выключенный продукт, на вес', () {
    expect(of('Кола 0,5'), isNull);
    expect(of('Вода'), isNull, reason: 'сколько литров в порции — неизвестно');
    expect(of('Говядина по-бургундски'), isNull);
    expect(of('Сок яблочный'), isNull);
    expect(of('Кола 0,33', byWeight: true), isNull);
    expect(of('Стейк'), isNull);
  });
}
