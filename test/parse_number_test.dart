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

  test('в поле правки — без потери копеек', () {
    expect(numText(350), '350');
    expect(numText(99.5), '99,5');
    expect(numText(99.99), '99,99');
    expect(numText(100), '100');
    expect(numText(1000.10), '1000,1');
    expect(numText(0), '0');
    for (final v in [0.05, 7.5, 99.5, 1250, 100, 10.01]) {
      expect(parseNumber(numText(v)), v, reason: 'открыл и сохранил — то же число');
    }
  });

  test('цена и скидка: рамки', () {
    expect(parsePrice(''), 0);
    expect(parsePrice('99,50'), 99.5);
    for (final s in ['-350', '350р', 'NaN', '1.200,50']) {
      expect(parsePrice(s), isNull, reason: s);
    }
    expect(parsePercent('7,5 %'), 7.5);
    expect(parsePercent('100'), 100);
    for (final s in ['', '0', '-10', '150', 'abc']) {
      expect(parsePercent(s), isNull, reason: s);
    }
    expect([clampPercent(150), clampPercent(-20), clampPercent('x'), clampPercent(null), clampPercent(15)], [100, 0, 0, 0, 15]);
  });
}
