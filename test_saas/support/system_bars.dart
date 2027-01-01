import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Телефон с вырезом камеры сверху и кнопками «назад / домой» снизу.
void phoneWithBars(WidgetTester t, {double top = 44, double bottom = 48}) {
  final dpr = t.view.devicePixelRatio;
  t.view.padding = FakeViewPadding(top: top * dpr, bottom: bottom * dpr);
  t.view.viewPadding = FakeViewPadding(top: top * dpr, bottom: bottom * dpr);
}

/// Надписи и кнопки, которые закрывает верхняя или нижняя системная шторка.
/// Списки проверяются в самом низу: последняя строка должна доезжать выше
/// кнопок телефона. Пусто — всё видно.
Future<List<String>> underBars(WidgetTester t) async {
  final dpr = t.view.devicePixelRatio;
  final height = t.view.physicalSize.height / dpr;
  final top = t.view.padding.top / dpr, bottom = t.view.padding.bottom / dpr;
  final out = <String>{};
  String nameOf(Element e) {
    final w = e.widget;
    if (w is Text) return w.data ?? w.textSpan?.toPlainText() ?? '';
    if (w is IconButton) return w.tooltip ?? 'кнопка-значок ${w.icon}';
    final inner = find.descendant(of: find.byElementPredicate((x) => x == e), matching: find.byType(Text)).evaluate();
    return inner.isEmpty ? '${w.runtimeType}' : nameOf(inner.first);
  }

  void look({required bool end}) {
    final seen = find
        .byWidgetPredicate((w) => w is Text || w is ButtonStyleButton || w is IconButton || w is FloatingActionButton || w is Switch || w is TextField)
        .hitTestable();
    for (final e in seen.evaluate()) {
      final box = e.renderObject;
      if (box is! RenderBox || !box.hasSize || box.size.isEmpty) continue;
      final r = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size); // со сжатием FittedBox
      // После прокрутки строка у верхнего края просто уехала под шапку.
      if (!end && r.top < top - 1) out.add('сверху: «${nameOf(e)}» (${r.top.round()} < ${top.round()})');
      if (end && r.bottom > height - bottom + 1) out.add('снизу: «${nameOf(e)}» (${r.bottom.round()} > ${(height - bottom).round()})');
    }
  }

  for (final s in t.stateList<ScrollableState>(find.byType(Scrollable))) {
    if (axisDirectionToAxis(s.axisDirection) == Axis.vertical && s.position.hasContentDimensions) s.position.jumpTo(s.position.minScrollExtent);
  }
  // Короткий список после рывка ещё пружинит — мерим, когда встал на место.
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 100));
  }
  look(end: false);
  for (var n = 0; n < 6; n++) {
    var moved = false;
    for (final s in t.stateList<ScrollableState>(find.byType(Scrollable))) {
      if (axisDirectionToAxis(s.axisDirection) != Axis.vertical || !s.position.hasContentDimensions) continue;
      if (s.position.maxScrollExtent - s.position.pixels > 0.5) {
        s.position.jumpTo(s.position.maxScrollExtent);
        moved = true;
      }
    }
    if (!moved) break;
    await t.pump(const Duration(milliseconds: 60));
  }
  look(end: true);
  return out.toList();
}
