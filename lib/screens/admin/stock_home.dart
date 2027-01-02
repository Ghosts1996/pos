import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../models/menu_models.dart';
import '../../services/app_scope.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/recipe_math.dart';
import '../../utils/stock_expiry.dart';
import '../../utils/table_label.dart' show pluralRu;
import '../../widgets/empty_state_card.dart';
import '../../widgets/expiring_stock_banner.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/stock_picker.dart';
import '../../widgets/editor_parts.dart';
import '../../services/egais_service.dart';
import 'chain_transfer_screen.dart';
import '../../widgets/egais_setup_sheet.dart';
import 'egais_stock_screen.dart';
import 'inventory_item_detail_screen.dart';
import 'processing_screen.dart';
import 'marks_screen.dart';
import 'receipts_journal_screen.dart';
import 'supplier_debts_screen.dart';
import 'receiving_screen.dart';
import 'writeoff_screen.dart';
import '../../widgets/data_wait.dart';

/// Что показать в списке.
enum StockFilter {
  all('Все'),
  low('Заканчивается'),
  expiring('Срок годности'),
  minus('В минусе'),
  noCost('Без цены'),
  off('Отключены');

  final String label;
  const StockFilter(this.label);
}

/// «Остатки» (SaaS): сколько лежит и на какую сумму, что требует внимания,
/// крупные действия и понятный список продуктов.
class StockHome extends StatefulWidget {
  final Employee employee;
  final VoidCallback onOrder;

  /// Просроченное и почти просроченное (тесты подменяют).
  final Future<List<(InventoryItem, ExpiringBatch)>> Function()? loadExpiring;
  const StockHome({super.key, required this.employee, required this.onOrder, this.loadExpiring});

  @override
  State<StockHome> createState() => _StockHomeState();
}

class _StockHomeState extends State<StockHome> {
  final _fs = FirestoreService();
  late final Stream<List<InventoryItem>> _stock = _fs.inventoryItemsStream();
  late final Future<List<(InventoryItem, ExpiringBatch)>> _expiring =
      (widget.loadExpiring ?? _fs.expiringStock)().catchError((Object _) => <(InventoryItem, ExpiringBatch)>[]);
  late final Stream<List<MenuItem>> _menu = _fs.menuItemsStream();
  StockFilter _filter = StockFilter.all;
  String _q = '';

  /// Раздел «Посуда»: тот же склад — приход, бой, ревизия, — но не продукты.
  bool _ware = false;

  static bool _shown(InventoryItem i) => !(i.expandsOnSale && i.quantity.abs() < 0.0005);

  Set<StockFilter> _tagsOf(InventoryItem i, Set<String> old) => !i.active
      ? {StockFilter.off}
      : {
          StockFilter.all,
          if (i.isLow) StockFilter.low,
          if (old.contains(i.id)) StockFilter.expiring,
          if (i.quantity < -1e-6) StockFilter.minus,
          if (i.costPrice <= 0 && !i.isPrepared) StockFilter.noCost,
        };

  void _open(InventoryItem i) => _go(InventoryItemDetailScreen(itemId: i.id, employee: widget.employee));
  Future<void> _new(List<InventoryItem> all) async {
    final made = await showNewProduct(context, items: all, service: _fs, ware: _ware);
    if (made != null && mounted) _open(made);
  }

  Future<void> _go(Widget w) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => w));

  @override
  Widget build(BuildContext context) => FutureBuilder<List<(InventoryItem, ExpiringBatch)>>(
        future: _expiring,
        builder: (context, exp) => StreamBuilder<List<InventoryItem>>(
          stream: _stock,
          builder: (context, snap) {
            if (!snap.hasData) return DataWait(snap.error);
            return CenteredBody(maxWidth: 900, child: _list(snap.data!, exp.data ?? const []));
          },
        ),
      );

  Widget _list(List<InventoryItem> every, List<(InventoryItem, ExpiringBatch)> expiring) {
    // Поиск — по всему складу, список — по выбранному разделу.
    final all = _q.trim().isNotEmpty ? every : [for (final i in every) if (i.ware == _ware) i];
    final old = {for (final (i, _) in expiring) i.id};
    final tags = {for (final i in all) i.id: _tagsOf(i, old)};
    final counts = {for (final f in StockFilter.values) f: tags.values.where((t) => t.contains(f)).length};
    // Последний такой продукт исправили — фильтр возвращается ко всем сам.
    final filter = (counts[_filter] ?? 0) == 0 ? StockFilter.all : _filter;
    final searching = _q.trim().isNotEmpty;
    final visible = [
      for (final i in all)
        if (searching ? searchMatches(_q, [i.name, i.category]) : tags[i.id]!.contains(filter)) i,
    ]..sort((a, b) {
        final c = a.category.toLowerCase().compareTo(b.category.toLowerCase());
        if (c != 0) return a.category.isEmpty ? 1 : b.category.isEmpty ? -1 : c;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    // Строки списка: заголовок раздела (String) или продукт.
    final rows = <Object>[];
    for (final (k, i) in visible.indexed) {
      if (k == 0 || visible[k - 1].category != i.category) rows.add(i.category);
      rows.add(i);
    }

    return CustomScrollView(
      key: const PageStorageKey('stock-home'),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        if (!searching) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: ChoiceBar<bool>(
                key: const Key('stock-section'),
                items: const [ChoiceBarItem(false, 'Продукты'), ChoiceBarItem(true, 'Посуда')],
                value: _ware,
                onChanged: (v) => setState(() {
                  _ware = v;
                  _filter = StockFilter.all;
                }),
              ),
            ),
          ),
          SliverToBoxAdapter(child: _Summary(items: [for (final i in all) if (i.active) i], ware: _ware)),
          SliverToBoxAdapter(child: _actions(every)),
          if (!_ware) SliverToBoxAdapter(child: _OrderRow(all: every, menu: _menu, onTap: widget.onOrder)),
        ],
        SliverToBoxAdapter(
          child: Row(children: [
            const SizedBox(width: 4),
            Expanded(child: ListSearchField(hint: _ware ? 'Найти посуду' : 'Найти продукт на складе', onChanged: (v) => setState(() => _q = v))),
            Padding(
              padding: const EdgeInsets.only(top: 6, right: 16),
              child: IconButton.filledTonal(
                key: const Key('stock-new'),
                tooltip: _ware ? 'Новая посуда' : 'Новый продукт',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.add_rounded),
                onPressed: () => _new(every),
              ),
            ),
          ]),
        ),
        if (!searching && all.isNotEmpty)
          SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
              child: Row(children: [
                for (final f in StockFilter.values)
                  if (f == StockFilter.all || counts[f]! > 0)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: Key('stock-f-${f.name}'),
                        showCheckmark: false,
                        avatar: f == StockFilter.all || f == StockFilter.off || f == StockFilter.noCost || filter == f
                            ? null
                            : Icon(Icons.circle, size: 9, color: f == StockFilter.low ? AppColors.warning : AppColors.danger),
                        label: Text('${f.label} · ${counts[f]}'),
                        selected: filter == f,
                        onSelected: (_) => setState(() => _filter = f),
                      ),
                    ),
              ]),
            ),
          ),
        if (!searching && filter == StockFilter.expiring)
          SliverToBoxAdapter(child: ExpiringStockBanner(onOpen: _open, load: () => _expiring)),
        if (all.isEmpty)
          SliverToBoxAdapter(
            child: EmptyStateCard(
              icon: _ware ? Icons.wine_bar_outlined : Icons.inventory_2_outlined,
              title: _ware ? 'Посуды пока нет' : 'На складе пока пусто',
              text: _ware
                  ? 'Добавьте бокалы, тарелки и приборы кнопкой «+». Бой — в «Списание», а раз в месяц сверяйте ревизией.'
                  : 'Отсканируйте первую поставку в «Приходе» или добавьте продукт кнопкой «+».',
            ),
          )
        else if (visible.isEmpty)
          SliverToBoxAdapter(child: SearchNothingFound(query: _q)),
        SliverList.builder(
          itemCount: rows.length,
          itemBuilder: (context, n) {
            final r = rows[n];
            if (r is String) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                child: Text((r.isEmpty ? 'Без категории' : r).toUpperCase(), style: AppFonts.overline),
              );
            }
            final item = r as InventoryItem;
            return _StockRow(
              item: item,
              shown: _shown(item),
              expiring: old.contains(item.id),
              first: rows[n - 1] is String,
              last: n + 1 == rows.length || rows[n + 1] is String,
              onTap: () => _open(item),
            );
          },
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 32)),
      ],
    );
  }

  Widget _actions(List<InventoryItem> all) {
    final tiles = [
      _ActionTile(
        key: const Key('stock-receive'),
        icon: Icons.move_to_inbox_rounded,
        title: 'Приход',
        text: 'Сканером или по накладной',
        main: true,
        onTap: () => _go(const ReceivingScreen()),
      ),
      _ActionTile(
        key: const Key('stock-writeoff'),
        icon: Icons.outbox_rounded,
        title: 'Списание',
        text: _ware ? 'Разбили, потеряли' : 'Порча, бой, персонал',
        onTap: () => _go(WriteOffScreen(employeeName: widget.employee.name, ware: _ware)),
      ),
      _ActionTile(
        key: const Key('stock-count'),
        icon: Icons.fact_check_outlined,
        title: 'Ревизия',
        text: 'Сверить полки с кассой',
        onTap: () => DefaultTabController.maybeOf(context)?.animateTo(2),
      ),
      _ActionTile(
        key: const Key('stock-more'),
        icon: Icons.more_horiz_rounded,
        title: 'Ещё',
        text: 'Журнал поступлений, остатки ЕГАИС',
        onTap: () => _more(all),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: LayoutBuilder(builder: (context, c) {
        final cols = c.maxWidth >= 640 ? 4 : 2;
        return Column(children: [
          for (var i = 0; i < tiles.length; i += cols)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
              child: IntrinsicHeight(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  for (var k = i; k < i + cols; k++) ...[
                    if (k > i) const SizedBox(width: 10),
                    Expanded(child: tiles[k]),
                  ],
                ]),
              ),
            ),
        ]);
      }),
    );
  }

  Future<void> _more(List<InventoryItem> all) async {
    Widget row(BuildContext ctx, String key, IconData icon, String title, String text, VoidCallback run) => ListTile(
          key: Key('stock-more-$key'),
          minTileHeight: 64,
          leading: Icon(icon, color: AppColors.accent),
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text(text, style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
          onTap: () {
            Navigator.pop(ctx);
            run();
          },
        );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (ctx) => SafeArea(
        top: false,
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(4, 0, 4, 12), children: [
          row(ctx, 'new', Icons.add_box_outlined, 'Новый продукт', 'Отсканировать или вписать название', () => _new(all)),
          row(ctx, 'journal', Icons.receipt_long_outlined, 'Журнал поступлений', 'Что пришло, от кого и когда. Исправить ошибку',
              () => _go(const ReceiptsJournalScreen())),
          row(ctx, 'debts', Icons.handshake_outlined, 'Расчёты с поставщиками', 'Кому и сколько должны, что уже оплатили',
              () => _go(const SupplierDebtsScreen())),
          row(ctx, 'marks', Icons.qr_code_2_rounded, 'Маркировка', 'Что отсканировали, в каком чеке и с какой кассы', () => _go(const MarksScreen())),
          row(ctx, 'egais', Icons.liquor_outlined, 'Остатки ЕГАИС',
              activeEgaisService == null ? 'Не подключён. Что нужно для подключения' : 'Склад и торговый зал, справки А и Б, марки, сверка',
              () => activeEgaisService == null ? showEgaisSetup(context) : _go(EgaisStockScreen(service: activeEgaisService))),
          row(ctx, 'cut', Icons.content_cut_rounded, 'Разделка и переработка', 'Из одного сырья — несколько продуктов',
              () => _go(ProcessingScreen(employee: widget.employee))),
          if (AppScope.chainId != null)
            row(ctx, 'move', Icons.swap_horiz_rounded, 'Перемещение', 'В другую точку сети',
                () => _go(ChainTransferScreen(employee: widget.employee))),
        ]),
      ),
    );
  }
}

/// «Что заказать»: сразу видно, сколько продуктов кончается и сколько блюд
/// из-за них не продать.
class _OrderRow extends StatelessWidget {
  final List<InventoryItem> all;
  final Stream<List<MenuItem>> menu;
  final VoidCallback onTap;
  const _OrderRow({required this.all, required this.menu, required this.onTap});

  @override
  Widget build(BuildContext context) => StreamBuilder<List<MenuItem>>(
        stream: menu,
        builder: (context, snap) {
          final stock = {for (final i in all) i.id: i};
          final low = all.where((i) => i.active && i.isLow).length;
          final dishes = (snap.data ?? const <MenuItem>[])
              .where((m) => (m.available || m.stoppedByStock) && shortProduct(m, stock, trackedOnly: true) != null)
              .length;
          final alarm = low > 0 || dishes > 0;
          final text = [
            if (dishes > 0) 'не хватает на $dishes ${pluralRu(dishes, 'блюдо', 'блюда', 'блюд')}',
            if (low > 0) 'заканчивается: $low',
            if (!alarm) 'Касса соберёт список по расходу',
          ].join(' · ');
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Material(
              color: alarm ? AppColors.wash(AppColors.warning, .11) : AppColors.surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
                side: alarm ? BorderSide.none : BorderSide(color: AppColors.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const Key('stock-order'),
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
                  child: Row(children: [
                    Icon(Icons.local_shipping_outlined, size: 26, color: alarm ? AppColors.warning : AppColors.accent),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        const Text('Что заказать', style: TextStyle(fontSize: 16.5, height: 1.2, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 2),
                        Text(text[0].toUpperCase() + text.substring(1),
                            style: TextStyle(fontSize: 13, height: 1.3, color: AppColors.textMuted)),
                      ]),
                    ),
                  ]),
                ),
              ),
            ),
          );
        },
      );
}

/// На какую сумму лежит товар.
class _Summary extends StatelessWidget {
  final List<InventoryItem> items;
  final bool ware;
  const _Summary({required this.items, this.ware = false});

  String _count(int n) =>
      '$n ${ware ? pluralRu(n, 'вид', 'вида', 'видов') : pluralRu(n, 'продукт', 'продукта', 'продуктов')}';

  @override
  Widget build(BuildContext context) {
    final sum = items.fold<double>(0, (s, i) => s + (i.quantity > 0 ? i.costOf(i.quantity, i.unit) : 0));
    final n = items.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(ware ? 'ПОСУДА И ИНВЕНТАРЬ' : 'НА СКЛАДЕ', style: AppFonts.overline),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(sum > 0 ? rub(sum.roundToDouble()) : _count(n),
              key: const Key('stock-sum'), style: AppFonts.display(38)),
        ),
        const SizedBox(height: 2),
        Text(
          sum > 0
              ? '${_count(n)} · по ценам закупки'
              : 'Сумма появится, когда ${ware ? 'у посуды' : 'у продуктов'} будет цена закупки',
          style: TextStyle(color: AppColors.textMuted, fontSize: 13),
        ),
      ]),
    );
  }
}

class _ActionTile extends StatelessWidget {
  final IconData icon;
  final String title, text;
  final bool main;
  final VoidCallback onTap;
  const _ActionTile({super.key, required this.icon, required this.title, required this.text, this.main = false, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = main ? scheme.onPrimary : AppColors.textPrimary;
    return Material(
      color: main ? AppColors.primary : AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: main ? BorderSide.none : BorderSide(color: AppColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 12, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 26, color: main ? fg : AppColors.accent),
            const SizedBox(height: 12),
            Text(title, style: TextStyle(fontSize: 16.5, height: 1.2, fontWeight: FontWeight.w700, color: fg)),
            const SizedBox(height: 2),
            Text(text, style: TextStyle(fontSize: 12.5, height: 1.3, color: main ? fg.withValues(alpha: .82) : AppColors.textMuted)),
          ]),
        ),
      ),
    );
  }
}

/// Продукт в списке: имя и цена слева, остаток крупно справа, снизу —
/// насколько он близок к порогу «мало».
class _StockRow extends StatelessWidget {
  final InventoryItem item;
  final bool shown, expiring, first, last;
  final VoidCallback onTap;
  const _StockRow({
    required this.item,
    required this.shown,
    required this.expiring,
    required this.first,
    required this.last,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final i = item, off = !i.active, minus = i.quantity < -1e-6;
    final tone = off || !shown
        ? AppColors.textMuted
        : minus
            ? AppColors.danger
            : i.isLow
                ? AppColors.warning
                : AppColors.textPrimary;
    final r = Radius.circular(first || last ? 16 : 0);
    final radius = BorderRadius.vertical(top: first ? r : Radius.zero, bottom: last ? r : Radius.zero);
    final value = i.quantity > 0 ? i.costOf(i.quantity, i.unit) : 0.0;
    final sub = [
      if (off) 'отключён',
      if (i.expandsOnSale) 'под заказ: списываются продукты техкарты' else if (i.isPrepared) 'заготовка',
      if (i.costPrice > 0) '${i.costPrice % 1 == 0 ? rub(i.costPrice) : '${numText(i.costPrice)} ₽'}/${i.unit.priceUnit.label}' else if (!i.isPrepared && !off) 'нет цены закупки',
      if (value >= 1) 'на ${rub(value.roundToDouble())}',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Material(
        key: Key('stock-row-${i.id}'),
        color: AppColors.surface,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: last ? null : Border(bottom: BorderSide(color: AppColors.palette.divider)),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 62),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 11, 16, 11),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(i.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600, color: off ? AppColors.textMuted : AppColors.textPrimary)),
                        if (sub.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(sub, style: TextStyle(fontSize: 12.5, height: 1.3, color: AppColors.textMuted)),
                        ],
                        if (expiring) ...[
                          const SizedBox(height: 3),
                          Text('срок годности кончается',
                              style: TextStyle(fontSize: 12.5, height: 1.3, fontWeight: FontWeight.w600, color: AppColors.danger)),
                        ],
                      ]),
                    ),
                    const SizedBox(width: 14),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .36),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(shown ? i.unit.formatWithLabel(i.quantity) : '—',
                            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: tone, fontFeatures: AppFonts.tabular)),
                      ),
                    ),
                  ]),
                  if (i.minQuantity > 0 && !off && shown) ...[
                    const SizedBox(height: 9),
                    Semantics(
                      label: 'Порог ${i.unit.formatWithLabel(i.minQuantity)}',
                      child: _Level(value: i.quantity / (i.minQuantity * 3), color: minus || i.isLow ? tone : AppColors.success),
                    ),
                  ],
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Полоска запаса: треть — порог «мало», полная — тройной порог и больше.
class _Level extends StatelessWidget {
  final double value;
  final Color color;
  const _Level({required this.value, required this.color});

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(
          value: value.isFinite ? value.clamp(0.0, 1.0) : 0,
          minHeight: 4,
          color: color,
          backgroundColor: AppColors.palette.divider,
        ),
      );
}
