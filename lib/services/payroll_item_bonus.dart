import '../models/menu_models.dart';
import '../models/session_model.dart';
import '../utils/promo_policy.dart';
import 'payroll_sales.dart';

/// Бонусы за продажу позиций одного сотрудника: сумма и сколько каких
/// позиций продал.
class ItemBonus {
  double amount = 0;
  final Map<String, int> qtyByItem = {};
}

/// Бонусы за продажу позиций по сотрудникам. Начисляется автору штук в счёте
/// (OrderItem.by), ставка — текущая из меню:
///  • [MenuItem.staffBonus] — рубли за каждую штуку (у почасовой — за час);
///  • [MenuItem.staffBonusPct] — процент от суммы, которую гость за неё
///    заплатил: со скидкой чека и только деньгами, как у процента с продаж
///    (PayrollSales) — оплата бонусами и «за счёт заведения» не в счёт.
/// Возвраты и чеки без оплаты не считаются.
Map<String, ItemBonus> itemBonuses(Iterable<SessionModel> sessions, Map<String, MenuItem> menu) {
  final out = <String, ItemBonus>{};
  for (final s in sessions) {
    if (s.status == 'cancelled' || s.refunded || s.closedWithoutPayment) continue;
    final paid = PayrollSales.moneyShare(s);
    for (final line in s.orderItems) {
      final m = menu[line.menuItemId];
      if (m == null || line.qty <= 0 || (m.staffBonus <= 0 && m.staffBonusPct <= 0)) continue;
      final by = {for (final e in line.by.entries) if (e.value > 0) e.key: e.value};
      if (by.isEmpty) continue;
      // Следующие часы почасовой услуги касса добавляет сама — они за тем,
      // кто её начал.
      if (m.hourly) {
        final rest = line.qty - by.values.fold<int>(0, (a, q) => a + q);
        if (rest > 0) by[by.keys.first] = by[by.keys.first]! + rest;
      }
      final discount = PromoPolicy.restricted(line) ? 0.0 : s.discountPercent / 100;
      final perPiece =
          m.staffBonusPct > 0 ? line.price * (1 - discount) * paid * m.staffBonusPct / 100 : m.staffBonus;
      by.forEach((employeeId, qty) {
        final b = out.putIfAbsent(employeeId, ItemBonus.new);
        b.amount += perPiece * qty;
        b.qtyByItem[m.name] = (b.qtyByItem[m.name] ?? 0) + qty;
      });
    }
  }
  for (final b in out.values) {
    b.amount = (b.amount * 100).roundToDouble() / 100;
  }
  return out;
}
