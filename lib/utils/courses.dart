import '../models/session_model.dart';

/// Курсы подачи (SaaS): что ждёт команды официанта и в каком порядке.
///
/// Отложенная строка без номера курса («подать позже» из прежних версий) —
/// как курс 2. Строка без курса и не отложенная — курс 1 (сразу).
int courseOf(OrderItem i) => i.course >= 2 ? i.course : (i.hold ? 2 : 1);

/// Самый ранний курс, который ещё ждёт команды; null — ждущих нет.
int? nextHeldCourse(Iterable<OrderItem> items) {
  int? best;
  for (final i in items) {
    if (!i.hold || i.qty <= 0) continue;
    final c = courseOf(i);
    if (best == null || c < best) best = c;
  }
  return best;
}

/// Отложенные строки по курсам: курс → строки (по порядку курсов).
Map<int, List<OrderItem>> heldByCourse(Iterable<OrderItem> items, {String? kind}) {
  final out = <int, List<OrderItem>>{};
  for (final i in items) {
    if (!i.hold || i.qty <= 0) continue;
    if (kind != null && i.effectiveKind != kind) continue;
    out.putIfAbsent(courseOf(i), () => []).add(i);
  }
  return Map.fromEntries(out.entries.toList()..sort((a, b) => a.key.compareTo(b.key)));
}

/// Подпись очереди подачи: «2-я подача». Слово «курс» официантам непонятно.
String courseLabel(int c) => c <= 1 ? 'Сразу' : '$c-я подача';

/// Следующая очередь по нажатию на метку ждущей строки: 2 → 3 → 4 → сразу.
int nextCourseTap(int current) => current >= 4 ? 0 : (current < 2 ? 2 : current + 1);
