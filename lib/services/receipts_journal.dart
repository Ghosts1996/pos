import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'net_status.dart';
import '../data/app_db.dart';
import '../models/inventory_models.dart';
import '../utils/parse.dart' show tidy;
import '../utils/recipe_math.dart' show averagedCost;
import 'app_scope.dart';
import 'audit_log_service.dart';
import 'firestore_service.dart';

double _r2(double v) => (v * 100).roundToDouble() / 100;

/// Поступление: одна накладная (или один приход со сканера и вручную).
class ReceiptDoc {
  final String id;
  final List<InventoryMovement> lines;
  const ReceiptDoc(this.id, this.lines);

  DateTime get at => lines.first.createdAt;
  String get supplier => lines.first.supplier;
  String get who => lines.first.employeeName;

  /// Строки, которые не отменили.
  List<InventoryMovement> get live => [for (final l in lines) if (!l.cancelled) l];
  double get sum => _r2(live.fold(0, (a, l) => a + lineSum(l)));

  static double lineSum(InventoryMovement l) => _r2(l.unit.convertTo(l.delta, l.unit.priceUnit) * l.unitCost);

  /// «Накладная № 15 от 20.12.2026, ООО «Вода»» — без поставщика: он и так
  /// в заголовке; у прихода без номера — пусто.
  String get note {
    var s = lines.first.reason.trim();
    if (supplier.isNotEmpty) s = s.replaceFirst(', $supplier', '').replaceFirst(supplier, '').trim();
    return RegExp(r'^(приход|поступление)?[\s:,—-]*$', caseSensitive: false).hasMatch(s) ? '' : s;
  }
}

/// Журнал поступлений склада (только SaaS): что, когда и от кого пришло, и
/// исправление ошибок. Считает так же, как сервер (saas-gateway/stock.js,
/// fixPlan): остаток и средняя цена — как если бы приход провели правильно.
class ReceiptsJournal {
  static final _db = AppDb.instance;

  static Stream<List<InventoryMovement>> stream({int limit = 300}) => AppScope.col('inventoryMovements')
      .where('type', isEqualTo: 'receipt')
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots()
      .map((s) => [for (final d in s.docs) InventoryMovement.fromDoc(d)]);

  /// Строки одной накладной проведены разом и с одним ключом. [whole] —
  /// строк меньше предела, то есть последняя накладная поместилась целиком.
  static List<ReceiptDoc> group(List<InventoryMovement> moves, {bool whole = true}) {
    final by = <String, List<InventoryMovement>>{};
    for (final m in moves) {
      final id = m.invoiceKey.isEmpty ? m.id : '${m.invoiceKey}@${m.createdAt.millisecondsSinceEpoch}';
      (by[id] ??= []).add(m);
    }
    final docs = [
      for (final e in by.entries) ReceiptDoc(e.key, e.value..sort((a, b) => a.itemName.toLowerCase().compareTo(b.itemName.toLowerCase()))),
    ];
    if (!whole && docs.length > 1) docs.removeLast();
    return docs;
  }

  static double _avg(double have, double old, double add, double cost) {
    if (cost <= 0) return old;
    if (have <= 0 || old <= 0) return _r2(cost);
    return _r2(averagedCost(have: have, oldCost: old, output: add, batchCost: cost));
  }

  /// Что станет с остатком и средней ценой, если приход [m] был на [qty] по
  /// [price]. cost == null — цену закупки после этого прихода уже меняли, её
  /// не трогаем.
  static ({double quantity, double? cost}) plan(InventoryMovement m, InventoryItem item, {required double qty, required double price}) {
    final have = m.resultingQty - m.delta;
    final was = _avg(have, m.prevCost, m.delta, m.unitCost);
    final next = _avg(have, m.prevCost, qty, price);
    return (
      quantity: tidy(item.quantity + m.unit.convertTo(qty - m.delta, item.unit)),
      cost: next > 0 && (was - item.costPrice).abs() < 0.006 && next != item.costPrice ? next : null,
    );
  }

  static void _online() {
    if (!NetStatus.online.value) throw StateError('Нет связи. Исправить приход можно, когда касса снова на связи');
  }

  static String reasonFor(String reason, String was, String now) {
    if (was.isEmpty || !reason.contains(was)) return reason;
    return now.isNotEmpty ? reason.replaceFirst(was, now) : reason.replaceFirst(', $was', '').replaceFirst(was, '').trim();
  }

  /// Исправить строку прихода. [expiresAt] — «ГГГГ-ММ-ДД», пусто — без срока,
  /// null — не менять. Бросает [ReceiptMinus], если часть прихода уже
  /// израсходована и остаток уйдёт в минус (без [force]).
  static Future<({double after, bool priceKept})> fix(
    InventoryMovement m, {
    required double qty,
    required double price,
    String? expiresAt,
    bool force = false,
    required String employeeName,
  }) async {
    _online();
    if (qty <= 0) throw ArgumentError('Количество должно быть больше нуля');
    final moveRef = AppScope.col('inventoryMovements').doc(m.id);
    final itemRef = AppScope.col('inventoryItems').doc(m.itemId);
    late InventoryMovement was;
    late InventoryUnit unit;
    var after = 0.0;
    var kept = false;
    await _db.runTransaction((tx) async {
      // Остаток — первым: другая касса исправила приход между двумя чтениями —
      // увидим уже новую строку, а не «старый приход и новый остаток».
      final itemSnap = await tx.get(itemRef);
      final moveSnap = await tx.get(moveRef);
      if (!moveSnap.exists) throw StateError('Этого прихода уже нет');
      was = InventoryMovement.fromDoc(moveSnap);
      if (!was.canFixPrice) throw StateError('Эту строку уже отменили');
      final to = tidy(qty);
      if (!itemSnap.exists && to != was.delta) {
        throw StateError('Этого продукта уже нет на складе, количество исправить нельзя');
      }
      final now = Timestamp.fromDate(DateTime.now());
      final move = <String, dynamic>{
        if (price != was.unitCost) 'unitCost': price,
        if (expiresAt != null && expiresAt != was.expiresAt) 'expiresAt': expiresAt.isEmpty ? FieldValue.delete() : expiresAt,
        if (to != was.delta) ...{
          'delta': to,
          'resultingQty': tidy(was.resultingQty + to - was.delta),
          'wasQty': was.wasQty ?? was.delta,
          'fixedAt': now,
        },
      };
      if (move.isNotEmpty) tx.update(moveRef, move);
      if (!itemSnap.exists) return;
      final item = InventoryItem.fromDoc(itemSnap);
      unit = item.unit;
      final p = plan(was, item, qty: to, price: price);
      after = p.quantity;
      if (to < was.delta && after < -1e-9 && !force) throw ReceiptMinus(item.name, after, unit);
      kept = p.cost == null && price != was.unitCost;
      if (to != was.delta || p.cost != null) {
        tx.update(itemRef, {if (to != was.delta) 'quantity': after, if (p.cost != null) 'costPrice': p.cost, 'updatedAt': now});
      }
    });
    if (price != was.unitCost) {
      unawaited(AuditLogService.instance.log(action: 'stock_price_changed', employeeName: employeeName, details: {
        'itemId': m.itemId,
        'item': m.itemName,
        'unit': m.unit.priceUnit.name,
        'from': was.unitCost,
        'to': price,
        'receipt': true,
      }));
    }
    if (tidy(qty) != was.delta) {
      unawaited(AuditLogService.instance.log(action: 'stock_receipt_fixed', employeeName: employeeName, details: {
        'itemId': m.itemId,
        'item': m.itemName,
        'unit': m.unit.name,
        'from': was.delta,
        'to': tidy(qty),
      }));
      try {
        await FirestoreService().syncStopList(m.itemId, after, unit);
      } catch (_) {}
    }
    return (after: after, priceKept: kept);
  }

  /// Поставщик у всего поступления.
  static Future<void> setSupplier(ReceiptDoc doc, String supplier) async {
    _online();
    final name = supplier.trim();
    final batch = _db.batch();
    for (final l in doc.live) {
      batch.update(AppScope.col('inventoryMovements').doc(l.id), {'supplier': name, 'reason': reasonFor(l.reason, l.supplier, name)});
    }
    await batch.commit().timeout(const Duration(seconds: 15));
  }

  /// Отменить поступление целиком: строки по одной, уже отменённые
  /// пропускаем — повторное нажатие ничего не задвоит.
  static Future<int> cancel(ReceiptDoc doc, {required String employeeName}) async {
    _online();
    var n = 0;
    for (final l in doc.live) {
      await FirestoreService().cancelInventoryMovement(l, employeeName: employeeName);
      n++;
    }
    return n;
  }
}

/// После исправления остаток стал бы меньше нуля.
class ReceiptMinus implements Exception {
  final String item;
  final double after;
  final InventoryUnit unit;
  const ReceiptMinus(this.item, this.after, this.unit);
}
