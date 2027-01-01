import 'dart:async';

import 'package:flutter/material.dart';

import '../../models/inventory_models.dart';
import '../../services/firestore_service.dart';
import '../../services/people_directory.dart';
import '../../services/receipts_journal.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/stock_expiry.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/expiry_field.dart';
import '../../widgets/save_bar.dart';
import '../../widgets/stock_picker.dart';

/// Строка накладной в правке: уже проведённая, дописанная или отменённая.
class _Row {
  _Row.posted(InventoryMovement this.line, {required this.off})
      : itemId = line.itemId,
        name = line.itemName,
        unit = line.unit,
        qty = TextEditingController(text: exactText(line.delta)),
        price = TextEditingController(text: line.unitCost > 0 ? numText(line.unitCost) : ''),
        expires = DateTime.tryParse(line.expiresAt);

  _Row.fresh(InventoryItem item)
      : line = null,
        off = false,
        itemId = item.id,
        name = item.name,
        unit = item.unit,
        qty = TextEditingController(),
        price = TextEditingController(text: item.costPrice > 0 ? numText(item.costPrice) : '');

  final InventoryMovement? line;
  final String itemId, name;
  final InventoryUnit unit;
  final TextEditingController qty, price;
  DateTime? expires;

  /// Убрали из накладной (или строка была отменена раньше).
  bool off;

  /// Уже сохранили: повтор после обрыва связи эту строку не тронет.
  bool done = false;
  String? error;

  /// Номер для дописанной строки — один на все попытки.
  late final String newId = ReceiptsJournal.newLineId();

  bool get live => line != null && !line!.cancelled;
  double get q => parseNumber(qty.text) ?? 0;
  double get p => price.text.trim().isEmpty ? 0 : parsePrice(price.text) ?? -1;
  String get exp => expires == null ? '' : ymdOf(expires!);
  double get sum => off || q <= 0 || p <= 0 ? 0 : ReceiptDoc.sumOf(unit.convertTo(q, unit.priceUnit), p, line?.lineTotal ?? 0);
  bool get changed => live
      ? off || q != line!.delta || p != line!.unitCost || exp != line!.expiresAt
      : !off;
}

/// Проведённая накладная открывается на правку целиком: количество, цены,
/// сроки, поставщик; товар можно дописать, убрать и вернуть. Остатки и цена
/// закупки станут такими, как если бы её сразу провели верно.
class ReceiptEditScreen extends StatefulWidget {
  final ReceiptDoc doc;
  const ReceiptEditScreen({super.key, required this.doc});

  @override
  State<ReceiptEditScreen> createState() => _ReceiptEditScreenState();
}

class _ReceiptEditScreenState extends State<ReceiptEditScreen> {
  ReceiptDoc get _doc => widget.doc;

  /// Отменённую накладную возвращаем целиком: все строки снова на месте.
  late final bool _wasOff = _doc.live.isEmpty;
  late final List<_Row> _rows = [for (final l in _doc.shown) _Row.posted(l, off: l.cancelled && !_wasOff)];
  late final _supplier = TextEditingController(text: _doc.supplier);
  StreamSubscription<List<InventoryItem>>? _sub;
  List<InventoryItem> _stock = const [];
  bool _busy = false, _saved = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _sub = FirestoreService().inventoryItemsStream().listen((v) => _stock = v, onError: (Object _) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    _supplier.dispose();
    for (final r in _rows) {
      r.qty.dispose();
      r.price.dispose();
    }
    super.dispose();
  }

  bool get _dirty => _supplier.text.trim() != _doc.supplier || _wasOff || _rows.any((r) => !r.done && r.changed);
  double get _sum => toKop(_rows.fold(0, (a, r) => a + r.sum));

  Future<void> _add() async {
    final item = await pickStockProduct(context, _stock, used: {for (final r in _rows) if (!r.off) r.itemId});
    if (item == null || !mounted) return;
    setState(() => _rows.add(_Row.fresh(item)));
  }

  Future<bool> _ask(String title, String text, String yes, {bool danger = false}) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Text(text),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Вернуться')),
            FilledButton(
              key: const Key('receipt-edit-yes'),
              style: danger ? FilledButton.styleFrom(backgroundColor: AppColors.danger, foregroundColor: AppColors.on(AppColors.danger)) : null,
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(yes),
            ),
          ],
        ),
      ) ??
      false;

  bool _valid() {
    var ok = true;
    for (final r in _rows) {
      r.error = r.off || r.done
          ? null
          : r.q <= 0 || r.q > 1e7
              ? 'Впишите количество больше нуля'
              : r.p < 0 || r.p == 0 && (r.line?.unitCost ?? 0) > 0
                  ? 'Впишите цену больше нуля'
                  : null;
      if (r.error != null) ok = false;
    }
    return ok;
  }

  Future<void> _save() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final ok = _valid();
    setState(() => _error = ok ? null : 'Проверьте строки, отмеченные красным');
    if (!ok) return;
    if (_rows.every((r) => r.off)) {
      if (!await _ask('Убрать все товары?', 'Весь товар этой накладной уйдёт со склада, как будто он не приходил.', 'Убрать всё', danger: true)) return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    final who = Pd.actorName, from = _supplier.text.trim();
    try {
      if (from != _doc.supplier && _doc.live.isNotEmpty && !_saved) await ReceiptsJournal.setSupplier(_doc, from);
      _saved = true;
      // Сначала прибавляем, потом убираем: остаток не провалится в минус там,
      // где товар просто заменили.
      for (final r in _rows.where((r) => !r.done && !r.off && !r.live)) {
        await ReceiptsJournal.addLine(_doc,
            lineId: r.newId, itemId: r.itemId, qty: r.q, price: r.p, supplier: from, expiresAt: r.exp, restores: r.line?.id ?? '', employeeName: who);
        r.done = true;
      }
      for (final r in _rows.where((r) => !r.done && !r.off && r.live && r.changed)) {
        Future<void> fix(bool force) =>
            ReceiptsJournal.fix(r.line!, qty: r.q, price: r.p, expiresAt: r.exp, force: force, employeeName: who);
        try {
          await fix(false);
        } on ReceiptMinus catch (e) {
          if (!mounted || !await _ask('Остаток уйдёт в минус', 'Часть товара «${e.item}» уже израсходована: станет ${e.unit.formatWithLabel(e.after)}.', 'Всё равно исправить')) {
            r.error = 'Не сохранено: остаток ушёл бы в минус';
            continue;
          }
          await fix(true);
        }
        r.done = true;
      }
      for (final r in _rows.where((r) => !r.done && r.off && r.live)) {
        await ReceiptsJournal.cancel(ReceiptDoc(r.line!.id, [r.line!]), employeeName: who);
        r.done = true;
      }
      if (!mounted) return;
      if (_rows.any((r) => r.error != null)) {
        setState(() => _error = 'Остальное сохранено');
      } else {
        Navigator.pop(context, 'Накладная сохранена');
      }
    } catch (e) {
      if (mounted) setState(() => _error = '${humanError(e)}. Сохранено не всё, нажмите «Сохранить» ещё раз');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_dirty || _wasOff && !_busy,
        onPopInvokedWithResult: (did, _) async {
          if (did || _busy) return;
          if (await _ask('Выйти без сохранения?', 'Правки в накладной пропадут, склад останется прежним.', 'Выйти') && context.mounted) {
            Navigator.pop(context);
          }
        },
        child: AppBackdrop(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Правка накладной')),
            bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                  child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600)),
                ),
              SaveBar(
                key: const Key('receipt-edit-save'),
                saving: _busy,
                label: _sum > 0 ? 'Сохранить, ${rub(_sum)}' : 'Сохранить',
                onPressed: _busy || !_dirty ? null : _save,
              ),
            ]),
            body: ListView(
              padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 20),
              children: [
                if (_wasOff)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(6, 0, 6, 12),
                    child: Text('Накладную отменяли. Сохраните её, и товар снова встанет на склад.',
                        style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
                  ),
                TextField(
                  controller: _supplier,
                  maxLength: 120,
                  decoration: const InputDecoration(labelText: 'Поставщик', counterText: ''),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  key: const Key('receipt-edit-add'),
                  onPressed: _busy ? null : _add,
                  icon: const Icon(Icons.add_rounded),
                  label: const Text('Добавить товар'),
                ),
                const SizedBox(height: 12),
                // Дописанное — сверху, сразу под кнопкой.
                for (final r in _rows.reversed.where((r) => r.line == null)) _card(r),
                for (final r in _rows.where((r) => r.line != null)) _card(r),
              ],
            ),
          ),
        ),
      );

  Widget _card(_Row r) => Container(
        key: ValueKey('row-${r.line?.id ?? r.newId}'),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(18, 10, 8, 14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: r.error != null ? AppColors.danger : AppColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: Text(r.name,
                  style: TextStyle(
                      fontSize: 16,
                      height: 1.25,
                      fontWeight: FontWeight.w600,
                      color: r.off ? AppColors.textMuted : AppColors.textPrimary,
                      decoration: r.off ? TextDecoration.lineThrough : null)),
            ),
            if (r.done)
              Padding(padding: const EdgeInsets.all(12), child: Icon(Icons.check_rounded, color: AppColors.success))
            else
              TextButton(
                onPressed: _busy
                    ? null
                    : () => setState(() {
                          r.error = null;
                          if (r.line == null) {
                            _rows.remove(r);
                          } else {
                            r.off = !r.off;
                          }
                        }),
                child: Text(r.off ? 'Вернуть' : 'Убрать'),
              ),
          ]),
          if (!r.off) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: _number(r, r.qty, 'Количество', r.unit.label)),
                  const SizedBox(width: 10),
                  Expanded(child: _number(r, r.price, 'Цена', '₽/${r.unit.priceUnit.label}')),
                ]),
                const SizedBox(height: 10),
                Row(children: [
                  Expanded(child: ExpiryField(hint: false, value: r.expires, onChanged: (v) => setState(() => r.expires = v))),
                  const SizedBox(width: 12),
                  Text(r.sum > 0 ? rub(r.sum) : '',
                      style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, fontFeatures: [FontFeature.tabularFigures()])),
                ]),
              ]),
            ),
          ],
          if (r.error != null)
            Padding(padding: const EdgeInsets.only(top: 8), child: Text(r.error!, style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600))),
        ]),
      );

  Widget _number(_Row r, TextEditingController c, String label, String unit) => TextField(
        controller: c,
        enabled: !_busy && !r.done,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        decoration: InputDecoration(labelText: label, suffixText: unit, isDense: true),
        onChanged: (_) => setState(() => _error = r.error = null),
      );
}
