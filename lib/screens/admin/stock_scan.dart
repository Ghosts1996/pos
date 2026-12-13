import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../models/marking_code.dart';
import '../../services/firestore_service.dart';
import '../../services/hid_keys.dart';
import 'inventory_item_detail_screen.dart';

/// Склад по сканеру и камере (SaaS): отсканировали код на упаковке —
/// открывается карточка продукта, там «Приход» и «Списание». Код ещё не
/// привязан — выбрать продукт склада, код запоминается за ним.
///
/// Код маркировки «Честного знака» сводится к GTIN товара (одна банка
/// пива и вся упаковка — один продукт), EAN-13 и GTIN-14 ищутся оба.
String stockCodeOf(String raw) {
  final s = latinFromRuLayout(raw.trim());
  final m = MarkingCode.tryParse(s);
  if (m != null) return m.gtin;
  final digits = s.replaceAll(RegExp(r'\s'), '');
  return RegExp(r'^\d{8,14}$').hasMatch(digits) ? digits : s;
}

Future<void> openStockByScan(BuildContext context, Employee employee, String raw) async {
  final code = stockCodeOf(raw);
  if (code.length < 4) return;
  final fs = FirestoreService();
  InventoryItem? item;
  try {
    item = await fs.findInventoryItemByGtin(code);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не удалось найти код: $e')));
    }
    return;
  }
  if (!context.mounted) return;
  if (item == null) {
    item = await _bindCode(context, fs, code);
    if (item == null || !context.mounted) return;
  }
  await Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => InventoryItemDetailScreen(itemId: item!.id, employee: employee),
  ));
}

/// Код не знаком — выбрать продукт склада и запомнить код за ним.
Future<InventoryItem?> _bindCode(BuildContext context, FirestoreService fs, String code) async {
  final items = (await fs.inventoryItemsStream().first).where((i) => i.active).toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  if (!context.mounted) return null;
  final picked = await showDialog<InventoryItem>(
    context: context,
    builder: (ctx) => _BindDialog(code: code, items: items),
  );
  if (picked == null) return null;
  final updated = picked.copyWith(gtin: code);
  await fs.updateInventoryItem(updated);
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Код $code привязан к «${picked.name}» — дальше он будет находиться сразу')));
  }
  return updated;
}

class _BindDialog extends StatefulWidget {
  final String code;
  final List<InventoryItem> items;
  const _BindDialog({required this.code, required this.items});

  @override
  State<_BindDialog> createState() => _BindDialogState();
}

class _BindDialogState extends State<_BindDialog> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final q = _q.trim().toLowerCase();
    final list = q.isEmpty ? widget.items : widget.items.where((i) => i.name.toLowerCase().contains(q)).toList();
    return AlertDialog(
      title: const Text('Чей это код?'),
      content: SizedBox(
        width: 420,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Код ${widget.code} ещё не привязан. Выберите продукт склада — код запомнится, '
                'и в следующий раз продукт откроется сразу.'),
            const SizedBox(height: 10),
            TextField(
              key: const Key('stock-bind-search'),
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Название продукта'),
              onChanged: (v) => setState(() => _q = v),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: list.isEmpty
                  ? const Center(child: Text('Ничего не найдено. Сначала добавьте продукт на склад.'))
                  : ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (_, i) {
                        final it = list[i];
                        return ListTile(
                          minTileHeight: 48,
                          title: Text(it.name),
                          subtitle: it.gtin.isEmpty ? null : Text('уже есть код ${it.gtin} — заменится'),
                          onTap: () => Navigator.pop(context, it),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена'))],
    );
  }
}
