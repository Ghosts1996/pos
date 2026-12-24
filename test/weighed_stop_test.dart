// Стоп-лист и подсказка «хватит на N»: у весового товара рецепт записан на
// 1 кг, но продавать его можно, пока лежит хоть немного.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/utils/recipe_math.dart';

void main() {
  Map<String, InventoryItem> stock(double kg) =>
      {'ch': InventoryItem(id: 'ch', name: 'Сыр', category: '', unit: InventoryUnit.kg, quantity: kg)};
  MenuItem item({required bool byWeight, double weight = 1, InventoryUnit unit = InventoryUnit.kg}) => MenuItem(
      id: 'm', categoryId: 'c', name: 'Сыр', price: 1800, byWeight: byWeight, inventoryItemId: 'ch', weight: weight, weightUnit: unit);

  test('весовой: 900 г ещё продаётся, 4 г — уже нет; порция блюда — целиком', () {
    final cheese = item(byWeight: true), plate = item(byWeight: false, weight: 100, unit: InventoryUnit.g);
    expect(shortProduct(cheese, stock(.9)), isNull);
    expect(shortProduct(cheese, stock(.01)), isNull);
    expect(shortProduct(cheese, stock(.004)), 'ch');
    expect(shortProduct(plate, stock(.1)), isNull);
    expect(shortProduct(plate, stock(.09)), 'ch');
    // «Хватит на» у весового — в килограммах, как и рецепт.
    expect([portionsAvailable(cheese, stock(2.4)), portionsAvailable(plate, stock(2.4))], [2, 24]);
    // Продукт удалён или блюдо склад не списывает — снимать не за что.
    expect(shortProduct(cheese, const {}), isNull);
    expect(shortProduct(MenuItem(id: 'x', categoryId: 'c', name: 'Услуга', price: 1), stock(0)), isNull);
  });
}
