import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/widgets/system_bars_frame.dart';

void main() {
  late MediaQueryData seen;
  Future<Rect> screen(WidgetTester t, {FakeViewPadding bars = FakeViewPadding.zero, double keyboard = 0}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(400, 800);
    t.view.viewPadding = bars;
    t.view.viewInsets = FakeViewPadding(bottom: keyboard);
    t.view.padding = FakeViewPadding(
        top: bars.top, left: bars.left, right: bars.right, bottom: (bars.bottom - keyboard).clamp(0, 800).toDouble());
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      builder: (_, child) => SystemBarsFrame(color: Colors.black, child: child!),
      home: Builder(builder: (c) {
        seen = MediaQuery.of(c);
        return const SizedBox.expand(key: Key('screen'));
      }),
    ));
    return t.getRect(find.byKey(const Key('screen')));
  }

  testWidgets('кнопки телефона снизу: экран кончается над ними', (t) async {
    final r = await screen(t, bars: const FakeViewPadding(top: 40, bottom: 48));
    expect(r, const Rect.fromLTRB(0, 0, 400, 752));
    expect((seen.padding.bottom, seen.viewPadding.bottom, seen.padding.top, seen.size.height), (0, 0, 40, 752));
  });

  testWidgets('полоска жестов: экран идёт под неё, отступ виден экранам', (t) async {
    final r = await screen(t, bars: const FakeViewPadding(top: 40, bottom: 20));
    expect(r.bottom, 800);
    expect(seen.padding.bottom, 20);
  });

  testWidgets('альбомный режим: вырез слева и кнопки справа', (t) async {
    final r = await screen(t, bars: const FakeViewPadding(left: 32, right: 48));
    expect(r, const Rect.fromLTRB(32, 0, 352, 800));
    expect((seen.padding.left, seen.padding.right, seen.size.width), (0, 0, 320));
  });

  testWidgets('клавиатура открыта: второй раз не отступаем', (t) async {
    final r = await screen(t, bars: const FakeViewPadding(bottom: 48), keyboard: 300);
    expect(r.bottom, 800);
    expect(seen.viewInsets.bottom, 300);
  });
}
