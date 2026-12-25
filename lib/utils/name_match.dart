import '../models/inventory_models.dart';
import 'pack_size.dart';

/// Похожесть названий меню, склада и подсказок по штрихкоду — терпимая к
/// латинице («Coca-Cola» и «Кола», «Боржоми» и «Borjomi») и к опечатке в
/// одну букву. Для строк накладных — прежний точный подбор (invoice_match).
double looseSimilarity(String a, String b) => _score(_words(a), _words(b)).$1;

const _stop = {
  'и', 'в', 'с', 'со', 'из', 'для', 'по', 'на', 'под', 'к', 'гост', 'ту', 'шт', 'уп', 'упак', 'бут', 'пэт', 'стекло', 'жб',
  'the', 'of', 'and', 'with', 'a',
};

const _cyr = {
  'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e', 'ё': 'e', 'ж': 'j', 'з': 'z', 'и': 'i', 'й': 'i', 'к': 'k',
  'л': 'l', 'м': 'm', 'н': 'n', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's', 'т': 't', 'у': 'u', 'ф': 'f', 'х': 'h', 'ц': 'ts',
  'ч': 'ch', 'ш': 'sh', 'щ': 'sh', 'ъ': '', 'ы': 'i', 'ь': '', 'э': 'e', 'ю': 'u', 'я': 'a',
};

/// Слово «на слух»: кириллица и латиница сводятся к одной записи.
String _sound(String word) {
  var w = word.toLowerCase().replaceAll('дж', 'ж');
  w = w.split('').map((c) => _cyr[c] ?? c).join();
  for (final (from, to) in const [
    ('sch', 'sh'), ('zh', 'j'), ('kh', 'h'), ('ph', 'f'), ('th', 't'), ('ck', 'k'), ('ee', 'i'), ('oo', 'u'), ('ou', 'u'),
    ('ce', 'se'), ('ci', 'si'), ('cy', 'si'), ('qu', 'k'), ('q', 'k'), ('x', 'ks'), ('w', 'v'), ('y', 'i'),
  ]) {
    w = w.replaceAll(from, to);
  }
  w = w.replaceAllMapped(RegExp(r'c(?!h)'), (_) => 'k');
  return w.replaceAllMapped(RegExp(r'(.)\1+'), (m) => m.group(1)!);
}

/// Слово названия: как звучит и латиницей ли написано.
typedef _Word = ({String sound, bool latin});

// «Техкарты» сверяют каждое блюдо с каждым продуктом склада: разбирать одно
// название сотни раз — секунды ожидания. Помним разобранное.
final _known = <String, List<_Word>>{};

List<_Word> _words(String s) {
  if (_known.length > 5000) _known.clear();
  return _known[s] ??= _split(s);
}

List<_Word> _split(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r'''["«»'’(),.;:%/\\+\-–—*×№!?]'''), ' ')
    .split(RegExp(r'\s+'))
    .where((w) => w.length > 1 && !_stop.contains(w) && !RegExp(r'^\d+([.,]\d+)?[а-яёa-z]{0,3}$').hasMatch(w))
    .map((w) => (sound: _sound(w), latin: RegExp('[a-z]').hasMatch(w)))
    .where((w) => w.sound.length > 1)
    .toSet()
    .toList();

/// Согласные слова — ими заимствованное название совпадает, как бы его ни
/// прочли: «Sprite» и «Спрайт» → «sprt».
String _bones(String s) =>
    s.replaceAll('sh', 'S').replaceAll('ch', 'C').replaceAll('ts', 'T').replaceAll(RegExp('[aeiou]'), '');

bool _same(_Word a, _Word b) {
  final x = a.sound.length > 5 ? a.sound.substring(0, 5) : a.sound, y = b.sound.length > 5 ? b.sound.substring(0, 5) : b.sound;
  if (x == y) return true;
  if (a.latin != b.latin) {
    final p = _bones(a.sound);
    if (p.length >= 3 && p == _bones(b.sound)) return true;
  }
  if (x.length < 5 || y.length < 5) return false;
  // Опечатка в одну букву.
  var diff = 0;
  for (var i = 0; i < 5; i++) {
    if (x[i] != y[i]) diff++;
  }
  return diff <= 1;
}

/// (доля общих слов от короткого названия, от длинного).
(double, double) _score(List<_Word> a, List<_Word> b) {
  if (a.isEmpty || b.isEmpty) return (0, 0);
  final common = a.where((x) => b.any((y) => _same(x, y))).length;
  final lo = a.length < b.length ? a.length : b.length, hi = a.length < b.length ? b.length : a.length;
  final c = common > lo ? lo : common;
  return (c / lo, c / hi);
}

/// Продукты склада, похожие на [name], — лучшие сверху. Совпал объём или
/// вес («Кола 0,33» и «Coca-Cola 0,33 л») — выше, другой объём — ниже.
/// [unit] — предлагать только в совместимых единицах.
List<InventoryItem> suggestStock(String name, Iterable<InventoryItem> items, {int limit = 3, InventoryUnit? unit, double threshold = 0.5}) {
  final words = _words(name);
  if (words.isEmpty) return const [];
  final pack = PackSize.fromName(name);
  final found = <(InventoryItem, double)>[];
  for (final it in items) {
    if (!it.active || (unit != null && !unit.compatibleWith(it.unit))) continue;
    final (short, full) = _score(words, _words(it.name));
    if (short < threshold) continue;
    var rank = short * 2 + full;
    final p = pack == null ? null : PackSize.fromName(it.name);
    if (p != null) rank += pack!.sameAs(p) ? 0.5 : -0.5;
    found.add((it, rank));
  }
  found.sort((a, b) {
    final c = b.$2.compareTo(a.$2);
    return c != 0 ? c : a.$1.name.length.compareTo(b.$1.name.length);
  });
  return [for (final f in found.take(limit)) f.$1];
}
