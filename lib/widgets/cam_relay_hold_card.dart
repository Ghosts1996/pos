import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../services/background_reliability.dart';
import '../services/cam_relay.dart';
import '../services/hall_watch_service.dart';
import '../theme/app_colors.dart';

/// «Это устройство передаёт камеры» (Android и Windows, SaaS): устройство с кассой,
/// который лежит в Wi-Fi заведения, отдаёт камеры другим кассам и при
/// заблокированном экране. Включает две вещи: процессор и Wi-Fi не засыпают
/// (служба кассы) и касса без ограничений батареи (системный экран).
class CamRelayHoldCard extends StatefulWidget {
  final String title;
  const CamRelayHoldCard({super.key, this.title = 'Это устройство передаёт камеры'});

  static bool Function() supported = () =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.windows);
  static bool get _android => defaultTargetPlatform == TargetPlatform.android;

  @override
  State<CamRelayHoldCard> createState() => _CamRelayHoldCardState();
}

class _CamRelayHoldCardState extends State<CamRelayHoldCard> {
  bool? _on;
  bool _restricted = false;
  List<({String device, bool hold, DateTime at, String last})> _relays = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final on = await CamRelay.holdOn();
    final r = CamRelayHoldCard._android ? await BackgroundReliability.isRestricted() : false;
    final list = await CamRelay.relays();
    if (mounted)
      setState(() {
        _on = on;
        _restricted = r;
        _relays = list;
      });
  }

  Future<void> _set(bool v) async {
    setState(() => _on = v);
    await CamRelay.setHold(v);
    if (CamRelayHoldCard._android) {
      // Служба кассы перезапускается с новыми настройками.
      await HallWatchService.instance.stop();
      await HallWatchService.instance.start();
      if (v && await BackgroundReliability.isRestricted()) await BackgroundReliability.openSettings();
    }
    await _load();
  }

  static String _ago(DateTime at) {
    final m = DateTime.fromMillisecondsSinceEpoch(CamRelay.nowMs()).difference(at).inMinutes;
    if (m < 3) return 'на связи';
    if (m < 60) return '$m мин назад';
    final h = m ~/ 60;
    return h < 48 ? '$h ч назад' : 'давно';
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
            title: Text(widget.title),
            subtitle: Text(
                'Включите на устройствах, которые остаются в Wi-Fi заведения (телефон, планшет, компьютер с кассой). '
                'Тогда камеры можно смотреть с любой кассы из дома и с мобильной связи. Можно включить на нескольких: '
                'если одно уснёт или пропадёт, камеру передаст другое. '
                '${CamRelayHoldCard._android ? 'Телефон лучше держать на зарядке.' : 'Касса на компьютере должна быть открыта.'}',
                style: muted),
          ),
          if (_relays.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Устройства заведения',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: AppColors.textMuted)),
                for (final r in _relays.take(6))
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(children: [
                      Icon(Icons.circle,
                          size: 9,
                          color: DateTime.fromMillisecondsSinceEpoch(CamRelay.nowMs()).difference(r.at).inMinutes < 3
                              ? AppColors.success
                              : AppColors.textMuted),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text('${r.device}${r.hold ? ' · передаёт' : ' · запасное'}',
                              style: muted, maxLines: 2, overflow: TextOverflow.ellipsis)),
                      Text(_ago(r.at), style: muted),
                    ]),
                  ),
                for (final r in _relays.take(6))
                  if (r.last.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, left: 17),
                      child: Text('${r.device.split(' · ').last}: ${r.last}', style: muted.copyWith(fontSize: 12)),
                    ),
              ]),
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
