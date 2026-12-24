import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../build_info.dart';
import '../data/server_clock.dart';
import '../models/session_model.dart';
import '../services/app_scope.dart';
import 'sale_kind.dart';

/// Функция «Почасовая оплата» (SaaS): Админ · «Профиль заведения» →
/// «Функции». Документ settings/hourly: `enabled`, `graceMin` — запас
/// минут до следующего часа (0–30). Цена часа — у самой позиции меню.
class HourlySettings {
  HourlySettings._();

  static bool enabled = false;
  static int graceMin = 5;
  static const graceChoices = [0, 5, 10, 15];

  static StreamSubscription<dynamic>? _sub;

  static void watch() {
    if (!kSaasMode) return;
    _sub?.cancel();
    try {
      _sub = AppScope.col('settings').doc('hourly').snapshots().listen((d) => apply(d.data()), onError: (Object _) {});
    } catch (_) {}
  }

  static void apply(Object? raw) {
    final m = raw is Map ? raw : const {};
    enabled = m['enabled'] == true;
    final g = m['graceMin'];
    graceMin = g is num ? g.toInt().clamp(0, 30) : 5;
  }

  static Future<({bool enabled, int graceMin})> load() async {
    try {
      final d = await AppScope.col('settings').doc('hourly').get().timeout(const Duration(seconds: 8));
      apply(d.data());
    } catch (_) {}
    return (enabled: enabled, graceMin: graceMin);
  }

  static Future<void> save({bool? enabled, int? graceMin}) async {
    await AppScope.col('settings').doc('hourly').set({
      if (enabled != null) 'enabled': enabled,
      if (graceMin != null) 'graceMin': graceMin.clamp(0, 30),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    if (enabled != null) HourlySettings.enabled = enabled;
    if (graceMin != null) HourlySettings.graceMin = graceMin.clamp(0, 30);
  }
}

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

  /// Запас: гость задержался на пару минут — следующий час ещё не берём
  /// (настройка заведения, по умолчанию 5 минут).
  static Duration get grace => Duration(minutes: HourlySettings.graceMin);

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
    // Функция выключена — часы сами не добавляются (идущие строки замирают).
    if (!kSaasMode || !HourlySettings.enabled) return false;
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

  /// Код строки времени кабинки — по нему её находим.
  static const cabinLineId = 'zalpos_cabin';

  /// Строка «время в кабинке»: цена часа стола, первый час — сразу.
  static OrderItem cabinLine(String tableName, double pricePerHour, {DateTime? since}) => served(OrderItem(
        menuItemId: cabinLineId,
        name: 'Время · $tableName',
        price: pricePerHour,
        qty: 1,
        kind: SaleKind.service,
        since: since ?? now(),
        hourly: true,
      ));

  static bool isCabin(OrderItem i) => i.menuItemId.startsWith(cabinLineId);

  /// Остановленное время прежней кабинки — со своим кодом: в счёте может
  /// идти время новой, и «Остановить» не должно их путать.
  static OrderItem archived(OrderItem i, List<OrderItem> items) {
    var n = 1;
    while (items.any((x) => x.menuItemId == '${cabinLineId}_$n')) {
      n++;
    }
    return OrderItem.fromMap({...i.toMap(), 'menuItemId': '${cabinLineId}_$n'});
  }

  /// Гости пересели: время прежней кабинки останавливается, а если новый
  /// стол — тоже кабинка, начинает идти её время. true — позиции изменились.
  static bool moved(List<OrderItem> items, {required String toName, required double toPrice, DateTime? at}) {
    var changed = false;
    final k = items.indexWhere((i) => i.menuItemId == cabinLineId);
    if (k >= 0) {
      stop(items, cabinLineId, at: at);
      items[k] = archived(items[k], items);
      changed = true;
    }
    if (cabinApplies(hourlyPrice: toPrice)) {
      items.insert(0, cabinLine(toName, toPrice, since: at));
      changed = true;
    }
    return changed;
  }

  /// Нужна ли строка времени новому счёту этого стола.
  static bool cabinApplies({required double hourlyPrice, String orderType = ''}) =>
      kSaasMode && HourlySettings.enabled && hourlyPrice > 0 && orderType.isEmpty;

  static bool isService(OrderItem i) => i.hourly || i.kind == SaleKind.service;
}
