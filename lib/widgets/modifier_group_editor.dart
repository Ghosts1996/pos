import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../services/firestore_service.dart';
import '../theme/app_colors.dart';
import '../utils/parse.dart';
import 'editor_parts.dart';
import 'list_search_field.dart';
import 'stock_picker.dart';

/// «Молоко: обычное, кокосовое +60 ₽» — варианты группы одной строкой.
String modifierOptionsText(ModifierGroup g) =>
    g.options.map((o) => o.price > 0 ? '${o.name} +${numText(o.price)} ₽' : o.name).join(', ');

/// Группа добавок: название, обязательность, сколько можно выбрать и варианты
/// с доплатой и (по желанию) списанием со склада. null — отменили.
Future<ModifierGroup?> editModifierGroup(BuildContext context, ModifierGroup? group,
        {required List<InventoryItem> Function() stock, required FirestoreService fs}) =>
    showDialog<ModifierGroup>(context: context, builder: (_) => _GroupDialog(group: group, stock: stock, fs: fs));

class _GroupDialog extends StatefulWidget {
  final ModifierGroup? group;
  final List<InventoryItem> Function() stock;
  final FirestoreService fs;
  const _GroupDialog({required this.group, required this.stock, required this.fs});

  @override
  State<_GroupDialog> createState() => _GroupDialogState();
}

class _GroupDialogState extends State<_GroupDialog> {
  late final _name = TextEditingController(text: widget.group?.name ?? '');
  late final _max = TextEditingController(text: (widget.group?.max ?? 1) > 1 ? '${widget.group!.max}' : '');
  late bool _required = widget.group?.required ?? false;
  late bool _multi = widget.group != null && !widget.group!.single;
  late final _options = List<ModifierOption>.from(widget.group?.options ?? const []);
  String? _nameError, _maxError, _error;

  @override
  void dispose() {
    _name.dispose();
    _max.dispose();
    super.dispose();
  }

  Future<void> _option(int? index) async {
    final o = await showDialog<ModifierOption>(
      context: context,
      builder: (_) => _OptionDialog(option: index == null ? null : _options[index], stock: widget.stock, fs: widget.fs),
    );
    if (o == null) return;
    setState(() {
      index == null ? _options.add(o) : _options[index] = o;
      _error = null;
    });
  }

  void _done() {
    final name = _name.text.trim();
    final max = !_multi ? 1 : (_max.text.trim().isEmpty ? 0 : int.tryParse(_max.text.trim()));
    setState(() {
      _nameError = name.isEmpty ? 'Укажите название' : null;
      _maxError = max == null || max < 0 ? 'Целое число: 2, 3 — или пусто' : null;
      _error = _options.isEmpty ? 'Добавьте хотя бы один вариант' : null;
    });
    if (_nameError != null || _maxError != null || _error != null) return;
    Navigator.pop(context, ModifierGroup(name: name, min: _required ? 1 : 0, max: max!, options: _options));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(widget.group == null ? 'Новая группа добавок' : 'Группа добавок'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _name,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: 'Название', hintText: 'Молоко, Сироп, Прожарка', errorText: _nameError),
            ),
            const SizedBox(height: 14),
            ChoiceBar<bool>(
              items: const [ChoiceBarItem(false, 'По желанию'), ChoiceBarItem(true, 'Обязательно')],
              value: _required,
              onChanged: (v) => setState(() => _required = v),
            ),
            const SizedBox(height: 8),
            ChoiceBar<bool>(
              items: const [ChoiceBarItem(false, 'Один вариант'), ChoiceBarItem(true, 'Несколько')],
              value: _multi,
              onChanged: (v) => setState(() => _multi = v),
            ),
            if (_multi) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _max,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: 'Не больше (пусто — сколько угодно)', errorText: _maxError),
              ),
            ],
            const SizedBox(height: 16),
            for (var i = 0; i < _options.length; i++)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(_options[i].name),
                subtitle: Text([
                  _options[i].price > 0 ? '+${numText(_options[i].price)} ₽' : 'без доплаты',
                  if (_options[i].hasInventoryLink) 'со склада ${_options[i].weightUnit.formatWithLabel(_options[i].weight)}',
                  if (_options[i].menuItemId.isNotEmpty) 'блюдо меню',
                ].join(' · ')),
                onTap: () => _option(i),
                trailing: IconButton(
                  tooltip: 'Убрать вариант',
                  icon: const Icon(Icons.close, size: 20),
                  onPressed: () => setState(() => _options.removeAt(i)),
                ),
              ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('Добавить вариант'),
              onPressed: () => _option(null),
            ),
            if (_error != null) EditorHint(_error!, color: AppColors.danger),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _done, child: const Text('Готово')),
      ],
    );
  }
}

/// Что стоит за вариантом: просто выбор, продукт склада или блюдо меню.
enum _What { nothing, product, dish }

class _OptionDialog extends StatefulWidget {
  final ModifierOption? option;
  final List<InventoryItem> Function() stock;
  final FirestoreService fs;
  const _OptionDialog({required this.option, required this.stock, required this.fs});

  @override
  State<_OptionDialog> createState() => _OptionDialogState();
}

class _OptionDialogState extends State<_OptionDialog> {
  late final _name = TextEditingController(text: widget.option?.name ?? '');
  late final _price = TextEditingController(text: (widget.option?.price ?? 0) > 0 ? numText(widget.option!.price) : '');
  late final _amount = TextEditingController(
      text: (widget.option?.weight ?? 0) > 0 ? exactText(widget.option!.weight) : '');
  late InventoryUnit _unit = widget.option?.weightUnit ?? InventoryUnit.g;
  late _What _what = (widget.option?.menuItemId ?? '').isNotEmpty
      ? _What.dish
      : (widget.option?.inventoryItemId ?? '').isNotEmpty
          ? _What.product
          : _What.nothing;
  InventoryItem? _product;
  MenuItem? _dish;
  String? _nameError, _priceError, _amountError, _error;

  @override
  void initState() {
    super.initState();
    final o = widget.option;
    if (o == null) return;
    _product = widget.stock().where((i) => i.id == o.inventoryItemId).firstOrNull;
    if (o.menuItemId.isNotEmpty) {
      widget.fs.menuItemsByIds({o.menuItemId}).then((m) {
        if (mounted) setState(() => _dish = m[o.menuItemId]);
      }).catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    for (final c in [_name, _price, _amount]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pickProduct() async {
    final p = await pickStockProduct(context, widget.stock(), forName: _name.text, service: widget.fs);
    if (p == null) return;
    setState(() {
      _product = p;
      _error = null;
      if (_name.text.trim().isEmpty) _name.text = p.name;
      if (!_unit.compatibleWith(p.unit)) {
        _unit = switch (p.unit) {
          InventoryUnit.kg => InventoryUnit.g,
          InventoryUnit.l => InventoryUnit.ml,
          final u => u,
        };
        _amount.text = p.unit == InventoryUnit.pcs ? '1' : '';
      }
      if (p.unit == InventoryUnit.pcs && _amount.text.trim().isEmpty) _amount.text = '1';
    });
  }

  Future<void> _pickDish() async {
    final all = await widget.fs.menuItemsStream().first.catchError((Object _) => <MenuItem>[]);
    if (!mounted) return;
    final d = await showModalBottomSheet<MenuItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 720),
      builder: (_) => _DishPicker(dishes: all..sort((a, b) => a.name.compareTo(b.name))),
    );
    if (d == null) return;
    setState(() {
      _dish = d;
      _error = null;
      if (_name.text.trim().isEmpty) _name.text = d.name;
    });
  }

  void _done() {
    final name = _name.text.trim();
    final price = parsePrice(_price.text);
    final amount = _what == _What.product ? parsePrice(_amount.text) : 0.0;
    final gone = _what == _What.product && _product == null && (widget.option?.inventoryItemId ?? '').isEmpty ||
        _what == _What.dish && _dish == null && (widget.option?.menuItemId ?? '').isEmpty;
    setState(() {
      _nameError = name.isEmpty ? 'Укажите название' : null;
      _priceError = price == null ? 'Только число' : null;
      _amountError = amount == null
          ? 'Только число'
          : _what == _What.product && amount <= 0
              ? 'Сколько списывать?'
              : null;
      _error = gone ? (_what == _What.dish ? 'Выберите блюдо' : 'Выберите продукт') : null;
    });
    if (_nameError != null || price == null || amount == null || _amountError != null || gone) return;
    Navigator.pop(
      context,
      ModifierOption(
        name: name,
        price: price,
        inventoryItemId: _what == _What.product ? (_product?.id ?? widget.option!.inventoryItemId) : '',
        weight: amount,
        weightUnit: _unit,
        menuItemId: _what == _What.dish ? (_dish?.id ?? widget.option!.menuItemId) : '',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final units = _product?.unit.compatibleUnits ?? const [InventoryUnit.g, InventoryUnit.ml, InventoryUnit.pcs];
    return AlertDialog(
      scrollable: true,
      title: const Text('Вариант'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _name,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: 'Название', hintText: 'Кокосовое молоко', errorText: _nameError),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _price,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: 'Доплата, ₽ (пусто — без доплаты)', errorText: _priceError),
            ),
            const SizedBox(height: 16),
            Text('Что списать со склада', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            const SizedBox(height: 6),
            ChoiceBar<_What>(
              items: const [
                ChoiceBarItem(_What.nothing, 'Ничего'),
                ChoiceBarItem(_What.product, 'Продукт'),
                ChoiceBarItem(_What.dish, 'Блюдо меню'),
              ],
              value: _what,
              onChanged: (v) => setState(() {
                _what = v;
                _error = null;
              }),
            ),
            if (_what == _What.product) ...[
              EditorRow(
                label: 'Продукт склада',
                value: _product?.name ?? ((widget.option?.inventoryItemId ?? '').isEmpty ? 'Выбрать' : 'Продукт удалён — выберите другой'),
                muted: _product == null,
                last: true,
                onTap: _pickProduct,
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _amount,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                          labelText: 'Сколько списать',
                          suffixText: units.length == 1 ? units.first.label : null,
                          errorText: _amountError),
                    ),
                  ),
                  if (units.length > 1) ...[
                    const SizedBox(width: 10),
                    SizedBox(
                      width: units.length * 52,
                      child: ChoiceBar<InventoryUnit>(
                        items: [for (final u in units) ChoiceBarItem(u, u.label)],
                        value: units.contains(_unit) ? _unit : units.first,
                        onChanged: (u) => setState(() => _unit = u),
                      ),
                    ),
                  ],
                ],
              ),
            ],
            if (_what == _What.dish) ...[
              EditorRow(
                label: 'Блюдо для комбо',
                value: _dish?.name ?? 'Выбрать',
                muted: _dish == null,
                last: true,
                onTap: _pickDish,
              ),
              const EditorHint('Спишется техкарта этого блюда. Так собирают комбо и бизнес-ланч: группы «Первое», «Второе», «Напиток».',
                  padding: EdgeInsets.zero),
            ],
            if (_error != null) EditorHint(_error!, color: AppColors.danger),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _done, child: const Text('Готово')),
      ],
    );
  }
}

class _DishPicker extends StatefulWidget {
  final List<MenuItem> dishes;
  const _DishPicker({required this.dishes});

  @override
  State<_DishPicker> createState() => _DishPickerState();
}

class _DishPickerState extends State<_DishPicker> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final shown = widget.dishes.where((d) => searchMatches(_q, [d.name])).toList();
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.75,
          child: Column(children: [
            ListSearchField(hint: 'Найти блюдо', onChanged: (v) => setState(() => _q = v)),
            Expanded(
              child: shown.isEmpty
                  ? SearchNothingFound(query: _q)
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (_, i) => ListTile(
                        minTileHeight: 52,
                        title: Text(shown[i].name),
                        trailing: Text('${numText(shown[i].price)} ₽', style: TextStyle(color: AppColors.textMuted)),
                        onTap: () => Navigator.pop(context, shown[i]),
                      ),
                    ),
            ),
          ]),
        ),
      ),
    );
  }
}
