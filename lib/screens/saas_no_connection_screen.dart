import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// SaaS: касса не смогла связаться с сервером ZalPOS при запуске.
///
/// Раньше в этом случае показывался экран для разработчика «Firebase ещё
/// не настроен» — он пугал заведения и ничего не объяснял. Здесь —
/// понятные шаги, кнопка «Повторить» и автоповтор: как только связь
/// появится, касса откроется сама.
class SaasNoConnectionScreen extends StatefulWidget {
  const SaasNoConnectionScreen({super.key, this.errorDetails, required this.onRetry});

  final String? errorDetails;
  final Future<void> Function() onRetry;

  @override
  State<SaasNoConnectionScreen> createState() => _SaasNoConnectionScreenState();
}

class _SaasNoConnectionScreenState extends State<SaasNoConnectionScreen> {
  static const _autoEvery = 15;
  Timer? _tick;
  int _left = _autoEvery;
  bool _busy = false;
  int _tries = 0;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _busy) return;
      if (_left <= 1) {
        _retry();
      } else {
        setState(() => _left--);
      }
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _retry() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onRetry();
    } catch (_) {
      // Связи всё ещё нет — остаёмся на этом экране и пробуем снова.
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _tries++;
      _left = _autoEvery;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final muted = t.colorScheme.onSurface.withValues(alpha: 0.7);
    Widget step(IconData icon, String text) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 22, color: t.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(child: Text(text, style: t.textTheme.bodyLarge)),
          ]),
        );
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Icon(Icons.wifi_off_rounded, size: 56, color: t.colorScheme.primary),
                const SizedBox(height: 16),
                Text('Нет связи с сервером ZalPOS',
                    textAlign: TextAlign.center, style: t.textTheme.headlineSmall),
                const SizedBox(height: 8),
                Text(
                  'Касса откроется сама, как только связь появится. Ваши данные на сервере в сохранности.',
                  textAlign: TextAlign.center,
                  style: t.textTheme.bodyMedium?.copyWith(color: muted),
                ),
                const SizedBox(height: 20),
                Text('Что проверить:', style: t.textTheme.titleMedium),
                const SizedBox(height: 4),
                step(Icons.router_outlined, 'Есть ли интернет: откройте любой сайт в браузере на этом устройстве.'),
                step(Icons.schedule, 'Дата и время на устройстве — должны быть верными (иначе защищённое соединение не открывается).'),
                step(Icons.vpn_lock_outlined, 'VPN, прокси или антивирус: выключите или добавьте zalpos.ru в исключения.'),
                step(Icons.computer_outlined, 'Старый Windows: установите обновления системы (новые сертификаты безопасности).'),
                step(Icons.support_agent, 'Не помогло — напишите в поддержку ZalPOS, приложите текст ошибки ниже.'),
                const SizedBox(height: 20),
                SizedBox(
                  height: 52,
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _retry,
                    icon: _busy
                        ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh),
                    label: Text(_busy ? 'Подключаемся…' : 'Повторить'),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  _busy
                      ? 'Пробуем подключиться…'
                      : 'Повторим сами через $_left с${_tries > 0 ? ' · попыток: $_tries' : ''}',
                  textAlign: TextAlign.center,
                  style: t.textTheme.bodySmall?.copyWith(color: muted),
                ),
                if ((widget.errorDetails ?? '').isNotEmpty) ...[
                  const SizedBox(height: 16),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    title: Text('Текст ошибки для поддержки', style: t.textTheme.bodyMedium),
                    children: [
                      SelectableText(widget.errorDetails!, style: t.textTheme.bodySmall?.copyWith(color: muted)),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: widget.errorDetails!));
                            ScaffoldMessenger.maybeOf(context)
                                ?.showSnackBar(const SnackBar(content: Text('Скопировано')));
                          },
                          icon: const Icon(Icons.copy, size: 18),
                          label: const Text('Скопировать'),
                        ),
                      ),
                    ],
                  ),
                ],
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
