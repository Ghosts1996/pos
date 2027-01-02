import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/delivery_fiscal_service.dart';
import 'package:hookah_pos/utils/bill_split.dart';
import 'package:hookah_pos/utils/parse.dart';
import 'package:hookah_pos/utils/promo_policy.dart';
import 'package:hookah_pos/utils/recipe_math.dart';
import 'package:hookah_pos/utils/weighed.dart';

// Дроби: граммы, литры, половинки, копейки и проценты считаются и показываются
// без потерь — от поля ввода до остатка на складе и фискального чека.

int k(double v) => (v * 100).round();

SessionModel bill(List<OrderItem> items, {double discount = 0, String type = ''}) => SessionModel(
      id: 's',
      tableId: 't',
      tableName: 'Стол',
      employeeName: 'Анна',
      startTime: DateTime(2026),
      plannedEnd: DateTime(2026),
      status: 'active',
      orderItems: items,
      discountPercent: discount,
      orderType: type,
    );

OrderItem item(String name, double price, int qty, {String id = '', bool noPromo = false}) =>
    OrderItem(menuItemId: id.isEmpty ? name : id, name: name, price: price, qty: qty, noPromo: noPromo);

void main() {
  setUp(() => PromoPolicy.excludeTobacco = true);

  group('показ и поля', () {
    test('половинки и доли грамма не округляются до целого', () {
      String f(InventoryUnit u, double v) => u.formatWithLabel(v);
      expect(f(InventoryUnit.pcs, 0.5), '0,5 шт');
      expect(f(InventoryUnit.pcs, 9.5), '9,5 шт');
      expect(f(InventoryUnit.pcs, 10), '10 шт');
      expect(f(InventoryUnit.g, 0.25), '0,25 г');
      expect(f(InventoryUnit.g, 12.5), '12,5 г');
      expect(f(InventoryUnit.g, 100), '100 г');
      expect(f(InventoryUnit.ml, 7.5), '7,5 мл');
      expect(f(InventoryUnit.g, 966.6666), '966,7 г');
      expect(f(InventoryUnit.kg, 0.0005), '0,0005 кг');
      expect(f(InventoryUnit.kg, 1.25), '1,25 кг');
      expect(f(InventoryUnit.kg, 20), '20 кг');
      expect(f(InventoryUnit.l, 0.1 + 0.2), '0,3 л');
    });

    test('нет «−0» и хвостов двоичной арифметики', () {
      expect(InventoryUnit.kg.formatWithLabel(-0.0000001), '0 кг');
      expect(InventoryUnit.g.formatWithLabel(0.3 - 0.1 - 0.1 - 0.1), '0 г');
      expect(numText(-0.001), '0');
      expect(tidy(0.1 + 0.2), 0.3);
      expect(tidy(0.3 - 0.1 - 0.1 - 0.1), 0);
      expect(tidy(1100.0000000000002), 1100);
      expect(tidyNum(5), 5);
      expect(tidyNum(5), isA<int>());
    });

    test('поле правки показывает ровно то, что хранится: открыли и сохранили — число то же', () {
      final rnd = Random(7);
      for (var i = 0; i < 20000; i++) {
        final digits = rnd.nextInt(6) + 1;
        final v = double.parse((rnd.nextDouble() * pow(10, rnd.nextInt(5))).toStringAsFixed(digits));
        expect(parseNumber(exactText(v)), closeTo(v, 1e-9), reason: '$v');
      }
      for (final v in [0.5, 0.25, 0.0125, 12.5, 0.333333, 100.0, 1250.5]) {
        expect(parseNumber(exactText(v)), v);
      }
      expect(exactText(0.5), '0,5');
      expect(percentText(7.5), '7,5');
      expect(percentText(10), '10');
    });
  });

  group('счёт', () {
    test('сумма до копейки: строки, скидка, доли', () {
      expect(item('Чай', 99.9, 3).total, 299.7);
      final s = bill([item('Суп', 333, 1)], discount: 7.5);
      expect(s.totalWithDiscount, 308.02);
      expect(k(s.totalWithDiscount) / 100, s.totalWithDiscount, reason: 'ровно копейки, без хвоста');
      final rnd = Random(3);
      for (var i = 0; i < 5000; i++) {
        final x = bill([
          for (var n = rnd.nextInt(6) + 1; n > 0; n--) item('П$n', rnd.nextInt(200000) / 100, rnd.nextInt(9) + 1),
        ], discount: [0, 3, 5, 7.5, 10, 12.5, 15, 33.3][rnd.nextInt(8)].toDouble());
        final t = x.totalWithDiscount;
        expect(k(t) / 100, t);
        expect(t, lessThanOrEqualTo(x.orderTotal));
        // Поровну на всех — без потерянных копеек.
        for (final people in [2, 3, 7]) {
          expect(splitEvenlyKopecks(k(t), people).fold<int>(0, (a, b) => a + b), k(t));
        }
      }
    });

    test('скидка не действует на обслуживание, доставку и депозит стола — и когда 18+ разрешили', () {
      for (final tobaccoFree in [true, false]) {
        PromoPolicy.excludeTobacco = tobaccoFree;
        for (final id in ['zalpos_service', 'zalpos_delivery', 'zalpos_table_deposit']) {
          final s = bill([item('Плов', 1000, 1), item('Строка', 200, 1, id: id, noPromo: true)], discount: 10);
          expect(s.totalWithDiscount, 1100, reason: '$id, 18+ без скидок: $tobaccoFree');
        }
      }
    });
  });

  group('фискальный чек', () {
    FiscalReceiptItem fi(String n, double p, double q, {String unit = '', String? mark}) =>
        FiscalReceiptItem(name: n, price: p, quantity: q, unit: unit, markingCode: mark);

    test('копейки процентной скидки: строки чека = счёт гостя', () {
      // 10 × 99,90 со скидкой 7 %: по строкам 929,10, а гость платит 929,07.
      final s = bill([item('Кофе', 99.9, 10)], discount: 7);
      final items = [fi('Кофе', 92.91, 10)];
      expect(FiscalReceipt(receiptId: 'x', items: items, payments: const []).total, 929.1);
      final fit = alignToTotal(items, [true], s.totalWithDiscount);
      expect(FiscalReceipt(receiptId: 'x', items: fit.items, payments: const []).total, s.totalWithDiscount);
      expect(fit.items.map((i) => (i.price, i.quantity)).toList(), [(92.91, 9.0), (92.88, 1.0)]);
      expect(fit.eligible, [true, true]);
    });

    test('чек доставки со скидкой равен оплате онлайн', () {
      final s = bill([item('Сет', 1333.33, 3), item('Доставка', 199, 1, id: 'zalpos_delivery', noPromo: true)],
          discount: 12.5, type: 'delivery');
      final items = buildDeliveryFiscalItems(s, (_) => null);
      expect(fiscalItemsTotal(items), s.totalWithDiscount);
      expect(items.last.price, 199);
    });

    test('случайные чеки: сумма строк = счёт, цена × количество = сумма, штуки на месте', () {
      final rnd = Random(11);
      for (var i = 0; i < 20000; i++) {
        final pct = [0, 1, 3, 5, 7, 7.5, 10, 12.5, 15, 33, 50][rnd.nextInt(11)].toDouble();
        final kd = 1 - pct / 100;
        final order = <OrderItem>[];
        final lines = <FiscalReceiptItem>[];
        final free = <bool>[];
        for (var n = rnd.nextInt(5) + 1; n > 0; n--) {
          final hookah = rnd.nextInt(5) == 0;
          final whole = rnd.nextBool();
          final price = whole ? (rnd.nextInt(3000) + 10).toDouble() : (rnd.nextInt(300000) + 1000) / 100;
          final o = item(hookah ? 'Кальян $n' : 'Блюдо $n', price, rnd.nextInt(12) + 1);
          order.add(o);
          lines.add(fi(o.name, hookah ? price : double.parse((price * kd).toStringAsFixed(2)), o.qty.toDouble()));
          free.add(!hookah);
        }
        final s = bill(order, discount: pct);
        final fit = alignToTotal(lines, free, s.totalWithDiscount);
        final hasFree = free.contains(true);
        final sum = fit.items.fold<int>(0, (a, i) => a + k(i.sum));
        expect(sum, hasFree || pct == 0 ? k(s.totalWithDiscount) : k(s.orderTotal));
        // Бонусы и «за счёт заведения» поверх скидки.
        final off = rnd.nextInt(3) == 0 ? rnd.nextInt(k(s.totalWithDiscount) + 1) / 100 : 0.0;
        final r = spreadDiscount(fit.items, fit.eligible, off);
        final after = r.items.fold<int>(0, (a, i) => a + k(i.sum));
        expect(after, sum - (k(off) - k(r.rest)));
        for (final l in r.items) {
          expect(l.price, greaterThanOrEqualTo(0));
          expect(k(l.price) / 100, l.price, reason: 'цена до копейки: ${l.price}');
          expect((l.price * l.quantity - l.sum).abs(), lessThan(0.0051));
        }
        for (final o in order.where((o) => !PromoPolicy.restricted(o))) {
          expect(r.items.where((l) => l.name == o.name).fold<double>(0, (a, l) => a + l.quantity),
              order.where((x) => x.name == o.name).fold<int>(0, (a, x) => a + x.qty));
        }
      }
    });

    test('весовые и разливные строки: цена за кг и литр до копейки, лишнее — в штучную строку', () {
      final rnd = Random(5);
      for (var i = 0; i < 20000; i++) {
        final kg = (rnd.nextInt(9900) + 20) / 1000;
        final perKg = (rnd.nextInt(300000) + 5000) / 100;
        final line = weighedPrice(perKg, kg);
        final items = [fi('Рыба', toKop(line / kg), kg, unit: 'kg'), fi('Чай', 250, 2)];
        final off = (rnd.nextInt(20000) + 1) / 100;
        final before = items.fold<int>(0, (a, x) => a + k(x.sum));
        if (k(off) > before) continue;
        final r = spreadDiscount(items, [true, true], off);
        expect(r.items.fold<int>(0, (a, x) => a + k(x.sum)), before - k(off) + k(r.rest));
        expect(r.rest, 0, reason: 'есть строка в штуках — копейки уместились');
        for (final l in r.items) {
          expect(k(l.price) / 100, l.price);
          expect((l.price * l.quantity - l.sum).abs(), lessThan(0.0051));
        }
      }
    });

    test('маркированная бутылка остаётся одной строкой со своим кодом', () {
      final items = [fi('Вода', 92.91, 1, mark: 'A'), fi('Вода', 92.91, 1, mark: 'B')];
      final fit = alignToTotal(items, [true, true], 185.81);
      expect(fit.items.map((i) => i.markingCode).toList(), ['A', 'B']);
      expect(fit.items.fold<int>(0, (a, i) => a + k(i.sum)), 18581);
    });

    test('расхождение больше округления не прячем', () {
      final items = [fi('Кофе', 100, 2)];
      expect(alignToTotal(items, [true], 150).items, same(items));
      expect(alignToTotal(items, [false], 199.99).items, same(items));
    });
  });

  group('склад', () {
    InventoryItem inv(String id, InventoryUnit u, double q) => InventoryItem(id: id, name: id, unit: u, quantity: q);
    MenuItem dish(List<MenuItemComponent> c, {int portions = 1, bool byWeight = false}) => MenuItem(
        id: 'd', categoryId: 'c', name: 'Блюдо', price: 100, components: c, recipePortions: portions, byWeight: byWeight);
    MenuItemComponent c(String id, double w, InventoryUnit u, {double loss = 0}) =>
        MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u, lossPercent: loss);

    test('три порции по 0,1 из 0,3 — и на третью хватает, остаток ноль', () {
      var q = 0.3;
      final d = dish([c('ром', 100, InventoryUnit.ml)]);
      for (var i = 0; i < 3; i++) {
        final stock = {'ром': inv('ром', InventoryUnit.l, q)};
        expect(shortProduct(d, stock), isNull, reason: 'порция ${i + 1}');
        expect(portionsAvailable(d, stock), 3 - i);
        q = tidy(q - saleDraws([item('Блюдо', 100, 1, id: 'd')], {'d': d}, stock)['ром']!.qty);
      }
      expect(q, 0);
      expect(shortProduct(d, {'ром': inv('ром', InventoryUnit.l, q)}), 'ром');
    });

    test('весовой товар продаётся, пока осталось хоть 10 г, а не килограмм', () {
      final d = dish([c('рыба', 1, InventoryUnit.kg)], byWeight: true);
      expect(shortProduct(d, {'рыба': inv('рыба', InventoryUnit.kg, 0.4)}), isNull);
      expect(shortProduct(d, {'рыба': inv('рыба', InventoryUnit.kg, 0.005)}), 'рыба');
    });

    test('рецепт на несколько порций и отход: списали всё — продуктов ровно ноль', () {
      final rnd = Random(9);
      for (var i = 0; i < 3000; i++) {
        final portions = rnd.nextInt(12) + 1;
        final w = (rnd.nextInt(200000) + 1) / 100;
        final loss = [0, 5, 12.5, 25][rnd.nextInt(4)].toDouble();
        final d = dish([c('мука', w, InventoryUnit.g, loss: loss)], portions: portions);
        final gross = w / (1 - loss / 100);
        var q = tidy(gross / 1000); // склад в килограммах — ровно на рецепт
        for (var p = 0; p < portions; p++) {
          final stock = {'мука': inv('мука', InventoryUnit.kg, q)};
          expect(shortProduct(d, stock), isNull, reason: '$w г, отход $loss, порция ${p + 1} из $portions, осталось $q');
          q = tidy(q - saleDraws([item('Блюдо', 100, 1, id: 'd')], {'d': d}, stock)['мука']!.qty);
        }
        expect(q.abs(), lessThan(1e-6));
      }
    });

    test('порции одной строкой и по одной списывают одинаково', () {
      final rnd = Random(4);
      for (var i = 0; i < 3000; i++) {
        final n = rnd.nextInt(30) + 1;
        final d = dish([
          c('а', (rnd.nextInt(5000) + 1) / 10, InventoryUnit.g),
          c('б', (rnd.nextInt(500) + 1) / 10, InventoryUnit.ml),
          c('в', [0.25, 0.5, 1.0, 1.5][rnd.nextInt(4)], InventoryUnit.pcs),
        ], portions: rnd.nextInt(3) + 1);
        final stock = {
          'а': inv('а', InventoryUnit.kg, 100),
          'б': inv('б', InventoryUnit.l, 100),
          'в': inv('в', InventoryUnit.pcs, 100),
        };
        final menu = {'d': d};
        final all = saleDraws([item('Блюдо', 100, n, id: 'd')], menu, stock);
        for (final id in stock.keys) {
          var sum = 0.0;
          for (var x = 0; x < n; x++) {
            sum = tidy(sum + saleDraws([item('Блюдо', 100, 1, id: 'd')], menu, stock)[id]!.qty);
          }
          expect(sum, closeTo(all[id]!.qty, 1e-7));
        }
      }
    });
  });

  test('в чеке только весовое: строки всё равно дают счёт до копейки', () {
    final rnd = Random(3);
    for (var n = 0; n < 20000; n++) {
      final items = [
        for (var k = 0; k < 1 + rnd.nextInt(2); k++)
          FiscalReceiptItem(name: 'Салат', price: (5000 + rnd.nextInt(300000)) / 100, quantity: (20 + rnd.nextInt(4000)) / 1000, unit: 'kg'),
      ];
      final sum = items.fold<int>(0, (a, i) => a + (i.sum * 100).round());
      final want = sum + rnd.nextInt(5) - 2;
      final fit = alignToTotal(items, [for (final _ in items) true], want / 100).items;
      expect(fit.fold<int>(0, (a, i) => a + (i.sum * 100).round()), want, reason: '$n: ${[for (final i in items) '${i.price}×${i.quantity}']}');
      expect(fit.fold<double>(0, (a, i) => a + i.quantity), closeTo(items.fold<double>(0, (a, i) => a + i.quantity), 1e-9));
    }
  });
}
