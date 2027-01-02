import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/part_refund.dart';
import 'package:hookah_pos/utils/promo_policy.dart';
import 'package:hookah_pos/utils/service_charge.dart';

int k(num v) => (v * 100).round();

SessionModel check(List<OrderItem> items,
        {double pct = 0, double cash = 0, double card = 0, double terminal = 0, double comp = 0, double deposit = 0, double debt = 0,
        double aggregator = 0, double online = 0, double advance = 0, bool refunded = false}) =>
    SessionModel(
      id: 's', tableId: 't', tableName: 'Стол 1', employeeName: 'Аня', startTime: DateTime(2027), plannedEnd: DateTime(2027),
      status: 'closed', orderItems: items, discountPercent: pct, paymentCash: cash, paymentCard: card, paymentTerminal: terminal,
      paymentComp: comp, paymentDeposit: deposit, paymentDebt: debt, paymentAggregator: aggregator, guestPaidTotal: online,
      advancePaid: advance, refunded: refunded);

OrderItem dish(String id, double price, int qty, {bool noPromo = false}) =>
    OrderItem(menuItemId: id, name: id, price: price, qty: qty, noPromo: noPromo, by: {'e1': qty});

void main() {
  test('простой случай: вернули одно блюдо из трёх', () {
    final s = check([dish('суп', 350, 1), dish('чай', 200, 2)], cash: 750);
    final p = PartRefund.plan(s, {1: 1})!;
    expect(p.money, 200);
    expect(p.backMoney.cash, 200);
    expect(p.keepMoney.cash, 550);
    expect(p.back.single.qty, 1);
    expect(p.keep.fold<int>(0, (a, i) => a + i.qty), 2);
  });

  test('скидка 10 %: возвращают столько, сколько гость заплатил', () {
    final s = check([dish('стейк', 1290, 1), dish('вино', 590, 3)], pct: 10, terminal: 2754);
    final p = PartRefund.plan(s, {1: 2})!;
    expect(p.money, 1062);
    expect(p.back.single.price, 531);
    expect(p.keepMoney.terminal, 1692);
  });

  test('весь чек — обычный возврат', () {
    final s = check([dish('суп', 350, 1), dish('чай', 200, 1)], cash: 550);
    expect(PartRefund.plan(s, {0: 1, 1: 1}), isNull);
    expect(() => PartRefund.plan(s, {}), throwsStateError);
  });

  test('обслуживание возвращается вместе с блюдами', () {
    if (!kSaasMode) return;
    final s = check([dish('суп', 500, 1), dish('рыба', 1500, 1), OrderItem(menuItemId: ServiceCharge.lineId, name: 'Обслуживание 10 %', price: 200, qty: 1, noPromo: true)], card: 2200);
    final p = PartRefund.plan(s, {1: 1})!;
    expect(p.money, 1650);
    expect(p.keep.last.price, 50);
  });

  test('бонусы возвращаются бонусами, а не деньгами', () {
    final s = check([dish('суп', 400, 1), dish('рыба', 600, 1)], cash: 700, comp: 300);
    final p = PartRefund.plan(s, {1: 1}, bonusSpent: 300)!;
    expect(p.bonusBack, 180);
    expect(p.money, 420);
    expect(p.cashbackShare, closeTo(0.6, 1e-9));
  });

  test('чем отдают деньги: картой или наличными', () {
    final s = check([dish('суп', 400, 1), dish('рыба', 600, 1)], cash: 500, terminal: 500);
    expect(PartRefund.plan(s, {0: 1})!.backMoney.terminal, 400);
    expect(PartRefund.plan(s, {0: 1}, cashFirst: true)!.backMoney.cash, 400);
    // Одним способом не хватило — остаток другим.
    final b = PartRefund.plan(s, {1: 1})!.backMoney;
    expect((b.terminal, b.cash), (500, 100));
  });

  test('долг списывается первым, депозит — последним', () {
    final s = check([dish('суп', 400, 1), dish('рыба', 600, 1)], debt: 300, cash: 200, deposit: 500);
    final b = PartRefund.plan(s, {1: 1})!.backMoney;
    expect((b.debt, b.cash, b.deposit), (300, 200, 100));
  });

  test('когда нельзя', () {
    expect(PartRefund.possible(check([dish('суп', 400, 1)], cash: 400)), isFalse);
    expect(PartRefund.possible(check([dish('суп', 400, 2)], cash: 800)), isTrue);
    expect(PartRefund.possible(check([dish('суп', 400, 2)], cash: 800, refunded: true)), isFalse);
    expect(PartRefund.problem(check([dish('суп', 400, 2)], cash: 500)), contains('не сходится'));
  });

  final n = int.tryParse(Platform.environment['CHECKS'] ?? '') ?? 20000;
  final seed = int.tryParse(Platform.environment['SEED'] ?? '') ?? 7;
  test('случайные чеки: $n, деньги сходятся до копейки', () {
    final r = Random(seed);
    for (var c = 0; c < n; c++) {
      final items = <OrderItem>[
        for (var i = 0, m = 1 + r.nextInt(6); i < m; i++)
          dish('i$i', r.nextBool() ? (r.nextInt(300) * 10).toDouble() : r.nextInt(200000) / 100, 1 + r.nextInt(5), noPromo: r.nextInt(5) == 0),
      ];
      if (r.nextInt(3) == 0) {
        items.add(OrderItem(menuItemId: ServiceCharge.lineId, name: 'Обслуживание', price: 1.0 + r.nextInt(500), qty: 1, noPromo: true));
      }
      final pct = [0.0, 0.0, 5.0, 10.0, 15.0, 33.0, 7.5, 100.0][r.nextInt(8)];
      final bill = check(items, pct: pct).totalWithDiscount;
      final free = k(bill) - items.where(PromoPolicy.restricted).fold<int>(0, (a, i) => a + k(i.total));
      var left = k(bill);
      final comp = r.nextInt(3) == 0 ? (r.nextInt(8) == 0 ? left : r.nextInt(max(1, free) + 1)) ~/ 100 * 100 : 0;
      left -= comp;
      int cut() {
        final v = r.nextInt(3) == 0 ? left : r.nextInt(left + 1);
        left -= v;
        return v;
      }

      final parts = List.generate(6, (_) => 0);
      while (left > 0) {
        parts[r.nextInt(6)] += cut();
      }
      final online = r.nextBool() ? r.nextInt(parts[2] + 1) : 0;
      final advance = r.nextBool() ? r.nextInt(online + 1) : 0;
      final bonus = comp == 0 ? 0.0 : (r.nextInt(comp ~/ 100 + 1)).toDouble();
      var s = check(items, pct: pct, comp: comp / 100, cash: parts[0] / 100, card: parts[1] / 100, terminal: parts[2] / 100,
          deposit: parts[3] / 100, debt: parts[4] / 100, aggregator: parts[5] / 100, online: online / 100, advance: advance / 100);
      var bonusLeft = bonus;
      // Возвращают несколько раз подряд, пока что-то остаётся.
      for (var round = 0; round < 3; round++) {
        final take = {for (var i = 0; i < s.orderItems.length; i++) if (r.nextInt(3) == 0) i: 1 + r.nextInt(s.orderItems[i].qty)};
        take.removeWhere((i, _) => !PartRefund.canPick(s.orderItems[i]));
        if (take.isEmpty) continue;
        final p = PartRefund.plan(s, take, cashFirst: r.nextBool(), bonusSpent: bonusLeft);
        if (p == null) break;
        final why = 'SEED=$seed чек $c, круг $round';
        final a = check(p.keep, pct: pct, cash: p.keepMoney.cash, card: p.keepMoney.card, terminal: p.keepMoney.terminal, comp: p.keepMoney.comp,
            deposit: p.keepMoney.deposit, debt: p.keepMoney.debt, aggregator: p.keepMoney.aggregator, online: p.keepMoney.online, advance: p.keepMoney.advance);
        final b = check(p.back, cash: p.backMoney.cash, card: p.backMoney.card, terminal: p.backMoney.terminal, comp: p.backMoney.comp,
            deposit: p.backMoney.deposit, debt: p.backMoney.debt, aggregator: p.backMoney.aggregator, online: p.backMoney.online, advance: p.backMoney.advance);
        expect(k(a.totalWithDiscount) + k(b.totalWithDiscount), k(s.totalWithDiscount), reason: why);
        expect((k(a.paymentTotal) - k(a.totalWithDiscount)).abs(), lessThanOrEqualTo(1), reason: why);
        expect((k(b.paymentTotal) - k(b.totalWithDiscount)).abs(), lessThanOrEqualTo(1), reason: why);
        expect(k(a.paymentTotal) + k(b.paymentTotal), k(s.paymentTotal), reason: why);
        for (final l in [...p.back, ...p.keep]) {
          expect(l.price, greaterThanOrEqualTo(0), reason: why);
          expect(l.qty, greaterThan(0), reason: why);
        }
        expect(p.back.length, p.from.length, reason: why);
        for (final m in [p.keepMoney, p.backMoney]) {
          expect(m.online <= m.terminal + 0.001 && m.advance <= m.online + 0.001, isTrue, reason: why);
        }
        expect(p.bonusBack, inInclusiveRange(0, bonusLeft), reason: why);
        // Штуки и их авторы не теряются.
        final before = qtyByItem(s.orderItems.where(PartRefund.canPick)), after = qtyByItem([...p.keep, ...p.back].where(PartRefund.canPick));
        expect(after, before, reason: why);
        int mine(List<OrderItem> l) => l.fold(0, (x, i) => x + (i.by['e1'] ?? 0));
        expect(mine(p.keep) + mine(p.back), mine(s.orderItems), reason: why);
        bonusLeft -= p.bonusBack;
        s = a;
      }
    }
  });
}
