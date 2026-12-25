import 'package:flutter/material.dart';

import '../data/missing_data.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';

/// Пока список не пришёл — крутилка; сервер отказал — причина и «Повторить»
/// (экран открывается заново), а не вечная крутилка.
class DataWait extends StatelessWidget {
  final Object? error;
  final EdgeInsets padding;
  const DataWait(this.error, {super.key, this.padding = EdgeInsets.zero});

  @override
  Widget build(BuildContext context) {
    final e = error;
    if (e == null) return Padding(padding: padding, child: const Center(child: CircularProgressIndicator()));
    final route = ModalRoute.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.cloud_off_rounded, size: 40, color: AppColors.textMuted),
            const SizedBox(height: 12),
            const Text('Не загрузилось', textAlign: TextAlign.center, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(humanError(e), textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
            if (route != null && MissingData.canReopen(route)) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () => MissingData.reopen(route),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Повторить'),
              ),
            ],
          ]),
        ),
      ),
    );
  }
}
