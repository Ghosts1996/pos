import 'dart:async';

import '../build_info.dart';
import '../models/session_model.dart';
import '../utils/kitchen_slips.dart';
import 'printer_service.dart';

/// Позицию убрали из счёта после бегунка — печатаем в её цех (кухня, бар,
/// лаунж-зона) листок «ОТМЕНА · НЕ ГОТОВИТЬ» (SaaS, видео 19.12.2026).
/// Возвращает текст проблемы для кассира или null, если всё в порядке или
/// печатать нечего (бегунки выключены, штуки ещё не уходили в цех).
Future<String?> printKitchenCancel(SessionModel session, OrderItem line, int removed,
    {String reason = '', String waiter = ''}) async {
  if (!kSaasMode || !printKitchenTickets) return null;
  final slip = kitchenCancelSlip(session, line, removed, reason: reason, waiter: waiter);
  if (slip == null) return null;
  final target = printerForStation(slip.station);
  if (target == null) return 'Отмена не напечаталась: нет принтера «${slip.stationTitle.toLowerCase()}»';
  try {
    await target.$1.printKitchenSlips([slip]).timeout(const Duration(seconds: 20));
    return null;
  } catch (_) {
    return 'Отмена не напечаталась в «${slip.stationTitle.toLowerCase()}» — скажите цеху голосом';
  }
}
