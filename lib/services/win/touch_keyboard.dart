import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../build_info.dart';
import '../../utils/adaptive.dart';
import 'touch_keyboard_stub.dart' if (dart.library.ffi) 'touch_keyboard_ffi.dart' as tk;

/// Экранная клавиатура на сенсорной Windows-кассе (только SaaS): нажали
/// пальцем на поле ввода — открывается клавиатура Windows, ушли с поля —
/// прячется. Мышью и с физической клавиатурой не мешает.
///
/// Память устройства `zal_win_osk`: `auto` (по касанию, по умолчанию),
/// `always` (при любом поле ввода), `off`.
class WinTouchKeyboard {
  WinTouchKeyboard._();

  static const _kMode = 'zal_win_osk';
  static String mode = 'auto';
  static bool _started = false;
  static PointerDeviceKind? _lastKind;
  static DateTime _lastTouchAt = DateTime.fromMillisecondsSinceEpoch(0);
  static Timer? _hideTimer;
  static bool _shown = false;

  static bool get supported => kSaasMode && isWindowsApp;

  static Future<void> start() async {
    if (!supported || _started) return;
    _started = true;
    try {
      mode = (await SharedPreferences.getInstance()).getString(_kMode) ?? 'auto';
    } catch (_) {}
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    FocusManager.instance.addListener(_onFocus);
  }

  static Future<void> setMode(String m) async {
    mode = const ['auto', 'always', 'off'].contains(m) ? m : 'auto';
    try {
      await (await SharedPreferences.getInstance()).setString(_kMode, mode);
    } catch (_) {}
  }

  static void _onPointer(PointerEvent e) {
    if (e is PointerDownEvent) {
      _lastKind = e.kind;
      if (e.kind == PointerDeviceKind.touch || e.kind == PointerDeviceKind.stylus) {
        _lastTouchAt = DateTime.now();
        // Повторное касание уже выбранного поля — тоже открыть клавиатуру.
        Future<void>.delayed(const Duration(milliseconds: 120), _onFocus);
      }
    }
  }

  /// Сейчас в фокусе поле ввода текста.
  static bool get textFocused {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  static bool wantFor({required bool text, required String mode, required PointerDeviceKind? lastKind, required bool recentTouch}) {
    if (!text || mode == 'off') return false;
    if (mode == 'always') return true;
    return recentTouch && (lastKind == PointerDeviceKind.touch || lastKind == PointerDeviceKind.stylus);
  }

  static void _onFocus() {
    if (!supported) return;
    final text = textFocused;
    final recent = DateTime.now().difference(_lastTouchAt) < const Duration(seconds: 2);
    if (wantFor(text: text, mode: mode, lastKind: _lastKind, recentTouch: recent)) {
      _hideTimer?.cancel();
      _shown = true;
      unawaited(tk.showTouchKeyboard());
    } else if (!text && _shown) {
      // Переход между полями — не мигать: прячем, только если фокус ушёл совсем.
      _hideTimer?.cancel();
      _hideTimer = Timer(const Duration(milliseconds: 400), () {
        if (textFocused) return;
        _shown = false;
        unawaited(tk.hideTouchKeyboard());
      });
    }
  }
}
