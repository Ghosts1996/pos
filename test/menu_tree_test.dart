import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/utils/menu_tree.dart';

// Подкатегории меню: разделы верхнего уровня, подкатегории, «потерянные».
void main() {
  final cats = [
    MenuCategory(id: 'beer', name: 'Пиво', kind: 'bar'),
    MenuCategory(id: 'light', name: 'Светлое', parentId: 'beer'),
    MenuCategory(id: 'dark', name: 'Тёмное', parentId: 'beer'),
    MenuCategory(id: 'food', name: 'Кухня'),
    MenuCategory(id: 'lost', name: 'Без раздела', parentId: 'gone'),
    MenuCategory(id: 'deep', name: 'Глубоко', parentId: 'light'),
  ];
  final tree = MenuTree(cats);

  test('разделы и подкатегории', () {
    expect(tree.tops.map((c) => c.id), ['beer', 'food', 'lost', 'deep']);
    expect(tree.childrenOf('beer').map((c) => c.id), ['light', 'dark']);
    expect(tree.familyIds('beer'), {'beer', 'light', 'dark'});
    expect(tree.fullName(cats[1]), 'Пиво · Светлое');
    expect(tree.fullName(cats[4]), 'Без раздела', reason: 'раздел удалён — показываем как раздел');
  });

  test('parentId пишется только у подкатегории', () {
    expect(cats[0].toMap().containsKey('parentId'), isFalse);
    expect(cats[1].toMap()['parentId'], 'beer');
    expect(MenuCategory.fromMap({'id': 'x', 'name': 'X', 'parentId': 'beer'}).isSub, isTrue);
    expect(cats[1].copyWith(parentId: '').isSub, isFalse);
  });
}
