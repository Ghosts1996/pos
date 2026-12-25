import '../build_info.dart';
import '../models/inventory_models.dart';
import '../utils/sale_kind.dart' show SaleKind;
import '../models/session_model.dart';
import '../utils/hourly.dart';
import 'app_scope.dart';
import 'firestore_service.dart';
import 'stock_writeoff.dart';

/// Бой посуды (SaaS): разбили — со склада уходит сразу, а не при оплате:
/// посуды уже нет, даже если гость платить не станет. Берём с гостя — в счёте
/// появляется строка с ценой; уберут её — остаток не вернётся, и это верно.
class WareBreak {
  WareBreak._();

  /// Начало номера строки счёта; дальше — продукт склада.
  static const linePrefix = 'zalpos_ware_';
  static const reason = 'Бой / брак';

  static bool isLine(OrderItem i) => i.menuItemId.startsWith(linePrefix);

  static String? _tenant;
  static bool _has = false;

  /// Есть ли в заведении посуда: без неё кнопка в счёте не нужна.
  static Future<bool> available() async {
    if (!kSaasMode) return false;
    if (_has && _tenant == AppScope.tenantId) return true;
    try {
      final snap = await AppScope.col('inventoryItems').where('ware', isEqualTo: true).limit(1).get();
      _tenant = AppScope.tenantId;
      return _has = snap.docs.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Строка счёта: услуга (не на кухню), без скидок и бонусов.
  static OrderItem line(InventoryItem item, int qty, double price, {String employeeId = ''}) => HourlyLines.served(OrderItem(
        menuItemId: '$linePrefix${item.id}',
        name: 'Бой посуды: ${item.name}',
        price: price,
        qty: qty,
        noPromo: true,
        kind: SaleKind.service,
        by: employeeId.isEmpty ? const {} : {employeeId: qty},
        since: HourlyLines.now(),
      ));

  /// [broken] — посуда и сколько; [price] — сколько взять с гостя за штуку
  /// (0 — не берём). Сначала строка в счёт: счёт закрыли — списания тоже нет.
  static Future<void> post(List<(InventoryItem item, int qty, double price)> broken,
      {required String employeeName, String employeeId = '', SessionModel? session}) async {
    final charge = [for (final (i, q, p) in broken) if (session != null && p > 0) line(i, q, p, employeeId: employeeId)];
    if (charge.isNotEmpty) await FirestoreService().addReadyLines(session!.id, charge);
    final doc = WriteOffDoc();
    for (final (i, q, _) in broken) {
      doc.add(i, q.toDouble());
    }
    await StockWriteOff.post(doc, {for (final (i, _, _) in broken) i.id: i},
        reason: reason,
        comment: [if (session != null) session.tableName, if (charge.isNotEmpty) 'взято с гостя'].join(', '),
        employeeName: employeeName);
  }
}
