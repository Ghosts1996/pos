import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../utils/purchase_plan.dart';
import 'app_scope.dart';

/// Данные для заявки на закупку: склад, меню, расход и поставщики.
class PurchaseData {
  final Map<String, InventoryItem> stock;
  final List<MenuItem> menu;
  final Map<String, double> perDay;
  final Map<String, String> suppliers;
  const PurchaseData({this.stock = const {}, this.menu = const [], this.perDay = const {}, this.suppliers = const {}});

  PurchasePlan plan(int days) =>
      PurchasePlan.build(stock: stock, menu: menu, perDay: perDay, suppliers: suppliers, days: days);

  static const historyDays = 14;

  static Future<PurchaseData> load() async {
    const wait = Duration(seconds: 12);
    final now = DateTime.now();
    final base = await Future.wait([
      AppScope.col('inventoryItems').get(),
      AppScope.col('menuItems').get(),
    ]).timeout(wait);
    final stock = {for (final d in base[0].docs) d.id: InventoryItem.fromDoc(d)};
    final menu = [for (final d in base[1].docs) MenuItem.fromDoc(d)];
    // Без журнала (нет связи) заявка всё равно полезна: стопы и пороги.
    var perDay = const <String, double>{};
    var suppliers = const <String, String>{};
    try {
      final since = Timestamp.fromDate(now.subtract(const Duration(days: historyDays)));
      final snap = await AppScope.col('inventoryMovements').where('createdAt', isGreaterThanOrEqualTo: since).get().timeout(wait);
      perDay = usageOf([for (final d in snap.docs) d.data()], stock, now);
    } catch (_) {}
    try {
      final since = Timestamp.fromDate(now.subtract(const Duration(days: 120)));
      final snap = await AppScope.col('inventoryMovements')
          .where('type', isEqualTo: 'receipt')
          .where('createdAt', isGreaterThanOrEqualTo: since)
          .get()
          .timeout(wait);
      suppliers = suppliersOf([for (final d in snap.docs) d.data()]);
    } catch (_) {}
    return PurchaseData(stock: stock, menu: menu, perDay: perDay, suppliers: suppliers);
  }

  static const _out = {'writeoff', 'production', 'processing'};
  static DateTime? _at(Map<String, dynamic> m) => m['createdAt'] is Timestamp ? (m['createdAt'] as Timestamp).toDate() : null;
  static bool _live(Map<String, dynamic> m) => m['cancelled'] != true && m['cancelOf'] == null;

  /// Средний расход в день. Делим на дни, за которые есть журнал: у нового
  /// заведения неделя продаж — это неделя, а не две.
  static Map<String, double> usageOf(List<Map<String, dynamic>> moves, Map<String, InventoryItem> stock, DateTime now) {
    final used = <String, double>{};
    DateTime? first;
    for (final m in moves) {
      final id = '${m['itemId'] ?? ''}', delta = m['delta'];
      final item = stock[id];
      if (item == null || delta is! num || delta >= 0 || !_out.contains(m['type']) || !_live(m)) continue;
      final at = _at(m);
      if (at != null && (first == null || at.isBefore(first))) first = at;
      final unit = InventoryUnitX.fromName(m['unit'] as String?);
      final q = unit.compatibleWith(item.unit) ? unit.convertTo(-delta.toDouble(), item.unit) : -delta.toDouble();
      used[id] = (used[id] ?? 0) + q;
    }
    if (first == null) return const {};
    final days = (now.difference(first).inHours / 24).clamp(2, historyDays);
    return used.map((id, q) => MapEntry(id, q / days));
  }

  /// У кого продукт брали в последний раз.
  static Map<String, String> suppliersOf(List<Map<String, dynamic>> receipts) {
    final last = <String, (DateTime, String)>{};
    for (final m in receipts) {
      final id = '${m['itemId'] ?? ''}', who = '${m['supplier'] ?? ''}'.trim(), at = _at(m);
      if (id.isEmpty || who.isEmpty || at == null || !_live(m)) continue;
      final was = last[id];
      if (was == null || at.isAfter(was.$1)) last[id] = (at, who);
    }
    return last.map((id, v) => MapEntry(id, v.$2));
  }
}
