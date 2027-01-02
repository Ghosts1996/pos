import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/fiscal_receipt.dart';
import '../models/reservation_model.dart';
import '../models/session_model.dart';
import '../utils/human_error.dart';
import 'app_scope.dart';
import 'firestore_service.dart';
import 'fiscal_failed.dart';
import 'fiscal_queue.dart';
import 'kassa_service.dart';

/// Чек «возврат прихода» по чеку, сохранённому при оплате: при возврате и
/// при переоткрытии чека. Возвращает текст ошибки, если возврат придётся
/// пробить на ККТ вручную; null — чек отправлен (или встал в очередь).
Future<String?> sendFiscalRefund(SessionModel s, {FirestoreService? fs}) async {
  final db = fs ?? FirestoreService();
  String? error;
  try {
    // Два юрлица — возврат по каждому чеку на его кассу.
    final saved = await db.fiscalReceiptsOf(s.id);
    if (saved.isEmpty) {
      error = 'чек продажи пробит до обновления кассы, и его состава нет в базе';
    } else {
      var advance = s.advancePaid;
      var cash = advance > 0.004 ? await _advanceCash(s.id) : 0.0;
      for (final raw in saved) {
        var sale = FiscalReceipt.fromJson(raw);
        // Аванс брони зачли оплатой — теперь его отдают деньгами: в чеке
        // возврата так, как вернули, а не «зачёт аванса».
        if (advance > 0.004) {
          final r = advanceAsMoney(sale.payments, advance, cash);
          sale = sale.copyWith(payments: r.payments);
          advance = r.advance;
          cash = r.cash;
        }
        if (!kassaFor(sale).isAvailable) {
          error ??= 'касса не настроена (Настройки → Интеграции)';
          continue;
        }
        final result = await FiscalQueue.send(sale.asRefund());
        if (!result.success && !result.queued) {
          error ??= 'касса отклонила чек возврата: ${result.errorMessage ?? 'без описания'}';
          await FiscalFailed.keep(sale.asRefund(), result.errorMessage ?? 'без описания', table: s.tableName);
        }
      }
    }
  } catch (e) {
    error = 'не удалось отправить чек возврата: ${humanError(e, lower: true)}';
  }
  unawaited(db.markFiscalRefund(s.id, error: error).catchError((Object _) {}));
  return error;
}

/// Сколько из аванса брони приняли наличными на кассе.
Future<double> _advanceCash(String sessionId) async {
  try {
    final id = '${(await AppScope.col('sessions').doc(sessionId).get()).data()?['reservationId'] ?? ''}';
    if (id.isEmpty) return 0;
    return ReservationModel.fromDoc(await AppScope.col('reservations').doc(id).get()).depositCash;
  } catch (_) {
    return 0;
  }
}

/// «Зачёт аванса» на сумму [advance] — наличными ([cash]) и безналичными.
/// Остальная предоплата (депозит гостя) остаётся: её вернут на депозит.
@visibleForTesting
({List<FiscalPayment> payments, double advance, double cash}) advanceAsMoney(
    List<FiscalPayment> payments, double advance, double cash) {
  double r2(double v) => (v * 100).roundToDouble() / 100;
  final sums = <String, double>{};
  void add(String type, double v) => sums[type] = r2((sums[type] ?? 0) + v);
  for (final p in payments) {
    if (p.type != 'prepayment' || advance <= 0.004) {
      add(p.type, p.amount);
      continue;
    }
    final part = p.amount < advance ? p.amount : advance;
    final inCash = part < cash ? part : cash;
    if (inCash > 0.004) add('cash', inCash);
    if (part - inCash > 0.004) add('card', r2(part - inCash));
    if (p.amount - part > 0.004) add('prepayment', r2(p.amount - part));
    advance = r2(advance - part);
    cash = r2(cash - inCash);
  }
  return (payments: [for (final e in sums.entries) FiscalPayment(e.key, e.value)], advance: advance, cash: cash);
}
