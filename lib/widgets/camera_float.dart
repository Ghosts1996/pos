import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../build_info.dart';
import '../services/printers/lan_scan.dart' show isPrivateLan;
import '../services/camera_app_launcher.dart';
import '../theme/app_colors.dart';
import '../utils/camera_links.dart';
import 'archive_moment_view.dart';
import 'camera_live_view.dart';
import 'tapo_moment_view.dart';

/// Окно камеры поверх кассы (только SaaS): можно двигать пальцем,
/// растягивать за уголок, свернуть в кнопку, развернуть на весь экран и
/// закрыть. Окно живёт поверх всех экранов кассы — сотрудник продолжает
/// работать, пока смотрит камеру. Одновременно открыто одно окно.
///
/// [at] — момент события из журнала: если у камеры есть ссылка на запись
/// (Hikvision, Dahua…), окно играет запись с 7 секунд до события; если
/// записи в кассе нет (Tapo, Xiaomi…), показывает эфир и время события.
class CameraFloat {
  CameraFloat._();
  static OverlayEntry? _entry;
  static final _key = GlobalKey<_FloatWindowState>();

  static bool get isOpen => _entry != null;

  static void show(BuildContext context, VenueCamera camera, {DateTime? at}) {
    // Ссылка «Момент» из бота открывает окно от самого Overlay навигатора
    // (MomentLinks): у него нет Overlay выше — берём его же.
    var overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null && context is StatefulElement && context.state is OverlayState) {
      overlay = context.state as OverlayState;
    }
    if (overlay == null) return;
    close();
    _entry = OverlayEntry(builder: (_) => _FloatWindow(key: _key, camera: camera, at: at, onClose: close));
    overlay.insert(_entry!);
  }

  static void close() {
    _entry?.remove();
    _entry = null;
  }

  /// Камера для окна: эфир или запись момента [at] (адрес в сети заведения
  /// и, если вписан, такой же адрес снаружи).
  static VenueCamera playable(VenueCamera c, DateTime? at) {
    if (at == null || c.pattern.isEmpty) return c;
    final rec = cameraRecordUrl(c.pattern, at);
    if (rec.isEmpty || liveKindOf(rec) != 'rtsp') return c;
    return VenueCamera(c.name, c.pattern,
        provider: c.provider,
        liveUrl: rec,
        liveKind: 'rtsp',
        remoteUrl: c.remoteUrl.isEmpty ? '' : cameraRemoteTwin(rec, c.remoteUrl),
        vendor: c.vendor,
        bindKind: c.bindKind,
        bindId: c.bindId,
        bindName: c.bindName);
  }
}

enum _Mode { window, full, mini }

class _FloatWindow extends StatefulWidget {
  final VenueCamera camera;
  final DateTime? at;
  final VoidCallback onClose;
  const _FloatWindow({super.key, required this.camera, required this.onClose, this.at});

  @override
  State<_FloatWindow> createState() => _FloatWindowState();
}

class _FloatWindowState extends State<_FloatWindow> with WidgetsBindingObserver {
  _Mode _mode = _Mode.window;
  Offset? _pos;
  double? _width;
  bool _appActive = true;
  String? _tapoNote;

  /// Событие с камеры Tapo без ссылки на запись — касса скачает момент сама.
  bool get _tapoMoment => widget.at != null && isTapoCamera(widget.camera) && CameraFloat.playable(widget.camera, widget.at).liveUrl == widget.camera.liveUrl;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final a = state == AppLifecycleState.resumed;
    if (a != _appActive) setState(() => _appActive = a);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
  String get _atText {
    final t = widget.at!.toLocal();
    return '${_two(t.day)}.${_two(t.month)} ${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final size = mq.size;
    final pad = mq.padding;
    final cam = CameraFloat.playable(widget.camera, widget.at);
    final recording = widget.at != null && cam.liveUrl != widget.camera.liveUrl;

    if (_mode == _Mode.full) {
      return Positioned.fill(
        child: Material(
          color: Colors.black,
          child: SafeArea(
            child: Column(children: [
              _header(cam, recording, full: true),
              Expanded(child: _video(cam, compact: false)),
              if (widget.at != null) _momentBar(recording),
            ]),
          ),
        ),
      );
    }

    if (_mode == _Mode.mini) {
      const w = 168.0, h = 52.0;
      final p = _clamp(_pos ?? Offset(size.width - w - 12, size.height - h - pad.bottom - 96), const Size(w, h), size, pad);
      return Positioned(
        left: p.dx,
        top: p.dy,
        child: GestureDetector(
          onPanUpdate: (d) => setState(() => _pos = _clamp(p + d.delta, const Size(w, h), size, pad)),
          onTap: () => setState(() => _mode = _Mode.window),
          child: Material(
            key: const ValueKey('cam-float-mini'),
            color: const Color(0xFF1E1A16),
            elevation: 8,
            borderRadius: BorderRadius.circular(26),
            child: SizedBox(
              width: w,
              height: h,
              child: Row(children: [
                const SizedBox(width: 14),
                Icon(Icons.videocam, color: AppColors.brass, size: 22),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(widget.camera.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                ),
                IconButton(
                  tooltip: 'Закрыть',
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close, color: Colors.white70, size: 20),
                ),
              ]),
            ),
          ),
        ),
      );
    }

    final maxW = size.width - 16;
    final w = (_width ?? math.min(360.0, maxW)).clamp(200.0, math.max(200.0, maxW)).toDouble();
    final extra = widget.at != null ? 44.0 : 0.0;
    final h = w * 9 / 16 + 44 + extra;
    final p = _clamp(_pos ?? Offset(size.width - w - 8, pad.top + 72), Size(w, h), size, pad);
    return Positioned(
      left: p.dx,
      top: p.dy,
      child: Material(
        key: const ValueKey('cam-float'),
        color: const Color(0xFF15120F),
        elevation: 12,
        shadowColor: Colors.black,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: w,
          height: h,
          child: Stack(children: [
            Column(children: [
              GestureDetector(
                onPanUpdate: (d) => setState(() => _pos = _clamp(p + d.delta, Size(w, h), size, pad)),
                child: _header(cam, recording, full: false),
              ),
              Expanded(child: _video(cam, compact: true)),
              if (widget.at != null) _momentBar(recording),
            ]),
            // Уголок: потянуть — окно больше или меньше.
            Positioned(
              right: 0,
              bottom: 0,
              child: GestureDetector(
                key: const ValueKey('cam-float-resize'),
                behavior: HitTestBehavior.opaque,
                onPanUpdate: (d) => setState(() => _width = ((_width ?? w) + d.delta.dx).clamp(200.0, math.max(200.0, maxW)).toDouble()),
                child: Container(
                  width: 32,
                  height: 32,
                  alignment: Alignment.bottomRight,
                  padding: const EdgeInsets.all(5),
                  child: const Icon(Icons.open_in_full, size: 15, color: Colors.white54),
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Offset _clamp(Offset o, Size box, Size screen, EdgeInsets pad) {
    final maxX = math.max(4.0, screen.width - box.width - 4);
    final maxY = math.max(pad.top + 4, screen.height - box.height - pad.bottom - 4);
    return Offset(o.dx.clamp(4.0, maxX).toDouble(), o.dy.clamp(pad.top + 4, maxY).toDouble());
  }

  Widget _video(VenueCamera cam, {required bool compact}) {
    Widget live() => CameraLiveView(
          key: _liveKey,
          camera: cam,
          active: _appActive,
          compact: compact,
        );
    Widget usual() => _tapoMoment
          ? TapoMomentView(
              // Один и тот же виджет в окне и на весь экран — запись не качается заново.
              key: _tapoKey,
              camera: widget.camera,
              at: widget.at!,
              active: _appActive,
              compact: compact,
              live: live,
              onNote: (s) {
                if (mounted && s != _tapoNote) setState(() => _tapoNote = s);
              },
            )
          : live();
    // Устройство заведения пишет камеры в свою память — момент берём оттуда:
    // быстрее, чем с карты, и без пароля аккаунта камеры.
    final host = cam.videoUrls.map((u) => Uri.tryParse(u)?.host ?? '').where(isPrivateLan).firstOrNull;
    return Padding(
      padding: EdgeInsets.fromLTRB(compact ? 4 : 0, 0, compact ? 4 : 0, compact ? 4 : 0),
      child: widget.at != null && host != null && kSaasMode
          ? ArchiveMomentView(
              key: _arcKey,
              host: host,
              at: widget.at!,
              active: _appActive,
              orElse: usual,
              onNote: (s) {
                if (mounted) setState(() => _tapoNote = s.isEmpty ? null : s);
              },
            )
          : usual(),
    );
  }

  final _tapoKey = GlobalKey();
  final _arcKey = GlobalKey();
  // Одно и то же видео в окне и на весь экран: без второго подключения к камере.
  final _liveKey = GlobalKey();

  Widget _header(VenueCamera cam, bool recording, {required bool full}) => SizedBox(
        height: 44,
        child: Row(children: [
          const SizedBox(width: 10),
          Icon(recording || _tapoMoment ? Icons.history : Icons.videocam, color: AppColors.brass, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              recording || _tapoMoment ? '${widget.camera.name} · запись' : widget.camera.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14),
            ),
          ),
          _btn(Icons.remove, 'Свернуть', () => setState(() => _mode = _Mode.mini), 'cam-float-min'),
          _btn(full ? Icons.fullscreen_exit : Icons.fullscreen, full ? 'Обычное окно' : 'На весь экран',
              () => setState(() => _mode = full ? _Mode.window : _Mode.full), 'cam-float-full'),
          _btn(Icons.close, 'Закрыть', widget.onClose, 'cam-float-close'),
          const SizedBox(width: 2),
        ]),
      );

  Widget _btn(IconData icon, String tip, VoidCallback onTap, String key) => IconButton(
        key: ValueKey(key),
        tooltip: tip,
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
        onPressed: onTap,
        icon: Icon(icon, color: Colors.white, size: 20),
      );

  Widget _momentBar(bool recording) {
    final app = cameraVendorApp(widget.camera);
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      color: const Color(0xFF221D18),
      child: Row(children: [
        Icon(Icons.schedule, size: 16, color: AppColors.brass),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            _tapoNote != null
                ? _tapoNote!
                : recording
                ? 'Запись с $_atText (за ${CameraPreroll.current.inSeconds} с до события)'
                : 'Событие $_atText · сейчас эфир. Запись этого момента — ${app.isEmpty ? 'в программе камеры или регистратора' : 'в: $app'}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white70, fontSize: 12, height: 1.25),
          ),
        ),
        if (cameraOfficialApp(widget.camera.vendor) != null)
          TextButton(
            key: const ValueKey('cam-float-app'),
            onPressed: () => openCameraApp(cameraOfficialApp(widget.camera.vendor)!),
            child: Text(cameraOfficialApp(widget.camera.vendor)!.name, style: TextStyle(color: AppColors.brass, fontSize: 12)),
          ),
      ]),
    );
  }
}
