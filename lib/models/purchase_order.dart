import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';

import '../utils/purchase_plan.dart';
import 'inventory_models.dart';
import 'invoice_doc.dart';

/// Строка заказа: сколько продукта ждём, в единицах склада.
class PurchaseOrderLine {
  final String itemId;
  final String name;
  final InventoryUnit unit;
  final double qty;

  /// Упаковка, которой заказали; 0 — неизвестна.
  final double pack;
  const PurchaseOrderLine({required this.itemId, required this.name, required this.unit, required this.qty, this.pack = 0});

  factory PurchaseOrderLine.fromMap(Map<String, dynamic> m) => PurchaseOrderLine(
        itemId: '${m['itemId'] ?? ''}',
        name: '${m['name'] ?? ''}',
        unit: InventoryUnitX.fromName(m['unit'] as String?),
        qty: (m['qty'] as num?)?.toDouble() ?? 0,
        pack: (m['pack'] as num?)?.toDouble() ?? 0,
      );

  Map<String, dynamic> toMap() =>
      {'itemId': itemId, 'name': name, 'unit': unit.name, 'qty': qty, if (pack > 0) 'pack': pack};
}

/// Заказ, отправленный поставщику (tenants/{t}/purchaseOrders). Пока он в
/// пути, касса не просит заказать то же самое второй раз.
class PurchaseOrder {
  final String id;
  final String supplier;
  final List<PurchaseOrderLine> lines;
  final DateTime createdAt;

  /// sent — в пути, received — приехал, cancelled — отменили.
  final String status;
  const PurchaseOrder(
      {required this.id, this.supplier = '', this.lines = const [], required this.createdAt, this.status = 'sent'});

  /// Дольше этого заказ уже не ждём: продукты снова попадают в заявку.
  static const waitDays = 10;
  bool staleAt(DateTime now) => now.difference(createdAt).inDays >= waitDays;

  factory PurchaseOrder.fromMap(String id, Map<String, dynamic> m) => PurchaseOrder(
        id: id,
        supplier: '${m['supplier'] ?? ''}',
        status: '${m['status'] ?? 'sent'}',
        createdAt: m['createdAt'] is Timestamp ? (m['createdAt'] as Timestamp).toDate() : DateTime.now(),
        lines: [
          for (final l in (m['lines'] is List ? m['lines'] as List : const []))
            if (l is Map) PurchaseOrderLine.fromMap(Map<String, dynamic>.from(l)),
        ],
      );

  factory PurchaseOrder.of(List<PurchaseLine> lines, {String id = '', required DateTime at}) => PurchaseOrder(
        id: id,
        supplier: lines.isEmpty ? '' : lines.first.supplier,
        createdAt: at,
        lines: [
          for (final l in lines)
            PurchaseOrderLine(itemId: l.item.id, name: l.item.name, unit: l.item.unit, qty: l.order, pack: l.pack),
        ],
      );

  Map<String, dynamic> toMap() => {
        'supplier': supplier,
        'status': status,
        'createdAt': Timestamp.fromDate(createdAt),
        'lines': [for (final l in lines) l.toMap()],
      };

  /// Готовый приход: осталось сверить с тем, что привезли, и провести.
  /// Упаковки — штуками, граммы — килограммами: так пишут в накладной.
  InvoiceDoc toInvoice(Map<String, InventoryItem> stock) => InvoiceDoc(
        supplier: supplier,
        via: 'order',
        fixedKey: 'order|$id',
        lines: [
          for (final l in lines)
            if (stock[l.itemId] case final InventoryItem item) _invoiceLine(l, item),
        ],
      );

  static InvoiceLine _invoiceLine(PurchaseOrderLine l, InventoryItem item) {
    final n = l.pack > 0 ? l.qty / l.pack : 0.0;
    final packs = l.unit != InventoryUnit.pcs && n >= 1 && (n - n.round()).abs() < 1e-6;
    final unit = packs ? InventoryUnit.pcs : l.unit.priceUnit;
    double money(double v) => (v * 100).roundToDouble() / 100;
    return InvoiceLine(
      name: l.name.isEmpty ? item.name : l.name,
      itemId: item.id,
      qty: packs ? n.roundToDouble() : l.unit.convertTo(l.qty, unit),
      unit: unit,
      unitLabel: unit.label,
      pack: packs ? l.unit.convertTo(l.pack, item.unit) : 0,
      price: money(packs ? item.costOf(l.pack, l.unit) : item.costPrice),
      fixed: true,
    );
  }

  /// Сколько каждого продукта ещё едет и какие заказы уже приехали целиком:
  /// приход могли провести и по накладной, не открывая заказ. [receipts] —
  /// строки журнала склада; сначала закрываются старые заказы.
  static ({Map<String, double> onWay, Set<String> done}) track(
      Iterable<PurchaseOrder> orders, Iterable<Map<String, dynamic>> receipts, Map<String, InventoryItem> stock, DateTime now) {
    final came = <String, List<(DateTime, double)>>{};
    for (final m in receipts) {
      final item = stock['${m['itemId'] ?? ''}'], at = m['createdAt'], delta = m['delta'];
      if (item == null || at is! Timestamp || delta is! num || delta <= 0) continue;
      if (m['cancelled'] == true || m['cancelOf'] != null) continue;
      final u = InventoryUnitX.fromName(m['unit'] as String?);
      (came[item.id] ??= [])
          .add((at.toDate(), u.compatibleWith(item.unit) ? u.convertTo(delta.toDouble(), item.unit) : delta.toDouble()));
    }
    final onWay = <String, double>{};
    final done = <String>{};
    final open = [for (final o in orders) if (o.status == 'sent') o]..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final o in open) {
      var waiting = false, known = false;
      for (final l in o.lines) {
        final item = stock[l.itemId];
        if (item == null) continue;
        known = true;
        final want = l.unit.compatibleWith(item.unit) ? l.unit.convertTo(l.qty, item.unit) : l.qty;
        var need = want;
        final list = came[item.id] ?? [];
        for (var k = 0; k < list.length && need > 1e-9; k++) {
          final (at, q) = list[k];
          if (q <= 0 || at.isBefore(o.createdAt)) continue;
          final take = math.min(q, need);
          need -= take;
          list[k] = (at, q - take);
        }
        // Привезли чуть меньше (вес) — строку считаем закрытой.
        if (need <= want * .1) continue;
        waiting = true;
        if (!o.staleAt(now)) onWay[item.id] = (onWay[item.id] ?? 0) + need;
      }
      if (known && !waiting) done.add(o.id);
    }
    return (onWay: onWay, done: done);
  }
}
