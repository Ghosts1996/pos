import 'scan_code.dart';

/// Код с бумаги, а не с товара: платёжный QR счёта (ГОСТ Р 56042), QR
/// кассового чека, штрихкод с номером накладной. Из него берём то, что иначе
/// вписывают руками: поставщика, ИНН, номер, дату и сумму.
class InvoiceCode {
  final String supplier, inn, number, date;

  /// Сумма документа, ₽; 0 — в коде её нет.
  final double sum;

  /// Постоянный признак поставщика: «inn:…» или «fn:…» (касса магазина). По
  /// нему в следующий раз подставится имя, под которым поставщика уже ведут.
  final String memo;
  const InvoiceCode({this.supplier = '', this.inn = '', this.number = '', this.date = '', this.sum = 0, this.memo = ''});

  bool get isEmpty => supplier.isEmpty && inn.isEmpty && number.isEmpty && date.isEmpty && sum <= 0;

  static final _no = RegExp(r'(?:№|\bN[oо]?\.?|номер)\s*([0-9A-Za-zА-Яа-яЁё][0-9A-Za-zА-Яа-яЁё/_\-]*)', caseSensitive: false);
  static final _day = RegExp(r'(\d{1,2})\.(\d{1,2})\.(\d{4}|\d{2})(?!\d)');

  static String _dateIn(String s) {
    final m = _day.firstMatch(s);
    if (m == null) return '';
    final d = int.parse(m[1]!), mo = int.parse(m[2]!), y = int.parse(m[3]!.length == 2 ? '20${m[3]}' : m[3]!);
    if (d < 1 || d > 31 || mo < 1 || mo > 12) return '';
    return '${'$d'.padLeft(2, '0')}.${'$mo'.padLeft(2, '0')}.$y';
  }

  /// null — это код товара или из него ничего не взять.
  static InvoiceCode? parse(String input) {
    final s = input.trim();
    if (RegExp(r'^ST0001\d.').hasMatch(s)) return _payment(s);
    if (RegExp(r'^t=\d{8}T\d{4,6}&s=').hasMatch(s)) return _receipt(s);
    if (s.contains('://')) return null;
    final code = ScanCode.parse(s);
    // «ТТН-0123456789» ЕГАИС — тоже номер накладной.
    if (code.kind != ScanKind.other && !(code.kind == ScanKind.barcode && !ScanCode.checkDigitOk(code.raw))) return null;
    // Длинный ряд цифр — номер записи в программе поставщика, а не накладной.
    if (!RegExp(r'^[0-9A-Za-zА-Яа-яЁё][0-9A-Za-zА-Яа-яЁё/_\- ]{0,19}$').hasMatch(s) || !s.contains(RegExp(r'\d'))) return null;
    return InvoiceCode(number: s);
  }

  static InvoiceCode? _payment(String s) {
    final f = <String, String>{};
    for (final part in s.substring(8).split(s[7])) {
      final i = part.indexOf('=');
      if (i > 0) f[part.substring(0, i).toLowerCase()] = part.substring(i + 1).trim();
    }
    final what = f['purpose'] ?? '', inn = (f['payeeinn'] ?? '').replaceAll(RegExp(r'\D'), '');
    var name = f['name'] ?? '';
    // Проводной сканер печатает только латиницу: вместо русских букв — каша.
    if (!RegExp('[А-Яа-яЁёA-Za-z]{2}').hasMatch(name) || name.contains('\uFFFD') || name.contains('?')) name = '';
    final ok = inn.length == 10 || inn.length == 12;
    final r = InvoiceCode(
      supplier: name.length > 120 ? name.substring(0, 120) : name,
      inn: ok ? inn : '',
      number: _no.firstMatch(what)?[1] ?? '',
      date: _dateIn(what),
      sum: (int.tryParse(f['sum'] ?? '') ?? 0) / 100,
      memo: ok ? 'inn:$inn' : '',
    );
    return r.isEmpty ? null : r;
  }

  static InvoiceCode? _receipt(String s) {
    final f = Uri.splitQueryString(s), t = f['t'] ?? '';
    if (t.length < 8) return null;
    return InvoiceCode(
      number: f['i'] ?? '',
      date: '${t.substring(6, 8)}.${t.substring(4, 6)}.${t.substring(0, 4)}',
      sum: double.tryParse(f['s'] ?? '') ?? 0,
      memo: (f['fn'] ?? '').isEmpty ? '' : 'fn:${f['fn']}',
    );
  }
}
