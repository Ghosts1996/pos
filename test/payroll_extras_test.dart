import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/payroll_adjustment.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/payroll_item_bonus.dart';
import 'package:hookah_pos/services/payroll_sales.dart';

SessionModel _check(List<OrderItem> items, {bool refunded = false, double discount = 0, double? cash, DateTime? closedAt, DateTime? refundedAt}) => SessionModel(
      id: 's',
      tableId: 't',
      tableName: 'Стол 1',
      employeeName: 'Алина',
      startTime: DateTime(2026, 10, 9),
      plannedEnd: DateTime(2026, 10, 9),
      orderItems: items,
      status: 'closed',
      closedAt: closedAt ?? DateTime(2026, 10, 9, 23),
      refundedAt: refundedAt,
      refunded: refunded,
      discountPercent: discount,
      paymentCash: cash ?? items.fold<double>(0, (a, i) => a + i.total) * (1 - discount / 100),
    );

void main() {
  test('бонус за позицию — автору штук, возвраты не считаются', () {
    final menu = {
      'cake': MenuItem(id: 'cake', categoryId: 'c', name: 'Чизкейк', price: 400, staffBonus: 50),
      'tea': MenuItem(id: 'tea', categoryId: 'c', name: 'Чай', price: 300),
    };
    final sessions = [
      _check([
        OrderItem(menuItemId: 'cake', name: 'Чизкейк', price: 400, qty: 3, by: const {'alina': 2, 'oleg': 1}),
        OrderItem(menuItemId: 'tea', name: 'Чай', price: 300, qty: 1, by: const {'alina': 1}),
      ]),
      _check([OrderItem(menuItemId: 'cake', name: 'Чизкейк', price: 400, qty: 5, by: const {'alina': 5})], refunded: true),
    ];
    final b = itemBonuses(sessions, menu);
    expect(b['alina']!.amount, 100);
    expect(b['alina']!.qtyByItem, {'Чизкейк': 2});
    expect(b['oleg']!.amount, 50);
  });

  test('бонус в процентах — от суммы, которую гость заплатил деньгами', () {
    final menu = {
      'steak': MenuItem(id: 'steak', categoryId: 'c', name: 'Стейк', price: 1200.5, staffBonusPct: 5),
    };
    OrderItem line(int qty, Map<String, int> by) =>
        OrderItem(menuItemId: 'steak', name: 'Стейк', price: 1200.5, qty: qty, by: by);
    double of(SessionModel s) => itemBonuses([s], menu)['alina']?.amount ?? 0;
    expect(of(_check([line(1, const {'alina': 1})])), 60.03);
    // Скидка 10 % — процент от того, что осталось.
    expect(of(_check([line(2, const {'alina': 2})], discount: 10)), 108.05);
    // Половину закрыли бонусами гостя — процент с живой половины.
    expect(of(_check([line(2, const {'alina': 2})], cash: 1200.5)), 60.03);
    // «За счёт заведения» — денег нет, процента тоже.
    expect(of(_check([line(1, const {'alina': 1})], cash: 0)), 0);
    // Двое добавляли — каждому за своё.
    final b = itemBonuses([_check([line(3, const {'alina': 2, 'oleg': 1})])], menu);
    expect([b['alina']!.amount, b['oleg']!.amount], [120.05, 60.03]);
  });

  test('почасовая позиция: часы, которые добавила касса, — тому, кто начал', () {
    final menu = {
      'ps': MenuItem(id: 'ps', categoryId: 'c', name: 'Приставка', price: 300, hourly: true, staffBonus: 20),
      'vr': MenuItem(id: 'vr', categoryId: 'c', name: 'Шлем', price: 500, hourly: true, staffBonusPct: 10),
      'tea': MenuItem(id: 'tea', categoryId: 'c', name: 'Чай', price: 300, staffBonus: 20),
    };
    OrderItem line(String id, double price, int qty) =>
        OrderItem(menuItemId: id, name: id, price: price, qty: qty, by: const {'alina': 1});
    final b = itemBonuses([_check([line('ps', 300, 3), line('vr', 500, 2), line('tea', 300, 2)])], menu)['alina']!;
    // 3 часа × 20 ₽ + 2 часа × 50 ₽ + один чай (второй — без автора).
    expect(b.amount, 60 + 100 + 20);
    expect(b.qtyByItem, {'Приставка': 3, 'Шлем': 2, 'Чай': 1});
  });

  test('премия и штраф меняют начисленное, аванс и выплата — выданное', () {
    final at = DateTime(2026, 10, 9);
    const id = 'alina';
    final list = [
      PayrollAdjustment(employeeId: id, type: PayrollAdjustment.bonus, amount: 1000, at: at),
      PayrollAdjustment(employeeId: id, type: PayrollAdjustment.penalty, amount: 300, at: at),
      PayrollAdjustment(employeeId: id, type: PayrollAdjustment.advance, amount: 5000, at: at),
    ];
    expect(list.fold<double>(0, (a, x) => a + x.signedAccrual), 700);
    expect(list.fold<double>(0, (a, x) => a + x.paidOut), 5000);
    expect(list.where((a) => a.isAccrual).length, 2);
  });

  test('бонус поменяли — проданное раньше по прежнему; за счёт заведения — без бонуса', () {
    final changed = DateTime(2026, 10, 20);
    final menu = {
      'cake': MenuItem(id: 'cake', categoryId: 'c', name: 'Чизкейк', price: 400, staffBonus: 90, bonusWas: [
        (DateTime(2026, 10, 5), 0, 0),
        (changed, 50, 0),
      ]),
    };
    double of(DateTime at, {double? cash}) =>
        itemBonuses([
          _check([OrderItem(menuItemId: 'cake', name: 'Чизкейк', price: 400, qty: 1, by: const {'a': 1})], closedAt: at, cash: cash),
        ], menu)['a']?.amount ??
        0;
    expect([of(DateTime(2026, 10, 1)), of(DateTime(2026, 10, 9)), of(DateTime(2026, 10, 21))], [0, 50, 90]);
    expect(of(DateTime(2026, 10, 21), cash: 0), 0);
  });

  test('возврат в следующем месяце: в прошлом бонус остаётся, снимается в месяце возврата', () {
    final menu = {'cake': MenuItem(id: 'cake', categoryId: 'c', name: 'Чизкейк', price: 400, staffBonus: 50)};
    final sale = _check([OrderItem(menuItemId: 'cake', name: 'Чизкейк', price: 400, qty: 2, by: const {'a': 2})],
        refunded: true, closedAt: DateTime(2027, 1, 30), refundedAt: DateTime(2027, 2, 3));
    final feb = DateTime(2027, 2, 1), mar = DateTime(2027, 3, 1);
    expect(PayrollSales.isLateReturn(sale, feb), isTrue);
    expect(itemBonuses([sale], menu, periodEnd: feb)['a']!.amount, 100);
    expect(itemBonuses(const [], menu, returns: [sale], periodEnd: mar)['a']!.amount, -100);
    expect(itemBonuses([sale], menu, periodEnd: mar)['a'], isNull, reason: 'продали и вернули в одном периоде');
  });
}
