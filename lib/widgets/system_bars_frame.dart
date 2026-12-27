import 'package:flutter/material.dart';

/// Кнопки «назад / домой» снизу, вырез камеры и кнопки сбоку в альбомном
/// режиме не закрывают экран: приложение рисуется рядом с ними. Одно место на
/// всё приложение — экраны, окна и шторки снизу об этом думать не должны.
///
/// Узкая полоска жестов (до [_gestures]: Android — 24–30, айфон — 34) прозрачная и нажатий не забирает —
/// под неё экран продолжается, как у всех приложений. Верх с часами обходят
/// сами экраны: их шапка красиво уходит под часы.
class SystemBarsFrame extends StatelessWidget {
  final Widget child;

  /// Цвет полосы под кнопками телефона.
  final Color color;
  const SystemBarsFrame({super.key, required this.child, required this.color});

  static const double _gestures = 34;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final p = mq.padding;
    // Клавиатура открыта — padding.bottom уже 0, второй раз не отступаем.
    final bottom = p.bottom > _gestures ? p.bottom : 0.0;
    // Обёртки те же всегда: кнопки спрятались — состояние экранов на месте.
    return ColoredBox(
      color: color,
      child: Padding(
        padding: EdgeInsets.only(left: p.left, right: p.right, bottom: bottom),
        child: MediaQuery(
          data: mq
              .copyWith(size: Size(mq.size.width - p.left - p.right, mq.size.height - bottom))
              .removePadding(removeLeft: true, removeRight: true, removeBottom: bottom > 0),
          child: child,
        ),
      ),
    );
  }
}
