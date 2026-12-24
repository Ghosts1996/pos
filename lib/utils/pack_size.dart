import '../models/inventory_models.dart';

/// Сколько продукта в одной упаковке — по названию: «Молоко 3,2 % 930 мл» →
/// 930 мл, «Вода 0,5 л × 12» → 0,5 л и 12 штук в коробке.
class PackSize {
  final double amount;
  final InventoryUnit unit;

  /// Штук в коробке, если в названии она указана («× 12»); 1 — одна.
  final int count;

  const PackSize(this.amount, this.unit, {this.count = 1});

  /// Сколько это в единицах [to]; null — несовместимы (литры и килограммы).
  double? inUnit(InventoryUnit to) => unit.compatibleWith(to) ? unit.convertTo(amount, to) : null;

  /// «0,5 л», «930 мл».
  String get label => unit.formatWithLabel(amount);

  /// Одинаковый ли объём или вес у двух упаковок.
  bool sameAs(PackSize o) {
    final v = o.inUnit(unit);
    return v != null && (v - amount).abs() < amount * 0.02;
  }

  static const _units = {
    'мл': InventoryUnit.ml, 'ml': InventoryUnit.ml,
    'л': InventoryUnit.l, 'литр': InventoryUnit.l, 'литра': InventoryUnit.l, 'l': InventoryUnit.l,
    'г': InventoryUnit.g, 'гр': InventoryUnit.g, 'грамм': InventoryUnit.g, 'g': InventoryUnit.g, 'gr': InventoryUnit.g,
    'кг': InventoryUnit.kg, 'kg': InventoryUnit.kg,
  };
  static const _u = r'(мл|литра|литр|л|кг|грамм|гр|г|ml|kg|gr|g|l)';
  static final _size = RegExp(r'(?:^|[^\d.,])(\d+(?:[.,]\d+)?)\s*' + _u + r'(?![а-яёa-z])', caseSensitive: false);
  // «12 × 0,5 л» и «0,5 л × 12»: х — русская или латинская, знак умножения, звёздочка.
  static final _before = RegExp(r'(\d{1,3})\s*[xх×*]\s*(\d+(?:[.,]\d+)?)\s*' + _u + r'(?![а-яёa-z])', caseSensitive: false);
  static final _after = RegExp(r'^\s*[xх×*/]\s*(\d{1,3})(?![\d.,]|\s*%)', caseSensitive: false);
  // «Пиво 0,5», «Кола 0.33» — объём без единицы бывает только у напитков.
  static final _bare = RegExp(r'(?:^|\s)(0[.,](?:2|25|275|28|3|33|35|355|375|4|44|45|47|48|5|568|6|7|75)|1[.,]5)(?=$|[\s,;()/])');

  static double _n(String s) => double.parse(s.replaceAll(',', '.'));

  /// null — в названии нет ни веса, ни объёма. Проценты («3,2 %») и
  /// крепость («40 %») за размер не принимаются.
  static PackSize? fromName(String name) {
    final text = name.replaceAll('\u00a0', ' ');
    final b = _before.firstMatch(text);
    if (b != null) {
      final v = _n(b.group(2)!);
      final n = int.parse(b.group(1)!);
      if (v > 0 && n > 0) return PackSize(v, _units[b.group(3)!.toLowerCase()]!, count: n);
    }
    // Несколько размеров («нетто 180 г, брутто 200 г») — берём первый.
    final m = _size.firstMatch(text);
    if (m != null) {
      final v = _n(m.group(1)!);
      if (v > 0) {
        final a = _after.firstMatch(text.substring(m.end));
        final n = a == null ? 1 : int.parse(a.group(1)!);
        return PackSize(v, _units[m.group(2)!.toLowerCase()]!, count: n < 1 ? 1 : n);
      }
    }
    final bare = _bare.firstMatch(text);
    return bare == null ? null : PackSize(_n(bare.group(1)!), InventoryUnit.l);
  }
}
