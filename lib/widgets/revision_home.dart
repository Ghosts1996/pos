import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/employee.dart';
import '../models/inventory_models.dart';
import '../screens/admin/inventory_count_screen.dart';
import '../services/firestore_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/revision.dart';
import 'editor_parts.dart';

/// Ревизия: начать или продолжить и прошлые итоги. Одна на вкладку «Склад» и
/// на меню сотрудника.
class RevisionHome extends StatefulWidget {
  final Employee employee;
  const RevisionHome({super.key, required this.employee});

  @override
  State<RevisionHome> createState() => _RevisionHomeState();
}

class _RevisionHomeState extends State<RevisionHome> {
  final _fs = FirestoreService();
  late final Stream<InventoryCount?> _open = _fs.openInventoryCountStream();
  late Future<List<InventoryCount>> _past = _fs.recentInventoryCounts();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Прошлую ревизию закрыли, а остатки поменять не успели (обрыв связи).
    if (kSaasMode) _fs.resumeInventoryCounts().catchError((Object _) {});
  }

  Future<void> _go(String id, {bool readOnly = false}) async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => InventoryCountScreen(countId: id, employee: widget.employee, readOnly: readOnly)));
    if (mounted) setState(() => _past = _fs.recentInventoryCounts());
  }

  Future<void> _start() async {
    setState(() => _busy = true);
    try {
      final stock = [
        for (final i in await _fs.inventoryItemsStream().first.timeout(const Duration(seconds: 15)))
          if (i.active && !i.expandsOnSale) i,
      ];
      if (!mounted) return;
      final plan = await showModalBottomSheet<_Plan>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        constraints: const BoxConstraints(maxWidth: 620),
        builder: (_) => _StartSheet(stock: stock),
      );
      if (plan == null || !mounted) return;
      final id = await _fs
          .startInventoryCount(widget.employee.name, where: plan.where, scope: plan.scope, blind: plan.blind)
          .timeout(const Duration(seconds: 20));
      if (mounted) await _go(id);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(e is StateError ? e.message : 'Не удалось начать ревизию: ${humanError(e, lower: true)}')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _date(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}.${two(d.month)}.${d.year}, ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<InventoryCount?>(
        stream: _open,
        builder: (context, snap) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
          children: [
            _hero(snap.data),
            const SizedBox(height: 24),
            Padding(padding: const EdgeInsets.only(left: 4, bottom: 8), child: Text('ПРОШЛЫЕ РЕВИЗИИ', style: AppFonts.overline)),
            FutureBuilder<List<InventoryCount>>(
              future: _past,
              builder: (context, h) {
                if (h.hasError) return _muted('Не загрузились — проверьте интернет');
                if (!h.hasData) return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()));
                final list = [for (final c in h.data!) if (c.status != 'in_progress') c];
                if (list.isEmpty) return _muted('Здесь появятся итоги: недостача, излишки и кто считал');
                return EditorSection(title: '', padding: EdgeInsets.zero, children: [
                  for (final (i, c) in list.indexed) ...[
                    if (i > 0) Divider(height: 1, color: AppColors.border),
                    _pastRow(c),
                  ],
                ]);
              },
            ),
          ],
        ),
      );

  Widget _muted(String t) =>
      Padding(padding: const EdgeInsets.all(8), child: Text(t, style: TextStyle(height: 1.4, color: AppColors.textMuted)));

  Widget _hero(InventoryCount? open) {
    final t = open == null ? null : RevisionTotals.of(open.entries);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(open == null ? 'Новая ревизия' : 'Ревизия идёт', style: AppFonts.display(30)),
        const SizedBox(height: 6),
        Text(
          open == null
              ? 'Закрываться не нужно: касса запомнит остаток в минуту подсчёта, а продажи после него учтёт сама.'
              : 'Посчитано ${t!.counted} из ${t.total}${open.scope.isEmpty ? '' : ' · ${open.scope.join(', ')}'}\n'
                  'Начата ${_date(open.startedAt)} · ${open.startedBy}',
          style: TextStyle(fontSize: 14, height: 1.45, color: AppColors.textMuted),
        ),
        if (t != null && t.total > 0) ...[
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
                value: t.counted / t.total, minHeight: 8, color: AppColors.brass, backgroundColor: AppColors.border),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('revision-start'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          onPressed: _busy ? null : () => open == null ? _start() : _go(open.id),
          child: Text(_busy ? 'Открываю…' : (open == null ? 'Начать ревизию' : 'Продолжить')),
        ),
      ]),
    );
  }

  Widget _pastRow(InventoryCount c) {
    final t = RevisionTotals.of(c.entries), done = c.status == 'completed';
    final what = c.scope.isEmpty ? '' : ' · ${c.scope.join(', ')}';
    return ListTile(
      minTileHeight: 68,
      title: Text('${_date(c.startedAt)}$what', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
      subtitle: Text(
        done
            ? 'Посчитано ${t.counted} из ${t.total} · ${t.diffs == 0 ? 'всё сошлось' : 'расхождений ${t.diffs}'} · ${c.startedBy}'
            : 'Отменена · ${c.startedBy}',
        style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted),
      ),
      trailing: done && t.short > 0
          ? Text('−${rub(t.short)}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.danger))
          : done && t.diffs == 0 && t.counted > 0
              ? Icon(Icons.check_circle_rounded, color: AppColors.success)
              : null,
      onTap: () => _go(c.id, readOnly: true),
    );
  }
}

class _Plan {
  final bool Function(InventoryItem)? where;
  final List<String> scope;
  final bool blind;
  const _Plan(this.where, this.scope, this.blind);
}

enum _What { all, food, ware, cats }

/// Что считаем и как.
class _StartSheet extends StatefulWidget {
  final List<InventoryItem> stock;
  const _StartSheet({required this.stock});

  @override
  State<_StartSheet> createState() => _StartSheetState();
}

class _StartSheetState extends State<_StartSheet> {
  var _what = _What.all;
  final _cats = <String>{};
  bool _blind = false;

  static String _cat(InventoryItem i) => i.category.trim().isEmpty ? 'Без категории' : i.category.trim();

  bool _fits(InventoryItem i) => switch (_what) {
        _What.all => true,
        _What.food => !i.ware,
        _What.ware => i.ware,
        _What.cats => _cats.contains(_cat(i)),
      };

  @override
  Widget build(BuildContext context) {
    final cats = {for (final i in widget.stock) _cat(i)}.toList()..sort();
    final hasWare = widget.stock.any((i) => i.ware), hasFood = widget.stock.any((i) => !i.ware);
    final n = widget.stock.where(_fits).length;
    Widget chip(_What w, String label) => ChoiceChip(
          key: Key('revision-${w.name}'),
          showCheckmark: false,
          label: Text(label),
          selected: _what == w,
          onSelected: (_) => setState(() => _what = w),
        );
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Что считаем', style: AppFonts.display(30)),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          chip(_What.all, 'Весь склад'),
          if (hasWare && hasFood) chip(_What.food, 'Продукты'),
          if (hasWare) chip(_What.ware, 'Посуда'),
          if (cats.length > 1) chip(_What.cats, 'По категориям'),
        ]),
        if (_what == _What.cats) ...[
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final c in cats)
              FilterChip(
                label: Text(c),
                selected: _cats.contains(c),
                onSelected: (v) => setState(() => v ? _cats.add(c) : _cats.remove(c)),
              ),
          ]),
        ],
        const SizedBox(height: 12),
        SwitchListTile(
          key: const Key('revision-blind'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Вслепую', style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: const Text('Сотрудник не видит, сколько должно быть, — впишет то, что насчитал'),
          value: _blind,
          onChanged: (v) => setState(() => _blind = v),
        ),
        const SizedBox(height: 14),
        FilledButton(
          key: const Key('revision-go'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          onPressed: n == 0
              ? null
              : () => Navigator.pop(
                  context,
                  _Plan(
                      _what == _What.all ? null : _fits,
                      switch (_what) {
                        _What.all => const [],
                        _What.food => const ['Продукты'],
                        _What.ware => const ['Посуда'],
                        _What.cats => _cats.toList()..sort(),
                      },
                      _blind)),
          child: Text(n == 0 ? (widget.stock.isEmpty ? 'На складе пусто' : 'Выберите категории') : 'Начать · позиций: $n'),
        ),
      ]),
    );
  }
}
