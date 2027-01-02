import 'package:flutter/material.dart';

import '../models/session_model.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/part_refund.dart';
import '../utils/refund_money.dart';
import 'refund_money_flow.dart';

/// Что решили вернуть: [take] — номер строки чека → сколько штук; null — весь чек.
typedef PartRefundChoice = ({Map<int, int>? take, bool cashFirst, bool restock});

/// «Вернуть часть блюд» (SaaS): отметить блюда и сразу увидеть, сколько и
/// чем отдать гостю — со скидкой, обслуживанием и бонусами этого чека.
class PartRefundSheet extends StatefulWidget {
  final SessionModel session;
  const PartRefundSheet({super.key, required this.session});

  static Future<PartRefundChoice?> show(BuildContext context, SessionModel s) => showModalBottomSheet<PartRefundChoice>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (_) => PartRefundSheet(session: s),
      );

  @override
  State<PartRefundSheet> createState() => _PartRefundSheetState();
}

class _PartRefundSheetState extends State<PartRefundSheet> {
  final Map<int, int> _take = {};
  bool _cash = false, _restock = false;

  SessionModel get s => widget.session;

  void _set(int i, int n) => setState(() => n <= 0 ? _take.remove(i) : _take[i] = n);

  bool get _all {
    for (var i = 0; i < s.orderItems.length; i++) {
      if (PartRefund.canPick(s.orderItems[i]) && (_take[i] ?? 0) < s.orderItems[i].qty) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final muted = TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted);
    final all = _all;
    PartRefund? plan;
    String? error;
    if (_take.isNotEmpty && !all) {
      try {
        plan = PartRefund.plan(s, _take, cashFirst: _cash);
      } catch (e) {
        error = e is StateError ? e.message : humanError(e);
      }
    }
    final money = all ? PartMoney.of(s) : plan?.backMoney;
    // Платили и наличными, и картой — чем отдать, решает кассир.
    final own = PartMoney.of(s);
    final choose = plan != null && own.cash > 0.004 && own.card + own.terminal > 0.004;
    final free = plan != null && plan.money < 0.005;
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scroll) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 6),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Что вернуть?', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text('${s.tableName}, чек на ${rub(s.totalWithDiscount)}. Остальное останется оплаченным.', style: muted),
          ]),
        ),
        Expanded(
          child: ListView(
            controller: scroll,
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
            children: [
              for (var i = 0; i < s.orderItems.length; i++)
                if (PartRefund.canPick(s.orderItems[i])) _line(i, s.orderItems[i]),
              if (error == null && _take.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (choose) ...[
                      const SizedBox(height: 10),
                      SegmentedButton<bool>(
                        key: const Key('part-how'),
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(value: false, label: Text('На карту')),
                          ButtonSegment(value: true, label: Text('Наличными')),
                        ],
                        selected: {_cash},
                        onSelectionChanged: (v) => setState(() => _cash = v.first),
                      ),
                    ],
                    const SizedBox(height: 8),
                    if (free)
                      Text('За эти блюда гость деньгами не платил. Бонусы вернутся ему на счёт.', style: muted)
                    else if (money != null)
                      for (final l in refundMoneyHints(_shown(money), terminalLinked: RefundMoney.terminal != null))
                        Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(l, style: muted)),
                    const SizedBox(height: 8),
                    SegmentedButton<bool>(
                      key: const Key('part-stock'),
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(value: false, label: Text('В потери')),
                        ButtonSegment(value: true, label: Text('На склад')),
                      ],
                      selected: {_restock},
                      onSelectionChanged: (v) => setState(() => _restock = v.first),
                    ),
                    const SizedBox(height: 4),
                    Text(_restock ? 'Вернулось целым: закрытая бутылка, банка' : 'Блюдо приготовлено: продукты уйдут в потери', style: muted),
                  ]),
                ),
            ],
          ),
        ),
        Flexible(
          flex: 0,
          child: Container(
          decoration: BoxDecoration(
            color: AppColors.surface,
            border: Border(top: BorderSide(color: AppColors.border)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
          child: SafeArea(
            top: false,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (error != null)
                Text(error, style: TextStyle(color: AppColors.danger, fontWeight: FontWeight.w600))
              else if (_take.isEmpty)
                Text('Нажмите на блюдо, которое вернул гость', style: muted)
              else ...[
                Row(children: [
                  const Expanded(child: Text('Вернуть гостю', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
                  Text(rub(all ? own.total : plan!.money), key: const Key('part-sum'), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
                ]),
              ],
              const SizedBox(height: 12),
              FilledButton(
                key: const Key('part-go'),
                style: FilledButton.styleFrom(backgroundColor: AppColors.danger, minimumSize: const Size.fromHeight(54)),
                onPressed: error == null && _take.isNotEmpty
                    ? () => Navigator.pop<PartRefundChoice>(context, (take: all ? null : Map.of(_take), cashFirst: _cash, restock: _restock))
                    : null,
                child: Text(all ? 'Вернуть весь чек' : 'Оформить возврат'),
              ),
            ]),
          ),
        )),
      ]),
    );
  }

  /// Чек с деньгами возврата — только для подсказок «чем отдать».
  SessionModel _shown(PartMoney m) => SessionModel(
        id: s.id, tableId: s.tableId, tableName: s.tableName, employeeName: '', startTime: s.startTime, plannedEnd: s.plannedEnd,
        paymentCash: m.cash, paymentCard: m.card, paymentTerminal: m.terminal, paymentDeposit: m.deposit, paymentDebt: m.debt,
        paymentAggregator: m.aggregator, aggregatorName: s.aggregatorName, guestPaidTotal: m.online, terminalBank: s.terminalBank,
      );

  Widget _line(int i, OrderItem item) {
    final n = _take[i] ?? 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: n > 0 ? AppColors.wash(AppColors.danger, .10) : AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: Key('part-line-$i'),
          onTap: () => _set(i, n >= item.qty ? 0 : n + 1),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(item.displayName, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text('${item.qty} × ${rub(item.price)}', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                ]),
              ),
              IconButton(
                key: Key('part-minus-$i'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: n > 0 ? () => _set(i, n - 1) : null,
                icon: const Icon(Icons.remove_rounded),
              ),
              SizedBox(
                width: 54,
                child: FittedBox(fit: BoxFit.scaleDown, child: Text('$n из ${item.qty}',
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: n > 0 ? AppColors.danger : AppColors.textMuted))),
              ),
              IconButton(
                key: Key('part-plus-$i'),
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: n < item.qty ? () => _set(i, n + 1) : null,
                icon: const Icon(Icons.add_rounded),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
