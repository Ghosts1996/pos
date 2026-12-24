import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/app_db.dart';
import '../data/local_firestore.dart' show LocalWriteBatch;
import '../models/inventory_models.dart';
import '../utils/parse.dart';
import '../utils/scan_code.dart';
import 'app_scope.dart';
import 'firestore_service.dart';

/// Почему списываем — те же причины, что в карточке продукта и в кабинете.
const kWriteOffReasons = ['Порча / истёк срок', 'Бой / брак', 'Питание персонала', 'Угощение гостю', 'Проработка блюда'];

/// Строка списания: продукт и сколько, в его единицах.
class WriteOffLine {
  final String itemId;
  double qty;

  /// Номера уже отсканированных упаковок — вторую такую же не считаем.
  final Set<String> marks = {};

  /// Акцизные марки бутылок — для акта в ЕГАИС.
  final List<String> excise = [];
  WriteOffLine(this.itemId, this.qty);
}

/// Списание сканером и вручную: собираем список, проводим одной записью.
class WriteOffDoc {
  final List<WriteOffLine> lines = [];

  bool hasMark(ScanCode code) => code.once && lines.any((l) => l.marks.contains(code.onceKey));

  /// Отсканировали упаковку, в ней [qty] продукта. null — эту уже считали.
  WriteOffLine? add(InventoryItem item, double qty, {ScanCode? code}) {
    if (code != null && hasMark(code)) return null;
    var line = lines.where((l) => l.itemId == item.id).firstOrNull;
    if (line == null) {
      line = WriteOffLine(item.id, 0);
    } else {
      lines.remove(line);
    }
    lines.insert(0, line);
    line.qty = tidy(line.qty + qty);
    if (code != null && code.once) {
      line.marks.add(code.onceKey);
      if (code.kind == ScanKind.alcohol) line.excise.add(code.raw);
    }
    return line;
  }

  List<WriteOffLine> get active => [for (final l in lines) if (l.qty > 0) l];
  List<String> get excise => [for (final l in active) ...l.excise];

  /// Во сколько обошлось, ₽ — по ценам закупки.
  double cost(Map<String, InventoryItem> stock) =>
      active.fold(0.0, (s, l) => s + (stock[l.itemId]?.costOf(l.qty, stock[l.itemId]!.unit) ?? 0));
}

class StockWriteOff {
  StockWriteOff._();

  /// Списать всё одной пачкой приращений: либо все строки, либо ни одной;
  /// без связи — в очередь. Две кассы остатки друг друга не затирают.
  static Future<void> post(WriteOffDoc doc, Map<String, InventoryItem> stock,
      {required String reason, String comment = '', required String employeeName}) async {
    final now = Timestamp.fromDate(DateTime.now()), batch = AppDb.instance.batch();
    final actId = AppScope.col('inventoryMovements').doc().id;
    final levels = <String, (double, InventoryUnit)>{};
    final why = comment.trim().isEmpty ? reason : '$reason: ${comment.trim()}';
    for (final l in doc.active) {
      final item = stock[l.itemId];
      if (item == null) continue;
      final after = tidy(item.quantity - l.qty);
      final ref = AppScope.col('inventoryItems').doc(item.id);
      final change = {'quantity': FieldValue.increment(-l.qty), 'updatedAt': now};
      batch is LocalWriteBatch ? batch.updateIfExists(ref, change) : batch.update(ref, change);
      final move = AppScope.col('inventoryMovements').doc();
      batch.set(
          move,
          InventoryMovement(
            id: move.id,
            itemId: item.id,
            itemName: item.name,
            unit: item.unit,
            type: 'writeoff',
            delta: -l.qty,
            resultingQty: after,
            reason: why,
            employeeName: employeeName,
            createdAt: now.toDate(),
          ).toMap()
            ..['actId'] = actId);
      levels[item.id] = (after, item.unit);
    }
    if (levels.isEmpty) return;
    await FirestoreService.settled(batch.commit());
    FirestoreService().syncStopLists(levels).ignore();
  }

  /// Как назвать причину в акте ЕГАИС.
  static String egaisType(String reason) =>
      reason.startsWith('Порча') || reason.startsWith('Бой') ? 'Порча' : 'Иные цели';
}
