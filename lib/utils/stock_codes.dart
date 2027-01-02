import '../models/inventory_models.dart';
import 'pack_size.dart';
import 'scan_code.dart';

/// Коды товара на складе (SaaS): по чему касса узнаёт продукт сканером и
/// сколько его в одной упаковке.

/// Код в том виде, в каком он хранится у продукта ([ScanCode.keyOf]).
String stockKeyOf(String code) => ScanCode.keyOf(code);

/// Все коды продукта, включая старое поле «Штрихкод».
Set<String> codesOf(InventoryItem item) => {
      if (item.gtin.trim().isNotEmpty) stockKeyOf(item.gtin),
      ...item.codes,
    };

/// Код товара для чека — штука, а не короб; '' — штрихкода у продукта нет.
String unitGtin(InventoryItem item) =>
    codesOf(item).where((k) => RegExp(r'^0\d{13}$').hasMatch(k) && ScanCode.checkDigitOk(k)).firstOrNull ?? '';

/// Штрихкод для человека: без лишних нулей впереди — как на упаковке.
String codeText(String key) => key.length == 14 && key.startsWith('0') ? key.substring(1) : key;

/// Продукт, найденный по коду.
class ScanMatch {
  final InventoryItem item;

  /// Сколько продукта в этом сканировании, в единицах продукта. null — касса
  /// не знает (короб без количества, бутылка без объёма) — надо спросить.
  final double? qty;

  /// Код уже был привязан. false — догадались сами: короб с тем же товаром.
  final bool sure;

  const ScanMatch(this.item, this.qty, {this.sure = true});
}

/// Чей это код: сначала точное совпадение, потом короб уже знакомого товара
/// (у «1460…» и «0460…» одинаковые все цифры, кроме первой и контрольной).
ScanMatch? matchScan(ScanCode code, Iterable<InventoryItem> items) {
  if (code.key.isEmpty) return null;
  for (final i in items) {
    if (i.active && codesOf(i).contains(code.key)) return ScanMatch(i, qtyOfScan(i, code));
  }
  if (!code.isBoxGtin) return null;
  final body = code.key.substring(1, 13);
  for (final i in items) {
    if (i.active && codesOf(i).any((k) => k.length == 14 && k.substring(1, 13) == body)) return ScanMatch(i, null, sure: false);
  }
  return null;
}

/// Сколько продукта в одном сканировании кода, в единицах продукта.
double? qtyOfScan(InventoryItem item, ScanCode code) {
  // Вес или объём прямо в коде: этикетка весов, сыр с весом, кега.
  if (code.weightKg > 0 && item.unit.compatibleWith(InventoryUnit.kg)) {
    return InventoryUnit.kg.convertTo(code.weightKg, item.unit);
  }
  if (code.liters > 0 && item.unit.compatibleWith(InventoryUnit.l)) {
    return InventoryUnit.l.convertTo(code.liters, item.unit);
  }
  final known = item.codeQty[code.key];
  if (known != null) return known * code.count;
  // Код короба вписали в кабинете, а сколько в нём — нет: не «одна штука»,
  // а вопрос человеку (ответ касса запомнит).
  if (code.many) return null;
  if (item.unit == InventoryUnit.pcs) return code.count.toDouble();
  // «Виски 0,7 л» ведут в литрах — объём бутылки уже в названии.
  final pack = PackSize.fromName(item.name)?.inUnit(item.unit);
  return pack == null ? null : pack * code.count;
}
