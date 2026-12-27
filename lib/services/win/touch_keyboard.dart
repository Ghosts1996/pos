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
      keys.want(true);
    } else if (!text && _shown) {
      // Переход между полями — не мигать: прячем, только если фокус ушёл совсем.
      _hideTimer?.cancel();
      _hideTimer = Timer(const Duration(milliseconds: 400), () {
        if (textFocused) return;
        _shown = false;
        keys.want(false);
      });
    }
  }

  static final keys = KeyboardSwitch(
    visible: tk.touchKeyboardVisible,
    toggle: tk.toggleTouchKeyboard,
    launch: tk.startTouchKeyboard,
    changed: _follow,
  );

  /// Сколько снизу окна закрыла клавиатура, в точках экрана.
  static final ValueNotifier<double> covered = ValueNotifier(0);
  static Timer? _look;

  /// Пока клавиатура открыта, следим, где она: её двигают и закрывают крестиком.
  static void _follow() {
    _look ??= Timer.periodic(const Duration(milliseconds: 250), (t) {
      final r = tk.keyboardOverWindow();
      covered.value = r == null ? 0 : overlap(r.keyboard, r.window);
      if (r == null && !_shown) {
        t.cancel();
        _look = null;
      }
    });
  }

  /// Клавиатура во всю ширину у нижнего края закрывает низ окна; маленькая
  /// плавающая — нет: её отодвинут пальцем.
  static double overlap(List<int> k, List<int> w) {
    final width = w[2] - w[0], height = w[3] - w[1];
    if (width <= 0 || height <= 0) return 0;
    final across = (k[2] < w[2] ? k[2] : w[2]) - (k[0] > w[0] ? k[0] : w[0]);
    if (across < width * 0.7 || k[3] < w[3] - height * 0.1) return 0;
    final h = w[3] - k[1];
    // Почти всё окно под клавиатурой — поднимать некуда.
    return h <= 0 || h > height * 0.75 ? 0 : h.toDouble();
  }
}

/// Windows умеет только «переключить» клавиатуру, а выезжает она полсекунды.
/// Второе «переключить», пока она едет, закрывало её — клавиатура мигала.
/// Поэтому команды идут по одной, и каждая ждёт, пока сделана прошлая.
class KeyboardSwitch {
  final bool Function() visible, toggle;
  final Future<void> Function() launch;
  final void Function()? changed;
  final Duration step;
  KeyboardSwitch({required this.visible, required this.toggle, required this.launch, this.changed, this.step = const Duration(milliseconds: 100)});

  bool _want = false, _busy = false;

  /// Эта Windows не говорит, видна ли клавиатура, — помним сами.
  bool? _believe;
  bool get _open {
    if (visible()) {
      _believe = null;
      return true;
    }
    return _believe ?? false;
  }

  Future<void> want(bool open) async {
    _want = open;
    if (_busy) return;
    _busy = true;
    try {
      // Пока ждали — могли захотеть обратного: тогда ещё круг.
      for (var round = 0; round < 4 && _open != _want; round++) {
        final now = _want;
        if (!toggle()) {
          if (!now) return;
          await launch();
          await _settle(now, 15);
          if (!visible() && !toggle()) return;
        }
        // Не дождались — второй раз не переключаем: закрыли бы то, что открыли.
        if (!await _settle(now, 12) || _believe != null) _believe = now;
      }
    } finally {
      _busy = false;
      changed?.call();
    }
  }

  Future<bool> _settle(bool open, int steps) async {
    for (var i = 0; i < steps; i++) {
      await Future<void>.delayed(step);
      if (visible() == open) return true;
    }
    return false;
  }
}

/// Поднимает экран кассы над клавиатурой Windows — как это делает Android.
class WinKeyboardFrame extends StatelessWidget {
  final Widget child;
  const WinKeyboardFrame({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    if (!WinTouchKeyboard.supported) return child;
    return ValueListenableBuilder<double>(
      valueListenable: WinTouchKeyboard.covered,
      child: child,
      builder: (context, px, child) {
        final mq = MediaQuery.of(context);
        final h = px / View.of(context).devicePixelRatio;
        return MediaQuery(
          data: h <= mq.viewInsets.bottom ? mq : mq.copyWith(viewInsets: mq.viewInsets.copyWith(bottom: h)),
          child: child!,
        );
      },
    );
  }
}
