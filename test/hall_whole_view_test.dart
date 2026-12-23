import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';

// Моноблок: большой зал сразу виден целиком, листать не нужно, кнопки
// масштаба столы не закрывают (видео владельца 23.12.2026).
void main() {
  if (!kSaasMode) return;
  // Зал во всю площадку: 6×5 столов.
  final big = [
    for (var i = 0; i < 30; i++)
      TableModel(id: 't$i', name: 'Стол ${i + 1}', x: (i % 6) * 0.45, y: (i ~/ 6) * 0.68),
  ];
  final wide = [for (var i = 0; i < 6; i++) TableModel(id: 't$i', name: 'Стол ${i + 1}', x: i * 0.45, y: 0.2)];

  Future<void> pump(WidgetTester t, Size size, List<TableModel> tables) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      key: ValueKey('$size${tables.length}'),
      home: Scaffold(
        body: HallPlanView(
          tables: tables,
          fitToTables: true,
          showHint: false,
          tileBuilder: (x) => SizedBox(key: ValueKey('tile-${x.id}'), width: 104, height: 104),
        ),
      ),
    ));
    await t.pumpAndSettle();
  }

  void allVisible(WidgetTester t, Size size, List<TableModel> tables) {
    final screen = Offset.zero & size;
    final buttons = t.getRect(find.byKey(const ValueKey('hall-zoom-in'))).expandToInclude(t.getRect(find.byKey(const ValueKey('hall-zoom-fit'))));
    for (final x in tables) {
      final r = t.getRect(find.byKey(ValueKey('tile-${x.id}')));
      expect(screen.contains(r.topLeft) && screen.contains(r.bottomRight), isTrue, reason: '$size ${x.name}: $r');
      expect(r.overlaps(buttons), isFalse, reason: '$size ${x.name} под кнопками');
    }
  }

  testWidgets('весь зал на экране на любом моноблоке', (t) async {
    for (final size in const [Size(800, 440), Size(1024, 620), Size(1093, 470), Size(1366, 620), Size(1280, 880), Size(1920, 930), Size(1080, 1700), Size(2560, 1300)]) {
      for (final tables in [big, wide]) {
        await pump(t, size, tables);
        allVisible(t, size, tables);
        expect(t.takeException(), isNull);
      }
    }
  });

  testWidgets('приблизили, подвинули — «Весь зал» возвращает всё на экран', (t) async {
    const size = Size(1366, 620);
    await pump(t, size, big);
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const ValueKey('hall-zoom-in')));
      await t.pump();
    }
    await t.drag(find.byType(InteractiveViewer), const Offset(-300, -200));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('hall-zoom-fit')));
    await t.pump();
    allVisible(t, size, big);
  });

  testWidgets('маленький зал на большом мониторе — крупно, до 2×', (t) async {
    await pump(t, const Size(1920, 930), big.take(2).toList());
    final r = t.getRect(find.byKey(const ValueKey('tile-t0')));
    expect(r.width, inInclusiveRange(150, 209));
  });
}
