// SaaS: flutter test --dart-define=SAAS_MODE=true
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/hourly.dart';

void main() {
  test('касса сама добавляет следующий час (+цена часа), количество не уменьшает', () {
    final t0 = DateTime(2026, 12, 14, 20);
    final items = [HourlyLines.served(OrderItem(name: 'Кабинка', price: 500, qty: 1, hourly: true, since: t0))];
    final changed = HourlyLines.sync(items, at: t0.add(const Duration(minutes: 66)));
    if (!kSaasMode) {
      expect(changed, isFalse);
      return;
    }
    expect(changed, isTrue);
    expect(items.first.qty, 2);
    expect(items.first.total, 1000);
    expect(items.first.unsent, 0);
    expect(HourlyLines.sync(items, at: t0.add(const Duration(minutes: 90))), isFalse);
    expect(HourlyLines.sync(items, at: t0.add(const Duration(minutes: 30))), isFalse);
    expect(items.first.qty, 2);
  });
}
