import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/recipe_math.dart';
import '../../utils/table_label.dart';
import '../../utils/tech_card_guess.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/recipe_editor.dart';
import '../../widgets/data_wait.dart';

/// Фудкост выше этого — повод посмотреть цену (тот же порог по умолчанию,
/// что у фудкост-сторожа на сервере).
const kFoodcostLimit = 35.0;

/// Склад → «Техкарты»: каждое блюдо меню и что оно списывает со склада при
/// продаже. Сверху — сколько меню уже считается и что касса может привязать
/// сама; у блюда — себестоимость, фудкост, на сколько хватит и ошибки.
class RecipesTab extends StatefulWidget {
  const RecipesTab({super.key});

  @override
  State<RecipesTab> createState() => _RecipesTabState();
}

enum _Filter { all, missing, problems, noCost, high, short }

/// Блюдо со всем, что посчитано по складу, — считаем один раз на показ.
class _Row {
  final MenuItem dish;
  final List<MenuItemComponent> lines;
  final List<String> problems;
  final double? cost, foodcost;
  final int? left;
  final TechCardGuess? guess;

  _Row(this.dish, Map<String, InventoryItem> stock)
      : lines = dish.linesFor(stock),
        problems = _problemsOf(dish, stock),
        cost = dish.costPrice(stock),
        foodcost = dish.foodCostPercent(stock),
        left = portionsAvailable(dish, stock),
        guess = dish.linesFor(stock).isEmpty && !dish.bareLink ? TechCardGuess.of(dish, stock.values) : null;

  bool get ready => lines.isNotEmpty;

  /// Продукт привязан, а количество не вписано: у штучного это одна штука,
  /// у остальных склад стоит на месте — говорим.
  static List<String> _problemsOf(MenuItem m, Map<String, InventoryItem> stock) => recipeProblems(
      m.isComposite
          ? m.components
          : m.bareLink && m.linesFor(stock).isEmpty
              ? [MenuItemComponent(inventoryItemId: m.inventoryItemId, weight: 0, weightUnit: m.weightUnit)]
              : m.linesFor(stock),
      stock);

  bool fits(_Filter f) => switch (f) {
        _Filter.all => true,
        _Filter.missing => !ready,
        _Filter.problems => problems.isNotEmpty,
        _Filter.noCost => ready && problems.isEmpty && cost == null,
        _Filter.high => (foodcost ?? 0).round() > kFoodcostLimit,
        _Filter.short => ready && left == 0,
      };
}

class _RecipesTabState extends State<RecipesTab> {
  final _fs = FirestoreService();
  late final Stream<List<MenuCategory>> _cats = _fs.categoriesStream();
  late final Stream<List<MenuItem>> _menu = _fs.menuItemsStream();
  late final Stream<List<InventoryItem>> _stock = _fs.inventoryItemsStream();
  var _filter = _Filter.all;
  String _q = '';

  static const _labels = {
    _Filter.all: 'Все',
    _Filter.missing: 'Без техкарты',
    _Filter.problems: 'С ошибками',
    _Filter.noCost: 'Нет цены закупки',
    _Filter.high: 'Фудкост выше 35 %',
    _Filter.short: 'Не хватает продуктов',
  };

  @override
  Widget build(BuildContext context) => StreamBuilder<List<MenuCategory>>(
        stream: _cats,
        builder: (context, cats) => StreamBuilder<List<MenuItem>>(
          stream: _menu,
          builder: (context, menu) => StreamBuilder<List<InventoryItem>>(
            stream: _stock,
            builder: (context, stock) {
              if (!menu.hasData || !stock.hasData) return DataWait(menu.error ?? stock.error);
              return _body(cats.data ?? const [], menu.data!, stock.data!);
            },
          ),
        ),
      );

  // Посчитанное — пока меню и склад те же: буква в поиске не пересчитывает всё.
  Object? _forMenu, _forStock;
  List<_Row> _rows = const [];

  Widget _body(List<MenuCategory> cats, List<MenuItem> items, List<InventoryItem> all) {
    final stock = {for (final i in all) if (!i.ware) i.id: i};
    if (items.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text('В меню пока нет позиций. Добавьте их в Админ → «Меню», и здесь появятся их техкарты.',
              textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
        ),
      );
    }
    if (!identical(_forMenu, items) || !identical(_forStock, all)) {
      _forMenu = items;
      _forStock = all;
      _rows = [for (final m in items) _Row(m, stock)];
    }
    final rows = _rows;
    final counts = {for (final f in _Filter.values) f: rows.where((r) => r.fits(f)).length};
    // Последнее такое блюдо исправили — фильтр возвращается ко всем сам.
    final filter = counts[_filter] == 0 ? _Filter.all : _filter;
    final names = {for (final c in cats) c.id: c.name};
    final searching = _q.trim().isNotEmpty;
    // Ищем блюдо, раздел или продукт из техкарты («молоко» — все с молоком).
    final shown = [
      for (final r in rows)
        if (searching
            ? searchMatches(_q, [
                r.dish.name,
                names[r.dish.categoryId] ?? '',
                for (final l in r.dish.components) stock[l.inventoryItemId]?.name ?? '',
                stock[r.dish.inventoryItemId]?.name ?? '',
              ])
            : r.fits(filter))
          r,
    ];
    final order = [
      for (final c in cats) c.id,
      ...{for (final m in items) if (!names.containsKey(m.categoryId)) m.categoryId}
    ];
    final list = <Object>[
      for (final id in order)
        if (shown.any((r) => r.dish.categoryId == id)) ...[
          names[id] ?? 'Без раздела',
          ...shown.where((r) => r.dish.categoryId == id),
        ],
    ];
    final guesses = [for (final r in rows) if (r.guess != null) r.guess!];

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900),
        child: Column(children: [
          ListSearchField(hint: 'Найти блюдо или продукт', onChanged: (v) => setState(() => _q = v)),
          Expanded(
            child: ListView.builder(
              key: const PageStorageKey('tech-cards'),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              itemCount: list.length + 1,
              itemBuilder: (context, i) {
                if (i == 0) {
                  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (!searching) ...[
                      _Overview(rows: rows),
                      if (guesses.isNotEmpty) ...[const SizedBox(height: 10), _guessCard(guesses)],
                      const SizedBox(height: 12),
                      _filters(filter, counts),
                    ],
                    if (searching && shown.isEmpty) SearchNothingFound(query: _q),
                  ]);
                }
                final x = list[i - 1];
                if (x is String) {
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
                    child: Text(x.toUpperCase(),
                        style: TextStyle(
                            color: AppColors.textMuted, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 1.1)),
                  );
                }
                return _DishCard(row: x as _Row, stock: stock, onTap: () => _edit(x.dish, stock));
              },
            ),
          ),
        ]),
      ),
    );
  }

  Widget _filters(_Filter current, Map<_Filter, int> counts) => SizedBox(
        height: 44,
        child: ListView(
          scrollDirection: Axis.horizontal,
          children: [
            for (final f in _Filter.values)
              if (f == _Filter.all || counts[f]! > 0)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    showCheckmark: false,
                    label: Text('${_labels[f]} · ${counts[f]}'),
                    selected: current == f,
                    onSelected: (_) => setState(() => _filter = f),
                  ),
                ),
          ],
        ),
      );

  Widget _guessCard(List<TechCardGuess> all) {
    final n = all.length;
    return Material(
      color: AppColors.wash(AppColors.brass, 0.12),
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16), side: BorderSide(color: AppColors.wash(AppColors.brass, 0.4))),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _linkAll(all),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          child: Row(children: [
            Icon(Icons.auto_awesome, color: AppColors.brass, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Готовые товары: касса узнала $n', style: const TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(all.map((g) => g.dish.name).take(3).join(', ') + (n > 3 ? ' и ещё ${n - 3}' : ''),
                    maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              ]),
            ),
            const SizedBox(width: 8),
            Text('Привязать', style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w700)),
          ]),
        ),
      ),
    );
  }

  Future<void> _linkAll(List<TechCardGuess> all) async {
    final chosen = await showModalBottomSheet<List<TechCardGuess>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _GuessSheet(all),
    );
    if (chosen == null || chosen.isEmpty) return;
    var done = 0;
    String? error;
    for (final g in chosen) {
      try {
        await FirestoreService.settled(_fs.updateMenuItemRecipe(g.dish.id, [g.line], 1));
        done++;
      } catch (e) {
        error = humanError(e, lower: true);
      }
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(error == null
            ? 'Готово: $done ${pluralRu(done, 'товар списывается', 'товара списываются', 'товаров списываются')} со склада'
            : 'Привязано $done из ${chosen.length}: $error')));
  }

  Future<void> _edit(MenuItem m, Map<String, InventoryItem> stock) async {
    final r = await openRecipeEditor(
      context,
      title: m.name,
      lines: m.isComposite ? m.components : m.linesFor(stock),
      portions: m.isComposite ? m.recipePortions : 1,
      price: m.price,
      dishId: m.id,
    );
    if (r == null) return;
    String text;
    try {
      await FirestoreService.settled(_fs.updateMenuItemRecipe(m.id, r.lines, r.portions));
      text = r.lines.isEmpty ? '«${m.name}» больше не списывает склад' : 'Техкарта «${m.name}» сохранена';
    } catch (e) {
      text = 'Техкарта не сохранена: ${humanError(e, lower: true)}';
    }
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

/// Цвет фудкоста: до 30 % — хорошо, до порога — терпимо, выше — смотреть цену.
Color foodcostColor(double fc) =>
    fc.round() <= 30 ? AppColors.success : (fc.round() <= kFoodcostLimit ? AppColors.brass : AppColors.danger);

/// Сколько меню уже считается и средний фудкост.
class _Overview extends StatelessWidget {
  final List<_Row> rows;
  const _Overview({required this.rows});

  @override
  Widget build(BuildContext context) {
    final ready = rows.where((r) => r.ready).length, all = rows.length;
    final priced = [for (final r in rows) if (r.foodcost != null) r];
    final cost = priced.fold(0.0, (a, r) => a + r.cost!), price = priced.fold(0.0, (a, r) => a + r.dish.price);
    final fc = price > 0 ? cost / price * 100 : null;
    final full = ready == all;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Списываются со склада', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              const SizedBox(height: 2),
              Text.rich(TextSpan(children: [
                TextSpan(text: '$ready', style: const TextStyle(fontSize: 34, fontWeight: FontWeight.w700, height: 1.1)),
                TextSpan(text: ' из $all', style: TextStyle(fontSize: 18, color: AppColors.textMuted)),
              ])),
            ]),
          ),
          if (fc != null)
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text('Фудкост меню', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              const SizedBox(height: 2),
              Text('${fc.toStringAsFixed(0)} %',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700, color: foodcostColor(fc))),
            ]),
        ]),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: all == 0 ? 0 : ready / all,
            minHeight: 8,
            backgroundColor: AppColors.surfaceElevated,
            color: full ? AppColors.success : AppColors.brass,
          ),
        ),
        const SizedBox(height: 10),
        Text(
          full
              ? 'Всё меню считается: продукты уходят со склада сами, себестоимость видна по каждому блюду.'
              : 'Техкарта — из чего состоит блюдо. Составьте её один раз: чек закрыли — продукты списались, '
                  'себестоимость и фудкост посчитаны.',
          style: TextStyle(fontSize: 13, height: 1.4, color: AppColors.textMuted),
        ),
      ]),
    );
  }
}

class _DishCard extends StatelessWidget {
  final _Row row;
  final Map<String, InventoryItem> stock;
  final VoidCallback onTap;
  const _DishCard({required this.row, required this.stock, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final m = row.dish;
    final muted = TextStyle(fontSize: 13, color: AppColors.textMuted);
    final String what;
    if (m.isComposite && m.components.length > 1) {
      final k = m.components.length;
      what = '$k ${pluralRu(k, 'продукт', 'продукта', 'продуктов')}'
          '${m.recipePortions > 1 ? ' на ${m.recipePortions} ${pluralRu(m.recipePortions, 'порцию', 'порции', 'порций')}' : ''}';
    } else if (row.ready) {
      final l = row.lines.first;
      what = '${stock[l.inventoryItemId]?.name ?? '—'} · ${l.weightUnit.formatWithLabel(l.weight)}';
    } else {
      what = row.guess == null ? 'Склад не списывает' : 'Похоже на «${row.guess!.product.name}»';
    }
    final n = row.left;
    final bad = row.problems.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: bad ? AppColors.wash(AppColors.danger, 0.6) : AppColors.border),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              _Avatar(dish: m, faded: !row.ready),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(m.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(what, style: muted),
                  if (row.ready && n != null)
                    Text(
                      n > 0
                          ? 'хватит на $n ${pluralRu(n, 'порцию', 'порции', 'порций')}'
                          : 'не хватает продуктов на порцию',
                      style: muted.copyWith(color: n > 0 ? null : AppColors.warning),
                    ),
                  for (final p in row.problems) Text(p, style: TextStyle(fontSize: 13, color: AppColors.danger)),
                ]),
              ),
              const SizedBox(width: 10),
              if (!row.ready)
                Text(bad ? 'Исправить' : 'Составить',
                    style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w600))
              else
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text(row.cost == null ? 'нет цены' : rub(row.cost!),
                      style: TextStyle(
                          fontSize: row.cost == null ? 13 : 16,
                          fontWeight: FontWeight.w700,
                          color: row.cost == null ? AppColors.textMuted : null)),
                  if (row.foodcost != null) ...[
                    const SizedBox(height: 4),
                    _Pill('${row.foodcost!.toStringAsFixed(0)} %', foodcostColor(row.foodcost!)),
                  ],
                ]),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final String text;
  final Color color;
  const _Pill(this.text, this.color);

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: AppColors.wash(color, 0.14), borderRadius: BorderRadius.circular(8)),
        child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: color)),
      );
}

class _Avatar extends StatelessWidget {
  final MenuItem dish;
  final bool faded;
  const _Avatar({required this.dish, required this.faded});

  @override
  Widget build(BuildContext context) {
    final letter = Container(
      color: faded ? AppColors.surfaceElevated : AppColors.wash(AppColors.brass, 0.18),
      alignment: Alignment.center,
      child: Text(dish.name.trim().isEmpty ? '·' : dish.name.trim().characters.first.toUpperCase(),
          textScaler: TextScaler.noScaling,
          style: TextStyle(
              fontSize: 18, fontWeight: FontWeight.w700, color: faded ? AppColors.textMuted : AppColors.brass)),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: 46,
        height: 46,
        child: dish.imageUrl.isEmpty
            ? letter
            : CachedNetworkImage(
                imageUrl: dish.imageUrl,
                fit: BoxFit.cover,
                memCacheWidth: 140,
                placeholder: (c, u) => letter,
                errorWidget: (c, u, e) => letter),
      ),
    );
  }
}

/// Проверить пары «блюдо — товар на складе» перед привязкой.
class _GuessSheet extends StatefulWidget {
  final List<TechCardGuess> all;
  const _GuessSheet(this.all);

  @override
  State<_GuessSheet> createState() => _GuessSheetState();
}

class _GuessSheetState extends State<_GuessSheet> {
  late final Set<String> _on = {for (final g in widget.all) g.dish.id};

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text('Привязать готовые товары', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text('Продали — со склада уйдёт указанное количество. Снимите галочку, если товар не тот.',
                style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
            const SizedBox(height: 8),
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final g in widget.all)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _on.contains(g.dish.id),
                    onChanged: (v) => setState(() => v! ? _on.add(g.dish.id) : _on.remove(g.dish.id)),
                    title: Text(g.dish.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text('${g.product.name} · ${g.line.weightUnit.formatWithLabel(g.line.weight)}'),
                  ),
              ]),
            ),
            const SizedBox(height: 10),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: _on.isEmpty
                  ? null
                  : () => Navigator.pop(context, [for (final g in widget.all) if (_on.contains(g.dish.id)) g]),
              child: Text('Привязать ${_on.length}'),
            ),
          ]),
        ),
      );
}
