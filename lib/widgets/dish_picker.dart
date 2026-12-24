import 'package:flutter/material.dart';

import '../models/menu_models.dart';
import '../theme/app_colors.dart';
import '../utils/parse.dart';
import 'list_search_field.dart';

/// Блюдо из меню и сколько порций (весовое — килограммов): для списания.
Future<(MenuItem, double)?> pickDish(BuildContext context, List<MenuItem> menu) => showModalBottomSheet<(MenuItem, double)>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _DishSheet(menu: menu),
    );

class _DishSheet extends StatefulWidget {
  final List<MenuItem> menu;
  const _DishSheet({required this.menu});

  @override
  State<_DishSheet> createState() => _DishSheetState();
}

class _DishSheetState extends State<_DishSheet> {
  String _q = '';

  Future<void> _take(MenuItem m) async {
    final n = await showDialog<double>(context: context, builder: (_) => _PortionsDialog(dish: m));
    if (n != null && mounted) Navigator.pop(context, (m, n));
  }

  @override
  Widget build(BuildContext context) {
    final list = [for (final m in widget.menu) if (searchMatches(_q, [m.name])) m]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: FractionallySizedBox(
        heightFactor: .85,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 0),
            child: Text('Какое блюдо списать', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text('Касса разложит его на продукты по техкарте.', style: TextStyle(fontSize: 13.5, color: AppColors.textMuted)),
          ),
          ListSearchField(hint: 'Найти блюдо или напиток', onChanged: (v) => setState(() => _q = v)),
          Expanded(
            child: list.isEmpty
                ? SearchNothingFound(query: _q)
                : ListView.builder(
                    itemCount: list.length,
                    itemBuilder: (_, k) => ListTile(
                      key: Key('dish-${list[k].id}'),
                      minTileHeight: 56,
                      title: Text(list[k].name, style: const TextStyle(fontWeight: FontWeight.w600)),
                      trailing: Icon(Icons.add_rounded, color: AppColors.accent),
                      onTap: () => _take(list[k]),
                    ),
                  ),
          ),
        ]),
      ),
    );
  }
}

class _PortionsDialog extends StatefulWidget {
  final MenuItem dish;
  const _PortionsDialog({required this.dish});

  @override
  State<_PortionsDialog> createState() => _PortionsDialogState();
}

class _PortionsDialogState extends State<_PortionsDialog> {
  late final _c = TextEditingController(text: '1')..selection = const TextSelection(baseOffset: 0, extentOffset: 1);
  String? _error;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _ok() {
    final v = parseNumber(_c.text);
    if (v == null || v <= 0) return setState(() => _error = 'Впишите число больше нуля');
    Navigator.pop(context, v);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.dish.name),
        content: TextField(
          key: const Key('dish-portions'),
          controller: _c,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(labelText: widget.dish.byWeight ? 'Сколько, кг' : 'Сколько порций', errorText: _error),
          onSubmitted: (_) => _ok(),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(key: const Key('dish-ok'), onPressed: _ok, child: const Text('Добавить')),
        ],
      );
}
