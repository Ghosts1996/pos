import 'package:flutter/material.dart';

import '../models/inventory_models.dart';
import '../models/invoice_doc.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../utils/invoice_match.dart';
import '../utils/parse.dart';
import '../utils/stock_expiry.dart';
import 'editor_parts.dart';
import 'expiry_field.dart';

/// Продукт строки: со склада или новый, каким он станет.
InventoryItem lineTarget(InvoiceLine l, InventoryItem? item) => item ?? l.asNew;

/// Единица строки: что вписано в накладной, иначе — как у продукта.
InventoryUnit lineUnit(InvoiceLine l, InventoryItem? item) => l.unit ?? item?.unit ?? InventoryUnit.pcs;

/// Насколько подорожало к текущей цене закупки, %; null — не с чем сравнить.
double? lineJump(InvoiceLine l, InventoryItem? item) =>
    item == null || l.skip ? null : priceJumpPct(item.costPrice, l.costFor(item));

/// Строка прихода карточкой: что, сколько станет на складе, количество и
/// цена правятся прямо здесь, остальное — по нажатию.
class ReceivingLineCard extends StatefulWidget {
  final InvoiceLine line;
  final InventoryItem? item;

  /// Только что отсканировали — карточка подсвечена.
  final bool fresh;

  /// Товар уже стоит на складе: строку связываем с ним, остаток не меняем.
  final bool linkOnly;
  final VoidCallback onChanged;
  final VoidCallback onOpen;
  final VoidCallback onRemove;
  final VoidCallback onPack;

  const ReceivingLineCard({
    super.key,
    required this.line,
    required this.item,
    required this.onChanged,
    required this.onOpen,
    required this.onRemove,
    required this.onPack,
    this.fresh = false,
    this.linkOnly = false,
  });

  @override
  State<ReceivingLineCard> createState() => _ReceivingLineCardState();
}

class _ReceivingLineCardState extends State<ReceivingLineCard> {
  late final _qty = TextEditingController(text: _qtyOf());
  late final _price = TextEditingController(text: _priceOf());
  late final _sum = TextEditingController(text: _sumOf());
  final _sumFocus = FocusNode();
  final _qtyFocus = FocusNode();

  InvoiceLine get l => widget.line;
  String _qtyOf() => l.qty > 0 ? qtyText(l.qty) : '';
  String _sumOf() => l.sum > 0 ? numText(l.sum) : '';
  String _priceOf() => l.price > 0 ? numText(l.price) : '';

  @override
  void initState() {
    super.initState();
    _qtyFocus.addListener(() {
      if (_qtyFocus.hasFocus) _qty.selection = TextSelection(baseOffset: 0, extentOffset: _qty.text.length);
    });
  }

  @override
  void didUpdateWidget(ReceivingLineCard old) {
    super.didUpdateWidget(old);
    // Строку изменил сканер или окно правки, а не это поле.
    if ((parseNumber(_qty.text) ?? 0) != l.qty) _qty.text = _qtyOf();
    if ((parseNumber(_price.text) ?? 0) != l.price) _price.text = _priceOf();
    if (!_sumFocus.hasFocus && (parseNumber(_sum.text) ?? 0) != l.sum) _sum.text = _sumOf();
  }

  @override
  void dispose() {
    _qty.dispose();
    _price.dispose();
    _sum.dispose();
    _sumFocus.dispose();
    _qtyFocus.dispose();
    super.dispose();
  }

  void _step(int dir) {
    final step = lineUnit(l, widget.item).quickStep;
    final next = ((l.qty + dir * step) * 1000).roundToDouble() / 1000;
    if (next <= 0) return widget.onRemove();
    l.qty = next;
    _qty.text = _qtyOf();
    widget.onChanged();
  }

  /// «На складе 4 → станет 28 шт» — или что мешает посчитать.
  Widget _after() {
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    final known = widget.item != null, item = lineTarget(l, widget.item);
    final add = l.inStock(item);
    if (add == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: EditorTip(
          text: 'Сколько ${item.unit.label} в одной упаковке?',
          action: 'Указать',
          onAction: widget.onPack,
        ),
      );
    }
    final after = ((item.quantity + add) * 1000).roundToDouble() / 1000;
    final many = lineUnit(l, item) == InventoryUnit.pcs && item.unit != InventoryUnit.pcs;
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Text(
        [
          if (!known) 'новый продукт',
          if (many || !known) '+${qtyText(add)} ${item.unit.label}',
          if (known) 'на складе ${qtyText(item.quantity)} → станет ${qtyText(after)} ${item.unit.label}',
        ].join(' · '),
        style: known ? muted : muted.copyWith(color: AppColors.accent),
      ),
    );
  }

  Widget _badge(String text, Color color, {IconData? icon}) => Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(color: AppColors.wash(color, .13), borderRadius: BorderRadius.circular(8)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 15, color: color), const SizedBox(width: 5)],
          Flexible(child: Text(text, style: TextStyle(fontSize: 12.5, height: 1.25, fontWeight: FontWeight.w600, color: color))),
        ]),
      );

  Widget _amount(InventoryUnit unit, ButtonStyle style) => Row(
        children: [
          OutlinedButton(style: style, onPressed: () => _step(-1), child: const Icon(Icons.remove_rounded, size: 20, semanticLabel: 'Меньше')),
          const SizedBox(width: 5),
          Expanded(
            child: TextField(
              key: ValueKey('receive-qty-${l.itemId ?? l.name}'),
              controller: _qty,
              focusNode: _qtyFocus,
              textAlign: TextAlign.center,
              textInputAction: TextInputAction.next,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular),
              decoration: InputDecoration(
                labelText: unit.label,
                floatingLabelBehavior: FloatingLabelBehavior.always,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 12),
                isDense: true,
              ),
              onChanged: (v) {
                l.qty = (parseNumber(v) ?? 0).clamp(0, 1e6).toDouble();
                // Сначала вписали сумму, потом количество — цена из суммы.
                if (l.total > 0 && l.price == 0) l.setSum(l.total);
                widget.onChanged();
              },
            ),
          ),
          const SizedBox(width: 5),
          OutlinedButton(style: style, onPressed: () => _step(1), child: const Icon(Icons.add_rounded, size: 20, semanticLabel: 'Больше')),
        ],
      );

  /// Цена за единицу или сумма строки: на бумаге есть обе, вписать можно любую.
  Widget _money(String id, TextEditingController c, FocusNode? focus) => TextField(
        key: ValueKey('receive-$id-${l.itemId ?? l.name}'),
        controller: c,
        focusNode: focus,
        textInputAction: TextInputAction.next,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular),
        decoration: InputDecoration(
          labelText: id == 'sum' ? 'сумма, ₽' : '₽ за ${lineUnit(l, widget.item).label}',
          floatingLabelBehavior: FloatingLabelBehavior.always,
          hintText: id == 'sum' ? 'сумма' : 'цена',
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          isDense: true,
        ),
        onChanged: (v) {
          final x = (parsePrice(v) ?? 0).clamp(0, 1e8).toDouble();
          if (id == 'sum') {
            l.setSum(x);
          } else {
            l.price = x;
            l.total = 0;
          }
          widget.onChanged();
        },
      );

  /// Связываем с товаром склада: что в накладной и какой это товар у вас.
  Widget _link() {
    final item = widget.item;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: AppColors.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: AppColors.border)),
        child: InkWell(
          onTap: widget.onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(l.name, style: TextStyle(fontSize: 13.5, height: 1.3, color: AppColors.textMuted)),
                  const SizedBox(height: 3),
                  Text(
                    item?.name ?? 'Выбрать товар на складе',
                    style: TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600, color: item == null ? AppColors.accent : AppColors.textPrimary),
                  ),
                  if (item != null)
                    Text('${qtyText(item.quantity)} ${item.unit.label}, остаток не изменится', style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
                ]),
              ),
              Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
            ]),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.linkOnly) return _link();
    final item = widget.item, unit = lineUnit(l, item);
    final jump = lineJump(l, item);
    final short = l.fixed && l.scanned > 0 && l.scanned < l.qty;
    final full = l.fixed && l.scanned > 0 && l.scanned >= l.qty;
    final dense = OutlinedButton.styleFrom(
      minimumSize: const Size(42, 48),
      maximumSize: const Size(42, 56),
      padding: EdgeInsets.zero,
      side: BorderSide(color: AppColors.border),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    );
    return AnimatedContainer(
      duration: const Duration(milliseconds: 350),
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: widget.fresh ? AppColors.success : AppColors.border, width: widget.fresh ? 1.6 : 1),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: widget.onOpen,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 6, 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item?.name ?? (l.name.trim().isEmpty ? 'Без названия' : l.name),
                            style: TextStyle(
                              fontSize: 15.5,
                              height: 1.25,
                              fontWeight: FontWeight.w600,
                              color: l.skip ? AppColors.textMuted : AppColors.textPrimary,
                            ),
                          ),
                          if (l.skip)
                            Text('не приходуем', style: TextStyle(fontSize: 13, color: AppColors.textMuted))
                          else if (item == null && l.name.trim().isEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Text('Нажмите, чтобы выбрать продукт или вписать название',
                                  style: TextStyle(fontSize: 13, color: AppColors.accent)),
                            )
                          else
                            _after(),
                          Wrap(spacing: 6, children: [
                            if (jump != null && jump.abs() > 5 && !l.skip)
                              _badge(
                                '${jump > 0 ? 'дороже' : 'дешевле'} на ${qtyText(jump.abs())} % — было ${numText(item!.costPrice)} ₽/${item.unit.priceUnit.label}',
                                jump > 0 ? AppColors.danger : AppColors.success,
                                icon: jump > 0 ? Icons.trending_up_rounded : Icons.trending_down_rounded,
                              ),
                            if (l.expires != null)
                              _badge('годен до ${dayMonth(l.expires!)}.${l.expires!.year}',
                                  l.expires!.isBefore(DateTime.now()) ? AppColors.danger : AppColors.textMuted),
                            if (l.extra) _badge('нет в накладной, а привезли', AppColors.warning),
                            if (short || full)
                              _badge('отсканировано ${qtyText(l.scanned)} из ${qtyText(l.qty)}',
                                  full ? AppColors.success : AppColors.warning),
                          ]),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
                    const SizedBox(width: 6),
                  ],
                ),
              ),
            ),
            if (!l.skip)
              // Числа и так крупные: на терминале с шрифтом ×1,6 длинные не
              // поместились бы в поле.
              MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.2,
                child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
                child: LayoutBuilder(builder: (_, box) {
                  final money = [Expanded(child: _money('price', _price, null)), const SizedBox(width: 8), Expanded(child: _money('sum', _sum, _sumFocus))];
                  return box.maxWidth >= 500
                      ? Row(children: [SizedBox(width: 210, child: _amount(unit, dense)), const SizedBox(width: 12), ...money])
                      : Column(children: [_amount(unit, dense), const SizedBox(height: 10), Row(children: money)]);
                }),
              ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Что сделали в окне строки.
enum LineAction { done, pick, remove }

/// Окно строки: продукт, единица, сколько в упаковке, срок годности.
Future<LineAction?> showLineSheet(BuildContext context, InvoiceLine line, InventoryItem? item) =>
    showModalBottomSheet<LineAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _LineSheet(line: line, item: item),
    );

class _LineSheet extends StatefulWidget {
  final InvoiceLine line;
  final InventoryItem? item;
  const _LineSheet({required this.line, required this.item});

  @override
  State<_LineSheet> createState() => _LineSheetState();
}

class _LineSheetState extends State<_LineSheet> {
  InvoiceLine get l => widget.line;
  InventoryItem? get item => widget.item;
  late final _name = TextEditingController(text: l.name);
  late final _qty = TextEditingController(text: l.qty > 0 ? qtyText(l.qty) : '');
  late final _price = TextEditingController(text: l.price > 0 ? numText(l.price) : '');
  late final _pack = TextEditingController(text: _packOf());
  late final _category = TextEditingController(text: l.category);
  InventoryItem get _target => lineTarget(l, item);

  String _packOf() {
    if (!_needsPack) return '';
    final one = l.perOne(_target);
    return one == null ? '' : qtyText(one);
  }

  /// Привезли штуками, а остаток в литрах или граммах.
  bool get _needsPack => lineUnit(l, item) == InventoryUnit.pcs && _target.unit != InventoryUnit.pcs;

  @override
  void dispose() {
    for (final c in [_name, _qty, _price, _pack, _category]) {
      c.dispose();
    }
    super.dispose();
  }

  void _close(LineAction a) => Navigator.of(context).pop(a);

  Widget _units(InventoryUnit value, ValueChanged<InventoryUnit> set) => ChoiceBar<InventoryUnit>(
        items: [
          for (final u in const [InventoryUnit.pcs, InventoryUnit.kg, InventoryUnit.g, InventoryUnit.l, InventoryUnit.ml])
            ChoiceBarItem(u, u.label),
        ],
        value: value,
        onChanged: (u) => setState(() {
          set(u);
          _pack.text = _packOf();
        }),
      );

  @override
  Widget build(BuildContext context) {
    final unit = lineUnit(l, item);
    final cost = l.costFor(_target);
    const number = TextInputType.numberWithOptions(decimal: true);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
          children: [
            Text(item?.name ?? 'Новый продукт', style: const TextStyle(fontSize: 19, height: 1.25, fontWeight: FontWeight.w600)),
            const SizedBox(height: 14),
            if (item == null) ...[
              TextField(
                key: const Key('line-name'),
                controller: _name,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(labelText: 'Название'),
                onChanged: (v) => l.name = v,
              ),
              const SizedBox(height: 4),
            ],
            EditorRow(
              key: const Key('line-product'),
              label: 'Продукт склада',
              value: item?.name ?? 'Создать новый',
              muted: item == null,
              last: item == null,
              onTap: () => _close(LineAction.pick),
            ),
            if (item != null && l.name.trim().isNotEmpty && l.name.trim() != item!.name)
              EditorHint('В накладной: ${l.name}'),
            if (item == null) ...[
              const SizedBox(height: 8),
              TextField(
                key: const Key('line-category'),
                controller: _category,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(labelText: 'Категория склада', hintText: 'Бар, Бакалея, Молочное…'),
                onChanged: (v) => l.category = v.trim(),
              ),
              const SizedBox(height: 14),
              Text('Остаток на складе ведём в', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
              const SizedBox(height: 6),
              _units(_target.unit, (u) => l.newUnit = u),
            ],
            const SizedBox(height: 14),
            Text('Привезли в', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
            const SizedBox(height: 6),
            _units(unit, (u) {
              l
                ..unit = u
                ..unitLabel = u.label;
            }),
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('line-qty'),
                    controller: _qty,
                    keyboardType: number,
                    decoration: InputDecoration(labelText: 'Количество, ${unit.label}'),
                    onChanged: (v) => setState(() => l.qty = (parseNumber(v) ?? 0).clamp(0, 1e6).toDouble()),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const Key('line-price'),
                    controller: _price,
                    keyboardType: number,
                    decoration: InputDecoration(labelText: '₽ за ${unit.label}, с НДС'),
                    onChanged: (v) => setState(() => l.price = (parsePrice(v) ?? 0).clamp(0, 1e8).toDouble()),
                  ),
                ),
              ],
            ),
            if (_needsPack) ...[
              const SizedBox(height: 14),
              TextField(
                key: const Key('line-pack'),
                controller: _pack,
                keyboardType: number,
                decoration: InputDecoration(labelText: 'В одной упаковке, ${_target.unit.label}'),
                onChanged: (v) => setState(() => l.pack = (parseNumber(v) ?? 0).clamp(0, 1e6).toDouble()),
              ),
            ],
            if (cost > 0) EditorHint('Закупка: ${numText(cost)} ₽ за ${_target.unit.priceUnit.label}'),
            if (l.price <= 0) const EditorHint('Цену можно не вписывать — тогда цена закупки останется прежней.'),
            const SizedBox(height: 14),
            ExpiryField(value: l.expires, onChanged: (d) => setState(() => l.expires = d)),
            const SizedBox(height: 14),
            FilledButton(
              key: const Key('line-done'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => _close(LineAction.done),
              child: const Text('Готово'),
            ),
            const SizedBox(height: 4),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              children: [
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                  onPressed: () {
                    l.skip = !l.skip;
                    _close(LineAction.done);
                  },
                  child: Text(l.skip ? 'Вернуть в приход' : 'Не приходовать'),
                ),
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(48, 48), foregroundColor: AppColors.danger),
                  onPressed: () => _close(LineAction.remove),
                  child: const Text('Удалить строку'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
