import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../build_info.dart';
import '../services/camera_onvif.dart';
import '../theme/app_colors.dart';
import '../utils/camera_links.dart';
import 'camera_video.dart';

/// Источник кадров для онлайн-просмотра (тесты подменяют).
///
/// Zero-Video Footprint: касса берёт картинку прямо у камеры, регистратора
/// или облака заведения. Через серверы ZalPOS видео не идёт, на устройстве
/// кадры не сохраняются — только показываются, последний кадр держится в
/// памяти, пока открыт экран.
typedef CameraFrameSource = Stream<Uint8List> Function(String url, String kind);

/// MJPEG («multipart/x-mixed-replace»): вырезаем JPEG-кадры по маркерам
/// FFD8…FFD9. Снимок (jpeg): запрашиваем раз в секунду.
Stream<Uint8List> defaultCameraFrames(String url, String kind) {
  final out = StreamController<Uint8List>();
  final client = http.Client();
  var closed = false;
  Timer? poll;
  // Логин и пароль камеры — только из памяти этого устройства (SaaS).
  Map<String, String>? cred;
  Future<Map<String, String>?> creds() async =>
      cred ??= kSaasMode ? (await CameraSecrets.of(url) ?? const {}) : const {};
  Future<http.StreamedResponse> get() async {
    final c = await creds();
    return cameraAuthSend(client, Uri.parse(url), user: c?['user'] ?? '', password: c?['password'] ?? '');
  }

  Future<void> mjpeg() async {
    try {
      final resp = await get();
      if (resp.statusCode != 200) throw Exception('камера ответила ${resp.statusCode}');
      final buf = BytesBuilder(copy: false);
      var data = Uint8List(0);
      await for (final chunk in resp.stream) {
        if (closed) break;
        buf.add(chunk);
        data = buf.takeBytes();
        var start = _indexOf(data, 0xD8, 0);
        while (start >= 0) {
          final end = _indexOf(data, 0xD9, start + 2);
          if (end < 0) break;
          out.add(Uint8List.fromList(Uint8List.sublistView(data, start - 1, end + 1)));
          data = Uint8List.sublistView(data, end + 1);
          start = _indexOf(data, 0xD8, 0);
        }
        // Не копим больше 4 МБ мусора без кадра.
        if (data.length > 4 << 20) data = Uint8List(0);
        buf.add(data);
      }
      if (!closed) out.addError(Exception('поток камеры закончился'));
    } catch (e) {
      if (!closed) out.addError(e);
    }
  }

  Future<void> snapshot() async {
    try {
      final r = await http.Response.fromStream(await get()).timeout(const Duration(seconds: 8));
      if (r.statusCode == 401) throw Exception('камера просит логин и пароль — впишите их в окне камеры');
      if (r.statusCode != 200 || r.bodyBytes.length < 4) throw Exception('камера ответила ${r.statusCode}');
      if (!closed) out.add(r.bodyBytes);
    } catch (e) {
      if (!closed) out.addError(e);
    }
  }

  out.onListen = () {
    if (kind == 'jpeg') {
      snapshot();
      poll = Timer.periodic(const Duration(seconds: 1), (_) => snapshot());
    } else {
      mjpeg();
    }
  };
  out.onCancel = () {
    closed = true;
    poll?.cancel();
    client.close();
  };
  return out.stream;
}

/// Ищет маркер 0xFF,[marker] начиная с from; возвращает индекс байта marker.
int _indexOf(Uint8List d, int marker, int from) {
  for (var i = from < 1 ? 1 : from; i < d.length; i++) {
    if (d[i] == marker && d[i - 1] == 0xFF) return i;
  }
  return -1;
}

/// Окно онлайн-просмотра одной камеры: скелетон при загрузке, «LIVE •
/// В эфире», понятный экран «Нет связи с камерой» с «Повторить», пауза,
/// когда [active] = false (касса свёрнута или экран закрыт другим).
class CameraLiveView extends StatefulWidget {
  final VenueCamera camera;
  final bool active;
  final bool compact;
  final VoidCallback? onFullscreen;
  final Widget? overlay;

  const CameraLiveView(
      {super.key, required this.camera, this.active = true, this.compact = false, this.onFullscreen, this.overlay});

  static CameraFrameSource frames = defaultCameraFrames;

  @override
  State<CameraLiveView> createState() => _CameraLiveViewState();
}

class _CameraLiveViewState extends State<CameraLiveView> {
  StreamSubscription<Uint8List>? _sub;
  Uint8List? _frame;
  String? _error;
  Timer? _giveUp;
  bool _videoLive = false;

  /// RTSP (в сети заведения или снаружи) — играет сама касса.
  bool get _video => widget.camera.videoUrls.isNotEmpty;
  bool get _native => widget.camera.liveKind == 'mjpeg' || widget.camera.liveKind == 'jpeg';

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(CameraLiveView old) {
    super.didUpdateWidget(old);
    if (old.camera.liveUrl != widget.camera.liveUrl) {
      _stop();
      _frame = null;
      _error = null;
    }
    _sync();
  }

  void _sync() {
    final want = widget.active && !_video && _native && widget.camera.liveUrl.isNotEmpty;
    if (want && _sub == null && _error == null) _start();
    if (!want) _stop();
  }

  void _start() {
    _giveUp?.cancel();
    _giveUp = Timer(const Duration(seconds: 12), () {
      if (mounted && _frame == null) setState(() => _error = 'Камера не прислала картинку за 12 секунд');
      _stop();
    });
    _sub = CameraLiveView.frames(widget.camera.liveUrl, widget.camera.liveKind).listen((f) {
      _giveUp?.cancel();
      if (mounted) setState(() => _frame = f);
    }, onError: (Object e) {
      _stop();
      if (mounted) setState(() => _error = _human(e));
    });
  }

  void _stop() {
    _giveUp?.cancel();
    _sub?.cancel();
    _sub = null;
  }

  String _human(Object e) {
    final t = e.toString();
    if (t.contains('401') || t.contains('403')) return 'Камера просит логин — проверьте ссылку или токен';
    if (t.contains('404')) return 'По этой ссылке камеры нет — проверьте ссылку';
    return 'Нет связи с камерой — касса должна быть в той же сети, что камера';
  }

  void _retry() {
    setState(() {
      _error = null;
      _frame = null;
    });
    _sync();
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  Future<void> _openCloud() async {
    final ok = await launchUrl(Uri.parse(widget.camera.liveUrl), mode: LaunchMode.inAppBrowserView)
        .catchError((Object _) => false);
    if (!ok) {
      await launchUrl(Uri.parse(widget.camera.liveUrl), mode: LaunchMode.externalApplication)
          .catchError((Object _) => false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cam = widget.camera;
    Widget body;
    var live = false;
    if (!cam.hasLive) {
      body = _Message(
          icon: Icons.videocam_off_outlined,
          text: 'У камеры нет ссылки онлайн-просмотра',
          hint: 'Добавьте её в настройках камеры');
    } else if (_video) {
      live = widget.active && _videoLive;
      body = CameraVideo(
        urls: cam.videoUrls,
        vendor: cam.vendor,
        active: widget.active,
        onPlaying: (v) {
          if (mounted && v != _videoLive) setState(() => _videoLive = v);
        },
      );
    } else if (!_native) {
      body = _Message(
        icon: Icons.live_tv_outlined,
        text: cam.liveKind == 'hls' ? 'Трансляция идёт в плеере облака' : 'Плеер облака',
        hint: 'Видео — прямо из облака заведения, без серверов ZalPOS',
        action:
            FilledButton.icon(onPressed: _openCloud, icon: const Icon(Icons.play_arrow), label: const Text('Смотреть')),
      );
    } else if (_error != null) {
      body = _Message(
        icon: Icons.portable_wifi_off,
        text: 'Нет связи с камерой',
        hint: _error!,
        action: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white54)),
          onPressed: _retry,
          icon: const Icon(Icons.refresh),
          label: const Text('Повторить'),
        ),
      );
    } else if (!widget.active && _frame == null) {
      body = const _Message(
          icon: Icons.pause_circle_outline, text: 'Пауза', hint: 'Просмотр продолжится, когда вернётесь');
    } else if (_frame == null) {
      body = const _Skeleton();
    } else {
      live = widget.active;
      body = Image.memory(_frame!,
          gaplessPlayback: true,
          fit: BoxFit.contain,
          width: double.infinity,
          height: double.infinity,
          errorBuilder: (_, __, ___) => const _Message(icon: Icons.broken_image_outlined, text: 'Кадр не прочитался'));
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.compact ? 12 : 16),
      child: ColoredBox(
        color: const Color(0xFF111111),
        child: Stack(fit: StackFit.expand, children: [
          body,
          Positioned(
            left: 10,
            top: 10,
            right: 56,
            child: Row(children: [
              if (live)
                Flexible(
                    child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: _LivePill(short: widget.compact)))
              else if (!_video && _native && cam.hasLive && _error == null)
                Flexible(
                    child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: _WaitPill(short: widget.compact))),
              const SizedBox(width: 8),
              Flexible(
                child: Text(cam.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        shadows: [Shadow(blurRadius: 4)])),
              ),
            ]),
          ),
          if (widget.onFullscreen != null)
            Positioned(
              right: 4,
              top: 4,
              child: IconButton(
                tooltip: 'На весь экран',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                onPressed: widget.onFullscreen,
                icon: const Icon(Icons.fullscreen, color: Colors.white),
              ),
            ),
          if (widget.overlay != null) Positioned(left: 0, right: 0, bottom: 0, child: widget.overlay!),
        ]),
      ),
    );
  }
}

class _LivePill extends StatelessWidget {
  final bool short;
  const _LivePill({this.short = false});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: const Color(0xFFB3261E), borderRadius: BorderRadius.circular(20)),
        child: Text(short ? 'LIVE' : 'LIVE • В эфире',
            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: .3)),
      );
}

class _WaitPill extends StatelessWidget {
  final bool short;
  const _WaitPill({this.short = false});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(20)),
        child: Text(short ? '…' : 'Подключаемся…', style: const TextStyle(color: Colors.white70, fontSize: 11)),
      );
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String text;
  final String hint;
  final Widget? action;
  const _Message({required this.icon, required this.text, this.hint = '', this.action});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 44),
        child: ClipRect(
            child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, color: AppColors.brass, size: 30),
              const SizedBox(height: 8),
              Text(text,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              if (hint.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(hint,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 12.5, height: 1.3)),
              ],
              if (action != null) ...[const SizedBox(height: 10), action!],
            ]),
          ),
        )),
      );
}

/// Скелетон, пока камера не прислала первый кадр.
class _Skeleton extends StatefulWidget {
  const _Skeleton();
  @override
  State<_Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<_Skeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400))
    ..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _c,
        builder: (_, __) => DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment(-1 + 2 * _c.value - .6, 0),
              end: Alignment(-1 + 2 * _c.value + .6, 0),
              colors: const [Color(0xFF1A1A1A), Color(0xFF2A2622), Color(0xFF1A1A1A)],
            ),
          ),
          child: const Center(child: Icon(Icons.videocam_outlined, color: Colors.white24, size: 36)),
        ),
      );
}
