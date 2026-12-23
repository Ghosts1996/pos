// «Подано» прямо в счёте стола: отметка, её снятие, цвет строки, прогресс.
//   flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL=http://127.0.0.1:9 test/serve_marks_test.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/serve_marks.dart';
import 'package:hookah_pos/utils/service_charge.dart';
import 'package:hookah_pos/widgets/serve_mark.dart';

OrderItem _line(String id, {int qty = 1, int ready = 0, int served = 0, int accepted = 0, int draft = 0, bool hold = false, DateTime? readyAt, String kind = 'kitchen'}) =>
    OrderItem(
      menuItemId: id, name: 'Блюдо $id', price: 100, qty: qty, ready: ready, served: served, accepted: accepted,
      draft: draft, hold: hold, readyAt: readyAt, kind: kind, since: DateTime(2026, 12, 23, 21));

void main() {
  test('кухня экраном не пользуется: одно нажатие — подано, второе — вернуть как было', () {
    final a = _line('a', qty: 2);
    final b = a.markGiven();
    expect([b.ready, b.served, b.kitchenReady, b.servedAt != null], [2, 2, 0, true]);
    expect(b.seenByKitchen, isFalse, reason: 'отметка официанта — не работа кухни');
    expect(b.pending, 0, reason: 'с экрана кухни ушло');
    expect(b.toServe, 0, reason: 'на раздаче не висит');
    expect(b.unsent, 0, reason: 'бегунок на поданное не печатаем');
    final c = OrderItem.fromMap(b.toMap()).unmarkGiven();
    expect([c.ready, c.served, c.kitchenReady, c.readyAt, c.servedAt], [0, 0, null, null, null]);
    expect(c.toMap(), a.toMap(), reason: 'строка ровно прежняя');
  });

  test('кухня отметила «Готово»: снятие отметки возвращает на раздачу', () {
    final at = DateTime(2026, 12, 23, 21, 5);
    final a = _line('a', qty: 3, ready: 2, accepted: 3, readyAt: at);
    expect(a.toServe, 2);
    final all = a.markGiven();
    expect([all.ready, all.served, all.kitchenReady], [3, 3, 2]);
    final back = all.unmarkGiven();
    expect([back.ready, back.served, back.toServe, back.cooking], [2, 0, 2, 1]);
    // «Выдано» с экрана кухни и «только готовое» — подано 2 из 3.
    final two = a.markServed();
    expect([two.served, two.toGive], [2, 1]);
    expect(ServeMarks.label(two), 'подано 2 из 3');
  });

  test('дозаказали поданное: осталось донести одну; убрали — отметка на месте', () {
    final a = _line('a', qty: 2).markGiven().plus(1);
    expect([a.qty, a.served, a.toGive, a.pending], [3, 2, 1, 1]);
    expect(a.markGiven().served, 3);
    final m = _line('a', qty: 2).markGiven().minus(1);
    expect([m.qty, m.served, m.toGive], [1, 1, 0]);
  });

  test('не отправлено на кухню и «ждёт курса» — отмечать нечего', () {
    expect(_line('a', qty: 2, draft: 2).toGive, 0);
    expect(_line('a', qty: 3, draft: 1).toGive, 2);
    expect(_line('a', hold: true).toGive, 0);
    expect(identical(_line('a', hold: true).markGiven().served, 0), isTrue);
  });

  test('обслуживание и плата за время в «Подано N из M» не входят; цеха кухни — по работе на экране', () {
    final items = [_line('a', qty: 2), _line('b', accepted: 1), _line('d', kind: 'bar'), ServiceCharge.line(50, 10), _line('s', kind: 'service')];
    expect(ServeMarks.progress(items), (served: 0, total: 4));
    expect(ServeMarks.kitchenScreens(items), {'kitchen'});
    expect(ServeMarks.early(items[0], {'kitchen'}), isTrue);
    expect(ServeMarks.early(items[2], {'kitchen'}), isFalse, reason: 'бар экраном не пользуется — не переспрашиваем');
    expect(ServeMarks.progress([for (final i in items) i.markGiven()]).served, 4);
  });

  test('старая касса новых полей не знает: строка остаётся поданной', () {
    final m = _line('a', qty: 2).markGiven().toMap()..remove('kitchenReady')..remove('servedAt');
    final i = OrderItem.fromMap(m);
    expect([i.served, i.toGive], [2, 0]);
    expect(ServeMarks.label(i), 'подано');
    expect(i.unmarkGiven().served, 0);
  });

  group('вид', () {
    setUpAll(() async {
      final l = FontLoader('Onest');
      for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
        l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
      }
      await l.load();
    });

    for (final scale in [1.0, 1.6]) {
      testWidgets('кружок и полоска — пальцем, без переполнений, шрифт ×$scale', (t) async {
        t.view.physicalSize = const Size(320, 640);
        t.view.devicePixelRatio = 1;
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(() {
          t.view.reset();
          t.platformDispatcher.clearTextScaleFactorTestValue();
        });
        var items = [_line('a', qty: 2), _line('b', ready: 1, readyAt: DateTime.now()), _line('c', draft: 1)];
        await t.pumpWidget(MaterialApp(
          theme: AppTheme.current,
          home: Scaffold(
            body: StatefulBuilder(builder: (ctx, set) => Column(children: [
              ServeProgress(items: items, onAll: () => set(() => items = [for (final i in items) i.markGiven()])),
              for (final i in items)
                ServeMark(key: ValueKey(i.menuItemId), item: i, onTap: i.toGive > 0 || i.served > 0
                    ? () => set(() => items = [for (final x in items) x.menuItemId == i.menuItemId ? (x.served > 0 ? x.unmarkGiven() : x.markGiven()) : x])
                    : null),
            ])),
          ),
        ));
        expect(find.text('Подано 0 из 4'), findsOneWidget);
        expect(t.getSize(find.byKey(const ValueKey('a'))).height, greaterThanOrEqualTo(48));
        await t.tap(find.byKey(const ValueKey('a')));
        await t.pumpAndSettle();
        expect(find.text('Подано 2 из 4'), findsOneWidget);
        await t.tap(find.byKey(const ValueKey('c')), warnIfMissed: false);
        await t.pumpAndSettle();
        expect(find.text('Подано 2 из 4'), findsOneWidget, reason: 'не отправленное не отмечаем');
        await t.tap(find.byKey(const ValueKey('a')));
        await t.pumpAndSettle();
        expect(find.text('Подано 0 из 4'), findsOneWidget);
        await t.tap(find.byKey(const Key('serve-all')));
        await t.pumpAndSettle();
        expect(find.text('Подано 3 из 4'), findsOneWidget);
        items = [for (final i in items) i.released().markGiven()];
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('«Уже у гостя?» — отмена, только готовое, всё', (t) async {
      final got = <bool?>[];
      await t.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        home: Builder(builder: (ctx) => Center(child: TextButton(
          onPressed: () async => got.add(await askServeEarly(ctx, [_line('a', qty: 2, accepted: 2)], ready: 1)),
          child: const Text('x')))),
      ));
      for (final b in ['Отмена', 'Только готовое', 'Да, подано']) {
        await t.tap(find.text('x'));
        await t.pumpAndSettle();
        expect(find.textContaining('Блюдо a ×2'), findsOneWidget);
        await t.tap(find.text(b));
        await t.pumpAndSettle();
      }
      expect(got, [null, false, true]);
    });
  });
}
