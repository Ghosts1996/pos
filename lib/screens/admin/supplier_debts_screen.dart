import 'package:flutter/material.dart';

import '../../models/inventory_models.dart';
import '../../services/receipts_journal.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/money.dart';
import '../../utils/table_label.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/supplier_pay.dart';
import 'receipts_journal_screen.dart';

const _tab = [FontFeature.tabularFigures()];

/// «№ 23» — в узкой колонке полное название накладной не помещается.
String _short(ReceiptDoc d) => RegExp(r'№\s*\S+').firstMatch(d.note)?.group(0) ?? 'Приход ${payDay(d.at)}';
String _name(String s) => s.isEmpty ? 'Поставщик не указан' : s;

/// Касса · Админ · «Склад» → «Расчёты с поставщиками» (только SaaS, просьба
/// клиента 26.12.2026): кому и сколько должны; внутри — что привезли и что
/// оплатили двумя колонками.
class SupplierDebtsScreen extends StatefulWidget {
  const SupplierDebtsScreen({super.key});

  @override
  State<SupplierDebtsScreen> createState() => _SupplierDebtsScreenState();
}

class _SupplierDebtsScreenState extends State<SupplierDebtsScreen> {
  late final _debts = ReceiptsJournal.debts();
  late final _moves = ReceiptsJournal.stream(limit: 600);

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Расчёты с поставщиками')),
          body: StreamBuilder<List<ReceiptDoc>>(
            stream: _debts,
            builder: (context, d) => StreamBuilder<List<InventoryMovement>>(
              stream: _moves,
              builder: (context, m) {
                if (!d.hasData || !m.hasData) return DataWait(d.error ?? m.error);
                final owe = <String, List<ReceiptDoc>>{};
                for (final x in d.data!) {
                  (owe[x.supplier] ??= []).add(x);
                }
                double sum(String s) => owe[s]?.fold<double>(0, (a, x) => a + x.debt) ?? 0;
                final names = {...owe.keys, for (final x in m.data!) if (!x.cancelled && x.supplier.isNotEmpty) x.supplier}.toList()
                  ..sort((a, b) {
                    final c = sum(b).compareTo(sum(a));
                    return c != 0 ? c : a.toLowerCase().compareTo(b.toLowerCase());
                  });
                final total = d.data!.fold<double>(0, (a, x) => a + x.debt);
                return ListView(padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28), children: [
                  RaisedPanel(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Всего должны', style: TextStyle(fontSize: 15, color: AppColors.textMuted)),
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(rub(total), style: const TextStyle(fontSize: 34, height: 1.1, fontWeight: FontWeight.w700, letterSpacing: -1.2, fontFeatures: _tab)),
                      ),
                    ]),
                  ),
                  const SizedBox(height: 14),
                  if (names.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text('Поставщиков ещё нет. Укажите поставщика в приходе и выберите «Оплачено» или «В долг».',
                          textAlign: TextAlign.center, style: TextStyle(fontSize: 15.5, height: 1.4, color: AppColors.textMuted)),
                    ),
                  for (final s in names) _supplier(s, sum(s), owe[s] ?? const []),
                ]);
              },
            ),
          ),
        ),
      );

  Widget _supplier(String s, double debt, List<ReceiptDoc> docs) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(22),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SupplierReportScreen(supplier: s))),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
              child: Row(children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(_name(s), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16.5, height: 1.25, fontWeight: FontWeight.w700, letterSpacing: -0.2)),
                    const SizedBox(height: 3),
                    Text(debt > 0 ? '${docs.length} ${pluralRu(docs.length, 'накладная', 'накладные', 'накладных')}, самая старая от ${payDay(docs.first.at)}' : 'Всё оплачено',
                        style: TextStyle(fontSize: 14, height: 1.3, color: debt > 0 ? AppColors.textMuted : AppColors.success)),
                  ]),
                ),
                if (debt > 0) ...[
                  const SizedBox(width: 10),
                  Text(rub(debt), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: AppColors.warning, fontFeatures: _tab)),
                ],
                Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
              ]),
            ),
          ),
        ),
      );
}

/// Один поставщик: «Привезли» и «Оплатили» двумя колонками и долг.
class SupplierReportScreen extends StatefulWidget {
  final String supplier;
  const SupplierReportScreen({super.key, required this.supplier});

  @override
  State<SupplierReportScreen> createState() => _SupplierReportScreenState();
}

class _SupplierReportScreenState extends State<SupplierReportScreen> {
  // Без поставщика — строки с пустым именем: их видно только среди долгов.
  late final _docs = widget.supplier.isEmpty
      ? ReceiptsJournal.debts().map((l) => [for (final d in l.reversed) if (d.supplier.isEmpty) d])
      : ReceiptsJournal.ofSupplier(widget.supplier);
  int _days = 30;

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: Text(_name(widget.supplier))),
          body: StreamBuilder<List<ReceiptDoc>>(
            stream: _docs,
            builder: (context, snap) => snap.hasData ? _body(snap.data!) : DataWait(snap.error),
          ),
        ),
      );

  Widget _body(List<ReceiptDoc> docs) {
    final from = _days == 0 ? DateTime(2000) : DateTime.now().subtract(Duration(days: _days));
    final rows = <({DateTime at, ReceiptDoc doc, double got, double paid})>[
      for (final d in docs) ...[
        if (d.sum > 0) (at: d.at, doc: d, got: d.sum, paid: d.onCredit ? 0 : d.sum),
        for (final p in d.pays) (at: p.at, doc: d, got: 0, paid: p.amount),
      ],
    ].where((r) => r.at.isAfter(from)).toList()
      ..sort((a, b) => b.at.compareTo(a.at));
    final got = rows.fold<double>(0, (a, r) => a + r.got), paid = rows.fold<double>(0, (a, r) => a + r.paid);
    final due = [for (final d in docs) if (d.debt > 0) d], debt = due.fold<double>(0, (a, d) => a + d.debt);
    final over = docs.fold<double>(0, (a, d) => a + d.over);
    final muted = TextStyle(fontSize: 13.5, height: 1.3, color: AppColors.textMuted);
    Widget sum(double v, Color c, {bool big = false}) => Expanded(
          flex: 3,
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(v > 0 ? rub(v) : '',
                  style: TextStyle(fontSize: big ? 17 : 15.5, fontWeight: FontWeight.w700, color: c, letterSpacing: -0.2, fontFeatures: _tab)),
            ),
          ),
        );
    return ListView(padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28), children: [
      RaisedPanel(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(debt > 0 ? 'Мы должны' : 'Долга нет', style: TextStyle(fontSize: 15, color: AppColors.textMuted)),
          const SizedBox(height: 4),
          FittedBox(
            alignment: Alignment.centerLeft,
            fit: BoxFit.scaleDown,
            child: Text(rub(debt),
                style: TextStyle(
                    fontSize: 34, height: 1.1, fontWeight: FontWeight.w700, letterSpacing: -1.2, color: debt > 0 ? AppColors.warning : AppColors.success, fontFeatures: _tab)),
          ),
          if (over > 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('Переплатили ${rub(over)}: накладную уменьшили или отменили уже после оплаты',
                  style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
            ),
          if (debt > 0) ...[
            const SizedBox(height: 14),
            FilledButton(key: const Key('supplier-pay-all'), onPressed: () => showSupplierPay(context, due), child: const Text('Оплатить')),
          ],
        ]),
      ),
      const SizedBox(height: 14),
      Wrap(spacing: 8, runSpacing: 4, children: [
        for (final (n, t) in const [(30, '30 дней'), (90, '3 месяца'), (0, 'Всё время')])
          ChoiceChip(label: Text(t), selected: _days == n, onSelected: (_) => setState(() => _days = n)),
      ]),
      const SizedBox(height: 10),
      Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
            child: Row(children: [
              Expanded(flex: 4, child: Text('Дата', style: muted)),
              Expanded(flex: 3, child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: Text('Привезли', style: muted))),
              const SizedBox(width: 12),
              Expanded(flex: 3, child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: Text('Оплатили', style: muted))),
            ]),
          ),
          if (rows.isEmpty) Padding(padding: const EdgeInsets.fromLTRB(18, 8, 18, 20), child: Text('За это время ничего не было', style: muted)),
          for (final r in rows) ...[
            const Divider(height: 1, indent: 18, endIndent: 18),
            InkWell(
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReceiptScreen(id: r.doc.id, first: r.doc, limit: 600))),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 11, 18, 11),
                child: Row(children: [
                  Expanded(
                    flex: 4,
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(payDay(r.at), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                      Text(r.got > 0 ? _short(r.doc) : 'за ${_short(r.doc).toLowerCase()}', maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
                    ]),
                  ),
                  sum(r.got, AppColors.textPrimary),
                  const SizedBox(width: 12),
                  sum(r.paid, AppColors.success),
                ]),
              ),
            ),
          ],
          if (rows.isNotEmpty) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
              child: Row(children: [
                const Expanded(flex: 4, child: Text('Итого', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                sum(got, AppColors.textPrimary, big: true),
                const SizedBox(width: 12),
                sum(paid, AppColors.success, big: true),
              ]),
            ),
          ],
        ]),
      ),
    ]);
  }
}
