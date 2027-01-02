// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
// Симуляция оплат и кассовых чеков: случайные счета × все способы оплаты ×
// все онлайн-кассы × чек до оплаты, правки после него и возврат.
//   BILLS=20000 SEED=7 — больше и другой набор. Нужен SAAS_MODE.
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/marking_code.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/bill_receipt.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/fiscal_failed.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/fiscal_refund.dart';
import 'package:hookah_pos/services/kassa_more.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/keg_service.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/receipt_lines.dart';
import 'package:hookah_pos/utils/fiscal_part.dart';
import 'package:hookah_pos/utils/part_refund.dart';
import 'package:hookah_pos/utils/service_charge.dart';

import 'support/kassa_readers.dart';

const gtin = '04600000000008', beerGtin = '04607000000003';
final _tail = '215${'a' * 12}\u001d93${'b' * 4}';
final water = '01$gtin$_tail';

final menu = <String, MenuItem>{
  for (final (id, name, price, vat, subj) in const [
    ('tea', 'Чай', 333.33, '', ''), ('pasta', 'Паста', 690.0, 'vat10', ''), ('water', 'Вода 0,5', 149.99, 'vat22', ''), //
    ('beer', 'Пиво светлое', 320.0, '', 'excise'), ('draft', 'Пиво разливное 0,4', 290.0, '', 'excise'), ('steak', 'Рибай', 7900.0, '', ''), //
    ('hookah', 'Кальян', 1500.0, '', 'service'), ('lemon', 'Лимонад', 0.01, '', ''),
  ])
    id: MenuItem(id: id, categoryId: 'c', name: name, price: price, vat: vat, fiscalSubject: subj),
};
final keg = Keg(id: 'k', code: '01$beerGtin$_tail', name: 'Светлое', volumeL: 30, portions: const {'draft': 0.4}, connectedAt: DateTime(2026));

SessionModel bill(String id, List<OrderItem> lines, {double discount = 0}) => SessionModel(
      id: id, tableId: 't', tableName: 'Стол 1', employeeName: 'Анна', startTime: DateTime(2027), plannedEnd: DateTime(2027), //
      orderItems: lines, discountPercent: discount,
    );

SessionModel randomBill(Random r, int n) {
  final lines = <OrderItem>[];
  for (var k = 1 + r.nextInt(7); k > 0; k--) {
    final m = menu.values.elementAt(r.nextInt(menu.length));
    if (m.id == 'steak') {
      final kg = (100 + r.nextInt(900)) / 1000;
      lines.add(OrderItem(
          menuItemId: m.id, name: m.name, price: kop(m.price * kg) / 100, qty: 1, kind: 'kitchen', //
          mods: ['${kg.toStringAsFixed(3).replaceAll('.', ',')} кг']));
    } else {
      lines.add(OrderItem(
          menuItemId: m.id, name: m.name, price: m.price, qty: 1 + r.nextInt(5), noPromo: m.id == 'hookah', //
          kind: m.id == 'hookah' ? 'hookah' : m.id == 'pasta' ? 'kitchen' : 'bar'));
    }
  }
  if (r.nextInt(3) == 0) {
    lines.add(OrderItem(menuItemId: ServiceCharge.lineId, name: 'Обслуживание 10 %', price: (1 + r.nextInt(900)).toDouble(), qty: 1, noPromo: true));
  }
  return bill('s$n', lines, discount: const [0.0, 0.0, 5.0, 7.5, 10.0, 33.3][r.nextInt(6)]);
}

/// Разложить счёт на случайные способы оплаты — до копейки.
CheckMoney randomMoney(Random r, SessionModel s) {
  var left = kop(s.totalWithDiscount);
  int take(double chance) {
    if (left <= 0 || r.nextDouble() > chance) return 0;
    final v = r.nextInt(left + 1);
    left -= v;
    return v;
  }

  final promo = kop(s.promoBase * (1 - s.discountPercent / 100));
  final bonus = min(take(.3), (promo * .5).floor()), comp = min(take(.15), (promo * .3).floor());
  left = kop(s.totalWithDiscount) - bonus - comp;
  final advance = take(.2), deposit = take(.2), debt = take(.15), cash = take(.5);
  double d(int v) => v / 100;
  return CheckMoney(
      bonus: d(bonus), comp: d(comp), advance: d(advance), deposit: d(deposit), debt: d(debt), cash: d(cash), card: d(left));
}

List<FiscalReceipt> build(SessionModel s, CheckMoney m, {bool two = false}) {
  final r = buildCheck(s,
      menuOf: (id) => menu[id],
      money: m,
      kegs: [keg],
      gtins: const {'water': gtin, 'beer': beerGtin},
      codes: [AttachedMarkingCode(code: MarkingCode.tryParse(water)!, menuItemId: 'water', itemName: 'Вода')]);
  return two ? splitReceiptByEntity(r) : [r];
}

/// Сколько денег каждого вида прошло через кассу: продажи минус возвраты.
Map<String, int> net(Iterable<FiscalReceipt> all) {
  final out = <String, int>{};
  void add(String k, int v) => out[k] = (out[k] ?? 0) + v;
  for (final r in all) {
    final sign = r.refund ? -1 : 1;
    for (final p in r.payments) {
      add(p.type, sign * kop(p.amount));
      // «Оплата кредита» закрывает ранее переданное в кредит.
      if (r.creditPayment) add('credit', -sign * kop(p.amount));
    }
  }
  return out..removeWhere((_, v) => v == 0);
}

void main() {
  if (!kSaasMode) return;
  final bills = int.parse(Platform.environment['BILLS'] ?? '1500');
  final seed = int.parse(Platform.environment['SEED'] ?? '1');
  tearDown(() {
    applySecondEntity(null);
    czHoreca = true;
  });

  void checkOn(FiscalReceipt r, String why) {
    for (final k in kassas.entries) {
      // Облако Дримкаса такие чеки не принимает — касса скажет сама.
      if (k.key == 'Дримкас' && (r.advance || r.fullPrepayment || r.creditPayment)) continue;
      final seen = k.value(r);
      final tell = '$why · ${k.key} · ${r.toJson()}';
      expect(seen.items, seen.total, reason: 'строки ≠ итог: $tell');
      expect(seen.paid, seen.total, reason: 'оплаты ≠ итог: $tell');
      expect(seen.refund, r.refund, reason: tell);
      expect(seen.method, fiscalMethodCode(r), reason: 'способ расчёта: $tell');
      expect(seen.lines.every((l) => l.sum >= 0 && l.qty > 0), isTrue, reason: tell);
      if (seen.lines.first.object == 0) continue;
      for (final (n, l) in seen.lines.indexed) {
        final it = r.items[n];
        if (it.hasCode) {
          expect(l.code, isNotEmpty, reason: 'нет кода: $tell');
          expect(const {31, 33}.contains(l.object), isTrue, reason: 'предмет расчёта ${l.object}: $tell');
          if (it.horeca) expect(l.industry, 'mode=horeca', reason: tell);
        } else {
          expect(l.code, isEmpty, reason: tell);
          expect(l.object < 30, isTrue, reason: tell);
        }
        expect(l.unit, it.byLiter ? 41 : it.byKg ? 11 : 0, reason: tell);
      }
    }
  }

  for (final two in [false, true]) {
    test('$bills случайных счетов${two ? ', два юрлица' : ''}: чек до оплаты, правки, оплата, возврат — на всех кассах', () {
      final r = Random(seed + (two ? 1000 : 0));
      if (two) applySecondEntity({'enabled': true, 'name': 'ИП', 'kinds': ['hookah', 'bar']});
      var changed = 0, credit = 0, same = 0, done = 0;
      for (var n = 0; n < bills; n++) {
        czHoreca = r.nextInt(4) != 0;
        var s = randomBill(r, n);
        if (kop(s.totalWithDiscount) < 2) continue;
        final planned = r.nextInt(3) == 0 ? const CheckMoney(credit: true) : randomMoney(r, s);
        final before = [for (final p in build(s, planned, two: two)) p.copyWith(receiptId: '${p.receiptId}-b1')];
        for (final p in before) {
          checkOn(p, 'до оплаты $n');
        }
        // В базе чек лежит как данные — сравниваем то, что прочитали обратно.
        final issued = BillReceipt.of({'parts': [for (final p in before) p.toJson()], 'at': 1})!;
        final asPlanned = !planned.credit && r.nextInt(3) == 0;
        if (!asPlanned && r.nextInt(3) == 0) s = randomBill(r, n); // гость поменял заказ
        if (kop(s.totalWithDiscount) < 2) continue;
        final fin = build(s, asPlanned ? planned : randomMoney(r, s), two: two);
        final after = BillReceipt.settle(issued, fin);
        for (final p in after) {
          checkOn(p, 'после оплаты $n');
        }
        done++;
        if (after.isEmpty) same++;
        if (after.any((p) => p.refund)) changed++;
        if (after.any((p) => p.creditPayment)) credit++;
        if (asPlanned) expect(after, isEmpty, reason: 'заплатил, как сказал, — лишний чек');
        // Главное: сколько бы чеков ни было, в кассе ровно то, чем гость заплатил.
        expect(net([...before, ...after]), net(fin), reason: 'счёт $n: ${[for (final p in [...before, ...after]) p.toJson()]}');
        // Номера не повторяются — иначе касса приняла бы чек за повтор.
        final ids = [for (final p in [...before, ...after]) p.receiptId];
        expect(ids.toSet().length, ids.length, reason: '$ids');
        final back = [for (final p in fin) p.asRefund()];
        for (final p in back) {
          checkOn(p, 'возврат $n');
        }
        expect(net([...before, ...after, ...back]), isEmpty);
      }
      printOnFailure('счетов $done: без второго чека $same, с исправлением $changed, «оплата кредита» $credit');
      expect([same, changed, credit].every((v) => v > done ~/ 20), isTrue, reason: 'набор однобокий: $same/$changed/$credit из $done');
    });
  }

  group('Чек до оплаты', () {
    final s = bill('x', [OrderItem(menuItemId: 'pasta', name: 'Паста', price: 690, qty: 2, kind: 'kitchen')]);
    BillReceipt issued(CheckMoney m) => BillReceipt([build(s, m).single.copyWith(receiptId: 'x-b1')], DateTime(2027));

    test('гость заплатил, как сказал, — второго чека нет', () {
      expect(BillReceipt.settle(issued(const CheckMoney(card: 1380)), build(s, const CheckMoney(card: 1380))), isEmpty);
    });
    test('сказал «картой», заплатил наличными — возврат и новый чек', () {
      final a = BillReceipt.settle(issued(const CheckMoney(card: 1380)), build(s, const CheckMoney(cash: 1380)));
      expect([for (final r in a) '${r.receiptId}|${r.refund}|${r.payments.single.type}'], ['x-b1-refund|true|card', 'x|false|cash']);
    });
    test('не решил, чем платит: «передача в кредит», потом «оплата кредита»', () {
      final b = issued(const CheckMoney(credit: true));
      expect(fiscalMethodCode(b.parts.single), 6);
      final a = BillReceipt.settle(b, build(s, const CheckMoney(cash: 380, card: 1000))).single;
      expect(fiscalMethodCode(a), 7);
      expect({for (final p in a.payments) p.type: p.amount}, {'cash': 380, 'card': 1000});
      expect(a.items.single.sum, 1380);
    });
    test('номер счёта из номера чека — для реквизитов и очереди', () {
      for (final id in ['x', 'x-b1', 'x-b12', 'x-b1-p', 'x-p']) {
        expect(FiscalFailed.sessionOf(FiscalReceipt(receiptId: id, items: const [], payments: const [])), 'x', reason: id);
      }
      expect(FiscalFailed.sessionOf(const FiscalReceipt(receiptId: 'x-b1-2', items: [], payments: [], entity: '2')), 'x');
    });
  });

  group('Честный знак', () {
    final two = bill('m', [OrderItem(menuItemId: 'water', name: 'Вода', price: 150, qty: 2, kind: 'bar')]);

    test('общепит: бутылки одной строкой, код товара и «mode=horeca»', () {
      final r = build(two, const CheckMoney(card: 300)).single;
      expect(r.items.single.quantity, 2);
      final i = ((atol5.buildReceiptBody(r)['receipt'] as Map)['items'] as List).single as Map;
      expect(i['mark_code'], {'itf14': gtin});
      expect(i['payment_object'], 33);
      expect(i['sectoral_item_props'], [{'federal_id': '030', 'date': '26.03.2022', 'number': '477', 'value': 'mode=horeca'}]);
      final l = (local.buildTask(r)['items'] as List).single as Map;
      expect((l['industryInfo'] as List).single, {'fois': '030', 'date': '2022.03.26', 'number': '477', 'industryAttribute': 'mode=horeca'});
    });

    test('магазин: отсканированная — своим кодом, вторая — кодом товара', () {
      czHoreca = false;
      final r = build(two, const CheckMoney(card: 300)).single;
      expect([for (final i in r.items) '${i.quantity}|${i.horeca}'], ['1.0|false', '1.0|true']);
      expect(r.items.first.markingCode, contains('5aaaaaaaaaaaa'));
    });

    test('кега: литры и код товара; подакцизный — 31', () {
      final r = build(bill('k', [OrderItem(menuItemId: 'draft', name: 'Пиво', price: 290, qty: 3, kind: 'bar')]), const CheckMoney(cash: 870)).single;
      final p = (orange.buildDocument(r)['content'] as Map)['positions'] as List;
      for (final x in p.cast<Map>()) {
        expect([x['itemCode'], x['quantityMeasurementUnit'], x['paymentSubjectType'], x['plannedStatus']], [beerGtin, 41, 31, 2]);
      }
      expect(r.items.fold<double>(0, (a, i) => a + i.quantity), closeTo(1.2, 0.0001));
      expect(r.total, 870);
    });

    test('касса не приняла код товара — тот же чек уходит без него, а не теряется', () async {
      final sent = <FiscalReceipt>[];
      final res = await FiscalQueue.sendSafe(_Picky(sent), build(two, const CheckMoney(card: 300)).single);
      expect(res.success, isTrue);
      expect([for (final s in sent) '${s.receiptId}|${s.hasHoreca}'], ['m|true', 'm-p|false']);
      expect(sent.last.total, 300);
      expect(FiscalQueue.noCodes.value, 'код не распознан');
    });
  });

  test('возврат чека с авансом брони: деньгами, а депозит — обратно на депозит', () {
    final r = advanceAsMoney(const [FiscalPayment('card', 500), FiscalPayment('prepayment', 3000)], 2000, 700);
    expect({for (final p in r.payments) p.type: p.amount}, {'card': 1800, 'cash': 700, 'prepayment': 1000});
    expect([r.advance, r.cash], [0, 0]);
  });

  // Гость вернул часть блюд: чек продажи делится на «осталось» и «вернули».
  test('возврат части блюд: $bills счетов, чек возврата сходится на каждой кассе', () {
    final r = Random(seed + 77);
    var done = 0, manual = 0;
    for (var n = 0; n < bills; n++) {
      final two = r.nextInt(3) == 0;
      applySecondEntity(two ? {'kassa2': {'enabled': true, 'name': 'ИП', 'kinds': ['hookah', 'bar'], 'kassaType': 'atol_local', 'kassaUrl': 'http://x'}} : null);
      czHoreca = r.nextBool();
      var s = randomBill(r, n);
      final m = randomMoney(r, s);
      s = bill(s.id, s.orderItems, discount: s.discountPercent).paidWith(m);
      var saved = build(s, m, two: true);
      final was = <String, int>{};
      for (final p in saved) {
        for (final x in p.payments) {
          was[x.type] = (was[x.type] ?? 0) + kop(x.amount);
        }
      }
      final backs = <FiscalReceipt>[];
      for (var round = 0; round < 3; round++) {
        final take = {for (var i = 0; i < s.orderItems.length; i++) if (PartRefund.canPick(s.orderItems[i]) && r.nextInt(3) == 0) i: 1 + r.nextInt(s.orderItems[i].qty)};
        if (take.isEmpty) continue;
        final p = PartRefund.plan(s, take, cashFirst: r.nextBool());
        if (p == null) break;
        final why = 'SEED=$seed счёт $n круг $round';
        final part = FiscalPart.of(saved, s.orderItems, p, backId: '${s.id}-r$round', all: PartMoney.of(s));
        if (part == null) {
          manual++;
          break;
        }
        done++;
        final back = [for (final b in part.back) b.asRefund()];
        for (final b in back) {
          checkOn(b, why);
          expect(saved.map((x) => x.receiptId), contains(b.saleId), reason: why);
        }
        for (final k in part.keep) {
          checkOn(k, why);
        }
        final got = back.fold<int>(0, (a, b) => a + kop(b.total) - b.payments.where((x) => x.type == 'other').fold<int>(0, (c, x) => c + kop(x.amount)));
        final pieces = back.any((b) => b.items.any((i) => !i.measured && i.price > .05));
        expect((got - kop(p.money)).abs(), lessThanOrEqualTo(pieces ? back.length * 3 : 9), reason: '$why: вернули $got, а гостю ${p.money}');
        int sum(List<FiscalReceipt> l) => l.fold(0, (a, x) => a + kop(x.total));
        // Копейку может забрать только строка в штуках; остались один вес и литры — она расходится.
        final free = [for (final x in part.keep) for (final i in x.items) if (!i.measured && i.price > .05) i];
        final off = sum(part.keep) + sum(part.back) - sum(saved);
        expect(off.abs(), lessThanOrEqualTo(free.isEmpty ? 9 : 0), reason: why);
        saved = part.keep;
        backs.addAll(part.back);
        s = bill(s.id, p.keep, discount: s.discountPercent).paidAs(p.keepMoney);
      }
      // Деньги по видам: остаток + возвраты = что пробили при продаже.
      final now = <String, int>{};
      for (final x in [...saved, ...backs]) {
        for (final y in x.payments) {
          now[y.type] = (now[y.type] ?? 0) + kop(y.amount);
        }
      }
      for (final t in {...was.keys, ...now.keys}) {
        expect((was[t] ?? 0) - (now[t] ?? 0), inInclusiveRange(-8, 8), reason: 'SEED=$seed счёт $n: $t');
      }
      // Марка — ровно в одном чеке.
      final marks = [for (final x in [...saved, ...backs]) for (final i in x.items) if (i.hasMark && !i.measured) i.markingCode];
      expect(marks.toSet().length, marks.length, reason: 'SEED=$seed счёт $n');
    }
    // ignore: avoid_print
    print('возвратов $done, вручную $manual');
    expect(manual, lessThan(done ~/ 200 + 1));
  });

}

class _Picky implements KassaService {
  final List<FiscalReceipt> sent;
  _Picky(this.sent);
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt r) async {
    sent.add(r);
    return r.hasHoreca ? const FiscalReceiptResult.failure('код не распознан') : const FiscalReceiptResult.success();
  }
}

extension on SessionModel {
  SessionModel _paid(Map<String, double> v) => SessionModel(
      id: id, tableId: 't', tableName: 'Стол 1', employeeName: 'Анна', startTime: DateTime(2027), plannedEnd: DateTime(2027), status: 'closed',
      orderItems: orderItems, discountPercent: discountPercent, paymentCash: v['cash']!, paymentTerminal: v['card']! + v['advance']!,
      paymentComp: v['comp']!, paymentDeposit: v['deposit']!, paymentDebt: v['debt']!, guestPaidTotal: v['advance']!, advancePaid: v['advance']!);
  SessionModel paidWith(CheckMoney m) => _paid({
        'cash': m.cash, 'card': m.card, 'advance': m.advance, 'comp': (kop(m.comp) + kop(m.bonus)) / 100, 'deposit': m.deposit, 'debt': m.debt});
  SessionModel paidAs(PartMoney m) => _paid({
        'cash': m.cash, 'card': (kop(m.terminal) - kop(m.advance)) / 100, 'advance': m.advance, 'comp': m.comp, 'deposit': m.deposit, 'debt': m.debt});
}
