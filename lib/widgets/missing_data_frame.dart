import 'package:flutter/material.dart';

import '../data/app_db.dart';
import '../data/missing_data.dart';
import '../theme/app_colors.dart';

/// Полоска над экраном, данные которого загрузились не полностью
/// ([MissingData]): иначе пустой отчёт без связи читается как «продаж нет».
/// Экран сдвигается вниз, кнопки в шапке остаются доступны; дерево с полоской
/// и без неё одинаковое — открытые экраны не сбрасываются.
class MissingDataFrame extends StatelessWidget {
  final Widget child;
  const MissingDataFrame({super.key, required this.child});

  static const offlineText = 'Нет связи с сервером: показано то, что есть на этом устройстве. Списки и суммы могут быть неполными.';
  static const reopenText = 'Часть данных не загрузилась: откройте экран заново.';

  static const deniedText = 'Сервер не отдал данные этому устройству. Проверьте в кабинете раздел «Устройства»: касса включена? Если да — войдите заново.';

  @override
  Widget build(BuildContext context) {
    final engine = AppDb.engine;
    return ListenableBuilder(
      listenable: Listenable.merge([MissingData.revision, if (engine != null) engine.online]),
      builder: (context, _) {
        final offline = engine != null && !engine.online.value;
        final text = offline
            ? (MissingData.waiting || MissingData.stale ? offlineText : null)
            : MissingData.denied
                ? deniedText
                : (MissingData.stale ? reopenText : null);
        final top = MissingData.top;
        final mq = MediaQuery.of(context);
        return Column(children: [
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            child: text == null
                ? const SizedBox(width: double.infinity)
                : Material(
                    color: AppColors.wash(AppColors.warning, 0.16),
                    child: SafeArea(
                      bottom: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        child: Row(children: [
                          Icon(offline ? Icons.wifi_off_rounded : MissingData.denied ? Icons.lock_outline_rounded : Icons.refresh_rounded, size: 18, color: AppColors.warning),
                          const SizedBox(width: 10),
                          Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
                          if (!offline && top != null && MissingData.canReopen(top))
                            TextButton(onPressed: () => MissingData.reopen(top), child: const Text('Обновить')),
                        ]),
                      ),
                    ),
                  ),
          ),
          Expanded(
            child: MediaQuery(
              data: text == null ? mq : mq.removePadding(removeTop: true).removeViewPadding(removeTop: true),
              child: child,
            ),
          ),
        ]);
      },
    );
  }
}
