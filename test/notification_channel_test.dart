import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/notification_service.dart';

// Срочные уведомления («Готово», вызовы гостей) должны вибрировать — иначе
// и часы показывают их без вибрации.
void main() {
  test('тихий канал или без вибрации — касса подсказывает, что включить', () {
    expect(NotificationService.urgentIssueText(importance: Importance.max, vibration: true, sound: true), isNull);
    expect(NotificationService.urgentIssueText(importance: Importance.max, vibration: false, sound: true),
        contains('выключена вибрация'));
    expect(NotificationService.urgentIssueText(importance: Importance.low, vibration: true, sound: false),
        contains('приходят тихо'));
  });

  test('ZalPOS: срочный канал создаётся заново (старый мог остаться без вибрации)', () {
    expect(NotificationService.urgentChannelId, kSaasMode ? 'zalpos_alerts' : 'zalpos_urgent');
  });
}
