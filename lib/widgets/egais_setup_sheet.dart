import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../screens/admin/integrations_settings_screen.dart';
import '../theme/app_colors.dart';

/// ЕГАИС ещё не подключён: что он даёт, что нужно и кнопка в настройку.
/// Пункты про ЕГАИС видны всегда — спрятанные люди считали несделанными.
Future<void> showEgaisSetup(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) {
        final text = TextStyle(fontSize: 15, height: 1.4, color: AppColors.textMuted);
        return SafeArea(
          top: false,
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), children: [
            const Text('ЕГАИС ещё не подключён', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, height: 1.2)),
            const SizedBox(height: 8),
            Text('После подключения касса принимает накладные поставщиков, показывает остатки со справками А и Б '
                'и марки бутылок, переводит алкоголь в торговый зал и списывает вскрытые бутылки.', style: text),
            const SizedBox(height: 16),
            const Text('Что понадобится', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            for (final (i, t) in const [
              (Icons.computer_rounded, 'Компьютер с программой УТМ. В него вставлен ключ организации: Рутокен или JaCarta.'),
              (Icons.wifi_rounded, 'Касса в той же сети, что этот компьютер.'),
              (Icons.badge_outlined, 'ФСРАР ИД заведения: 12 цифр из личного кабинета ЕГАИС.'),
            ])
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(i, size: 22, color: AppColors.accent),
                  const SizedBox(width: 12),
                  Expanded(child: Text(t, style: text)),
                ]),
              ),
            const SizedBox(height: 20),
            if (kIsWeb)
              Text('Подключают на кассе с Android или Windows: Админ → «Интеграции» → «ЕГАИС». На айфоне раздел заработает сам.', style: text)
            else
              FilledButton(
                key: const Key('egais-setup-open'),
                onPressed: () {
                  final nav = Navigator.of(ctx);
                  nav.pop();
                  nav.push(MaterialPageRoute<void>(builder: (_) => const IntegrationsSettingsScreen(focus: 'egais')));
                },
                child: const Text('Открыть настройку ЕГАИС'),
              ),
          ]),
        );
      },
    );
