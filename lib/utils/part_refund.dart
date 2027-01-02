import 'dart:math' as math;

import '../models/session_model.dart';
import 'promo_policy.dart';
import 'service_charge.dart';

/// Возврат отдельных блюд из закрытого чека (SaaS).
///
/// Чек делится на два: в прежнем остаются блюда, которые гость не возвращал, и
/// деньги за них, а возвращённое уходит в новый чек, который тут же
/// возвращён целиком. Так все отчёты — Z, выручка, зарплата, склад, налоги —
/// остаются верными сами: для них это обычная продажа и обычный возврат.
///
/// Всё считается в копейках: сумма двух чеков всегда равна прежней.
class PartRefund {
  /// Остаётся в чеке и возвращается — со скидкой уже в ценах.
  final List<OrderItem> keep, back;

  /// Номера строк чека, из которых собрано [back].
  final List<int> from;

  /// Счёт, который остался, и счёт возврата (со скидкой, до бонусов).
  final double keepBill, backBill;

  /// Деньги каждой части.
  final PartMoney keepMoney, backMoney;

  /// Сколько бонусов гостя вернётся на счёт и какая доля кешбэка спишется.
  final double bonusBack, cashbackShare;

  const PartRefund._({
    required this.keep,
    required this.back,
    required this.from,
    required this.keepBill,
    required this.backBill,
    required this.keepMoney,
    required this.backMoney,
    required this.bonusBack,
    required this.cashbackShare,
  });

  /// Сколько денег получит гость.
  double get money => backMoney.total;

  /// Строки, которые можно вернуть: обслуживание делится само.
  static bool canPick(OrderItem i) => i.qty > 0 && !ServiceCharge.isLine(i);

  /// Есть ли что возвращать частью: хотя бы две штуки в чеке.
  static bool possible(SessionModel s) =>
      problem(s) == null && s.orderItems.where(canPick).fold<int>(0, (a, i) => a + i.qty) > 1;

  /// Почему возврат части невозможен; null — можно.
  static String? problem(SessionModel s) {
    if (s.status != 'closed' || s.isCancelled) return 'Чек не закрыт';
    if (s.refunded) return 'По этому чеку возврат уже оформлен';
    if (s.training) return 'Это учебный чек: денег по нему не было';
    if (s.closedWithoutPayment) return 'Счёт закрыли без оплаты: возвращать нечего';
    if ((_k(s.paymentTotal) - _k(s.totalWithDiscount)).abs() > 1) {
      return 'Оплата этого чека не сходится с суммой блюд. Оформите возврат всего чека';
    }
    return null;
  }

  /// Вернуть [take] (номер строки → сколько штук). [cashFirst] — деньги отдают
  /// наличными, если платили и так и так. [bonusSpent] — бонусы гостя,
  /// списанные в этот чек. null — выбран весь чек: это обычный возврат.
  static PartRefund? plan(SessionModel s, Map<int, int> take, {bool cashFirst = false, double bonusSpent = 0}) {
    final bad = problem(s);
    if (bad != null) throw StateError(bad);
    final lines = s.orderItems;
    final keep = <OrderItem>[], back = <OrderItem>[], from = <int>[];
    int? service;
    for (var i = 0; i < lines.length; i++) {
      final l = lines[i];
      if (l.qty <= 0) continue;
      if (ServiceCharge.isLine(l)) {
        service = i;
        continue;
      }
      final n = (take[i] ?? 0).clamp(0, l.qty);
      if (n == 0) {
        keep.add(l);
        continue;
      }
      final (out, rest) = l.split(n);
      back.add(out);
      from.add(i);
      if (rest != null) keep.add(rest);
    }
    if (back.isEmpty) throw StateError('Выберите, что вернуть');

    // Обслуживание взяли с заказа — за возвращённое его возвращают тоже.
    if (service != null) {
      final l = lines[service], sum = _k(l.total);
      final goodsBack = _k(ServiceCharge.baseOf(back, s.discountPercent));
      final goods = goodsBack + _k(ServiceCharge.baseOf(keep, s.discountPercent));
      var part = goods > 0 ? (sum * goodsBack / goods).round() : 0;
      if (sum % 100 == 0) part = (part / 100).round() * 100;
      part = part.clamp(0, sum);
      if (part < sum) keep.add(l.copyWith(qty: 1, price: (sum - part) / 100));
      if (part > 0) {
        back.add(l.copyWith(qty: 1, price: part / 100));
        from.add(service);
      }
    }

    if (keep.isEmpty) return null;

    final full = _k(s.totalWithDiscount);
    final keepBill = _k(_billOf(keep, s.discountPercent));
    final backBill = full - keepBill;
    final backFixed = _sum(back.where(PromoPolicy.restricted));
    final baked = _bake(back, from, backBill - backFixed);

    // Скидка бонусами и «за счёт заведения» — в той же доле, что и блюда.
    final comp = _k(s.paymentComp);
    final keepFree = keepBill - _sum(keep.where(PromoPolicy.restricted));
    final backFree = backBill - backFixed;
    final free = keepFree + backFree;
    var compBack = 0;
    if (comp > 0) {
      compBack = comp <= free && free > 0 ? (comp * backFree / free).round() : (full > 0 ? (comp * backBill / full).round() : 0);
      compBack = compBack.clamp(math.max(0, comp - keepBill), math.min(comp, backBill));
    }

    // Деньги: сначала то, чем платили живьём, депозит и агрегатор — потом.
    final all = PartMoney.of(s);
    var need = backBill - compBack;
    final got = <String, int>{};
    void pull(String key, int have) {
      final n = math.min(need, math.max(0, have));
      got[key] = n;
      need -= n;
    }

    final advance = math.min(_k(all.advance), _k(all.online));
    final card = [
      ('card', _k(all.card)),
      ('terminal', _k(all.terminal) - _k(all.online)),
      ('online', _k(all.online) - advance),
      ('advance', advance),
    ];
    pull('debt', _k(all.debt));
    if (cashFirst) pull('cash', _k(all.cash));
    for (final (key, have) in card) {
      pull(key, have);
    }
    if (!cashFirst) pull('cash', _k(all.cash));
    pull('aggregator', _k(all.aggregator));
    pull('deposit', _k(all.deposit));
    // Копейка расхождения оплаты и счёта: она остаётся в прежнем чеке.
    if (need > 1) throw StateError('Оплата этого чека не сходится с суммой блюд. Оформите возврат всего чека');
    final online = got['online']! + got['advance']!;
    final backMoney = PartMoney(
      cash: got['cash']! / 100,
      card: got['card']! / 100,
      terminal: (got['terminal']! + online) / 100,
      comp: compBack / 100,
      aggregator: got['aggregator']! / 100,
      deposit: got['deposit']! / 100,
      debt: got['debt']! / 100,
      online: online / 100,
      advance: got['advance']! / 100,
    );

    // Бонусы — целые: доля округляется, остаток остаётся за чеком.
    final bonus = math.max(0.0, bonusSpent);
    var bonusBack = 0.0;
    if (bonus > 0 && comp > 0) {
      final exact = math.min(bonus, comp / 100) * compBack / comp;
      bonusBack = math.min(bonus, bonus == bonus.roundToDouble() ? exact.roundToDouble() : _k(exact) / 100);
    }
    final earnAll = free - math.min(comp, free), earnBack = backFree - math.min(compBack, backFree);
    return PartRefund._(
      keep: keep,
      back: baked.$1,
      from: baked.$2,
      keepBill: keepBill / 100,
      backBill: backBill / 100,
      keepMoney: all.minus(backMoney),
      backMoney: backMoney,
      bonusBack: bonusBack,
      cashbackShare: earnAll > 0 ? (earnBack / earnAll).clamp(0.0, 1.0) : 0,
    );
  }

  static double _billOf(List<OrderItem> l, double pct) {
    final off = (_sum(l.where((i) => !PromoPolicy.restricted(i))) * pct / 100).round();
    return (_sum(l) - off) / 100;
  }

  static int _sum(Iterable<OrderItem> l) => l.fold(0, (a, i) => a + _k(i.total));

  /// Скидка — в ценах возвращаемых строк: в сумме ровно [want] копеек. Не
  /// делится на количество — одна штука отдельной строкой.
  static (List<OrderItem>, List<int>) _bake(List<OrderItem> back, List<int> from, int want) {
    final free = [for (var i = 0; i < back.length; i++) if (!PromoPolicy.restricted(back[i])) i];
    final base = free.fold<int>(0, (a, i) => a + _k(back[i].total));
    final sums = {for (final i in free) i: base == 0 ? 0 : (_k(back[i].total) * want / base).floor()};
    var left = want - sums.values.fold<int>(0, (a, b) => a + b);
    final order = [...free]..sort((a, b) => _k(back[b].total).compareTo(_k(back[a].total)));
    for (final i in order) {
      if (left <= 0) break;
      final room = math.min(left, math.max(0, _k(back[i].total) - sums[i]!));
      sums[i] = sums[i]! + room;
      left -= room;
    }
    final out = <OrderItem>[], src = <int>[];
    for (var i = 0; i < back.length; i++) {
      final l = back[i], sum = sums[i];
      if (sum == null || sum == _k(l.total)) {
        out.add(l);
        src.add(from[i]);
      } else if (sum % l.qty == 0) {
        out.add(l.copyWith(price: sum / l.qty / 100));
        src.add(from[i]);
      } else {
        final unit = sum ~/ l.qty;
        final (one, rest) = l.split(1);
        out.add(rest!.copyWith(price: unit / 100));
        out.add(one.copyWith(price: (sum - unit * (l.qty - 1)) / 100));
        src.addAll([from[i], from[i]]);
      }
    }
    return (out, src);
  }
}

int _k(num v) => (v * 100).round();

/// Чем заплачено за часть чека. [online] входит в [terminal], [advance] — в
/// [online]: так их хранит чек.
class PartMoney {
  final double cash, card, terminal, comp, aggregator, deposit, debt, online, advance;
  const PartMoney({
    this.cash = 0,
    this.card = 0,
    this.terminal = 0,
    this.comp = 0,
    this.aggregator = 0,
    this.deposit = 0,
    this.debt = 0,
    this.online = 0,
    this.advance = 0,
  });

  static PartMoney of(SessionModel s) {
    final online = math.min(s.guestPaidTotal, s.paymentTerminal);
    return PartMoney(
      cash: s.paymentCash,
      card: s.paymentCard,
      terminal: s.paymentTerminal,
      comp: s.paymentComp,
      aggregator: s.paymentAggregator,
      deposit: s.paymentDeposit,
      debt: s.paymentDebt,
      online: online,
      advance: math.min(s.advancePaid, online),
    );
  }

  /// Без скидки бонусами: настоящие деньги, депозит, долг.
  double get total => _k(cash + card + terminal + aggregator + deposit + debt) / 100;

  PartMoney minus(PartMoney o) {
    double d(double a, double b) => math.max(0, _k(a) - _k(b)) / 100;
    return PartMoney(
      cash: d(cash, o.cash),
      card: d(card, o.card),
      terminal: d(terminal, o.terminal),
      comp: d(comp, o.comp),
      aggregator: d(aggregator, o.aggregator),
      deposit: d(deposit, o.deposit),
      debt: d(debt, o.debt),
      online: d(online, o.online),
      advance: d(advance, o.advance),
    );
  }

  /// Поля чека в базе.
  Map<String, dynamic> toMap() => {
        'paymentCash': cash,
        'paymentCard': card,
        'paymentTerminal': terminal,
        'paymentComp': comp,
        'paymentAggregator': aggregator,
        'paymentDeposit': deposit,
        'paymentDebt': debt,
        'guestPaidTotal': online,
        'advancePaid': advance,
      };
}
