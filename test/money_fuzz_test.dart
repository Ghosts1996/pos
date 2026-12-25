// Деньги до копейки на случайных чеках — касса против сервера, кабинета,
// выгрузки и веб-версии гостя (saas-gateway/test.money-fuzz.js): тот же
// генератор, те же контрольные суммы (test-fixtures/money-fuzz.json).
// Второй тест — кассовый чек: сумма строк = счёт = сумма оплат, у двух
// юрлиц — вместе. --dart-define=MONEY_FUZZ=100000 — большой прогон.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/parse.dart';
import 'package:hookah_pos/utils/promo_policy.dart';

const _count = int.fromEnvironment('MONEY_FUZZ', defaultValue: 20000);

int Function(int) _rng(int seed) {
  var x = seed;
  return (n) {
    x = (x * 48271) % 2147483647;
    return x % n;
  };
}

const _names = ['Латте', 'Стейк Рибай', 'Кальян «Дарк»', 'Том Ям', 'Чай', 'Сигара', 'Пицца', 'Лимонад'];
const _special = ['zalpos_service', 'zalpos_delivery', 'zalpos_table_deposit'];
const _discounts = [0, 0, 0, 5, 7.5, 10, 12.35, 15, 20, 33.33, 50, 100, 150];

(SessionModel, bool) _check(int Function(int) r, {bool kop = false}) {
  final lines = <OrderItem>[];
  final count = 1 + r(9);
  for (var k = 0; k < count; k++) {
    final kind = r(10);
    var qty = 1 + r(6);
    var id = 'm$k', name = _names[r(_names.length)];
    final noPromo = r(12) == 0;
    double price;
    if (kind < 4) {
      price = (1 + r(300)) * 10;
    } else if (kind < 7) {
      price = r(500000) / 100;
    } else if (kind == 7) {
      price = ((1 + r(5000)) * (1 + r(3000))) / 1000;
    } else if (kind == 8) {
      price = r(200000) / 100;
      qty = 1;
      id = _special[r(3)];
      name = 'Услуга';
    } else {
      price = (1 + r(99)) + 0.99;
      qty = 1 + r(40);
    }
    lines.add(OrderItem(menuItemId: id, name: name, price: kop ? toKop(price) : price, qty: qty, noPromo: noPromo));
  }
  final discount = clampPercent(_discounts[r(_discounts.length)]);
  final exclude = r(4) != 0;
  final t = DateTime(2026);
  return (
    SessionModel(
        id: 's', tableId: 't', tableName: 'Стол', employeeName: 'Анна', startTime: t, plannedEnd: t, status: 'active',
        discountPercent: discount, orderItems: lines),
    exclude
  );
}

int _kop(double v) => (v * 100).round();

void main() {
  tearDown(() => PromoPolicy.excludeTobacco = true);

  test('счёт кассы = сервер = кабинет = гость на случайных чеках', () {
    final fx = jsonDecode(File('saas-gateway/test-fixtures/money-fuzz.json').readAsStringSync()) as Map<String, dynamic>;
    final blocks = (fx['blocks'] as List).cast<int>();
    final r = _rng(fx['seed'] as int);
    for (var b = 0; b < _count ~/ 1000 && b < blocks.length; b++) {
      var h = 0;
      for (var i = 0; i < 1000; i++) {
        final (s, exclude) = _check(r);
        PromoPolicy.excludeTobacco = exclude;
        h = (h * 31 + _kop(s.totalWithDiscount)) % 2147483647;
      }
      expect(h, blocks[b], reason: 'тысяча чеков № $b');
    }
  });

  test('кассовый чек: строки = счёт = оплаты; два юрлица; бонусы', () {
    final r = _rng(777);
    final bad = <String>[];
    for (var n = 0; n < _count; n++) {
      final (s, exclude) = _check(r, kop: true);
      PromoPolicy.excludeTobacco = exclude;
      // Как экран оплаты (payment_screen.dart): цена строки уже со скидкой.
      final k = 1 - s.discountPercent / 100;
      var items = [
        for (final l in s.orderItems)
          FiscalReceiptItem(
              name: l.name,
              price: PromoPolicy.restricted(l) ? l.price : double.parse((l.price * k).toStringAsFixed(2)),
              quantity: l.qty.toDouble(),
              entity: r(3) == 0 ? '2' : ''),
      ];
      var free = [for (final l in s.orderItems) !PromoPolicy.restricted(l)];
      final bill = s.totalWithDiscount;
      final fit = alignToTotal(items, free, bill);
      items = fit.items;
      free = fit.eligible;
      final lines = _kop(FiscalReceipt(receiptId: 'x', items: items, payments: const []).total);
      if (lines != _kop(bill)) bad.add('$n строки $lines, счёт ${_kop(bill)}, скидка ${s.discountPercent}');
      final bonus = r(3) == 0 ? r(_kop(bill) + 1) / 100 : 0.0;
      final spread = spreadDiscount(items, free, bonus);
      final due = toKop(bill - bonus);
      final deposit = r(4) == 0 ? toKop(due * r(100) / 100) : 0.0;
      final debt = r(5) == 0 ? toKop((due - deposit) * r(100) / 100) : 0.0;
      final cash = toKop((due - deposit - debt) * r(101) / 100);
      final receipt = FiscalReceipt(receiptId: 'x', items: spread.items, payments: balancePayments([
        FiscalPayment('cash', cash),
        FiscalPayment('card', toKop(due - deposit - debt - cash)),
        FiscalPayment('prepayment', deposit),
        FiscalPayment('credit', debt),
        if (spread.rest > 0) FiscalPayment('prepayment', spread.rest),
      ], FiscalReceipt(receiptId: 'x', items: spread.items, payments: const []).total));
      var all = 0;
      for (final p in splitReceiptByEntity(receipt)) {
        final sum = _kop(p.total), paid = p.payments.fold<int>(0, (a, x) => a + _kop(x.amount));
        all += sum;
        if (sum != paid) bad.add('$n юрлицо «${p.entity}»: строки $sum, оплаты $paid, счёт ${_kop(bill)}, бонусы $bonus');
        for (final i in p.items) {
          if (i.price < 0 || _kop(i.price) / 100 != i.price) bad.add('$n цена ${i.price}');
        }
      }
      final want = _kop(bill) - _kop(bonus) + _kop(spread.rest);
      if (all != want && lines == _kop(bill)) bad.add('$n два чека $all, нужно $want');
      if (bad.length > 8) break;
    }
    expect(bad, isEmpty);
  });
}
