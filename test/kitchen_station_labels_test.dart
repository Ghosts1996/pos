import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/kitchen_slips.dart';
import 'package:hookah_pos/utils/sale_kind.dart';

// Кнопка отправки и подписи называют цех (23.12.2026, владелец: «тут кальян,
// а не кухня и не бар»).
void main() {
  test('один цех — его название, несколько — «Отправить в цеха»', () {
    expect(sendButtonLabel({SaleKind.hookah}), 'Кальянщику');
    expect(sendButtonLabel({SaleKind.bar}), 'В бар');
    expect(sendButtonLabel({SaleKind.kitchen}), 'На кухню');
    expect(sendButtonLabel({SaleKind.kitchen, SaleKind.hookah}), 'Отправить в цеха');
    expect(stationsWho({SaleKind.hookah}), 'кальянщик');
    expect(stationsWho({SaleKind.kitchen, SaleKind.bar, SaleKind.hookah}), 'кухня, бар и кальянщик');
    expect(stationsWhere({SaleKind.hookah}), 'кальянщику');
    expect(stationsWhere({SaleKind.bar, SaleKind.kitchen}), 'на кухню и в бар');
  });
}
