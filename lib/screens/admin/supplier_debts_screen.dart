import 'package:flutter/material.dart';

import '../../models/inventory_models.dart';
import '../../services/people_directory.dart';
import '../../services/receipts_journal.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/share_text.dart';
import '../../utils/table_label.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/supplier_pay.dart';
import 'receipts_journal_screen.dart';

const _tab = [FontFeature.tabularFigures()];

/// «№ 23» — в узкой колонке полное название накладной не помещается.
String _short(ReceiptDoc d) => RegExp(r'№\s*\S+').firstMatch(d.note)?.group(0) ?? 'Приход ${payDay(d.at)}';
/// Сумма внутри фразы не рвётся на две строки.
String _whole(double v) => rub(v).replaceAll(' ', '\u00A0');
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
  late final _book = ReceiptsJournal.book();
  late final _moves = ReceiptsJournal.stream(limit: 600);

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Расчёты с поставщиками')),
          body: StreamBuilder<SupplierBook>(
            stream: _book,
            builder: (context, d) => StreamBuilder<List<InventoryMovement>>(
              stream: _moves,
              builder: (context, m) => d.hasData && m.hasData ? _list(d.data!, m.data!) : DataWait(d.error ?? m.error),
            ),
          ),
        ),
      );

  Widget _list(SupplierBook all, List<InventoryMovement> moves) {
    final names = {
      for (final d in all.docs) d.supplier,
      for (final a in all.advances) if (a.free > 0) a.supplier,
      for (final x in moves) if (!x.cancelled && x.supplier.isNotEmpty) x.supplier,
    };
    // Просроченное — первым, дальше — у кого долг больше.
    final list = [for (final n in names) (name: n, book: all.of(n))]..sort((a, b) {
        var c = b.book.lateSum.compareTo(a.book.lateSum);
        if (c == 0) c = b.book.balance.compareTo(a.book.balance);
        return c != 0 ? c : a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    final week = all.dueWithin(7);
    final theirs = list.fold<double>(0, (a, x) => a + (x.book.balance < 0 ? -x.book.balance : 0));
    final muted = TextStyle(fontSize: 14.5, height: 1.4, color: AppColors.textMuted);
    return ListView(padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28), children: [
      RaisedPanel(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('Всего должны', style: TextStyle(fontSize: 15, color: AppColors.textMuted)),
          const SizedBox(height: 4),
          FittedBox(
            alignment: Alignment.centerLeft,
            fit: BoxFit.scaleDown,
            child: Text(rub(all.debt), style: const TextStyle(fontSize: 34, height: 1.1, fontWeight: FontWeight.w700, letterSpacing: -1.2, fontFeatures: _tab)),
          ),
          if (all.lateSum > 0)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Просрочено ${rub(all.lateSum)}', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: AppColors.danger, fontFeatures: _tab)),
            ),
          if (week > 0) Padding(padding: const EdgeInsets.only(top: 4), child: Text('За ближайшие 7 дней отдать ${_whole(week)}', style: muted)),
          if (theirs > 0) Padding(padding: const EdgeInsets.only(top: 4), child: Text('Поставщики должны вам ${_whole(theirs)}', style: muted)),
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton(key: const Key('supplier-old'), onPressed: () => showSupplierEntry(context, advance: false), child: const Text('Старый долг')),
            OutlinedButton(key: const Key('supplier-advance'), onPressed: () => showSupplierEntry(context, advance: true), child: const Text('Предоплата')),
          ]),
        ]),
      ),
      const SizedBox(height: 14),
      if (list.isEmpty)
        Padding(
          padding: const EdgeInsets.all(24),
          child: Text('Поставщиков ещё нет. Укажите поставщика в приходе и выберите «Оплачено», «Часть» или «В долг».',
              textAlign: TextAlign.center, style: TextStyle(fontSize: 15.5, height: 1.4, color: AppColors.textMuted)),
        ),
      for (final x in list) _supplier(x.name, x.book),
    ]);
  }

  Widget _supplier(String s, SupplierBook b) {
    final due = [for (final d in b.docs) if (d.debt > 0) d], v = b.balance;
    final next = [for (final d in due) if (d.due != null) d]..sort((x, y) => x.due!.compareTo(y.due!));
    final late = b.lateSum > 0;
    final text = due.isEmpty
        ? (v < 0 ? (b.free > 0 ? 'Предоплата у поставщика' : 'Переплатили') : 'Всё оплачено')
        : [
            '${due.length} ${pluralRu(due.length, 'накладная', 'накладные', 'накладных')}',
            if (late) 'просрочено ${rub(b.lateSum)}' else if (next.isNotEmpty) dueText(next.first) else 'самая старая от ${payDay(due.first.at)}',
            if (b.free > 0) 'предоплата ${rub(b.free)}',
          ].join(', ');
    return Padding(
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
                  Text(text, style: TextStyle(fontSize: 14, height: 1.3, color: late ? AppColors.danger : v == 0 ? AppColors.success : AppColors.textMuted)),
                ]),
              ),
              if (v != 0) ...[
                const SizedBox(width: 10),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text(rub(v.abs()),
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: v < 0 ? AppColors.success : late ? AppColors.danger : AppColors.warning, fontFeatures: _tab)),
                  Text(v < 0 ? 'должны вам' : 'должны вы', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
                ]),
              ],
              Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
            ]),
          ),
        ),
      ),
    );
  }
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
  late final _book = widget.supplier.isEmpty ? ReceiptsJournal.book().map((b) => b.of('')) : ReceiptsJournal.book(widget.supplier);
  int _days = 30;

  DateTime get _from {
    final n = DateTime.now();
    return _days == 0 ? DateTime(2000) : DateTime(n.year, n.month, n.day - _days);
  }

  Future<void> _act(SupplierBook b) async {
    final venue = await VenueService.instance.stream().first.timeout(const Duration(seconds: 4)).then((p) => p.name).catchError((Object _) => '');
    if (!mounted) return;
    final m = ScaffoldMessenger.of(context);
    final sent = await shareText('Сверка расчётов', b.act(_name(widget.supplier), venue, _from, DateTime.now()));
    if (!sent) m.showSnackBar(const SnackBar(content: Text('Сверка скопирована. Вставьте её в сообщение поставщику')));
  }

  Future<void> _dropAdvance(SupplierAdvance a) async {
    final m = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Предоплата ${rub(a.amount)}'),
        content: Text(a.used > 0 ? 'Уже зачтено ${rub(a.used)}, осталось ${rub(a.free)}.' : 'Ещё не зачтена. Удалить её? Если деньги взяли из кассы, выплата тоже отменится.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Закрыть')),
          if (a.used <= 0) FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await ReceiptsJournal.removeAdvance(a, employeeName: Pd.actorName);
      m.showSnackBar(const SnackBar(content: Text('Предоплата удалена')));
    } catch (e) {
      m.showSnackBar(SnackBar(content: Text(humanError(e))));
    }
  }

  void _open(SupplierRow r) {
    final a = r.adv, d = r.doc;
    if (a != null) {
      _dropAdvance(a);
    } else if (d!.isOld) {
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        constraints: const BoxConstraints(maxWidth: 560),
        builder: (_) => SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: StreamBuilder<SupplierBook>(
            stream: ReceiptsJournal.book(widget.supplier),
            builder: (_, s) => SupplierPayBlock(doc: s.data?.docs.where((x) => x.id == d.id).firstOrNull ?? d),
          ),
        ),
      );
    } else {
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ReceiptScreen(id: d.id, first: d, limit: 600)));
    }
  }

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: Text(_name(widget.supplier))),
          body: StreamBuilder<SupplierBook>(
            stream: _book,
            builder: (context, snap) => snap.hasData ? _body(snap.data!) : DataWait(snap.error),
          ),
        ),
      );

  Widget _body(SupplierBook book) {
    final rows = [for (final r in book.rows.reversed) if (!r.at.isBefore(_from)) r];
    final got = rows.fold<double>(0, (a, r) => a + r.got), paid = rows.fold<double>(0, (a, r) => a + r.paid);
    final due = [for (final d in book.docs) if (d.debt > 0) d], v = book.balance, over = book.over, free = book.free;
    String what(SupplierRow r) => r.adv != null
        ? 'предоплата'
        : r.doc!.isOld
            ? (r.got > 0 ? 'старый долг' : 'за старый долг')
            : r.got > 0
                ? _short(r.doc!)
                : 'за ${_short(r.doc!).toLowerCase()}';
    final muted = TextStyle(fontSize: 13.5, height: 1.3, color: AppColors.textMuted);
    Widget sum(double v, Color c, {bool big = false}) => Expanded(
          flex: 3,
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(v == 0 ? '' : rub(v),
                  style: TextStyle(fontSize: big ? 17 : 15.5, fontWeight: FontWeight.w700, color: c, letterSpacing: -0.2, fontFeatures: _tab)),
            ),
          ),
        );
    return ListView(padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28), children: [
      RaisedPanel(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(v > 0 ? 'Мы должны' : v < 0 ? 'Должны нам' : 'Долга нет', style: TextStyle(fontSize: 15, color: AppColors.textMuted)),
          const SizedBox(height: 4),
          FittedBox(
            alignment: Alignment.centerLeft,
            fit: BoxFit.scaleDown,
            child: Text(rub(v.abs()),
                style: TextStyle(
                    fontSize: 34, height: 1.1, fontWeight: FontWeight.w700, letterSpacing: -1.2, color: v > 0 ? (book.lateSum > 0 ? AppColors.danger : AppColors.warning) : AppColors.success, fontFeatures: _tab)),
          ),
          if (book.lateSum > 0)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Просрочено ${rub(book.lateSum)}', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: AppColors.danger)),
            ),
          if (free > 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(due.isEmpty ? 'Это предоплата: зачтётся в следующей накладной' : 'Накладных на ${rub(book.debt)}, предоплата ${rub(free)} уже вычтена',
                  style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
            ),
          if (over > 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text('Переплатили ${rub(over)}: накладную уменьшили или отменили уже после оплаты. Откройте её, чтобы зачесть деньги',
                  style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
            ),
          if (due.isNotEmpty) ...[
            const SizedBox(height: 14),
            FilledButton(key: const Key('supplier-pay-all'), onPressed: () => showSupplierPay(context, due, advances: book.advances), child: Text(v > 0 ? 'Оплатить' : 'Зачесть предоплату')),
          ],
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton(key: const Key('supplier-act'), onPressed: () => _act(book), child: const Text('Сверка')),
            if (widget.supplier.isNotEmpty) ...[
              OutlinedButton(onPressed: () => showSupplierEntry(context, advance: true, supplier: widget.supplier), child: const Text('Предоплата')),
              OutlinedButton(onPressed: () => showSupplierEntry(context, advance: false, supplier: widget.supplier), child: const Text('Старый долг')),
            ],
          ]),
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
              onTap: () => _open(r),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 11, 18, 11),
                child: Row(children: [
                  Expanded(
                    flex: 4,
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(payDay(r.at), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                      Text(what(r), maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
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
