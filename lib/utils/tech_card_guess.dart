import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import 'name_match.dart';
import 'pack_size.dart';

/// Готовый товар («Кола 0,33», «Вода») продаётся как лежит на складе —
/// техкарту касса предлагает сама: один продукт и сколько его уходит.
/// Количество берём, только когда оно ясно: штука или объём из названия.
class TechCardGuess {
  final MenuItem dish;
  final InventoryItem product;
  final MenuItemComponent line;
  const TechCardGuess(this.dish, this.product, this.line);

  static TechCardGuess? of(MenuItem dish, Iterable<InventoryItem> stock) {
    if (dish.byWeight || dish.hourly || dish.isComposite) return null;
    final like = suggestStock(dish.name, stock.where((i) => i.active && !i.isPrepared), limit: 1, threshold: 0.75);
    if (like.isEmpty) return null;
    final p = like.first;
    // «Кола 0,5» и «Кола 0,33» на складе — разные товары.
    final mine = PackSize.fromName(dish.name), its = PackSize.fromName(p.name);
    if (mine != null && its != null && !mine.sameAs(its)) return null;
    if (p.unit == InventoryUnit.pcs) {
      return TechCardGuess(dish, p, MenuItemComponent(inventoryItemId: p.id, weight: 1, weightUnit: InventoryUnit.pcs));
    }
    if (mine == null || !mine.unit.compatibleWith(p.unit)) return null;
    return TechCardGuess(dish, p, MenuItemComponent(inventoryItemId: p.id, weight: mine.amount, weightUnit: mine.unit));
  }
}
