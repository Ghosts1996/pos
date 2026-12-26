import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/ui_scale.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('размер: экрану остаётся не меньше 800×560 точек', () {
    expect(UiScale.effective(1.5, const Size(1920, 1080)), 1.5);
    expect(UiScale.effective(1.5, const Size(1024, 768)), closeTo(1.28, .001));
    expect(UiScale.effective(1.5, const Size(800, 600)), 1);
    expect(UiScale.effective(1.3, const Size(640, 480)), 1, reason: 'мельче обычного не делаем');
    expect(UiScale.effective(1.3, Size.zero), 1);
    expect(UiScale.effective(1, const Size(3840, 2160)), 1.6, reason: '4K без масштаба Windows — крупнее само');
    expect(UiScale.effective(1.5, const Size(3840, 2160)), closeTo(2.4, .001));
    expect(UiScale.effective(1, const Size(2560, 1440)), 1);
  });

  if (kSaasMode) testWidgets('крупнее: кнопка больше, нажимается, меню на месте, набранное не теряется', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    SharedPreferences.setMockInitialValues({});
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 1;
    addTearDown(() {
      t.view.reset();
      UiScale.value.value = 1;
    });
    var taps = 0;
    Size? logical;
    await t.pumpWidget(MaterialApp(
      builder: (_, child) => UiScaleFrame(child: child!),
      home: Scaffold(
        body: Builder(builder: (c) {
          logical = MediaQuery.sizeOf(c);
          return Align(
            alignment: Alignment.bottomRight,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
              const SizedBox(width: 200, child: TextField()),
              PopupMenuButton<int>(itemBuilder: (_) => const [PopupMenuItem(value: 1, child: Text('пункт'))]),
              SizedBox(width: 100, height: 40, child: FilledButton(onPressed: () => taps++, child: const Text('ок'))),
            ]),
          );
        }),
      ),
    ));
    await t.enterText(find.byType(TextField), 'чек 12');
    await UiScale.set(1.5);
    await t.pumpAndSettle();
    expect(logical, const Size(1280, 720));
    final r = t.getRect(find.byType(FilledButton));
    expect(r.width, closeTo(150, .1));
    expect(r.bottomRight, const Offset(1920, 1080), reason: 'край экрана остался краем');
    expect(find.text('чек 12'), findsOneWidget);
    await t.tap(find.byType(FilledButton));
    expect(taps, 1);
    await t.tap(find.byType(PopupMenuButton<int>));
    await t.pumpAndSettle();
    final m = t.getRect(find.text('пункт'));
    expect(m.right <= 1920 && m.bottom <= 1080 && m.left > 1200, isTrue, reason: '$m');
    expect(t.takeException(), isNull);
    expect((await SharedPreferences.getInstance()).getDouble('zal_ui_scale'), 1.5);
    debugDefaultTargetPlatformOverride = null;
  });
}
