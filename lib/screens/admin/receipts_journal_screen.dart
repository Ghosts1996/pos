import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/inventory_models.dart';
import '../../services/people_directory.dart';
import '../../services/receipts_journal.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/table_label.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/stock_expiry.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/expiry_field.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/supplier_pay.dart';
import 'receipt_edit_screen.dart';
import 'supplier_debts_screen.dart';

String _two(int n) => n.toString().padLeft(2, '0');
String _day(DateTime d) => '${_two(d.day)}.${_two(d.month)}.${d.year}';
String _time(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

String _lines(int n) => '$n ${pluralRu(n, 'позиция', 'позиции', 'позиций')}';

/// Касса · Админ · «Склад» → «Журнал поступлений» (только SaaS): что, когда и
/// от кого пришло; внутри — исправить количество, цену, срок, поставщика или
/// отменить. Тот же журнал — в кабинете на сайте.
class ReceiptsJournalScreen extends StatefulWidget {
  const ReceiptsJournalScreen({super.key});

  @override
  State<ReceiptsJournalScreen> createState() => _ReceiptsJournalScreenState();
}

class _ReceiptsJournalScreenState extends State<ReceiptsJournalScreen> {
  static const _page = 300;
  int _limit = _page;
  String _query = '';
  bool _unpaid = false;
  late final _debts = ReceiptsJournal.debts();
  late Stream<List<InventoryMovement>> _stream = ReceiptsJournal.stream(limit: _limit);

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Журнал поступлений')),
          body: StreamBuilder<List<InventoryMovement>>(
            stream: _stream,
            builder: (context, snap) {
              if (!snap.hasData) return DataWait(snap.error);
              final moves = snap.data!;
              final more = moves.length >= _limit;
              final docs = ReceiptsJournal.group(moves, whole: !more);
              final shown = _query.isEmpty
                  ? docs
                  : [
                      for (final d in docs)
                        if (searchMatches(_query, [d.supplier, d.lines.first.reason, _day(d.at), for (final l in d.lines) l.itemName])) d,
                    ];
              return Column(children: [
                Padding(
                  padding: centeredListPadding(context, maxWidth: 760, horizontal: 4, top: 0, bottom: 0),
                  child: ListSearchField(hint: 'Поставщик, продукт или номер', onChanged: (v) => setState(() => _query = v)),
                ),
                StreamBuilder<List<ReceiptDoc>>(
                  stream: _debts,
                  builder: (context, snap) => _debtBar(snap.data ?? const []),
                ),
                Expanded(
                  child: _unpaid
                      ? StreamBuilder<List<ReceiptDoc>>(
                          stream: _debts,
                          builder: (context, snap) => snap.hasData
                              ? _list([
                                  for (final d in snap.data!.reversed)
                                    if (_query.isEmpty || searchMatches(_query, [d.supplier, d.lines.first.reason, _day(d.at), for (final l in d.lines) l.itemName])) d,
                                ], false)
                              : DataWait(snap.error),
                        )
                      : _list(shown, more),
                ),
              ]);
            },
          ),
        ),
      );

  /// Сколько всего должны и переключатель «Все / Не оплачены».
  Widget _debtBar(List<ReceiptDoc> debts) {
    final sum = debts.fold<double>(0, (a, d) => a + d.debt);
    return Padding(
      padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 6),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SupplierDebtCard(
          sum: sum,
          late: debts.fold<double>(0, (a, d) => a + (d.late() ? d.debt : 0)),
          count: debts.length,
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SupplierDebtsScreen())),
        ),
        if (debts.isNotEmpty || _unpaid) ...[
          const SizedBox(height: 8),
          Wrap(spacing: 8, children: [
            ChoiceChip(label: const Text('Все'), selected: !_unpaid, onSelected: (_) => setState(() => _unpaid = false)),
            ChoiceChip(
                key: const Key('journal-unpaid'),
                label: Text('Не оплачены ${debts.length}'),
                selected: _unpaid,
                onSelected: (_) => setState(() => _unpaid = true)),
          ]),
        ],
      ]),
    );
  }

  Widget _list(List<ReceiptDoc> docs, bool more) {
    if (docs.isEmpty && !more) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            _unpaid && _query.isEmpty ? 'Всё оплачено, долгов нет' : _query.isEmpty ? 'Поступлений ещё не было. Проведите приход, и он появится здесь.' : 'Ничего не нашлось',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15.5, height: 1.4, color: AppColors.textMuted),
          ),
        ),
      );
    }
    final rows = <Widget>[];
    String? day;
    for (final d in docs) {
      final date = _day(d.at);
      if (date != day) {
        day = date;
        final sum = docs.where((x) => _day(x.at) == date).fold<double>(0, (a, x) => a + x.sum);
        rows.add(Padding(
          padding: EdgeInsets.fromLTRB(6, rows.isEmpty ? 6 : 16, 6, 8),
          child: Row(children: [
            Expanded(child: Text(date, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.2))),
            if (sum > 0)
              Text(rub(sum),
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.textMuted, fontFeatures: const [FontFeature.tabularFigures()])),
          ]),
        ));
      }
      rows.add(_DocCard(
        key: ValueKey(d.id),
        doc: d,
        onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReceiptScreen(id: d.id, first: d, limit: _limit))),
      ));
    }
    if (more) {
      rows.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: OutlinedButton(
          onPressed: () => setState(() {
            _limit += _page;
            _stream = ReceiptsJournal.stream(limit: _limit);
          }),
          child: const Text('Показать раньше'),
        ),
      ));
    }
    return ListView.builder(
      padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28),
      itemCount: rows.length,
      itemBuilder: (_, i) => rows[i],
    );
  }
}

class _DocCard extends StatelessWidget {
  final ReceiptDoc doc;
  final VoidCallback onTap;
  const _DocCard({super.key, required this.doc, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final live = doc.live;
    final names = live.take(3).map((l) => l.itemName).join(', ');
    final off = live.isEmpty;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 16, 14),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(doc.supplier.isEmpty ? 'Поставщик не указан' : doc.supplier,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 16.5,
                          height: 1.25,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.2,
                          color: off || doc.supplier.isEmpty ? AppColors.textMuted : AppColors.textPrimary)),
                  const SizedBox(height: 4),
                  Text(off ? 'Поступление отменено' : '$names${live.length > 3 ? ' и ещё ${live.length - 3}' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
                  if (doc.note.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(doc.note,
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13.5, color: AppColors.accent)),
                    ),
                ]),
              ),
              const SizedBox(width: 14),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(off || doc.sum <= 0 ? 'без цены' : rub(doc.sum),
                    style: TextStyle(
                        fontSize: off || doc.sum <= 0 ? 14 : 17,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                        color: off || doc.sum <= 0 ? AppColors.textMuted : AppColors.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()])),
                if (!off && doc.sum > 0) Padding(padding: const EdgeInsets.only(top: 4), child: PayMark(doc)),
                const SizedBox(height: 4),
                Text(off ? _time(doc.at) : '${_time(doc.at)}, ${_lines(live.length)}', style: TextStyle(fontSize: 13.5, color: AppColors.textMuted)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Одно поступление: строки, поставщик, исправления.
class ReceiptScreen extends StatefulWidget {
  final String id;
  final ReceiptDoc first;
  final int limit;
  const ReceiptScreen({super.key, required this.id, required this.first, required this.limit});

  @override
  State<ReceiptScreen> createState() => _ReceiptScreenState();
}

class _ReceiptScreenState extends State<ReceiptScreen> {
  late final _stream = ReceiptsJournal.stream(limit: widget.limit);
  bool _busy = false;

  void _say(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _run(Future<String> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      _say(await work());
    } catch (e) {
      _say(humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editSupplier(ReceiptDoc doc) async {
    final c = TextEditingController(text: doc.supplier);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Поставщик'),
        content: TextField(
          key: const Key('journal-supplier'),
          controller: c,
          autofocus: true,
          maxLength: 120,
          decoration: const InputDecoration(labelText: 'От кого пришло', counterText: ''),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Сохранить')),
        ],
      ),
    );
    if (v == null || v.trim() == doc.supplier) return;
    await _run(() async {
      await ReceiptsJournal.setSupplier(doc, v);
      return 'Поставщик сохранён';
    });
  }

  Future<void> _cancelAll(ReceiptDoc doc) async {
    final n = doc.live.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Отменить поступление?'),
        content: Text('${_lines(n)[0].toUpperCase()}${_lines(n).substring(1)} уйдут со склада, как будто товар не приходил. '
            'Запись останется в журнале с пометкой «отменено».'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Оставить')),
          FilledButton(
            key: const Key('journal-cancel-yes'),
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger, foregroundColor: AppColors.on(AppColors.danger)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Отменить поступление'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _run(() async {
      await ReceiptsJournal.cancel(doc, employeeName: Pd.actorName);
      return 'Поступление отменено';
    });
  }

  Future<void> _edit(ReceiptDoc doc) async {
    final done = await Navigator.of(context).push<String>(MaterialPageRoute(builder: (_) => ReceiptEditScreen(doc: doc)));
    if (done != null) _say(done);
  }

  Future<void> _editLine(InventoryMovement line) async {
    final done = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _LineSheet(line: line),
    );
    if (done != null) _say(done);
  }

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Поступление')),
          body: StreamBuilder<List<InventoryMovement>>(
            stream: _stream,
            builder: (context, snap) {
              // Пока журнал не перечитан — то, что было в списке.
              final doc = snap.hasData
                  ? // Ищем по строке: приход вручную получает номер, когда в него
                  // дописывают второй товар.
                  ReceiptsJournal.group(snap.data!).where((d) => d.id == widget.id || d.lines.any((l) => l.id == widget.first.lines.first.id)).firstOrNull ?? widget.first
                  : widget.first;
              final live = doc.live;
              return ListView(
                padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28),
                children: [
                  _head(doc),
                  if (doc.sum > 0 || doc.pays.isNotEmpty) ...[const SizedBox(height: 10), SupplierPayBlock(doc: doc)],
                  const SizedBox(height: 12),
                  // Ошиблись или привезли ещё — накладную правят, а не отменяют.
                  FilledButton.icon(
                    key: const Key('journal-edit'),
                    onPressed: _busy ? null : () => _edit(doc),
                    icon: Icon(live.isEmpty ? Icons.settings_backup_restore_rounded : Icons.edit_rounded, size: 20),
                    label: Text(live.isEmpty ? 'Вернуть накладную' : 'Редактировать накладную'),
                  ),
                  const SizedBox(height: 12),
                  Material(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(24),
                    clipBehavior: Clip.antiAlias,
                    child: Column(children: [
                      for (final (i, l) in doc.shown.indexed) ...[
                        if (i > 0) const Divider(indent: 18, endIndent: 18),
                        _line(l),
                      ],
                    ]),
                  ),
                  if (live.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text('Нажмите на продукт, чтобы исправить только его.',
                        textAlign: TextAlign.center, style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
                    const SizedBox(height: 18),
                    OutlinedButton(
                      key: const Key('journal-cancel'),
                      style: OutlinedButton.styleFrom(foregroundColor: AppColors.danger),
                      onPressed: _busy ? null : () => _cancelAll(doc),
                      child: const Text('Отменить поступление'),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      );

  Widget _head(ReceiptDoc doc) => RaisedPanel(
        padding: const EdgeInsets.fromLTRB(20, 16, 10, 16),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(doc.supplier.isEmpty ? 'Поставщик не указан' : doc.supplier,
                  style: const TextStyle(fontSize: 19, height: 1.2, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
              const SizedBox(height: 4),
              Text(
                  [
                    '${_day(doc.at)} в ${_time(doc.at)}',
                    if (doc.note.isNotEmpty) doc.note,
                    if (doc.who.isNotEmpty) doc.who,
                  ].join(', '),
                  style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted)),
              const SizedBox(height: 12),
              Text(doc.live.isEmpty ? 'Отменено' : (doc.sum > 0 ? rub(doc.sum) : 'Цены не указаны'),
                  style: TextStyle(
                      fontSize: 30,
                      height: 1.1,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -1,
                      color: doc.live.isEmpty ? AppColors.danger : AppColors.textPrimary,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ),
          if (doc.live.isNotEmpty)
            IconButton(
              key: const Key('journal-edit-supplier'),
              tooltip: 'Изменить поставщика',
              icon: Icon(Icons.edit_outlined, color: AppColors.accent),
              onPressed: _busy ? null : () => _editSupplier(doc),
            ),
        ]),
      );

  Widget _line(InventoryMovement l) {
    final off = l.cancelled;
    final muted = TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted);
    return InkWell(
      onTap: off || _busy ? null : () => _editLine(l),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 13, 18, 13),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(l.itemName,
                  style: TextStyle(
                      fontSize: 16,
                      height: 1.25,
                      fontWeight: FontWeight.w600,
                      color: off ? AppColors.textMuted : AppColors.textPrimary,
                      decoration: off ? TextDecoration.lineThrough : null)),
              const SizedBox(height: 2),
              Text(
                  off
                      ? 'отменено'
                      : [
                          l.unitCost > 0
                              ? '${l.unit.formatWithLabel(l.delta)} по ${numText(l.unitCost)} ₽ за ${l.unit.priceUnit.label}'
                              : l.unit.formatWithLabel(l.delta),
                          if (l.returned > 0) 'вернули ${l.unit.formatWithLabel(l.returned)}',
                          if (l.wasQty != null) 'было ${l.unit.formatWithLabel(l.wasQty!)}',
                          if (l.expiresAt.isNotEmpty) 'годен до ${l.expiresAt.split('-').reversed.join('.')}',
                        ].join(', '),
                  style: muted),
            ]),
          ),
          if (!off && l.unitCost > 0) ...[
            const SizedBox(width: 12),
            Text(rub(ReceiptDoc.lineSum(l)),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.2, fontFeatures: [FontFeature.tabularFigures()])),
          ],
        ]),
      ),
    );
  }
}

/// Исправить строку: количество, цена, срок годности; или отменить её.
class _LineSheet extends StatefulWidget {
  final InventoryMovement line;
  const _LineSheet({required this.line});

  @override
  State<_LineSheet> createState() => _LineSheetState();
}

class _LineSheetState extends State<_LineSheet> {
  InventoryMovement get _l => widget.line;
  late final _qty = TextEditingController(text: exactText(_l.delta));
  late final _price = TextEditingController(text: _l.unitCost > 0 ? numText(_l.unitCost) : '');
  late DateTime? _exp = DateTime.tryParse(_l.expiresAt);
  String? _qtyError, _priceError, _error;
  bool _busy = false;

  @override
  void dispose() {
    _qty.dispose();
    _price.dispose();
    super.dispose();
  }

  Future<void> _work(Future<String> Function() run) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final text = await run();
      if (mounted) Navigator.pop(context, text);
    } catch (e) {
      if (mounted) setState(() => _error = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final qty = parseNumber(_qty.text);
    final price = _price.text.trim().isEmpty ? 0.0 : parsePrice(_price.text);
    setState(() {
      _qtyError = qty == null || qty <= 0 || qty > 1e7 ? 'Впишите количество больше нуля' : null;
      _priceError = price == null
          ? 'Цена указана неверно'
          : price == 0 && _l.unitCost > 0
              ? 'Впишите цену больше нуля'
              : null;
    });
    if (_qtyError != null || _priceError != null) return;
    Future<String> fix({bool force = false}) async {
      final r = await ReceiptsJournal.fix(_l,
          qty: qty!, price: price!, expiresAt: _exp == null ? '' : ymdOf(_exp!), force: force, employeeName: Pd.actorName);
      return r.priceKept ? 'Исправлено. Цену закупки продукта не трогали: её меняли позже' : 'Поступление исправлено';
    }

    await _work(() => _orMinus(fix));
  }

  /// Часть прихода уже продали — остаток уйдёт в минус: спросить.
  Future<String> _orMinus(Future<String> Function({bool force}) run) async {
    try {
      return await run();
    } on ReceiptMinus catch (e) {
      if (!mounted) rethrow;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Остаток уйдёт в минус'),
          content: Text('Часть этого прихода уже продали. После исправления останется ${e.unit.formatWithLabel(e.after)}.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Не менять')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Всё равно исправить')),
          ],
        ),
      );
      if (ok != true) throw StateError('Ничего не изменено');
      return run(force: true);
    }
  }

  Future<void> _giveBack() async {
    final c = TextEditingController();
    final qty = await showDialog<double>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Возврат поставщику'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Пришло ${_l.unit.formatWithLabel(_l.delta)}. Остаток и долг уменьшатся сами.', style: TextStyle(height: 1.4, color: AppColors.textMuted)),
          const SizedBox(height: 14),
          TextField(
            key: const Key('journal-return-qty'),
            controller: c,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: InputDecoration(labelText: 'Сколько вернули', suffixText: _l.unit.label),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(key: const Key('journal-return-ok'), onPressed: () => Navigator.pop(ctx, parseNumber(c.text) ?? 0), child: const Text('Вернули')),
        ],
      ),
    );
    if (qty == null || !mounted) return;
    await _work(() => _orMinus(({bool force = false}) async {
          await ReceiptsJournal.giveBack(_l, qty, force: force, employeeName: Pd.actorName);
          return 'Возврат записан: ${_l.itemName}, ${_l.unit.formatWithLabel(qty)}';
        }));
  }

  @override
  Widget build(BuildContext context) {
    final l = _l;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 16 + MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(l.itemName, style: const TextStyle(fontSize: 21, height: 1.2, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
          const SizedBox(height: 16),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
              child: TextField(
                key: const Key('journal-qty'),
                controller: _qty,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Пришло', suffixText: l.unit.label, errorText: _qtyError, errorMaxLines: 2),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: TextField(
                key: const Key('journal-price'),
                controller: _price,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: 'Цена за ${l.unit.priceUnit.label}', suffixText: '₽', errorText: _priceError, errorMaxLines: 2),
              ),
            ),
          ]),
          const SizedBox(height: 12),
          ExpiryField(value: _exp, onChanged: (v) => setState(() => _exp = v)),
          if (_error != null)
            Padding(padding: const EdgeInsets.only(top: 10), child: Text(_error!, style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600))),
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('journal-save'),
            onPressed: _busy ? null : _save,
            child: Text(_busy ? 'Сохраняем…' : 'Сохранить'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(key: const Key('journal-return'), onPressed: _busy ? null : _giveBack, child: const Text('Вернули поставщику')),
          const SizedBox(height: 4),
          TextButton(
            key: const Key('journal-drop'),
            style: TextButton.styleFrom(foregroundColor: AppColors.danger),
            onPressed: _busy
                ? null
                : () => _work(() async {
                      await ReceiptsJournal.cancel(ReceiptDoc(l.id, [l]), employeeName: Pd.actorName);
                      return '${l.itemName}: приход отменён';
                    }),
            child: const Text('Этого не приходило, убрать'),
          ),
        ]),
      ),
    );
  }
}
