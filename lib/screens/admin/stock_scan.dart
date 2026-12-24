import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../utils/scan_code.dart';
import '../../widgets/scan_resolver.dart';
import 'inventory_item_detail_screen.dart';
import 'receiving_screen.dart';

/// Склад по сканеру и камере (SaaS): отсканировали код на упаковке —
/// открывается карточка продукта, там «Приход» и «Списание». Незнакомый код —
/// окно «Новый код — что это?», ответ запоминается. QR ветсертификата
/// открывает «Приход товара».
Future<void> openStockByScan(BuildContext context, Employee employee, String raw) async {
  final code = ScanCode.parse(raw);
  if (code.raw.length < 4) return;
  final messenger = ScaffoldMessenger.of(context), nav = Navigator.of(context);
  if (code.kind == ScanKind.vet) {
    await nav.push(MaterialPageRoute(builder: (_) => ReceivingScreen(scan: raw)));
    return;
  }
  try {
    final fs = FirestoreService();
    final List<InventoryItem> stock = await fs.inventoryItemsStream().first;
    if (!context.mounted) return;
    final found = await resolveScan(context, code, stock, service: fs, needQty: false);
    if (found == null) return;
    await nav.push(MaterialPageRoute(builder: (_) => InventoryItemDetailScreen(itemId: found.item.id, employee: employee)));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(scanErrorText(e))));
  }
}
