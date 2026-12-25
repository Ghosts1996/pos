import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../theme/app_colors.dart';
import '../utils/bill_split.dart';
import 'dish_photo.dart';
import 'happy_price_text.dart';
import 'hold_to_remove.dart';

/// Выход порции: «250 г», «0,5 л»; у штучного и без выхода — пусто.
String portionOf(MenuItem i) {
  if (i.weight <= 0 || i.byWeight || i.isComposite) return '';
  final unit = switch (i.weightUnit) {
    InventoryUnit.g => 'г',
    InventoryUnit.kg => 'кг',
    InventoryUnit.ml => 'мл',
    InventoryUnit.l => 'л',
    InventoryUnit.pcs => '',
  };
  if (unit.isEmpty) return '';
  final v = i.weight == i.weight.roundToDouble() ? i.weight.toStringAsFixed(0) : '${i.weight}'.replaceAll('.', ',');
  return '$v $unit';
}

/// Блюдо в меню. С фото — фото на всю карточку, название и цена на тёмной
/// вуали; без фото — спокойная карточка с крупным названием. Нажатие в любое
/// место добавляет порцию; сколько уже в счёте — латунный кружок, рядом «−»
/// (долгим нажатием, как в счёте).
class MenuDishCard extends StatelessWidget {
  const MenuDishCard({
    super.key,
    required this.item,
    required this.qty,
    required this.onAdd,
    required this.onRemoveOne,
    this.section = '',
    this.dim = false,
  });
  final MenuItem item;
  final int qty;
  final VoidCallback onAdd, onRemoveOne;

  /// Раздел — в результатах поиска.
  final String section;

  /// Сейчас не подают (раздел по часам).
  final bool dim;

  static const _ivory = Color(0xFFFDF6EA);

  @override
  Widget build(BuildContext context) {
    final photo = item.imageUrl.isNotEmpty;
    final ink = photo ? _ivory : AppColors.textPrimary;
    final portion = portionOf(item);
    final name = Text(
      item.name,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.18, letterSpacing: -0.2, color: ink),
    );
    final price = Row(children: [
      Flexible(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: HappyPriceText(
            item,
            suffix: item.byWeight ? '/кг' : '',
            accent: photo ? const Color(0xFFF1D299) : null,
            style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w600,
                color: photo ? const Color(0xFFEBDDC6) : AppColors.accent,
                fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
      ),
      if (portion.isNotEmpty) ...[
        const SizedBox(width: 8),
        Text(portion,
            maxLines: 1,
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: photo ? const Color(0xBFEBDDC6) : AppColors.textMuted)),
      ],
    ]);
    final under = section.isEmpty
        ? null
        : Text(section,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: photo ? const Color(0xBFEBDDC6) : AppColors.textMuted));
    final body = photo
        ? Stack(fit: StackFit.expand, children: [
            DishPhoto(url: item.imageUrl, name: item.name, radius: 0),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x0018100A), Color(0x4D18100A), Color(0xEB140D08)],
                  stops: [0.25, 0.52, 1],
                ),
              ),
            ),
            Positioned(
              left: 14,
              right: 12,
              bottom: 12,
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                name,
                if (under != null) under,
                const SizedBox(height: 3),
                price,
              ]),
            ),
          ])
        : Padding(
            // Кружок с количеством — справа сверху: названию оставляем место.
            padding: EdgeInsets.fromLTRB(14, 13, qty > 0 ? 44 : 12, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: Align(alignment: Alignment.topLeft, child: name)),
              if (under != null) under,
              const SizedBox(height: 4),
              price,
            ]),
          );
    return Semantics(
      button: true,
      label: '${item.name}, ${formatKopecks((item.price * 100).round())}${qty > 0 ? ', в счёте $qty' : ''}',
      child: Opacity(
        opacity: dim ? 0.5 : 1,
        child: Material(
          color: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: qty > 0
                ? BorderSide(color: AppColors.palette.chipSelected == AppColors.primary ? AppColors.accent : AppColors.primary, width: 2.5)
                : BorderSide(color: AppColors.border.withValues(alpha: AppColors.isLight ? 1 : 0.5)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onAdd,
            child: Stack(fit: StackFit.expand, children: [
              body,
              if (qty > 0) ...[
                Positioned(
                  right: 9,
                  top: 9,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 34),
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: AppColors.primary, borderRadius: BorderRadius.circular(17)),
                    child: Text('$qty', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.1, color: AppColors.onPrimary)),
                  ),
                ),
                Positioned(
                  right: 2,
                  bottom: 2,
                  child: SizedBox.square(
                    dimension: 48,
                    child: HoldToRemove(
                      onRemove: onRemoveOne,
                      child: Center(
                        child: Container(
                          width: 34,
                          height: 34,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                              color: photo ? const Color(0xB3180F08) : AppColors.secondary, shape: BoxShape.circle),
                          child: Icon(Icons.remove_rounded, size: 20, color: ink),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}
