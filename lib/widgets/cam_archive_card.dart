import 'dart:async';

import 'package:flutter/material.dart';

import '../services/cam_archive/archive_client.dart';
import '../services/cam_archive/cam_archive.dart';
import '../services/cam_relay.dart';
import '../services/hall_watch_service.dart';
import '../theme/app_colors.dart';
import '../utils/adaptive.dart';
import 'cam_relay_hold_card.dart';

/// «Записывать камеры» — в память этого устройства, по кругу. По умолчанию
/// выключено: память у телефона своя, решает хозяин.
class CamArchiveCard extends StatefulWidget {
  const CamArchiveCard({super.key});

  /// Тесты: вместо перезапуска службы и записи.
  static Future<void> Function({required bool wipe})? debugApply;

  @override
  State<CamArchiveCard> createState() => _CamArchiveCardState();
}

class _CamArchiveCardState extends State<CamArchiveCard> {
  CamArchiveConfig? _c;
  List<CamRecorder> _all = const [];
  CamRecorder? _mine;
  bool _busy = false;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _load();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) => _look());
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final c = await CamArchiveConfig.load();
    if (mounted) setState(() => _c = c);
    await _look();
  }

  Future<void> _look() async {
    try {
      final all = await ArchiveClient.recorders();
      final id = 'rec_${await CamRelay.myId()}';
      if (!mounted) return;
      setState(() {
        _mine = all.where((r) => r.id == id).firstOrNull;
        _all = [for (final r in all) if (r.id != id) r];
      });
    } catch (_) {}
  }

  Future<void> _set(CamArchiveConfig c, {bool wipe = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _c = c;
    });
    await c.save();
    final dbg = CamArchiveCard.debugApply;
    if (dbg != null) {
      await dbg(wipe: wipe);
    } else if (isWindowsApp) {
      await CamArchive.instance.stop();
      if (wipe) await CamArchive.wipe();
      await CamArchive.instance.start();
    } else {
      // Пишет служба кассы: перезапускаем её с новой настройкой.
      await HallWatchService.instance.stop();
      if (wipe) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
        await CamArchive.wipe();
      }
      await HallWatchService.instance.start();
    }
    if (!c.on || wipe) await CamArchive.forget();
    if (!mounted) return;
    setState(() => _busy = false);
    await Future<void>.delayed(const Duration(seconds: 2));
    await _look();
  }

  Future<void> _turn(bool on) async {
    final c = _c!;
    if (on) return _set(CamArchiveConfig(on: true, days: c.days, gb: c.gb));
    final kept = (_mine?.used ?? 0) > 0;
    final wipe = !kept
        ? true
        : await showDialog<bool>(
            context: context,
            builder: (x) => AlertDialog(
              scrollable: true,
              title: const Text('Выключить запись?'),
              content: Text('На устройстве записано ${size(_mine!.used)}. Стереть записи, чтобы освободить память?'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(x), child: const Text('Отмена')),
                TextButton(onPressed: () => Navigator.pop(x, false), child: const Text('Оставить')),
                FilledButton(onPressed: () => Navigator.pop(x, true), child: const Text('Стереть')),
              ],
            ),
          );
    if (wipe == null || !mounted) return;
    await _set(CamArchiveConfig(on: false, days: c.days, gb: c.gb), wipe: wipe);
  }

  static String size(int b) => b >= 1 << 30
      ? '${(b / (1 << 30)).toStringAsFixed(1).replaceAll('.', ',')} ГБ'
      : '${(b / (1 << 20)).round()} МБ';

  static String _days(double d) {
    if (d < 1) return 'меньше суток';
    final n = d.floor(), t = n % 10, h = n % 100;
    return '$n ${t == 1 && h != 11 ? 'сутки' : 'суток'}';
  }

  static String _when(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => '$v'.padLeft(2, '0');
    return '${two(t.day)}.${two(t.month)} ${two(t.hour)}:${two(t.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    if (!CamRelayHoldCard.supported() || c == null) return const SizedBox.shrink();
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.35);
    final now = CamRelay.nowMs(), m = _mine;
    final live = m != null && now - m.at.millisecondsSinceEpoch < 3 * 60000;
    final fits = m?.fits;
    Widget row(String k, String v, {Color? color}) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(child: Text(k, style: muted)),
            const SizedBox(width: 12),
            Flexible(child: Text(v, textAlign: TextAlign.right, style: muted.copyWith(color: color ?? AppColors.textPrimary))),
          ]),
        );
    Widget pick(String title, List<int> of, int cur, String unit, void Function(int) set) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: muted),
            const SizedBox(height: 6),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final v in of)
                ChoiceChip(
                  key: ValueKey('arc-$unit-$v'),
                  label: Text('$v $unit'),
                  selected: v == cur,
                  onSelected: _busy ? null : (_) => v == cur ? null : set(v),
                ),
            ]),
          ]),
        );
    return Card(
      key: const ValueKey('cam-archive'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 4, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          SwitchListTile(
            value: c.on,
            onChanged: _busy ? null : _turn,
            title: const Text('Записывать камеры'),
            subtitle: Text(
                'В память этого устройства. Старое стирается само, не меньше 1 ГБ всегда остаётся свободным. '
                'Нужно, чтобы смотреть моменты, даже если в камере нет карты памяти.',
                style: muted),
          ),
          if (c.on) ...[
            pick('Хранить', CamArchiveConfig.daysChoice, c.days, 'дн.', (v) => _set(CamArchiveConfig(on: true, days: v, gb: c.gb))),
            pick('Занимать не больше', CamArchiveConfig.gbChoice, c.gb, 'ГБ', (v) => _set(CamArchiveConfig(on: true, days: c.days, gb: v))),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (_busy || !live)
                  Text(_busy ? 'Применяем…' : 'Запускаем запись… Первые данные появятся через минуту.', style: muted)
                else ...[
                  row('Записано', size(m.used)),
                  if (m.free != null) row('Свободно на устройстве', size(m.free!), color: m.free! < CamArchive.reserveBytes * 2 ? AppColors.warning : null),
                  if (fits != null)
                    row('Места хватит', fits >= m.days ? 'на все ${m.days} дн.' : 'примерно на ${_days(fits)}', color: fits >= m.days ? null : AppColors.warning),
                  for (final x in m.cams)
                    row(x.host, x.note == 'пишется' ? (x.from > 0 ? 'пишется, есть с ${_when(x.from)}' : 'пишется') : x.note,
                        color: x.note == 'пишется' ? AppColors.success : AppColors.warning),
                  if (m.cams.isEmpty) Text('Камер в списке нет: добавьте их в «Камерах».', style: muted),
                  if (m.full)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text('На устройстве почти нет места — запись остановлена. Удалите лишние файлы, и она продолжится сама.',
                          style: muted.copyWith(color: AppColors.warning)),
                    ),
                ],
              ]),
            ),
          ],
          for (final r in _all)
            if (now - r.at.millisecondsSinceEpoch < 86400000)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                    '${r.device}: ${now - r.at.millisecondsSinceEpoch < 3 * 60000 ? 'пишет камеры' : 'не на связи'}, ${size(r.used)}',
                    style: muted),
              ),
        ]),
      ),
    );
  }
}
