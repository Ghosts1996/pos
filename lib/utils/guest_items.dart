import 'dart:math' as math;

import '../build_info.dart';
import '../models/menu_models.dart';
import '../models/session_model.dart';
import 'happy_price.dart';
import 'hourly.dart';
import 'promo_policy.dart';
import 'sale_kind.dart';

/// Сколько штук одной позиции гость может заказать за раз.
const int kMaxGuestQty = 99;

/// Позиции, присланные гостем (заказ из приложения, предзаказ к брони), по
/// данным меню: название, цену и признак табака берём из [menu], а не из
/// присланного. Веб-версию гостя можно подправить прямо в браузере, и
/// раньше касса принимала заказ с любой ценой, отрицательным количеством
/// или со снятым признаком табака (скидка на табак запрещена законом).
///
/// Позиции, которых нет в меню, выбрасываются; количество — целое от 1 до
/// [kMaxGuestQty]; одинаковые позиции складываются в одну строку.
/// [categoryNames] — названия категорий по id: по ним узнаётся табак.
///
/// [skipWeighed] (SaaS): весовые не принимаются — их цена за 1 кг, гость
/// (веб-версию можно подправить) заказывал «штукой», и в счёт вставала цена
/// килограмма за порцию без взвешивания. [skipUnavailable] (SaaS, заказ за
/// столом): позиции из стоп-листа — кухня их всё равно не приготовит.
/// [happyAt] — когда гость заказал: по этому времени действуют «Счастливые
/// часы»; null — без них (доставка, предоплаченный банкет).
List<OrderItem> priceGuestItems(
  Iterable<OrderItem> items,
  Map<String, MenuItem> menu, {
  Map<String, String> categoryNames = const {},
  Map<String, String> categoryKinds = const {},
  bool skipWeighed = kSaasMode,
  bool skipUnavailable = kSaasMode,
  DateTime? happyAt,
}) {
  final out = <OrderItem>[];
  for (final item in items) {
    final m = menu[item.menuItemId];
    if (m == null || item.qty <= 0) continue;
    if ((skipWeighed && m.byWeight) || (skipUnavailable && !m.available)) continue;
    // Почасовая (SaaS): один час сразу, дальше часы прибавляет касса.
    final hourly = kSaasMode && HourlySettings.enabled && m.hourly;
    final qty = hourly ? 1 : math.min(item.qty, kMaxGuestQty);
    // Модификаторы — только те, что есть у позиции в меню; цена — по меню.
    final known = m.optionsNamed(item.mods).map((o) => o.name).toSet();
    final happy = happyAt == null ? null : HappyPrices.ruleFor(m, at: happyAt);
    final mods = [for (final n in item.mods) if (known.contains(n)) n, if (happy != null) HappyPrices.markOf(happy)];
    final lineId = OrderItem.lineIdOf(m.id, mods);
    final idx = out.indexWhere((o) => o.lineId == lineId);
    if (idx >= 0) {
      if (hourly) continue;
      out[idx] = out[idx].copyWith(qty: math.min(out[idx].qty + qty, kMaxGuestQty));
      continue;
    }
    final noPromo = PromoPolicy.menuTobacco(m, categoryNames[m.categoryId] ?? '');
    out.add(OrderItem(
      menuItemId: m.id,
      name: m.name,
      price: happy == null ? m.priceWith(mods) : HappyPrices.cut(m.priceWith(mods), happy.discountPercent),
      qty: qty,
      mods: mods,
      noPromo: noPromo,
      hourly: hourly,
      kind: noPromo
          ? SaleKind.hookah
          : SaleKind.forMenuItem(
              tobacco: m.tobacco,
              itemName: m.name,
              categoryKind: categoryKinds[m.categoryId] ?? '',
              categoryName: categoryNames[m.categoryId] ?? '',
            ),
    ));
  }
  return out;
}

/// Заказ оформлен на сервере (приложение гостя, киоск, Яндекс Еда, Купер):
/// в чек идут цены, которые гость видел, — с наценкой доставки или агрегатора
/// ([raw] — `pricedLines` чека, гость его не пишет). Позицию, которую уже
/// сняли с меню, добавляем как в заказе: её оплатили.
List<OrderItem> withOrderPrices(List<OrderItem> items, Object? raw) {
  final price = <String, double>{};
  final gone = <OrderItem>[];
  final have = {for (final i in items) i.lineId};
  for (final l in raw is List ? raw : const []) {
    if (l is! Map) continue;
    final id = '${l['id'] ?? ''}', p = (l['price'] as num?)?.toDouble() ?? -1, qty = (l['qty'] as num?)?.toInt() ?? 0;
    if (id.isEmpty || p < 0) continue;
    final mods = [for (final m in (l['mods'] is List ? l['mods'] as List : const [])) '$m'];
    final key = OrderItem.lineIdOf(id, mods);
    price[key] = p;
    if (have.contains(key) || qty <= 0 || items.any((i) => i.menuItemId == id)) continue;
    final at = gone.indexWhere((g) => g.lineId == key);
    if (at >= 0) {
      gone[at] = gone[at].copyWith(qty: gone[at].qty + qty);
    } else {
      gone.add(OrderItem(menuItemId: id, name: '${l['name'] ?? 'Позиция'}', price: p, qty: qty, mods: mods));
    }
  }
  return [for (final i in items) price[i.lineId] == null ? i : i.copyWith(price: price[i.lineId]), ...gone];
}
