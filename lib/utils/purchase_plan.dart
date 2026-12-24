import 'dart:math' as math;

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import 'pack_size.dart';
import 'parse.dart';
import 'recipe_math.dart';

/// Строка заявки: какой продукт и сколько докупить.
class PurchaseLine {
  final InventoryItem item;

  /// Сколько взять, в единицах продукта (округлено до целых упаковок).
  final double order;

  /// Упаковка, до которой округлили; 0 — не знаем.
  final double pack;

  /// Расход в день; 0 — продаж ещё не было.
  final double perDay;

  /// Блюда, которые сейчас не продать из-за этого продукта.
  final List<String> dishes;
  final String supplier;

  const PurchaseLine({
    required this.item,
    required this.order,
    this.pack = 0,
    this.perDay = 0,
    this.dishes = const [],
    this.supplier = '',
  });

  double get cost => item.costPrice > 0 ? item.costOf(order, item.unit) : 0;

  /// На сколько полных дней хватит остатка; null — расход неизвестен.
  int? get daysLeft => perDay > 0 ? (math.max(0, item.quantity) / perDay + 1e-9).floor() : null;

  /// «3 шт по 0,7 л» — для поставщика понятнее, чем «2,1 л».
  static String amount(InventoryItem item, double qty, double pack) {
    final all = item.unit.formatWithLabel(qty);
    if (pack <= 0 || (item.unit == InventoryUnit.pcs && pack == 1)) return all;
    final n = qty / pack;
    if ((n - n.round()).abs() > 1e-6 || n < 1) return all;
    return '${n.round()} уп. по ${item.unit.formatWithLabel(pack)}';
  }

  String get amountText => amount(item, order, pack);
}

/// Заявка на закупку: считает касса, ИИ и заполненные «мало на складе» не
/// нужны. Берём то, без чего блюда стоят в стопе, что ниже порога и чего не
/// хватит на выбранные дни по расходу.
class PurchasePlan {
  final List<PurchaseLine> lines;

  /// Заготовки, которых мало: их не покупают, а готовят (сколько).
  final List<(InventoryItem, double)> cook;

  /// Блюда, которые сейчас не продать, — по всей заявке, без повторов.
  final List<String> stopped;

  const PurchasePlan({this.lines = const [], this.cook = const [], this.stopped = const []});

  double get cost => lines.fold(0.0, (s, l) => s + l.cost);

  /// Нет ни порога, ни продаж — берём хотя бы на столько порций.
  static const minPortions = 10;

  static PurchasePlan build({
    required Map<String, InventoryItem> stock,
    required Iterable<MenuItem> menu,
    Map<String, double> perDay = const {},
    Map<String, String> suppliers = const {},
    Map<String, double> onWay = const {},
    int days = 3,
  }) {
    final need = <String, double>{}; // сколько должно лежать
    final dishes = <String, List<String>>{};
    final stopped = <String>[];
    void want(String id, double q) => need[id] = math.max(need[id] ?? 0, q);

    for (final m in menu) {
      // Сняли с продажи сами — докупать под это блюдо не просили.
      if (!m.available && !m.stoppedByStock) continue;
      final needs = portionNeeds(m, stock, skipMissing: true) ?? const {};
      final share = minSaleShare(m);
      var out = false;
      needs.forEach((id, q) {
        final inv = stock[id]!;
        if (!inv.active || inv.quantity >= q * share - 1e-6) return;
        out = true;
        (dishes[id] ??= []).add(m.name);
        // Весовой товар: рецепт на килограмм, 10 порций — это уже 10 кг.
        want(id, q * (m.byWeight ? 1 : minPortions));
      });
      if (out) stopped.add(m.name);
    }
    for (final i in stock.values) {
      if (!i.active || i.expandsOnSale) continue;
      final use = perDay[i.id] ?? 0;
      if (use > 0) want(i.id, use * days);
      if (i.minQuantity > 0 && i.quantity <= i.minQuantity) want(i.id, i.minQuantity * 2);
    }

    // Заготовки готовят: сами в заявку не идут, а продукты на них — идут.
    final cook = <(InventoryItem, double)>[];
    final extra = <String, double>{};
    final made = <String>{};
    void prepare(String id, double q, int depth) {
      final i = stock[id];
      if (i == null || q <= 0 || depth > kMaxRecipeDepth) return;
      final k = q / i.recipeOutput;
      for (final c in i.recipe) {
        final sub = stock[c.inventoryItemId];
        if (sub == null || sub.id == id) continue;
        final part = c.weightUnit.convertTo(c.grossWeight, sub.unit) * k;
        if (sub.isPrepared && sub.recipeOutput > 0) {
          final short = sub.expandsOnSale ? part : part - math.max(0.0, sub.quantity);
          prepare(sub.id, short, depth + 1);
        } else {
          extra[sub.id] = (extra[sub.id] ?? 0) + part;
          for (final d in dishes[id] ?? const <String>[]) {
            if (math.max(0, sub.quantity) < part - 1e-6) (dishes[sub.id] ??= []).add(d);
          }
        }
      }
    }

    for (final id in [...need.keys]) {
      final i = stock[id]!;
      if (!i.isPrepared || i.recipeOutput <= 0) continue;
      made.add(id);
      final q = need[id]! - math.max(0.0, i.quantity);
      if (q <= 1e-9) continue;
      cook.add((i, tidy(q)));
      prepare(id, q, 0);
    }
    // Расход продукта на заготовки уже есть в его расходе за прошлые дни —
    // складывать их нельзя, берём большее.
    extra.forEach(want);

    final lines = <PurchaseLine>[];
    need.forEach((id, target) {
      if (made.contains(id)) return;
      final i = stock[id]!;
      // Минус на складе — ошибка учёта, а не долг поставщику: считаем от нуля.
      // То, что уже заказали и ждём, второй раз не заказываем.
      final gap = target - math.max(0.0, i.quantity) - (onWay[id] ?? 0);
      if (!i.active || gap <= 1e-6) return;
      final pack = packOf(i);
      lines.add(PurchaseLine(
        item: i,
        order: roundUp(gap, i.unit, pack),
        pack: pack,
        perDay: perDay[id] ?? 0,
        dishes: {...?dishes[id]}.toList(),
        supplier: suppliers[id] ?? '',
      ));
    });
    lines.sort((a, b) {
      final s = (b.dishes.isEmpty ? 0 : 1) - (a.dishes.isEmpty ? 0 : 1);
      if (s != 0) return s;
      final d = (a.daysLeft ?? 99).compareTo(b.daysLeft ?? 99);
      return d != 0 ? d : a.item.name.toLowerCase().compareTo(b.item.name.toLowerCase());
    });
    return PurchasePlan(lines: lines, cook: cook, stopped: stopped);
  }

  /// В какой упаковке покупают: по коду, который уже сканировали, или по
  /// названию («Джин 0,7 л»). 0 — неизвестно.
  static double packOf(InventoryItem i) {
    if (i.unit == InventoryUnit.pcs) return 1;
    final coded = i.codeQty.values.where((q) => q > 0).toList()..sort();
    if (coded.isNotEmpty) return coded.first;
    return PackSize.fromName(i.name)?.inUnit(i.unit) ?? 0;
  }

  /// Вверх до целых упаковок; упаковка неизвестна — до удобного числа.
  static double roundUp(double q, InventoryUnit unit, double pack) {
    final step = pack > 0
        ? pack
        : switch (unit) {
            InventoryUnit.pcs => 1.0,
            InventoryUnit.g || InventoryUnit.ml => 100.0,
            _ => 0.5,
          };
    return tidy((q / step - 1e-9).ceil() * step);
  }

  /// Текст для поставщика.
  static String text(List<PurchaseLine> lines, {String venue = ''}) => [
        venue.isEmpty ? 'Заказ:' : 'Заказ — $venue:',
        for (final (k, l) in lines.indexed) '${k + 1}. ${l.item.name} — ${l.amountText}',
      ].join('\n');
}
