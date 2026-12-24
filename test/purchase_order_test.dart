import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/purchase_order.dart';
import 'package:hookah_pos/screens/admin/purchase_screen.dart';

void main() {
  final now = DateTime(2026, 12, 24, 12);
  InventoryItem item(String id, InventoryUnit u, {double cost = 0}) =>
      InventoryItem(id: id, name: id, category: '', unit: u, quantity: 0, costPrice: cost);
  final stock = {'milk': item('milk', InventoryUnit.l), 'beef': item('beef', InventoryUnit.g, cost: 900)};
  PurchaseOrder order(String id, int daysAgo, Map<String, double> q) => PurchaseOrder(
      id: id,
      createdAt: now.subtract(Duration(days: daysAgo)),
      lines: [for (final e in q.entries) PurchaseOrderLine(itemId: e.key, name: e.key, unit: stock[e.key]?.unit ?? InventoryUnit.pcs, qty: e.value)]);
  Map<String, dynamic> came(String id, double q, int daysAgo, {String unit = 'l', bool cancelled = false}) => {
        'itemId': id, 'delta': q, 'unit': unit, 'type': 'receipt', 'cancelled': cancelled,
        'createdAt': Timestamp.fromDate(now.subtract(Duration(days: daysAgo))),
      };

  test('сколько ещё едет: приходы закрывают сначала старые заказы', () {
    final t = PurchaseOrder.track([order('new', 1, {'milk': 10}), order('old', 3, {'milk': 5})],
        [came('milk', 8, 0), came('milk', 50, 5), came('milk', 9, 0, cancelled: true)], stock, now);
    expect(t.done, {'old'});
    expect(t.onWay, {'milk': 7}, reason: 'приход до заказа и отменённый — не в счёт');
  });

  test('недовес до 10 % — приехал; единицы в приходе могут быть другими', () {
    final t = PurchaseOrder.track([order('a', 1, {'beef': 5000})], [came('beef', 4.6, 0, unit: 'kg')], stock, now);
    expect([t.done, t.onWay], [{'a'}, isEmpty]);
  });

  test('не едет дольше 10 дней — продукты снова в заявке, но заказ виден', () {
    final t = PurchaseOrder.track([order('a', 12, {'milk': 5})], const [], stock, now);
    expect([t.done, t.onWay], [isEmpty, isEmpty]);
  });

  test('приход по заказу: граммы — килограммами, удалённый продукт пропускаем', () {
    final doc = PurchaseOrder.fromMap('x', order('x', 0, {'beef': 2500, 'gone': 3}).toMap()).toInvoice(stock);
    final l = doc.lines.single;
    expect([l.qty, l.unit, l.price, l.inStock(stock['beef']!)], [2.5, InventoryUnit.kg, 900, 2500]);
    expect(doc.key, 'order|x');
  });

  test('когда заказали', () {
    expect(orderedAgo(DateTime(2026, 12, 23, 23, 50), now), 'заказали вчера');
    expect(orderedAgo(now, now), 'заказали сегодня');
    expect(orderedAgo(now.subtract(const Duration(days: 3)), now), 'заказали 3 дня назад');
  });
}
