/// Окно времени по дням недели: «пн–пт 08:00–12:00», можно через полночь.
/// Час ночи субботы у окна «пятница 22:00–02:00» — ещё пятница.
bool inTimeWindow(DateTime moment, {required int from, required int to, required List<int> days}) {
  if (from == to) return false;
  final m = moment.hour * 60 + moment.minute;
  final night = to < from && m < to;
  if (!days.contains(night ? (moment.weekday + 5) % 7 + 1 : moment.weekday)) return false;
  return to > from ? m >= from && m < to : m >= from || m < to;
}

const kWeekdays = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

/// «Пн–Пт», «Сб, Вс», «каждый день».
String weekdaysLabel(List<int> days) {
  final d = [...days]..sort();
  if (d.length == 7) return 'каждый день';
  if (d.isEmpty) return 'дни не выбраны';
  if (d.length > 2 && d.last - d.first == d.length - 1) return '${kWeekdays[d.first - 1]}–${kWeekdays[d.last - 1]}';
  return d.map((x) => kWeekdays[x - 1]).join(', ');
}

String hm(int minutes) => '${(minutes ~/ 60 % 24).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';

/// Когда подают раздел меню («Завтраки», «Бизнес-ланч»). Лежит в категории
/// полем `serve` {from, to, days}; нет поля — подают всегда. Те же правила на
/// сервере (saas-gateway/menu-hours.js) и в веб-версии гостя.
class ServeHours {
  final int from;
  final int to;
  final List<int> days;
  const ServeHours({required this.from, required this.to, this.days = const [1, 2, 3, 4, 5, 6, 7]});

  /// null — поля нет или оно испорчено: лучше подавать, чем спрятать меню.
  static ServeHours? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final f = raw['from'], t = raw['to'], d = raw['days'];
    if (f is! num || t is! num || d is! List) return null;
    final days = [for (final x in d) if (x is num && x >= 1 && x <= 7) x.toInt()];
    final from = f.toInt(), to = t.toInt();
    if (days.isEmpty || from == to || from < 0 || to < 0 || from > 1440 || to > 1440) return null;
    return ServeHours(from: from, to: to, days: days);
  }

  Map<String, dynamic> toMap() => {'from': from, 'to': to, 'days': days};

  bool matches(DateTime moment) => inTimeWindow(moment, from: from, to: to, days: days);

  String get window => '${hm(from)}–${hm(to)}';
  String get label => days.length == 7 ? window : '$window, ${weekdaysLabel(days)}';
}
