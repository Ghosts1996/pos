import 'package:flutter/material.dart';

import '../models/invoice_doc.dart';
import '../services/firestore_service.dart';
import '../services/people_directory.dart';
import '../services/receipts_journal.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/parse.dart';
import '../utils/stock_expiry.dart' show ymdOf;
import '../utils/table_label.dart';
import '../utils/ask_date.dart';

String _two(int n) => n.toString().padLeft(2, '0');
String payDay(DateTime d) => '${_two(d.day)}.${_two(d.month)}.${d.year}';
const _tab = [FontFeature.tabularFigures()];

/// Приход: заплатили всё, часть или взяли в долг.
class PaidSwitch extends StatelessWidget {
  final InvoiceDoc doc;
  final void Function(bool credit, bool part) onChanged;
  const PaidSwitch({super.key, required this.doc, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final part = doc.credit && doc.paidNow != null;
    Widget third(String id, String text, bool on, Color tone, VoidCallback tap) => Expanded(
          child: Semantics(
            button: true,
            selected: on,
            child: InkWell(
              key: Key('receive-$id'),
              borderRadius: BorderRadius.circular(999),
              onTap: tap,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                constraints: const BoxConstraints(minHeight: 48),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(color: on ? tone : Colors.transparent, borderRadius: BorderRadius.circular(999)),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(text, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: on ? AppColors.on(tone) : AppColors.textMuted)),
                ),
              ),
            ),
          ),
        );
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(999), border: Border.all(color: AppColors.border)),
      child: Row(children: [
        third('paid', 'Оплачено', !doc.credit, AppColors.success, () => onChanged(false, false)),
        third('part', 'Часть', part, AppColors.brass, () => onChanged(true, true)),
        third('credit', 'В долг', doc.credit && !part, AppColors.warning, () => onChanged(true, false)),
      ]),
    );
  }
}

/// Оплата прихода: сколько отдали сейчас, откуда деньги, сколько и до какого
/// числа остаётся должны, лежит ли у поставщика предоплата.
class ReceivePay extends StatefulWidget {
  final InvoiceDoc doc;

  /// Открытая смена: из её ящика можно взять наличные.
  final bool drawer;
  final double advance;
  final void Function(bool credit, bool part) onMode;
  final VoidCallback onChanged;
  const ReceivePay({super.key, required this.doc, required this.drawer, this.advance = 0, required this.onMode, required this.onChanged});

  @override
  State<ReceivePay> createState() => _ReceivePayState();
}

class _ReceivePayState extends State<ReceivePay> {
  late final _now = TextEditingController(text: _text);
  String get _text => (widget.doc.paidNow ?? 0) > 0 ? numText(widget.doc.paidNow!) : '';

  @override
  void didUpdateWidget(ReceivePay old) {
    super.didUpdateWidget(old);
    if (old.doc != widget.doc) _now.text = _text;
  }

  @override
  void dispose() {
    _now.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.doc, part = doc.credit && doc.paidNow != null, total = doc.total, adv = widget.advance;
    final rest = ((total - (doc.paidNow ?? 0)) * 100).roundToDouble() / 100;
    final muted = TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      PaidSwitch(doc: doc, onChanged: widget.onMode),
      if (part) ...[
        const SizedBox(height: 12),
        TextField(
          key: const Key('receive-part-sum'),
          controller: _now,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, fontFeatures: _tab),
          decoration: InputDecoration(
            labelText: 'Отдали сейчас',
            suffixText: '₽',
            helperText: total <= 0
                ? null
                : rest > 0
                    ? 'В долг останется ${rub(rest)}'
                    : 'Это вся сумма накладной, долга не будет',
            helperStyle: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: rest > 0 ? AppColors.warning : AppColors.success),
          ),
          onChanged: (v) {
            final x = parsePrice(v) ?? 0;
            doc.paidNow = x < 0 ? 0 : x;
            widget.onChanged();
          },
        ),
      ],
      if (widget.drawer && (!doc.credit || part))
        SwitchListTile(
          key: const Key('receive-drawer'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          value: doc.fromDrawer,
          onChanged: (v) {
            doc.fromDrawer = v;
            widget.onChanged();
          },
          title: const Text('Взяли наличные из кассы'),
          subtitle: const Text('Запишется выплата, и смена сойдётся'),
        ),
      if (adv > 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 10, 6, 0),
          child: Text(
              doc.credit
                  ? 'У поставщика ваша предоплата ${rub(adv)}. Она зачтётся сама'
                  : 'У поставщика ваша предоплата ${rub(adv)}. Чтобы зачесть её, выберите «В долг» или «Часть»',
              style: muted.copyWith(fontWeight: FontWeight.w600, color: AppColors.success)),
        ),
      if (doc.credit && rest > 0)
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 12, 6, 2),
          child: PayTermChips(
              days: doc.payDays,
              onChanged: (v) {
                doc.payDays = v;
                widget.onChanged();
              }),
        ),
    ]);
  }
}

/// Когда платить: через сколько дней.
class PayTermChips extends StatelessWidget {
  final int? days;
  final ValueChanged<int?> onChanged;
  const PayTermChips({super.key, required this.days, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now(), d = days;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(d == null ? 'Когда заплатить? Можно без срока' : 'Заплатить до ${payDay(DateTime(now.year, now.month, now.day + d))}',
          style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 4, children: [
        for (final n in {null, 3, 7, 14, 30, d})
          ChoiceChip(label: Text(n == null ? 'Без срока' : '$n ${pluralRu(n, 'день', 'дня', 'дней')}'), selected: d == n, onSelected: (_) => onChanged(n)),
      ]),
    ]);
  }
}

/// «до 02.01» или «просрочено с 20.12».
String dueText(ReceiptDoc d) {
  final x = d.due;
  if (x == null) return '';
  return d.late() ? 'просрочено, срок был ${payDay(x)}' : 'заплатить до ${payDay(x)}';
}

/// Пометка у накладной в журнале.
class PayMark extends StatelessWidget {
  final ReceiptDoc doc;
  const PayMark(this.doc, {super.key});

  @override
  Widget build(BuildContext context) {
    final due = doc.debt > 0, late = doc.late(), tone = late ? AppColors.danger : due ? AppColors.warning : AppColors.success;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(due ? Icons.schedule_rounded : Icons.check_rounded, size: 16, color: tone),
      const SizedBox(width: 4),
      Text(late ? 'просрочен' : due ? (doc.paid > 0 ? 'долг ${rub(doc.debt)}' : 'в долг') : 'оплачено',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: tone, fontFeatures: _tab)),
    ]);
  }
}

/// «Мы должны поставщикам» — вход в расчёты.
class SupplierDebtCard extends StatelessWidget {
  final double sum, late;
  final int count;
  final VoidCallback onTap;
  const SupplierDebtCard({super.key, required this.sum, this.late = 0, required this.count, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final due = sum > 0;
    return Material(
      color: due ? AppColors.wash(late > 0 ? AppColors.danger : AppColors.warning, 0.14) : AppColors.surface,
      borderRadius: BorderRadius.circular(22),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const Key('supplier-debts'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 13, 12, 13),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Расчёты с поставщиками', style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
                const SizedBox(height: 2),
                Text(due ? 'Должны ${rub(sum)}' : 'Долгов нет',
                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, letterSpacing: -0.4, fontFeatures: _tab)),
                if (late > 0)
                  Text('Просрочено ${rub(late)}', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: AppColors.danger))
                else if (due)
                  Text('$count ${pluralRu(count, 'накладная', 'накладные', 'накладных')} без оплаты', style: TextStyle(fontSize: 13.5, color: AppColors.textMuted)),
              ]),
            ),
            Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
          ]),
        ),
      ),
    );
  }
}

/// Оплата одной накладной: статус, платежи, «Оплатить» или «Отметить как долг».
class SupplierPayBlock extends StatefulWidget {
  final ReceiptDoc doc;
  const SupplierPayBlock({super.key, required this.doc});

  @override
  State<SupplierPayBlock> createState() => _SupplierPayBlockState();
}

class _SupplierPayBlockState extends State<SupplierPayBlock> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() work, String done) async {
    if (_busy) return;
    setState(() => _busy = true);
    final m = ScaffoldMessenger.of(context);
    try {
      await work();
      m.showSnackBar(SnackBar(content: Text(done)));
    } catch (e) {
      m.showSnackBar(SnackBar(content: Text(humanError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _term() async {
    final now = DateTime.now(), at = widget.doc.due ?? now;
    final d = await askDay(
        context: context, initialDate: at, firstDate: DateTime(now.year - 2), lastDate: DateTime(now.year + 2), helpText: 'Когда заплатить', confirmText: 'Готово', cancelText: 'Отмена');
    if (d != null) await _run(() => ReceiptsJournal.setPayUntil(widget.doc, ymdOf(d)), 'Срок оплаты: ${payDay(d)}');
  }

  /// Поставщик вернул деньги: в ящик кассы или иначе.
  Future<void> _refund() async {
    final shift = await FirestoreService().openShiftStream().first.timeout(const Duration(seconds: 5)).then((s) => s?.id ?? '').catchError((Object _) => '');
    if (!mounted) return;
    final where = shift.isEmpty
        ? ''
        : await showDialog<String>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text('Поставщик вернул ${rub(widget.doc.over)}'),
              content: const Text('Наличные положили в кассу? Тогда запишется внесение, и смена сойдётся.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, ''), child: const Text('Не в кассу')),
                FilledButton(onPressed: () => Navigator.pop(ctx, shift), child: const Text('В кассу')),
              ],
            ),
          );
    if (where == null) return;
    await _run(() => ReceiptsJournal.refundOver(widget.doc, shiftId: where, employeeName: Pd.actorName), 'Возврат денег записан');
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.doc, due = doc.debt > 0, tone = doc.late() ? AppColors.danger : due ? AppColors.warning : AppColors.success;
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
      decoration: BoxDecoration(color: AppColors.wash(tone, 0.12), borderRadius: BorderRadius.circular(24)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(due ? Icons.schedule_rounded : Icons.check_circle_rounded, color: tone),
          const SizedBox(width: 10),
          Expanded(
            child: Text(due ? 'Долг ${rub(doc.debt)}' : doc.over > 0 ? 'Переплата ${rub(doc.over)}' : 'Оплачено',
                style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, letterSpacing: -0.3, fontFeatures: _tab)),
          ),
        ]),
        for (final p in doc.pays)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 34),
            child: Text(p.adv.isNotEmpty ? '${payDay(p.at)} ${p.amount < 0 ? 'переплата ${rub(-p.amount)} ушла в предоплату' : 'зачли предоплату ${rub(p.amount)}'}' : '${payDay(p.at)} ${p.amount < 0 ? 'поставщик вернул ${rub(-p.amount)}${p.opId.isEmpty ? '' : ' в кассу'}' : 'заплатили ${rub(p.amount)}${p.opId.isEmpty ? '' : ' из кассы'}'}${p.by.isEmpty ? '' : ', ${p.by}'}',
                style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted)),
          ),
        if (due)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('supplier-term'),
              onPressed: _busy ? null : _term,
              icon: const Icon(Icons.event_outlined, size: 19),
              label: Text(doc.due == null ? 'Указать срок оплаты' : '${dueText(doc)[0].toUpperCase()}${dueText(doc).substring(1)}'),
            ),
          ),
        if (doc.over > 0)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 34),
            child: Text('Заплатили больше, чем стоит товар. Поставщик вернёт деньги или зачтёт их в следующей накладной',
                style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted)),
          ),
        const SizedBox(height: 10),
        if (due)
          FilledButton(
            key: const Key('supplier-pay'),
            onPressed: _busy ? null : () => showSupplierPay(context, [doc]),
            child: const Text('Оплатить'),
          )
        else if (doc.over > 0)
          FilledButton(
            key: const Key('supplier-over'),
            onPressed: _busy ? null : () => _run(() => ReceiptsJournal.moveOver(doc, employeeName: Pd.actorName), 'Переплата зачтётся в следующей накладной'),
            child: const Text('Зачесть в следующей накладной'),
          )
        else if (doc.pays.isEmpty)
          OutlinedButton(
            key: const Key('supplier-owe'),
            onPressed: _busy ? null : () => _run(() => ReceiptsJournal.setCredit(doc, true, employeeName: Pd.actorName), 'Записано в долг. Отдали часть — нажмите «Оплатить»'),
            child: const Text('Не оплачено или оплачено не всё'),
          ),
        if (doc.over > 0) ...[
          const SizedBox(height: 8),
          OutlinedButton(key: const Key('supplier-refund'), onPressed: _busy ? null : _refund, child: const Text('Деньги вернули')),
        ],
        if (due && doc.pays.isEmpty)
          TextButton(
            onPressed: _busy ? null : () => _run(() => doc.isOld ? ReceiptsJournal.removeOldDebt(doc, employeeName: Pd.actorName) : ReceiptsJournal.setCredit(doc, false, employeeName: Pd.actorName), doc.isOld ? 'Долг удалён' : 'Отмечено: оплачено'),
            child: Text(doc.isOld ? 'Удалить этот долг' : 'Это не долг, оплатили сразу'),
          ),
        if (doc.pays.isNotEmpty)
          TextButton(
            key: const Key('supplier-undo'),
            onPressed: _busy ? null : () => _run(() => ReceiptsJournal.undoPay(doc, employeeName: Pd.actorName), 'Оплата отменена, долг вернулся'),
            child: const Text('Отменить последнюю оплату'),
          ),
      ]),
    );
  }
}

/// Оплатить накладные [docs] (от старых к новым). Возвращает true — заплатили.
Future<bool> showSupplierPay(BuildContext context, List<ReceiptDoc> docs, {List<SupplierAdvance>? advances}) async {
  final m = ScaffoldMessenger.of(context);
  final done = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _PaySheet(docs: [...docs]..sort((a, b) => a.at.compareTo(b.at)), advances: advances),
  );
  if (done != null) m.showSnackBar(SnackBar(content: Text(done)));
  return done != null;
}

class _PaySheet extends StatefulWidget {
  final List<ReceiptDoc> docs;
  final List<SupplierAdvance>? advances;
  const _PaySheet({required this.docs, this.advances});

  @override
  State<_PaySheet> createState() => _PaySheetState();
}

class _PaySheetState extends State<_PaySheet> {
  late final double _debt = (widget.docs.fold<double>(0, (a, d) => a + d.debt) * 100).roundToDouble() / 100;
  late final _sum = TextEditingController(text: numText(_debt));
  bool _drawer = false, _busy = false;
  List<SupplierAdvance> _advs = const [];

  /// Сколько закроет предоплата и сколько отдать деньгами.
  double get _free {
    final f = _advs.fold<double>(0, (a, x) => a + x.free);
    return ((f < _debt ? f : _debt) * 100).roundToDouble() / 100;
  }

  double get _need => ((_debt - _free) * 100).roundToDouble() / 100;

  void _gotAdvances(List<SupplierAdvance> v) {
    if (!mounted) return;
    final clean = _sum.text == numText(_need);
    setState(() => _advs = [for (final a in v) if (a.free > 0) a]);
    if (clean) _sum.text = numText(_need);
  }
  String? _shift, _error;

  @override
  void initState() {
    super.initState();
    final own = widget.advances, s = widget.docs.first.supplier;
    if (own != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _gotAdvances(own));
    } else if (s.isNotEmpty) {
      ReceiptsJournal.load(s).then((b) => _gotAdvances(b.advances)).catchError((Object _) {});
    }
    FirestoreService().openShiftStream().first.timeout(const Duration(seconds: 5)).then((s) {
      if (mounted) setState(() => _shift = s?.id);
    }).catchError((Object _) {});
  }

  @override
  void dispose() {
    _sum.dispose();
    super.dispose();
  }

  Future<void> _pay() async {
    final v = _need <= 0 ? 0.0 : parsePrice(_sum.text);
    if (v == null || v < 0 || (v == 0 && _free <= 0)) return setState(() => _error = 'Впишите сумму');
    if (v > _need + 0.001) return setState(() => _error = 'Это больше долга: ${rub(_need)}');
    setState(() {
      _busy = true;
      _error = null;
    });
    var rest = v;
    final left = {for (final d in widget.docs) d.id: d.debt};
    try {
      // Сначала — то, что отдали вперёд, потом деньги; старые накладные первыми.
      for (final a in _advs) {
        var free = a.free;
        for (final d in widget.docs) {
          if (free < 0.005) break;
          final had = left[d.id]!;
          if (had < 0.005) continue;
          left[d.id] = await ReceiptsJournal.pay(d, free, from: a, employeeName: Pd.actorName);
          free -= had - left[d.id]!;
        }
      }
      for (final d in widget.docs) {
        if (rest < 0.005) break;
        if (left[d.id]! < 0.005) continue;
        final part = rest < left[d.id]! ? rest : left[d.id]!;
        await ReceiptsJournal.pay(d, part, shiftId: _drawer ? _shift ?? '' : '', employeeName: Pd.actorName);
        rest -= part;
      }
      if (mounted) Navigator.pop(context, v >= _need - 0.001 ? 'Долг закрыт' : 'Оплата записана, осталось ${rub(_need - v)}');
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = rest < v ? '${humanError(e)} Записано: ${rub(v - rest)}' : humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.docs.first.supplier, n = widget.docs.length;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(s.isEmpty ? 'Оплата поставщику' : s, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
        const SizedBox(height: 4),
        Text(n == 1 ? 'Накладная от ${payDay(widget.docs.first.at)}, долг ${rub(_debt)}' : '$n ${pluralRu(n, 'накладная', 'накладные', 'накладных')}, долг ${rub(_debt)}. Сначала закроются старые',
            style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
        if (_free > 0) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(color: AppColors.wash(AppColors.success, 0.12), borderRadius: BorderRadius.circular(16)),
            child: Text(_need > 0 ? 'Предоплата ${rub(_free)} зачтётся сама. Осталось отдать ${rub(_need)}' : 'Долг полностью закроет предоплата, деньги отдавать не нужно',
                style: const TextStyle(fontSize: 14.5, height: 1.35, fontWeight: FontWeight.w600)),
          ),
        ],
        const SizedBox(height: 16),
        if (_need > 0)
          TextField(
          key: const Key('supplier-sum'),
          controller: _sum,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, fontFeatures: _tab),
          decoration: InputDecoration(labelText: 'Сколько заплатили', suffixText: '₽', errorText: _error, errorMaxLines: 3, helperText: 'Можно часть: остаток останется в долге', helperMaxLines: 2),
        ),
        if (_shift != null && _need > 0)
          SwitchListTile(
            key: const Key('supplier-drawer'),
            contentPadding: EdgeInsets.zero,
            value: _drawer,
            onChanged: _busy ? null : (v) => setState(() => _drawer = v),
            title: const Text('Взяли наличные из кассы'),
            subtitle: const Text('Запишется выплата, и смена сойдётся'),
          ),
        const SizedBox(height: 12),
        FilledButton(key: const Key('supplier-pay-ok'), onPressed: _busy ? null : _pay, child: Text(_busy ? 'Записываю…' : _need > 0 ? 'Оплачено' : 'Зачесть предоплату')),
      ]),
    );
  }
}

/// Старый долг или предоплата: поставщик, сумма, срок.
Future<void> showSupplierEntry(BuildContext context, {required bool advance, String supplier = ''}) async {
  final m = ScaffoldMessenger.of(context);
  final done = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _EntrySheet(advance: advance, supplier: supplier),
  );
  if (done != null) m.showSnackBar(SnackBar(content: Text(done)));
}

class _EntrySheet extends StatefulWidget {
  final bool advance;
  final String supplier;
  const _EntrySheet({required this.advance, required this.supplier});

  @override
  State<_EntrySheet> createState() => _EntrySheetState();
}

class _EntrySheetState extends State<_EntrySheet> {
  late final _name = TextEditingController(text: widget.supplier);
  final _sum = TextEditingController(), _note = TextEditingController();
  List<String> _known = const [];
  int? _days;
  bool _drawer = false, _busy = false;
  String? _shift, _error;

  @override
  void initState() {
    super.initState();
    FirestoreService().recentSuppliers().then((v) {
      if (mounted) setState(() => _known = v);
    }).catchError((Object _) {});
    if (widget.advance) {
      FirestoreService().openShiftStream().first.timeout(const Duration(seconds: 5)).then((s) {
        if (mounted) setState(() => _shift = s?.id);
      }).catchError((Object _) {});
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _sum.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final v = parsePrice(_sum.text), name = _name.text.trim();
    if (name.isEmpty) return setState(() => _error = 'Укажите поставщика');
    if (v == null || v <= 0) return setState(() => _error = 'Впишите сумму');
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final now = DateTime.now(), d = _days;
      widget.advance
          ? await ReceiptsJournal.addAdvance(name, v, shiftId: _drawer ? _shift ?? '' : '', employeeName: Pd.actorName)
          : await ReceiptsJournal.addOldDebt(name, v,
              payUntil: d == null ? '' : ymdOf(DateTime(now.year, now.month, now.day + d)), note: _note.text, employeeName: Pd.actorName);
      if (mounted) Navigator.pop(context, widget.advance ? 'Предоплата записана, зачтётся в следующей накладной' : 'Долг записан');
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(widget.advance ? 'Предоплата поставщику' : 'Старый долг', style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
          const SizedBox(height: 4),
          Text(widget.advance ? 'Отдали деньги раньше, чем привезли товар' : 'Сколько были должны до того, как начали вести учёт здесь',
              style: TextStyle(fontSize: 14.5, height: 1.35, color: AppColors.textMuted)),
          const SizedBox(height: 16),
          TextField(key: const Key('entry-name'), controller: _name, maxLength: 120, decoration: const InputDecoration(labelText: 'Поставщик', counterText: '')),
          if (widget.supplier.isEmpty && _known.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final s in _known.take(6)) ActionChip(label: Text(s, overflow: TextOverflow.ellipsis), onPressed: () => setState(() => _name.text = s)),
            ]),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const Key('entry-sum'),
            controller: _sum,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, fontFeatures: _tab),
            decoration: const InputDecoration(labelText: 'Сумма', suffixText: '₽'),
          ),
          const SizedBox(height: 12),
          if (!widget.advance) ...[
            TextField(controller: _note, maxLength: 80, decoration: const InputDecoration(labelText: 'За что, номер накладной', counterText: '')),
            const SizedBox(height: 14),
            PayTermChips(days: _days, onChanged: (v) => setState(() => _days = v)),
          ] else if (_shift != null)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _drawer,
              onChanged: _busy ? null : (v) => setState(() => _drawer = v),
              title: const Text('Взяли наличные из кассы'),
              subtitle: const Text('Запишется выплата, и смена сойдётся'),
            ),
          if (_error != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_error!, style: TextStyle(color: AppColors.danger, fontSize: 14.5))),
          const SizedBox(height: 14),
          FilledButton(key: const Key('entry-save'), onPressed: _busy ? null : _save, child: Text(_busy ? 'Записываю…' : 'Записать')),
        ]),
      );
}
