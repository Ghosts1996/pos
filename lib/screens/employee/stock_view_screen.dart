import 'package:flutter/material.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/data_wait.dart';

/// Остатки склада — только для просмотра. Сотрудник видит те же позиции
/// и количества, что и админ на вкладке «Остатки», но без возможности
/// заводить, редактировать, удалять позиции или проводить приход/списание
/// вручную — эти действия остаются в админке ([InventoryScreen]) и в
/// процессе ревизии ([InventoryCountEntryScreen]), чтобы остатки
/// менялись только контролируемо.
class StockViewScreen extends StatefulWidget {
  const StockViewScreen({super.key});

  @override
  State<StockViewScreen> createState() => _StockViewScreenState();
}

class _StockViewScreenState extends State<StockViewScreen> {
  late final _stock = FirestoreService().inventoryItemsStream();
  String _q = '';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Остатки склада')),
      body: CenteredBody(
        maxWidth: 760,
        child: StreamBuilder<List<InventoryItem>>(
          stream: _stock,
          builder: (context, snap) {
            if (!snap.hasData) return DataWait(snap.error);
            final all = snap.data!.where((i) => i.active).toList();
            if (all.isEmpty) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Позиций склада пока нет.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted),
                  ),
                ),
              );
            }

            final lowCount = all.where((i) => i.isLow).length;
            // Посуда — после продуктов, своими группами.
            String groupOf(InventoryItem i) => [if (i.ware) 'Посуда', if (i.category.isNotEmpty) i.category].join(' · ');
            final shown = [for (final i in all) if (searchMatches(_q, [i.name, i.category])) i]
              ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
            final categories = [
              for (final ware in [false, true])
                ...{for (final i in shown) if (i.ware == ware) groupOf(i)}.toList()..sort(),
            ];

            return ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                if (all.length > 7) ListSearchField(hint: 'Найти на складе', onChanged: (v) => setState(() => _q = v)),
                if (_q.isNotEmpty && shown.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('Ничего не нашлось', textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
                  ),
                if (lowCount > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Row(
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 16, color: AppColors.warning),
                        const SizedBox(width: 6),
                        Text(
                          'Мало на складе: $lowCount',
                          style: TextStyle(color: AppColors.warning, fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                for (final cat in categories) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                    child: Text(
                      cat.isEmpty ? 'Без категории' : cat,
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  ...shown.where((i) => groupOf(i) == cat).map((item) => _ItemTile(item: item)),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ItemTile extends StatelessWidget {
  final InventoryItem item;
  const _ItemTile({required this.item});

  @override
  Widget build(BuildContext context) {
    final qtyColor = item.isLow ? AppColors.danger : AppColors.textPrimary;
    return ListTile(
      leading: Icon(
        item.isLow ? Icons.warning_amber_rounded : Icons.inventory_2_outlined,
        color: item.isLow ? AppColors.warning : AppColors.textMuted,
      ),
      title: Text(item.name),
      subtitle: item.minQuantity > 0 ? Text('мин. ${item.unit.formatWithLabel(item.minQuantity)}') : null,
      trailing: Text(
        item.unit.formatWithLabel(item.quantity),
        style: TextStyle(color: qtyColor, fontWeight: FontWeight.w700, fontSize: 15),
      ),
    );
  }
}