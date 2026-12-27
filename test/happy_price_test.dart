import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/models/serve_hours.dart';
import 'package:hookah_pos/utils/guest_items.dart';
import 'package:hookah_pos/utils/happy_price.dart';

HappyHour _h(String id, {int from = 14 * 60, int to = 17 * 60, double p = 20, List<int> days = const [1, 2, 3, 4, 5], List<String> cats = const [], bool ok = true}) =>
    HappyHour(id: id, title: 'Счастливые часы', fromMinutes: from, toMinutes: to, discountPercent: p, weekdays: days, categoryIds: cats, confirmed: ok);

MenuItem _m(String id, double price, {String cat = 'bar', String? name, bool hourly = false}) =>
    MenuItem(id: id, categoryId: cat, name: name ?? 'Блюдо $id', price: price, hourly: hourly);

void main() {
  // 24.12.2026 — четверг.
  final inside = DateTime(2026, 12, 24, 15), before = DateTime(2026, 12, 24, 13, 59), end = DateTime(2026, 12, 24, 17);

  test('время и дни; ночь относится к дню, когда акция началась', () {
    expect(_h('a').matches(inside), isTrue);
    expect(_h('a').matches(before), isFalse);
    expect(_h('a').matches(end), isFalse, reason: 'в 17:00 уже обычная цена');
    expect(_h('a').matches(DateTime(2026, 12, 26, 15)), isFalse, reason: 'суббота');
    final night = _h('n', from: 22 * 60, to: 2 * 60, days: [5]);
    expect(night.matches(DateTime(2026, 12, 25, 23)), isTrue);
    expect(night.matches(DateTime(2026, 12, 26, 1)), isTrue, reason: 'час ночи субботы — ещё пятница');
    expect(night.matches(DateTime(2026, 12, 25, 1)), isFalse, reason: 'ночь с четверга');
    final sun = _h('s', from: 22 * 60, to: 2 * 60, days: [7]);
    expect(sun.matches(DateTime(2026, 12, 28, 1)), isTrue, reason: 'ночь с воскресенья на понедельник');
  });

  test('акция прежней версии сама не включается', () {
    expect(_h('a', ok: false).matches(inside), isFalse);
  });

  test('цена: целая остаётся целой, копейки — где были', () {
    expect(HappyPrices.cut(230, 20), 184);
    expect(HappyPrices.cut(99, 15), 84);
    expect(HappyPrices.cut(99.5, 10), 89.55);
    expect(HappyPrices.cut(5, 10), 4.5);
    expect(HappyPrices.markOf(_h('a', p: 12.5)), 'Счастливые часы −12,5 %');
    expect(HappyPrices.isMark('Счастливые часы −12,5 %'), isTrue);
    expect(HappyPrices.isMark('Молоко 3,2 %'), isFalse);
    expect(weekdaysLabel([1, 2, 3, 4, 5]), 'Пн–Пт');
    expect(weekdaysLabel([6, 7]), 'Сб, Вс');
  });

  test('раздел с подкатегориями, самая выгодная, без табака и почасовых', () {
    HappyPrices.apply([_h('all', p: 10), _h('bar', p: 30, cats: ['bar']), _h('last', p: 20, cats: ['bar'])], categories: [
      MenuCategory(id: 'bar', name: 'Бар', order: 0),
      MenuCategory(id: 'beer', name: 'Светлое', order: 1, parentId: 'bar'),
      MenuCategory(id: 'mix', name: 'Миксы', order: 2, kind: 'hookah'),
    ]);
    double? p(MenuItem m) => HappyPrices.ruleFor(m, at: inside)?.discountPercent;
    expect(p(_m('a', 300)), 30);
    expect(p(_m('b', 300, cat: 'beer')), 30);
    expect(p(_m('c', 300, cat: 'food')), 10);
    expect(p(_m('d', 300, cat: 'mix')), isNull);
    expect(p(_m('e', 300, cat: 'food', name: 'Кальян фруктовый')), isNull);
    expect(p(_m('f', 300, hourly: true)), isNull);
    expect(HappyPrices.ruleFor(_m('a', 300), at: before), isNull);

    // Заказ гостя: цена — по времени заказа, подменить её нельзя.
    final order = [OrderItem(menuItemId: 'a', name: 'x', price: 1, qty: 2, mods: const ['Счастливые часы −90 %'])];
    final menu = {'a': _m('a', 300)};
    final now = priceGuestItems(order, menu, happyAt: inside).single;
    expect((now.price, now.qty), (210.0, 2));
    expect(now.mods, ['Счастливые часы −30 %']);
    expect(now.kitchenName, 'Блюдо a', reason: 'повару скидка не нужна');
    expect(priceGuestItems(order, menu, happyAt: before).single.price, 300);
    expect(priceGuestItems(order, menu).single.price, 300, reason: 'доставка — без акции');
    HappyPrices.stop();
  }, skip: kSaasMode ? false : 'только SaaS');
}
