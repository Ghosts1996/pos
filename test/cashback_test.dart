import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/cashback.dart';

void main() {
  double base({double paid = 0, double bill = 0, double total = 0, double promo = 0, double bonus = 0}) =>
      cashbackBase(paid: paid, bill: bill, total: total, promoBase: promo, bonusSpent: bonus);

  test('обычный чек: кешбэк со всей оплаченной еды, без позиций 18+', () {
    expect(base(paid: 1000, bill: 1000, total: 1000, promo: 1000), 1000);
    expect(base(paid: 2000, bill: 2000, total: 2000, promo: 1000), 1000);
    expect(base(paid: 1000, bill: 1000, total: 1000, promo: 0), 0);
  });

  test('скидка уменьшает только еду — за кальян кешбэка нет', () {
    // Еда 1000 со скидкой 50 % + кальян 1000 = 1500: еды оплачено 500.
    expect(base(paid: 1500, bill: 1500, total: 2000, promo: 1000), 500);
  });

  test('еду закрыли бонусами — деньги только за кальян, кешбэка нет', () {
    expect(base(paid: 1000, bill: 2000, total: 2000, promo: 1000, bonus: 1000), 0);
    expect(base(paid: 1500, bill: 2000, total: 2000, promo: 1000, bonus: 500), 500);
  });

  test('часть в долг или за счёт заведения — доля с живых денег', () {
    expect(base(paid: 500, bill: 1000, total: 1000, promo: 1000), 500);
    expect(base(paid: 1000, bill: 2000, total: 2000, promo: 1000), 500);
  });

  test('нули, пустой чек, бонусов больше счёта', () {
    expect(base(), 0);
    expect(base(paid: 300), 300);
    expect(base(paid: 100, bill: 100, total: 100, promo: 100, bonus: 500), 0);
    expect(base(paid: -5, bill: 100, total: 100, promo: 100), 0);
    expect(base(paid: double.nan, bill: 100, total: 100, promo: 100), 0);
  });
}
