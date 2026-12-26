// «С собой и доставка»: заказ, который ждёт подтверждения, стоит первым —
// раньше новый оказывался в самом низу, под давно готовыми.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/widgets/delivery_order_card.dart';

void main() {
  SessionModel order(String id, String status, {String source = '', String type = 'takeaway'}) =>
      SessionModel(id: id, tableId: 'takeaway', tableName: id, employeeName: '', startTime: DateTime(2026), plannedEnd: DateTime(2026), orderType: type, deliveryStatus: status, source: source);

  test('ждущие подтверждения — первыми, остальные не перемешаны', () {
    final list = [
      order('courier', 'courier', source: 'app', type: 'delivery'),
      order('ready', 'ready'),
      order('own', 'new'),
      order('app', 'new', source: 'app', type: 'delivery'),
      order('kiosk', 'new', source: 'kiosk'),
      order('food', 'new', source: 'yandex_eda'),
      order('done', 'cooking', source: 'app'),
    ];
    expect([for (final s in DeliveryOrderCard.queue(list)) s.id],
        kSaasMode ? ['app', 'kiosk', 'food', 'courier', 'ready', 'own', 'done'] : ['app', 'courier', 'ready', 'own', 'kiosk', 'food', 'done'],
        reason: 'свой заказ по телефону подтверждать не нужно');
  });
}
