import 'weighed.dart';
import '../build_info.dart';
import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../models/session_model.dart';
import 'parse.dart';

/// Сколько одной позиции склада уходит по чеку и за что — для одной строки
/// в журнале склада: «Продажа: Борщ ×2, Бизнес-ланч ×1».
class StockDraw {
  final String inventoryItemId;

  /// Количество в единицах позиции склада.
  final double qty;

  /// Откуда списание: названия блюд с количеством, без повторов.
  final List<String> sources;

  const StockDraw({required this.inventoryItemId, required this.qty, this.sources = const []});

  /// «Борщ ×2, Солянка ×1» — коротко, чтобы строка журнала не разрасталась.
  String get sourceText {
    const max = 6;
    final shown = sources.take(max).join(', ');
    return sources.length > max ? '$shown и ещё ${sources.length - max}' : shown;
  }
}

/// Блюда меню, которые нужны для расчёта чека: сами позиции и блюда-
/// варианты комбо («Первое: Борщ»).
Set<String> comboDishIds(Iterable<OrderItem> items, Map<String, MenuItem> menu) => {
      for (final line in items)
        if (menu[line.menuItemId] != null)
          for (final o in menu[line.menuItemId]!.optionsNamed(line.mods))
            if (o.menuItemId.isNotEmpty) o.menuItemId,
    };

/// Сколько уровней вложенных заготовок раскрываем (защита от петли
/// «соус в тесте, тесто в соусе»).
const int kMaxRecipeDepth = 8;

/// Разложить [amount] (в единицах позиции [invId]) на продукты: заготовка
/// «под заказ» ([InventoryItem.expandsOnSale]) раскрывается по рецепту
/// (брутто × amount / выход), вложенные — дальше. Петля или слишком глубоко —
/// списываем саму позицию, как раньше. Результат — в единицах склада.
Map<String, double> flattenStock(String invId, double amount, Map<String, InventoryItem> stock,
    {int depth = 0, Set<String> path = const {}}) {
  final inv = stock[invId];
  if (inv == null || amount <= 0) return const {};
  if (!inv.expandsOnSale || depth >= kMaxRecipeDepth || path.contains(invId)) return {invId: amount};
  final k = amount / inv.recipeOutput;
  final out = <String, double>{};
  final next = {...path, invId};
  for (final c in inv.recipe) {
    final sub = stock[c.inventoryItemId];
    if (sub == null || c.inventoryItemId == invId) continue;
    final need = c.weightUnit.convertTo(c.grossWeight, sub.unit) * k;
    flattenStock(c.inventoryItemId, need, stock, depth: depth + 1, path: next).forEach((id, q) {
      out[id] = (out[id] ?? 0) + q;
    });
  }
  return out.isEmpty ? {invId: amount} : out;
}

/// Есть ли [targetId] в рецепте заготовки [item] на любой глубине.
bool recipeContains(InventoryItem item, String targetId, Map<String, InventoryItem> stock, {int depth = 0}) {
  if (!item.isPrepared || depth >= kMaxRecipeDepth) return false;
  for (final c in item.recipe) {
    if (c.inventoryItemId == targetId) return true;
    final sub = stock[c.inventoryItemId];
    if (sub != null && sub.id != item.id && recipeContains(sub, targetId, stock, depth: depth + 1)) return true;
  }
  return false;
}

/// Позиции из рецептов заготовок «под заказ», которых ещё нет в [stock], —
/// их нужно догрузить, чтобы [saleDraws] раскрыл техкарту до продуктов.
Set<String> nestedStockIds(Map<String, InventoryItem> stock) => {
      for (final inv in stock.values)
        if (inv.expandsOnSale)
          for (final c in inv.recipe)
            if (c.inventoryItemId.isNotEmpty && !stock.containsKey(c.inventoryItemId)) c.inventoryItemId,
    };

/// Догрузить вложенные техкарты: [load] получает недостающие id и
/// возвращает найденные позиции. Не больше [kMaxRecipeDepth] кругов.
Future<Map<String, InventoryItem>> withNestedStock(
  Map<String, InventoryItem> stock,
  Future<Map<String, InventoryItem>> Function(Set<String> ids) load,
) async {
  final out = Map<String, InventoryItem>.of(stock);
  for (var i = 0; i < kMaxRecipeDepth; i++) {
    final need = nestedStockIds(out);
    if (need.isEmpty) break;
    final got = await load(need);
    if (got.isEmpty) break;
    out.addAll(got);
  }
  return out;
}

/// Позиции склада, которые могут понадобиться для блюд [menu].
Set<String> stockIdsFor(Iterable<MenuItem> menu) => {
      for (final m in menu) ...[
        for (final c in m.perPortion) c.inventoryItemId,
        if (m.bareLink) m.inventoryItemId,
        for (final g in m.modifierGroups)
          for (final o in g.options)
            if (o.hasInventoryLink) o.inventoryItemId,
      ],
    };

/// Что уйдёт со склада по строкам чека — одно правило для списания после
/// оплаты, проверки «хватит ли» до оплаты, возврата на склад и списания
/// отменённой позиции. Учитывает:
///  • рецепт блюда (брутто с отходом, делённое на число порций рецепта)
///    или простую привязку к одному товару;
///  • модификаторы со своим продуктом (сироп 20 мл, доп. сыр 30 г);
///  • комбо: вариант-блюдо списывает свой рецепт.
/// Количество переводится в единицу склада (г ↔ кг, мл ↔ л). Позиции
/// склада, которых нет в [stock], пропускаются.
Map<String, StockDraw> saleDraws(
  Iterable<OrderItem> items,
  Map<String, MenuItem> menu,
  Map<String, InventoryItem> stock,
) {
  final qty = <String, double>{};
  final src = <String, List<String>>{};
  void add(String invId, double amount, InventoryUnit unit, int count, String label) {
    final inv = stock[invId];
    if (invId.isEmpty || amount <= 0 || count <= 0 || inv == null) return;
    final total = unit.convertTo(amount, inv.unit) * count;
    // Заготовка «под заказ» — списываем продукты её рецепта (и вложенных).
    final parts = inv.expandsOnSale ? flattenStock(invId, total, stock) : {invId: total};
    parts.forEach((id, q) {
      qty[id] = (qty[id] ?? 0) + q;
      final list = src.putIfAbsent(id, () => []);
      if (!list.contains(label)) list.add(label);
    });
  }

  for (final line in items) {
    final m = menu[line.menuItemId];
    if (m == null || line.qty <= 0) continue;
    final label = '${line.name.isEmpty ? m.name : line.name} ×${line.qty}';
    // Весовой товар: рецепт — на 1 кг, списываем по весу строки.
    final kg = m.byWeight ? weightKgOf(line.mods) : 0.0;
    for (final c in m.linesFor(stock)) {
      add(c.inventoryItemId, kg > 0 ? c.weight * kg : c.weight, c.weightUnit, line.qty, label);
    }
    for (final o in m.optionsNamed(line.mods)) {
      if (o.hasInventoryLink) add(o.inventoryItemId, o.weight, o.weightUnit, line.qty, '$label (${o.name})');
      final dish = o.menuItemId.isEmpty ? null : menu[o.menuItemId];
      if (dish != null) {
        for (final c in dish.linesFor(stock)) {
          add(c.inventoryItemId, c.weight, c.weightUnit, line.qty, '$label: ${dish.name}');
        }
      }
    }
  }
  return {
    for (final e in qty.entries)
      e.key: StockDraw(inventoryItemId: e.key, qty: tidy(e.value), sources: src[e.key] ?? const []),
  };
}

/// Сколько каждого продукта склада уходит на одну порцию блюда, в единицах
/// продукта: заготовки «под заказ» раскрыты до продуктов (вложенные тоже).
/// null — какого-то продукта рецепта нет в [stock]; [skipMissing] — такие
/// строки просто пропустить.
Map<String, double>? portionNeeds(MenuItem item, Map<String, InventoryItem> stock, {bool skipMissing = false}) {
  final needs = <String, double>{};
  for (final c in item.linesFor(stock)) {
    final inv = stock[c.inventoryItemId];
    if (inv == null) {
      if (skipMissing) continue;
      return null;
    }
    final need = c.weightUnit.convertTo(c.weight, inv.unit);
    if (need <= 0) continue;
    (inv.expandsOnSale ? flattenStock(inv.id, need, stock) : {inv.id: need}).forEach((id, q) {
      needs[id] = tidy((needs[id] ?? 0) + q);
    });
  }
  return needs;
}

/// Меньше какой доли рецепта продать уже нельзя: у блюда — порция целиком,
/// у весового товара (рецепт — на 1 кг) — 10 г, а не килограмм.
double minSaleShare(MenuItem item) => item.byWeight ? 0.01 : 1;

/// Какого продукта не хватает даже на самую маленькую продажу блюда; null —
/// всего хватает или блюдо склад не списывает. [trackedOnly] — продукты,
/// выключенные из учёта, не считать (и пропускать удалённые).
String? shortProduct(MenuItem item, Map<String, InventoryItem> stock, {bool trackedOnly = false}) {
  final needs = portionNeeds(item, stock, skipMissing: trackedOnly);
  if (needs == null) return null;
  final share = minSaleShare(item);
  for (final e in needs.entries) {
    final inv = stock[e.key];
    if (inv == null || (trackedOnly && !inv.active)) continue;
    if (inv.quantity < e.value * share - 1e-6) return e.key;
  }
  return null;
}

/// Сколько порций блюда можно продать из текущих остатков. null — блюдо
/// не списывает склад. Отрицательный остаток считается нулём.
int? portionsAvailable(MenuItem item, Map<String, InventoryItem> stock) {
  if (item.linesFor(stock).isEmpty) return null;
  // Сколько каждого продукта уходит на порцию — с раскрытыми заготовками «под заказ».
  final needs = portionNeeds(item, stock);
  if (needs == null) return 0;
  int? best;
  for (final e in needs.entries) {
    final inv = stock[e.key];
    if (inv == null) return 0;
    if (e.value <= 0) continue;
    final have = inv.quantity < 0 ? 0.0 : inv.quantity;
    final n = (have / e.value + 1e-9).floor();
    if (best == null || n < best) best = n;
  }
  return best;
}

/// Ошибки настройки рецепта, из-за которых склад посчитается неверно.
List<String> recipeProblems(List<MenuItemComponent> lines, Map<String, InventoryItem> stock) {
  final out = <String>[];
  for (final c in lines) {
    final inv = stock[c.inventoryItemId];
    if (inv == null) {
      out.add('продукт удалён со склада — строку нужно заменить');
      continue;
    }
    if (c.weight <= 0) {
      out.add('«${inv.name}»: не указано, сколько списывать на порцию — склад не меняется');
      continue;
    }
    if (!c.weightUnit.compatibleWith(inv.unit)) {
      out.add('«${inv.name}»: в техкарте ${c.weightUnit.label}, на складе ${inv.unit.label} — '
          'спишется ${c.weightUnit.format(c.weight)} ${inv.unit.label}');
    }
    if (!inv.active) out.add('«${inv.name}» отключён на складе — не учитывается в остатках');
  }
  return out;
}

/// Чего не хватает в цене: продукты без цены закупки.
List<String> missingCosts(List<MenuItemComponent> lines, Map<String, InventoryItem> stock) => [
      for (final c in lines)
        if (stock[c.inventoryItemId] != null && stock[c.inventoryItemId]!.costPrice <= 0)
          stock[c.inventoryItemId]!.name,
    ];

/// То же для SaaS — сами продукты: заготовка без своей цены или «под заказ»
/// считается по рецепту, поэтому называем продукты внутри неё, а не её саму.
List<InventoryItem> missingCostItems(Iterable<MenuItemComponent> lines, Map<String, InventoryItem> stock,
    {int depth = 0, Set<String> path = const {}}) {
  final out = <String, InventoryItem>{};
  for (final c in lines) {
    final inv = stock[c.inventoryItemId];
    if (inv == null) continue;
    if (inv.isPrepared && (inv.costPrice <= 0 || inv.expandsOnSale)) {
      if (depth >= kMaxRecipeDepth || path.contains(inv.id)) continue;
      for (final i in missingCostItems(inv.recipe, stock, depth: depth + 1, path: {...path, inv.id})) {
        out[i.id] = i;
      }
    } else if (inv.costPrice <= 0) {
      out[inv.id] = inv;
    }
  }
  return out.values.toList();
}

/// Сколько продуктов спишет приготовление [output] (в единицах заготовки)
/// по рецепту заготовки [prepared]: рецепт × output / выход рецепта.
Map<String, double> productionDraws(
  InventoryItem prepared,
  double output,
  Map<String, InventoryItem> stock,
) {
  if (!prepared.isPrepared || output <= 0) return const {};
  final k = output / prepared.recipeOutput;
  final out = <String, double>{};
  for (final c in prepared.recipe) {
    final inv = stock[c.inventoryItemId];
    if (inv == null || c.inventoryItemId == prepared.id) continue;
    final need = c.weightUnit.convertTo(c.grossWeight, inv.unit) * k;
    // Вложенная заготовка «под заказ» — её продукты (SaaS).
    flattenStock(c.inventoryItemId, need, stock, path: {prepared.id}).forEach((id, q) {
      out[id] = tidy((out[id] ?? 0) + q);
    });
  }
  return out;
}

/// Продукты рецепта заготовки, которых нет на складе (удалены) — при
/// «Приготовить» они не спишутся. Названий нет — показываем, сколько строк.
int missingRecipeLines(InventoryItem prepared, Map<String, InventoryItem> stock) => prepared.recipe
    .where((c) => c.inventoryItemId.isNotEmpty && c.inventoryItemId != prepared.id && !stock.containsKey(c.inventoryItemId))
    .length;

/// Новая цена закупки заготовки после «Приготовить»: средняя между тем,
/// что уже лежит на складе ([have] по цене [oldCost]), и новой партией
/// ([output] по цене [batchCost]). Так же считается приход по накладной.
double averagedCost({required double have, required double oldCost, required double output, required double batchCost}) {
  if (!(batchCost > 0)) return oldCost; // пришло без цены — средняя прежняя
  final old = have > 0 && oldCost > 0 ? have : 0.0;
  final total = old + output;
  if (total <= 0) return batchCost;
  return (old * oldCost + output * batchCost) / total;
}

/// Себестоимость заготовки, ₽ за её единицу цены (за кг, литр, штуку) по
/// ценам продуктов рецепта. null — у какого-то продукта нет цены закупки.
double? preparedCostPrice(InventoryItem prepared, Map<String, InventoryItem> stock,
    {int depth = 0, Set<String> path = const {}}) {
  if (!prepared.isPrepared) return null;
  if (depth >= kMaxRecipeDepth || path.contains(prepared.id)) return null;
  var sum = 0.0;
  for (final c in prepared.recipe) {
    final inv = stock[c.inventoryItemId];
    if (inv == null || inv.id == prepared.id) return null;
    // Вложенная заготовка без своей цены (или «под заказ») — цена по её рецепту.
    if (kSaasMode && inv.isPrepared && (inv.costPrice <= 0 || inv.expandsOnSale)) {
      final sub = preparedCostPrice(inv, stock, depth: depth + 1, path: {...path, prepared.id});
      if (sub == null) return null;
      sum += inv.inPriceUnits(c.grossWeight, c.weightUnit) * sub;
      continue;
    }
    if (inv.costPrice <= 0) return null;
    sum += inv.costOf(c.grossWeight, c.weightUnit);
  }
  final outputInPriceUnit = prepared.unit.convertTo(prepared.recipeOutput, prepared.unit.priceUnit);
  if (outputInPriceUnit <= 0) return null;
  return sum / outputInPriceUnit;
}
