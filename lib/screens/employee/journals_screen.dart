import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../models/journal_day.dart';
import '../../models/menu_models.dart';
import '../../models/staff_shift_model.dart';
import '../../services/firestore_service.dart';
import '../../services/journal_service.dart';
import '../../services/people_directory.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/parse.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/list_search_field.dart';
import 'journals_setup_screen.dart';

/// «Журналы и чек-листы» (SaaS): отметки смены в одно нажатие. Бланки за
/// месяц для проверки собирает кабинет — «Команда» → «Журналы».
class JournalsScreen extends StatefulWidget {
  final Employee employee;
  const JournalsScreen({super.key, required this.employee});

  @override
  State<JournalsScreen> createState() => _JournalsScreenState();
}

class _JournalsScreenState extends State<JournalsScreen> {
  final _j = JournalService.instance;
  final _fs = FirestoreService();
  final _subs = <StreamSubscription<Object?>>[];
  late String _key = JournalDay.keyOf(JournalService.now());
  Timer? _clock;

  JournalSetup? _setup;
  JournalDay? _day;
  StreamSubscription<JournalDay>? _daySub;
  List<Employee> _staff = const [];
  List<StaffShiftModel> _onShift = const [];
  bool _everyone = false;
  Object? _error;

  String get _me => widget.employee.id;

  @override
  void initState() {
    super.initState();
    void fail(Object e) {
      if (mounted && _setup == null) setState(() => _error = e);
    }

    _subs
      ..add(_j.setup().listen((s) => setState(() => _setup = s), onError: fail))
      ..add(_fs.employeesStream().listen((l) => setState(() => _staff = l), onError: (_) {}))
      ..add(_fs.openStaffShiftsStream().listen((l) => setState(() => _onShift = l), onError: (_) {}));
    _listenDay();
    // Экран висит на планшете сутками: наступил новый день — новый лист.
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      final k = JournalDay.keyOf(JournalService.now());
      if (k != _key) {
        setState(() {
          _key = k;
          _day = null;
        });
        _listenDay();
      }
    });
  }

  void _listenDay() {
    _daySub?.cancel();
    _daySub = _j.day(_key).listen((d) => setState(() => _day = d), onError: (Object e) {
      if (mounted && _day == null) setState(() => _error = e);
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _daySub?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }

  /// Отметка видна сразу; сервер ответит потом. Отказал — скажем.
  void _save(Future<void> f) => unawaited(f.catchError((Object e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не сохранилось: ${humanError(e, lower: true)}')));
        }
      }));

  /// Кого осматриваем: кто на смене или уже отмечен; «Показать всех» — весь список.
  List<Employee> get _people {
    final here = {for (final s in _onShift) s.employeeId};
    final list = [
      for (final e in _staff)
        if (_everyone || here.contains(e.id) || _day?.health(e.id) != null) e,
    ];
    return list..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  String _at(String group, String id) {
    final t = _day!.timeOf(group, id);
    if (t == null) return '';
    String two(int v) => v.toString().padLeft(2, '0');
    final who = Pd.staffName(_day!.whoOf(group, id), '');
    return ['${two(t.hour)}:${two(t.minute)}', if (who.isNotEmpty) who].join(' · ');
  }

  Future<void> _measure(JournalUnit u) async {
    final store = u.kind == JournalUnitKind.store;
    final r = await showDialog<(double, double?)>(
        context: context,
        builder: (_) => _MeasureDialog(unit: u, temp: _day!.temp(u.id), humidity: _day!.humidity(u.id), withHumidity: store));
    if (r == null || !mounted) return;
    _save(_j.temp(_key, u, r.$1, humidity: r.$2, by: _me));
    if (u.outOfRange(r.$1)) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          duration: const Duration(seconds: 8),
          content: Text('${u.name}: ${JournalUnit.signed(r.$1)} °C, ${u.norm}. Проверьте продукты и вызовите мастера.')));
    }
  }

  Future<void> _addDish() async {
    final r = await showModalBottomSheet<(String, DateTime, bool, String)>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _DishSheet(menu: _fs.menuItemsStream()),
    );
    if (r == null || !mounted) return;
    _save(_j.dish(_key, r.$1, made: r.$2, ok: r.$3, note: r.$4, by: _me));
  }

  Future<void> _removeDish(JournalDish d) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Убрать запись?'),
        content: Text(d.name),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Убрать')),
        ],
      ),
    );
    if (ok == true) _save(_j.removeDish(_key, d.id));
  }

  @override
  Widget build(BuildContext context) {
    final ready = _setup != null && _day != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Журналы и чек-листы'),
        actions: [
          if (ready && widget.employee.role == 'admin')
            IconButton(
              key: const Key('journal-setup'),
              tooltip: 'Настроить',
              icon: const Icon(Icons.tune_rounded),
              onPressed: () => Navigator.of(context)
                  .push(MaterialPageRoute(builder: (_) => JournalsSetupScreen(setup: _setup!, save: _j.saveSetup))),
            ),
        ],
      ),
      body: _error != null && !ready
          ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(humanError(_error), textAlign: TextAlign.center)))
          : !ready
              ? const Center(child: CircularProgressIndicator())
              : CenteredBody(maxWidth: 760, child: _body(_setup!, _day!)),
    );
  }

  Widget _body(JournalSetup s, JournalDay d) {
    final people = _people;
    final temps = [for (final u in s.units) if (u.kind != JournalUnitKind.fryer) u];
    final fryers = [for (final u in s.units) if (u.kind == JournalUnitKind.fryer) u];
    final line = Divider(height: 1, color: AppColors.border);
    List<Widget> split(Iterable<Widget> rows) => [for (final (k, w) in rows.indexed) ...[if (k > 0) line, w]];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        _summary(s, d),
        const SizedBox(height: 20),
        if (s.open.isNotEmpty)
          EditorSection(title: 'Открытие смены', padding: EdgeInsets.zero, children: split([for (final t in s.open) _task('open', t)])),
        EditorSection(
          title: 'Осмотр сотрудников',
          padding: EdgeInsets.zero,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              child: Text(
                'Допущен — нет признаков инфекции у сотрудника и его семьи, на руках и открытых участках тела нет гнойничков и порезов.',
                style: TextStyle(fontSize: 13, height: 1.4, color: AppColors.textMuted),
              ),
            ),
            if (people.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text('На смене пока никого.', style: TextStyle(color: AppColors.textMuted)),
              ),
            for (final e in people) ...[line, _person(e)],
            if (_staff.length > people.length || _everyone) ...[
              line,
              TextButton(
                key: const Key('journal-everyone'),
                style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: () => setState(() => _everyone = !_everyone),
                child: Text(_everyone ? 'Только кто на смене' : 'Показать всех сотрудников'),
              ),
            ],
          ],
        ),
        if (temps.isNotEmpty)
          EditorSection(title: 'Температура', padding: EdgeInsets.zero, children: split([for (final u in temps) _unit(u)])),
        if (fryers.isNotEmpty)
          EditorSection(title: 'Жир во фритюре', padding: EdgeInsets.zero, children: split([for (final u in fryers) _fryer(u)])),
        EditorSection(
          title: 'Проба готовых блюд',
          padding: EdgeInsets.zero,
          children: [
            for (final x in d.dishes) ...[_dish(x), line],
            TextButton.icon(
              key: const Key('journal-dish'),
              style: TextButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: _addDish,
              icon: const Icon(Icons.add_rounded),
              label: const Text('Записать пробу'),
            ),
          ],
        ),
        if (s.close.isNotEmpty)
          EditorSection(title: 'Закрытие смены', padding: EdgeInsets.zero, children: split([for (final t in s.close) _task('close', t)])),
      ],
    );
  }

  Widget _summary(JournalSetup s, JournalDay d) {
    const months = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];
    final date = DateTime.parse(_key);
    final (done, all) = d.progress(s, {for (final x in _onShift) x.employeeId});
    final full = all > 0 && done == all;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('${date.day} ${months[date.month - 1]}', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
      const SizedBox(height: 2),
      Text(full ? 'Всё отмечено' : 'Отмечено $done из $all',
          key: const Key('journal-progress'),
          style: TextStyle(fontSize: 14.5, color: full ? AppColors.success : AppColors.textMuted, fontFeatures: AppFonts.tabular)),
      const SizedBox(height: 10),
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: all == 0 ? 0 : done / all,
          minHeight: 6,
          backgroundColor: AppColors.border,
          color: full ? AppColors.success : AppColors.accent,
        ),
      ),
    ]);
  }

  Widget _task(String list, JournalTask t) {
    final done = _day!.done(list, t.id), at = _at(list, t.id);
    return InkWell(
      key: Key('task-$list-${t.id}'),
      onTap: () => _save(_j.task(_key, list, t.id, !done, by: _me)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 16, 4),
        child: Row(children: [
          IgnorePointer(child: Checkbox(value: done, onChanged: (_) {})),
          Expanded(
            child: Padding(
              // Место под «17:15 · Алина» держим заранее: строка росла после
              // отметки, список съезжал, и следующий быстрый тап снимал её.
              padding: EdgeInsets.symmetric(vertical: 8 + (at.isEmpty ? MediaQuery.textScalerOf(context).scale(12.5) * .7 : 0)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(t.text, style: TextStyle(fontSize: 15.5, height: 1.3, color: done ? AppColors.textMuted : null)),
                if (at.isNotEmpty) Text(at, style: _small),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  TextStyle get _small => TextStyle(fontSize: 12.5, height: 1.4, color: AppColors.textMuted, fontFeatures: AppFonts.tabular);

  /// Две кнопки-ответа; нажали выбранную ещё раз — отметку сняли.
  Widget _pair<T>(T? value, (T, String, Color) a, (T, String, Color) b, void Function(T?) onTap, String id) => Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final (v, label, tone) in [a, b])
            ChoiceChip(
              key: Key('$id-$v'),
              showCheckmark: false,
              label: Text(label),
              selected: value == v,
              selectedColor: AppColors.wash(tone, .18),
              side: BorderSide(color: value == v ? tone : AppColors.border),
              labelStyle: TextStyle(color: value == v ? tone : null, fontWeight: value == v ? FontWeight.w700 : null),
              materialTapTargetSize: MaterialTapTargetSize.padded,
              onSelected: (_) => onTap(value == v ? null : v),
            ),
        ],
      );

  Widget _person(Employee e) => _answer(
        title: e.name,
        at: _at('health', e.id),
        child: _pair<bool>(_day!.health(e.id), (true, 'Допущен', AppColors.success), (false, 'Отстранён', AppColors.danger),
            (v) => _save(_j.health(_key, e.id, v, by: _me)), 'health-${e.id}'),
      );

  Widget _fryer(JournalUnit u) {
    final s = _day!.fryer(u.id);
    return _answer(
      title: u.name,
      at: _at('fryer', u.id),
      child: _pair<String>(s.isEmpty ? null : s, ('ok', 'Жир годен', AppColors.success), ('changed', 'Заменили', AppColors.accent),
          (v) => _save(_j.fryer(_key, u, v, by: _me)), 'fryer-${u.id}'),
    );
  }

  Widget _answer({required String title, required String at, required Widget child}) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          runSpacing: 6,
          children: [
            Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
              if (at.isNotEmpty) Text(at, style: _small),
            ]),
            child,
          ],
        ),
      );

  Widget _unit(JournalUnit u) {
    final t = _day!.temp(u.id), h = _day!.humidity(u.id), bad = t != null && u.outOfRange(t);
    return InkWell(
      key: Key('unit-${u.id}'),
      onTap: () => _measure(u),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(u.name, style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text([if (u.norm.isNotEmpty) u.norm, _at('temps', u.id)].where((x) => x.isNotEmpty).join(' · '),
                  style: _small.copyWith(color: bad ? AppColors.danger : null)),
            ]),
          ),
          const SizedBox(width: 12),
          t == null
              ? Text('Вписать', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.accent))
              : Text('${JournalUnit.signed(t)} °C${h == null ? '' : ' · ${numText(h)} %'}',
                  style: TextStyle(
                      fontSize: 16.5, fontWeight: FontWeight.w700, color: bad ? AppColors.danger : null, fontFeatures: AppFonts.tabular)),
        ]),
      ),
    );
  }

  Widget _dish(JournalDish x) => InkWell(
        onTap: () => _removeDish(x),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(x.name, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                Text([_at('dishes', x.id), if (x.note.isNotEmpty) x.note].join(' · '), style: _small),
              ]),
            ),
            const SizedBox(width: 12),
            Text(x.ok ? 'Можно подавать' : 'Не подавать',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: x.ok ? AppColors.success : AppColors.danger)),
          ]),
        ),
      );
}

class _MeasureDialog extends StatefulWidget {
  final JournalUnit unit;
  final double? temp, humidity;
  final bool withHumidity;
  const _MeasureDialog({required this.unit, this.temp, this.humidity, this.withHumidity = false});

  @override
  State<_MeasureDialog> createState() => _MeasureDialogState();
}

class _MeasureDialogState extends State<_MeasureDialog> {
  // Морозильник: минус уже стоит — на цифровой клавиатуре его часто нет.
  late bool _minus = widget.temp != null ? widget.temp! < 0 : (widget.unit.max ?? 1) < 0;
  late final _t = TextEditingController(text: widget.temp == null ? '' : numText(widget.temp!.abs()));
  late final _h = TextEditingController(text: widget.humidity == null ? '' : numText(widget.humidity!));
  String? _error, _hError;

  @override
  void dispose() {
    _t.dispose();
    _h.dispose();
    super.dispose();
  }

  void _ok() {
    final v = parseNumber(_t.text), h = parseNumber(_h.text);
    setState(() {
      _error = v == null || v.abs() > 60 ? 'Впишите градусы' : null;
      _hError = widget.withHumidity && (h == null || h < 0 || h > 100) ? 'От 0 до 100' : null;
    });
    if (_error != null || _hError != null) return;
    Navigator.pop(context, (_minus ? -v!.abs() : v!, widget.withHumidity ? h : null));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.unit.name),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (widget.unit.norm.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(widget.unit.norm, style: TextStyle(color: AppColors.textMuted)),
            ),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(
              width: 56,
              height: 56,
              child: OutlinedButton(
                key: const Key('measure-sign'),
                style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                onPressed: () => setState(() => _minus = !_minus),
                child: Text(_minus ? '−' : '+', style: const TextStyle(fontSize: 22), textScaler: TextScaler.noScaling),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                key: const Key('measure-temp'),
                controller: _t,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Градусы, °C', errorText: _error),
                onSubmitted: (_) => widget.withHumidity ? null : _ok(),
              ),
            ),
          ]),
          if (widget.withHumidity) ...[
            const SizedBox(height: 14),
            TextField(
              key: const Key('measure-humidity'),
              controller: _h,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: 'Влажность, %', errorText: _hError),
              onSubmitted: (_) => _ok(),
            ),
          ],
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(key: const Key('measure-ok'), onPressed: _ok, child: const Text('Записать')),
        ],
      );
}

/// Проба: блюдо из меню (или своё название), когда приготовили и решение.
class _DishSheet extends StatefulWidget {
  final Stream<List<MenuItem>> menu;
  const _DishSheet({required this.menu});

  @override
  State<_DishSheet> createState() => _DishSheetState();
}

class _DishSheetState extends State<_DishSheet> {
  final _name = TextEditingController(), _note = TextEditingController();
  late final StreamSubscription<List<MenuItem>> _sub;
  List<MenuItem> _menu = const [];
  int _ago = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sub = widget.menu.listen((m) => setState(() => _menu = m), onError: (_) {});
  }

  @override
  void dispose() {
    _sub.cancel();
    _name.dispose();
    _note.dispose();
    super.dispose();
  }

  void _done(bool ok) {
    final name = _name.text.trim();
    if (name.isEmpty) return setState(() => _error = 'Какое блюдо пробовали?');
    Navigator.pop(context, (name, JournalService.now().subtract(Duration(minutes: _ago)), ok, _note.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final q = _name.text.trim();
    final offers = q.isEmpty || _menu.any((m) => m.name == q)
        ? const <MenuItem>[]
        : [for (final m in _menu) if (searchMatches(q, [m.name])) m].take(5).toList();
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('Проба блюда', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
        const SizedBox(height: 14),
        TextField(
          key: const Key('dish-name'),
          controller: _name,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(labelText: 'Блюдо', errorText: _error),
          onChanged: (_) => setState(() => _error = null),
        ),
        if (offers.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final m in offers)
              ActionChip(label: Text(m.name, overflow: TextOverflow.ellipsis), onPressed: () => setState(() => _name.text = m.name)),
          ]),
        ],
        const SizedBox(height: 16),
        Text('КОГДА ПРИГОТОВИЛИ', style: AppFonts.overline),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final (m, label) in const [(0, 'Только что'), (30, '30 минут назад'), (60, 'Час назад'), (120, '2 часа назад')])
            ChoiceChip(showCheckmark: false, label: Text(label), selected: _ago == m, onSelected: (_) => setState(() => _ago = m)),
        ]),
        const SizedBox(height: 16),
        TextField(
          controller: _note,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Вкус, вид, запах', hintText: 'Необязательно'),
        ),
        const SizedBox(height: 18),
        Row(children: [
          Expanded(
            child: OutlinedButton(
              key: const Key('dish-bad'),
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 52), foregroundColor: AppColors.danger),
              onPressed: () => _done(false),
              child: const FittedBox(child: Text('Не подавать')),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton(
              key: const Key('dish-good'),
              style: FilledButton.styleFrom(minimumSize: const Size(0, 52)),
              onPressed: () => _done(true),
              child: const FittedBox(child: Text('Можно подавать')),
            ),
          ),
        ]),
      ]),
    );
  }
}
