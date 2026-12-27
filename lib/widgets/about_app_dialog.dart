import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../services/web/web_host.dart';

import '../build_info.dart';
import '../services/app_update_service.dart';
import '../theme/app_colors.dart';
import 'open_source_licenses.dart';

/// Номер сборки на устройстве — для подписи в меню.
String get appBuildLabel {
  final n = int.tryParse(kBuildNumber) ?? 0;
  return n > 0 ? buildTitle(n) : (kSaasMode ? 'Версия для разработки' : 'Сборка для разработки');
}

/// «Обновления»: какая сборка стоит и кнопка «Проверить обновления» с
/// понятным ответом — последняя ли версия, что нашлось или почему сервер
/// не ответил. Фоновая проверка ошибки молча пропускает, и без этого
/// окна было не понять, почему плашка «Обновить» не появляется.
Future<void> showAboutAppDialog(BuildContext context) => showDialog<void>(
      context: context,
      builder: (_) => const _AboutAppDialog(),
    );

class _AboutAppDialog extends StatefulWidget {
  const _AboutAppDialog();

  @override
  State<_AboutAppDialog> createState() => _AboutAppDialogState();
}

class _AboutAppDialogState extends State<_AboutAppDialog> {
  bool _checking = false;
  String? _result;

  /// Веб-касса обновляется страницей: новая версия скачивается сама, а
  /// строка «Обновить» появляется сверху.
  Future<void> _checkWeb() async {
    setState(() => _checking = true);
    await WebHost.checkUpdate();
    await Future<void>.delayed(const Duration(seconds: 2));
    if (!mounted) return;
    setState(() {
      _checking = false;
      _result = WebHost.updateReady.value
          ? 'Новая версия скачана. Нажмите «Обновить» вверху экрана'
          : 'У вас последняя версия. Если новая уже вышла, она докачается в фоне';
    });
  }

  Future<void> _check() async {
    if (kIsWeb) return _checkWeb();
    final service = AppUpdateService.instance;
    if (service == null) return;
    setState(() {
      _checking = true;
      _result = null;
    });
    final text = await service.checkManually();
    if (mounted) {
      setState(() {
        _checking = false;
        _result = text;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = AppUpdateService.instance;
    return AlertDialog(
      scrollable: true,
      title: const Text('Обновления'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(appBuildLabel, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(
              kIsWeb
                  ? 'Касса на айфоне обновляется сама: новая версия скачивается в фоне, и вверху экрана появляется кнопка «Обновить». Данные сохраняются.'
                  : service == null
                  ? 'В этой версии приложения обновления изнутри недоступны. Установите свежую сборку '
                      'из кабинета владельца (раздел «Устройства») — дальше обновления будут приходить сами.'
                  : kSaasMode
                      // ZalPOS: исправления собираются для всех заведений
                      // одной ночной сборкой — так и пишем, чтобы «у вас
                      // последняя версия» днём не удивляла.
                      ? 'Новые версии собираются для всех заведений ночью, около 3:20 по Москве; '
                          'срочно — кнопкой «Собрать APK» в кабинете (раздел «Устройства»). Приложение само проверяет '
                          'обновления при запуске и раз в полчаса — или нажмите «Проверить».'
                      : 'Новая версия появляется после «Собрать APK» в кабинете владельца. Приложение проверяет '
                          'обновления само при запуске и раз в полчаса — или нажмите «Проверить».',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13),
            ),
            if (_checking) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(),
            ],
            if (_result != null) ...[
              const SizedBox(height: 16),
              Text(_result!, style: const TextStyle(fontWeight: FontWeight.w600)),
            ],
            const SizedBox(height: 12),
            TextButton.icon(
              style: TextButton.styleFrom(padding: EdgeInsets.zero, foregroundColor: AppColors.textMuted),
              onPressed: () => showOpenSourceLicenses(context, appName: 'ZalPOS · касса'),
              icon: const Icon(Icons.description_outlined, size: 18),
              label: const Text('Лицензии открытого ПО'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Закрыть')),
        if (service != null || kIsWeb)
          FilledButton(onPressed: _checking ? null : _check, child: const Text('Проверить')),
      ],
    );
  }
}
