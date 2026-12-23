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
String numText(num v) {
  if (!v.isFinite) return '';
  final s = v.toStringAsFixed(2);
  return s.replaceFirst(RegExp(r'\.?0+$'), '').replaceAll('.', ',');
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
