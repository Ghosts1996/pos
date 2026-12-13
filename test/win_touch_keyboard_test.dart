import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/win/touch_keyboard.dart';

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
}
