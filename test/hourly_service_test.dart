import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/hourly.dart';
import 'package:hookah_pos/utils/sale_kind.dart';

void main() {
  test('начатые часы: минимум 1, 61 минута — 2 часа', () {
    final t0 = DateTime(2026, 12, 14, 20);
    expect(HourlyLines.hoursFor(t0, t0), 1);
    expect(HourlyLines.hoursFor(t0, t0.add(const Duration(minutes: 59))), 1);
    expect(HourlyLines.hoursFor(t0, t0.add(const Duration(minutes: 60))), 1);
    // 5 минут запаса: задержались на минуту — всё ещё 1 час.
    expect(HourlyLines.hoursFor(t0, t0.add(const Duration(minutes: 64))), 1);
    expect(HourlyLines.hoursFor(t0, t0.add(const Duration(minutes: 66))), 2);
    expect(HourlyLines.hoursFor(t0, t0.add(const Duration(hours: 3, minutes: 6))), 4);
  });

  test('строка услуги сразу подана — на кухню не уходит', () {
    final i = HourlyLines.served(OrderItem(name: 'Пробковый сбор', price: 500, qty: 2, kind: SaleKind.service, since: DateTime.now()));
    expect(i.unsent, 0);
    expect(i.pending, 0);
    expect(i.toServe, 0);
    expect(SaleKind.normalize('service'), 'service');
    expect(SaleKind.all.contains('service'), isFalse);
  });

  test('почасовая строка сохраняется в базе и в копиях', () {
    final i = OrderItem(name: 'Кабинка', price: 500, qty: 1, hourly: true, since: DateTime(2026, 12, 14, 20));
    final back = OrderItem.fromMap(i.toMap());
    expect(back.hourly, isTrue);
    expect(back.copyWith(qty: 3).hourly, isTrue);
    expect(back.plus(1).hourly, isTrue);
    expect(back.withNote('x').hourly, isTrue);
  });

  test('nextDue: следующий час после начатых', () {
    final t0 = DateTime(2026, 12, 14, 20);
    final items = [OrderItem(name: 'Кабинка', price: 500, qty: 2, hourly: true, since: t0)];
    expect(HourlyLines.nextDue(items), t0.add(const Duration(hours: 2, minutes: 5)));
    expect(HourlyLines.nextDue([OrderItem(name: 'Чай', price: 1, qty: 1)]), isNull);
  });

  test('остановить время: часы на сейчас, дальше не растёт', () {
    final t0 = DateTime(2026, 12, 14, 20);
    final items = [HourlyLines.served(OrderItem(menuItemId: 'cab', name: 'Кабинка', price: 500, qty: 1, hourly: true, since: t0))];
    expect(HourlyLines.stop(items, 'cab', at: t0.add(const Duration(minutes: 90))), isTrue);
    expect(items.first.hourly, isFalse);
    expect(items.first.qty, 2);
    expect(HourlyLines.sync(items, at: t0.add(const Duration(hours: 5))), isFalse);
    expect(items.first.qty, 2);
  });
}
