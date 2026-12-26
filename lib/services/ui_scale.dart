import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../utils/adaptive.dart';

/// Размер кнопок и текста на Windows-кассе (только SaaS). Моноблок 15,6″ с
/// экраном 1920×1080 и масштабом Windows 100 % показывает кассу мелко — в
/// кнопки трудно попасть пальцем. Касса увеличивает всё сама, не трогая
/// настройки Windows. Память устройства `zal_ui_scale`.
class UiScale {
  UiScale._();

  static const _pref = 'zal_ui_scale';
  static final options = <double, String>{1.0: 'Обычный', 1.15: 'Крупнее', 1.3: 'Крупно', 1.5: 'Очень крупно'};

  static final ValueNotifier<double> value = ValueNotifier(1.0);

  static bool get supported => kSaasMode && isWindowsApp;

  static Future<void> load() async {
    if (!supported) return;
    try {
      final v = (await SharedPreferences.getInstance()).getDouble(_pref) ?? 1.0;
      if (options.containsKey(v)) value.value = v;
    } catch (_) {}
  }

  static Future<void> set(double v) async {
    if (!options.containsKey(v)) return;
    value.value = v;
    try {
      await (await SharedPreferences.getInstance()).setDouble(_pref, v);
    } catch (_) {}
  }

  /// Сколько на деле: экрану должно остаться не меньше 800×560 точек — на
  /// маленьком моноблоке «Очень крупно» иначе не уместит кнопки.
  static double effective(double wanted, Size screen) {
    if (screen.isEmpty) return 1;
    // Монитор 4K без масштаба Windows: «Обычный» там был бы мельче газеты.
    final base = screen.shortestSide >= 1800 ? 1.6 : 1.0;
    return math.max(1, math.min(wanted * base, math.min(screen.width / 800, screen.height / 560)));
  }
}

/// Увеличивает всё приложение внутри окна (экраны, окна, подсказки).
class UiScaleFrame extends StatelessWidget {
  final Widget child;
  const UiScaleFrame({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    if (!UiScale.supported) return child;
    return ValueListenableBuilder<double>(
      valueListenable: UiScale.value,
      child: child,
      builder: (context, wanted, child) {
        final mq = MediaQuery.of(context);
        final s = UiScale.effective(wanted, mq.size);
        // Дерево одно и то же при любом размере — открытый экран не теряется.
        return MediaQuery(
          data: mq.copyWith(
            size: mq.size / s,
            devicePixelRatio: mq.devicePixelRatio * s,
            padding: mq.padding / s,
            viewPadding: mq.viewPadding / s,
            viewInsets: mq.viewInsets / s,
          ),
          child: FittedBox(
            fit: BoxFit.fill,
            child: SizedBox(width: mq.size.width / s, height: mq.size.height / s, child: child),
          ),
        );
      },
    );
  }
}
