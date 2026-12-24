import 'package:flutter/material.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/empty_state_card.dart';
import '../../build_info.dart';
import 'package:flutter/services.dart';
import '../../models/employee.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import 'inventory_item_detail_screen.dart';
import 'inventory_count_screen.dart';
import 'recipes_tab.dart';
import 'chain_transfer_screen.dart';
import '../../services/app_scope.dart';
import 'processing_screen.dart';
import 'receiving_screen.dart';
import '../../widgets/expiring_stock_banner.dart';
import '../../utils/adaptive.dart';
import '../../services/scanner_service.dart';
import 'stock_scan.dart';
import '../../utils/parse.dart';

/// Склад — отдельный от меню раздел админки. Позиции полностью
/// произвольные (заводит и убирает сам админ) и покрывают что угодно:
/// граммовку табака, литры/мл сиропов и алкоголя, штуки банок пива, угли,
/// расходники и т.д. Три раздела: "Остатки" (справочник + история
/// движений по каждой позиции), "Рецепты" (что списывает каждое блюдо меню)
/// и "Инвентаризация" (периодическая сверка фактических остатков с системными).
class InventoryScreen extends StatelessWidget {
  final Employee employee;
  const InventoryScreen({super.key, required this.employee});

  /// Заказ поставщику: всё, что ниже порога «мало на складе», с количеством
  /// до двойного порога. Текст копируется — отправить поставщику в чат.
  Future<void> _showOrderList(BuildContext context) async {
    final items = await FirestoreService().inventoryItemsStream().first;
    final low = items.where((i) => i.active && i.isLow).toList()..sort((a, b) => a.name.compareTo(b.name));
    if (!context.mounted) return;
    final lines = [
      for (final i in low)
        '${i.name} — ${i.unit.formatWithLabel(i.minQuantity * 2 - i.quantity > i.minQuantity ? i.minQuantity * 2 - i.quantity : i.minQuantity)}',
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Что заказать'),
        content: Text(low.isEmpty
            ? 'Всё в достатке. Позиции попадают сюда, когда остаток опускается до порога «мало на складе».'
            : lines.join('\n')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Закрыть')),
          if (low.isNotEmpty)
            FilledButton.icon(
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('Скопировать'),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: 'Заказ:\n${lines.join('\n')}'));
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('Список скопирован — отправьте поставщику')));
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // SaaS: сканер-«пистолет» (USB/Bluetooth) работает на всём экране склада —
    // отсканировали упаковку, открылся продукт (приход, списание).
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: (code) => openStockByScan(context, employee, code),
      child: DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Склад'),
          actions: [
            if (kSaasMode && !isWindowsApp)
              IconButton(
                key: const Key('stock-scan-camera'),
                tooltip: 'Сканировать код камерой (сканер-«пистолет» работает сам)',
                icon: const Icon(Icons.qr_code_scanner),
                onPressed: () async {
                  final code = await showCameraScanner(context, title: 'Код на упаковке');
                  if (code != null && context.mounted) await openStockByScan(context, employee, code);
                },
              ),
            if (kSaasMode && AppScope.chainId != null)
              IconButton(
                tooltip: 'Перемещение в другую точку сети',
                icon: const Icon(Icons.swap_horiz),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ChainTransferScreen(employee: employee))),
              ),
            if (kSaasMode)
              IconButton(
                tooltip: 'Разделка и переработка',
                icon: const Icon(Icons.content_cut),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ProcessingScreen(employee: employee))),
              ),
            IconButton(
              tooltip: 'Что заказать поставщику',
              icon: const Icon(Icons.local_shipping_outlined),
              onPressed: () => _showOrderList(context),
            ),
          ],
          bottom: TabBar(
            // SaaS: компактнее — «Инвентаризация» целиком на телефоне 360 px.
            labelPadding: kSaasMode ? const EdgeInsets.symmetric(horizontal: 6) : null,
            labelStyle: kSaasMode ? const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, letterSpacing: -0.1) : null,
            unselectedLabelStyle: kSaasMode ? const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, letterSpacing: -0.1) : null,
            tabs: const [
              Tab(text: 'Остатки'),
              Tab(text: 'Рецепты'),
              Tab(text: 'Инвентаризация'),
            ],
          ),
        ),
        body: CenteredBody(
          maxWidth: 900,
          child: TabBarView(
            children: [
              _StockTab(employee: employee),
              const RecipesTab(),
              _CountTab(employee: employee),
            ],
          ),
        ),
      ),
      ),
    );
  }
}

// ==================== ОСТАТКИ ====================

class _StockTab extends StatefulWidget {
  final Employee employee;
  const _StockTab({required this.employee});

  @override
  State<_StockTab> createState() => _StockTabState();
}

class _StockTabState extends State<_StockTab> {
  final _fs = FirestoreService();
  late final Stream<List<InventoryItem>> _stock = _fs.inventoryItemsStream();
  bool _showInactive = false;
  String _q = '';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      floatingActionButton: FloatingActionButton(
        onPressed: () => _editItem(context, null),
        child: const Icon(Icons.add),
      ),
      body: CenteredBody(
        maxWidth: 900,
        child: StreamBuilder<List<InventoryItem>>(
          stream: _stock,
          builder: (context, snap) {
            if (!snap.hasData) return const Center(child: CircularProgressIndicator());
            final all = snap.data!;
            if (all.isEmpty && kSaasMode) {
              // Поиск виден и на пустом складе — чтобы было понятно, где он.
              return Column(children: [
                ListSearchField(hint: 'Найти продукт на складе', onChanged: (v) => setState(() => _q = v)),
                const _ReceiveCard(),
                const Expanded(
                  child: EmptyStateCard(
                    icon: Icons.inventory_2_outlined,
                    title: 'На складе пока пусто',
                    text: 'Отсканируйте первую поставку в «Приходе товара» или добавьте продукт кнопкой «+».',
                  ),
                ),
              ]);
            }
            if (all.isEmpty) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Позиций склада пока нет.\nНажмите «+», чтобы добавить первую — '
                    'например, сорт табака в граммах или пиво в банках.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted),
                  ),
                ),
              );
            }

            final inactiveCount = all.where((i) => !i.active).length;
            // Поиск (SaaS): по названию и категории, отключённые — тоже.
            final searching = kSaasMode && _q.trim().isNotEmpty;
            final visible = all
                .where((i) => searching ? searchMatches(_q, [i.name, i.category]) : (i.active || _showInactive))
                .toList();
            final categories = visible.map((i) => i.category).toSet().toList()
              ..sort((a, b) => a.compareTo(b));

            final list = ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.only(bottom: 96),
              children: [
                if (searching && visible.isEmpty) SearchNothingFound(query: _q),
                if (kSaasMode && !searching) const _ReceiveCard(),
                if (kSaasMode && !searching)
                  ExpiringStockBanner(
                    onOpen: (item) => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => InventoryItemDetailScreen(itemId: item.id, employee: widget.employee),
                    )),
                  ),
                if (inactiveCount > 0 && !searching)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: InkWell(
                      onTap: () => setState(() => _showInactive = !_showInactive),
                      child: Row(
                        children: [
                          Icon(
                            _showInactive ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                            size: 16,
                            color: AppColors.textMuted,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _showInactive
                                ? 'Скрыть отключённые ($inactiveCount)'
                                : 'Показать отключённые ($inactiveCount)',
                            style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                  ),
                for (final cat in categories) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                    child: Text(
                      cat.isEmpty ? 'Без категории' : cat,
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  ...visible.where((i) => i.category == cat).map((item) => _ItemTile(
                        item: item,
                        onTap: () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => InventoryItemDetailScreen(itemId: item.id, employee: widget.employee),
                        )),
                      )),
                ],
              ],
            );
            if (!kSaasMode) return list;
            return Column(children: [
              ListSearchField(hint: 'Найти продукт на складе', onChanged: (v) => setState(() => _q = v)),
              Expanded(child: list),
            ]);
          },
        ),
      ),
    );
  }

  Future<void> _editItem(BuildContext context, InventoryItem? item) async {
    final existingCategories = await _fs.inventoryItemsStream().first.then(
        (items) => items.map((i) => i.category).where((c) => c.isNotEmpty).toSet().toList());

    final nameCtrl = TextEditingController(text: item?.name ?? '');
    final categoryCtrl = TextEditingController(text: item?.category ?? '');
    final minCtrl = TextEditingController(
        text: item != null && item.minQuantity > 0 ? exactText(item.minQuantity) : '');
    final noteCtrl = TextEditingController(text: item?.note ?? '');
    final costCtrl = TextEditingController(
        text: item != null && item.costPrice > 0 ? numText(item.costPrice) : '');
    InventoryUnit unit = item?.unit ?? InventoryUnit.pcs;

    // Между await выше и открытием диалога экран мог быть закрыт —
    // обращаться к его context после этого нельзя.
    if (!context.mounted) return;

    String? nameError, minError, costError;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        return AlertDialog(
          title: Text(item == null ? 'Новая позиция склада' : 'Редактировать позицию'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: InputDecoration(labelText: 'Название', errorText: nameError),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: categoryCtrl,
                  decoration: const InputDecoration(
                      labelText: 'Категория', hintText: 'Табак, Пиво, Бар…'),
                ),
                if (existingCategories.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: existingCategories
                          .map((c) => ActionChip(
                                label: Text(c, style: const TextStyle(fontSize: 12)),
                                onPressed: () => categoryCtrl.text = c,
                              ))
                          .toList(),
                    ),
                  ),
                const SizedBox(height: 12),
                DropdownButtonFormField<InventoryUnit>(
                  initialValue: unit,
                  decoration: const InputDecoration(labelText: 'Единица измерения'),
                  items: InventoryUnit.values
                      .map((u) => DropdownMenuItem(value: u, child: Text(u.fullLabel)))
                      .toList(),
                  onChanged: (v) {
                    if (v == null || v == unit) return;
                    // Порог введён в старой единице — при смене единицы
                    // пересчитываем и его, иначе то же число молча стало бы
                    // означать другую величину (например, порог "200" (г)
                    // превратился бы в порог "200" (кг)).
                    final oldMin = parseNumber(minCtrl.text.trim().replaceAll(',', '.'));
                    setSt(() {
                      if (oldMin != null && oldMin > 0) {
                        minCtrl.text = v.format(unit.convertTo(oldMin, v));
                      }
                      unit = v;
                    });
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: minCtrl,
                  decoration: InputDecoration(
                    labelText: 'Порог «мало на складе» (необязательно)',
                    hintText: 'Например, 200',
                    errorText: minError,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: costCtrl,
                  decoration: InputDecoration(
                    labelText: 'Цена закупки, ₽ за ${unit.priceUnit.label} (необязательно)',
                    helperText: 'По ней считается себестоимость и фудкост блюд',
                    errorText: costError,
                  ),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: noteCtrl,
                  decoration: const InputDecoration(labelText: 'Заметка (необязательно)'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(
                onPressed: () {
                  // Опечатка в цене («120р») раньше молча становилась нулём —
                  // себестоимость блюд ехала; без названия правки пропадали.
                  setSt(() {
                    nameError = nameCtrl.text.trim().isEmpty ? 'Укажите название' : null;
                    minError = parsePrice(minCtrl.text) == null ? 'Только число' : null;
                    costError = parsePrice(costCtrl.text) == null ? 'Только число, например 120 или 99,50' : null;
                  });
                  if (nameError == null && minError == null && costError == null) Navigator.pop(ctx, true);
                },
                child: const Text('Сохранить')),
          ],
        );
      }),
    );
    if (ok != true || nameCtrl.text.trim().isEmpty) return;

    final minQty = parsePrice(minCtrl.text) ?? 0;
    final cost = parsePrice(costCtrl.text) ?? 0;

    if (item == null) {
      final newItem = InventoryItem(
        id: '',
        name: nameCtrl.text.trim(),
        category: categoryCtrl.text.trim(),
        unit: unit,
        quantity: 0,
        minQuantity: minQty,
        note: noteCtrl.text.trim(),
        costPrice: cost < 0 ? 0 : cost,
      );
      final id = await _fs.addInventoryItem(newItem);
      // Сразу предлагаем оприходовать стартовый остаток, чтобы не пришлось
      // отдельно заходить в карточку позиции ради первого прихода.
      if (context.mounted) {
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => InventoryItemDetailScreen(itemId: id, employee: widget.employee),
        ));
      }
    } else {
      await _fs.updateInventoryItem(item.copyWith(
        name: nameCtrl.text.trim(),
        category: categoryCtrl.text.trim(),
        unit: unit,
        minQuantity: minQty,
        note: noteCtrl.text.trim(),
        costPrice: cost < 0 ? 0 : cost,
      ));
    }
  }
}

/// «Приход товара» — главное дело на складе: сканером, по накладной, вручную.
class _ReceiveCard extends StatelessWidget {
  const _ReceiveCard();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
        child: Material(
          color: AppColors.wash(AppColors.brass, .14),
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const Key('stock-receive'),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ReceivingScreen())),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 13, 10, 13),
              child: Row(children: [
                Icon(Icons.qr_code_scanner_rounded, size: 26, color: AppColors.accent),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Приход товара',
                        style: TextStyle(fontSize: 16, height: 1.25, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
                    const SizedBox(height: 2),
                    Text('Сканером, по фото накладной или вручную',
                        style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
                  ]),
                ),
                Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
              ]),
            ),
          ),
        ),
      );
}

class _ItemTile extends StatelessWidget {
  final InventoryItem item;
  final VoidCallback onTap;
  const _ItemTile({required this.item, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final dimmed = !item.active;
    final qtyColor = dimmed
        ? AppColors.textMuted
        : (item.isLow ? AppColors.danger : AppColors.textPrimary);
    return ListTile(
      leading: Icon(
        item.isLow && !dimmed ? Icons.warning_amber_rounded : Icons.inventory_2_outlined,
        color: item.isLow && !dimmed ? AppColors.warning : AppColors.textMuted,
      ),
      title: Text(item.name, style: TextStyle(color: dimmed ? AppColors.textMuted : null)),
      subtitle: Text(
        [
          if (item.expandsOnSale) 'заготовка под заказ — списываются продукты рецепта' else if (item.isPrepared) 'заготовка',
          if (item.minQuantity > 0) 'мин. ${item.unit.formatWithLabel(item.minQuantity)}',
          if (item.costPrice > 0)
            '${kSaasMode ? numText(item.costPrice) : item.costPrice.toStringAsFixed(0)} ₽/${item.unit.priceUnit.label}'
          else if (kSaasMode && !item.isPrepared && !dimmed)
            'нет цены закупки',
          if (dimmed) 'отключена',
        ].join(' · '),
      ),
      trailing: Text(
        // Под заказ заготовку не держат — пустой остаток не показываем нулём.
        item.expandsOnSale && item.quantity.abs() < 0.0005 ? '—' : item.unit.formatWithLabel(item.quantity),
        style: TextStyle(color: qtyColor, fontWeight: FontWeight.w700, fontSize: 15),
      ),
      onTap: onTap,
    );
  }
}

// ==================== ИНВЕНТАРИЗАЦИЯ ====================

class _CountTab extends StatelessWidget {
  final Employee employee;
  const _CountTab({required this.employee});

  @override
  Widget build(BuildContext context) {
    final fs = FirestoreService();
    return StreamBuilder<InventoryCount?>(
      stream: fs.openInventoryCountStream(),
      builder: (context, snap) {
        final open = snap.data;
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (open != null)
              Card(
                // Кнопка отдельной строкой, а не в trailing: рядом с длинной
                // подписью она забирала ширину себе, и на телефоне заголовок
                // печатался по одной букве в строку.
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.fact_check_outlined, color: AppColors.accent),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Text('Инвентаризация в процессе',
                                style: TextStyle(fontWeight: FontWeight.w600)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Посчитано ${open.countedCount} из ${open.totalCount} · '
                        'начата ${_fmtDate(open.startedAt)} · ${open.startedBy}',
                        style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                            builder: (_) => InventoryCountScreen(countId: open.id, employee: employee),
                          )),
                          child: const Text('Продолжить'),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Новая инвентаризация', style: TextStyle(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 6),
                      Text(
                        'Закрываться не нужно: касса продаёт как обычно. Вводите фактическое '
                        'количество по каждой позиции — система запомнит остаток в момент подсчёта, '
                        'а продажи после него учтёт сама при завершении.',
                        style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        onPressed: () async {
                          final id = await fs.startInventoryCount(employee.name);
                          if (context.mounted) {
                            Navigator.of(context).push(MaterialPageRoute(
                              builder: (_) => InventoryCountScreen(countId: id, employee: employee),
                            ));
                          }
                        },
                        icon: const Icon(Icons.playlist_add_check),
                        label: const Text('Начать инвентаризацию'),
                      ),
                    ],
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 24, 4, 8),
              child: Text('История', style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w600)),
            ),
            FutureBuilder<List<InventoryCount>>(
              future: fs.recentInventoryCounts(),
              builder: (context, histSnap) {
                if (!histSnap.hasData) {
                  return const Padding(
                    padding: EdgeInsets.all(16),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                final history = histSnap.data!.where((c) => c.status != 'in_progress').toList();
                if (history.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text('Завершённых инвентаризаций пока нет', style: TextStyle(color: AppColors.textMuted)),
                  );
                }
                return Column(
                  children: history
                      .map((c) => Card(
                            child: ListTile(
                              leading: Icon(
                                c.status == 'completed' ? Icons.check_circle_outline : Icons.cancel_outlined,
                                color: c.status == 'completed' ? AppColors.success : AppColors.textMuted,
                              ),
                              title: Text(_fmtDate(c.startedAt)),
                              subtitle: Text(c.status == 'completed'
                                  ? 'Посчитано ${c.countedCount}/${c.totalCount} · расхождений: ${c.discrepancyCount} · ${c.startedBy}'
                                  : 'Отменена · ${c.startedBy}'),
                              onTap: () => Navigator.of(context).push(MaterialPageRoute(
                                builder: (_) => InventoryCountScreen(
                                  countId: c.id,
                                  employee: employee,
                                  readOnly: true,
                                ),
                              )),
                            ),
                          ))
                      .toList(),
                );
              },
            ),
          ],
        );
      },
    );
  }

  String _fmtDate(DateTime d) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}.${two(d.month)}.${d.year} ${two(d.hour)}:${two(d.minute)}';
  }
}