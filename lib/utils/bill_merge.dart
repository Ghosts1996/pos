import '../models/session_model.dart';
import 'hourly.dart';
import 'service_charge.dart';
import 'table_deposit.dart';

/// Объединить два счёта: гости пересели вместе или разделили счёт по ошибке.
class BillMerge {
  BillMerge._();

  /// Почему эти счета не объединить; null — можно. [into] остаётся открытым,
  /// [from] вливается в него.
  static String? problem(SessionModel into, SessionModel from) {
    if (into.id == from.id) return 'Это один и тот же счёт';
    if (into.status != 'active' || from.status != 'active') return 'Один из счетов уже закрыт';
    if (into.isTakeaway || from.isTakeaway) return 'Заказ с собой и доставку объединить со столом нельзя';
    if (into.billReceipt != null || from.billReceipt != null) return 'По одному из счетов уже пробит кассовый чек. Откройте его оплату и отмените чек';
    if (into.training != from.training) return 'Учебный счёт с настоящим не объединяют';
    if (from.guestPaidTotal > 0.004 || from.advancePaid > 0.004) {
      return 'По этому счёту гость уже внёс деньги — откройте его и присоедините к нему второй';
    }
    if ((into.discountPercent - from.discountPercent).abs() > 0.004) {
      return 'У счетов разные скидки — сделайте одинаковую и попробуйте снова';
    }
    return null;
  }

  /// Позиции общего счёта. Одинаковые строки складываются вместе с отметками
  /// кухни; строки, которые касса считает сама, пересчитаются заново.
  /// [sameTable] — счета за одним столом: время кабинки продолжает идти.
  static List<OrderItem> items(List<OrderItem> into, List<OrderItem> from, {required bool sameTable}) {
    final out = [for (final i in into) if (!_auto(i)) i];
    final add = [for (final i in from) if (!_auto(i)) i];
    for (var line in add) {
      if (line.hourly && (!sameTable || out.any((i) => i.hourly && i.lineId == line.lineId))) {
        final one = [line];
        HourlyLines.stop(one, line.lineId);
        line = one.first;
      }
      if (HourlyLines.isCabin(line) && out.any((i) => i.lineId == line.lineId)) line = HourlyLines.archived(line, out);
      final k = out.indexWhere((i) => _same(i, line));
      k < 0 ? out.add(line) : out[k] = _sum(out[k], line);
    }
    return out;
  }

  static bool _auto(OrderItem i) => ServiceCharge.isLine(i) || TableDeposit.isLine(i);

  static bool _same(OrderItem a, OrderItem b) =>
      a.lineId == b.lineId &&
      a.name == b.name &&
      a.price == b.price &&
      a.note == b.note &&
      a.hold == b.hold &&
      a.course == b.course &&
      !a.hourly &&
      !b.hourly;

  static OrderItem _sum(OrderItem a, OrderItem b) {
    final m = a.toMap(), n = b.toMap();
    final by = {...a.by};
    b.by.forEach((id, q) => by[id] = (by[id] ?? 0) + q);
    int plus(int x, int y) => x + y;
    return OrderItem.fromMap({
      ...n,
      ...m,
      'qty': a.qty + b.qty,
      'ready': plus(a.ready, b.ready),
      'sent': plus(a.sent, b.sent),
      'accepted': plus(a.accepted, b.accepted),
      'served': plus(a.served, b.served),
      'draft': plus(a.draft, b.draft),
      'by': by,
    });
  }
}
