import 'dart:async';

import 'package:flutter/material.dart';

import '../services/pin_guard.dart';
import 'pin_pad.dart';

/// Блокировка ввода PIN с отсчётом (только SaaS, [PinGuard]): экран входа
/// и экран блокировки кассы. Пока идёт блокировка — цифры не нажимаются,
/// под точками «Ввод PIN заблокирован на 3 мин · Попробуйте снова через
/// 2:45»; кончилась — «Следующий неверный PIN — блокировка на 6 мин».
mixin PinLockCountdown<T extends StatefulWidget> on State<T> {
  Timer? _pinTimer;

  /// Сколько ещё ждать (ноль — можно вводить).
  Duration pinLockLeft = Duration.zero;

  bool get pinLocked => pinLockLeft > Duration.zero;

  /// Блокировка кончилась — экран показывает, что будет дальше.
  void onPinUnlocked() {}

  /// Узнать, не идёт ли блокировка (после запуска кассы и после ошибки).
  Future<void> pinLockCheck() async {
    final left = await PinGuard.instance.remaining();
    if (!mounted) return;
    pinLockStart(left);
  }

  void pinLockStart(Duration left) {
    _pinTimer?.cancel();
    setState(() => pinLockLeft = left);
    if (left <= Duration.zero) return;
    _pinTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final l = PinGuard.instance.remainingNow();
      setState(() => pinLockLeft = l);
      if (l <= Duration.zero) {
        _pinTimer?.cancel();
        _pinTimer = null;
        onPinUnlocked();
      }
    });
  }

  @override
  void dispose() {
    _pinTimer?.cancel();
    super.dispose();
  }
}

/// Строка состояния под точками PIN: заголовок и (по желанию) подсказка.
class PinStatusLine extends StatelessWidget {
  const PinStatusLine({super.key, required this.title, this.hint, this.error = true, this.minHeight = 26});

  final String? title;
  final String? hint;
  final bool error;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: title == null && hint == null
          ? const SizedBox.shrink()
          : Padding(
              key: const ValueKey('pin-status'),
              padding: const EdgeInsets.only(top: 8),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (title != null)
                  Text(title!,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: error ? BrandPalette.error : BrandPalette.muted,
                        fontSize: 13,
                        fontWeight: error ? FontWeight.w600 : FontWeight.w400,
                      )),
                if (hint != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(hint!,
                        key: const ValueKey('pin-status-hint'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: BrandPalette.muted, fontSize: 12.5)),
                  ),
              ]),
            ),
    );
  }
}
