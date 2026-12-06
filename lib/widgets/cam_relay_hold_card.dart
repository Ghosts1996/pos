import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/background_reliability.dart';
import '../services/cam_relay.dart';
import '../services/hall_watch_service.dart';
import '../theme/app_colors.dart';

/// «Этот телефон передаёт камеры» (только Android, SaaS): телефон с кассой,
/// который лежит в Wi-Fi заведения, отдаёт камеры другим кассам и при
/// заблокированном экране. Включает две вещи: процессор и Wi-Fi не засыпают
/// (служба кассы) и касса без ограничений батареи (системный экран).
class CamRelayHoldCard extends StatefulWidget {
  const CamRelayHoldCard({super.key});

  static bool Function() supported = () => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  State<CamRelayHoldCard> createState() => _CamRelayHoldCardState();
}

class _CamRelayHoldCardState extends State<CamRelayHoldCard> {
  bool? _on;
  bool _restricted = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final on = await CamRelay.holdOn();
    final r = await BackgroundReliability.isRestricted();
    if (mounted) setState(() {
      _on = on;
      _restricted = r;
    });
  }

  Future<void> _set(bool v) async {
    setState(() => _on = v);
    await CamRelay.setHold(v);
    // Служба кассы перезапускается с новыми настройками.
    await HallWatchService.instance.stop();
    await HallWatchService.instance.start();
    if (v && await BackgroundReliability.isRestricted()) await BackgroundReliability.openSettings();
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    if (!CamRelayHoldCard.supported() || _on == null) return const SizedBox.shrink();
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35);
    return Card(
      key: const ValueKey('cam-relay-hold'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SwitchListTile(
            value: _on!,
            onChanged: _set,
            title: const Text('Этот телефон передаёт камеры'),
            subtitle: Text(
                'Включите на телефоне, который остаётся в Wi-Fi заведения. Тогда камеры можно смотреть с любой '
                'кассы из дома и с мобильной связи, даже когда экран этого телефона заблокирован. '
                'Лучше держать его на зарядке.',
                style: muted),
          ),
          if (_on! && _restricted)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(children: [
                Icon(Icons.battery_alert, color: AppColors.warning, size: 20),
                const SizedBox(width: 8),
                Expanded(
                    child: Text('Телефон усыпит кассу при блокировке. Разрешите работу без ограничений батареи.',
                        style: TextStyle(color: AppColors.warning, fontSize: 13))),
                TextButton(
                    onPressed: () async {
                      await BackgroundReliability.openSettings();
                      await _load();
                    },
                    child: const Text('Разрешить')),
              ]),
            ),
        ]),
      ),
    );
  }
}
