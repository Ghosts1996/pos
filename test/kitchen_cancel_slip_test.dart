// Убрали позицию из счёта после бегунка — в цех печатается «ОТМЕНА»
// (видео владельца 19.12.2026). Не печатали — отмена не нужна.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:hookah_pos/utils/kitchen_slips.dart';

OrderItem line({int qty = 3, int draft = 0, int sent = 0, String kind = 'bar'}) => OrderItem(
    menuItemId: 'm1', name: 'Чай таёжный', price: 700, qty: qty, kind: kind, since: DateTime(2026, 12, 19, 20),
    draft: draft, sent: sent);

SessionModel check(List<OrderItem> items) => SessionModel(
      id: 's1',
      tableId: 't1',
      tableName: 'БАР 2',
      employeeName: 'Алина',
      startTime: DateTime(2026, 12, 19, 19),
      plannedEnd: DateTime(2026, 12, 19, 23),
      orderItems: items,
      status: 'active',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('не печатали — отмены нет', () {
    expect(kitchenCancelledPrinted(line(sent: 0), 2), 0);
    expect(kitchenCancelSlip(check([line()]), line(), 1), isNull);
  });

  test('сначала убираются ненапечатанные, потом напечатанные', () {
    final l = line(qty: 3, sent: 2); // 2 напечатаны, 1 ещё нет
    expect(kitchenCancelledPrinted(l, 1), 0);
    expect(kitchenCancelledPrinted(l, 2), 1);
    expect(kitchenCancelledPrinted(l, 3), 2);
    // Ждущие кнопки «На кухню» убираются первыми.
    final d = line(qty: 3, draft: 1, sent: 2);
    expect(kitchenCancelledPrinted(d, 1), 0);
    expect(kitchenCancelledPrinted(d, 3), 2);
  });

  test('листок «ОТМЕНА» в цех позиции с причиной', () async {
    final l = line(qty: 1, sent: 1);
    final slip = kitchenCancelSlip(check([l]), l, 1, reason: 'Отказ гостя', waiter: 'Алина')!;
    expect(slip.cancel, isTrue);
    expect(slip.station, 'bar');
    expect(slip.title, 'ОТМЕНА · БАР');
    expect(slip.lines.single.qty, 1);
    final bytes = await buildKitchenSlipsBytes([slip]);
    expect(bytes, isNotEmpty);
    final hookah = line(qty: 1, sent: 1, kind: 'hookah');
    expect(kitchenCancelSlip(check([hookah]), hookah, 1)!.title, 'ОТМЕНА · КАЛЬЯНЫ');
  });
}
