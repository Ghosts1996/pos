// Сроки годности партий склада (только SaaS). Срок пишет приход —
// в кассе (карточка продукта → «Приход» → «Годен до») и в кабинете
// (приход по накладной) — полем expiresAt «ГГГГ-ММ-ДД» в строке журнала.
//
// Сколько осталось от партии — по FIFO: расход забирает старые партии
// первыми, значит нынешний остаток позиции — это самые новые приходы.
// От партии осталось: остаток позиции − всё, что пришло после неё,
// но не больше самой партии и не меньше нуля. Тот же учёт, что у сервера
// (saas-gateway/stock-fifo.js), только без чтения всего журнала.

/// «ГГГГ-ММ-ДД» по дате (день по часам устройства).
String ymdOf(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Настоящая дата «ГГГГ-ММ-ДД» из поля журнала или null.
DateTime? parseYmd(Object? v) {
  final s = (v ?? '').toString();
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m[1]!), mo = int.parse(m[2]!), d = int.parse(m[3]!);
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

/// «06.12».
String dayMonth(DateTime d) => '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

/// Часов до конца дня срока (меньше нуля — срок вышел).
int hoursLeft(DateTime expires, DateTime now) =>
    DateTime(expires.year, expires.month, expires.day, 23, 59, 59).difference(now).inHours;

/// «сегодня последний день», «завтра последний день», «срок вышел» или ''.
String expiryNote(DateTime expires, DateTime now) {
  final h = hoursLeft(expires, now);
  if (h < 0) return 'срок вышел';
  final today = DateTime(now.year, now.month, now.day);
  final days = DateTime(expires.year, expires.month, expires.day).difference(today).inDays;
  if (days <= 0) return 'сегодня последний день';
  if (days == 1) return 'завтра последний день';
  return '';
}

/// Строка прихода для расчёта.
class ExpiryMove {
  final String itemId;
  final double delta;
  final DateTime createdAt;
  final DateTime? expires;
  const ExpiryMove({required this.itemId, required this.delta, required this.createdAt, this.expires});
}

/// Партия, у которой скоро кончается срок.
class ExpiringBatch {
  final String itemId;
  final double left;
  final DateTime expires;
  final int hoursLeft;
  const ExpiringBatch(this.itemId, this.left, this.expires, this.hoursLeft);
}

/// Партии с остатком, у которых срок кончается в [hours] часов или вышел.
/// [stock] — остаток позиции по id; [moves] — приходы (delta > 0) позиций,
/// у которых есть партии со сроком.
List<ExpiringBatch> expiringBatches(Map<String, double> stock, List<ExpiryMove> moves,
    {required DateTime now, int hours = 48}) {
  final out = <ExpiringBatch>[];
  final byItem = <String, List<ExpiryMove>>{};
  for (final m in moves) {
    if (m.delta > 0) byItem.putIfAbsent(m.itemId, () => []).add(m);
  }
  for (final e in byItem.entries) {
    final qty = stock[e.key] ?? 0;
    if (qty <= 0) continue;
    final list = e.value..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (var i = 0; i < list.length; i++) {
      final b = list[i];
      final exp = b.expires;
      if (exp == null) continue;
      final h = hoursLeft(exp, now);
      if (h > hours) continue;
      var newer = 0.0;
      for (var j = i + 1; j < list.length; j++) {
        newer += list[j].delta;
      }
      final left = (qty - newer).clamp(0.0, b.delta).toDouble();
      if (left <= 1e-9) continue;
      out.add(ExpiringBatch(e.key, double.parse(left.toStringAsFixed(3)), exp, h));
    }
  }
  out.sort((a, b) => a.expires.compareTo(b.expires));
  return out;
}
