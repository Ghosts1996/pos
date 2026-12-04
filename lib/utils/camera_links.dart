/// Камеры заведения (SaaS): ссылка на запись момента события по шаблону.
///
/// Шаблон хранит сервер (saas-gateway/antifraud.js, документ meta/cameras):
/// метки `{start:формат}` и `{end:формат}`; запись — с минуты до события и
/// две минуты после. Форматы те же, что на сервере (время — местное, как
/// часы кассы и регистратора в заведении): hik 20261204T202900Z, dahua
/// 2026_12_04_20_29_00, compact 20261204T202900, iso 2026-12-04T20:29:00,
/// unix (секунды UTC), ru 04.12.2026 20:29:00 (в адресе — закодировано),
/// date 2026-12-04, time 20:29:00. Пустой шаблон — «только время».
library;

class VenueCamera {
  final String name;
  final String pattern;
  const VenueCamera(this.name, this.pattern);

  bool get hasLink => pattern.isNotEmpty;

  static List<VenueCamera> fromDoc(Map<String, dynamic>? data) {
    final raw = data?['cameras'];
    if (raw is! List) return const [];
    return [
      for (final c in raw)
        if (c is Map && (c['name'] ?? '').toString().isNotEmpty)
          VenueCamera(c['name'].toString(), (c['pattern'] ?? '').toString()),
    ];
  }
}

String _two(int v) => v.toString().padLeft(2, '0');

/// Время в формате метки шаблона.
String cameraTime(DateTime t, String fmt) {
  final l = t.toLocal();
  final y = l.year.toString().padLeft(4, '0');
  final m = _two(l.month), d = _two(l.day), h = _two(l.hour), mi = _two(l.minute), s = _two(l.second);
  switch (fmt) {
    case 'unix':
      return (t.toUtc().millisecondsSinceEpoch ~/ 1000).toString();
    case 'dahua':
      return '${y}_${m}_${d}_${h}_${mi}_$s';
    case 'hik':
      return '$y$m${d}T$h$mi${s}Z';
    case 'iso':
      return '$y-$m-${d}T$h:$mi:$s';
    case 'ru':
      return Uri.encodeComponent('$d.$m.$y $h:$mi:$s');
    case 'date':
      return '$y-$m-$d';
    case 'time':
      return '$h:$mi:$s';
    default:
      return '$y$m${d}T$h$mi$s';
  }
}

const _formats = {'hik', 'dahua', 'compact', 'iso', 'unix', 'ru', 'date', 'time'};

/// Ссылка на запись события в [at]. Пусто — у камеры только время.
String cameraRecordUrl(String pattern, DateTime at) {
  if (pattern.isEmpty) return '';
  return pattern.replaceAllMapped(RegExp(r'\{(start|end)(?::([a-z]+))?\}'), (m) {
    final t = m[1] == 'start' ? at.subtract(const Duration(minutes: 1)) : at.add(const Duration(minutes: 2));
    final fmt = m[2] ?? 'compact';
    return cameraTime(t, _formats.contains(fmt) ? fmt : 'compact');
  });
}
