import 'dart:async';

import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/inventory_models.dart';
import '../../models/purchase_order.dart';
import '../../services/printer_service.dart';
import '../../services/purchase_service.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/purchase_plan.dart';
import '../../utils/table_label.dart' show pluralRu;
import '../../widgets/printer_issue_snack.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/empty_state_card.dart';
import 'receiving_screen.dart';

/// «Что заказать» (SaaS): касса сама собирает заявку — по блюдам в стопе, по
/// порогу «мало на складе» и по расходу. ИИ для этого не нужен.
class PurchaseScreen extends StatefulWidget {
  /// Тесты подменяют данные.
  final Future<PurchaseData> Function()? load;
  final List<String> Function(List<PurchaseLine>)? place;
  const PurchaseScreen({super.key, this.load, this.place});

  @override
  State<PurchaseScreen> createState() => _PurchaseScreenState();
}

class _PurchaseScreenState extends State<PurchaseScreen> {
  static const _choices = [3, 7, 14];

  PurchaseData? _data;
  PurchasePlan _plan = const PurchasePlan();
  Object? _error;
  int _days = 3;

  /// Поправили руками или сняли галочку — помним, пока экран открыт.
  final Map<String, double> _qty = {};
  final Set<String> _skip = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final d = await (widget.load ?? PurchaseData.load)();
      if (!mounted) return;
      setState(() {
        _data = d;
        _plan = d.plan(_days);
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  /// Список заказов в пути поменялся — заявку пересчитываем сразу, на месте.
  void _apply(List<PurchaseOrder> orders) {
    final d = _data!;
    final t = PurchaseOrder.track(orders, d.receipts, d.stock, DateTime.now());
    setState(() {
      _data = d.withOrders(orders, t.onWay);
      _plan = _data!.plan(_days);
      _qty.clear();
    });
  }

  void _drop(Set<String> ids, {String status = 'cancelled'}) {
    for (final id in ids) {
      unawaited(PurchaseData.setOrderStatus(id, status).catchError((Object _) {}));
    }
    if (mounted) _apply([for (final o in _data!.orders) if (!ids.contains(o.id)) o]);
  }

  /// Привезли: открываем приход, уже заполненный по заказу.
  Future<void> _receive(PurchaseOrder o) async {
    final ok = await Navigator.of(context)
        .push<bool>(MaterialPageRoute(builder: (_) => ReceivingScreen(doc: o.toInvoice(_data!.stock))));
    if (ok != true || !mounted) return;
    unawaited(PurchaseData.setOrderStatus(o.id, 'received').catchError((Object _) {}));
    await _load();
  }

  Future<void> _openOrder(PurchaseOrder o) async {
    final what = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _OrderSheet(order: o),
    );
    if (!mounted) return;
    if (what == 'receive') await _receive(o);
    if (what == 'cancel') _drop({o.id});
  }

  double _q(PurchaseLine l) => _qty[l.item.id] ?? l.order;
  double _cost(PurchaseLine l) => l.item.costPrice > 0 ? l.item.costOf(_q(l), l.item.unit) : 0;
  List<PurchaseLine> get _chosen => [
        for (final l in _plan.lines)
          if (!_skip.contains(l.item.id))
            PurchaseLine(item: l.item, order: _q(l), pack: l.pack, dishes: l.dishes, supplier: l.supplier),
      ];

  String get _venue => VenueService.instance.cached.name;

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  /// Отправить: на Android — окно «Поделиться», на Windows — в буфер обмена.
  Future<void> _send(List<PurchaseLine> lines) async {
    final text = PurchasePlan.text(lines, venue: _venue);
    // Отправленное помним «в пути»: второй сотрудник не закажет то же самое.
    void remember(String how) {
      final ids = (widget.place ?? PurchaseData.placeOrders)(lines);
      final now = DateTime.now();
      final groups = <String, List<PurchaseLine>>{};
      for (final l in lines) {
        (groups[l.supplier] ??= []).add(l);
      }
      _apply([
        for (final (k, own) in groups.values.indexed) PurchaseOrder.of(own, id: ids[k], at: now),
        ..._data!.orders,
      ]);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 8),
        content: Text(how),
        action: SnackBarAction(label: 'Не отправили', onPressed: () => _drop(ids.toSet())),
      ));
    }

    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await AndroidIntent(
          action: 'android.intent.action.SEND',
          type: 'text/plain',
          arguments: {'android.intent.extra.TEXT': text},
        ).launchChooser('Отправить заказ');
        if (mounted) remember('Записали как заказанное — ждём поставку');
        return;
      } catch (_) {
        // Не открылось — заказ всё равно не теряем.
      }
    }
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) remember('Заказ скопирован — вставьте его в чат с поставщиком');
  }

  Future<void> _print() async {
    final printer = activeReceiptPrinter;
    if (printer == null) return _say(noPrinterText());
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    try {
      await printer.printReport(ReportPrint(
        title: 'ЗАКАЗ',
        subtitle: [if (_venue.isNotEmpty) _venue],
        lines: [
          for (final l in _chosen) ...[ReportLine(l.item.name), ReportLine('', right: l.amountText)],
        ],
        footer: '${two(now.day)}.${two(now.month)} ${two(now.hour)}:${two(now.minute)}',
      ));
      if (mounted) _say('Заказ отправлен на принтер');
    } catch (e) {
      if (mounted) _say('Не удалось напечатать: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _edit(PurchaseLine l) async {
    final known = {..._data!.suppliers.values.where((s) => s.isNotEmpty)}.toList()..sort();
    final r = await showDialog<(double, String)>(
        context: context,
        builder: (_) => _QtyDialog(item: l.item, value: _q(l), supplier: l.supplier, known: known));
    if (r == null || !mounted) return;
    final (v, who) = r;
    if (who != l.supplier) {
      unawaited(PurchaseData.setSupplier(l.item.id, who).catchError((Object _) {}));
      _data = _data!.withSupplier(l.item.id, who);
      _plan = _data!.plan(_days);
    }
    setState(() {
      if (v <= 0) {
        _skip.add(l.item.id);
      } else {
        _skip.remove(l.item.id);
        _qty[l.item.id] = v;
      }
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('Что заказать'),
          actions: [
            if (_plan.lines.isNotEmpty)
              IconButton(
                key: const Key('purchase-print'),
                tooltip: 'Напечатать',
                icon: const Icon(Icons.print_outlined),
                onPressed: _chosen.isEmpty ? null : _print,
              ),
          ],
        ),
        body: _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(humanError(_error), textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    FilledButton(onPressed: _load, child: const Text('Повторить')),
                  ]),
                ),
              )
            : _data == null
                ? const Center(child: CircularProgressIndicator())
                : CenteredBody(maxWidth: 760, child: _body()),
        bottomNavigationBar: _data == null || _plan.lines.isEmpty ? null : _bar(),
      );

  Widget _body() {
    // По поставщикам: каждому — свой список. Без поставщика — в конце.
    final groups = <String, List<PurchaseLine>>{};
    for (final l in _plan.lines) {
      (groups[l.supplier] ??= []).add(l);
    }
    // Сначала те, без чьих продуктов блюда уже не продать.
    bool urgent(String n) => groups[n]!.any((l) => l.dishes.isNotEmpty);
    final names = groups.keys.toList()
      ..sort((a, b) => urgent(a) != urgent(b)
          ? (urgent(a) ? -1 : 1)
          : a.isEmpty == b.isEmpty
              ? a.toLowerCase().compareTo(b.toLowerCase())
              : (a.isEmpty ? 1 : -1));
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        if (_plan.stopped.isNotEmpty) ...[_stopped(), const SizedBox(height: 18)],
        if (_data!.orders.isNotEmpty)
          EditorSection(title: 'В пути', padding: EdgeInsets.zero, children: [
            for (final (k, o) in _data!.orders.indexed) ...[
              if (k > 0) Divider(height: 1, color: AppColors.border),
              _orderRow(o),
            ],
          ]),
        Text('ЗАПАС НА', style: AppFonts.overline),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final d in _choices)
            ChoiceChip(
              key: Key('purchase-days-$d'),
              showCheckmark: false,
              label: Text('$d ${pluralRu(d, 'день', 'дня', 'дней')}'),
              selected: _days == d,
              onSelected: (_) => setState(() {
                _days = d;
                _qty.clear();
                _plan = _data!.plan(d);
              }),
            ),
        ]),
        const SizedBox(height: 18),
        if (_plan.lines.isEmpty)
          EmptyStateCard(
            icon: Icons.check_circle_outline_rounded,
            title: 'Докупать нечего',
            text: _data!.onWay.isNotEmpty
                ? 'Всё нужное уже заказано и в пути.'
                : _data!.perDay.isEmpty
                ? 'Продуктов хватает на все блюда. Когда пойдут продажи, касса посчитает и запас по расходу.'
                : 'Продуктов хватает на ${pluralRu(_days, 'ближайший', 'ближайшие', 'ближайшие')} '
                    '$_days ${pluralRu(_days, 'день', 'дня', 'дней')}.',
          ),
        for (final name in names)
          EditorSection(
            title: name.isEmpty ? (names.length == 1 ? 'Купить' : 'Поставщик не указан') : name,
            padding: EdgeInsets.zero,
            children: [
              for (final (k, l) in groups[name]!.indexed) ...[
                if (k > 0) Divider(height: 1, color: AppColors.border),
                _row(l),
              ],
              if (names.length > 1) ...[Divider(height: 1, color: AppColors.border), _supplierBar(name)],
            ],
          ),
        if (_plan.cook.isNotEmpty)
          EditorSection(title: 'Приготовить', children: [
            for (final (i, q) in _plan.cook)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(children: [
                  Expanded(child: Text(i.name, style: const TextStyle(fontSize: 15))),
                  const SizedBox(width: 12),
                  Text(i.unit.formatWithLabel(PurchasePlan.roundUp(q, i.unit, 0)),
                      style: const TextStyle(fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular)),
                ]),
              ),
            const EditorHint('Это заготовки: их не покупают. Продукты для них уже в списке выше.'),
          ]),
      ],
    );
  }

  Widget _orderRow(PurchaseOrder o) {
    final late = o.staleAt(DateTime.now());
    final n = o.lines.length;
    return InkWell(
      key: Key('order-${o.id}'),
      onTap: () => _openOrder(o),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(o.supplier.isEmpty ? 'Заказ' : o.supplier,
                  style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Text('$n ${pluralRu(n, 'продукт', 'продукта', 'продуктов')} · ${orderedAgo(o.createdAt, DateTime.now())}',
                  style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
              if (late)
                Text('Давно не приезжает — продукты снова в заявке',
                    style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.warning)),
            ]),
          ),
          const SizedBox(width: 12),
          OutlinedButton(
            key: Key('receive-${o.id}'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44), padding: const EdgeInsets.symmetric(horizontal: 16)),
            onPressed: () => _receive(o),
            child: const Text('Принять'),
          ),
        ]),
      ),
    );
  }

  /// Заказ одному поставщику: сумма и «Отправить».
  Widget _supplierBar(String name) {
    final own = [for (final l in _chosen) if (l.supplier == name) l];
    final sum = own.fold(0.0, (s, l) => s + l.cost);
    return InkWell(
      key: Key('purchase-send-$name'),
      onTap: own.isEmpty ? null : () => _send(own),
      child: Container(
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Row(children: [
          Expanded(
            child: Text('Отправить этот заказ',
                style: TextStyle(
                    fontSize: 14.5, fontWeight: FontWeight.w600, color: own.isEmpty ? AppColors.textMuted : AppColors.accent)),
          ),
          if (sum > 0)
            Text(rub(sum.roundToDouble()),
                style: TextStyle(fontSize: 14, color: AppColors.textMuted, fontFeatures: AppFonts.tabular)),
        ]),
      ),
    );
  }

  Widget _stopped() {
    final n = _plan.stopped.length;
    const show = 6;
    return Container(
      key: const Key('purchase-stopped'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: AppColors.wash(AppColors.warning, .11),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('$n ${pluralRu(n, 'блюдо не продать', 'блюда не продать', 'блюд не продать')} — нет продуктов',
            style: const TextStyle(fontSize: 16.5, height: 1.25, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text([..._plan.stopped.take(show), if (n > show) 'и ещё ${n - show}'].join(', '),
            style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted)),
      ]),
    );
  }

  Widget _row(PurchaseLine l) {
    final on = !_skip.contains(l.item.id), i = l.item;
    final left = l.daysLeft;
    final why = [
      'осталось ${i.unit.formatWithLabel(i.quantity)}',
      if (left != null && l.dishes.isEmpty) left == 0 ? 'меньше чем на день' : 'хватит на $left ${pluralRu(left, 'день', 'дня', 'дней')}',
    ].join(' · ');
    return InkWell(
      key: Key('purchase-${i.id}'),
      onTap: () => _edit(l),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 16, 8),
        child: Row(children: [
          Checkbox(
            value: on,
            semanticLabel: 'Заказать ${i.name}',
            onChanged: (v) => setState(() => v == true ? _skip.remove(i.id) : _skip.add(i.id)),
          ),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(i.name,
                  style: TextStyle(
                      fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600, color: on ? null : AppColors.textMuted)),
              const SizedBox(height: 2),
              Text(why, style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
              if (l.dishes.isNotEmpty)
                Text(
                  'не хватает на: ${[...l.dishes.take(3), if (l.dishes.length > 3) 'ещё ${l.dishes.length - 3}'].join(', ')}',
                  style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.warning),
                ),
            ]),
          ),
          const SizedBox(width: 12),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .34),
            child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(PurchaseLine.amount(i, _q(l), l.pack),
                  textAlign: TextAlign.end,
                  style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                      color: on ? null : AppColors.textMuted,
                      fontFeatures: AppFonts.tabular)),
              if (_cost(l) > 0)
                Text('≈ ${rub(_cost(l).roundToDouble())}',
                    style: TextStyle(fontSize: 13, color: AppColors.textMuted, fontFeatures: AppFonts.tabular)),
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _bar() {
    final lines = _chosen, sum = lines.fold(0.0, (s, l) => s + l.cost);
    return Material(
      color: AppColors.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: AppColors.border))),
        child: SafeArea(
          top: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Row(children: [
                  if (sum > 0) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .36),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('ПРИМЕРНО', style: AppFonts.overline),
                          const SizedBox(height: 2),
                          Text(rub(sum.roundToDouble()),
                              key: const Key('purchase-sum'),
                              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
                        ]),
                      ),
                    ),
                    const SizedBox(width: 14),
                  ],
                  Expanded(
                    child: FilledButton(
                      key: const Key('purchase-send'),
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: lines.isEmpty ? null : () => _send(lines),
                      child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(lines.isEmpty ? 'Отметьте продукты' : 'Отправить заказ · ${lines.length}', maxLines: 1)),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// «сегодня», «вчера», «3 дня назад» — когда отправили заказ.
@visibleForTesting
String orderedAgo(DateTime at, DateTime now) {
  final d = DateUtils.dateOnly(now).difference(DateUtils.dateOnly(at)).inHours / 24;
  final n = d.round();
  if (n <= 0) return 'заказали сегодня';
  if (n == 1) return 'заказали вчера';
  return 'заказали $n ${pluralRu(n, 'день', 'дня', 'дней')} назад';
}

class _OrderSheet extends StatelessWidget {
  final PurchaseOrder order;
  const _OrderSheet({required this.order});

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(order.supplier.isEmpty ? 'Заказ' : order.supplier,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text(orderedAgo(order.createdAt, DateTime.now()), style: TextStyle(color: AppColors.textMuted)),
          const SizedBox(height: 12),
          for (final l in order.lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: Text(l.name, style: const TextStyle(fontSize: 15))),
                const SizedBox(width: 12),
                Text(l.unit.formatWithLabel(l.qty),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, fontFeatures: AppFonts.tabular)),
              ]),
            ),
          const SizedBox(height: 16),
          FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(context, 'receive'),
              child: const Text('Привезли — принять')),
          const SizedBox(height: 4),
          TextButton(
              key: const Key('order-cancel'),
              onPressed: () => Navigator.pop(context, 'cancel'),
              child: const Text('Отменить заказ')),
        ]),
      );
}

class _QtyDialog extends StatefulWidget {
  final InventoryItem item;
  final double value;
  final String supplier;
  final List<String> known;
  const _QtyDialog({required this.item, required this.value, this.supplier = '', this.known = const []});

  @override
  State<_QtyDialog> createState() => _QtyDialogState();
}

class _QtyDialogState extends State<_QtyDialog> {
  late final _c = TextEditingController(text: exactText(widget.value))
    ..selection = TextSelection(baseOffset: 0, extentOffset: exactText(widget.value).length);
  late final _who = TextEditingController(text: widget.supplier);
  String? _error;

  @override
  void dispose() {
    _c.dispose();
    _who.dispose();
    super.dispose();
  }

  /// Поставщики, у которых уже брали: по первым буквам, до четырёх.
  List<String> get _offers {
    final q = _who.text.trim().toLowerCase();
    return [for (final s in widget.known) if (s.toLowerCase() != q && s.toLowerCase().contains(q)) s].take(4).toList();
  }

  void _ok() {
    final v = parseNumber(_c.text);
    if (v == null || v < 0) return setState(() => _error = 'Впишите число');
    Navigator.pop(context, (v, _who.text.trim()));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.item.name),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
            key: const Key('purchase-qty'),
            controller: _c,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: 'Сколько заказать, ${widget.item.unit.label}', errorText: _error),
            onSubmitted: (_) => _ok(),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('purchase-supplier'),
            controller: _who,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'У кого берёте', hintText: 'Поставщик'),
            onChanged: (_) => setState(() {}),
          ),
          if (_offers.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final s in _offers)
                ActionChip(label: Text(s, overflow: TextOverflow.ellipsis), onPressed: () => setState(() => _who.text = s)),
            ]),
          ],
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(key: const Key('purchase-qty-ok'), onPressed: _ok, child: const Text('Готово')),
        ],
      );
}
