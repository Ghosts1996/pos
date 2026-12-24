import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/utils/name_match.dart';
import 'package:hookah_pos/utils/pack_size.dart';

InventoryItem _i(String name, [InventoryUnit unit = InventoryUnit.pcs]) => InventoryItem(id: name, name: name, unit: unit);

void main() {
  test('размер упаковки из названия', () {
    (double, InventoryUnit, int)? size(String s) {
      final p = PackSize.fromName(s);
      return p == null ? null : (p.amount, p.unit, p.count);
    }

    expect(size('Молоко Простоквашино 3,2% 930 мл'), (930, InventoryUnit.ml, 1));
    expect(size('Вода Borjomi 0,5л стекло'), (0.5, InventoryUnit.l, 1));
    expect(size('Вода 0,5 л х 12'), (0.5, InventoryUnit.l, 12));
    expect(size('Кола 24x0.33 л'), (0.33, InventoryUnit.l, 24));
    expect(size('Табак 100 г'), (100, InventoryUnit.g, 1));
    expect(size('Мука пшеничная в/с 2 кг'), (2, InventoryUnit.kg, 1));
    expect(size('Пиво светлое 0,5'), (0.5, InventoryUnit.l, 1));
    expect(size('Водка 40% 0,7л'), (0.7, InventoryUnit.l, 1), reason: 'крепость — не размер');
    expect(size('Сыр 45%'), isNull);
    expect(size('Стаканы бумажные'), isNull);
    expect(size('Сок яблочный 1,5'), (1.5, InventoryUnit.l, 1));
    expect(size('Галстук 5 литературный'), isNull, reason: '«5 л…» внутри слова');
  });

  test('латиница и кириллица — одно и то же', () {
    for (final (a, b) in const [
      ('Кола', 'Coca-Cola'), ('Боржоми', 'Borjomi'), ('Спрайт', 'Sprite'), ('Швепс', 'Schweppes'), ('Ред Булл', 'Red Bull'),
      ('Хайнекен', 'Heineken'), ('Рич', 'Rich'), ('Фанта апельсин', 'Fanta'), ('Орешки', 'Орешки в панировке'),
    ]) {
      expect(looseSimilarity(a, b), greaterThanOrEqualTo(0.5), reason: '$a — $b');
    }
    expect(looseSimilarity('Чай чёрный', 'Кофе зерно'), 0);
    expect(looseSimilarity('Рис', 'Рич'), 0, reason: 'короткие слова — только точно');
  });

  test('подсказка продукта: лучший сверху, объём важен', () {
    final items = [_i('Coca-Cola 1 л'), _i('Coca-Cola 0,33 ж/б'), _i('Спрайт 0,33'), _i('Орешки солёные', InventoryUnit.g), _i('Орехи грецкие', InventoryUnit.g)];
    expect(suggestStock('Кола 0,33', items).map((i) => i.name).toList(), ['Coca-Cola 0,33 ж/б', 'Coca-Cola 1 л']);
    expect(suggestStock('Орешки', items).first.name, 'Орешки солёные');
    expect(suggestStock('Кофе американо', items), isEmpty);
    expect(suggestStock('Орешки', items, unit: InventoryUnit.pcs), isEmpty, reason: 'граммы и штуки не смешиваем');
  });
}
