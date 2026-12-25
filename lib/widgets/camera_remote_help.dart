import 'package:flutter/material.dart';

import '../services/camera_app_launcher.dart';
import '../theme/app_colors.dart';

/// «Как смотреть камеру с мобильной связи» (SaaS, 23.12.2026): прямое
/// соединение между телефонами у операторов связи часто не проходит, а через
/// сервер ZalPOS видео не идёт (решение владельца). Здесь — три пути без
/// нашего сервера: приложение камеры, белый IP + «Подставить сам», Keenetic.
class CameraRemoteHelp extends StatelessWidget {
  final String vendor;
  const CameraRemoteHelp({super.key, this.vendor = ''});

  static Future<void> show(BuildContext context, {String vendor = ''}) => showModalBottomSheet<void>(
        context: context,
        useRootNavigator: true,
        useSafeArea: true, isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => CameraRemoteHelp(vendor: vendor),
      );

  Widget _step(BuildContext context, String n, String title, String text, {Widget? action}) => Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            CircleAvatar(
              radius: 13,
              backgroundColor: AppColors.brass.withValues(alpha: 0.18),
              child: Text(n, style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w700, fontSize: 13)),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15))),
          ]),
          const SizedBox(height: 8),
          Text(text, style: TextStyle(color: AppColors.textMuted, fontSize: 13.5, height: 1.4)),
          if (action != null) ...[const SizedBox(height: 10), action],
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final app = cameraOfficialApp(vendor);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.85),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            const Text('Как смотреть камеру из дома и с мобильной связи',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              'У операторов связи один адрес на тысячи абонентов, поэтому телефон с мобильным интернетом часто не может '
              'соединиться с кассой заведения напрямую. Через сервер ZalPOS видео не передаётся. Выберите один из способов:',
              style: TextStyle(color: AppColors.textMuted, fontSize: 13.5, height: 1.4),
            ),
            const SizedBox(height: 14),
            _step(
              context,
              '1',
              app != null ? 'Приложение ${app.name} — проще всего' : 'Приложение производителя камеры',
              app != null
                  ? 'Видео идёт через облако производителя камеры — с любой сети. Войдите в приложение под той же учётной '
                      'записью, к которой привязана камера.'
                  : 'У большинства камер есть своё приложение с облаком (Tapo, Hik-Connect, Imou, EZVIZ, Mi Home…) — оно '
                      'показывает видео с любой сети. Укажите марку камеры в «Камерах», и здесь появится кнопка.',
              action: app == null
                  ? null
                  : FilledButton.icon(
                      key: const ValueKey('remote-help-app'),
                      onPressed: () => openCameraApp(app),
                      icon: const Icon(Icons.open_in_new, size: 18),
                      label: Text('Открыть ${app.name}'),
                    ),
            ),
            _step(
              context,
              '2',
              'Белый IP у провайдера — смотреть прямо в кассе',
              'Позвоните интернет-провайдеру заведения и подключите «белый» (внешний) IP-адрес — обычно 100–200 ₽ в месяц. '
                  'Затем на кассе в Wi-Fi заведения: Админ → «Камеры» → камера → «Смотреть с мобильной связи…» → '
                  '«Подставить сам». Касса сама откроет порт на роутере и впишет адрес — видео пойдёт с роутера заведения '
                  'прямо на ваш телефон.',
            ),
            _step(
              context,
              '3',
              'Роутер Keenetic: KeenDNS или VPN',
              'В роутере Keenetic есть бесплатный постоянный адрес KeenDNS и встроенный VPN (WireGuard). Включите VPN-сервер '
                  'в настройках роутера, поставьте на телефон приложение WireGuard и подключитесь — касса увидит камеры, '
                  'как будто вы в заведении. Адрес KeenDNS можно вписать в «Адрес снаружи» у камеры.',
            ),
            Text('Пока телефон в Wi-Fi заведения, камеры открываются в кассе сами — настраивать ничего не нужно.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
          ],
        ),
      ),
    );
  }
}
