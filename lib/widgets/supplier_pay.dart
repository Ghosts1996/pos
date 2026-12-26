import 'package:flutter/material.dart';

import '../services/firestore_service.dart';
import '../services/people_directory.dart';
import '../services/receipts_journal.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/parse.dart';
import '../utils/table_label.dart';

String _two(int n) => n.toString().padLeft(2, '0');
String payDay(DateTime d) => '${_two(d.day)}.${_two(d.month)}.${d.year}';
const _tab = [FontFeature.tabularFigures()];

/// Приход: «Оплачено» или «В долг».
class PaidSwitch extends StatelessWidget {
  final bool credit;
  final ValueChanged<bool> onChanged;
  const PaidSwitch({super.key, required this.credit, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    Widget half(String text, IconData icon, bool on, Color tone, bool value) => Expanded(
          child: Semantics(
            button: true,
            selected: on,
            child: InkWell(
              key: Key(value ? 'receive-credit' : 'receive-paid'),
              borderRadius: BorderRadius.circular(999),
              onTap: () => onChanged(value),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                constraints: const BoxConstraints(minHeight: 48),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(color: on ? tone : Colors.transparent, borderRadius: BorderRadius.circular(999)),
                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(icon, size: 19, color: on ? AppColors.on(tone) : AppColors.textMuted),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: on ? AppColors.on(tone) : AppColors.textMuted)),
                  ),
                ]),
              ),
            ),
          ),
        );
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: AppColors.surface, borderRadius: BorderRadius.circular(999), border: Border.all(color: AppColors.border)),
      child: Row(children: [
        half('Оплачено', Icons.check_rounded, !credit, AppColors.success, false),
        half('В долг', Icons.schedule_rounded, credit, AppColors.warning, true),
      ]),
    );
  }
}

/// Пометка у накладной в журнале.
class PayMark extends StatelessWidget {
  final ReceiptDoc doc;
  const PayMark(this.doc, {super.key});

  @override
  Widget build(BuildContext context) {
    final due = doc.debt > 0, tone = due ? AppColors.warning : AppColors.success;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(due ? Icons.schedule_rounded : Icons.check_rounded, size: 16, color: tone),
      const SizedBox(width: 4),
      Text(due ? (doc.paid > 0 ? 'долг ${rub(doc.debt)}' : 'в долг') : 'оплачено',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: tone, fontFeatures: _tab)),
    ]);
  }
}

/// «Мы должны поставщикам» — вход в расчёты.
class SupplierDebtCard extends StatelessWidget {
  final double sum;
  final int count;
  final VoidCallback onTap;
  const SupplierDebtCard({super.key, required this.sum, required this.count, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final due = sum > 0;
    return Material(
      color: due ? AppColors.wash(AppColors.warning, 0.14) : AppColors.surface,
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
                if (due) Text('$count ${pluralRu(count, 'накладная', 'накладные', 'накладных')} без оплаты', style: TextStyle(fontSize: 13.5, color: AppColors.textMuted)),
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

  @override
  Widget build(BuildContext context) {
    final doc = widget.doc, due = doc.debt > 0, tone = due ? AppColors.warning : AppColors.success;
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
            child: Text('${payDay(p.at)} заплатили ${rub(p.amount)}${p.opId.isEmpty ? '' : ' из кассы'}${p.by.isEmpty ? '' : ', ${p.by}'}',
                style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted)),
          ),
        if (doc.over > 0)
          Padding(
            padding: const EdgeInsets.only(top: 6, left: 34),
            child: Text('Заплатили больше, чем стоит товар. Вернули деньги — отмените оплату',
                style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted)),
          ),
        const SizedBox(height: 10),
        if (due)
          FilledButton(
            key: const Key('supplier-pay'),
            onPressed: _busy ? null : () => showSupplierPay(context, [doc]),
            child: const Text('Оплатить'),
          )
        else if (doc.pays.isEmpty)
          OutlinedButton(
            key: const Key('supplier-owe'),
            onPressed: _busy ? null : () => _run(() => ReceiptsJournal.setCredit(doc, true, employeeName: Pd.actorName), 'Отмечено: взяли в долг'),
            child: const Text('Не оплачено, взяли в долг'),
          ),
        if (due && doc.pays.isEmpty)
          TextButton(
            onPressed: _busy ? null : () => _run(() => ReceiptsJournal.setCredit(doc, false, employeeName: Pd.actorName), 'Отмечено: оплачено'),
            child: const Text('Это не долг, оплатили сразу'),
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
Future<bool> showSupplierPay(BuildContext context, List<ReceiptDoc> docs) async {
  final m = ScaffoldMessenger.of(context);
  final done = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => _PaySheet(docs: [...docs]..sort((a, b) => a.at.compareTo(b.at))),
  );
  if (done != null) m.showSnackBar(SnackBar(content: Text(done)));
  return done != null;
}

class _PaySheet extends StatefulWidget {
  final List<ReceiptDoc> docs;
  const _PaySheet({required this.docs});

  @override
  State<_PaySheet> createState() => _PaySheetState();
}

class _PaySheetState extends State<_PaySheet> {
  late final double _debt = (widget.docs.fold<double>(0, (a, d) => a + d.debt) * 100).roundToDouble() / 100;
  late final _sum = TextEditingController(text: numText(_debt));
  bool _drawer = false, _busy = false;
  String? _shift, _error;

  @override
  void initState() {
    super.initState();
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
    final v = parsePrice(_sum.text);
    if (v == null || v <= 0) return setState(() => _error = 'Впишите сумму');
    if (v > _debt + 0.001) return setState(() => _error = 'Это больше долга: ${rub(_debt)}');
    setState(() {
      _busy = true;
      _error = null;
    });
    var rest = v;
    try {
      for (final d in widget.docs) {
        if (rest < 0.005) break;
        final part = rest < d.debt ? rest : d.debt;
        await ReceiptsJournal.pay(d, part, shiftId: _drawer ? _shift ?? '' : '', employeeName: Pd.actorName);
        rest -= part;
      }
      if (mounted) Navigator.pop(context, v >= _debt - 0.001 ? 'Долг закрыт' : 'Оплата записана, осталось ${rub(_debt - v)}');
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
        const SizedBox(height: 16),
        TextField(
          key: const Key('supplier-sum'),
          controller: _sum,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, fontFeatures: _tab),
          decoration: InputDecoration(labelText: 'Сколько заплатили', suffixText: '₽', errorText: _error, errorMaxLines: 3, helperText: 'Можно часть: остаток останется в долге', helperMaxLines: 2),
        ),
        if (_shift != null)
          SwitchListTile(
            key: const Key('supplier-drawer'),
            contentPadding: EdgeInsets.zero,
            value: _drawer,
            onChanged: _busy ? null : (v) => setState(() => _drawer = v),
            title: const Text('Взяли наличные из кассы'),
            subtitle: const Text('Запишется выплата, и смена сойдётся'),
          ),
        const SizedBox(height: 12),
        FilledButton(key: const Key('supplier-pay-ok'), onPressed: _busy ? null : _pay, child: Text(_busy ? 'Записываю…' : 'Оплачено')),
      ]),
    );
  }
}
