import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../models/purchase_order.dart';
import '../utils/purchase_plan.dart';
import 'app_scope.dart';
import 'people_directory.dart';

/// Данные для заявки на закупку: склад, меню, расход и поставщики.
class PurchaseData {
  final Map<String, InventoryItem> stock;
  final List<MenuItem> menu;
  final Map<String, double> perDay;
  final Map<String, String> suppliers;

  /// Заказы в пути и сколько чего по ним ещё ждём.
  final List<PurchaseOrder> orders;
  final Map<String, double> onWay;
  const PurchaseData(
      {this.stock = const {}, this.menu = const [], this.perDay = const {}, this.suppliers = const {}, this.orders = const [], this.onWay = const {}, this.receipts = const []});

  /// Приходы за 120 дней: по ним видно, что из заказанного уже приехало.
  final List<Map<String, dynamic>> receipts;

  PurchaseData withOrders(List<PurchaseOrder> orders, Map<String, double> onWay) => PurchaseData(
      stock: stock, menu: menu, perDay: perDay, suppliers: suppliers, orders: orders, onWay: onWay, receipts: receipts);

  PurchaseData withSupplier(String itemId, String who) => PurchaseData(
      stock: stock, menu: menu, perDay: perDay, suppliers: {...suppliers, itemId: who}, orders: orders, onWay: onWay, receipts: receipts);

  PurchasePlan plan(int days) =>
      PurchasePlan.build(stock: stock, menu: menu, perDay: perDay, suppliers: suppliers, onWay: onWay, days: days);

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
    var receipts = const <Map<String, dynamic>>[];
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
      receipts = [for (final d in snap.docs) d.data()];
      suppliers = suppliersOf(receipts);
    } catch (_) {}
    // Поставщик, которого вписали руками, главнее последнего прихода.
    suppliers = {
      ...suppliers,
      for (final d in base[0].docs)
        if ('${d.data()['supplier'] ?? ''}'.trim().isNotEmpty) d.id: '${d.data()['supplier']}'.trim(),
    };
    var orders = const <PurchaseOrder>[];
    var onWay = const <String, double>{};
    try {
      final snap = await _orders.where('status', isEqualTo: 'sent').get().timeout(wait);
      final open = [for (final d in snap.docs) PurchaseOrder.fromMap(d.id, d.data())];
      final t = PurchaseOrder.track(open, receipts, stock, now);
      onWay = t.onWay;
      orders = [for (final o in open) if (!t.done.contains(o.id)) o]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      // Приехал и проведён обычной накладной — закрываем сам.
      for (final id in t.done) {
        unawaited(setOrderStatus(id, 'received').catchError((Object _) {}));
      }
    } catch (_) {}
    return PurchaseData(stock: stock, menu: menu, perDay: perDay, suppliers: suppliers, orders: orders, onWay: onWay, receipts: receipts);
  }

  static CollectionReference<Map<String, dynamic>> get _orders => AppScope.col('purchaseOrders');

  /// Запомнить отправленный заказ — по одному на поставщика. Возвращает
  /// номера: нажали «Не отправили» — их же и отменим. Без связи запись
  /// уйдёт на сервер потом, экран не ждёт.
  static List<String> placeOrders(List<PurchaseLine> lines) {
    final groups = <String, List<PurchaseLine>>{};
    for (final l in lines) {
      (groups[l.supplier] ??= []).add(l);
    }
    final ids = <String>[];
    for (final own in groups.values) {
      final ref = _orders.doc();
      final by = Pd.who(Pd.actorName);
      unawaited(ref.set({
        ...PurchaseOrder.of(own, at: DateTime.now()).toMap(),
        if (by.isNotEmpty) 'by': by,
      }).catchError((Object _) {}));
      ids.add(ref.id);
    }
    return ids;
  }

  static Future<void> setOrderStatus(String id, String status) async =>
      _orders.doc(id).update({'status': status, 'closedAt': Timestamp.fromDate(DateTime.now())});

  /// У кого берём этот продукт; пусто — снова по последнему приходу.
  static Future<void> setSupplier(String itemId, String supplier) async =>
      AppScope.col('inventoryItems').doc(itemId).update({'supplier': supplier.trim()});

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
      if (item == null || delta is! num || !_live(m)) continue;
      // refund — чек вернули или открыли заново: этого расхода не было.
      final back = m['type'] == 'refund' && delta > 0;
      if (!back && (delta >= 0 || !_out.contains(m['type']))) continue;
      final at = _at(m);
      if (at != null && (first == null || at.isBefore(first))) first = at;
      final unit = InventoryUnitX.fromName(m['unit'] as String?);
      final q = unit.compatibleWith(item.unit) ? unit.convertTo(-delta.toDouble(), item.unit) : -delta.toDouble();
      used[id] = (used[id] ?? 0) + q;
    }
    if (first == null) return const {};
    final days = (now.difference(first).inHours / 24).clamp(2, historyDays);
    return used.map((id, q) => MapEntry(id, q <= 0 ? 0 : q / days));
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
