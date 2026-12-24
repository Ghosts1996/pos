import 'package:cloud_firestore/cloud_firestore.dart' show FieldValue;
import 'package:flutter/material.dart';

import '../../models/menu_models.dart';
import '../../models/serve_hours.dart';
import '../../services/app_scope.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/save_bar.dart';

/// Когда подают раздел меню: «Завтраки» с 08:00 до 12:00, «Бизнес-ланч» по
/// будням. Вне часов гость раздел видит, но заказать не может, а официанта
/// касса переспросит. [parent] — раздел подкатегории: без своих часов она
/// живёт по его.
class CategoryHoursScreen extends StatefulWidget {
  final MenuCategory category;
  final MenuCategory? parent;
  const CategoryHoursScreen({super.key, required this.category, this.parent});

  @override
  State<CategoryHoursScreen> createState() => _CategoryHoursScreenState();
}

class _CategoryHoursScreenState extends State<CategoryHoursScreen> {
  late bool _on = widget.category.serve != null;
  late int _from = widget.category.serve?.from ?? 8 * 60, _to = widget.category.serve?.to ?? 12 * 60;
  late final Set<int> _days = {...widget.category.serve?.days ?? const [1, 2, 3, 4, 5, 6, 7]};
  String? _error;
  bool _saving = false;

  Future<void> _pick(bool from) async {
    final v = (from ? _from : _to) % 1440;
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: v ~/ 60, minute: v % 60),
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(alwaysUse24HourFormat: true), child: child!),
    );
    if (t == null) return;
    setState(() => from ? _from = t.hour * 60 + t.minute : _to = t.hour * 60 + t.minute);
  }

  Future<void> _save() async {
    setState(() => _error = !_on
        ? null
        : _days.isEmpty
            ? 'Выберите хотя бы один день'
            : _from == _to
                ? 'Начало и конец совпадают'
                : null);
    if (_error != null) return;
    setState(() => _saving = true);
    try {
      await FirestoreService.settled(AppScope.col('menuCategories').doc(widget.category.id).update({
        'serve': _on ? ServeHours(from: _from, to: _to, days: _days.toList()..sort()).toMap() : FieldValue.delete(),
      }));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = 'Не сохранилось: ${humanError(e, lower: true)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final inherited = widget.parent?.serve;
    return Scaffold(
      appBar: AppBar(title: Text(widget.category.name)),
      bottomNavigationBar: SaveBar(onPressed: _saving ? null : _save, saving: _saving),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 24), children: [
            EditorSection(title: 'Когда подают', children: [
              ChoiceBar<bool>(
                items: [
                  ChoiceBarItem(false, inherited == null ? 'Всегда' : 'Как раздел'),
                  const ChoiceBarItem(true, 'По времени'),
                ],
                value: _on,
                onChanged: (v) => setState(() => _on = v),
              ),
              if (!_on && inherited != null) EditorHint('Раздел «${widget.parent!.name}» подают ${inherited.label}'),
              if (_on) ...[
                const SizedBox(height: 8),
                EditorRow(key: const Key('serve-from'), label: 'Начало', value: hm(_from), onTap: () => _pick(true)),
                EditorRow(
                    key: const Key('serve-to'),
                    label: 'Конец',
                    value: '${hm(_to)}${_to < _from ? ' следующего дня' : ''}',
                    onTap: () => _pick(false),
                    last: true),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (var i = 1; i <= 7; i++)
                    FilterChip(
                      key: Key('serve-day-$i'),
                      showCheckmark: false,
                      label: Text(kWeekdays[i - 1]),
                      selected: _days.contains(i),
                      onSelected: (v) => setState(() => v ? _days.add(i) : _days.remove(i)),
                    ),
                ]),
              ],
            ]),
            if (_error != null)
              Padding(padding: const EdgeInsets.only(bottom: 12), child: Text(_error!, style: TextStyle(color: AppColors.danger))),
            const EditorHint('В другое время гость увидит раздел с часами, но заказать не сможет, в киоске раздела не будет. '
                'Официанта касса переспросит и даст добавить: кухня могла согласиться.'),
          ]),
        ),
      ),
    );
  }
}
