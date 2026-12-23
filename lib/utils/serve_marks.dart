import '../models/delivery_status.dart';
import '../models/session_model.dart';
import 'hourly.dart';
import 'sale_kind.dart';
import 'service_charge.dart';
import 'table_deposit.dart';
import 'time_cafe.dart';

/// Отметка «Подано гостю» прямо в счёте стола (SaaS): официант отдал блюдо —
/// нажал кружок у строки, строка позеленела. Экран «Кухня и бар» для этого не
/// нужен, но если кухня им пользуется, отметки у них общие: поданное с экрана
/// кухни уходит само.
class ServeMarks {
  ServeMarks._();

  /// Строка, которую подают гостю: блюдо, напиток, кальян. Плата за время,
  /// обслуживание, доставку и услуги — нет.
  static bool isLine(OrderItem i) =>
      i.menuItemId.isNotEmpty &&
      !i.hourly &&
      i.kind != SaleKind.service &&
      !ServiceCharge.isLine(i) &&
      !TableDeposit.isLine(i) &&
      i.menuItemId != TimeCafe.lineId &&
      i.menuItemId != HourlyLines.cabinLineId &&
      i.menuItemId != kDeliveryFeeItemId;

  /// Сколько штук подано и сколько всего подавать.
  static ({int served, int total}) progress(Iterable<OrderItem> items) {
    var served = 0, total = 0;
    for (final i in items) {
      if (!isLine(i)) continue;
      total += i.qty;
      served += i.served;
    }
    return (served: served, total: total);
  }

  /// Строки, которые можно отметить сейчас.
  static List<OrderItem> pending(Iterable<OrderItem> items) =>
      [for (final i in items) if (isLine(i) && i.toGive > 0) i];

  /// Цеха, которые в этом счёте уже работали на экране «Кухня и бар». У них
  /// «подано» раньше «Готово» — повод переспросить: вдруг нажали не ту строку.
  static Set<String> kitchenScreens(Iterable<OrderItem> items) =>
      {for (final i in items) if (isLine(i) && i.seenByKitchen) i.effectiveKind};

  /// Цех ещё не отметил «Готово», а мы уже подаём.
  static bool early(OrderItem i, Set<String> screens) =>
      i.toGive > 0 && i.pending > 0 && screens.contains(i.effectiveKind);

  /// «подано в 21:15», «подано 2 из 3».
  static String label(OrderItem i) {
    if (i.served < i.qty) return 'подано ${i.served} из ${i.qty}';
    final t = i.servedAt;
    if (t == null) return 'подано';
    return 'подано в ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  }
}
