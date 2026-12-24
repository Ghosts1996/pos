import 'package:flutter/material.dart';

import '../../models/menu_models.dart';
import '../../models/venue_models.dart';
import '../../services/firestore_service.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/happy_price.dart';
import '../../utils/human_error.dart';
import '../../utils/menu_tree.dart';
import '../../utils/parse.dart';
import '../../utils/promo_policy.dart';
import '../../utils/sale_kind.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/empty_state_card.dart';
import '../../widgets/happy_price_text.dart';
import '../../widgets/save_bar.dart';

const _days = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

/// «Пн–Пт», «Сб, Вс», «каждый день».
String happyDays(List<int> days) {
  final d = [...days]..sort();
  if (d.length == 7) return 'каждый день';
  if (d.isEmpty) return 'дни не выбраны';
  if (d.length > 2 && d.last - d.first == d.length - 1) return '${_days[d.first - 1]}–${_days[d.last - 1]}';
  return d.map((x) => _days[x - 1]).join(', ');
}

/// «Счастливые часы» (SaaS): в тихое время выбранные разделы дешевле.
class HappyHoursScreen extends StatefulWidget {
  const HappyHoursScreen({super.key});

  @override
  State<HappyHoursScreen> createState() => _HappyHoursScreenState();
}

class _HappyHoursScreenState extends State<HappyHoursScreen> {
  final _service = VenueService.instance;
  late final _hours = _service.happyHoursStream();
  late final _cats = FirestoreService().categoriesStream();

  Future<void> _edit([HappyHour? h, List<MenuCategory> cats = const []]) =>
      Navigator.push<void>(context, MaterialPageRoute(builder: (_) => HappyHourEditor(hour: h, categories: cats)));

  Future<void> _toggle(HappyHour h, bool on) async {
    try {
      await FirestoreService.settled(_service.saveHappyHour(h.copyWith(active: on, confirmed: true)));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не сохранилось: ${humanError(e, lower: true)}')));
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<List<MenuCategory>>(
        stream: _cats,
        builder: (context, catSnap) {
          final cats = catSnap.data ?? const <MenuCategory>[];
          return Scaffold(
            appBar: AppBar(title: const Text('Счастливые часы')),
            floatingActionButton: FloatingActionButton.extended(
              key: const Key('happy-add'),
              onPressed: () => _edit(null, cats),
              icon: const Icon(Icons.add),
              label: const Text('Акция'),
            ),
            body: StreamBuilder<List<HappyHour>>(
              stream: _hours,
              builder: (context, snap) {
                if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                final list = [...snap.data!]..sort((a, b) => a.fromMinutes.compareTo(b.fromMinutes));
                return Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 110), children: [
                      if (list.isEmpty)
                        const EmptyStateCard(
                          icon: Icons.schedule,
                          title: 'Акций пока нет',
                          text: 'Выберите тихие часы, разделы меню и скидку. Касса сама поставит новую цену и сама вернёт прежнюю.',
                        )
                      else
                        EditorSection(title: 'Акции', padding: EdgeInsets.zero, children: [
                          for (final h in list)
                            _HourRow(hour: h, categories: cats, last: h == list.last, onTap: () => _edit(h, cats), onToggle: (v) => _toggle(h, v)),
                        ]),
                      const EditorHint(
                        'Скидка — у позиций, которые заказали в это время. Заказанное раньше не дешевеет, заказанное позже — по обычной цене. '
                        'На кальяны и табак скидок не бывает: это запрещает закон. Заказы с доставкой — по обычным ценам. '
                        'Скидка по карте гостя считается уже от новой цены.',
                      ),
                    ]),
                  ),
                );
              },
            ),
          );
        },
      );
}

class _HourRow extends StatelessWidget {
  final HappyHour hour;
  final List<MenuCategory> categories;
  final bool last;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;
  const _HourRow({required this.hour, required this.categories, required this.last, required this.onTap, required this.onToggle});

  @override
  Widget build(BuildContext context) {
    final names = [for (final c in categories) if (hour.categoryIds.contains(c.id)) c.name];
    final what = hour.categoryIds.isEmpty ? 'Всё меню' : (names.isEmpty ? 'Разделы удалены' : names.join(', '));
    return DecoratedBox(
      decoration: BoxDecoration(border: last ? null : Border(bottom: BorderSide(color: AppColors.palette.divider))),
      child: InkWell(
        key: Key('happy-${hour.id}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${hour.title} · −${percentLabel(hour.discountPercent)}',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
                const SizedBox(height: 3),
                Text('${hour.window}, ${happyDays(hour.weekdays)}', style: TextStyle(fontSize: 14, color: AppColors.textPrimary)),
                const SizedBox(height: 2),
                Text(what, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                if (!hour.confirmed)
                  EditorHint('Раньше такая акция в чек не попадала. Проверьте условия и включите.',
                      color: AppColors.warning, padding: const EdgeInsets.only(top: 6)),
              ]),
            ),
            Switch(key: Key('happy-on-${hour.id}'), value: hour.works, onChanged: onToggle),
          ]),
        ),
      ),
    );
  }
}

/// Одна акция: время, дни, скидка, разделы.
class HappyHourEditor extends StatefulWidget {
  final HappyHour? hour;
  final List<MenuCategory> categories;
  const HappyHourEditor({super.key, this.hour, required this.categories});

  @override
  State<HappyHourEditor> createState() => _HappyHourEditorState();
}

class _HappyHourEditorState extends State<HappyHourEditor> {
  late final _title = TextEditingController(text: widget.hour?.title ?? 'Счастливые часы');
  late final _percent = TextEditingController(text: numText(widget.hour?.discountPercent ?? 20));
  late int _from = widget.hour?.fromMinutes ?? 14 * 60, _to = widget.hour?.toMinutes ?? 17 * 60;
  late final Set<int> _on = {...widget.hour?.weekdays ?? const [1, 2, 3, 4, 5]};
  late final Set<String> _cats = {...?widget.hour?.categoryIds};
  String? _error, _percentError;
  bool _saving = false;

  /// Разделы, где скидка возможна: без кальянов и табака.
  late final _tops = [
    for (final c in MenuTree(widget.categories).tops)
      if (c.kind != SaleKind.hookah && !PromoPolicy.looksTobacco(c.name)) c,
  ];

  @override
  void dispose() {
    _title.dispose();
    _percent.dispose();
    super.dispose();
  }

  static String _hm(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';

  Future<void> _pick(bool from) async {
    final v = from ? _from : _to;
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: v ~/ 60, minute: v % 60),
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(alwaysUse24HourFormat: true), child: child!),
    );
    if (t == null) return;
    setState(() => from ? _from = t.hour * 60 + t.minute : _to = t.hour * 60 + t.minute);
  }

  Future<void> _save() async {
    final p = parsePercent(_percent.text);
    setState(() {
      _percentError = p == null || p <= 0 || p > 90 ? 'От 1 до 90 %' : null;
      _error = _on.isEmpty
          ? 'Выберите хотя бы один день'
          : _from == _to
              ? 'Начало и конец совпадают'
              : null;
    });
    if (_percentError != null || _error != null) return;
    setState(() => _saving = true);
    try {
      final title = _title.text.trim();
      await FirestoreService.settled(VenueService.instance.saveHappyHour(HappyHour(
        id: widget.hour?.id ?? '',
        title: title.isEmpty ? 'Счастливые часы' : title,
        weekdays: _on.toList()..sort(),
        fromMinutes: _from,
        toMinutes: _to,
        discountPercent: p!,
        categoryIds: _cats.toList(),
        confirmed: true,
      )));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Не сохранилось: ${humanError(e, lower: true)}';
        });
      }
    }
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('Удалить «${widget.hour!.title}»?'),
        content: const Text('Цены вернутся к обычным. Уже заказанное не изменится.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok != true) return;
    await FirestoreService.settled(VenueService.instance.deleteHappyHour(widget.hour!.id));
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final p = parsePercent(_percent.text) ?? 0;
    return Scaffold(
      appBar: AppBar(title: Text(widget.hour == null ? 'Новая акция' : 'Акция'), actions: [
        if (widget.hour != null) IconButton(tooltip: 'Удалить', icon: const Icon(Icons.delete_outline), onPressed: _delete),
      ]),
      bottomNavigationBar: SaveBar(onPressed: _saving ? null : _save, saving: _saving, label: 'Сохранить и включить'),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 24), children: [
            EditorSection(title: 'Скидка', children: [
              TextField(
                key: const Key('happy-percent'),
                controller: _percent,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Скидка, %', errorText: _percentError),
                onChanged: (_) => setState(() {}),
              ),
              if (p > 0 && p <= 90) EditorHint('Позиция за 500 ₽ будет стоить ${HappyPrices.cut(500, p).toStringAsFixed(0)} ₽'),
              const SizedBox(height: 14),
              TextField(controller: _title, maxLength: 30, decoration: const InputDecoration(labelText: 'Название (видно в чеке)', counterText: '')),
            ]),
            EditorSection(title: 'Когда', padding: const EdgeInsets.fromLTRB(16, 4, 16, 16), children: [
              EditorRow(label: 'Начало', value: _hm(_from), onTap: () => _pick(true)),
              EditorRow(label: 'Конец', value: '${_hm(_to)}${_to < _from ? ' следующего дня' : ''}', onTap: () => _pick(false), last: true),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (var i = 1; i <= 7; i++)
                  FilterChip(
                    key: Key('happy-day-$i'),
                    showCheckmark: false,
                    label: Text(_days[i - 1]),
                    selected: _on.contains(i),
                    onSelected: (v) => setState(() => v ? _on.add(i) : _on.remove(i)),
                  ),
              ]),
            ]),
            EditorSection(title: 'На что', children: [
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilterChip(
                  key: const Key('happy-cat-all'),
                  showCheckmark: false,
                  label: const Text('Всё меню'),
                  selected: _cats.isEmpty,
                  onSelected: (_) => setState(_cats.clear),
                ),
                for (final c in _tops)
                  FilterChip(
                    key: Key('happy-cat-${c.id}'),
                    showCheckmark: false,
                    label: Text(c.name),
                    selected: _cats.contains(c.id),
                    onSelected: (v) => setState(() => v ? _cats.add(c.id) : _cats.remove(c.id)),
                  ),
              ]),
              const EditorHint('Раздел — вместе с подкатегориями. На алкоголь цена не должна опускаться ниже минимальной по закону.'),
            ]),
            if (_error != null) Text(_error!, style: TextStyle(color: AppColors.danger)),
          ]),
        ),
      ),
    );
  }
}
