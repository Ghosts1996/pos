import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../services/firestore_service.dart';
import '../theme/app_colors.dart';
import '../utils/money.dart';
import '../build_info.dart';
import 'cost_price.dart';
import 'list_search_field.dart';
import 'stock_picker.dart';
import '../utils/recipe_math.dart';
import '../utils/parse.dart';

/// Что вернул редактор рецепта: строки и на сколько порций (для блюда) или
/// сколько выходит (для заготовки, в её единицах).
class RecipeDraft {
  final List<MenuItemComponent> lines;
  final int portions;
  final double output;
  const RecipeDraft({required this.lines, this.portions = 1, this.output = 0});
}

/// Рецепт (техкарта) блюда или заготовки на весь экран: продукты склада,
/// нетто, отход, выход. Снизу — себестоимость, фудкост и сколько порций
/// хватит по остаткам. [prepared] — редактируем рецепт заготовки.
Future<RecipeDraft?> openRecipeEditor(
  BuildContext context, {
  required String title,
  required List<MenuItemComponent> lines,
  int portions = 1,
  double price = 0,
  InventoryItem? prepared,
  String dishId = '',
}) =>
    Navigator.of(context).push<RecipeDraft>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _RecipeEditor(title: title, lines: lines, portions: portions, price: price, prepared: prepared, dishId: dishId),
    ));

class _RecipeEditor extends StatefulWidget {
  final String title;
  final List<MenuItemComponent> lines;
  final int portions;
  final double price;
  final InventoryItem? prepared;

  /// Блюдо, чью техкарту правят, — себя в «Скопировать» не предлагаем.
  final String dishId;
  const _RecipeEditor(
      {required this.title, required this.lines, required this.portions, required this.price, this.prepared, this.dishId = ''});

  @override
  State<_RecipeEditor> createState() => _RecipeEditorState();
}

class _RecipeEditorState extends State<_RecipeEditor> {
  final _fs = FirestoreService();
  late final Stream<List<InventoryItem>> _stockStream = _fs.inventoryItemsStream();
  late final List<MenuItemComponent> _lines = List.of(widget.lines);
  late final _yieldCtrl = TextEditingController(
      text: widget.prepared != null
          ? (widget.prepared!.recipeOutput > 0 ? exactText(widget.prepared!.recipeOutput) : '')
          : '${widget.portions < 1 ? 1 : widget.portions}');

  bool get _isPrepared => widget.prepared != null;

  int get _portions => _isPrepared ? 1 : (parseNumber(_yieldCtrl.text) ?? 1).round().clamp(1, 10000);
  bool get _portionsOk {
    if (_yieldCtrl.text.trim().isEmpty) return true;
    final n = parseNumber(_yieldCtrl.text);
    return n != null && n >= 1 && n == n.roundToDouble();
  }

  double get _output => parseNumber(_yieldCtrl.text.trim().replaceAll(',', '.')) ?? 0;

  @override
  void dispose() {
    _yieldCtrl.dispose();
    super.dispose();
  }

  void _save() {
    if (_isPrepared && _lines.isNotEmpty && _output <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Укажите, сколько ${widget.prepared!.unit.label} выходит по техкарте')));
      return;
    }
    // «2,5 порции» раньше молча становилось одной: блюдо списывало продуктов
    // в два с половиной раза больше.
    if (!_isPrepared && !_portionsOk) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('На сколько порций техкарта — целое число: 1, 2, 10')));
      return;
    }
    Navigator.of(context).pop(RecipeDraft(lines: List.of(_lines), portions: _portions, output: _output));
  }

  late final String _was = _sign();
  String _sign() => '${_yieldCtrl.text.trim()}|${[for (final c in _lines) c.toMap()]}';

  @override
  void initState() {
    super.initState();
    _was; // что было при открытии
  }

  Future<void> _leave() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Выйти без сохранения?'),
        content: const Text('Изменения в техкарте пропадут.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Выйти')),
          FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Остаться')),
        ],
      ),
    );
    if (go == true && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: _sign() == _was,
        onPopInvokedWithResult: (did, _) {
          if (!did) _leave();
        },
        child: StreamBuilder<List<InventoryItem>>(
          stream: _stockStream,
          builder: (context, snap) {
            final all = snap.data;
            final stock = {for (final i in all ?? const <InventoryItem>[]) i.id: i};
            return Scaffold(
              appBar: AppBar(
                title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  Text(_isPrepared ? 'Техкарта заготовки' : 'Техкарта',
                      style: TextStyle(fontSize: 13, color: AppColors.textMuted, fontWeight: FontWeight.w400)),
                ]),
                actions: [
                  if (!_isPrepared && _lines.isNotEmpty)
                    IconButton(
                        tooltip: 'Скопировать из другого блюда',
                        icon: const Icon(Icons.copy_all_outlined),
                        onPressed: () => _copyFrom(stock)),
                ],
              ),
              bottomNavigationBar: _bottomBar(stock),
              body: all == null
                  ? const Center(child: CircularProgressIndicator())
                  : Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: ListView(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
                          children: _lines.isEmpty ? _empty(all, stock) : _filled(all, stock),
                        ),
                      ),
                    ),
            );
          },
        ),
      );

  List<Widget> _empty(List<InventoryItem> all, Map<String, InventoryItem> stock) => [
        const SizedBox(height: 28),
        Icon(Icons.restaurant_menu_rounded, size: 44, color: AppColors.brass),
        const SizedBox(height: 16),
        Text(_isPrepared ? 'Из чего готовите?' : 'Из чего состоит блюдо?',
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text(
          _isPrepared
              ? 'Добавьте продукты с количеством на весь выход — касса посчитает цену заготовки.'
              : 'Добавьте продукты и сколько их идёт. Продали блюдо — они спишутся со склада, '
                  'а касса покажет себестоимость и прибыль.',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppColors.textMuted, height: 1.4),
        ),
        const SizedBox(height: 24),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          onPressed: () => _editLine(all, null),
          icon: const Icon(Icons.add),
          label: const Text('Добавить продукт'),
        ),
        if (!_isPrepared) ...[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: () => _copyFrom(stock),
            icon: const Icon(Icons.copy_all_outlined),
            label: const Text('Скопировать из другого блюда'),
          ),
        ],
      ];

  List<Widget> _filled(List<InventoryItem> all, Map<String, InventoryItem> stock) {
    final costs = [for (final c in _lines) _lineCost(c, stock)];
    final total = costs.fold(0.0, (a, c) => a + (c ?? 0));
    final noCost = missingCostItems(_lines, stock);
    return [
      _yieldField(),
      const SizedBox(height: 18),
      Text('ПРОДУКТЫ · ${_lines.length}',
          style: TextStyle(color: AppColors.textMuted, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.1)),
      const SizedBox(height: 8),
      for (var i = 0; i < _lines.length; i++) _lineTile(i, stock, all, costs[i], total),
      const SizedBox(height: 2),
      OutlinedButton.icon(
        style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
        onPressed: () => _editLine(all, null),
        icon: const Icon(Icons.add),
        label: const Text('Добавить продукт'),
      ),
      if (noCost.isNotEmpty) ...[
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
              color: AppColors.wash(AppColors.warning, 0.12), borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Чтобы посчитать себестоимость, укажите цену закупки:'),
            const SizedBox(height: 6),
            Wrap(spacing: 8, children: [
              for (final i in noCost)
                ActionChip(
                  avatar: const Icon(Icons.edit_outlined, size: 16),
                  label: Text(i.name),
                  tooltip: 'Указать цену закупки',
                  onPressed: () => showCostPriceDialog(context, i, service: _fs),
                ),
            ]),
          ]),
        ),
      ],
      const SizedBox(height: 16),
      Text(
        _isPrepared
            ? (widget.prepared!.expandsOnSale
                ? 'Заготовка «под заказ»: её не готовят заранее. Когда продаётся блюдо с ней, '
                    'со склада спишутся эти продукты — в доле от выхода техкарты.'
                : 'Заготовку готовят заранее кнопкой «Приготовить» в её карточке: продукты спишутся, '
                    'заготовка придёт на склад. Блюда, в техкарте которых она есть, списывают уже её. '
                    'Готовите сразу под заказ — включите «Готовим под заказ» в карточке.')
            : 'Нетто — сколько продукта идёт в блюдо. Отход — сколько теряется при очистке и разделке: '
                'со склада спишется брутто. Не знаете отход — оставьте 0 и пишите вес брутто.',
        style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.4),
      ),
    ];
  }

  Widget _yieldField() {
    final unit = widget.prepared?.unit;
    final field = TextField(
      key: const ValueKey('recipe-yield'),
      controller: _yieldCtrl,
      keyboardType: TextInputType.numberWithOptions(decimal: _isPrepared),
      textAlign: _isPrepared ? TextAlign.start : TextAlign.center,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(
        labelText: _isPrepared ? 'Выход по техкарте, ${unit!.label}' : null,
        helperText: _isPrepared ? 'Сколько заготовки получается из продуктов ниже' : null,
      ),
    );
    if (_isPrepared) return field;
    void step(int d) => setState(() => _yieldCtrl.text = '${(_portions + d).clamp(1, 10000)}');
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 10, 10),
      decoration: BoxDecoration(
          color: AppColors.surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.border)),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('На сколько порций', style: TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text(_portions > 1 ? 'количества ниже — на все $_portions' : 'готовите сразу много — впишите, сколько выходит',
                style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
          ]),
        ),
        IconButton(
            tooltip: 'Меньше порций',
            onPressed: _portions > 1 ? () => step(-1) : null,
            icon: const Icon(Icons.remove_circle_outline)),
        SizedBox(width: 64, child: field),
        IconButton(
            tooltip: 'Больше порций', onPressed: () => step(1), icon: const Icon(Icons.add_circle_outline)),
      ]),
    );
  }

  /// Сколько стоит строка на весь рецепт; null — цены продукта нет.
  double? _lineCost(MenuItemComponent c, Map<String, InventoryItem> stock) =>
      MenuItem(id: '', categoryId: '', name: '', price: 0, components: [c]).costPrice(stock);

  Widget _lineTile(int i, Map<String, InventoryItem> stock, List<InventoryItem> all, double? cost, double total) {
    final c = _lines[i];
    final inv = stock[c.inventoryItemId];
    final problems = recipeProblems([c], stock);
    final muted = TextStyle(fontSize: 13, color: AppColors.textMuted);
    final share = cost == null || total <= 0 ? 0.0 : cost / total;
    final parts = <String>[
      if (c.lossPercent > 0)
        'отход ${percentText(c.lossPercent)} % — спишется ${c.weightUnit.formatWithLabel(c.grossWeight)}',
      if (!_isPrepared && _portions > 1) 'на порцию ${c.weightUnit.formatWithLabel(c.grossWeight / _portions)}',
    ];
    final byRecipe = inv != null && inv.isPrepared && (inv.expandsOnSale || inv.costPrice <= 0);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: problems.isEmpty ? AppColors.border : AppColors.wash(AppColors.danger, 0.6)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _editLine(all, i),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 4, 8),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const SizedBox(height: 4),
                    Text(inv?.name ?? 'Продукт удалён со склада',
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                    if (parts.isNotEmpty) Text(parts.join(' · '), style: muted),
                    for (final p in problems) Text(p, style: TextStyle(color: AppColors.danger, fontSize: 13)),
                    if (byRecipe)
                      Text('цена — по техкарте заготовки', style: muted)
                    else if (inv != null)
                      Transform.translate(
                        offset: const Offset(-8, 0),
                        child: CostPriceButton(item: inv, onTap: () => showCostPriceDialog(context, inv, service: _fs)),
                      ),
                  ]),
                ),
                const SizedBox(width: 8),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Text(c.weightUnit.formatWithLabel(c.weight),
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    if (cost != null) Text(rub(cost / (_isPrepared ? 1 : _portions)), style: muted),
                  ]),
                ),
                IconButton(
                  tooltip: 'Убрать из техкарты',
                  icon: Icon(Icons.close_rounded, size: 20, color: AppColors.textMuted),
                  onPressed: () => _remove(i, inv?.name ?? 'Продукт'),
                ),
              ]),
            ),
            // Доля продукта в себестоимости: видно, что делает блюдо дорогим.
            if (_lines.length > 1 && share > 0)
              Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                    widthFactor: share.clamp(0.02, 1.0), child: Container(height: 3, color: AppColors.brass)),
              ),
          ]),
        ),
      ),
    );
  }

  void _remove(int i, String name) {
    final line = _lines[i];
    setState(() => _lines.removeAt(i));
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text('«$name» убран'),
        action: SnackBarAction(
            label: 'Вернуть',
            onPressed: () {
              if (mounted) setState(() => _lines.insert(i.clamp(0, _lines.length), line));
            }),
      ));
  }

  /// Итог и «Сохранить» — всегда на виду.
  Widget _bottomBar(Map<String, InventoryItem> stock) {
    final facts = <(String, String, Color?)>[];
    String? warn;
    if (_lines.isNotEmpty && stock.isNotEmpty) {
      if (_isPrepared) {
        final draft = widget.prepared!.copyWith(recipe: _lines, recipeOutput: _output);
        final cost = _output > 0 ? preparedCostPrice(draft, stock) : null;
        if (cost != null) facts.add(('Себестоимость', '${rub(cost)} за ${draft.unit.priceUnit.label}', null));
      } else {
        final dish = MenuItem(
            id: '', categoryId: '', name: '', price: widget.price, components: _lines, recipePortions: _portions);
        final cost = dish.costPrice(stock);
        if (cost != null) {
          facts.add(('Себестоимость', rub(cost), null));
          if (widget.price > 0) {
            final fc = cost / widget.price * 100;
            facts
              ..add(('Фудкост', '${fc.toStringAsFixed(0)} %',
                  fc.round() <= 30 ? AppColors.success : (fc.round() <= 35 ? AppColors.brass : AppColors.danger)))
              ..add(('Прибыль', rub(widget.price - cost), widget.price < cost ? AppColors.danger : null));
          }
        }
        final n = portionsAvailable(dish, stock);
        if (n != null && n > 0) facts.add(('Хватит на', '$n', null));
        if (n == 0) warn = 'По остаткам склада не хватает на порцию';
      }
    }
    return Material(
      color: AppColors.surface,
      shape: Border(top: BorderSide(color: AppColors.border)),
      child: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (facts.isNotEmpty) ...[
                  // Четыре числа в ряд: крупный шрифт не должен их перекосить.
                  MediaQuery.withClampedTextScaling(maxScaleFactor: 1.1, child: Row(children: [
                    for (final (label, value, color) in facts)
                      Expanded(
                        child: Column(children: [
                          FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(value,
                                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color))),
                          FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(label, style: TextStyle(fontSize: 12, color: AppColors.textMuted))),
                        ]),
                      ),
                  ])),
                  const SizedBox(height: 10),
                ],
                if (warn != null) ...[
                  Text(warn, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: AppColors.warning)),
                  const SizedBox(height: 8),
                ],
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: _lines.isEmpty && widget.lines.isEmpty ? null : _save,
                  child: const Text('Сохранить'),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  /// Похожее блюдо уже посчитано («классический» → «премиум») — берём его
  /// продукты и правим только отличия.
  Future<void> _copyFrom(Map<String, InventoryItem> stock) async {
    List<MenuItem> dishes;
    try {
      dishes = await _fs.menuItemsStream().first.timeout(const Duration(seconds: 10));
    } catch (_) {
      dishes = const [];
    }
    dishes = [
      for (final m in dishes)
        if (m.id != widget.dishId && m.linesFor(stock).isNotEmpty) m
    ];
    if (!mounted) return;
    if (dishes.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Пока нет других блюд с техкартой — составьте первую')));
      return;
    }
    final m = await showModalBottomSheet<MenuItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _CopySheet(dishes: dishes, stock: stock),
    );
    if (m == null || !mounted) return;
    setState(() {
      _lines
        ..clear()
        ..addAll(m.isComposite ? m.components : m.linesFor(stock));
      _yieldCtrl.text = '${m.isComposite && m.recipePortions > 1 ? m.recipePortions : 1}';
    });
  }

  /// Добавить или изменить строку рецепта.
  Future<void> _editLine(List<InventoryItem> all, int? index) async {
    final cur = index == null ? null : _lines[index];
    final picked = cur == null
        ? await _pickProduct(all)
        : all.where((i) => i.id == cur.inventoryItemId).firstOrNull ?? await _pickProduct(all);
    if (picked == null || !mounted) return;
    final line = await showDialog<MenuItemComponent>(
      context: context,
      builder: (_) => _LineDialog(item: picked, line: cur),
    );
    if (line == null) return;
    setState(() => index == null ? _lines.add(line) : _lines[index] = line);
  }

  /// Выбор продукта склада с поиском; можно сразу завести новый.
  Future<InventoryItem?> _pickProduct(List<InventoryItem> all) {
    final selfId = widget.prepared?.id ?? '';
    final used = {for (final c in _lines) c.inventoryItemId};
    // Нельзя положить в заготовку ту, что сама (через вложенные) содержит её — петля.
    final byId = {for (final i in all) i.id: i};
    final list = all
        .where((i) => i.active && !i.ware && i.id != selfId && (selfId.isEmpty || !kSaasMode || !recipeContains(i, selfId, byId)))
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    return pickStockProduct(context, list, used: used, service: _fs);
  }
}

/// Откуда скопировать техкарту: блюда, у которых она уже есть.
class _CopySheet extends StatefulWidget {
  final List<MenuItem> dishes;
  final Map<String, InventoryItem> stock;
  const _CopySheet({required this.dishes, required this.stock});

  @override
  State<_CopySheet> createState() => _CopySheetState();
}

class _CopySheetState extends State<_CopySheet> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final found = [for (final m in widget.dishes) if (searchMatches(_q, [m.name])) m];
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: Text('Скопировать техкарту', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
        ),
        ListSearchField(hint: 'Найти блюдо', onChanged: (v) => setState(() => _q = v)),
        Flexible(
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.only(bottom: 16), children: [
            for (final m in found)
              ListTile(
                title: Text(m.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                    [for (final l in m.linesFor(widget.stock)) widget.stock[l.inventoryItemId]?.name ?? '—'].join(', '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.pop(context, m),
              ),
          ]),
        ),
      ]),
    );
  }
}

/// Количество продукта в рецепте: нетто, единица (только совместимые со
/// складом) и отход при обработке.
class _LineDialog extends StatefulWidget {
  final InventoryItem item;
  final MenuItemComponent? line;
  const _LineDialog({required this.item, this.line});

  @override
  State<_LineDialog> createState() => _LineDialogState();
}

class _LineDialogState extends State<_LineDialog> {
  late InventoryUnit _unit = _initialUnit();
  late final _amount = TextEditingController(text: widget.line == null ? '' : exactText(widget.line!.weight));
  late final _loss = TextEditingController(
      text: widget.line == null || widget.line!.lossPercent <= 0 ? '' : exactText(widget.line!.lossPercent));
  String _error = '';

  InventoryUnit _initialUnit() {
    final l = widget.line;
    if (l != null && l.weightUnit.compatibleWith(widget.item.unit)) return l.weightUnit;
    // Склад в кг/л — граммовку удобнее писать в г/мл.
    return switch (widget.item.unit) {
      InventoryUnit.kg => InventoryUnit.g,
      InventoryUnit.l => InventoryUnit.ml,
      final u => u,
    };
  }

  @override
  void dispose() {
    _amount.dispose();
    _loss.dispose();
    super.dispose();
  }

  void _ok() {
    final w = parseNumber(_amount.text.trim().replaceAll(',', '.')) ?? 0;
    final loss = parseNumber(_loss.text.trim().replaceAll(',', '.')) ?? 0;
    if (w <= 0) return setState(() => _error = 'Укажите количество больше нуля');
    if (loss < 0 || loss > 95) return setState(() => _error = 'Отход — от 0 до 95 %');
    Navigator.of(context).pop(MenuItemComponent(inventoryItemId: widget.item.id, weight: w, weightUnit: _unit, lossPercent: loss));
  }

  @override
  Widget build(BuildContext context) {
    final w = parseNumber(_amount.text.trim().replaceAll(',', '.')) ?? 0;
    final loss = parseNumber(_loss.text.trim().replaceAll(',', '.')) ?? 0;
    final gross = MenuItemComponent(inventoryItemId: '', weight: w, weightUnit: _unit, lossPercent: loss).grossWeight;
    return AlertDialog(
      scrollable: true,
      title: Text(widget.item.name),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _amount,
                  autofocus: true,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'Сколько идёт в блюдо (нетто)'),
                  onChanged: (_) => setState(() => _error = ''),
                ),
              ),
              const SizedBox(width: 12),
              DropdownButton<InventoryUnit>(
                value: _unit,
                items: [for (final u in widget.item.unit.compatibleUnits) DropdownMenuItem(value: u, child: Text(u.label))],
                onChanged: (u) => setState(() => _unit = u ?? _unit),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _loss,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(
              labelText: 'Отход при обработке, % (необязательно)',
              helperText: 'Очистка, разделка, уварка. Пример: картофель ≈ 20–25 %',
            ),
            onChanged: (_) => setState(() => _error = ''),
          ),
          const SizedBox(height: 12),
          Text(
            w > 0
                ? 'Со склада спишется ${_unit.formatWithLabel(gross)}'
                    '${_unit != widget.item.unit ? ' (= ${widget.item.unit.formatWithLabel(_unit.convertTo(gross, widget.item.unit))})' : ''}'
                : 'На складе: ${widget.item.unit.formatWithLabel(widget.item.quantity)}',
            style: TextStyle(color: AppColors.textMuted, fontSize: 13),
          ),
          if (_error.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_error, style: TextStyle(color: AppColors.danger))),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _ok, child: Text(widget.line == null ? 'Добавить' : 'Готово')),
      ],
    );
  }
}
