import 'package:flutter/material.dart';

import '../../models/journal_day.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/parse.dart';
import '../../widgets/editor_parts.dart';

/// Что отмечает смена: холодильники, склад, фритюр и пункты чек-листов.
class JournalsSetupScreen extends StatefulWidget {
  final JournalSetup setup;
  final Future<void> Function(JournalSetup) save;
  const JournalsSetupScreen({super.key, required this.setup, required this.save});

  @override
  State<JournalsSetupScreen> createState() => _JournalsSetupScreenState();
}

class _JournalsSetupScreenState extends State<JournalsSetupScreen> {
  late final _units = [...widget.setup.units];
  late final _open = [...widget.setup.open];
  late final _close = [...widget.setup.close];

  String get _newId => 'n${DateTime.now().microsecondsSinceEpoch}';

  /// Сохраняем сразу после каждой правки: кнопки «Сохранить» нет.
  void _changed(void Function() edit) {
    setState(edit);
    widget.save(JournalSetup(units: _units, open: _open, close: _close)).catchError((Object e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не сохранилось: ${humanError(e, lower: true)}')));
      }
    });
  }

  Future<void> _editUnit([int? k]) async {
    final was = k == null ? null : _units[k];
    final r = await showDialog<(bool, JournalUnit?)>(context: context, builder: (_) => _UnitDialog(unit: was, id: was?.id ?? _newId));
    if (r == null || !mounted) return;
    _changed(() {
      if (r.$2 == null) {
        _units.removeAt(k!);
      } else if (k == null) {
        _units.add(r.$2!);
      } else {
        _units[k] = r.$2!;
      }
    });
  }

  Future<void> _editTask(List<JournalTask> list, [int? k]) async {
    final c = TextEditingController(text: k == null ? '' : list[k].text);
    final r = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(k == null ? 'Новый пункт' : 'Пункт'),
        content: TextField(
          key: const Key('task-text'),
          controller: c,
          autofocus: true,
          minLines: 1,
          maxLines: 3,
          maxLength: 120,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Что сделать'),
        ),
        actions: [
          if (k != null) TextButton(onPressed: () => Navigator.pop(ctx, ''), child: const Text('Удалить')),
          FilledButton(key: const Key('task-ok'), onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Готово')),
        ],
      ),
    );
    if (r == null || !mounted || (k == null && r.isEmpty)) return;
    _changed(() {
      if (k == null) {
        list.add(JournalTask(_newId, r));
      } else if (r.isEmpty) {
        list.removeAt(k);
      } else {
        list[k] = JournalTask(list[k].id, r);
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Что отмечает смена')),
        body: CenteredBody(
          maxWidth: 760,
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 32), children: [
            EditorSection(title: 'Холодильники, склад, фритюр', padding: EdgeInsets.zero, children: [
              for (final (k, u) in _units.indexed) ...[
                _row(Key('setup-unit-${u.id}'), u.name, [u.kind.label, if (u.norm.isNotEmpty) u.norm].join(' · '), () => _editUnit(k)),
                Divider(height: 1, color: AppColors.border),
              ],
              _add('setup-add-unit', 'Добавить', _editUnit),
            ]),
            for (final (title, list, id) in [('Открытие смены', _open, 'open'), ('Закрытие смены', _close, 'close')])
              EditorSection(title: title, padding: EdgeInsets.zero, children: [
                for (final (k, t) in list.indexed) ...[
                  _row(Key('setup-$id-${t.id}'), t.text, '', () => _editTask(list, k)),
                  Divider(height: 1, color: AppColors.border),
                ],
                _add('setup-add-$id', 'Добавить пункт', () => _editTask(list)),
              ]),
          ]),
        ),
      );

  Widget _row(Key key, String title, String sub, VoidCallback onTap) => InkWell(
        key: key,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 52),
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
                Text(title, style: const TextStyle(fontSize: 15.5, height: 1.3)),
                if (sub.isNotEmpty) Text(sub, style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
              ]),
            ),
            const SizedBox(width: 8),
            Icon(Icons.edit_outlined, size: 18, color: AppColors.textMuted),
          ]),
        ),
      );

  Widget _add(String key, String label, VoidCallback onTap) => TextButton.icon(
        key: Key(key),
        style: TextButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        onPressed: onTap,
        icon: const Icon(Icons.add_rounded),
        label: Text(label),
      );
}

class _UnitDialog extends StatefulWidget {
  final JournalUnit? unit;
  final String id;
  const _UnitDialog({this.unit, required this.id});

  @override
  State<_UnitDialog> createState() => _UnitDialogState();
}

class _UnitDialogState extends State<_UnitDialog> {
  static String _s(double? v) => v == null ? '' : numText(v);
  late final _name = TextEditingController(text: widget.unit?.name ?? '');
  late final _min = TextEditingController(text: _s(widget.unit?.min));
  late final _max = TextEditingController(text: _s(widget.unit?.max));
  late JournalUnitKind _kind = widget.unit?.kind ?? JournalUnitKind.cold;
  String? _error, _normError;

  @override
  void dispose() {
    _name.dispose();
    _min.dispose();
    _max.dispose();
    super.dispose();
  }

  void _ok() {
    final fryer = _kind == JournalUnitKind.fryer;
    double? num(TextEditingController c) => c.text.trim().isEmpty ? null : parseNumber(c.text.replaceAll('−', '-'));
    final min = fryer ? null : num(_min), max = fryer ? null : num(_max);
    final typed = !fryer && (_min.text.trim().isNotEmpty && min == null || _max.text.trim().isNotEmpty && max == null);
    setState(() {
      _error = _name.text.trim().isEmpty ? 'Как называется?' : null;
      _normError = typed ? 'Только число' : (min != null && max != null && min > max ? 'Наоборот: «от» меньше «до»' : null);
    });
    if (_error != null || _normError != null) return;
    Navigator.pop(context, (true, JournalUnit(id: widget.id, name: _name.text.trim(), kind: _kind, min: min, max: max)));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.unit == null ? 'Что проверять' : 'Изменить'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
            key: const Key('unit-name'),
            controller: _name,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(labelText: 'Название', hintText: 'Холодильник бара', errorText: _error),
          ),
          const SizedBox(height: 14),
          for (final k in JournalUnitKind.values)
            InkWell(
              onTap: () => setState(() => _kind = k),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(children: [
                  Icon(_kind == k ? Icons.radio_button_checked : Icons.radio_button_off,
                      color: _kind == k ? AppColors.accent : AppColors.textMuted),
                  const SizedBox(width: 12),
                  Expanded(child: Text(k.label)),
                ]),
              ),
            ),
          if (_kind != JournalUnitKind.fryer) ...[
            const SizedBox(height: 8),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: TextField(
                  key: const Key('unit-min'),
                  controller: _min,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: const InputDecoration(labelText: 'От, °C'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  key: const Key('unit-max'),
                  controller: _max,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                  decoration: const InputDecoration(labelText: 'До, °C'),
                ),
              ),
            ]),
            const SizedBox(height: 6),
            Text(_normError ?? 'Норму смотрите на этикетках продуктов, которые здесь лежат.',
                style: TextStyle(fontSize: 12.5, color: _normError == null ? AppColors.textMuted : AppColors.danger)),
          ],
        ]),
        actions: [
          if (widget.unit != null) TextButton(onPressed: () => Navigator.pop(context, (true, null)), child: const Text('Удалить')),
          FilledButton(key: const Key('unit-ok'), onPressed: _ok, child: const Text('Готово')),
        ],
      );
}
