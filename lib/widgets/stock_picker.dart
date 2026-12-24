import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/inventory_models.dart';
import '../screens/admin/stock_scan.dart' show stockCodeOf;
import '../services/firestore_service.dart';
import '../services/people_directory.dart';
import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/adaptive.dart';
import '../utils/human_error.dart';
import '../utils/name_match.dart';
import '../utils/pack_size.dart';
import '../utils/parse.dart';
import 'cost_price.dart';
import 'editor_parts.dart';
import 'list_search_field.dart';

/// Выбор продукта склада: сверху — похожие на название блюда, поиск по
/// словам, сканер или камера, «Новый продукт». Возвращает продукт или null.
///
/// [forName] — для чего подбираем («Орешки»); [used] — что уже в рецепте.
Future<InventoryItem?> pickStockProduct(
  BuildContext context,
  List<InventoryItem> items, {
  String forName = '',
  Set<String> used = const {},
  FirestoreService? service,
}) =>
    showModalBottomSheet<InventoryItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 720),
      builder: (_) => _StockPicker(items: items, forName: forName, used: used, fs: service ?? FirestoreService()),
    );

/// «Остаток 2,4 кг · 640 ₽/кг» — чем продукты с похожими названиями отличаются.
String stockLine(InventoryItem i) => [
      i.expandsOnSale ? 'заготовка под заказ' : 'остаток ${i.unit.formatWithLabel(i.quantity)}',
      if (i.costPrice > 0) costPriceText(i),
    ].join(' · ');

class _StockPicker extends StatefulWidget {
  final List<InventoryItem> items;
  final String forName;
  final Set<String> used;
  final FirestoreService fs;
  const _StockPicker({required this.items, required this.forName, required this.used, required this.fs});

  @override
  State<_StockPicker> createState() => _StockPickerState();
}

class _StockPickerState extends State<_StockPicker> {
  final _q = TextEditingController();
  late final List<InventoryItem> _similar = widget.forName.trim().isEmpty
      ? const []
      : suggestStock(widget.forName, widget.items.where((i) => !widget.used.contains(i.id)));
  bool _busy = false;

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  void _done(InventoryItem i) => Navigator.of(context).pop(i);

  Future<void> _create({String gtin = ''}) async {
    final typed = _q.text.trim();
    final made = await showNewProduct(context,
        name: typed.isNotEmpty ? typed : widget.forName, gtin: gtin, items: widget.items, service: widget.fs);
    if (made != null && mounted) _done(made);
  }

  Future<void> _scan(String raw) async {
    if (_busy) return;
    final code = stockCodeOf(raw);
    if (code.length < 4) return;
    _busy = true;
    try {
      final found = await widget.fs.findInventoryItemByGtin(code);
      if (!mounted) return;
      found != null ? _done(found) : await _create(gtin: code);
    } catch (e) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(humanError(e))));
    } finally {
      _busy = false;
    }
  }

  Widget _tile(InventoryItem i) => ListTile(
        key: ValueKey('stock-pick-${i.id}'),
        minTileHeight: 56,
        title: Text(i.name),
        subtitle: Text([
          if (i.category.isNotEmpty) i.category,
          stockLine(i),
          if (widget.used.contains(i.id)) 'уже в рецепте',
        ].join(' · ')),
        onTap: () => _done(i),
      );

  @override
  Widget build(BuildContext context) {
    final q = _q.text;
    // Похожие стоят сверху отдельно — в общем списке их не повторяем (и ключи
    // строк не повторяются: иначе список сбивается при поиске).
    final similar = q.trim().isEmpty ? _similar : const <InventoryItem>[];
    final shown = widget.items.where((i) => !similar.contains(i) && searchMatches(q, [i.name, i.category, i.gtin])).toList();
    final head = TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppColors.textMuted);
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: _scan,
      child: SafeArea(
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          child: SizedBox(
            height: MediaQuery.of(context).size.height * 0.8,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: TextField(
                    key: const Key('stock-pick-search'),
                    controller: _q,
                    // Есть похожие — сначала показываем их, а не клавиатуру.
                    autofocus: _similar.isEmpty,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: 'Найти продукт на складе',
                      suffixIcon: kSaasMode && !isWindowsApp
                          ? IconButton(
                              tooltip: 'Сканировать код камерой',
                              icon: const Icon(Icons.qr_code_scanner),
                              onPressed: () async {
                                final code = await showCameraScanner(context, title: 'Код на упаковке');
                                if (code != null) await _scan(code);
                              },
                            )
                          : null,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                ListTile(
                  key: const Key('stock-pick-new'),
                  minTileHeight: 56,
                  leading: Icon(Icons.add_circle_outline, color: AppColors.accent),
                  title: const Text('Новый продукт на склад'),
                  subtitle: Text(q.trim().isEmpty ? 'Если его ещё нет — заведите прямо здесь' : '«${q.trim()}»'),
                  onTap: _create,
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView(
                    children: [
                      if (similar.isNotEmpty) ...[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
                          child: Text('Похоже на «${widget.forName.trim()}»', style: head),
                        ),
                        for (final i in similar) _tile(i),
                        if (shown.isNotEmpty)
                          Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 2), child: Text('Остальной склад', style: head)),
                      ],
                      if (shown.isEmpty && similar.isEmpty)
                        Padding(
                          padding: const EdgeInsets.all(28),
                          child: Text(
                              widget.items.isEmpty ? 'На складе пока ничего нет' : 'Ничего не нашлось — заведите новый продукт',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: AppColors.textMuted)),
                        ),
                      for (final i in shown) _tile(i),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Новый продукт склада: название, в чём ведём остаток, сколько уже есть и
/// почём закупили. Сразу записывает на склад и возвращает продукт.
Future<InventoryItem?> showNewProduct(
  BuildContext context, {
  String name = '',
  String gtin = '',
  List<InventoryItem> items = const [],
  FirestoreService? service,
}) =>
    showDialog<InventoryItem>(
      context: context,
      builder: (_) => _NewProductDialog(name: name, gtin: gtin, items: items, fs: service ?? FirestoreService()),
    );

class _NewProductDialog extends StatefulWidget {
  final String name;
  final String gtin;
  final List<InventoryItem> items;
  final FirestoreService fs;
  const _NewProductDialog({required this.name, required this.gtin, required this.items, required this.fs});

  @override
  State<_NewProductDialog> createState() => _NewProductDialogState();
}

class _NewProductDialogState extends State<_NewProductDialog> {
  late final _name = TextEditingController(text: widget.name.trim());
  late final _category = TextEditingController(text: _guessCategory());
  final _qty = TextEditingController();
  final _cost = TextEditingController();
  late InventoryUnit _unit = _guessUnit();
  String? _nameError, _qtyError, _costError, _error;
  bool _saving = false;

  /// Категория — как у самого похожего продукта, чтобы склад не расползался.
  String _guessCategory() {
    final like = suggestStock(widget.name, widget.items, limit: 1);
    return like.isNotEmpty ? like.first.category : '';
  }

  /// Штрихкод или объём бутылки в названии — считаем штуками, иначе кг.
  InventoryUnit _guessUnit() {
    final pack = PackSize.fromName(widget.name);
    if (widget.gtin.isNotEmpty || pack != null) return InventoryUnit.pcs;
    final like = suggestStock(widget.name, widget.items, limit: 1);
    return like.isNotEmpty ? like.first.unit : InventoryUnit.kg;
  }

  @override
  void dispose() {
    for (final c in [_name, _category, _qty, _cost]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final qty = parsePrice(_qty.text), cost = parsePrice(_cost.text);
    setState(() {
      _error = null;
      _nameError = _name.text.trim().isEmpty ? 'Укажите название' : null;
      _qtyError = qty == null ? 'Только число' : null;
      _costError = cost == null ? 'Только число, например 120 или 99,50' : null;
    });
    if (_nameError != null || qty == null || cost == null) return;
    setState(() => _saving = true);
    try {
      final made = await widget.fs.createStockItem(
        InventoryItem(
          id: '',
          name: _name.text.trim(),
          category: _category.text.trim(),
          unit: _unit,
          quantity: qty,
          costPrice: cost,
          gtin: widget.gtin,
        ),
        employeeName: Pd.actorName,
      );
      if (mounted) Navigator.pop(context, made);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final categories = {
      for (final i in widget.items)
        if (i.category.trim().isNotEmpty) i.category.trim(),
    }.toList()
      ..sort();
    return AlertDialog(
      scrollable: true,
      title: const Text('Новый продукт на склад'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.gtin.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text('Код ${widget.gtin} запомнится: дальше продукт найдётся сканером.',
                    style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              ),
            TextField(
              key: const Key('new-product-name'),
              controller: _name,
              autofocus: _name.text.isEmpty,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: 'Название', hintText: 'Картофель', errorText: _nameError),
            ),
            const SizedBox(height: 14),
            Text('В чём ведём остаток', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            const SizedBox(height: 6),
            ChoiceBar<InventoryUnit>(
              items: [
                for (final u in const [
                  InventoryUnit.pcs, InventoryUnit.kg, InventoryUnit.g, InventoryUnit.l, InventoryUnit.ml,
                ])
                  ChoiceBarItem(u, u.label),
              ],
              value: _unit,
              onChanged: (u) => setState(() => _unit = u),
            ),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('new-product-qty'),
                    controller: _qty,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: 'Сейчас есть, ${_unit.label}', errorText: _qtyError, errorMaxLines: 2),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const Key('new-product-cost'),
                    controller: _cost,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(
                        labelText: 'Закупка, ₽/${_unit.priceUnit.label}', errorText: _costError, errorMaxLines: 3),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Autocomplete<String>(
              initialValue: TextEditingValue(text: _category.text),
              optionsBuilder: (v) => categories.where((c) => c != v.text && c.toLowerCase().contains(v.text.trim().toLowerCase())),
              onSelected: (v) => _category.text = v,
              fieldViewBuilder: (_, ctrl, focus, __) => TextField(
                controller: ctrl,
                focusNode: focus,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(labelText: 'Категория склада', hintText: 'Бакалея, Бар, Молочное…'),
                onChanged: (v) => _category.text = v,
              ),
            ),
            const SizedBox(height: 8),
            Text('Количество и цену можно не заполнять — они придут с первой поставкой.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            if (_error != null)
              Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error!, style: TextStyle(color: AppColors.danger))),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _saving ? null : _save, child: Text(_saving ? 'Создаю…' : 'Создать')),
      ],
    );
  }
}
