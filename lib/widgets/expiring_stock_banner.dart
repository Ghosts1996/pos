import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../services/firestore_service.dart';
import '../theme/app_colors.dart';
import '../utils/stock_expiry.dart';

/// Плашка над остатками склада (только SaaS): продукты, у которых срок
/// годности кончается в 48 часов или уже вышел. Срок пишет приход
/// («Годен до»). Нажатие — открыть позицию. Нет таких — ничего не видно.
class ExpiringStockBanner extends StatefulWidget {
  final void Function(InventoryItem item) onOpen;
  final Future<List<(InventoryItem, ExpiringBatch)>> Function()? load;
  const ExpiringStockBanner({super.key, required this.onOpen, this.load});

  @override
  State<ExpiringStockBanner> createState() => _ExpiringStockBannerState();
}

class _ExpiringStockBannerState extends State<ExpiringStockBanner> {
  late final Future<List<(InventoryItem, ExpiringBatch)>> _f =
      (widget.load ?? FirestoreService().expiringStock)().catchError((Object _) => <(InventoryItem, ExpiringBatch)>[]);

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<(InventoryItem, ExpiringBatch)>>(
      future: _f,
      builder: (context, snap) {
        final list = snap.data ?? const [];
        if (list.isEmpty) return const SizedBox.shrink();
        final now = DateTime.now();
        return Container(
          margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          decoration: BoxDecoration(
            color: AppColors.danger.withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: AppColors.danger.withValues(alpha: 0.3)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.hourglass_bottom, size: 18, color: AppColors.danger),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('Срок годности кончается',
                        style: TextStyle(fontWeight: FontWeight.w700, color: AppColors.danger)),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text('Пустите в работу первыми или в блюдо дня; испортилось — спишите.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.3)),
              const SizedBox(height: 4),
              for (final (item, b) in list.take(8))
                InkWell(
                  onTap: () => widget.onOpen(item),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text('${item.name} — ${item.unit.formatWithLabel(b.left)}',
                                style: const TextStyle(fontWeight: FontWeight.w600)),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              'до ${dayMonth(b.expires)}${expiryNote(b.expires, now).isEmpty ? '' : ' · ${expiryNote(b.expires, now)}'}',
                              textAlign: TextAlign.end,
                              style: TextStyle(color: AppColors.danger, fontSize: 12.5),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (list.length > 8)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text('и ещё ${list.length - 8}', style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
                ),
            ],
          ),
        );
      },
    );
  }
}
