import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';

// Моноблок с Windows: щипок по экрану может не доходить до схемы —
// масштаб меняется кнопками «＋ / − / как было» (видео 19.12.2026).
void main() {
  final tables = [
    for (var i = 0; i < 9; i++)
      TableModel(id: 't$i', name: 'Стол ${i + 1}', x: 0.1 + (i % 3) * 0.3, y: 0.1 + (i ~/ 3) * 0.3),
  ];

  Future<TransformationController> pump(WidgetTester tester, {bool fit = true, bool buttons = true}) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final ctrl = TransformationController();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HallPlanView(
          tables: tables,
          fitToTables: fit,
          showHint: false,
          zoomButtons: buttons,
          transformationController: fit ? ctrl : null,
          tileBuilder: (t) => SizedBox(width: 104, height: 104, child: Text(t.name)),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    return ctrl;
  }

  testWidgets('кнопки приближают, отдаляют и возвращают как было', (tester) async {
    final ctrl = await pump(tester);
    final start = ctrl.value.getMaxScaleOnAxis();
    final center = tester.getCenter(find.byType(InteractiveViewer));
    Offset sceneAtCenter() => ctrl.toScene(center);
    final before = sceneAtCenter();

    await tester.tap(find.byKey(const ValueKey('hall-zoom-in')));
    await tester.pump();
    final bigger = ctrl.value.getMaxScaleOnAxis();
    expect(bigger, greaterThan(start * (kSaasMode ? 1.45 : 1.2)));
    // Середина экрана осталась на том же месте схемы.
    expect((sceneAtCenter() - before).distance, lessThan(2));

    for (var i = 0; i < 20; i++) {
      await tester.tap(find.byKey(const ValueKey('hall-zoom-in')));
      await tester.pump();
    }
    final top = ctrl.value.getMaxScaleOnAxis();
    // SaaS: приближение до 6× (19.12.2026 — «карта не увеличивается как надо»).
    if (kSaasMode) {
      expect(top, greaterThanOrEqualTo(6 - 1e-6));
      expect(top, greaterThan(start * 3.9));
    } else {
      expect(top, lessThanOrEqualTo(2.5 + 1e-6));
    }

    for (var i = 0; i < 30; i++) {
      await tester.tap(find.byKey(const ValueKey('hall-zoom-out')));
      await tester.pump();
    }
    expect(ctrl.value.getMaxScaleOnAxis(), lessThan(start + 1e-6));

    await tester.tap(find.byKey(const ValueKey('hall-zoom-fit')));
    await tester.pump();
    expect(ctrl.value.getMaxScaleOnAxis(), closeTo(start, 1e-6));
  });

  testWidgets('колесо мыши тоже приближает', (tester) async {
    final ctrl = await pump(tester);
    final start = ctrl.value.getMaxScaleOnAxis();
    final center = tester.getCenter(find.byType(InteractiveViewer));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(center));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -200)));
    await tester.pump();
    expect(ctrl.value.getMaxScaleOnAxis(), greaterThan(start));
  });

  testWidgets('кнопки можно выключить', (tester) async {
    await pump(tester, buttons: false);
    expect(find.byKey(const ValueKey('hall-zoom-in')), findsNothing);
  });
}
