import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/hall_lock.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

// «Замок» карты зала (просьба владельца 23.12.2026).
void main() {
  if (!kSaasMode) return;
  final hall = [
    for (var i = 0; i < 20; i++) TableModel(id: 't$i', name: 'Стол ${i + 1}', x: (i % 5) * 0.5, y: (i ~/ 5) * 0.8),
  ];
  const lock = ValueKey('hall-lock');
  final opened = <String>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await HallLock.load();
    opened.clear();
  });

  Future<void> pump(WidgetTester t, {Size size = const Size(1366, 620), List<TableModel>? tables, String zone = 'a', Key? key}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HallPlanView(
          key: key,
          tables: tables ?? hall,
          fitToTables: true,
          showHint: false,
          frameKey: 'zone:$zone',
          lockId: 'v/$zone',
          tileBuilder: (x) => GestureDetector(
              onTap: () => opened.add(x.id), child: Container(key: ValueKey('tile-${x.id}'), width: 104, height: 104, color: Colors.teal)),
        ),
      ),
    ));
    await t.pumpAndSettle();
  }

  Rect tile(WidgetTester t, [String id = 't7']) => t.getRect(find.byKey(ValueKey('tile-$id')));
  void same(Rect a, Rect b, String why) => expect((a.topLeft - b.topLeft).distance + (a.width - b.width).abs(), lessThan(1), reason: '$why: $a → $b');

  Future<void> shake(WidgetTester t) async {
    await t.dragFrom(const Offset(600, 300), const Offset(-250, 140));
    await t.pumpAndSettle();
    final a = await t.startGesture(const Offset(500, 300)), b = await t.startGesture(const Offset(600, 300), pointer: 9);
    await a.moveBy(const Offset(-120, 0));
    await b.moveBy(const Offset(120, 0));
    await a.up();
    await b.up();
    await t.sendEventToBinding(const PointerScrollEvent(position: Offset(600, 300), scrollDelta: Offset(0, -300)));
    await t.pumpAndSettle();
  }

  testWidgets('закрепили — палец, щипок и колесо не двигают; столы открываются; открепили — двигается', (t) async {
    await pump(t);
    await t.tap(find.byKey(const ValueKey('hall-zoom-in')));
    await t.pump();
    final before = tile(t);
    await t.tap(find.byKey(lock));
    await t.pumpAndSettle();
    same(before, tile(t), 'замок сам вид не меняет');
    expect(find.byKey(const ValueKey('hall-zoom-in')), findsNothing);
    await shake(t);
    same(before, tile(t), 'закреплённая схема на месте');
    await t.tapAt(tile(t).center);
    expect(opened, ['t7']);

    await t.tap(find.byKey(lock));
    await t.pumpAndSettle();
    same(before, tile(t), 'открепили — вид тот же');
    await shake(t);
    expect((tile(t).topLeft - before.topLeft).distance, greaterThan(20));
    expect(t.takeException(), isNull);
  });

  testWidgets('вид переживает перезапуск, новые столы и другой размер окна', (t) async {
    await pump(t);
    await t.tap(find.byKey(const ValueKey('hall-zoom-in')));
    await t.pump();
    await t.tap(find.byKey(lock));
    await t.pumpAndSettle();
    final before = tile(t);

    await HallLock.load(); // перезапуск: всё из памяти устройства
    expect(HallLock.locked, isTrue);
    await pump(t, key: const ValueKey('restart'));
    same(before, tile(t), 'после перезапуска');

    await pump(t, key: const ValueKey('restart'), tables: [...hall, TableModel(id: 'new', name: 'Новый', x: 2.3, y: 2.6)]);
    same(before, tile(t), 'добавили стол');

    await pump(t, key: const ValueKey('restart'), size: const Size(683, 310));
    expect(tile(t).center.dx, closeTo(before.center.dx / 2, 1));
    expect(tile(t).width, closeTo(before.width / 2, 1), reason: 'видна та же часть зала');
  });

  testWidgets('другая зона без своего вида — весь зал, тоже не двигается', (t) async {
    await pump(t);
    await t.tap(find.byKey(lock));
    await t.pumpAndSettle();
    for (final size in const [Size(1366, 620), Size(390, 600)]) {
      await pump(t, zone: 'b', size: size);
      for (final x in hall) {
        expect((Offset.zero & size).inflate(1).contains(tile(t, x.id).center), isTrue, reason: '$size ${x.name}');
      }
    }
  });

  test('испорченная память — просто не закреплено', () async {
    SharedPreferences.setMockInitialValues({'zal_hall_lock': '{"locked":true,"views":{"a":[1,2,0,5,5],"b":"x"}}'});
    await HallLock.load();
    expect(HallLock.views, isEmpty);
    SharedPreferences.setMockInitialValues({'zal_hall_lock': 'мусор'});
    await HallLock.load();
    expect(HallLock.locked, isFalse);
  });
}
