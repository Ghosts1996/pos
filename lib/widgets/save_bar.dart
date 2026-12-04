import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Кнопка «Сохранить», закреплённая внизу экрана настроек (SaaS). Над ней —
/// плавный переход в цвет фона, поэтому список не обрывается резко; кнопка
/// не прыгает при прокрутке и не закрывает нижние карточки — Scaffold
/// отдаёт ей своё место (`bottomNavigationBar`).
class SaveBar extends StatelessWidget {
  final VoidCallback? onPressed;
  final bool saving;
  final String label;

  const SaveBar({super.key, required this.onPressed, this.saving = false, this.label = 'Сохранить'});

  @override
  Widget build(BuildContext context) {
    final bg = Theme.of(context).scaffoldBackgroundColor;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [bg, bg, bg.withValues(alpha: 0)],
          stops: const [0, 0.75, 1],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: SizedBox(
                width: double.infinity,
                height: 52,
                child: FilledButton.icon(
                  onPressed: saving ? null : onPressed,
                  icon: saving
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.textMuted),
                        )
                      : const Icon(Icons.check_rounded),
                  label: Text(saving ? 'Сохраняю…' : label),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
