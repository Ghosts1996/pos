import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/services/kolibri_notifications.dart';
import 'package:hookah_pos/models/reservation_model.dart';
import 'package:hookah_pos/models/session_model.dart';

/// Служебная плашка приложения гостя висит, только пока ему есть чего ждать.
void main() {
  final now = DateTime(2026, 12, 26, 20);
  ReservationModel book(ReservationStatus st, Duration after) => ReservationModel(
      id: 'r', tableId: 't', tableName: '4', guestName: '', phone: '', guestsCount: 2,
      startTime: now.add(after), status: st, createdAt: now);
  SessionModel order(String status, {Duration ago = const Duration(minutes: 20), String type = 'delivery'}) =>
      SessionModel(id: 's', tableId: '', tableName: '', employeeName: '', plannedEnd: now, startTime: now.subtract(ago), orderType: type, deliveryStatus: status);
  bool waits({String table = '', List<ReservationModel> books = const [], List<SessionModel> orders = const []}) =>
      guestIsWaiting(activeSessionId: table, reservations: books, orders: orders, now: now);

  test('ждать нечего — плашки нет', () {
    expect(waits(), isFalse);
    expect(waits(books: [book(ReservationStatus.confirmed, const Duration(days: 3))]), isFalse, reason: 'подтверждена, до неё далеко: напомнит сам телефон');
    expect(waits(books: [book(ReservationStatus.confirmed, const Duration(hours: -2)), book(ReservationStatus.cancelled, const Duration(hours: 2))]), isFalse);
    expect(waits(orders: [order('done'), order('cancelled'), order('cooking', ago: const Duration(hours: 20))]), isFalse);
  });

  test('за столом, бронь без ответа или сегодня, заказ в пути — ждём', () {
    expect(waits(table: 's1'), isTrue);
    expect(waits(books: [book(ReservationStatus.newRequest, const Duration(days: 3))]), isTrue);
    expect(waits(books: [book(ReservationStatus.confirmed, const Duration(hours: 5))]), isTrue);
    for (final st in ['new', 'accepted', 'cooking', 'courier']) {
      expect(waits(orders: [order(st)]), isTrue, reason: st);
    }
  });
}
