import '../build_info.dart';
import '../data/server_clock.dart';
import '../models/session_model.dart';
import 'sale_kind.dart';

/// Почасовые услуги и услуги без кухни (только SaaS).
///
/// Почасовая строка (кабинка 500 ₽/час): количество = начатые часы с
/// момента добавления ([OrderItem.since]). Час кончился — касса сама ставит
/// следующий (+цена часа). Строки услуг сразу «поданы»: на кухню, в бар и в
/// бегунки они не уходят.
class HourlyLines {
  HourlyLines._();

  /// Сейчас — по серверным часам кассы (SaaS), иначе по часам устройства.
  static DateTime now() => (kSaasMode ? ServerClock.now()?.toLocal() : null) ?? DateTime.now();

  /// Запас: гость задержался на пару минут — следующий час ещё не берём.
  static const grace = Duration(minutes: 5);

  /// Сколько часов к оплате на момент [at]: начатые часы (с запасом
  /// [grace]), минимум 1.
  static int hoursFor(DateTime start, DateTime at) {
    final sec = at.difference(start).inSeconds - grace.inSeconds;
    if (sec <= 0) return 1;
    return (sec + 3599) ~/ 3600;
  }

  /// Строка услуги: сразу отдана гостю — не висит на кухне и в бегунках.
  static OrderItem served(OrderItem i) => i.markReady().markSent(i.qty).markServed();

  /// Довести почасовые строки до текущего часа. Количество только растёт:
  /// если сотрудник сам поставил больше — оставляем. Возвращает true, если
  /// позиции изменились.
  static bool sync(List<OrderItem> items, {DateTime? at}) {
    if (!kSaasMode) return false;
    final t = at ?? now();
    var changed = false;
    for (var k = 0; k < items.length; k++) {
      final i = items[k];
      if (!i.hourly || i.since == null || i.qty <= 0) continue;
      final want = hoursFor(i.since!, t);
      if (want > i.qty) {
        items[k] = served(i.copyWith(qty: want));
        changed = true;
      }
    }
    return changed;
  }

  /// Когда счёту понадобится следующий час (null — почасовых строк нет).
  static DateTime? nextDue(List<OrderItem> items) {
    DateTime? best;
    for (final i in items) {
      if (!i.hourly || i.since == null) continue;
      final due = i.since!.add(Duration(hours: i.qty < 1 ? 1 : i.qty)).add(grace);
      if (best == null || due.isBefore(best)) best = due;
    }
    return best;
  }

  /// Остановить счёт времени (гости ушли из кабинки): часы — на сейчас,
  /// дальше строка не растёт. Возвращает true, если строку нашли.
  static bool stop(List<OrderItem> items, String lineId, {DateTime? at}) {
    final k = items.indexWhere((i) => i.lineId == lineId && i.hourly);
    if (k < 0) return false;
    final i = items[k];
    final want = i.since == null ? i.qty : hoursFor(i.since!, at ?? now());
    final q = want > i.qty ? want : i.qty;
    items[k] = served(OrderItem.fromMap({...i.copyWith(qty: q).toMap(), 'hourly': false}));
    return true;
  }

  static bool isService(OrderItem i) => i.hourly || i.kind == SaleKind.service;
}
