import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../build_info.dart';
import '../models/session_model.dart';
import '../utils/human_error.dart';
import '../utils/kitchen_slips.dart';
import 'app_scope.dart';
import 'firestore_service.dart';
import 'printer_service.dart';

/// Итог печати бегунков: что вышло, что — нет, есть ли вообще принтер.
typedef SlipsResult = ({List<KitchenSlip> printed, List<String> failed, bool noPrinter});

/// Бегунки, которые есть куда печатать. SaaS: только цехам со своим принтером.
List<KitchenSlip> printableSlips(SessionModel s) => [
      for (final x in kitchenSlipsFor(s))
        if (!kSaasMode || stationHasPrinter(x.station)) x
    ];

/// Печатает бегунки — каждый цех на свой принтер — и отмечает отправленным
/// только то, что вышло: остальное останется в «Новое в заказе».
Future<SlipsResult> printSlips(FirestoreService fs, String sessionId, List<KitchenSlip> slips) async {
  final groups = <String, (ReceiptPrinter, List<KitchenSlip>)>{};
  final printed = <KitchenSlip>[];
  final failed = <String>[];
  for (final slip in slips) {
    final target = printerForStation(slip.station);
    if (target == null) {
      failed.add(slip.title.toLowerCase());
      continue;
    }
    groups.putIfAbsent(target.$2, () => (target.$1, <KitchenSlip>[])).$2.add(slip);
  }
  if (groups.isEmpty) return (printed: printed, failed: failed, noPrinter: true);
  for (final g in groups.values) {
    try {
      // Принтер молчит — не держим кнопку «На кухню» дольше 20 с (SaaS).
      final job = g.$1.printKitchenSlips(g.$2);
      await (kSaasMode ? job.timeout(const Duration(seconds: 20)) : job);
      printed.addAll(g.$2);
    } catch (_) {
      failed.addAll(g.$2.map((s) => s.title.toLowerCase()));
    }
  }
  try {
    if (printed.isNotEmpty) await fs.markItemsSent(sessionId, kitchenSlipsSentQty(printed));
  } catch (e) {
    failed.add('отметка в базе: ${humanError(e, lower: true)}');
  }
  return (printed: printed, failed: failed, noPrinter: false);
}

/// Заказ гостя приняли в чек — бегунок печатаем сразу (SaaS). Принимают его
/// из зала или с экрана цеха, стол при этом не открывают, и кухня без своего
/// экрана о заказе не узнавала, пока официант не зайдёт в счёт.
/// Возвращает, что не напечаталось; null — всё в порядке или печатать нечего.
Future<String?> printAcceptedOrder(String sessionId) async {
  if (!kSaasMode || !printKitchenTickets) return null;
  try {
    final doc = await AppScope.col('sessions')
        .doc(sessionId)
        .get(const GetOptions(source: Source.server))
        .timeout(const Duration(seconds: 8));
    if (!doc.exists) return null;
    final slips = printableSlips(SessionModel.fromDoc(doc));
    if (slips.isEmpty) return null;
    final r = await printSlips(FirestoreService(), sessionId, slips);
    return r.failed.isEmpty ? null : r.failed.join(', ');
  } catch (_) {
    return 'бегунок';
  }
}

/// «Напечатать ещё раз» в окне «Что делать»: только то, что не вышло, —
/// напечатанное уже отмечено отправленным и второй раз не выйдет.
Future<void> reprintSlips(String sessionId) async {
  final left = await printAcceptedOrder(sessionId);
  if (left != null) throw 'Не напечаталось: $left. Проверьте принтер';
}
