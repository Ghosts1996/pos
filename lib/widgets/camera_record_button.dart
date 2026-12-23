import 'dart:async';

import 'package:flutter/material.dart';
import '../services/camera_onvif.dart';
import '../build_info.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_scope.dart';
import '../theme/app_colors.dart';
import '../utils/camera_links.dart';
import 'camera_float.dart';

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

  static String? _subTenant;

  static Stream<List<VenueCamera>> _stream() {
    // Точка сети сменилась на кассе — камеры другой точки, подписка заново.
    if (_sub != null && _subTenant != AppScope.tenantId) {
      _sub!.cancel();
      _sub = null;
      _last = null;
    }
    _subTenant = AppScope.tenantId;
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
        return Row(mainAxisSize: MainAxisSize.min, children: [
          // Камера: окно прямо в кассе — запись этого момента (если камера её
          // отдаёт) или эфир с подсказкой, где запись.
          IconButton(
            key: const ValueKey('cam-watch'),
            tooltip: 'Смотреть камеру в кассе',
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.videocam_outlined, color: AppColors.primary),
            onPressed: () async {
              final cam = cams.length == 1 ? cams.first : await _pick(context, cams, watch: true);
              if (cam != null && context.mounted) watch(context, cam, at);
            },
          ),
          // Часы: точное время события и ссылка на запись для VLC.
          IconButton(
            key: const ValueKey('cam-time'),
            tooltip: 'Время события',
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.schedule, color: AppColors.textMuted),
            onPressed: () async {
              final cam = cams.length == 1 ? cams.first : await _pick(context, cams, watch: false);
              if (cam != null && context.mounted) await open(context, cam, at);
            },
          ),
        ]);
      },
    );
  }

  /// Какую камеру смотреть: одна — сразу она, несколько — спросить.
  static Future<VenueCamera?> pickForWatch(BuildContext context, List<VenueCamera> cams) async {
    if (cams.isEmpty) return null;
    if (cams.length == 1) return cams.first;
    return _pick(context, cams, watch: true);
  }

  static Future<VenueCamera?> _pick(BuildContext context, List<VenueCamera> cams, {required bool watch}) {
    return showModalBottomSheet<VenueCamera>(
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
              subtitle: Text(watch
                  ? (c.hasLive ? 'Смотреть в окне кассы' : 'Нет ссылки на видео — покажем время')
                  : (c.hasLink ? 'Время и ссылка на запись' : 'Показать точное время')),
              onTap: () => Navigator.pop(ctx, c),
            ),
        ],
      ),
    );
  }

  /// Окно камеры в кассе. Нет видео ни в сети, ни снаружи — время события.
  static void watch(BuildContext context, VenueCamera cam, DateTime at) {
    if (!cam.hasLive && CameraFloat.playable(cam, at).liveUrl.isEmpty) {
      open(context, cam, at, launch: false);
      return;
    }
    CameraFloat.show(context, cam, at: at);
  }

  static String _time(DateTime t) {
    final l = t.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(l.day)}.${two(l.month)}.${l.year} ${two(l.hour)}:${two(l.minute)}:${two(l.second)}';
  }

  static Future<void> open(BuildContext context, VenueCamera cam, DateTime at, {bool launch = false}) async {
    final url = cameraRecordUrl(cam.pattern, at);
    if (launch && url.isNotEmpty) {
      try {
        // Логин и пароль камеры с этого устройства — чтобы VLC не спрашивал
        // их каждый раз (на экран и на сервер они не попадают).
        final full = kSaasMode ? await CameraSecrets.authorize(url) : url;
        if (await launchUrl(Uri.parse(full), mode: LaunchMode.externalApplication)) return;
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
                ? 'Запись этого момента — в ${cameraVendorApp(cam).isEmpty ? 'программе камеры или регистратора' : cameraVendorApp(cam)}: откройте архив на это время.'
                : 'Ссылка на запись с 7 секунд до события (для VLC или программы регистратора):',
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
          if (url.isNotEmpty)
            TextButton(
              onPressed: () async {
                Navigator.pop(ctx);
                try {
                  final l = kSaasMode ? await CameraSecrets.authorize(url) : url;
                  await launchUrl(Uri.parse(l), mode: LaunchMode.externalApplication);
                } catch (_) {}
              },
              child: const Text('Открыть в VLC'),
            ),
          if (kSaasMode && (cam.hasLive || url.isNotEmpty))
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                CameraFloat.show(context, cam, at: at);
              },
              child: const Text('Смотреть в кассе'),
            ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно')),
        ],
      ),
    );
  }
}
