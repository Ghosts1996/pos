import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/utils/revision.dart';
import 'package:hookah_pos/utils/stock_zones.dart';

InventoryCountEntry e(String name, double system, double? counted,
        {double cost = 0, InventoryUnit unit = InventoryUnit.pcs, String cat = 'Бар'}) =>
    InventoryCountEntry(
        itemId: name, name: name, category: cat, unit: unit, expectedQty: system, countedQty: counted, systemAtCount: system, cost: cost);

void main() {
  test('ввод складывает полки и упаковки', () {
    expect(parseCountExpr('12'), 12);
    expect(parseCountExpr('3+10+0,5'), 13.5);
    expect(parseCountExpr(' 2 х 12 + 4 '), 28);
    expect(parseCountExpr('0,1+0,2'), 0.3);
    expect(parseCountExpr('5+'), 5, reason: 'недописанный плюс — ещё не ошибка');
    for (final bad in ['', '+', 'abc', '-3', '3+-1', '1e5', '3++4', 'Infinity', '9999999*99']) {
      expect(parseCountExpr(bad), isNull, reason: bad);
    }
  });

  test('досчитали полку — это не новый подсчёт', () {
    expect(isCountAddition('3', '3+10'), isTrue);
    expect(isCountAddition('3+10', '3+10+0,5'), isTrue);
    expect(isCountAddition('3', '30'), isFalse);
    expect(isCountAddition('', '5'), isFalse);
    expect(isCountAddition('3+10', '4+10'), isFalse);
  });

  test('итог в рублях: недостача и излишек отдельно, граммы — по цене за кг', () {
    final t = RevisionTotals.of([
      e('Кола', 12, 10, cost: 60),
      e('Мука', 5000, 5500, cost: 80, unit: InventoryUnit.g),
      e('Салфетки', 4, 3),
      e('Сок', 7, 7, cost: 100),
      e('Чай', 3, null, cost: 100),
    ]);
    expect([t.short, t.over, t.net], [120, 40, -80]);
    expect([t.counted, t.total, t.diffs, t.noCost], [4, 5, 3, 1]);
  });

  test('пересорт: столько же не хватает и лишнего в одной категории', () {
    final pairs = likelyMixUps([
      e('Кола 0,33', 20, 17), e('Кола 0,5', 10, 13), e('Сок', 5, 9), e('Мыло', 5, 8, cat: 'Хозтовары'),
    ]);
    expect(pairs.map((p) => '${p.$1.name}/${p.$2.name}'), ['Кола 0,33/Кола 0,5']);
  });

  test('насчитали меньше, чем в цехах, — цеха убавляются, а не уходят в минус', () {
    expect(zoneShrink({'bar': 6, 'kitchen': 2}, 10), isEmpty);
    expect(zoneShrink({'bar': 6, 'kitchen': 2}, 4), {'bar': 3, 'kitchen': 1});
    expect(zoneShrink({'bar': 6}, 0), {'bar': 6});
  });
}
