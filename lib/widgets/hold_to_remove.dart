import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// «−» у позиции: убирает только долгим нажатием — защита от случайного
/// касания. Короткое — подсказка облачком у самой кнопки: плашка снизу
/// закрывала итог и «Закрыть стол» (скриншот владельца 23.12.2026).
class HoldToRemove extends StatefulWidget {
  final VoidCallback onRemove;
  final Widget child;
  const HoldToRemove({super.key, required this.onRemove, required this.child});

  @override
  State<HoldToRemove> createState() => _HoldToRemoveState();
}

class _HoldToRemoveState extends State<HoldToRemove> {
  final _tip = GlobalKey<TooltipState>();
  Timer? _hide;

  void _hint() {
    _tip.currentState?.ensureTooltipVisible();
    // Показанное вручную облачко само не гаснет.
    _hide?.cancel();
    _hide = Timer(const Duration(milliseconds: 1500), Tooltip.dismissAllToolTips);
  }

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Tooltip(
        key: _tip,
        message: 'Удерживайте «−», чтобы убрать',
        triggerMode: TooltipTriggerMode.manual,
        preferBelow: false,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: _hint,
          onLongPress: () {
            _hide?.cancel();
            Tooltip.dismissAllToolTips();
            unawaited(HapticFeedback.mediumImpact());
            widget.onRemove();
          },
          child: widget.child,
        ),
      );
}
