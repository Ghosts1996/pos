// «На кухню — только по кнопке официанта»: позиции ждут в счёте (draft),
// кухня и бегунки их не видят, пока официант не нажмёт «На кухню».
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/screens/employee/kitchen_screen.dart';
import 'package:hookah_pos/utils/kitchen_slips.dart';

OrderItem line({int qty = 2, int draft = 2, int ready = 0, int sent = 0}) => OrderItem(
    menuItemId: 'm1', name: 'Борщ', price: 300, qty: qty, kind: 'kitchen', since: DateTime(2026, 12, 18, 12),
    draft: draft, ready: ready, sent: sent);

SessionModel check(List<OrderItem> items) => SessionModel(
      id: 's1',
      tableId: 't1',
      tableName: 'Стол 1',
      employeeName: 'Алина',
      startTime: DateTime(2026, 12, 18, 11),
      plannedEnd: DateTime(2026, 12, 18, 13),
      orderItems: items,
      status: 'active',
    );

void main() {
  test('ждущие кнопки штуки кухня не видит и бегунок не печатает', () {
    final i = line();
    expect(i.pending, 0);
    expect(i.fresh, 0);
    expect(i.unsent, 0);
    expect(KitchenScreen.ticketsFor([check([i])], 'kitchen'), isEmpty);
    expect(kitchenSlipsFor(check([i])), isEmpty);
    expect(kitchenDraftCount(check([i])), 2);
    expect(i.markReady().ready, 0, reason: 'готовым нельзя отметить то, что кухня не видела');
  });

  test('после «На кухню» строка в работе, с этой минуты ждёт', () {
    final r = line().released();
    expect(r.draft, 0);
    expect(r.pending, 2);
    expect(r.unsent, 2);
    expect(r.since!.isAfter(DateTime(2026, 12, 18, 12)), isTrue);
    expect(KitchenScreen.ticketsFor([check([r])], 'kitchen').single.lines.single.pending, 2);
  });

  test('часть уже на кухне, часть ждёт кнопки', () {
    final i = line(qty: 3, draft: 1, sent: 2);
    expect(i.pending, 2);
    expect(i.unsent, 0);
    expect(i.markReady().ready, 2);
    expect(i.markReady().draft, 1);
    // Минус убирает сначала неотправленное.
    expect(i.minus(1).draft, 0);
    expect(i.minus(1).pending, 2);
    expect(i.copyWith(qty: 2).draft, 0);
  });

  test('draft сохраняется в базе и делится при разделении счёта', () {
    final i = line(qty: 4, draft: 2, ready: 1);
    final back = OrderItem.fromMap(i.toMap());
    expect(back.draft, 2);
    expect(OrderItem.fromMap(line(draft: 0).toMap()).toMap().containsKey('draft'), isFalse);
    final (out, kept) = i.split(2);
    expect(out.ready + out.draft + kept!.ready + kept.draft, 3);
    expect(out.draft + kept.draft, 2);
    expect(out.ready, 1);
  });
}
