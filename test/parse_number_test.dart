import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/parse.dart';

void main() {
  test('число из поля: обычные записи', () {
    expect(parseNumber('1 250,5'), 1250.5);
    expect(parseNumber(' 350 ₽'), 350);
    expect(parseNumber('-3'), -3);
    expect(parseNumber('0.5'), 0.5);
    expect(parseNumber(',5'), 0.5);
    expect(parseNumber('12\u00A0000'), 12000);
  });

  test('мусор, бесконечность и огромные числа — null', () {
    for (final s in ['', 'NaN', 'Infinity', '-Infinity', '1e999', '1e5', 'abc', '1,2,3', '5000000000', null]) {
      expect(parseNumber(s), isNull, reason: '$s');
    }
  });
}
