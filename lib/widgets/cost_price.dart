import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../services/firestore_service.dart';
import '../services/people_directory.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/parse.dart';

/// «за килограмм», «за литр», «за штуку» — за что цена закупки.
String perUnitText(InventoryUnit u) => switch (u.priceUnit) {
      InventoryUnit.kg => 'за килограмм',
      InventoryUnit.l => 'за литр',
      _ => 'за штуку',
    };

/// «450 ₽/кг» или «нет цены».
String costPriceText(InventoryItem i) =>
    i.costPrice > 0 ? '${numText(i.costPrice)} ₽/${i.unit.priceUnit.label}' : 'нет цены';

String _day(DateTime d) => '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

/// Исправить цену закупки продукта (SaaS). Себестоимость всех блюд с ним
/// считается из этой цены. [move] — правим цену конкретного прихода из
/// истории; без него — текущую цену, а ошибку в последнем приходе можно
/// исправить галочкой. Возвращает true, если сохранили.
Future<bool> showCostPriceDialog(
  BuildContext context,
  InventoryItem item, {
  InventoryMovement? move,
  bool moveIsLast = false,
  FirestoreService? service,
  String employeeName = '',
}) async {
  final fs = service ?? FirestoreService();
  final messenger = ScaffoldMessenger.maybeOf(context);
  final res = await showDialog<(double, InventoryMovement?, bool)>(
    context: context,
    builder: (_) => _CostPriceDialog(item: item, move: move, moveIsLast: moveIsLast, fs: fs),
  );
  if (res == null) return false;
  final (price, receipt, setCurrent) = res;
  try {
    await fs.setInventoryCost(item, price,
        receipt: receipt, setCurrent: setCurrent, employeeName: employeeName.isEmpty ? Pd.actorName : employeeName);
    messenger?.showSnackBar(SnackBar(
        content: Text(price > 0
            ? '${item.name}: ${numText(price)} ₽ ${perUnitText(item.unit)}${receipt != null ? ', приход исправлен' : ''}'
            : '${item.name}: цена закупки убрана')));
    return true;
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text('Цена не сохранилась. ${humanError(e)}')));
    return false;
  }
}

class _CostPriceDialog extends StatefulWidget {
  final InventoryItem item;
  final InventoryMovement? move;
  final bool moveIsLast;
  final FirestoreService fs;
  const _CostPriceDialog({required this.item, required this.move, required this.moveIsLast, required this.fs});

  @override
  State<_CostPriceDialog> createState() => _CostPriceDialogState();
}

class _CostPriceDialogState extends State<_CostPriceDialog> {
  late final _was = widget.move?.unitCost ?? widget.item.costPrice;
  late final _ctrl = TextEditingController(text: _was > 0 ? numText(_was) : '');
  InventoryMovement? _last;
  bool _fixLast = false;
  late bool _setCurrent = widget.moveIsLast;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl.selection = TextSelection(baseOffset: 0, extentOffset: _ctrl.text.length);
    if (widget.move == null) {
      widget.fs.lastPricedReceipt(widget.item.id).then((m) {
        if (mounted && m != null) setState(() => _last = m);
      });
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _ok() {
    final v = _ctrl.text.trim().isEmpty ? null : parsePrice(_ctrl.text);
    final lot = widget.move ?? (_fixLast ? _last : null);
    if (v == null || (lot != null && v <= 0)) {
      return setState(() => _error = lot != null ? 'Цена прихода — больше нуля' : 'Впишите цену числом');
    }
    Navigator.of(context).pop((v, lot, widget.move == null || _setCurrent));
  }

  @override
  Widget build(BuildContext context) {
    final i = widget.item;
    final last = _last;
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35);
    return AlertDialog(
      scrollable: true,
      title: Text(widget.move == null ? 'Цена закупки' : 'Цена прихода ${_day(widget.move!.createdAt)}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(i.name, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          TextField(
            key: const Key('cost-price-field'),
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: 'Цена ${perUnitText(i.unit)}, ₽', errorText: _error),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
            onSubmitted: (_) => _ok(),
          ),
          if (last != null)
            CheckboxListTile(
              key: const Key('cost-price-fix-receipt'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _fixLast,
              onChanged: (v) => setState(() => _fixLast = v ?? false),
              title: Text('Ошибка была в приходе ${_day(last.createdAt)}', style: const TextStyle(fontSize: 14)),
              subtitle: Text(
                  '${last.unit.formatWithLabel(last.delta)} по ${numText(last.unitCost)} ₽ — исправить и там, чтобы пересчиталась прибыль',
                  style: muted),
            ),
          if (widget.move != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _setCurrent,
              onChanged: (v) => setState(() => _setCurrent = v ?? false),
              title: const Text('Поставить и текущей ценой закупки', style: TextStyle(fontSize: 14)),
            ),
          const SizedBox(height: 10),
          Text(
            widget.move == null
                ? 'Себестоимость блюд с этим продуктом пересчитается сразу. Количество на складе не изменится.'
                : 'Ошиблись в количестве — отмените приход и проведите его заново.',
            style: muted,
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Отмена')),
        FilledButton(key: const Key('cost-price-save'), onPressed: _ok, child: const Text('Сохранить')),
      ],
    );
  }
}

/// Цена закупки кнопкой с карандашом: «450 ₽/кг ✎», «нет цены ✎» — янтарём.
class CostPriceButton extends StatelessWidget {
  final InventoryItem item;
  final VoidCallback onTap;
  const CostPriceButton({super.key, required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final none = item.costPrice <= 0;
    return Tooltip(
      message: none ? 'Указать цену закупки' : 'Исправить цену закупки',
      child: TextButton.icon(
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 40),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          visualDensity: VisualDensity.compact,
          foregroundColor: none ? AppColors.warning : AppColors.primary,
        ),
        onPressed: onTap,
        icon: const Icon(Icons.edit_outlined, size: 16),
        label: Text(costPriceText(item), style: const TextStyle(fontSize: 13)),
      ),
    );
  }
}
