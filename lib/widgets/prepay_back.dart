import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../data/app_db.dart';
import '../models/cash_op.dart';
import '../models/employee.dart';
import '../models/reservation_model.dart';
import '../services/app_scope.dart';
import '../services/audit_log_service.dart';
import '../services/booking_fiscal_service.dart';
import '../services/fiscal_failed.dart';
import '../services/fiscal_queue.dart';
import '../services/kassa_service.dart';
import '../services/people_directory.dart';
import '../services/printer_service.dart';
import '../services/staff_perms.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import 'refund_money_flow.dart';

/// Предоплата отменённой брони или банкета (SaaS): одним нажатием — деньги
/// гостю (онлайн вернёт банк, картой — терминал, наличные — из кассы) и чек
/// возврата аванса. Раньше касса только советовала сделать это самим.
class PrepayBack {
  PrepayBack._();

  static Future<void> run(BuildContext context, ReservationModel r, {required Employee employee}) async {
    final online = _r2(r.prepaidTotal - r.depositKassa);
    final cash = _r2(r.depositCash);
    final card = _r2(r.depositKassa - r.depositCash);
    final what = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Предоплата ${rub(r.prepaidTotal)}'),
        content: Text([
          if (online > 0.004) 'Онлайн ${rub(online)} — касса попросит банк вернуть деньги гостю.',
          if (card > 0.004)
            'Картой ${rub(card)} — ${RefundMoney.terminal != null ? 'вернём на терминале' : 'оформите возврат на терминале'}.',
          if (cash > 0.004) 'Наличными ${rub(cash)} — отдайте из кассы, выплата запишется сама.',
          if (r.advanceFiscalized > 0.004) 'Чек возврата аванса касса пробьёт сама.',
          'Не возвращать можно, только если гость заранее согласился с такими условиями.',
        ].join('\n\n')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Позже')),
          TextButton(key: const Key('prepay-keep'), onPressed: () => Navigator.pop(ctx, 'kept'), child: const Text('Не возвращать')),
          FilledButton(key: const Key('prepay-return'), onPressed: () => Navigator.pop(ctx, 'returned'), child: const Text('Вернуть гостю')),
        ],
      ),
    );
    if (what == null || !context.mounted) return;
    if (!await StaffPerms.ensure(context, employeeId: employee.id, key: StaffPerms.refund, employeeName: employee.name)) return;
    if (!context.mounted) return;
    final back = what == 'returned';
    try {
      String? shift;
      if (back && cash > 0.004) {
        shift = '${(await AppScope.col('meta').doc('shiftState').get()).data()?['openShiftId'] ?? ''}';
        if (shift.isEmpty) throw StateError('Смена не открыта — откройте её, чтобы выдать наличные');
      }
      // Сначала банк: не вернул — бронь останется в списке, попробуем ещё раз.
      if (back && online > 0.004) {
        if (!context.mounted) return;
        final (_, ok) = await RefundMoney.bankBack(context, {'reservationId': r.id},
            paid: online, left: 'Бронь отменена, осталось вернуть деньги.');
        if (!ok) return;
      }
      if (!await _record(r, what, cash: back ? cash : 0, shift: shift, employee: employee)) {
        if (context.mounted) _say(context, 'С этой предоплатой уже решили на другой кассе');
        return;
      }
      unawaited(AuditLogService.instance
          .log(action: 'prepay_$what', employeeName: employee.name, employeeId: employee.id, tableName: r.tableName, amount: r.prepaidTotal)
          .catchError((Object _) {}));
      if (!back) return;
      final receipt = bookingAdvanceBack(r);
      var note = '';
      if (receipt != null && kassaService.isAvailable) {
        final res = await FiscalQueue.send(receipt);
        if (!res.success && !res.queued) {
          await FiscalFailed.keep(receipt, res.errorMessage ?? 'без описания', table: r.tableName);
          note = ' Чек возврата касса отклонила: он в красной строке в зале.';
        }
      }
      if (cash > 0.004) {
        unawaited(kickDrawerFor(reason: 'refund', employeeName: employee.name, employeeId: employee.id).catchError((Object _) => null));
      }
      if (context.mounted) await RefundMoney.cardBack(context, card);
      if (context.mounted) _say(context, 'Предоплата ${rub(r.prepaidTotal)} возвращается гостю.$note');
    } catch (e) {
      if (context.mounted) _say(context, humanError(e));
    }
  }

  /// Записать решение один раз: вторая касса то же нажатие не повторит.
  static Future<bool> _record(ReservationModel r, String kind, {required double cash, String? shift, required Employee employee}) {
    final ref = AppScope.col('reservations').doc(r.id);
    final op = AppScope.col('cashOps').doc();
    return AppDb.instance.runTransaction<bool>((tx) async {
      final cur = (await tx.get(ref)).data();
      if (cur == null || cur['prepayBack'] != null) return false;
      tx.update(ref, {
        'prepayBack': {'kind': kind, 'amount': r.prepaidTotal, 'at': Timestamp.now(), 'by': Pd.who(employee.name)},
        if (kind == 'returned') 'fiscalNeed': false,
      });
      if (cash > 0.004) {
        tx.set(
            op,
            CashOp(
              id: op.id,
              shiftId: shift!,
              type: CashOpType.payout,
              amount: cash,
              comment: 'Возврат предоплаты гостю',
              employeeName: employee.name,
              employeeId: employee.id,
              createdAt: DateTime.now(),
            ).toMap());
      }
      return true;
    });
  }

  static void _say(BuildContext context, String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 6)));

  static double _r2(double v) => (v * 100).roundToDouble() / 100;
}
