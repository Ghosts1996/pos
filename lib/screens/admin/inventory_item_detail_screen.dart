import 'package:flutter/material.dart';
import '../../models/employee.dart';
import '../../build_info.dart';
import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../services/app_scope.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/recipe_math.dart';
import '../../utils/money.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../widgets/cost_price.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/recipe_editor.dart';
import '../../widgets/expiry_field.dart';
import '../../services/scanner_service.dart';
import '../../utils/scan_code.dart';
import '../../utils/stock_codes.dart';
import '../../widgets/stock_codes_sheet.dart';
import 'stock_scan.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';

/// Карточка одной позиции склада: текущий остаток, быстрые действия
/// (приход / списание / ручная корректировка на точное значение),
/// редактирование описания, включение/отключение отслеживания, удаление
/// и полная история движений по этой позиции.
class InventoryItemDetailScreen extends StatelessWidget {
  final String itemId;
  final Employee employee;
  const InventoryItemDetailScreen({super.key, required this.itemId, required this.employee});

  @override
  Widget build(BuildContext context) {
    final fs = FirestoreService();
    return Scaffold(
      body: CenteredBody(
        maxWidth: 900,
        child: StreamBuilder<InventoryItem?>(
          stream: fs.inventoryItemStream(itemId),
          builder: (context, snap) {
            final item = snap.data;
            if (item == null) {
              final waiting = snap.connectionState == ConnectionState.waiting;
              return Column(children: [
                AppBar(title: const Text('Продукт')),
                Expanded(
                  child: Center(
                    child: waiting
                        ? const CircularProgressIndicator()
                        : const Padding(
                            padding: EdgeInsets.all(24),
                            child: Text('Продукт не нашёлся: его удалили или нет связи с сервером.', textAlign: TextAlign.center),
                          ),
                  ),
                ),
              ]);
            }
            return HidScannerListener(
              enabled: kSaasMode,
              onCode: (raw) => _onScan(context, fs, item, raw),
              child: CustomScrollView(
              slivers: [
                SliverAppBar(
                  title: Text(item.name),
                  floating: true,
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.edit_outlined),
                      tooltip: 'Редактировать',
                      onPressed: () => _editItem(context, fs, item),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: 'Удалить',
                      onPressed: () => _confirmDelete(context, fs, item),
                    ),
                  ],
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Card(
                          clipBehavior: Clip.antiAlias,
                          child: Column(children: [
                            Padding(
                              padding: const EdgeInsets.all(20),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          item.category.isEmpty ? 'Без категории' : item.category,
                                          style: TextStyle(color: AppColors.textMuted),
                                        ),
                                      ),
                                      Flexible(
                                        flex: 2,
                                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                                          Flexible(
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              child: Text(
                                                item.active ? 'Отслеживается' : 'Отключена',
                                                style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                                              ),
                                            ),
                                          ),
                                          Switch(
                                            value: item.active,
                                            onChanged: (v) => fs.setInventoryItemActive(item.id, v),
                                          ),
                                        ]),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    item.unit.formatWithLabel(item.quantity),
                                    style: TextStyle(
                                      fontSize: 36,
                                      fontWeight: FontWeight.w800,
                                      color: item.isLow ? AppColors.danger : AppColors.textPrimary,
                                    ),
                                  ),
                                  if (item.isLow)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Row(
                                        children: [
                                          Icon(Icons.warning_amber_rounded, size: 16, color: AppColors.warning),
                                          const SizedBox(width: 6),
                                          Text('Мало на складе (порог ${item.unit.formatWithLabel(item.minQuantity)})',
                                              style: TextStyle(color: AppColors.warning, fontSize: 13)),
                                        ],
                                      ),
                                    ),
                                  if (item.note.isNotEmpty) ...[
                                    const SizedBox(height: 12),
                                    Text(item.note, style: TextStyle(color: AppColors.textMuted)),
                                  ],
                                ],
                              ),
                            ),
                            if (kSaasMode) _CostRow(item: item, employee: employee),
                            if (kSaasMode && !item.expandsOnSale) _CodesRow(item: item),
                          ]),
                        ),
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                icon: Icon(Icons.add, color: AppColors.success),
                                label: const Text('Приход'),
                                onPressed: () => _adjustDialog(context, fs, item, type: 'receipt'),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: OutlinedButton.icon(
                                icon: Icon(Icons.remove, color: AppColors.danger),
                                label: const Text('Списание'),
                                onPressed: () => _adjustDialog(context, fs, item, type: 'writeoff'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: TextButton.icon(
                            icon: const Icon(Icons.tune),
                            label: const Text('Скорректировать остаток вручную'),
                            onPressed: () => _correctionDialog(context, fs, item),
                          ),
                        ),
                        const SizedBox(height: 8),
                        _PreparedCard(item: item, employee: employee),
                        const SizedBox(height: 24),
                        if (!kSaasMode)
                          Text('История движений',
                              style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  ),
                ),
                if (kSaasMode) _MovesList(item: item, employee: employee) else StreamBuilder<List<InventoryMovement>>(
                  stream: fs.inventoryMovementsStream(item.id),
                  builder: (context, moveSnap) {
                    final moves = moveSnap.data ?? [];
                    if (!moveSnap.hasData) {
                      return const SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(child: CircularProgressIndicator()),
                        ),
                      );
                    }
                    if (moves.isEmpty) {
                      return SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                          child: Text('Движений пока не было', style: TextStyle(color: AppColors.textMuted)),
                        ),
                      );
                    }
                    return SliverPadding(
                      padding: const EdgeInsets.only(bottom: 24),
                      sliver: SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (context, i) => _MovementTile(move: moves[i]),
                          childCount: moves.length,
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
            );
          },
        ),
      ),
    );
  }

  /// Сканер на карточке: код этого продукта — сразу «Приход», незнакомый —
  /// запомнить за ним, чужой — открыть тот продукт.
  Future<void> _onScan(BuildContext context, FirestoreService fs, InventoryItem item, String raw) async {
    final code = ScanCode.parse(raw);
    if (code.key.isNotEmpty && codesOf(item).contains(code.key)) {
      return _adjustDialog(context, fs, item, type: 'receipt', suggested: qtyOfScan(item, code));
    }
    if (code.key.isNotEmpty && await fs.findInventoryItemByGtin(code.key) == null) {
      if (!context.mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Новый код'),
          content: Text('Код ${codeText(code.key)} касса ещё не знает. Это «${item.name}»?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Нет')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Да, запомнить')),
          ],
        ),
      );
      if (ok != true || !context.mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      final note = await addStockCode(context, item, raw, fs);
      if (note != null) messenger.showSnackBar(SnackBar(content: Text(note)));
      return;
    }
    if (context.mounted) await openStockByScan(context, employee, raw);
  }

  Future<void> _adjustDialog(
    BuildContext context,
    FirestoreService fs,
    InventoryItem item, {
    required String type, // receipt | writeoff
    double? suggested,
  }) async {
    final amountCtrl = TextEditingController(text: suggested == null ? '' : qtyText(suggested));
    final reasonCtrl = TextEditingController();
    final costCtrl = TextEditingController();
    final isReceipt = type == 'receipt';
    // SaaS: срок годности партии — за 48 ч до конца сигнал владельцу и подсветка.
    DateTime? expires;
    const reasons = ['Порча / истёк срок', 'Бой / брак', 'Питание персонала', 'Угощение гостю', 'Проработка блюда'];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) => AlertDialog(
          scrollable: true,
          title: Text(isReceipt ? 'Приход: ${item.name}' : 'Списание: ${item.name}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: amountCtrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Количество, ${item.unit.label}'),
              ),
              const SizedBox(height: 12),
              if (isReceipt)
                TextField(
                  controller: costCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                    labelText: 'Цена закупки, ₽ за ${item.unit.priceUnit.label} (если изменилась)',
                    helperText: item.costPrice > 0
                        ? 'Сейчас ${item.costPrice.toStringAsFixed(item.costPrice % 1 == 0 ? 0 : 2)} ₽ — по ней считается себестоимость'
                        : 'По ней считается себестоимость и фудкост блюд',
                  ),
                )
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final r in reasons)
                      ChoiceChip(
                        label: Text(r, style: const TextStyle(fontSize: 12)),
                        selected: reasonCtrl.text == r,
                        onSelected: (_) => setSt(() => reasonCtrl.text = r),
                      ),
                  ],
                ),
              if (isReceipt && kSaasMode) ...[
                ListenableBuilder(
                  listenable: Listenable.merge([amountCtrl, costCtrl]),
                  builder: (_, __) {
                    final text = _receiptPreview(item, parseNumber(amountCtrl.text), parseNumber(costCtrl.text));
                    return text.isEmpty
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(text, key: const Key('receipt-preview'), style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                          );
                  },
                ),
                const SizedBox(height: 8),
                ExpiryField(value: expires, onChanged: (d) => setSt(() => expires = d)),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: reasonCtrl,
                onChanged: (_) => setSt(() {}),
                decoration: InputDecoration(
                  labelText: isReceipt ? 'Комментарий (необязательно)' : 'Причина',
                  hintText: isReceipt ? 'Например, поставка от 12.05, накладная №' : 'Или своя причина',
                ),
              ),
              if (!isReceipt)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Продажи списываются сами по техкартам — здесь только то, что ушло мимо кассы.',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Сохранить')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final amount = parseNumber(amountCtrl.text.trim().replaceAll(',', '.'));
    if (amount == null || amount <= 0) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Введите количество больше нуля')));
      }
      return;
    }
    final cost = parseNumber(costCtrl.text.trim().replaceAll(',', '.'));
    await fs.adjustInventoryQuantity(
      itemId: item.id,
      itemName: item.name,
      unit: item.unit,
      delta: isReceipt ? amount : -amount,
      type: type,
      employeeName: employee.name,
      reason: reasonCtrl.text.trim(),
      // Партия для FIFO: цена этого прихода (или прежняя цена закупки).
      unitCost: isReceipt ? (cost != null && cost > 0 ? cost : item.costPrice) : null,
      expiresAt: isReceipt && kSaasMode ? expires : null,
      averageCost: isReceipt && kSaasMode,
    );
    if (!kSaasMode && isReceipt && cost != null && cost > 0 && (cost - item.costPrice).abs() > 0.004) {
      await fs.updateInventoryItem(item.copyWith(costPrice: cost));
    }
  }

  /// «Станет 20 л, цена закупки 87,6 ₽/л — средняя с тем, что уже лежит».
  static String _receiptPreview(InventoryItem item, double? amount, double? cost) {
    if (amount == null || amount <= 0) return '';
    final price = cost != null && cost > 0 ? cost : item.costPrice;
    final after = 'Станет ${item.unit.formatWithLabel(item.quantity + amount)}';
    if (price <= 0) return after;
    final avg = averagedCost(have: item.quantity, oldCost: item.costPrice, output: amount, batchCost: price);
    final mixed = (avg - price).abs() > 0.004;
    return '$after, цена закупки ${numText(avg)} ₽/${item.unit.priceUnit.label}${mixed ? ' — средняя с тем, что уже лежит' : ''}';
  }

  Future<void> _correctionDialog(BuildContext context, FirestoreService fs, InventoryItem item) async {
    final valueCtrl = TextEditingController(text: qtyText(item.quantity));
    final was = valueCtrl.text;
    final reasonCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Скорректировать остаток: ${item.name}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Сейчас: ${item.unit.formatWithLabel(item.quantity)}',
                style: TextStyle(color: AppColors.textMuted)),
            const SizedBox(height: 12),
            TextField(
              controller: valueCtrl,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: 'Новый остаток, ${item.unit.label}'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: reasonCtrl,
              decoration: const InputDecoration(labelText: 'Причина (необязательно)'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Сохранить')),
        ],
      ),
    );
    if (ok != true) return;
    final newValue = parseNumber(valueCtrl.text.trim().replaceAll(',', '.'));
    if (newValue == null || newValue < 0) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Введите корректное число')));
      }
      return;
    }
    // Число не тронули — остаток тот же: в поле он показан до третьего знака.
    if (valueCtrl.text.trim() == was) return;
    final delta = tidy(newValue - item.quantity);
    if (delta.abs() < 1e-6) return;
    await fs.adjustInventoryQuantity(
      itemId: item.id,
      itemName: item.name,
      unit: item.unit,
      delta: delta,
      type: 'correction',
      employeeName: employee.name,
      reason: reasonCtrl.text.trim(),
    );
  }

  Future<void> _editItem(BuildContext context, FirestoreService fs, InventoryItem item) async {
    final nameCtrl = TextEditingController(text: item.name);
    final categoryCtrl = TextEditingController(text: item.category);
    final minCtrl =
        TextEditingController(text: item.minQuantity > 0 ? exactText(item.minQuantity) : '');
    final noteCtrl = TextEditingController(text: item.note);
    final costCtrl = TextEditingController(text: item.costPrice > 0 ? numText(item.costPrice) : '');
    final costWas = costCtrl.text;
    InventoryUnit unit = item.unit;
    var ware = item.ware;

    String? nameError, minError, costError;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        return AlertDialog(
          title: const Text('Редактировать позицию'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (kSaasMode && !item.isPrepared) ...[
                  ChoiceBar<bool>(
                    items: const [ChoiceBarItem(false, 'Продукт'), ChoiceBarItem(true, 'Посуда')],
                    value: ware,
                    onChanged: (v) => setSt(() => ware = v),
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(controller: nameCtrl, decoration: InputDecoration(labelText: 'Название', errorText: nameError)),
                const SizedBox(height: 12),
                TextField(controller: categoryCtrl, decoration: const InputDecoration(labelText: 'Категория')),
                const SizedBox(height: 12),
                DropdownButtonFormField<InventoryUnit>(
                  isExpanded: true,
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
                    // превратился бы в порог "200" (кг)). Сам остаток
                    // пересчитывает FirestoreService.updateInventoryItem.
                    final oldMin = parseNumber(minCtrl.text.trim().replaceAll(',', '.'));
                    setSt(() {
                      if (oldMin != null && oldMin > 0) {
                        minCtrl.text = exactText(unit.convertTo(oldMin, v));
                      }
                      // Цена за килограмм штуке не подходит — пусть впишут новую.
                      if (kSaasMode && !v.compatibleWith(unit)) costCtrl.clear();
                      unit = v;
                    });
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: minCtrl,
                  decoration: InputDecoration(labelText: 'Порог «мало на складе» (необязательно)', errorText: minError),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                if (kSaasMode && !item.expandsOnSale) ...[
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('inv-cost'),
                    controller: costCtrl,
                    decoration: InputDecoration(
                      labelText: 'Цена закупки ${perUnitText(unit)}, ₽',
                      helperText: 'По ней считается себестоимость и фудкост блюд',
                      errorText: costError,
                    ),
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  ),
                ],
                const SizedBox(height: 12),
                TextField(controller: noteCtrl, decoration: const InputDecoration(labelText: 'Заметка')),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(
                onPressed: () {
                  setSt(() {
                    nameError = nameCtrl.text.trim().isEmpty ? 'Укажите название' : null;
                    minError = parsePrice(minCtrl.text) == null ? 'Только число' : null;
                    costError = kSaasMode && parsePrice(costCtrl.text) == null ? 'Только число' : null;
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
    final price = parsePrice(costCtrl.text) ?? 0;
    final priceChanged = kSaasMode && costCtrl.text.trim() != costWas;
    await fs.updateInventoryItem(
      item.copyWith(
        name: nameCtrl.text.trim(),
        category: categoryCtrl.text.trim(),
        unit: unit,
        minQuantity: minQty,
        note: noteCtrl.text.trim(),
        ware: ware,
      ),
      only: kSaasMode ? {'name', 'category', 'unit', 'minQuantity', 'note', if (ware != item.ware) 'ware'} : null,
    );
    if (priceChanged) await fs.setInventoryCost(item.copyWith(unit: unit), price, employeeName: employee.name);
  }

  Future<void> _confirmDelete(BuildContext context, FirestoreService fs, InventoryItem item) async {
    // SaaS: позиция в действующих техкартах — удаление молча выключило бы
    // списание этих блюд (себестоимость и остатки поедут). Предлагаем
    // выключить позицию: история и техкарты останутся.
    if (kSaasMode) {
      List<String> usedIn = const [];
      try {
        final menu = await fs.menuItemsStream().first.timeout(const Duration(seconds: 10));
        final stock = await fs.inventoryItemsStream().first.timeout(const Duration(seconds: 10));
        usedIn = [
          for (final m in menu) if (stockIdsFor([m]).contains(item.id)) m.name,
          // И в рецептах заготовок: соус без удалённых томатов их бы не списывал.
          for (final p in stock) if (p.id != item.id && p.recipe.any((c) => c.inventoryItemId == item.id)) p.name,
        ];
      } catch (_) {}
      if (usedIn.isNotEmpty) {
        if (!context.mounted) return;
        final names = usedIn.take(5).map((n) => '«$n»').join(', ');
        final off = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('Позиция есть в техкартах'),
            content: Text(
                '«${item.name}» списывается при продаже: $names${usedIn.length > 5 ? ' и ещё ${usedIn.length - 5}' : ''}. '
                'Если удалить её, эти блюда перестанут списывать продукт, и остатки с себестоимостью разойдутся с жизнью.\n\n'
                'Выключите позицию — она пропадёт из списков и ревизий, а техкарты и история останутся. '
                'Удалить можно, когда уберёте её из техкарт.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Выключить')),
            ],
          ),
        );
        if (off == true) {
          await fs.setInventoryItemActive(item.id, false);
          if (context.mounted) Navigator.of(context).pop();
        }
        return;
      }
      if (!context.mounted) return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Удалить позицию?'),
        content: Text(
            '«${item.name}» и её остаток будут удалены. История движений останется в базе, но больше не будет привязана к позиции. Это действие нельзя отменить.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirm == true) {
      await fs.deleteInventoryItem(item.id);
      if (context.mounted) Navigator.of(context).pop();
    }
  }
}

/// Цена закупки продукта (SaaS): строкой в карточке остатка, правится
/// нажатием в любое место строки. Заготовка «под заказ» считается по рецепту —
/// её не правят.
class _CostRow extends StatelessWidget {
  final InventoryItem item;
  final Employee employee;
  const _CostRow({required this.item, required this.employee});

  @override
  Widget build(BuildContext context) {
    final byRecipe = item.expandsOnSale;
    final none = !byRecipe && item.costPrice <= 0;
    return Column(
      key: const Key('inv-cost-card'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Divider(height: 1, color: AppColors.border),
        InkWell(
          key: const Key('inv-cost-edit'),
          onTap: byRecipe ? null : () => showCostPriceDialog(context, item, employeeName: employee.name),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 50),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 16, 6),
              child: Row(children: [
                Text('Цена закупки', style: TextStyle(color: AppColors.textMuted)),
                const SizedBox(width: 10),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        byRecipe ? 'по техкарте' : none ? 'не указана' : costPriceText(item),
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: none ? AppColors.warning : null),
                      ),
                    ),
                  ),
                ),
                if (!byRecipe) ...[
                  const SizedBox(width: 10),
                  Tooltip(
                    message: none ? 'Указать цену закупки' : 'Изменить цену закупки',
                    child: Icon(Icons.edit_outlined, size: 20, color: AppColors.accent),
                  ),
                ],
              ]),
            ),
          ),
        ),
      ],
    );
  }
}

/// История движений (SaaS): сначала без продаж — приходы и правки не тонут
/// среди чеков; у прихода можно исправить цену, ошибку — отменить.
/// Строка «Коды упаковок»: по чему касса узнаёт продукт сканером.
class _CodesRow extends StatelessWidget {
  final InventoryItem item;
  const _CodesRow({required this.item});

  @override
  Widget build(BuildContext context) {
    final codes = codesOf(item).toList();
    return DecoratedBox(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AppColors.palette.divider))),
      child: InkWell(
        key: const Key('inv-codes'),
        onTap: () => showStockCodes(context, item),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
            child: Row(children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Коды упаковок', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                    const SizedBox(height: 2),
                    Text(
                      codes.isEmpty
                          ? 'отсканируйте упаковку'
                          : [codeText(codes.first), if (codes.length > 1) 'ещё ${codes.length - 1}'].join(' · '),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: codes.isEmpty ? AppColors.textMuted : AppColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.qr_code_scanner_rounded, size: 20, color: AppColors.accent),
              const SizedBox(width: 6),
            ]),
          ),
        ),
      ),
    );
  }
}

class _MovesList extends StatefulWidget {
  final InventoryItem item;
  final Employee employee;
  const _MovesList({required this.item, required this.employee});

  @override
  State<_MovesList> createState() => _MovesListState();
}

class _MovesListState extends State<_MovesList> {
  final _fs = FirestoreService();
  bool _all = false;
  int _limit = 300;
  late Stream<List<InventoryMovement>> _stream = _fs.inventoryMovementsStream(widget.item.id, limit: _limit);

  Future<void> _cancel(InventoryMovement m) async {
    final item = widget.item;
    final after = item.quantity - m.unit.convertTo(m.delta, item.unit);
    final messenger = ScaffoldMessenger.of(context);
    final what = switch (m.type) { 'receipt' => 'приход', 'writeoff' => 'списание', _ => 'изменение остатка' };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Отменить $what?'),
        content: Text('${m.typeLabel} ${_fmtMoveDate(m.createdAt)}: ${m.delta > 0 ? '+' : ''}${m.unit.formatWithLabel(m.delta)}. '
            'Остаток станет ${item.unit.formatWithLabel(after)}.'
            '${after < -1e-6 ? ' Часть уже израсходована, поэтому остаток уйдёт в минус.' : ''}\n\n'
            'Запись останется в истории с пометкой «отменено».'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Оставить')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Отменить'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final r = await _fs.cancelInventoryMovement(m, employeeName: widget.employee.name);
      messenger.showSnackBar(SnackBar(
          content: Text('Отменено. Остаток: ${item.unit.formatWithLabel(r.after)}'
              '${r.priceKept ? '. Проверьте цену закупки — она могла остаться от этого прихода' : ''}')));
    } on StateError catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Не получилось отменить. ${humanError(e)}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<InventoryMovement>>(
      stream: _stream,
      builder: (context, snap) {
        final loaded = snap.data ?? const <InventoryMovement>[];
        final moves = _all ? loaded : loaded.where((m) => !m.isSale).toList();
        final more = loaded.length >= _limit;
        final lastReceipt = moves.where((m) => m.canFixPrice).firstOrNull;
        Widget row(int i) {
          if (i == 0) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Wrap(
                spacing: 12,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('История движений', style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w600)),
                  Wrap(spacing: 8, children: [
                    ChoiceChip(label: const Text('Без продаж'), selected: !_all, onSelected: (_) => setState(() => _all = false)),
                    ChoiceChip(label: const Text('Все'), selected: _all, onSelected: (_) => setState(() => _all = true)),
                  ]),
                ],
              ),
            );
          }
          if (i <= moves.length) {
            final m = moves[i - 1];
            return _MovementTile(
              move: m,
              onFix: m.canFixPrice
                  ? () => showCostPriceDialog(context, widget.item,
                      move: m, moveIsLast: identical(m, lastReceipt), employeeName: widget.employee.name)
                  : null,
              onCancel: m.canCancel ? () => _cancel(m) : null,
            );
          }
          if (!snap.hasData) return DataWait(snap.error, padding: const EdgeInsets.all(24));
          if (moves.isEmpty && !more) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
              child: Text(loaded.isEmpty ? 'Движений пока не было' : 'Приходов и списаний пока не было — только продажи',
                  style: TextStyle(color: AppColors.textMuted)),
            );
          }
          return more
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: OutlinedButton(
                    onPressed: () => setState(() {
                      _limit += 700;
                      _stream = _fs.inventoryMovementsStream(widget.item.id, limit: _limit);
                    }),
                    child: const Text('Показать раньше'),
                  ),
                )
              : const SizedBox.shrink();
        }

        return SliverPadding(
          padding: const EdgeInsets.only(bottom: 24),
          sliver: SliverList(delegate: SliverChildBuilderDelegate((_, i) => row(i), childCount: moves.length + 2)),
        );
      },
    );
  }
}

String _fmtMoveDate(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final year = d.year == DateTime.now().year ? '' : '.${d.year}';
  return '${two(d.day)}.${two(d.month)}$year ${two(d.hour)}:${two(d.minute)}';
}

class _MovementTile extends StatelessWidget {
  final InventoryMovement move;
  final VoidCallback? onFix;
  final VoidCallback? onCancel;
  const _MovementTile({required this.move, this.onFix, this.onCancel});

  @override
  Widget build(BuildContext context) {
    final positive = move.delta > 0;
    final color = move.delta == 0
        ? AppColors.textMuted
        : (positive ? AppColors.success : AppColors.danger);
    final sign = positive ? '+' : '';
    return ListTile(
      leading: Icon(
        switch (move.type) {
          'receipt' => Icons.call_received,
          'writeoff' => Icons.call_made,
          'count' => Icons.fact_check_outlined,
          'production' => Icons.soup_kitchen_outlined,
          'refund' => Icons.undo,
          'transfer' => Icons.swap_horiz,
          'processing' => Icons.content_cut,
          _ => Icons.tune,
        },
        color: color,
      ),
      title: Text('${move.typeLabel} · $sign${move.unit.formatWithLabel(move.delta)}',
          style: move.cancelled
              ? TextStyle(decoration: TextDecoration.lineThrough, color: AppColors.textMuted)
              : null),
      subtitle: Text(
        [
          if (move.cancelled) 'отменено',
          _fmtMoveDate(move.createdAt),
          if (move.unitCost > 0 && move.delta > 0) '${numText(move.unitCost)} ₽/${move.unit.priceUnit.label}',
          if (move.employeeName.isNotEmpty) move.employeeName,
          if (move.supplier.isNotEmpty && !move.reason.contains(move.supplier)) move.supplier,
          if (move.reason.isNotEmpty) move.reason,
          if (move.expiresAt.length == 10)
            'годен до ${move.expiresAt.substring(8, 10)}.${move.expiresAt.substring(5, 7)}',
        ].join(' · '),
      ),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Text('= ${move.unit.formatWithLabel(move.resultingQty)}',
            style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
        if (onFix != null || onCancel != null)
          PopupMenuButton<String>(
            tooltip: 'Исправить или отменить',
            onSelected: (v) => v == 'fix' ? onFix!() : onCancel!(),
            itemBuilder: (_) => [
              if (onFix != null) const PopupMenuItem(value: 'fix', child: Text('Исправить цену прихода')),
              if (onCancel != null) const PopupMenuItem(value: 'cancel', child: Text('Отменить')),
            ],
          ),
      ]),
    );
  }
}
/// Заготовка (полуфабрикат): свой рецепт и кнопка «Приготовить». У обычного
/// продукта — предложение сделать его заготовкой.
class _PreparedCard extends StatelessWidget {
  final InventoryItem item;
  final Employee employee;
  const _PreparedCard({required this.item, required this.employee});

  @override
  Widget build(BuildContext context) {
    if (!item.isPrepared) {
      return SizedBox(
        width: double.infinity,
        child: TextButton.icon(
          icon: const Icon(Icons.soup_kitchen_outlined),
          label: const Text('Сделать заготовкой — готовим сами по техкарте'),
          onPressed: () => _editRecipe(context),
        ),
      );
    }
    final n = item.recipe.length;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(Icons.soup_kitchen_outlined, color: AppColors.accent),
              const SizedBox(width: 10),
              const Expanded(child: Text('Заготовка', style: TextStyle(fontWeight: FontWeight.w700))),
            ]),
            const SizedBox(height: 6),
            Text('Техкарта: $n ${pluralRu(n, 'продукт', 'продукта', 'продуктов')} '
                'на ${item.unit.formatWithLabel(item.recipeOutput)}',
                style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            if (kSaasMode) ...[
              const SizedBox(height: 4),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: item.madeToOrder,
                title: const Text('Готовим под заказ'),
                subtitle: Text(
                    item.madeToOrder
                        ? 'Заранее не готовим: при продаже блюда спишутся продукты техкарты (и вложенных заготовок)'
                        : 'Готовим заранее кнопкой «Приготовить», блюда списывают саму заготовку',
                    style: const TextStyle(fontSize: 12.5)),
                onChanged: (v) => _setMadeToOrder(context, v),
              ),
              if (item.madeToOrder && item.quantity.abs() > 0.0005)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    'На складе числится ${item.unit.formatWithLabel(item.quantity)} этой заготовки — '
                    'продажи её больше не списывают. Спишите остаток или выключите «под заказ».',
                    style: TextStyle(fontSize: 12.5, color: AppColors.warning),
                  ),
                ),
            ],
            const SizedBox(height: 12),
            if (!(kSaasMode && item.madeToOrder)) Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.receipt_long_outlined, size: 18),
                  label: const Text('Техкарта'),
                  onPressed: () => _editRecipe(context),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  icon: const Icon(Icons.local_fire_department_outlined, size: 18),
                  label: const Text('Приготовить'),
                  onPressed: () => _produce(context),
                ),
              ),
            ]),
            if (kSaasMode && item.madeToOrder)
              OutlinedButton.icon(
                icon: const Icon(Icons.receipt_long_outlined, size: 18),
                label: const Text('Техкарта'),
                onPressed: () => _editRecipe(context),
              ),
          ],
        ),
      ),
    );
  }

  /// Переключить «под заказ». Если заготовка уже лежит на складе — сказать,
  /// что этот остаток продажи больше не спишут, и предложить списать его.
  Future<void> _setMadeToOrder(BuildContext context, bool v) async {
    final ref = AppScope.col('inventoryItems').doc(item.id);
    if (!v || item.quantity <= 0.0005) {
      await ref.update({'madeToOrder': v});
      return;
    }
    final left = item.unit.formatWithLabel(item.quantity);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Готовить под заказ?'),
        content: Text(
            'На складе уже есть $left «${item.name}». Под заказ продажи списывают продукты техкарты, '
            'а этот остаток так и останется на складе.\n\n'
            'Если заготовка закончилась или испортилась — спишите остаток.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'keep'), child: const Text('Оставить остаток')),
          FilledButton(onPressed: () => Navigator.pop(ctx, 'writeoff'), child: Text('Списать $left')),
        ],
      ),
    );
    if (choice == null) return;
    if (choice == 'writeoff') {
      await FirestoreService().adjustInventoryQuantity(
        itemId: item.id,
        itemName: item.name,
        unit: item.unit,
        delta: -item.quantity,
        type: 'writeoff',
        employeeName: employee.name,
        reason: 'Заготовка переведена «под заказ» — остаток списан',
      );
    }
    await ref.update({'madeToOrder': true});
  }

  Future<void> _editRecipe(BuildContext context) async {
    final r = await openRecipeEditor(context, title: item.name, lines: item.recipe, prepared: item);
    if (r == null) return;
    await FirestoreService().updatePreparedRecipe(item.id, r.lines, r.lines.isEmpty ? 0 : r.output);
  }

  Future<void> _produce(BuildContext context) async {
    final fs = FirestoreService();
    final all = await fs.inventoryItemsStream().first;
    if (!context.mounted) return;
    final stock = {for (final i in all) i.id: i};
    final ctrl = TextEditingController(text: exactText(item.recipeOutput));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSt) {
        final out = parseNumber(ctrl.text.trim().replaceAll(',', '.')) ?? 0;
        final draws = productionDraws(item, out, stock);
        final missing = missingRecipeLines(item, stock);
        final unitCost = preparedCostPrice(item, stock);
        final costLine = unitCost == null || out <= 0
            ? null
            : 'Себестоимость партии ≈ ${rub(unitCost * item.unit.convertTo(out, item.unit.priceUnit))} '
                '(${rub(unitCost)} за ${item.unit.priceUnit.label})';
        return AlertDialog(
          scrollable: true,
          title: Text('Приготовить: ${item.name}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Сколько приготовили, ${item.unit.label}'),
                onChanged: (_) => setSt(() {}),
              ),
              const SizedBox(height: 12),
              if (draws.isNotEmpty) ...[
                const Text('Спишется со склада:', style: TextStyle(fontWeight: FontWeight.w600)),
                for (final e in draws.entries)
                  Text(
                    '• ${stock[e.key]!.name} — ${stock[e.key]!.unit.formatWithLabel(e.value)}'
                    '${stock[e.key]!.quantity < e.value - 1e-6 ? ' (на складе ${stock[e.key]!.unit.formatWithLabel(stock[e.key]!.quantity)})' : ''}',
                    style: TextStyle(
                        fontSize: 13, color: stock[e.key]!.quantity < e.value - 1e-6 ? AppColors.warning : null),
                  ),
              ],
              if (missing > 0) ...[
                const SizedBox(height: 8),
                Text(
                    '$missing ${pluralRu(missing, 'продукт техкарты удалён', 'продукта техкарты удалены', 'продуктов техкарты удалены')} '
                    'со склада и не спишется — поправьте техкарту.',
                    style: TextStyle(fontSize: 13, color: AppColors.warning)),
              ],
              if (costLine != null) ...[
                const SizedBox(height: 8),
                Text(costLine, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: out > 0 ? () => Navigator.pop(ctx, true) : null, child: const Text('Приготовили')),
          ],
        );
      }),
    );
    final out = parseNumber(ctrl.text.trim().replaceAll(',', '.')) ?? 0;
    if (ok != true || out <= 0) return;
    try {
      await fs.producePrepared(item, out, employeeName: employee.name);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не получилось провести заготовку. Проверьте связь и повторите: ${humanError(e, lower: true)}')));
      }
      return;
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${item.name}: +${item.unit.formatWithLabel(out)}, продукты списаны')));
    }
  }
}
