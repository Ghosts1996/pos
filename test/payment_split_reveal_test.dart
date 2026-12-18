import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';

void main() {
  test('раздельная оплата: второе поле получает остаток', () {
    expect(splitRestOnReveal(2080, 1000), 1080);
    expect(splitRestOnReveal(2580.5, 1000), 1580.5);
  });
  test('ничего не вписано или вписана вся сумма — сумма переезжает целиком', () {
    expect(splitRestOnReveal(2080, 0), isNull);
    expect(splitRestOnReveal(2080, 2080), isNull);
    expect(splitRestOnReveal(2080, 3000), isNull);
  });
}
