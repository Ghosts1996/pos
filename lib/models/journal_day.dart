import '../utils/parse.dart';

/// Что меряем: холодильник, склад (ещё и влажность), фритюр.
enum JournalUnitKind {
  cold('Холодильник или морозильник'),
  store('Склад'),
  fryer('Фритюрница');

  final String label;
  const JournalUnitKind(this.label);
  static JournalUnitKind of(Object? v) => values.where((k) => k.name == v).firstOrNull ?? cold;
}

/// Оборудование или помещение, за которым следим каждый день.
class JournalUnit {
  final String id;
  final String name;
  final JournalUnitKind kind;

  /// Норма температуры, °C; null — не задана.
  final double? min, max;
  const JournalUnit({required this.id, required this.name, this.kind = JournalUnitKind.cold, this.min, this.max});

  bool outOfRange(double t) => (min != null && t < min!) || (max != null && t > max!);

  String get norm => min != null && max != null
      ? 'норма от ${signed(min!)} до ${signed(max!)} °C'
      : max != null
          ? 'норма не выше ${signed(max!)} °C'
          : min != null
              ? 'норма не ниже ${signed(min!)} °C'
              : '';

  static String signed(double v) => v > 0 ? '+${numText(v)}' : numText(v).replaceFirst('-', '−');

  factory JournalUnit.fromMap(Map m) => JournalUnit(
        id: '${m['id'] ?? ''}',
        name: '${m['name'] ?? ''}',
        kind: JournalUnitKind.of(m['kind']),
        min: (m['min'] as num?)?.toDouble(),
        max: (m['max'] as num?)?.toDouble(),
      );
  Map<String, dynamic> toMap() =>
      {'id': id, 'name': name, 'kind': kind.name, if (min != null) 'min': min, if (max != null) 'max': max};
}

/// Пункт чек-листа смены.
class JournalTask {
  final String id;
  final String text;
  const JournalTask(this.id, this.text);
  factory JournalTask.fromMap(Map m) => JournalTask('${m['id'] ?? ''}', '${m['text'] ?? ''}');
  Map<String, dynamic> toMap() => {'id': id, 'text': text};
}

/// Настройки журналов (settings/journals). Пока не трогали — образец.
class JournalSetup {
  final List<JournalUnit> units;
  final List<JournalTask> open;
  final List<JournalTask> close;
  const JournalSetup({required this.units, required this.open, required this.close});

  static const starter = JournalSetup(
    units: [
      JournalUnit(id: 'cold1', name: 'Холодильник', min: 2, max: 6),
      JournalUnit(id: 'cold2', name: 'Морозильник', max: -18),
    ],
    open: [
      JournalTask('o1', 'Проверить сроки годности в холодильниках'),
      JournalTask('o2', 'Проверить свет, воду и вытяжку'),
      JournalTask('o3', 'Развести растворы для уборки и подписать их'),
      JournalTask('o4', 'Проверить чековую ленту и терминал'),
      JournalTask('o5', 'Протереть столы и проверить туалет'),
    ],
    close: [
      JournalTask('c1', 'Выключить плиты, гриль и фритюр'),
      JournalTask('c2', 'Убрать продукты в холод и подписать заготовки'),
      JournalTask('c3', 'Вымыть посуду, доски и ножи'),
      JournalTask('c4', 'Сделать влажную уборку кухни'),
      JournalTask('c5', 'Вынести мусор'),
      JournalTask('c6', 'Посчитать кассу и закрыть смену'),
    ],
  );

  factory JournalSetup.fromMap(Map<String, dynamic>? m) {
    if (m == null) return starter;
    List<T> list<T>(Object? raw, T Function(Map) of) => [for (final x in (raw is List ? raw : const [])) if (x is Map) of(x)];
    return JournalSetup(
      units: m['units'] is List ? list(m['units'], JournalUnit.fromMap) : starter.units,
      open: m['open'] is List ? list(m['open'], JournalTask.fromMap) : starter.open,
      close: m['close'] is List ? list(m['close'], JournalTask.fromMap) : starter.close,
    );
  }

  Map<String, dynamic> toMap() => {
        'units': [for (final u in units) u.toMap()],
        'open': [for (final t in open) t.toMap()],
        'close': [for (final t in close) t.toMap()],
      };
}

/// Проба готового блюда.
class JournalDish {
  final String id;
  final String name;
  final DateTime? made, at;
  final bool ok;
  final String note, by;
  const JournalDish({required this.id, required this.name, this.made, this.at, this.ok = true, this.note = '', this.by = ''});
}

/// Один день журналов (tenants/{t}/journalDays/{ГГГГ-ММ-ДД}). Каждая отметка —
/// свой ключ: два планшета не затирают записи друг друга.
class JournalDay {
  final Map<String, dynamic> raw;
  const JournalDay([this.raw = const {}]);

  /// Рабочий день журнала: закрытие в 02:00 — это ещё вчерашняя смена.
  static String keyOf(DateTime now) {
    final d = now.subtract(const Duration(hours: 5));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  Map _map(Object? v) => v is Map ? v : const {};
  Map _mark(String group, String id) => _map(_map(raw[group])[id]);
  static DateTime? _time(Object? v) => v is num ? DateTime.fromMillisecondsSinceEpoch(v.toInt()) : null;

  /// true — допущен, false — отстранён, null — ещё не осматривали. Причину
  /// и диагноз не храним: это сведения о здоровье, журналу они не нужны.
  bool? health(String employeeId) => _mark('health', employeeId)['ok'] as bool?;
  double? temp(String unitId) => (_mark('temps', unitId)['t'] as num?)?.toDouble();
  double? humidity(String unitId) => (_mark('temps', unitId)['h'] as num?)?.toDouble();

  /// Жир во фритюре: ok — годен, changed — заменили.
  String fryer(String unitId) => '${_mark('fryer', unitId)['s'] ?? ''}';
  bool done(String list, String taskId) => _mark(list, taskId)['at'] != null;

  DateTime? timeOf(String group, String id) => _time(_mark(group, id)['at']);
  String whoOf(String group, String id) => '${_mark(group, id)['by'] ?? ''}';

  List<JournalDish> get dishes => [
        for (final e in _map(raw['dishes']).entries)
          if (e.value case final Map m)
            JournalDish(
              id: '${e.key}',
              name: '${m['name'] ?? ''}',
              made: _time(m['made']),
              at: _time(m['at']),
              ok: m['ok'] != false,
              note: '${m['note'] ?? ''}',
              by: '${m['by'] ?? ''}',
            ),
      ]..sort((a, b) => (b.at?.millisecondsSinceEpoch ?? 0).compareTo(a.at?.millisecondsSinceEpoch ?? 0));

  /// (сделано, всего) — без пробы блюд: сколько их будет, заранее не знаем.
  (int, int) progress(JournalSetup s, Iterable<String> onShift) {
    final marks = [
      for (final id in onShift) health(id) != null,
      for (final u in s.units) u.kind == JournalUnitKind.fryer ? fryer(u.id).isNotEmpty : temp(u.id) != null,
      for (final t in s.open) done('open', t.id),
      for (final t in s.close) done('close', t.id),
    ];
    return (marks.where((m) => m).length, marks.length);
  }
}
