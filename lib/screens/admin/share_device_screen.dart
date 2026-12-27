import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;
import 'package:flutter/material.dart';

import '../../services/app_scope.dart';
import '../../services/device_name.dart';
import '../../services/print_hub.dart';
import '../../services/printer_service.dart';
import '../../services/printers/device_printers.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../widgets/cam_archive_card.dart';
import '../../widgets/cam_relay_hold_card.dart';
import 'integrations_settings_screen.dart';

/// «Раздача с этого устройства» (SaaS): моноблок или планшет, который всегда
/// в заведении, передаёт остальным кассам печать и камеры — тем, кто на
/// мобильной связи, в другой сети или без своего принтера.
class ShareDeviceScreen extends StatefulWidget {
  const ShareDeviceScreen({super.key});

  @override
  State<ShareDeviceScreen> createState() => _ShareDeviceScreenState();
}

class _ShareDeviceScreenState extends State<ShareDeviceScreen> {
  bool _busy = false;
  ({String label, DateTime at, bool live})? _hub;

  ReceiptPrinter? get _own => DevicePrinterPrefs.printer() ?? sharedReceiptPrinter;
  bool get _stations => [kitchenPrinterIp, barPrinterIp, hookahPrinterIp].any((x) => x.trim().isNotEmpty);

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  DeviceKind? _kind;
  String get _what {
    final t = DeviceName.title(_kind, DeviceName.os);
    return t[0].toLowerCase() + t.substring(1);
  }

  Future<void> _pickKind() async {
    final k = await showDialog<DeviceKind>(
      context: context,
      builder: (x) => SimpleDialog(title: const Text('Что это за устройство?'), children: [
        for (final k in DeviceName.choices)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(x, k),
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
            child: Row(children: [
              Expanded(child: Text(k.word)),
              if (k == _kind) Icon(Icons.check, size: 20, color: AppColors.accent),
            ]),
          ),
      ]),
    );
    if (k == null) return;
    if (mounted) setState(() => _kind = k);
    await DeviceName.choose(k);
    pickDevicePrinter(); // подпись раздачи печати — сразу новая
  }

  Future<void> _refresh() async {
    final kind = await DeviceName.kind();
    if (mounted) setState(() => _kind = kind);
    final h = await PrintHub.hub();
    if (mounted) setState(() => _hub = h);
  }

  Future<void> _setPrint(bool on) async {
    setState(() => _busy = true);
    try {
      if (on) {
        // Телефоны узнают, что печать можно отправлять через раздающую кассу.
        await AppScope.col('settings').doc('integrations').set({'printHub': true}, SetOptions(merge: true));
        printHubOn = true;
      }
      await DevicePrinterPrefs.save(type: DevicePrinterPrefs.type, name: DevicePrinterPrefs.name, hub: on);
      pickDevicePrinter();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await _refresh();
  }

  String get _printNote {
    if (_own != null) {
      return _stations
          ? 'Чеки выходят на принтере этой кассы, бегунки — на принтерах кухни и бара.'
          : 'Чеки и бегунки с других касс выходят на принтере этой кассы.';
    }
    return _stations
        ? 'Бегунки выходят на принтерах кухни и бара. Чекового принтера у этой кассы нет.'
        : 'Сначала подключите к этой кассе принтер.';
  }

  @override
  Widget build(BuildContext context) {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35);
    final can = _own != null || _stations, on = DevicePrinterPrefs.hub && can;
    final hub = _hub;
    return Scaffold(
      appBar: AppBar(title: const Text('Раздача с этого устройства')),
      body: CenteredBody(
        maxWidth: Breakpoints.form,
        child: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 32), children: [
          Text(
            'Включите на устройстве, которое всегда в заведении и всегда включено: моноблок, компьютер, планшет или телефон. '
            'Остальные кассы смогут печатать и смотреть камеры, даже когда они на мобильной связи.',
            style: TextStyle(color: AppColors.textMuted, height: 1.45),
          ),
          const SizedBox(height: 10),
          Row(children: [
            Icon(
                switch (_kind) {
                  DeviceKind.phone => Icons.smartphone,
                  DeviceKind.tablet => Icons.tablet_android,
                  DeviceKind.mono => Icons.point_of_sale,
                  _ => Icons.computer,
                },
                size: 20,
                color: AppColors.accent),
            const SizedBox(width: 10),
            Expanded(child: Text('Это ${_what}')),
            TextButton(key: const Key('share-kind'), onPressed: _pickKind, child: const Text('Изменить')),
          ]),
          const SizedBox(height: 10),
          Card(
            key: const Key('share-print'),
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 10),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SwitchListTile(
                  value: on,
                  onChanged: _busy || !can ? null : _setPrint,
                  title: const Text('Раздавать печать'),
                  subtitle: Text(_printNote, style: muted),
                ),
                if (!can)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                    child: OutlinedButton(
                      onPressed: () async {
                        await Navigator.of(context)
                            .push(MaterialPageRoute<void>(builder: (_) => const IntegrationsSettingsScreen()));
                        if (mounted) setState(() {});
                      },
                      child: const Text('Подключить принтер'),
                    ),
                  ),
                if (hub != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 2, 16, 4),
                    child: Text(
                      hub.live ? 'Сейчас печать раздаёт: ${hub.label}' : 'Печать раздавало устройство «${hub.label}», но сейчас оно не на связи',
                      style: TextStyle(fontSize: 13, color: hub.live ? AppColors.success : AppColors.warning),
                    ),
                  ),
              ]),
            ),
          ),
          const CamRelayHoldCard(),
          const CamArchiveCard(),
          const SizedBox(height: 6),
          Text(
            isWindowsApp
                ? 'ZalPOS должен быть открыт — можно свёрнутым. Пока касса работает, компьютер сам не засыпает.'
                : 'Держите ${switch (_kind) { DeviceKind.phone => 'телефон', DeviceKind.tablet => 'планшет', DeviceKind.mono => 'моноблок', _ => 'устройство' }} на зарядке и в Wi-Fi заведения.',
            style: muted,
          ),
        ]),
      ),
    );
  }
}
