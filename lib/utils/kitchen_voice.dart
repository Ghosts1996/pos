/// Голосовые команды на экране «Кухня и бар» (SaaS): руки заняты —
/// «готово стол пять», «принял третий», «выдано вип».
///
/// Только разбор текста: речь распознаёт сам телефон (без отправки звука),
/// здесь — что сделать и с каким столом. Ничего не угадываем: если стол не
/// нашёлся или подходит к нескольким — команда не выполняется, повар видит,
/// что услышано.
library;

enum KitchenVoiceAction { accept, ready, served }

class KitchenVoiceCommand {
  final KitchenVoiceAction action;

  /// Что осталось от фразы после действия: «5», «вип», «барная 2».
  final String target;
  const KitchenVoiceCommand(this.action, this.target);
}

String _norm(String s) => s.toLowerCase().replaceAll('ё', 'е');

List<String> _tokens(String s) => _norm(s).split(RegExp(r'[^a-zа-я0-9]+')).where((t) => t.isNotEmpty).toList();

const _units = {
  'ноль': 0, 'один': 1, 'одна': 1, 'одного': 1, 'первый': 1, 'первого': 1, 'первому': 1, 'первом': 1,
  'два': 2, 'две': 2, 'второй': 2, 'второго': 2, 'второму': 2, 'втором': 2,
  'три': 3, 'третий': 3, 'третьего': 3, 'третьему': 3, 'третьем': 3,
  'четыре': 4, 'четвертый': 4, 'четвертого': 4, 'четвертому': 4,
  'пять': 5, 'пятый': 5, 'пятого': 5, 'пятому': 5,
  'шесть': 6, 'шестой': 6, 'шестого': 6, 'шестому': 6,
  'семь': 7, 'седьмой': 7, 'седьмого': 7, 'седьмому': 7,
  'восемь': 8, 'восьмой': 8, 'восьмого': 8, 'восьмому': 8,
  'девять': 9, 'девятый': 9, 'девятого': 9, 'девятому': 9,
};
const _teens = {
  'десять': 10, 'десятый': 10, 'десятого': 10, 'одиннадцать': 11, 'одиннадцатый': 11, 'двенадцать': 12, 'двенадцатый': 12,
  'тринадцать': 13, 'тринадцатый': 13, 'четырнадцать': 14, 'четырнадцатый': 14, 'пятнадцать': 15, 'пятнадцатый': 15,
  'шестнадцать': 16, 'шестнадцатый': 16, 'семнадцать': 17, 'семнадцатый': 17, 'восемнадцать': 18, 'восемнадцатый': 18,
  'девятнадцать': 19, 'девятнадцатый': 19,
};
const _tens = {
  'двадцать': 20, 'двадцатый': 20, 'тридцать': 30, 'тридцатый': 30, 'сорок': 40, 'сороковой': 40,
  'пятьдесят': 50, 'шестьдесят': 60, 'семьдесят': 70, 'восемьдесят': 80, 'девяносто': 90,
};

/// «двадцать пять» → «25», «стол пятый» → «стол 5»: числа словами — цифрами.
List<String> numberTokens(List<String> words) {
  final out = <String>[];
  for (var k = 0; k < words.length; k++) {
    final w = words[k];
    if (_tens.containsKey(w)) {
      final next = k + 1 < words.length ? _units[words[k + 1]] : null;
      if (next != null && next > 0) {
        out.add('${_tens[w]! + next}');
        k++;
      } else {
        out.add('${_tens[w]}');
      }
    } else if (_teens.containsKey(w)) {
      out.add('${_teens[w]}');
    } else if (_units.containsKey(w)) {
      out.add('${_units[w]}');
    } else {
      out.add(w);
    }
  }
  return out;
}

const _accept = ['принял', 'приняла', 'принимаю', 'принять', 'беру', 'взял', 'взяла', 'начинаю', 'работу'];
const _ready = ['готово', 'готов', 'готова', 'готовы', 'сделано', 'сделал', 'сделала', 'забирайте'];
const _served = ['выдано', 'выдал', 'выдала', 'выдать', 'отдал', 'отдала', 'унесли', 'забрали', 'вынесли'];
const _skip = {'номер', 'на', 'по', 'для', 'в', 'все', 'всё', 'весь', 'заказ'};

/// Разобрать фразу. null — действие не распознано.
KitchenVoiceCommand? parseKitchenVoice(String text) {
  final words = numberTokens(_tokens(text));
  KitchenVoiceAction? action;
  final rest = <String>[];
  for (final w in words) {
    KitchenVoiceAction? a;
    if (_served.contains(w)) {
      a = KitchenVoiceAction.served;
    } else if (_ready.contains(w)) {
      a = KitchenVoiceAction.ready;
    } else if (_accept.contains(w)) {
      a = KitchenVoiceAction.accept;
    }
    if (a != null) {
      action ??= a;
      continue;
    }
    if (w == 'в' && rest.isEmpty) continue;
    if (!_skip.contains(w)) rest.add(w);
  }
  if (action == null) return null;
  return KitchenVoiceCommand(action, rest.join(' '));
}

/// Какой из столов [names] назван в [target]. -1 — не найден или подходит
/// к нескольким (тогда ничего не делаем).
int matchTable(String target, List<String> names) {
  final want = _tokens(target);
  if (want.isEmpty) return -1;
  final hits = <int>[];
  final digits = want.where((w) => RegExp(r'^\d+$').hasMatch(w)).toList();
  // «стол» — не обязательное слово: им лишь выбираем среди равных.
  final soft = want.where((w) => w.startsWith('стол')).isNotEmpty;
  final words = want.where((w) => !RegExp(r'^\d+$').hasMatch(w) && !w.startsWith('стол')).toList();
  for (var i = 0; i < names.length; i++) {
    final have = numberTokens(_tokens(names[i]));
    final haveDigits = have.where((w) => RegExp(r'^\d+$').hasMatch(w)).toList();
    // Номер — точное совпадение числа («5» не подходит к «15»).
    if (digits.isNotEmpty && !digits.every(haveDigits.contains)) continue;
    // Слова — по началу слова («вип» = «VIP-зал», «барной» ~ «барная»).
    final ok = words.every((w) {
      final stem = w.length > 4 ? w.substring(0, w.length - 2) : w;
      return have.any((h) => h.startsWith(stem) || stem.startsWith(h) && h.length >= 3);
    });
    if (!ok) continue;
    if (digits.isEmpty && words.isEmpty) continue;
    hits.add(i);
  }
  if (hits.length == 1) return hits.first;
  // «стол 5» при «Стол 5» и «Веранда 5» — тот, где в названии есть «стол»;
  // просто «пять» — тот, где кроме номера нет других слов.
  if (hits.length > 1) {
    final named = hits.where((i) => _tokens(names[i]).any((w) => w.startsWith('стол'))).toList();
    if (soft && named.length == 1) return named.first;
    final bare = hits.where((i) => _tokens(names[i]).every((w) => w.startsWith('стол') || RegExp(r'^\d+$').hasMatch(w))).toList();
    if (bare.length == 1) return bare.first;
  }
  return -1;
}
