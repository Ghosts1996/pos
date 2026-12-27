import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:video_player/video_player.dart';

import '../data/server_clock.dart';
import '../services/camera_onvif.dart';
import '../services/tapo/tapo_client.dart';
import '../services/tapo/tapo_recording.dart';
import '../services/tapo/tapo_ts.dart';
import '../theme/app_colors.dart';
import '../utils/camera_links.dart';

/// Камера Tapo без регистратора? Узнаём по марке или по ссылке эфира
/// `rtsp://…:554/stream1|stream2` (так её подставляет ONVIF Tapo).
/// Камера Tapo — по марке камеры. Ссылка «:554/stream1» бывает у многих
/// марок (23.12.2026: другие камеры заведения просили пароль и приложение
/// Tapo), поэтому по ссылке узнаём только камеру без марки.
bool isTapoCamera(VenueCamera c) {
  final v = c.vendor.trim().toLowerCase();
  if (v.isNotEmpty) return v == 'tapo';
  return RegExp(r':554/stream[12](\b|$)').hasMatch(c.liveUrl);
}

/// Адрес Tapo в сети заведения (для скачивания записи) или ''.
String tapoHostOf(VenueCamera c) {
  for (final raw in [c.liveUrl, c.remoteUrl]) {
    final u = Uri.tryParse(raw.trim());
    if (u != null && u.host.isNotEmpty && isLanCameraHost(u.host)) return u.host;
  }
  return '';
}

/// Запись момента события с карты памяти Tapo прямо в окне кассы (только SaaS).
///
/// Касса сама входит в камеру паролем аккаунта Tapo (хранится только на этом
/// устройстве), находит запись на это время и скачивает отрезок «за 7 секунд
/// до события … минута после» во временную папку. Видео не уходит на серверы
/// ZalPOS. Не вышло — понятная причина и кнопка «Смотреть эфир» ([live]).
class TapoMomentView extends StatefulWidget {
  final VenueCamera camera;
  final DateTime at;
  final bool active;
  final bool compact;

  /// Эфир камеры (если запись не нужна или не скачалась).
  final Widget Function() live;

  /// Подпись для полосы под видео окна («Запись с …», «Скачиваем…»).
  final ValueChanged<String>? onNote;

  const TapoMomentView({
    super.key,
    required this.camera,
    required this.at,
    required this.live,
    this.active = true,
    this.compact = true,
    this.onNote,
  });

  /// Тесты: вместо камеры — эта функция.
  static Future<TapoClip> Function({
    required String host,
    required String password,
    required DateTime at,
    required DateTime now,
    void Function(String status)? onStatus,
    String? method,
  })? debugFetch;

  /// Тесты: вместо «открыть в другом плеере».
  static Future<void> Function(File file)? debugOpenFile;

  /// Пароль, который попросили не запоминать: живёт, пока касса открыта.
  static final Map<String, String> _sessionPasswords = {};

  /// Тесты: вместо настоящего плеера — этот виджет.
  static Widget Function(File file)? debugClipPlayer;

  @override
  State<TapoMomentView> createState() => _TapoMomentViewState();
}

enum _St { checking, password, loading, playing, failed, live }

class _TapoMomentViewState extends State<TapoMomentView> {
  _St _st = _St.checking;
  String _status = '';
  String _error = '';
  bool _wrongPassword = false;
  TapoClip? _clip;
  VideoPlayerController? _c;
  final _pwd = TextEditingController();
  bool _show = false;
  bool _remember = true;
  bool _clipProblem = false;
  int _run = 0;

  String get _host => tapoHostOf(widget.camera);

  @override
  void initState() {
    super.initState();
    _begin();
  }

  @override
  void didUpdateWidget(TapoMomentView old) {
    super.didUpdateWidget(old);
    if (!widget.active) _c?.pause();
  }

  @override
  void dispose() {
    _run++;
    _c?.dispose();
    _pwd.dispose();
    super.dispose();
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
  static String _hms(DateTime t) => '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

  void _note(String s) {
    if (s.isNotEmpty) widget.onNote?.call(s);
  }

  Future<void> _begin() async {
    if (_host.isEmpty) {
      _fail('Запись скачивается из камеры в сети заведения — впишите её адрес в сети (например, 192.168.0.154) в «Камерах»');
      return;
    }
    final saved = await CameraSecrets.cloudOf(_host) ?? TapoMomentView._sessionPasswords[_host];
    if (!mounted) return;
    if (saved == null) {
      setState(() => _st = _St.password);
      _note('Запись момента: нужен пароль аккаунта Tapo');
      return;
    }
    await _fetch(saved);
  }

  void _fail(String text, {bool wrong = false, bool clip = false}) {
    if (!mounted) return;
    setState(() {
      _st = _St.failed;
      _error = text;
      _wrongPassword = wrong;
      _clipProblem = clip;
    });
    _note('Запись не скачалась — можно смотреть эфир');
  }

  Future<void> _fetch(String password, {String? method}) async {
    final run = ++_run;
    setState(() {
      _st = _St.loading;
      _status = 'Входим в камеру…';
    });
    _note('Скачиваем запись ${_hms(widget.at.toLocal())} из камеры…');
    try {
      final fetch = TapoMomentView.debugFetch ?? TapoRecording.fetch;
      final clip = await fetch(
        host: _host,
        password: password,
        at: widget.at,
        now: ServerClock.now() ?? DateTime.now(),
        onStatus: (s) {
          if (mounted && run == _run) setState(() => _status = s);
        },
        method: method,
      );
      if (!mounted || run != _run) return;
      if (_remember) {
        await CameraSecrets.saveCloud(_host, password);
      } else {
        TapoMomentView._sessionPasswords[_host] = password;
      }
      await _play(clip);
    } on TapoException catch (e) {
      if (!mounted || run != _run) return;
      final wrong = e.message.startsWith('Неверный пароль');
      if (wrong) {
        await CameraSecrets.saveCloud(_host, '');
        TapoMomentView._sessionPasswords.remove(_host);
      }
      _fail(e.message, wrong: wrong);
    } catch (e) {
      if (!mounted || run != _run) return;
      _fail('Камера не отдала запись: ${e.toString().split('\n').first}');
    }
  }

  static String _mb(int bytes) => bytes >= 1 << 20 ? '${(bytes / (1 << 20)).toStringAsFixed(1).replaceAll('.', ',')} МБ' : '${(bytes / 1024).ceil()} КБ';

  String get _clipNote {
    final c = _clip!;
    return 'Запись с ${_hms(c.start.toLocal())} · событие в ${_hms(widget.at.toLocal())} · ${c.seconds.round()} с, ${_mb(c.bytes)}';
  }

  Future<void> _play(TapoClip clip) async {
    _clip = clip;
    if (TapoMomentView.debugClipPlayer != null || kIsWeb) {
      setState(() => _st = _St.playing);
      _note(_clipNote);
      return;
    }
    // Сырой поток Tapo плеер Android иногда открывает «без картинки» —
    // сначала собираем чистый поток с одним видео (TsDoctor), не вышло — играем как есть.
    setState(() => _status = 'Готовим запись к показу…');
    TsReport? report;
    var file = clip.file;
    File? mp4;
    try {
      final r = await TsDoctor.repairFile(clip.file).timeout(const Duration(seconds: 30));
      report = r.report;
      if (r.fixed != null) file = r.fixed!;
      mp4 = r.mp4;
    } catch (_) {}
    if (report != null && report.codec == null) {
      _fail('Запись скачана (${_mb(clip.bytes)}), но в ней нет видео. ${report.summary}', clip: true);
      return;
    }
    final info = report == null ? '' : '\n${report.summary}';
    // Размер кадра плеер иногда узнаёт только после первых кадров —
    // запускаем и ждём картинку; нет — пробуем исходный файл.
    VideoPlayerController? c, spare;
    var opened = false;
    for (final f in {if (mp4 != null) mp4, file, clip.file}) {
      final x = VideoPlayerController.file(f);
      try {
        await x.initialize().timeout(const Duration(seconds: 15));
        await x.setVolume(0);
        opened = true;
      } catch (_) {
        await x.dispose();
        continue;
      }
      if (x.value.size.isEmpty) {
        try {
          await x.play();
          for (var i = 0; i < 30 && x.value.size.isEmpty && !x.value.hasError; i++) {
            await Future.delayed(const Duration(milliseconds: 250));
          }
          await x.pause();
        } catch (_) {}
      }
      if (!x.value.size.isEmpty) {
        c = x;
        break;
      }
      // Без размера кадра — запасной: часть плееров узнаёт его, только
      // когда видео уже на экране.
      if (spare == null) {
        spare = x;
      } else {
        await x.dispose();
      }
    }
    if (c != null && spare != null) {
      await spare.dispose();
    }
    c ??= spare;
    final noSize = c != null && c.value.size.isEmpty;
    if (c == null) {
      _fail(
          opened
              ? 'Запись скачана (${_mb(clip.bytes)}), но встроенный плеер не нашёл в ней картинку. Откройте в другом плеере (VLC) или скачайте другим способом.$info'
              : 'Запись скачана (${_mb(clip.bytes)}), но встроенный плеер её не открыл. Откройте в другом плеере (VLC) или скачайте другим способом.$info',
          clip: true);
      return;
    }
    if (c.value.duration < const Duration(seconds: 1) && clip.bytes < 64 << 10) {
      await c.dispose();
      _fail('Камера прислала почти пустую запись (${_mb(clip.bytes)}). Скачайте другим способом.', clip: true);
      return;
    }
    final ctl = c;
    if (noSize) {
      // Показываем как есть; через 10 с без картинки — понятная причина.
      Timer(const Duration(seconds: 10), () {
        if (mounted && _c == ctl && _st == _St.playing && ctl.value.size.isEmpty) {
          _fail('Запись скачана (${_mb(clip.bytes)}), но встроенный плеер не нашёл в ней картинку. Откройте в другом плеере (VLC) или скачайте другим способом.$info',
              clip: true);
        }
      });
    }
    ctl.addListener(() {
      final v = ctl.value;
      if (v.hasError && mounted && _c == ctl && _st == _St.playing) {
        _fail('Встроенный плеер не смог показать запись (${_mb(clip.bytes)}). Откройте в другом плеере (VLC).$info', clip: true);
      }
    });
    if (!mounted) {
      await ctl.dispose();
      return;
    }
    final old = _c;
    setState(() {
      _c = ctl;
      _st = _St.playing;
    });
    await old?.dispose();
    try {
      await ctl.seekTo(Duration.zero);
      if (widget.active) await ctl.play();
    } catch (_) {}
    _note(_clipNote);
  }

  Future<void> _openOutside() async {
    final f = _clip?.file;
    if (f == null) return;
    _c?.pause();
    try {
      final dbg = TapoMomentView.debugOpenFile;
      if (dbg != null) {
        await dbg(f);
        return;
      }
      final r = await OpenFilex.open(f.path, type: 'video/mp2t');
      if (r.type != ResultType.done && mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('Нет программы для видео. Установите VLC из магазина приложений и нажмите ещё раз.')));
      }
    } catch (_) {}
  }

  /// Скачать тем способом, которым ещё не пробовали.
  Future<void> _otherWay() async {
    final pwd = await CameraSecrets.cloudOf(_host) ?? TapoMomentView._sessionPasswords[_host];
    if (!mounted) return;
    if (pwd == null) {
      setState(() => _st = _St.password);
      return;
    }
    await _fetch(pwd, method: _clip?.method == 'playback' ? 'download' : 'playback');
  }

  void _toLive() {
    _run++;
    _c?.pause();
    setState(() => _st = _St.live);
    _note('Эфир камеры. Событие в ${_hms(widget.at.toLocal())}');
  }

  void _toMoment() {
    if (_clip != null && (_c != null || TapoMomentView.debugClipPlayer != null)) {
      setState(() => _st = _St.playing);
      _c?.play();
      _note(_clipNote);
      return;
    }
    setState(() => _st = _St.checking);
    _begin();
  }

  @override
  Widget build(BuildContext context) {
    switch (_st) {
      case _St.live:
        return Stack(children: [
          Positioned.fill(child: widget.live()),
          Positioned(top: 6, left: 6, child: _chip(Icons.history, 'Запись момента', _toMoment, 'tapo-to-moment')),
        ]);
      case _St.playing:
        return Stack(children: [
          Positioned.fill(child: _player()),
          Positioned(top: 6, left: 6, child: _chip(Icons.videocam, 'Эфир', _toLive, 'tapo-to-live')),
          Positioned(top: 6, right: 6, child: _chip(Icons.open_in_new, 'Другой плеер', _openOutside, 'tapo-open-outside')),
        ]);
      case _St.checking:
      case _St.loading:
        return _panel([
          const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70)),
          const SizedBox(height: 10),
          Text(_status.isEmpty ? 'Готовим запись…' : _status,
              key: const ValueKey('tapo-status'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 13)),
          const SizedBox(height: 4),
          const Text('Видео идёт из камеры прямо в кассу', textAlign: TextAlign.center, style: TextStyle(color: Colors.white54, fontSize: 11)),
          const SizedBox(height: 8),
          _textBtn('Смотреть эфир', _toLive, 'tapo-live'),
        ]);
      case _St.password:
        return _panel([
          const Text(
            'Чтобы скачать запись момента с карты памяти, впишите пароль аккаунта Tapo — один раз. Он хранится только на этом устройстве.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white, fontSize: 12, height: 1.3),
          ),
          const SizedBox(height: 8),
          _pwdField(),
          const SizedBox(height: 2),
          _rememberBox(),
          Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 4, children: [
            FilledButton(
              key: const ValueKey('tapo-pwd-go'),
              style: FilledButton.styleFrom(backgroundColor: AppColors.brass, foregroundColor: Colors.black, minimumSize: const Size(0, 44)),
              onPressed: () {
                final p = _pwd.text;
                if (p.trim().isEmpty) return;
                FocusScope.of(context).unfocus();
                _fetch(p);
              },
              child: const Text('Скачать запись'),
            ),
            _textBtn('Смотреть эфир', _toLive, 'tapo-live'),
          ]),
        ]);
      case _St.failed:
        return _panel([
          Icon(_wrongPassword ? Icons.lock_outline : Icons.info_outline, color: AppColors.brass, size: 24),
          const SizedBox(height: 6),
          Text(_error,
              key: const ValueKey('tapo-error'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 12.5, height: 1.3)),
          const SizedBox(height: 8),
          Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 4, children: [
            if (_clipProblem && _clip != null) _textBtn('Открыть в другом плеере', _openOutside, 'tapo-open-outside'),
            if (_clipProblem) _textBtn('Скачать другим способом', _otherWay, 'tapo-other-way'),
            if (!_clipProblem)
              _textBtn(_wrongPassword ? 'Вписать пароль' : 'Повторить', () {
                if (_wrongPassword) {
                  _pwd.clear();
                  setState(() => _st = _St.password);
                } else {
                  setState(() => _st = _St.checking);
                  _begin();
                }
              }, 'tapo-retry'),
            _textBtn('Смотреть эфир', _toLive, 'tapo-live'),
          ]),
        ]);
    }
  }

  Widget _rememberBox() => InkWell(
        key: const ValueKey('tapo-remember'),
        borderRadius: BorderRadius.circular(8),
        onTap: () => setState(() => _remember = !_remember),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Checkbox(
              value: _remember,
              onChanged: (v) => setState(() => _remember = v ?? true),
              activeColor: AppColors.brass,
              checkColor: Colors.black,
              side: const BorderSide(color: Colors.white54),
            ),
            const Flexible(
              child: Text('Запомнить пароль на этом устройстве', style: TextStyle(color: Colors.white, fontSize: 12.5)),
            ),
            const SizedBox(width: 8),
          ]),
        ),
      );

  Widget _pwdField() => SizedBox(
        width: 320,
        child: TextField(
          key: const ValueKey('tapo-pwd'),
          controller: _pwd,
          obscureText: !_show,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: const Color(0xFF2A241E),
            hintText: 'Пароль аккаунта Tapo',
            hintStyle: const TextStyle(color: Colors.white38),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
            suffixIcon: IconButton(
              tooltip: _show ? 'Скрыть' : 'Показать',
              icon: Icon(_show ? Icons.visibility_off : Icons.visibility, color: Colors.white54, size: 20),
              onPressed: () => setState(() => _show = !_show),
            ),
          ),
          onSubmitted: (p) {
            if (p.trim().isNotEmpty) _fetch(p);
          },
        ),
      );

  Widget _panel(List<Widget> children) => Container(
        color: Colors.black,
        alignment: Alignment.center,
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(horizontal: widget.compact ? 12 : 24, vertical: 10),
          child: Column(mainAxisSize: MainAxisSize.min, children: children),
        ),
      );

  Widget _textBtn(String text, VoidCallback onTap, String key) => TextButton(
        key: ValueKey(key),
        style: TextButton.styleFrom(foregroundColor: AppColors.brass, minimumSize: const Size(0, 44)),
        onPressed: onTap,
        child: Text(text),
      );

  Widget _chip(IconData icon, String text, VoidCallback onTap, String key) => Material(
        key: ValueKey(key),
        color: Colors.black54,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 16, color: Colors.white),
                const SizedBox(width: 5),
                Text(text, style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
              ]),
            ),
          ),
        ),
      );

  Widget _player() {
    final dbg = TapoMomentView.debugClipPlayer;
    if (dbg != null && _clip != null) return dbg(_clip!.file);
    final c = _c;
    if (c == null || !c.value.isInitialized) return const ColoredBox(color: Colors.black);
    return GestureDetector(
      onTap: () async {
        final v = c.value;
        if (v.isPlaying) {
          await c.pause();
        } else {
          if (v.duration > Duration.zero && v.position >= v.duration - const Duration(milliseconds: 300)) {
            await c.seekTo(Duration.zero);
          }
          await c.play();
        }
        if (mounted) setState(() {});
      },
      child: ColoredBox(
        color: Colors.black,
        child: Stack(children: [
          Center(child: AspectRatio(aspectRatio: c.value.aspectRatio > 0 ? c.value.aspectRatio : 16 / 9, child: VideoPlayer(c))),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: VideoProgressIndicator(
              c,
              allowScrubbing: true,
              padding: const EdgeInsets.symmetric(vertical: 6),
              colors: VideoProgressColors(playedColor: AppColors.brass, bufferedColor: Colors.white24, backgroundColor: Colors.white10),
            ),
          ),
          ValueListenableBuilder<VideoPlayerValue>(
            valueListenable: c,
            builder: (_, v, __) => v.isPlaying ? const SizedBox.shrink() : const Center(child: Icon(Icons.play_circle_fill, color: Colors.white70, size: 48)),
          ),
        ]),
      ),
    );
  }
}
