import 'package:flutter/material.dart';

import '../models/employee.dart';
import '../models/inventory_models.dart';
import '../models/session_model.dart';
import '../services/firestore_service.dart';
import '../services/ware_break.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/parse.dart';
import 'list_search_field.dart';

/// «Бой посуды»: что разбили и берём ли с гостя. [session] — счёт стола; без
/// него (разбил сотрудник) — только списание.
Future<bool> showWareBreak(BuildContext context, {required Employee employee, SessionModel? session}) async =>
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 620),
      builder: (_) => _WareBreakSheet(employee: employee, session: session),
    ) ??
    false;

class _WareBreakSheet extends StatefulWidget {
  final Employee employee;
  final SessionModel? session;
  const _WareBreakSheet({required this.employee, this.session});

  @override
  State<_WareBreakSheet> createState() => _WareBreakSheetState();
}

class _WareBreakSheetState extends State<_WareBreakSheet> {
  late final Stream<List<InventoryItem>> _stock = FirestoreService().inventoryItemsStream();
  final _qty = <String, int>{};
  final _price = <String, TextEditingController>{};
  late bool _charge = widget.session != null;
  bool _saving = false;
  String _q = '';
  String? _error;

  @override
  void dispose() {
    for (final c in _price.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _ctrl(InventoryItem i) =>
      _price.putIfAbsent(i.id, () => TextEditingController(text: i.costPrice > 0 ? numText(i.costPrice) : ''));

  Future<void> _save(List<InventoryItem> all) async {
    final list = <(InventoryItem, int, double)>[];
    for (final i in all) {
      final n = _qty[i.id] ?? 0;
      if (n <= 0) continue;
      final p = _charge ? parsePrice(_ctrl(i).text) : 0.0;
      if (p == null || (_charge && p <= 0)) {
        setState(() => _error = 'Впишите цену: ${i.name}');
        return;
      }
      list.add((i, n, p));
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final messenger = ScaffoldMessenger.of(context), nav = Navigator.of(context);
    try {
      await WareBreak.post(list,
          employeeName: widget.employee.name, employeeId: widget.employee.id, session: widget.session);
      final n = list.fold<int>(0, (a, x) => a + x.$2);
      messenger.showSnackBar(SnackBar(content: Text('Списано со склада: $n шт${_charge ? ' · добавлено в счёт' : ''}')));
      if (mounted) nav.pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e is StateError ? e.message : humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<List<InventoryItem>>(
        stream: _stock,
        builder: (context, snap) {
          final all = [for (final i in snap.data ?? const <InventoryItem>[]) if (i.ware && i.active) i]
            ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
          // Выбранное — всегда на виду, даже когда ищут следующее.
          final list = [for (final i in all) if ((_qty[i.id] ?? 0) > 0 || searchMatches(_q, [i.name, i.category])) i];
          final n = _qty.values.fold<int>(0, (a, v) => a + v);
          final sum = all.fold<double>(0, (a, i) => a + (_qty[i.id] ?? 0) * (parsePrice(_price[i.id]?.text ?? '') ?? 0));
          return Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
                child: Text('Бой посуды', style: AppFonts.display(30)),
              ),
              if (widget.session != null)
                SwitchListTile(
                  key: const Key('ware-charge'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                  title: const Text('Взять с гостя', style: TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(_charge ? 'Строка добавится в счёт стола' : 'Только спишем со склада'),
                  value: _charge,
                  onChanged: (v) => setState(() => _charge = v),
                ),
              if (all.length > 7) ListSearchField(hint: 'Что разбили', onChanged: (v) => setState(() => _q = v)),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  children: [
                    if (!snap.hasData) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
                    if (snap.hasData && all.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('Посуда ещё не заведена: Админ → «Склад» → «Посуда» → «+».',
                            textAlign: TextAlign.center, style: TextStyle(height: 1.4, color: AppColors.textMuted)),
                      ),
                    for (final i in list) _row(i),
                  ],
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                  child: Text(_error!, style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600)),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
                child: FilledButton(
                  key: const Key('ware-save'),
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
                  onPressed: n == 0 || _saving ? null : () => _save(all),
                  child: Text(_saving
                      ? 'Списываю…'
                      : n == 0
                          ? 'Выберите, что разбили'
                          : _charge && sum > 0
                              ? 'Списать и добавить ${rub(sum)}'
                              : 'Списать · $n шт'),
                ),
              ),
            ]),
          );
        },
      );

  Widget _row(InventoryItem i) {
    final n = _qty[i.id] ?? 0;
    void set(int v) => setState(() {
          _error = null;
          v <= 0 ? _qty.remove(i.id) : _qty[i.id] = v;
        });
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      decoration: BoxDecoration(
        color: n > 0 ? AppColors.wash(AppColors.brass, .12) : AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: n > 0 ? AppColors.brass : AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(i.name, style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
              Text('есть ${i.unit.formatWithLabel(i.quantity)}', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            ]),
          ),
          if (n > 0) ...[
            IconButton(
              tooltip: 'Меньше',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              icon: const Icon(Icons.remove_rounded),
              onPressed: () => set(n - 1),
            ),
            Text('$n', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
          ],
          IconButton(
            key: Key('ware-plus-${i.id}'),
            tooltip: 'Больше',
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            icon: const Icon(Icons.add_rounded),
            onPressed: () => set(n + 1),
          ),
        ]),
        if (n > 0 && _charge)
          Padding(
            padding: const EdgeInsets.only(right: 8, bottom: 8),
            child: TextField(
              key: Key('ware-price-${i.id}'),
              controller: _ctrl(i),
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(isDense: true, labelText: 'С гостя за штуку, ₽'),
              onChanged: (_) => setState(() => _error = null),
            ),
          ),
      ]),
    );
  }
}
