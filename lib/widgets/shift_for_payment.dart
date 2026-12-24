import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/shift_model.dart';
import '../services/firestore_service.dart';
import '../services/net_status.dart';
import '../services/staff_session_store.dart';

/// Оплата при закрытой смене заведения (SaaS). Смену закрыл другой сотрудник
/// или при входе нажали «Позже» — такая оплата не попадала ни в один
/// Z-отчёт, а наличные всплывали излишком в следующей смене.
class ShiftForPayment {
  ShiftForPayment._();

  /// «Без смены» — не спрашиваем на каждом чеке до этого времени.
  static DateTime? _skipUntil;

  @visibleForTesting
  static void reset() => _skipUntil = null;

  /// true — можно принимать оплату; false — кассир передумал.
  static Future<bool> ensure(BuildContext context, {required String employeeId, required String employeeName}) async {
    // Без связи знать о смене неоткуда — кассу не держим.
    if (!kSaasMode || !NetStatus.online.value) return true;
    if (_skipUntil?.isAfter(DateTime.now()) ?? false) return true;
    final fs = FirestoreService();
    ShiftModel? open;
    try {
      open = await fs.currentOpenShift().timeout(const Duration(seconds: 3));
    } catch (_) {
      return true;
    }
    if (open != null || !context.mounted) return true;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Смена не открыта'),
        content: const Text('Оплата не попадёт в Z-отчёт, а наличные окажутся излишком в кассе. '
            'Откройте смену — это одно нажатие.'),
        actions: [
          TextButton(
              key: const Key('pay-no-shift'),
              onPressed: () => Navigator.pop(ctx, 'skip'),
              child: const Text('Без смены')),
          FilledButton(
              key: const Key('pay-open-shift'),
              onPressed: () => Navigator.pop(ctx, 'open'),
              child: const Text('Открыть и оплатить')),
        ],
      ),
    );
    if (choice == null) return false;
    if (choice == 'skip') {
      _skipUntil = DateTime.now().add(const Duration(hours: 12));
      return true;
    }
    try {
      await fs.openShiftIfNeeded(employeeName, employeeId: employeeId).timeout(const Duration(seconds: 10));
      // Своя смена сотрудника и вызовы на этот планшет — как при обычном
      // открытии. Не вышло — оплате это не мешает.
      if (employeeId.isNotEmpty) {
        try {
          final me = (await fs.employeesOnce()).where((e) => e.id == employeeId).firstOrNull;
          if (me != null) await fs.clockIn(me);
          await StaffSessionStore.instance.rememberShiftOwner(employeeId);
        } catch (_) {}
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Смену открыть не удалось — откройте её в меню сотрудника')));
      }
    }
    return true;
  }
}
