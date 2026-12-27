import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/win/touch_keyboard.dart';

/// Клавиатура Windows: переключается, но выезжает не сразу.
class _Fake {
  _Fake({this.blind = false, this.dead = false});
  final bool blind; // Windows не говорит, видна ли клавиатура
  bool dead; // служба не запущена
  bool open = false, _seen = false;
  int toggles = 0, launches = 0;
  late final sw = KeyboardSwitch(
    step: const Duration(milliseconds: 10),
    visible: () => !blind && _seen,
    toggle: () {
      if (dead) return false;
      toggles++;
      open = !open;
      final v = open;
      Future<void>.delayed(const Duration(milliseconds: 60), () => _seen = v);
      return true;
    },
    launch: () async {
      launches++;
      dead = false;
    },
  );
}

void main() {
  test('по касанию: клавиатура только после касания пальцем поля ввода', () {
    expect(WinTouchKeyboard.wantFor(text: true, mode: 'auto', lastKind: PointerDeviceKind.touch, recentTouch: true), isTrue);
    expect(WinTouchKeyboard.wantFor(text: true, mode: 'auto', lastKind: PointerDeviceKind.mouse, recentTouch: false), isFalse);
    expect(WinTouchKeyboard.wantFor(text: false, mode: 'auto', lastKind: PointerDeviceKind.touch, recentTouch: true), isFalse);
  });
  test('«при любом поле» и «выключена»', () {
    expect(WinTouchKeyboard.wantFor(text: true, mode: 'always', lastKind: PointerDeviceKind.mouse, recentTouch: false), isTrue);
    expect(WinTouchKeyboard.wantFor(text: true, mode: 'off', lastKind: PointerDeviceKind.touch, recentTouch: true), isFalse);
  });

  test('одно касание просит дважды — клавиатура не мигает', () async {
    final k = _Fake();
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    k.sw.want(true); // она ещё выезжает
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect([k.open, k.toggles], [true, 1]);
    await k.sw.want(true); // следующее поле
    expect(k.toggles, 1);
    await k.sw.want(false);
    expect([k.open, k.toggles], [false, 2]);
  });

  test('передумали, пока ехала, — в итоге как захотели последним', () async {
    final k = _Fake();
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 15));
    k.sw.want(false);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(k.open, isFalse);
    k.sw.want(true);
    k.sw.want(false);
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(k.open, isTrue);
  });

  test('закрыли крестиком — касание поля открывает снова', () async {
    final k = _Fake();
    await k.sw.want(true);
    k.open = k._seen = false;
    await k.sw.want(true);
    expect(k.open, isTrue);
  });

  test('Windows не говорит, видна ли клавиатура, — за одно касание одно переключение', () async {
    final k = _Fake(blind: true);
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    k.sw.want(true);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect([k.open, k.toggles], [true, 1]);
    await k.sw.want(true); // следующее поле не закрывает
    expect(k.open, isTrue);
    await k.sw.want(false);
    expect(k.open, isFalse);
    await k.sw.want(true);
    expect(k.open, isTrue);
  });

  test('служба клавиатуры не запущена — запускаем один раз', () async {
    final k = _Fake(dead: true);
    await k.sw.want(true);
    expect([k.open, k.launches], [true, 1]);
  });

  test('сколько окна закрыто клавиатурой', () {
    const win = [0, 0, 1920, 1040];
    expect(WinTouchKeyboard.overlap([0, 640, 1920, 1080], win), 400);
    expect(WinTouchKeyboard.overlap([1200, 500, 1800, 800], win), 0, reason: 'маленькая плавающая');
    expect(WinTouchKeyboard.overlap([1920, 640, 3840, 1080], win), 0, reason: 'на другом мониторе');
    expect(WinTouchKeyboard.overlap([0, 100, 1920, 1080], win), 0, reason: 'закрыто почти всё');
    expect(WinTouchKeyboard.overlap([0, 1050, 1920, 1080], win), 0, reason: 'под окном');
    expect(WinTouchKeyboard.overlap([0, 0, 0, 0], [0, 0, 0, 0]), 0);
  });

  testWidgets('поле ввода поднимается над клавиатурой, экран не теряется', (t) async {
    t.view.physicalSize = const Size(1366, 768);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      builder: (_, c) => WinKeyboardFrame(child: c!),
      home: const Scaffold(body: Align(alignment: Alignment.bottomCenter, child: TextField(key: Key('f')))),
    ));
    await t.enterText(find.byKey(const Key('f')), 'Кола');
    WinTouchKeyboard.covered.value = 300;
    await t.pump();
    expect(t.getRect(find.byKey(const Key('f'))).bottom, lessThanOrEqualTo(468));
    expect(find.text('Кола'), findsOneWidget);
    WinTouchKeyboard.covered.value = 0;
    await t.pump();
    expect(t.getRect(find.byKey(const Key('f'))).bottom, 768);
  }, skip: !kSaasMode, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
