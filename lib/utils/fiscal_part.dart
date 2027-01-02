import 'dart:math' as math;

import '../models/fiscal_receipt.dart';
import '../models/session_model.dart';
import 'part_refund.dart';
import 'service_charge.dart';

/// Кассовый чек при возврате части блюд: строки пробитого чека делятся на
/// «остались» и «вернули». Возврат прихода пробивают по [back] — теми же
/// ценами, ставкой НДС и кодами, что были при продаже.
class FiscalPart {
  final List<FiscalReceipt> keep, back;
  const FiscalPart(this.keep, this.back);

  /// [saved] — чеки продажи (по одному на юрлицо), [lines] — строки счёта до
  /// возврата, [plan] — что вернули, [codes] — коды упаковок, которые вернули.
  /// null — состав пробитого чека не узнать: возврат пробивают вручную.
  static FiscalPart? of(List<FiscalReceipt> saved, List<OrderItem> lines, PartRefund plan,
      {required String backId, required PartMoney all, Set<String> codes = const {}}) {
    if (saved.isEmpty || saved.any((r) => r.refund || r.creditPayment || r.advance)) return null;

    // Что вернули по каждой строке счёта: штуки, а у обслуживания — деньги.
    final units = <String, int>{}, total = <String, int>{}, name = <String, String>{};
    var servicePart = 0;
    for (var i = 0; i < plan.back.length; i++) {
      final l = lines[plan.from[i]];
      if (ServiceCharge.isLine(l)) {
        servicePart += _k(plan.back[i].total);
        continue;
      }
      units[l.lineId] = (units[l.lineId] ?? 0) + plan.back[i].qty;
      name[l.lineId] = l.displayName;
    }
    for (final l in lines) {
      total[l.lineId] = (total[l.lineId] ?? 0) + l.qty;
    }

    final rest = [for (final r in saved) for (final i in r.items) i];
    final back = <FiscalReceiptItem>[];
    bool mine(FiscalReceiptItem i, String id) =>
        i.src.isNotEmpty ? i.src == id : i.name == name[id] || i.name == (name[id]!.length > 128 ? name[id]!.substring(0, 128) : name[id]);

    for (final e in units.entries) {
      final at = [for (var i = 0; i < rest.length; i++) if (mine(rest[i], e.key)) i];
      if (at.isEmpty) return null;
      // Вес и объём: доля количества.
      if (at.any((i) => rest[i].measured)) {
        final q = at.fold<double>(0, (a, i) => a + rest[i].quantity);
        var want = e.value >= total[e.key]! ? q : _q(q * e.value / total[e.key]!);
        for (final i in at) {
          final n = math.min(want, rest[i].quantity);
          if (n <= 0) continue;
          back.add(_part(rest[i], n));
          rest[i] = _part(rest[i], _q(rest[i].quantity - n));
          want = _q(want - n);
        }
        if (want > 0.0005) return null;
      } else {
        // Сначала упаковки, которые вернули, потом остальные.
        at.sort((a, b) {
          int w(int i) => codes.contains(rest[i].markingCode) ? 0 : rest[i].hasMark ? 2 : 1;
          return w(a) != w(b) ? w(a) - w(b) : a - b;
        });
        var want = e.value;
        for (final i in at) {
          final n = math.min(want, rest[i].quantity.round());
          if (n <= 0) continue;
          back.add(_part(rest[i], n.toDouble()));
          rest[i] = _part(rest[i], rest[i].quantity - n);
          want -= n;
        }
        if (want > 0) return null;
      }
    }
    if (servicePart > 0) {
      final i = rest.indexWhere((x) => x.src == ServiceCharge.lineId || x.src.isEmpty && x.quantity == 1 && x.name.startsWith(ServiceCharge.title));
      if (i < 0 || _k(rest[i].sum) < servicePart) return null;
      final l = rest[i];
      back.add(_priced(l, servicePart));
      rest[i] = _k(l.sum) == servicePart ? _part(l, 0) : _priced(l, _k(l.sum) - servicePart);
    }
    rest.removeWhere((i) => i.quantity <= 0);
    if (rest.isEmpty || back.isEmpty) return null;

    // Сумма чека возврата — ровно деньги, которые отдают гостю.
    final paid = <String, int>{};
    for (final r in saved) {
      for (final p in r.payments) {
        paid[p.type] = (paid[p.type] ?? 0) + _k(p.amount);
      }
    }
    final whole = _sum([for (final r in saved) ...r.items]);
    final money = _k(plan.money);
    final other = math.min(paid['other'] ?? 0, math.max(0, _sum(back) - money));
    var b = back, k = rest;
    // Деньгами за эти блюда не платили (всё бонусами): возвращать через кассу нечего.
    if (money == 0 && other <= 50) return FiscalPart(saved, const []);
    b = _align(b, money + (other > 50 ? other : 0));
    k = _align(k, whole - _sum(b));
    // Разошлось больше чем на рубль — чек пробит не по этому счёту.
    if ((_sum(b) - money - (other > 50 ? other : 0)).abs() > 100) return null;

    final pays = _pays(plan.backMoney, all, paid, _sum(b), whole, other > 50 ? other : 0);
    final left = {for (final e in paid.entries) e.key: e.value - (pays[e.key] ?? 0)};
    if (left.values.any((v) => v < -1)) return null;

    final ids = {for (final r in saved) r.entity: r.receiptId};
    FiscalReceipt sale(String id, List<FiscalReceiptItem> items, Map<String, int> p) => saved.first.copyWith(
          receiptId: id,
          items: items,
          payments: balancePayments([for (final e in p.entries) if (e.value > 0) FiscalPayment(e.key, e.value / 100)], _sum(items) / 100),
        );
    return FiscalPart(
      [for (final r in splitReceiptByEntity(sale(saved.first.receiptId, k, left))) r.copyWith(receiptId: ids[r.entity] ?? r.receiptId)],
      [for (final r in splitReceiptByEntity(sale(backId, b, pays))) r.copyWith(parentId: ids[r.entity] ?? saved.first.receiptId)],
    );
  }

  /// Чем вернуть в чеке. Так же, как делит деньги счёт; если чек продажи
  /// собран иначе (доставка) — в той же доле, что в нём.
  static Map<String, int> _pays(PartMoney m, PartMoney all, Map<String, int> paid, int sum, int whole, int other) {
    Map<String, int> of(PartMoney x) => {
          'cash': _k(x.cash),
          'card': _k(x.card + x.terminal - x.advance + x.aggregator),
          'prepayment': _k(x.advance + x.deposit),
          'credit': _k(x.debt),
        };
    final want = of(all);
    final same = want.entries.every((e) => ((paid[e.key] ?? 0) - e.value).abs() <= 100);
    if (same) return {...of(m), if (other > 0) 'other': other};
    final out = {for (final e in paid.entries) e.key: whole == 0 ? 0 : (e.value * sum / whole).floor()};
    var left = sum - out.values.fold<int>(0, (a, b) => a + b);
    for (final key in out.keys.toList()..sort((a, b) => paid[b]!.compareTo(paid[a]!))) {
      final n = math.min(left, paid[key]! - out[key]!);
      out[key] = out[key]! + n;
      left -= n;
    }
    return out;
  }

  static List<FiscalReceiptItem> _align(List<FiscalReceiptItem> items, int want) {
    final fit = alignToTotal(items, [for (final i in items) !i.hasMark], want / 100).items;
    return _sum(fit) == want ? fit : alignToTotal(items, List.filled(items.length, true), want / 100).items;
  }

  static FiscalReceiptItem _part(FiscalReceiptItem i, double qty) => i.withQuantity(qty);
  static FiscalReceiptItem _priced(FiscalReceiptItem i, int sum) => i.withQuantity(1, price: sum / 100);
  static int _sum(List<FiscalReceiptItem> l) => l.fold(0, (a, i) => a + _k(i.sum));
  static double _q(double v) => double.parse(v.toStringAsFixed(3));
}

int _k(num v) => (v * 100).round();
