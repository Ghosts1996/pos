import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/bill_merge.dart';

SessionModel _s(String id, {bool training = false, double paid = 0, double advance = 0, double discount = 0, String status = 'active'}) => SessionModel(
      id: id,
      tableId: 't',
      tableName: 'Стол 1',
      status: status,
      startTime: DateTime(2026, 12, 27, 20),
      plannedEnd: DateTime(2026, 12, 27, 22),
      employeeName: 'Аня',
      orderItems: const [],
      training: training,
      guestPaidTotal: paid,
      advancePaid: advance,
      discountPercent: discount,
    );

void main() {
  test('какие счета не объединить: учебный, закрытый, уже оплаченный гостем, с другой скидкой', () {
    expect(BillMerge.problem(_s('a'), _s('b')), isNull);
    expect(BillMerge.problem(_s('a'), _s('a')), isNotNull);
    expect(BillMerge.problem(_s('a'), _s('b', status: 'closed')), contains('закрыт'));
    expect(BillMerge.problem(_s('a'), _s('b', training: true)), contains('Учебный'));
    // Деньги влитого счёта потерялись бы — и оплата онлайн, и предоплата брони.
    expect(BillMerge.problem(_s('a'), _s('b', paid: 500)), contains('внёс деньги'));
    expect(BillMerge.problem(_s('a'), _s('b', advance: 500)), contains('внёс деньги'));
    expect(BillMerge.problem(_s('a', paid: 500, advance: 100), _s('b')), isNull, reason: 'к оплаченному присоединять можно');
    expect(BillMerge.problem(_s('a', discount: 10), _s('b')), contains('скидки'));
  });
}
