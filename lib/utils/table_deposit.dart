import '../models/session_model.dart';
import 'sale_kind.dart';
import 'service_charge.dart';

/// Депозит стола (SaaS): минимальная сумма заказа за столом. Сумму задают
/// у стола (Админ → «Депозиты и долги» → «Депозит стола»), включают в
/// настройках. Перед оплатой касса сравнивает счёт с депозитом:
/// • «сгорает» — недобор встаёт в счёт строкой «Депозит стола
///   (не израсходован)» (услуга, без скидок и бонусов);
/// • «не сгорает» — строки нет, кассир видит, сколько не дозаказали.
class TableDeposit {
  TableDeposit._();

  static const lineId = 'zalpos_table_deposit';

  static bool isLine(OrderItem i) => i.menuItemId == lineId;

  /// Сколько заказано в зачёт депозита: позиции со скидкой чека, без
  /// процента за обслуживание, доставки и самой строки депозита.
  static double orderedOf(Iterable<OrderItem> items, double discountPercent) =>
      ServiceCharge.baseOf(items.where((i) => !isLine(i)), discountPercent);

  /// Недобор до депозита, целые копейки; 0 — депозит выбран.
  static double shortfall(double deposit, double ordered) {
    if (deposit <= 0) return 0;
    final s = deposit - ordered;
    return s > 0.004 ? (s * 100).roundToDouble() / 100 : 0;
  }

  static OrderItem line(double amount) => OrderItem(
        menuItemId: lineId,
        name: 'Депозит стола (не израсходован)',
        price: amount,
        qty: 1,
        noPromo: true,
        kind: SaleKind.kitchen,
        ready: 1,
        sent: 1,
        accepted: 1,
        served: 1,
      );

  /// Поставить, пересчитать или убрать строку недобора. [burn] — недобор
  /// сгорает. Возвращает true, если позиции изменились.
  static bool syncList(List<OrderItem> items, {required double deposit, required bool burn, double discountPercent = 0}) {
    final had = items.where(isLine).toList();
    final rest = items.where((i) => !isLine(i)).toList();
    final short = burn && rest.isNotEmpty ? shortfall(deposit, orderedOf(rest, discountPercent)) : 0.0;
    if (short <= 0) {
      if (had.isEmpty) return false;
      items.removeWhere(isLine);
      return true;
    }
    if (had.length == 1 && had.first.price == short && had.first.qty == 1) return false;
    items.removeWhere(isLine);
    // Перед строкой «Обслуживание», если она есть: та — всегда последняя.
    final at = items.indexWhere(ServiceCharge.isLine);
    if (at >= 0) {
      items.insert(at, line(short));
    } else {
      items.add(line(short));
    }
    return true;
  }
}
