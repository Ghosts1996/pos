import '../services/hid_keys.dart';

/// Что отсканировали.
enum ScanKind {
  /// Штрихкод товара: EAN-13, EAN-8, UPC, ITF-14 — или свой код из цифр.
  barcode,

  /// Код маркировки «Честного знака»: на каждой упаковке свой.
  mark,

  /// Акцизная марка алкоголя.
  alcohol,

  /// Этикетка весов: внутренний код товара и вес.
  weighed,

  /// Короб: внутри [ScanCode.count] одинаковых упаковок.
  box,

  /// Транспортный код короба или паллеты: что внутри, знает только накладная.
  transport,

  /// Ветеринарный документ «Меркурия».
  vet,

  /// QR кассового чека.
  receipt,

  /// Ссылка или что-то другое.
  other,
}

/// Разобранный код с упаковки. Понимает то, что печатают на товарах в
/// России: EAN-13/EAN-8/UPC/ITF-14, DataMatrix «Честного знака» (с
/// разделителем GS и без него — «пистолеты» его часто теряют), пачки
/// табака без идентификаторов, блоки и короба, акцизные марки (68 и 150
/// знаков), этикетки весов, QR ветеринарных документов.
class ScanCode {
  final ScanKind kind;

  /// Код без префиксов сканера и лишних знаков.
  final String raw;

  /// По чему узнаём товар: GTIN (14 цифр), алкокод (19 цифр), код весов
  /// (7 цифр) или свой код как есть. Пусто — по самому коду товар не узнать.
  final String key;

  /// Номер экземпляра: у маркировки свой на каждой упаковке.
  final String serial;

  /// Упаковок внутри (короб).
  final int count;

  /// Вес из кода, кг (0 — нет).
  final double weightKg;

  /// Объём из кода, л (0 — нет).
  final double liters;

  /// «Годен до» из кода.
  final DateTime? expires;

  /// Максимальная розничная цена пачки или блока табака, ₽ (0 — нет).
  final double mrc;

  /// Номер ветеринарного документа (UUID).
  final String uuid;

  /// Тот же код с разделителями GS — для кассы и «Честного знака».
  final String gs1;

  /// Проверочный код (криптохвост).
  final String crypto;

  const ScanCode(
    this.kind, {
    required this.raw,
    this.key = '',
    this.serial = '',
    this.count = 1,
    this.weightKg = 0,
    this.liters = 0,
    this.expires,
    this.mrc = 0,
    this.uuid = '',
    this.gs1 = '',
    this.crypto = '',
  });

  /// Каждый такой код — одна упаковка: второй раз считать нельзя.
  bool get once => kind == ScanKind.mark && serial.isNotEmpty || kind == ScanKind.alcohol;

  /// По чему отличаем уже отсканированную упаковку: у маркировки — товар и
  /// номер (тот же код с камеры и с «пистолета» выглядит по-разному).
  String get onceKey => kind == ScanKind.mark ? '$key|$serial' : raw;

  /// GTIN короба: первая цифра 1–8 («1460…» — короб, «0460…» — штука).
  bool get isBoxGtin => key.length == 14 && key.compareTo('1') >= 0 && key.compareTo('9') < 0;

  /// В упаковке несколько штук, а сколько — в коде не написано: короб или
  /// блок табака (у блока в коде есть цена, у пачки она записана иначе).
  bool get many => count == 1 && (isBoxGtin || kind == ScanKind.mark && mrc > 0 && raw.startsWith('01'));

  /// Тот же код, но товар узнали по накладной ЕГАИС (новая акцизная марка).
  ScanCode withKey(String key) =>
      ScanCode(kind, raw: raw, key: key, serial: serial, count: count, weightKg: weightKg, liters: liters, expires: expires, mrc: mrc, uuid: uuid, gs1: gs1, crypto: crypto);

  /// Для человека: что это за код.
  String get label => switch (kind) {
        ScanKind.barcode => 'Штрихкод',
        ScanKind.mark => 'Маркировка «Честный знак»',
        ScanKind.alcohol => 'Акцизная марка',
        ScanKind.weighed => 'Этикетка весов',
        ScanKind.box => 'Короб',
        ScanKind.transport => 'Транспортная этикетка',
        ScanKind.vet => 'Ветеринарный документ',
        ScanKind.receipt => 'Кассовый чек',
        ScanKind.other => 'Код',
      };

  static const _gs = '\u001D';

  static ScanCode parse(String input) {
    final s = clean(input);
    if (s.isEmpty) return const ScanCode(ScanKind.other, raw: '');
    final vet = _uuid.firstMatch(s);
    if (vet != null && (vet.group(0)!.length == s.length || RegExp('vetrf|uuid=', caseSensitive: false).hasMatch(s))) {
      return ScanCode(ScanKind.vet, raw: s, uuid: vet.group(0)!.toLowerCase());
    }
    if (RegExp(r'^t=\d{8}T\d{4,6}&s=').hasMatch(s)) return ScanCode(ScanKind.receipt, raw: s);
    if (s.contains('://')) return ScanCode(ScanKind.other, raw: s);
    if (RegExp(r'^\d+$').hasMatch(s)) return _digits(s);
    final upper = s.toUpperCase();
    if ((s.length == 68 || s.length == 150) && RegExp(r'^[0-9A-Z]+$').hasMatch(upper)) {
      return ScanCode(ScanKind.alcohol, raw: upper, key: alcCodeOf(upper));
    }
    return _element(s) ?? _tobaccoPack(s) ?? ScanCode(ScanKind.other, raw: s);
  }

  /// Без префикса сканера («]d2»), переводов строк и с настоящим GS вместо
  /// его «видимых» замен; кириллица от русской раскладки — обратно латиницей.
  static String clean(String input) {
    var s = latinFromRuLayout(input).replaceAll(RegExp(r'[\r\n\t]'), '').trim();
    s = s.replaceAll(RegExp(r'<GS>|\{GS\}|\[GS\]|\\x1d|\\u001d|\u241D|<FNC1>', caseSensitive: false), _gs);
    s = s.replaceFirst(RegExp(r'^\][A-Za-z]\d'), '');
    while (s.startsWith(_gs)) {
      s = s.substring(1);
    }
    // «(01)04600…(21)…(93)…» — так код печатают под картинкой.
    if (RegExp(r'^\((00|01|02)\)').hasMatch(s)) {
      s = s.replaceFirst('(', '').replaceFirst(')', '');
      s = s.replaceAllMapped(RegExp(r'\((\d{2,4})\)'), (m) => _fixed.containsKey(m[1]) ? m[1]! : '$_gs${m[1]}');
    }
    return s;
  }

  // ------------------------------------------------------------ штрихкоды

  static ScanCode _digits(String s) {
    // Этикетка весов: 2 + 6 цифр товара + 5 цифр граммов + контрольная.
    if (s.length == 13 && s[0] == '2' && checkDigitOk(s)) {
      final grams = int.parse(s.substring(7, 12));
      return ScanCode(ScanKind.weighed, raw: s, key: s.substring(0, 7), weightKg: grams / 1000);
    }
    if (const {8, 12, 13, 14}.contains(s.length) && checkDigitOk(s)) {
      return ScanCode(ScanKind.barcode, raw: s, key: s.padLeft(14, '0'));
    }
    if (s.length == 18 && checkDigitOk(s) || s.length == 20 && s.startsWith('00') && checkDigitOk(s.substring(2))) {
      return ScanCode(ScanKind.transport, raw: s);
    }
    final gs1 = s.length >= 16 ? _element(s) : null;
    if (gs1 != null) return gs1;
    if (s.length == 19) return ScanCode(ScanKind.alcohol, raw: s, key: s);
    // Свой код заведения или поставщика — запоминаем как есть.
    return ScanCode(ScanKind.barcode, raw: s, key: s.length >= 4 && s.length <= 24 ? keyOf(s) : '');
  }

  /// Один вид кода: штрихкод из 8–14 цифр — GTIN-14 с нулями впереди (на
  /// упаковке 13 цифр, в маркировке те же с нулём), остальное — как есть.
  static String keyOf(String code) {
    final s = code.trim();
    return RegExp(r'^\d{8,14}$').hasMatch(s) ? s.padLeft(14, '0') : s;
  }

  /// Контрольная цифра GS1 (EAN, UPC, ITF-14, SSCC).
  static bool checkDigitOk(String s) {
    var sum = 0;
    for (var i = s.length - 2, w = 3; i >= 0; i--, w = 4 - w) {
      sum += (s.codeUnitAt(i) - 48) * w;
    }
    return (10 - sum % 10) % 10 == s.codeUnitAt(s.length - 1) - 48;
  }

  // -------------------------------------------------- коды с идентификаторами

  /// Идентификаторы с постоянной длиной — после них GS не нужен.
  static const _fixed = {
    '00': 18, '01': 14, '02': 14, '03': 14, '11': 6, '12': 6, '13': 6, '15': 6, '16': 6, '17': 6, '20': 2, //
  };

  /// Остальные — до GS или до конца; здесь самая большая длина.
  static const _variable = {
    '10': 20, '21': 20, '22': 20, '30': 8, '37': 8, '91': 90, '92': 90, '93': 90, '94': 90, '95': 90, '96': 90, '97': 90, //
    '98': 90, '99': 90, '240': 30, '241': 30, '250': 30, '251': 30, '400': 30, '7003': 10, '8005': 6, '8008': 12,
  };

  /// Идентификатор в начале строки: сам и длина значения (0 — до GS).
  static (String, int)? _ai(String s) {
    if (s.length < 2) return null;
    final two = s.substring(0, 2);
    if (_fixed.containsKey(two)) return (two, _fixed[two]!);
    // 310x–369x: вес, размеры, объём — четыре знака и шесть цифр.
    if (s.length >= 4 && RegExp(r'^3[1-6]').hasMatch(two)) return (s.substring(0, 4), 6);
    for (final n in const [4, 3, 2]) {
      if (s.length >= n && _variable.containsKey(s.substring(0, n))) return (s.substring(0, n), 0);
    }
    return null;
  }

  /// Код из идентификаторов GS1: «01…21…» — упаковка, «02…37…» — короб,
  /// «00…» — транспортная этикетка. null — это не он.
  static ScanCode? _element(String s) {
    if (RegExp(r'^00\d{18}').hasMatch(s) && checkDigitOk(s.substring(2, 20))) return ScanCode(ScanKind.transport, raw: s);
    if (!RegExp(r'^0[12]\d{14}').hasMatch(s)) return null;
    // «01 + GTIN + 21…» узнаём по строению, остальное — ещё и по контрольной цифре.
    if (!s.startsWith('21', 16) && !checkDigitOk(s.substring(2, 16))) return null;
    final ais = s.contains(_gs) ? _strict(s) : _loose(s);
    if (ais == null) return null;
    final serial = ais['21'] ?? '';
    final inside = int.tryParse(ais['37'] ?? '') ?? 1;
    // Пересобранный код — только если в нём всё, что было: с незнакомым
    // полем или с настоящими GS отдаём кассе ровно то, что прочитали.
    final joined = _join(ais);
    return ScanCode(
      ais.containsKey('02')
          ? ScanKind.box
          : serial.isNotEmpty
              ? ScanKind.mark
              : ScanKind.barcode,
      raw: s,
      key: ais['01'] ?? ais['02']!,
      serial: serial,
      count: inside < 1 ? 1 : inside,
      weightKg: _measure(ais, '310'),
      liters: _measure(ais, '335') + _measure(ais, '315'),
      expires: _date(ais['17']) ?? _date(ais['7003']) ?? _date(ais['15']),
      mrc: (int.tryParse(ais['8005'] ?? '') ?? 0) / 100,
      gs1: !s.contains(_gs) && joined.replaceAll(_gs, '') == s ? joined : s,
      crypto: ais['93'] ?? ais['92'] ?? '',
    );
  }

  /// Разбор с разделителями: идентификатор → значение, порядок сохраняется.
  static Map<String, String>? _strict(String s) {
    final out = <String, String>{};
    var rest = s;
    while (rest.isNotEmpty) {
      if (rest.startsWith(_gs)) {
        rest = rest.substring(1);
        continue;
      }
      final ai = _ai(rest);
      // Незнакомое поле в конце товар узнать не мешает.
      if (ai == null) return out.isEmpty ? null : out;
      final body = rest.substring(ai.$1.length);
      var end = ai.$2;
      if (end == 0) {
        final gs = body.indexOf(_gs);
        end = gs < 0 ? body.length : gs;
      }
      if (body.length < end) return out.isEmpty ? null : out;
      out.putIfAbsent(ai.$1, () => body.substring(0, end));
      rest = body.substring(end);
    }
    return out;
  }

  // Что бывает после номера экземпляра: криптохвост, цена блока, вес, объём,
  // срок годности. По нему и находим, где номер кончается, если GS потерян.
  static final _tail = RegExp(
      r'^(?:93.{4}|91.{4}92(?:.{88}|.{44})|8005\d{6}|31[0-6]\d\d{6}|335\d\d{6}|1[1357]\d{6}|7003\d{10}|240.{4})+$');

  /// Разбор без разделителей: длину номера подбираем так, чтобы остаток
  /// сложился в известные поля. Чаще всего номер — 13 знаков (вода,
  /// напитки, пиво в таре), 6 (молочное, консервы) или 7 (табак).
  static Map<String, String> _loose(String s) {
    final head = s.substring(0, 2), gtin = s.substring(2, 16);
    final rest = s.substring(16);
    if (!rest.startsWith('21')) return {head: gtin, ...?_strict(rest)};
    final body = rest.substring(2);
    for (final n in const [13, 6, 7, 5, 8, 9, 10, 11, 12, 14, 15, 16, 17, 18, 19, 20, 4, 3]) {
      if (body.length <= n || !_tail.hasMatch(body.substring(n))) continue;
      return {head: gtin, '21': body.substring(0, n), ..._tailFields(body.substring(n))};
    }
    // Код без криптохвоста (из накладной) или нестандартный.
    final cut = body.length > 20 ? body.indexOf('93', 3) : -1;
    if (cut > 0 && cut <= 20) return {head: gtin, '21': body.substring(0, cut), '93': body.substring(cut + 2)};
    return {head: gtin, '21': body.length > 20 ? body.substring(0, 20) : body};
  }

  static Map<String, String> _tailFields(String s) {
    final out = <String, String>{};
    var rest = s;
    while (rest.isNotEmpty) {
      final ai = _ai(rest);
      if (ai == null) break;
      final body = rest.substring(ai.$1.length);
      final n = switch (ai.$1) {
        '91' || '93' || '240' => 4,
        '92' => body.length >= 88 ? 88 : 44,
        '8005' => 6,
        '7003' => 10,
        _ => ai.$2 == 0 ? body.length : ai.$2,
      };
      if (body.length < n) break;
      out[ai.$1] = body.substring(0, n);
      rest = body.substring(n);
    }
    return out;
  }

  /// Код с GS после каждого поля переменной длины, если за ним есть ещё.
  static String _join(Map<String, String> ais) {
    final b = StringBuffer();
    var open = false;
    for (final e in ais.entries) {
      if (open) b.write(_gs);
      b.write(e.key + e.value);
      open = !_fixed.containsKey(e.key) && !RegExp(r'^3[1-6]\d\d$').hasMatch(e.key);
    }
    return b.toString();
  }

  static double _measure(Map<String, String> ais, String prefix) {
    for (final e in ais.entries) {
      if (e.key.length != 4 || !e.key.startsWith(prefix)) continue;
      var div = 1;
      for (var i = int.tryParse(e.key[3]) ?? 0; i > 0; i--) {
        div *= 10;
      }
      return (int.tryParse(e.value) ?? 0) / div;
    }
    return 0;
  }

  /// «ГГММДД» (и «ГГММДДччмм»): день 00 — последний день месяца.
  static DateTime? _date(String? v) {
    if (v == null || v.length < 6) return null;
    final y = int.tryParse(v.substring(0, 2)), m = int.tryParse(v.substring(2, 4)), d = int.tryParse(v.substring(4, 6));
    if (y == null || m == null || d == null || m < 1 || m > 12 || d > 31) return null;
    return d == 0 ? DateTime(2000 + y, m + 1, 0) : DateTime(2000 + y, m, d);
  }

  // ------------------------------------------------------------ табак, алкоголь

  /// Цена на пачке табака записана четырьмя знаками, у каждого значение от
  /// 0 до 79: заглавные буквы, строчные, цифры, знаки. −1 — не такой знак.
  static int _digit80(int c) {
    if (c >= 65 && c <= 90) return c - 65;
    if (c >= 97 && c <= 122) return c - 97 + 26;
    if (c >= 48 && c <= 57) return c - 48 + 52;
    final i = '!"%&\'*+-./_,:;=<>?'.indexOf(String.fromCharCode(c));
    return i < 0 ? -1 : 62 + i;
  }

  /// Пачка табака и никотина: GTIN, номер из 7 знаков, цена и проверочный
  /// код — без идентификаторов (29 знаков; в накладных — 25 или 21).
  static ScanCode? _tobaccoPack(String s) {
    if (!const {21, 25, 29}.contains(s.length) || !RegExp(r'^\d{14}').hasMatch(s) || !checkDigitOk(s.substring(0, 14))) return null;
    if (s.substring(14).codeUnits.any((c) => _digit80(c) < 0)) return null;
    final price = s.length < 25 ? 0 : s.substring(21, 25).codeUnits.fold<int>(0, (v, c) => v * 80 + _digit80(c));
    return ScanCode(ScanKind.mark,
        raw: s, key: s.substring(0, 14), serial: s.substring(14, 21), mrc: price / 100, gs1: s, crypto: s.length == 29 ? s.substring(25) : '');
  }

  /// Алкокод из старой акцизной марки (68 знаков): знаки с 4-го по 19-й —
  /// число в системе из 36 знаков. В новых марках (150) его нет — пусто.
  static String alcCodeOf(String mark) {
    if (mark.length != 68) return '';
    final text = BigInt.tryParse(mark.substring(3, 19), radix: 36)?.toString() ?? '';
    return text.isEmpty || text == '0' || text.length > 19 ? '' : text.padLeft(19, '0');
  }

  static final _uuid = RegExp('[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', caseSensitive: false);
}
