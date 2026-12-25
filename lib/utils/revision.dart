import '../models/inventory_models.dart';
import 'parse.dart';

/// Расчёты ревизии: ввод «3+10+0,5», итог в рублях, похожие пересорты.

/// Сумма из поля: «3+10+0,5», «2*12+4» (две коробки по 12 и ещё 4).
/// null — не число, минус или пусто.
double? parseCountExpr(String raw) {
  final text = raw.replaceAll(RegExp(r'[\s\u00A0]'), '').replaceAll(RegExp('[xXхХ×]'), '*').replaceAll(RegExp(r'\++$'), '');
  if (text.isEmpty) return null;
  var total = 0.0;
  for (final part in text.split('+')) {
    var k = 1.0;
    for (final f in part.split('*')) {
      final v = parseNumber(f);
      if (v == null || v < 0) return null;
      k *= v;
    }
    total += k;
  }
  return total > 1e7 ? null : tidy(total);
}

/// [now] продолжает [was]: к посчитанному добавили ещё полку.
bool isCountAddition(String was, String now) {
  String clean(String s) => s.replaceAll(RegExp(r'[\s\u00A0]'), '').replaceAll(RegExp(r'\++$'), '');
  return clean(was).isNotEmpty && clean(now).startsWith('${clean(was)}+');
}

/// Итог ревизии по посчитанным строкам.
class RevisionTotals {
  /// Недостача и излишек, ₽ по цене закупки (оба — положительные).
  final double short, over;
  final int counted, total, diffs;

  /// Расхождения без цены закупки — в рубли не попали.
  final int noCost;
  const RevisionTotals._(this.short, this.over, this.counted, this.total, this.diffs, this.noCost);

  factory RevisionTotals.of(Iterable<InventoryCountEntry> entries) {
    var short = 0.0, over = 0.0;
    var counted = 0, total = 0, diffs = 0, noCost = 0;
    for (final e in entries) {
      total++;
      if (!e.isCounted) continue;
      counted++;
      if (e.isEven) continue;
      diffs++;
      if (e.cost <= 0) noCost++;
      final s = toKop(e.diffSum);
      s < 0 ? short -= s : over += s;
    }
    return RevisionTotals._(toKop(short), toKop(over), counted, total, diffs, noCost);
  }

  double get net => toKop(over - short);
}

/// Похоже на пересорт: одного не хватает, а другого — столько же лишнего в той
/// же категории. Обычно перепутали при пробитии или приёмке.
List<(InventoryCountEntry missing, InventoryCountEntry extra)> likelyMixUps(Iterable<InventoryCountEntry> entries) {
  final list = [for (final e in entries) if (e.isCounted && !e.isEven) e];
  final extra = [for (final e in list) if (e.diff! > 0) e];
  final out = <(InventoryCountEntry, InventoryCountEntry)>[];
  for (final m in list.where((e) => e.diff! < 0)) {
    final i = extra.indexWhere((x) =>
        x.category == m.category && x.unit == m.unit && (x.diff! + m.diff!).abs() <= m.diff!.abs() * 0.1 + 1e-6);
    if (i >= 0) out.add((m, extra.removeAt(i)));
  }
  return out;
}
