import 'dart:async';

import 'package:flutter/material.dart';
import '../services/camera_onvif.dart';
import '../build_info.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_scope.dart';
import '../theme/app_colors.dart';
import '../utils/camera_links.dart';

/// SaaS: «Запись с камеры» у события журнала кассы. Камеры владелец
/// вписывает в кабинете («Команда» → «Подозрительные действия») или на кассе (Админ → «Камеры»), касса
/// получает только названия и шаблоны ссылок (meta/cameras). Ссылка
/// открывается в программе, которая на этом устройстве умеет rtsp/http
/// (VLC, приложение регистратора, браузер); не открылась — показываем её и
/// время, чтобы найти запись вручную. Видео в облако не уходит.
class CameraRecordButton extends StatelessWidget {
  final DateTime at;
  const CameraRecordButton({super.key, required this.at});

  static final _cameras = StreamController<List<VenueCamera>>.broadcast();
  static List<VenueCamera>? _last;
  static StreamSubscription<dynamic>? _sub;

  static Stream<List<VenueCamera>> _stream() {
    _sub ??= AppScope.col('meta').doc('cameras').snapshots().listen(
          (s) => _cameras.add(_last = VenueCamera.fromDoc(s.data())),
          onError: (Object _) => _cameras.add(_last = const []),
        );
    return _cameras.stream;
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<VenueCamera>>(
      stream: _stream(),
      initialData: _last,
      builder: (context, snap) {
        final cams = snap.data ?? const <VenueCamera>[];
        if (cams.isEmpty) return const SizedBox.shrink();
        return IconButton(
          tooltip: 'Смотреть момент (−7 с)',
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.videocam_outlined, color: AppColors.primary),
          onPressed: () => cams.length == 1 ? open(context, cams.first, at) : _pick(context, cams),
        );
      },
    );
  }

  Future<void> _pick(BuildContext context, List<VenueCamera> cams) async {
    final cam = await showModalBottomSheet<VenueCamera>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Какая камера?', style: TextStyle(fontWeight: FontWeight.w700))),
          for (final c in cams)
            ListTile(
              leading: const Icon(Icons.videocam_outlined),
              title: Text(c.name),
              subtitle: Text(c.hasLink ? 'Открыть запись этой минуты' : 'Показать точное время'),
              onTap: () => Navigator.pop(ctx, c),
            ),
        ],
      ),
    );
    if (cam != null && context.mounted) await open(context, cam, at);
  }

  static String _time(DateTime t) {
    final l = t.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(l.day)}.${two(l.month)}.${l.year} ${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
  }

  static Future<void> open(BuildContext context, VenueCamera cam, DateTime at) async {
    final url = cameraRecordUrl(cam.pattern, at);
    if (url.isNotEmpty) {
      try {
        // Логин и пароль камеры с этого устройства — чтобы VLC не спрашивал
        // их каждый раз (на экран и на сервер они не попадают).
        final launch = kSaasMode ? await CameraSecrets.authorize(url) : url;
        if (await launchUrl(Uri.parse(launch), mode: LaunchMode.externalApplication)) return;
      } catch (_) {
        // Нет программы для такой ссылки — покажем её ниже.
      }
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(cam.name),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Событие: ${_time(at)}', style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Text(
            url.isEmpty
                ? 'Откройте архив этой камеры в программе регистратора на это время — с минуты до события.'
                : 'На этом устройстве нет программы для видео. Установите VLC или приложение регистратора и откройте ссылку:',
            style: TextStyle(color: AppColors.textMuted, fontSize: 13),
          ),
          if (url.isNotEmpty) ...[
            const SizedBox(height: 8),
            SelectableText(url, style: const TextStyle(fontSize: 12.5)),
          ],
        ]),
        actions: [
          if (url.isNotEmpty)
            TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: url));
                Navigator.pop(ctx);
              },
              child: const Text('Скопировать ссылку'),
            ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно')),
        ],
      ),
    );
  }
}
