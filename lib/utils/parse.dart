/// Разбор полей документов Firestore, которые пишет гость.
///
/// Профиль, заказы, вызовы, брони, отзывы и чаевые пишет приложение гостя
/// и веб-версия — её можно подправить прямо в браузере. Число вместо имени
/// или строка вместо списка раньше роняли разбор всего списка на кассе:
/// одна такая запись — и пропадала вся очередь заказов или справочник
/// гостей. Эти функции не бросают исключений.
library;

/// Текст поля; не строка — её текстовое представление, нет поля — [fallback].
String asText(Object? v, [String fallback = '']) => v == null ? fallback : (v is String ? v : v.toString());

/// Текст поля или null, если там не строка.
String? asTextOrNull(Object? v) => v is String ? v : null;

/// Число поля или null, если там не число.
num? asNum(Object? v) => v is num ? v : null;

/// Список поля; не список — пустой.
List<Object?> asList(Object? v) => v is List ? v : const [];

/// Дата из Timestamp, из JSON сервера ({_seconds, _nanoseconds} или
/// {seconds, nanoseconds}), из миллисекунд или ISO-строки. Не дата — null.
DateTime? asDate(Object? v) {
  if (v == null) return null;
  if (v is DateTime) return v;
  if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
  if (v is String) return DateTime.tryParse(v);
  if (v is Map) {
    final s = v['_seconds'] ?? v['seconds'];
    final n = v['_nanoseconds'] ?? v['nanoseconds'] ?? 0;
    if (s is num) return DateTime.fromMillisecondsSinceEpoch((s * 1000).round() + ((n is num ? n : 0) / 1e6).round());
    return null;
  }
  try {
    // Timestamp из cloud_firestore — без импорта пакета в утилиты.
    return (v as dynamic).toDate() as DateTime;
  } catch (_) {
    return null;
  }
}

/// Число из поля ввода: «1 250,5», «350 ₽», «-3». Пробелы и знак рубля
/// убираются, запятая — точка. «NaN», «Infinity», «1e999» и числа больше
/// миллиарда — null: иначе одно такое значение портит остаток склада,
/// сумму смены или цену позиции навсегда.
double? parseNumber(String? s) {
  if (s == null) return null;
  final t = s.replaceAll(RegExp(r'[\s\u00A0\u202F₽]'), '').replaceAll(',', '.');
  if (t.isEmpty || !RegExp(r'^[+-]?(\d+\.?\d*|\.\d+)$').hasMatch(t)) return null;
  final v = double.tryParse(t);
  if (v == null || !v.isFinite || v.abs() > 1e9) return null;
  return v;
}

/// Число для поля правки — без потери копеек: 350 → «350», 99.5 → «99,5».
/// Округление до целого (toStringAsFixed(0)) при сохранении меняло цену.
String numText(num v) => _text(v, 2);

/// Количество — до трёх знаков после запятой: 0,375 л, 1,25 кг, 24.
String qtyText(num v) => _text(v, 3);

/// Количество для поля правки — ровно то, что хранится: «0,0125» кг, а не
/// «0,013», «0,5» шт, а не «1». Округлённое число при сохранении меняло
/// рецепт и остаток.
String exactText(num v) => _text(v, 6);

/// Процент без хвостов: «10», «7,5» — а не «8», когда скидка 7,5 %.
String percentText(num v) => _text(v, 2);

String _text(num v, int digits) {
  if (!v.isFinite) return '';
  final s = v.toStringAsFixed(digits).replaceFirst(RegExp(r'\.?0+$'), '').replaceAll('.', ',');
  return s == '-0' ? '0' : s;
}

/// Число без двоичного хвоста: 0,1 + 0,2 — это 0,3, а не
/// 0,30000000000000004; остаток после трёх списаний по 0,1 из 0,3 — ноль, а не
/// 0,00000000000000005. До девятого знака; целые не трогаем. Тот же расчёт
/// приращений на сервере — tidy в saas-gateway/local-db.js.
num tidyNum(num v) {
  if (v is int || !v.isFinite || v == v.roundToDouble()) return v;
  final k = v.abs() < 1e6 ? 1e9 : 1e6;
  final r = (v * k).roundToDouble() / k;
  return r == 0 ? 0.0 : r;
}

double tidy(num v) => tidyNum(v).toDouble();

/// Сумма до копейки: 99,9 × 3 — это 299,70, а не 299,70000000000005.
/// Сумма строки накладной. [total] — сумма с бумаги: берём её, пока её
/// подтверждают количество и цена. 7 кг за 1000 ₽ — это 142,86 ₽ за кг, и
/// умножением 1000 уже не получить, а сверяются по бумаге. Так же на сервере
/// (supplier-debts.js) и в кабинете (receipts-journal.js).
double lineMoney(double qty, double price, double total) {
  final own = qty * price;
  return total > 0 && (total - own).abs() <= qty.abs() * 0.005 + 0.011 ? toKop(total) : toKop(own + 1e-9);
}

/// Цена закупки до копейки. Ровно полкопейки (56,619 ₽ на 1,8 л = 31,455)
/// двоичные числа округляют то вверх, то вниз — смотря в каком порядке
/// умножали; крошечная добавка ведёт их всегда вверх. Так же на сервере и в
/// кабинете: одна цена у кассы, сервера и кабинета (test/stock_parity_test.dart).
double costKop(num v) => v.isFinite ? (v * (100 + 1e-10)).roundToDouble() / 100 : 0;

double toKop(num v) => v.isFinite ? (v * 100).roundToDouble() / 100 : 0;

/// Счёт со скидкой, до копейки — одно правило у кассы, кабинета, сервера,
/// бота и веб-версии гостя (saas-gateway/guest-pay.js, sessionBill): строки и
/// скидка считаются в целых копейках. Раньше касса держала 308,025 ₽ — на
/// экране, в чеке и в отчёте это могли быть разные суммы.
double billAfterDiscount({required double total, required double promoBase, required double percent}) {
  final off = ((promoBase * 100).round() * percent / 100).round();
  return ((total * 100).round() - off) / 100;
}

/// Цена из поля: пусто — 0. null — не число или отрицательная.
double? parsePrice(String s) {
  if (s.trim().isEmpty) return 0;
  final v = parseNumber(s);
  return v == null || v < 0 ? null : v;
}

/// Скидка из поля, больше 0 и до 100 %. null — вне рамок или не число.
double? parsePercent(String s) {
  final v = parseNumber(s.replaceAll('%', ''));
  return v == null || v <= 0 || v > 100 ? null : v;
}

/// Скидка из базы: старая карта «150 %» не уводит счёт в минус.
double clampPercent(Object? v) => v is num && v.isFinite ? v.clamp(0, 100).toDouble() : 0;
