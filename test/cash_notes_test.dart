import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/cash_notes.dart';

void main() {
  test('чем гость заплатит наличными: суммы больше счёта, без повторов', () {
    expect(cashNotes(1450), [1500, 2000, 5000]);
    expect(cashNotes(1330.5), [1400, 1500, 2000, 5000]);
    expect(cashNotes(2000), [5000], reason: 'ровно — без сдачи, такой кнопки не надо');
    expect(cashNotes(0), isEmpty);
    expect(cashNotes(99.99), [100, 500, 1000, 2000]);
    expect(cashNotes(5200), [5500, 6000, 10000]);
  });
}
