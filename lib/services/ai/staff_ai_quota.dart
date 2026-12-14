import 'package:cloud_firestore/cloud_firestore.dart';

import '../../build_info.dart';
import '../../data/server_clock.dart';
import '../app_scope.dart';
import '../staff_perms.dart';
import '../staff_session_store.dart';

/// Лимит вопросов ИИ-помощникам для сотрудника (SaaS): владелец в кабинете
/// («Команда» → сотрудник) выбирает «выключены», «до 7 в день», «до 15 в
/// день» или «без ограничений». Ответы кассы без ИИ (миксы, состав,
/// склад) в лимит не входят — считаются только вопросы, ушедшие к ИИ.
///
/// Счётчик — `aiStaffUsage/<сотрудник>_<день>` (общий для всех касс
/// заведения: пересесть на другой планшет лимит не обнуляет).
class StaffAiQuota {
  StaffAiQuota._();

  static String dayKey(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// Текст отказа или null, если вопрос можно задать (и он засчитан).
  static Future<String?> take({String? employeeId}) async {
    if (!kSaasMode) return null;
    final id = employeeId ?? await StaffSessionStore.instance.savedEmployeeId();
    final limit = StaffPerms.aiLimitOf(id);
    if (limit == null) return null;
    if (limit == 0) {
      return 'ИИ-помощники для вас выключены. Включить их может владелец: Кабинет → «Команда» → ваша карточка.';
    }
    final day = dayKey(ServerClock.now()?.toLocal() ?? DateTime.now());
    final ref = AppScope.col('aiStaffUsage').doc('${id}_$day');
    try {
      final snap = await ref.get().timeout(const Duration(seconds: 6));
      final used = ((snap.data()?['count'] as num?) ?? 0).toInt();
      if (used >= limit) return limitText(limit);
    } catch (_) {
      // Нет связи и копии — не мешаем работать, но засчитаем вопрос.
    }
    try {
      await ref.set({
        'count': FieldValue.increment(1),
        'employeeId': id,
        'day': day,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (_) {}
    return null;
  }

  static String limitText(int limit) =>
      'На сегодня вопросы к ИИ закончились: можно $limit в день. Ответы без ИИ — про миксы, состав, '
      'что подать к блюду и склад — работают как обычно. Увеличить лимит может владелец в кабинете.';
}
