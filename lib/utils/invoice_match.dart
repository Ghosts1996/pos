// Строки накладной ↔ позиции склада (касса, только SaaS). Тот же расчёт,
// что у прихода в кабинете (saas/console/upd-import.js): единица из
// накладной → единица склада, цена за кг/л/шт, похожесть названий и
// подбор позиции, скачок цены к прошлой закупке.

import '../models/inventory_models.dart';

/// «кг», «Г.», «литр», «шт», «уп» → единица склада или null.
InventoryUnit? unitFromLabel(String label) {
  final l = label.toLowerCase().replaceAll(RegExp(r'[.\s]'), '');
  if (RegExp(r'^(кг|килограмм)').hasMatch(l)) return InventoryUnit.kg;
  if (RegExp(r'^(г|гр|грамм)$').hasMatch(l)) return InventoryUnit.g;
  if (RegExp(r'^(л|литр|дм3)').hasMatch(l)) return InventoryUnit.l;
  if (RegExp(r'^(мл|миллилитр|см3)').hasMatch(l)) return InventoryUnit.ml;
  if (RegExp(r'^(шт|штук|бут|бутыл|уп|упак|пач|пачк|бан|банк|кор|коробк|рул|компл|набор|пар)').hasMatch(l)) return InventoryUnit.pcs;
  return null;
}

const _base = {
  InventoryUnit.g: ('mass', 1.0),
  InventoryUnit.kg: ('mass', 1000.0),
  InventoryUnit.ml: ('vol', 1.0),
  InventoryUnit.l: ('vol', 1000.0),
  InventoryUnit.pcs: ('pcs', 1.0),
};

/// Количество из единиц накладной в единицы склада; null — несовместимы.
double? convertQty(double qty, InventoryUnit from, InventoryUnit to) {
  final a = _base[from]!, b = _base[to]!;
  if (a.$1 != b.$1) return null;
  return qty * a.$2 / b.$2;
}

/// Цена закупки за единицу цены склада (₽/кг, ₽/л, ₽/шт) из цены за единицу накладной.
double costPerPriceUnit(double price, InventoryUnit lineUnit, InventoryUnit itemUnit) {
  final perOne = convertQty(1, lineUnit, itemUnit.priceUnit);
  if (perOne == null || perOne == 0) return 0;
  return (price / perOne * 100).roundToDouble() / 100;
}

/// Средняя цена закупки после прихода (в единицах цены склада).
double averageCost(double oldQty, double oldCost, double addQty, double addCost) {
  if (!(addCost > 0)) return oldCost;
  if (!(oldQty > 0) || !(oldCost > 0)) return (addCost * 100).roundToDouble() / 100;
  return ((oldQty * oldCost + addQty * addCost) / (oldQty + addQty) * 100).roundToDouble() / 100;
}

const _stop = {'и', 'в', 'с', 'для', 'по', 'на', 'гост', 'ту', 'шт', 'кг', 'г', 'л', 'мл', 'упак', 'уп', 'бут'};
List<String> _words(String s) => s
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAll(RegExp(r'''["«»'(),.;:%/\\+-]'''), ' ')
    .split(RegExp(r'\s+'))
    .where((w) => w.length > 1 && !_stop.contains(w) && !RegExp(r'^\d+([.,]\d+)?(г|гр|кг|л|мл|шт)?$').hasMatch(w))
    .toList();
String _stem(String w) => w.length > 5 ? w.substring(0, 5) : w;

/// Похожесть названий 0…1: общие слова (по основе) к числу слов короче из двух.
double nameSimilarity(String a, String b) => _sim(a, b).$1;

/// (похожесть, полнота): полнота — общие слова к числу слов длиннее из двух;
/// при равной похожести «Молоко Зорька» точнее, чем просто «Молоко».
(double, double) _sim(String a, String b) {
  final x = _words(a).map(_stem).toSet();
  final y = _words(b).map(_stem).toSet();
  if (x.isEmpty || y.isEmpty) return (0, 0);
  final common = x.where(y.contains).length;
  final lo = x.length < y.length ? x.length : y.length;
  final hi = x.length < y.length ? y.length : x.length;
  return (common / lo, common / hi);
}

/// Позиция склада для строки: совместимая единица и похожее название.
InventoryItem? matchStockItem(String name, InventoryUnit? unit, Iterable<InventoryItem> items, {double threshold = 0.6}) {
  InventoryItem? best;
  var bestScore = 0.0, bestFull = 0.0;
  for (final it in items) {
    if (!it.active) continue;
    if (unit != null && convertQty(1, unit, it.unit) == null) continue;
    final (s, full) = _sim(name, it.name);
    if (s >= threshold && (s > bestScore || (s == bestScore && full > bestFull))) {
      best = it;
      bestScore = s;
      bestFull = full;
    }
  }
  return best;
}

/// Изменение цены к прошлой закупке, %; null — сравнить не с чем.
double? priceJumpPct(double oldCost, double newCost) {
  if (!(oldCost > 0) || !(newCost > 0)) return null;
  return ((newCost - oldCost) / oldCost * 1000).roundToDouble() / 10;
}
