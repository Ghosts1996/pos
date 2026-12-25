import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart' show FieldValue;

import '../models/fiscal_receipt.dart';
import 'app_scope.dart';
import 'fiscal_failed.dart';

/// Чек гостю на почту (SaaS). Письмо собирает и отправляет сервер
/// (saas-gateway/guest-receipt.js): касса сохраняет в счёте реквизиты
/// пробитого чека и кладёт заявку. Адреса почты в базе нет — он в
/// справочнике персональных данных.
class GuestReceipt {
  GuestReceipt._();

  static final _email =
      RegExp(r'^[^\s@<>",;:\\]+@[^\s@<>",;:\\]+\.[a-zа-яё0-9-]{2,}$', caseSensitive: false, unicode: true);

  /// Похоже на адрес почты (как на сервере).
  static bool emailOk(String v) => v.trim().length <= 120 && _email.hasMatch(v.trim());

  /// Онлайн-касса пробила чек продажи: ФН, ФД, ФПД и время — в счёт. По ним
  /// в письме рисуется QR для проверки в приложении ФНС.
  static Future<void> saveFiscal(FiscalReceipt r, FiscalReceiptResult res, {String? sessionId}) async {
    final id = sessionId ?? FiscalFailed.sessionOf(r);
    if (id.isEmpty || !res.success || res.queued || res.pending) return;
    final fn = res.fnNumber ?? '', fd = res.fiscalDocumentNumber ?? '', fp = res.fiscalSign ?? '';
    if (fn.isEmpty || fd.isEmpty || fp.isEmpty) return;
    try {
      await AppScope.col('sessions').doc(id).update({
        'fiscalResult.${r.entity == '2' ? 'second' : 'main'}': {
          'fn': fn,
          'fd': fd,
          'fp': fp,
          'at': DateTime.now().millisecondsSinceEpoch,
          if (res.fiscalTime != null) 't': res.fiscalTime,
          if (res.receiptUrl != null) 'url': res.receiptUrl,
        },
      }).timeout(const Duration(seconds: 5));
    } catch (_) {/* без связи запись уже в очереди */}
  }

  /// Попросить сервер отправить чек этого счёта. Повтор — письмо ещё раз.
  static Future<void> mail(String sessionId) =>
      AppScope.col('receiptMails').doc(sessionId).set({'status': 'new', 'at': FieldValue.serverTimestamp()});
}
