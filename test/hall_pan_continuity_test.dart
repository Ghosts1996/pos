import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/widgets/hall_plan_view.dart';

/// Карта зала: каждое новое касание продолжает с того места, где схему
/// оставили, — без «прыжка» к началу, даже если экран зала перестроился
/// (таймеры столов, новые данные) между касаниями.
void main() {
  List<TableModel> tables() => [
        for (var i = 0; i < 24; i++)
          TableModel(id: 't$i', name: 'Стол ${i + 1}', x: 0.05 + (i % 6) * 0.17, y: 0.05 + (i ~/ 6) * 0.22),
      ];

  testWidgets('два касания подряд — схема едет дальше, а не прыгает', (tester) async {
    tester.view.physicalSize = const Size(390, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late StateSetter rebuild;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(builder: (context, set) {
          rebuild = set;
          return HallPlanView(
            tables: tables(),
            fitToTables: true,
            showHint: false,
            tileBuilder: (t) => SizedBox(width: 104, height: 104, child: Text(t.name)),
          );
        }),
      ),
    ));
    final ctrl = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!;
    final c = tester.getCenter(find.byType(InteractiveViewer));
    // Сначала приблизим, чтобы было куда двигать.
    final a = await tester.startGesture(c - const Offset(60, 0), pointer: 1);
    final b = await tester.startGesture(c + const Offset(60, 0), pointer: 2);
    for (var i = 1; i <= 8; i++) {
      await a.moveTo(c - Offset(60.0 + 12 * i, 0));
      await b.moveTo(c + Offset(60.0 + 12 * i, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up();
    await b.up();
    await tester.pumpAndSettle();

    Future<Offset> drag(Offset by, int id) async {
      final g = await tester.startGesture(c, pointer: id);
      for (var i = 1; i <= 6; i++) {
        await g.moveTo(c + by * (i / 6));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pumpAndSettle();
      final t = ctrl.value.getTranslation();
      return Offset(t.x, t.y);
    }

    final p0 = Offset(ctrl.value.getTranslation().x, ctrl.value.getTranslation().y);
    final p1 = await drag(const Offset(-60, -50), 3);
    expect((p1 - p0).distance, greaterThan(10), reason: 'первое касание двигает схему');
    // Экран зала перестроился между касаниями (новые данные столов).
    rebuild(() {});
    await tester.pump();
    final pAfter = Offset(ctrl.value.getTranslation().x, ctrl.value.getTranslation().y);
    expect((pAfter - p1).distance, lessThan(0.5), reason: 'перестройка экрана не сдвигает схему');
    // Второе касание: начинается с того же места.
    final g = await tester.startGesture(c, pointer: 4);
    await tester.pump(const Duration(milliseconds: 16));
    final pDown = Offset(ctrl.value.getTranslation().x, ctrl.value.getTranslation().y);
    expect((pDown - p1).distance, lessThan(0.5), reason: 'палец коснулся — схема на месте');
    await g.moveTo(c + const Offset(-30, -20));
    await tester.pump(const Duration(milliseconds: 16));
    await g.up();
    await tester.pumpAndSettle();
    final p2 = Offset(ctrl.value.getTranslation().x, ctrl.value.getTranslation().y);
    expect((p2 - p1).distance, lessThan(80), reason: 'второе касание продолжает, без скачка');

    if (!kSaasMode) return; // hookah-pos — прежнее поведение.
    // Касание в режиме «Весь экран» на миг показывает системные панели —
    // экран становится ниже. Схема не возвращается в начало.
    final s0 = ctrl.value.getMaxScaleOnAxis();
    final tile = find.text('Стол 8');
    final before = tester.getCenter(tile);
    tester.view.physicalSize = const Size(390, 640);
    await tester.pump();
    final s1 = ctrl.value.getMaxScaleOnAxis();
    final p3 = Offset(ctrl.value.getTranslation().x, ctrl.value.getTranslation().y);
    expect(s1, closeTo(s0, 0.001), reason: 'масштаб остаётся');
    expect(p3, isNotNull);
    expect((tester.getCenter(tile) - before).distance, lessThan(40),
        reason: 'смена размера экрана не отбрасывает схему в начало — стол почти на том же месте');
    tester.view.physicalSize = const Size(390, 700);
    await tester.pump();
    expect((tester.getCenter(tile) - before).distance, lessThan(2), reason: 'панели спрятались — схема там же, где была');
  });

  testWidgets('SaaS: столы обновились после того, как схему подвинули, — схема не прыгает в начало', (tester) async {
    if (!kSaasMode) return;
    tester.view.physicalSize = const Size(390, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var list = tables();
    late StateSetter rebuild;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: StatefulBuilder(builder: (context, set) {
          rebuild = set;
          return HallPlanView(
            tables: list,
            fitToTables: true,
            showHint: false,
            frameKey: 'zone:Зал',
            tileBuilder: (t) => SizedBox(key: ValueKey('tile-${t.id}'), width: 104, height: 104, child: Text(t.name)),
          );
        }),
      ),
    ));
    await tester.pumpAndSettle();
    final c = tester.getCenter(find.byType(InteractiveViewer));
    final g = await tester.startGesture(c, pointer: 7);
    for (var i = 1; i <= 8; i++) {
      await g.moveTo(c + Offset(-14.0 * i, -10.0 * i));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(find.byKey(const ValueKey('tile-t0')));
    // Пришло обновление: последний стол переставили дальше вправо — область столов выросла.
    rebuild(() {
      list = [
        for (final t in tables())
          if (t.id == 't23') TableModel(id: t.id, name: t.name, x: 0.98, y: 0.9) else t,
      ];
    });
    await tester.pumpAndSettle();
    final after = tester.getTopLeft(find.byKey(const ValueKey('tile-t0')));
    expect((after - before).distance, lessThan(1), reason: 'стол 1 остался там же на экране');
    // Другая зона — подгоняется заново (это не «прыжок», а новая схема).
    expect(tester.takeException(), isNull);
  });
}
