import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/table_model.dart';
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
      // Стол рисуется со временем в минутах: секунды его не трогают.
      final art = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is HallTablePainter);
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: end)))));
      final before = tester.widget<CustomPaint>(art);
      await tester.pump(const Duration(seconds: 3));
      final after = tester.widget<CustomPaint>(art);
      expect(identical(before, after), isTrue, reason: 'плитка не перестраивалась');
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: Center(child: TableTile(table: table, plannedEnd: DateTime.now().subtract(const Duration(minutes: 1)))))));
      final overdue = tester.widget<CustomPaint>(art);
      expect((overdue.painter! as HallTablePainter).look, isNot((after.painter! as HallTablePainter).look));
      expect(find.textContaining('−1'), findsOneWidget);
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
}
