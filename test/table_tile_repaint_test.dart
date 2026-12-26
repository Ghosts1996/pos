import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/utils/hall_layout.dart';
import 'package:hookah_pos/widgets/hall_panel.dart';
import 'package:hookah_pos/widgets/hall_table_art.dart';
import 'package:hookah_pos/widgets/table_shape.dart';
import 'package:hookah_pos/widgets/table_tile.dart';
import 'package:hookah_pos/widgets/timer_display.dart';

void main() {
  // Слабый моноблок на Windows подтормаживал на карте зала: каждая занятая
  // плитка целиком (тень, рамка, подписи) перестраивалась каждую секунду.
  // В SaaS плитка перестраивается только при смене состояния, а секунды
  // таймера — в своём слое фиксированного размера.
  testWidgets('секунды таймера не перестраивают плитку стола', (tester) async {
    final table = TableModel(id: 't1', name: 'Стол 1', x: 0.2, y: 0.2, activeSessionIds: const ['s1']);
    final end = DateTime.now().add(const Duration(minutes: 50, seconds: 40));
    if (kSaasMode) {
      // Секунды идут в своём слое: сам стол не перерисовывается.
      final art = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is HallTablePainter);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: end)))));
      final before = tester.widget<CustomPaint>(art);
      await tester.pump(const Duration(seconds: 3));
      final after = tester.widget<CustomPaint>(art);
      expect(identical(before, after), isTrue, reason: 'плитка не перестраивалась');
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: DateTime.now().subtract(const Duration(seconds: 65)))))));
      final overdue = tester.widget<CustomPaint>(art);
      expect((overdue.painter! as HallTablePainter).look, isNot((after.painter! as HallTablePainter).look));
      expect(find.textContaining('−01:0'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      return;
    }
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: end))),
    ));
    await tester.pump(const Duration(seconds: 3)); // три тика общего секундомера
    final after = tester.widget<TableShapeBox>(find.byType(TableShapeBox));
    expect(find.byType(TimerDisplay), findsOneWidget);

    // Время вышло (новые данные стола) — плитка перестраивается и краснеет.
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: DateTime.now().subtract(const Duration(minutes: 1))))),
    ));
    final overdue = tester.widget<TableShapeBox>(find.byType(TableShapeBox));
    expect(identical(overdue, after), isFalse);
    expect(overdue.borderColor, isNot(after.borderColor));
    await tester.pumpWidget(const SizedBox()); // отписаться от секундомера
  });

  test('время стола — с секундами', () {
    expect(hallClockLabel(const Duration(hours: 1, minutes: 29, seconds: 47)), '1:29:47');
    expect(hallClockLabel(const Duration(minutes: 4, seconds: 5)), '04:05');
    expect(hallClockLabel(const Duration(minutes: -2, seconds: -10)), '−02:10');
    expect(hallClockLabel(Duration.zero), '00:00');
  });

  // Владелец: «время не идёт» — на столе стояло «1 ч 30» целую минуту.
  testWidgets('время идёт каждую секунду: на столе и в карточке', (tester) async {
    if (!kSaasMode) return;
    final now = DateTime.now(), end = now.add(const Duration(minutes: 90));
    final table = TableModel(id: 't1', name: 'VIP 1', x: 0.2, y: 0.2, activeSessionIds: const ['s1']);
    final session = SessionModel(id: 's1', tableId: 't1', tableName: 'VIP 1', employeeName: 'К', startTime: now, plannedEnd: end, guests: 1);
    final info = HallTableInfo(table: table, session: session, state: TableState.occupied);
    void none() {}
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Column(children: [
      TableTile(table: table, plannedEnd: end, startTime: now),
      HallPanel(info: info, all: [info], now: now, photos: const {}, wide: false, onOpen: none, onMenu: none, onPay: none, onStart: none, onPick: (_) {}),
    ]))));
    final seen = <String>{};
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1050)));
      await tester.pump(const Duration(seconds: 1));
      final tile = tester.widgetList<Text>(find.descendant(of: find.byType(TableTile), matching: find.byType(Text))).map((t) => t.data ?? '').firstWhere((t) => t.startsWith('1:29:'));
      expect(find.textContaining('ещё $tile', findRichText: true), findsOneWidget, reason: 'карточка идёт вместе со столом');
      seen.add(tile);
    }
    expect(seen.length, 3, reason: 'каждую секунду — новое время: $seen');
    await tester.pumpWidget(const SizedBox());
  });
}
