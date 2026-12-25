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
/// (OrderItem.by), ставка — та, что была в меню, когда чек закрыли
/// (MenuItem.bonusAt): подняли бонус в конце месяца — прошлые продажи по
/// прежнему.
///  • [MenuItem.staffBonus] — рубли за каждую штуку (у почасовой — за час);
///  • [MenuItem.staffBonusPct] — процент от суммы, которую гость за неё
///    заплатил: со скидкой чека и только деньгами, как у процента с продаж
///    (PayrollSales) — оплата бонусами и «за счёт заведения» не в счёт.
/// Возвраты, чеки без оплаты и целиком за счёт заведения не считаются.
/// [returns], [periodEnd] — как в PayrollSales.attribute.
Map<String, ItemBonus> itemBonuses(Iterable<SessionModel> sessions, Map<String, MenuItem> menu,
    {Iterable<SessionModel> returns = const [], DateTime? periodEnd}) {
  final out = <String, ItemBonus>{};
  void add(SessionModel s, int sign) {
    final paid = PayrollSales.moneyShare(s);
    if (paid <= 0) return;
    for (final line in s.orderItems) {
      final m = menu[line.menuItemId];
      if (m == null || line.qty <= 0) continue;
      final (rub, pct) = m.bonusAt(s.closedAt);
      if (rub <= 0 && pct <= 0) continue;
      final by = {for (final e in line.by.entries) if (e.value > 0) e.key: e.value};
      if (by.isEmpty) continue;
      // Следующие часы почасовой услуги касса добавляет сама — они за тем,
      // кто её начал.
      if (m.hourly) {
        final rest = line.qty - by.values.fold<int>(0, (a, q) => a + q);
        if (rest > 0) by[by.keys.first] = by[by.keys.first]! + rest;
      }
      final discount = PromoPolicy.restricted(line) ? 0.0 : s.discountPercent / 100;
      final perPiece = pct > 0 ? line.price * (1 - discount) * paid * pct / 100 : rub;
      var left = line.qty;
      by.forEach((employeeId, n) {
        final qty = n < left ? n : left;
        if (qty <= 0) return;
        left -= qty;
        final b = out.putIfAbsent(employeeId, ItemBonus.new);
        b.amount += perPiece * qty * sign;
        b.qtyByItem[m.name] = (b.qtyByItem[m.name] ?? 0) + qty * sign;
      });
    }
  }

  for (final s in sessions) {
    if (PayrollSales.counts(s, periodEnd: periodEnd)) add(s, 1);
  }
  for (final s in returns) {
    add(s, -1);
  }
  for (final b in out.values) {
    b.amount = (b.amount * 100).roundToDouble() / 100;
  }
  return out;
}
