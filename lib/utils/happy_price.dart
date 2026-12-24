import 'dart:async';

import 'package:flutter/foundation.dart';

import '../build_info.dart';
import '../data/server_clock.dart';
import '../models/menu_models.dart';
import '../models/serve_hours.dart';
import '../models/session_model.dart';
import '../models/venue_models.dart';
import '../services/app_scope.dart';
import 'promo_policy.dart';
import 'sale_kind.dart';

/// «Счастливые часы» (SaaS): в своё время позиция продаётся дешевле. Цена
/// меняется у самой строки счёта в момент заказа — поэтому чек, кассовый чек,
/// отчёты и зарплата видят уже готовую цену, а заказанное до акции не дешевеет.
///
/// Метка акции лежит в модификаторах строки («Счастливые часы −20 %»), как вес
/// у весового товара: переживает разделение счёта и пересадку, видна в чеке, и
/// та же позиция по обычной цене — отдельная строка.
class HappyPrices {
  HappyPrices._();

  static List<HappyHour> _rules = const [];
  static Map<String, MenuCategory> _cats = const {};
  static StreamSubscription<dynamic>? _sub, _catSub;
  static Timer? _timer;
  static String _was = '';

  /// Меняется, когда акция началась, кончилась или её поправили.
  static final ValueNotifier<int> changes = ValueNotifier(0);

  static void watch() {
    if (!kSaasMode) return;
    stop();
    try {
      _sub = AppScope.col('happyHours').snapshots().listen((s) {
        apply(s.docs.map(HappyHour.fromDoc));
      }, onError: (Object _) {});
      // Разделы нужны и акции (подкатегории), и часам подачи («Завтраки»).
      _catSub = AppScope.col('menuCategories')
          .snapshots()
          .listen((c) => apply(null, categories: c.docs.map(MenuCategory.fromDoc)), onError: (Object _) {});
      _timer = Timer.periodic(const Duration(seconds: 20), (_) => _tick());
    } catch (_) {}
  }

  static void stop() {
    _sub?.cancel();
    _catSub?.cancel();
    _timer?.cancel();
    _sub = null;
    _catSub = null;
    _timer = null;
    _rules = const [];
    _cats = const {};
  }

  static void apply(Iterable<HappyHour>? rules, {Iterable<MenuCategory>? categories}) {
    if (rules != null) _rules = [for (final h in rules) if (h.works) h];
    if (categories != null) _cats = {for (final c in categories) c.id: c};
    _was = '';
    _tick();
  }

  /// Время для акций: часы сервера (их не переведёшь на планшете), местный пояс.
  static DateTime clock() => ServerClock.now()?.toLocal() ?? DateTime.now();

  static void _tick() {
    final at = clock();
    final now = '${_rules.length}|${_cats.length}|${[for (final h in _rules) if (h.matches(at)) h.id].join(',')}'
        '|${[for (final c in _cats.values) if (c.serve?.matches(at) ?? false) c.id].join(',')}';
    if (now == _was) return;
    _was = now;
    changes.value++;
  }

  /// Часы подачи раздела: свои или, у подкатегории, раздела; null — всегда.
  static ServeHours? serveOf(String categoryId) {
    final c = _cats[categoryId];
    return c?.serve ?? _cats[c?.parentId ?? '']?.serve;
  }

  /// Подают ли позицию сейчас («Завтраки» вечером — нет).
  static bool served(MenuItem m, {DateTime? at}) => !kSaasMode || (serveOf(m.categoryId)?.matches(at ?? clock()) ?? true);

  /// Акции, которые идут сейчас.
  static List<HappyHour> active([DateTime? at]) {
    final t = at ?? clock();
    return [for (final h in _rules) if (h.matches(t)) h];
  }

  /// Самая выгодная акция на позицию — или null. Кальяны и табак не бывают со
  /// скидкой (ст. 16 закона № 15-ФЗ), почасовая услуга считается по часам.
  static HappyHour? ruleFor(MenuItem m, {DateTime? at}) {
    if (!kSaasMode || _rules.isEmpty || m.hourly || m.price <= 0) return null;
    final cat = _cats[m.categoryId];
    if (PromoPolicy.menuTobacco(m, cat?.name ?? '') || cat?.kind == SaleKind.hookah) return null;
    HappyHour? best;
    for (final h in active(at)) {
      if (h.categoryIds.isNotEmpty && !h.categoryIds.contains(m.categoryId) && !h.categoryIds.contains(cat?.parentId ?? '')) {
        continue;
      }
      if (best == null || h.discountPercent > best.discountPercent) best = h;
    }
    return best;
  }

  /// Цена со скидкой: целая цена остаётся целой, копейки — только если были.
  static double cut(double price, double percent) {
    final v = price * (100 - percent) / 100;
    final whole = price == price.roundToDouble() && price >= 10;
    final r = whole ? v.roundToDouble() : (v * 100).roundToDouble() / 100;
    return r <= 0 ? 0.01 : r;
  }

  static double priceOf(MenuItem m, {DateTime? at}) {
    final h = ruleFor(m, at: at);
    return h == null ? m.price : cut(m.price, h.discountPercent);
  }

  /// Цена с добавками — на сейчас.
  static double priceWith(MenuItem m, Iterable<String> mods) {
    final h = ruleFor(m);
    return h == null ? m.priceWith(mods) : cut(m.priceWith(mods), h.discountPercent);
  }

  static final _mark = RegExp(r' −\d{1,2}(,\d{1,2})? %$');

  static String markOf(HappyHour h) =>
      '${h.title.replaceAll('|', ' ').trim()} −${h.discountPercent.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '').replaceAll('.', ',')} %';

  static bool isMark(String mod) => _mark.hasMatch(mod);

  /// Модификаторы без метки акции — для кухни и для сравнения строк.
  static List<String> withoutMark(List<String> mods) => [for (final m in mods) if (!isMark(m)) m];
}

extension KitchenName on OrderItem {
  /// Название для бегунка и экрана кухни: скидка повару не нужна.
  String get kitchenName {
    final m = HappyPrices.withoutMark(mods);
    return m.isEmpty ? name : '$name (${m.join(', ')})';
  }
}
