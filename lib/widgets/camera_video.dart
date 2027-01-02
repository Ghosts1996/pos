import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../build_info.dart';
import '../services/cam_relay.dart';
import '../services/camera_app_launcher.dart';
import '../services/camera_onvif.dart';
import '../services/printers/lan_scan.dart';
import '../utils/camera_links.dart';
import 'camera_remote_help.dart';
import '../utils/camera_human.dart';

/// Видео с камеры (RTSP) прямо в кассе — только SaaS, Android.
///
/// Касса берёт поток у камеры сама: в Wi-Fi заведения — по адресу в сети,
/// на другом Wi-Fi или мобильной связи — по адресу «снаружи» (проброс порта
/// на роутере, KeenDNS/DDNS, VPN роутера). Через серверы ZalPOS видео не
/// идёт и на устройстве не сохраняется. Логин и пароль камеры — из памяти
/// этого устройства ([CameraSecrets]).
/// Поток для показа через кассу заведения: у камер Tapo/ONVIF-путей
/// «stream1» (2K) — лёгкий «stream2»; у Hikvision канал …01 → …02.
String relayStream(String url) {
  final u = Uri.tryParse(url);
  if (u == null || u.scheme != 'rtsp') return url;
  final p = u.path;
  String? q;
  if (RegExp(r'/stream1/?$').hasMatch(p)) q = p.replaceFirstMapped(RegExp(r'stream1(/?)$'), (m) => 'stream2${m[1]}');
  final hik = RegExp(r'^(/Streaming/Channels/\d*?)01/?$', caseSensitive: false).firstMatch(p);
  if (hik != null) q = '${hik[1]}02';
  if (q == null) return url;
  return u.replace(path: q).toString();
}

class CameraVideo extends StatefulWidget {
  /// Ссылки без пароля: адрес в сети заведения и/или снаружи.
  final List<String> urls;
  final bool active;

  /// Идёт картинка (для плашки «LIVE»).
  final ValueChanged<bool>? onPlaying;

  /// Марка камеры — для кнопки её официального приложения.
  final String vendor;

  const CameraVideo({super.key, required this.urls, this.active = true, this.onPlaying, this.vendor = ''});

  /// Умеет ли устройство играть RTSP внутри кассы (Windows — нет: там
  /// кнопка «Открыть в VLC»).
  static bool Function() supported = () => !kIsWeb && Platform.isAndroid;

  /// Свои адреса устройства в локальной сети (тесты подменяют).
  static Future<List<String>> Function() ownIps = () async => (await localNetworkInfo()).own;

  /// Тесты: вместо настоящего плеера — этот виджет (ссылка без пароля);
  /// бросает исключение — «камера не ответила».
  static Widget Function(String url)? debugPlayer;

  /// Тесты: проверять камеру ([rtspCheck]) и при подменённом плеере.
  static bool debugProbe = false;

  @override
  State<CameraVideo> createState() => _CameraVideoState();
}

class _CameraVideoState extends State<CameraVideo> {
  VideoPlayerController? _c;
  String? _playing; // ссылка без пароля, которая играет
  String? _error;
  String? _status;
  bool _busy = false;
  int _run = 0;

  /// Связь прервалась — соединяемся сами, паузы растут: 2, 3, 5… секунд.
  static const _pauses = [2, 3, 5, 8, 12, 15];
  int _again = 0;
  Timer? _againTimer, _pulse;
  Duration _pos = Duration.zero;
  DateTime _moved = DateTime.now();

  /// Эфир, а не запись: конец потока — это обрыв, а не «досмотрели».
  bool get _live => !widget.urls.any((u) => RegExp('tracks|playback|starttime', caseSensitive: false).hasMatch(u));

  /// Камера просит логин и пароль, а на этом устройстве их нет (или не те).
  String? _authUrl;
  bool _authBad = false;
  bool _authShow = false;
  final _authUser = TextEditingController();
  final _authPass = TextEditingController();

  @override
  void initState() {
    super.initState();
    if (widget.active) _start();
  }

  @override
  void didUpdateWidget(CameraVideo old) {
    super.didUpdateWidget(old);
    if (!listEquals(old.urls, widget.urls)) {
      _stop();
      _error = null;
      if (widget.active) _start();
      return;
    }
    if (old.active != widget.active) {
      if (widget.active) {
        if (_c != null) {
          _c!.play();
        } else if (_error == null) {
          _start();
        }
      } else {
        _c?.pause();
      }
    }
  }

  Future<void> _start() async {
    if (!CameraVideo.supported() || widget.urls.isEmpty) return;
    final run = ++_run;
    setState(() {
      _busy = true;
      _error = null;
      _authUrl = null;
    });
    List<String> own;
    try {
      own = await CameraVideo.ownIps();
    } catch (_) {
      own = const [];
    }
    final order = cameraPlayOrder(widget.urls, own);
    Object? last;
    for (final url in order) {
      if (!mounted || run != _run) return;
      // Камера в сети заведения: сначала спрашиваем её сами — отвечает ли
      // отсюда и пускает ли с логином этого устройства. Без этого плеер
      // на любую причину писал «Камера не отвечает» (23.12.2026: телефон в
      // Wi-Fi заведения без пароля камеры — пароль был только на кассе).
      final uu = Uri.tryParse(url);
      final lanRtsp = uu != null && uu.scheme == 'rtsp' && isLanCameraHost(uu.host);
      if (lanRtsp && (CameraVideo.debugPlayer == null || CameraVideo.debugProbe)) {
        final c = await CameraSecrets.of(url);
        if (!mounted || run != _run) return;
        if (mounted) setState(() => _status = 'Проверяем камеру ${uu.host}…');
        final r = await rtspCheck(url, c?['user'] ?? '', c?['password'] ?? '');
        if (!mounted || run != _run) return;
        if (r.result == RtspCheck.unreachable) {
          last = 'Камера ${uu.host}:${uu.hasPort ? uu.port : 554} не отвечает с этого устройства';
          continue;
        }
        if (r.result == RtspCheck.needAuth || r.result == RtspCheck.badAuth) {
          setState(() {
            _busy = false;
            _status = null;
            _authUrl = url;
            _authBad = r.result == RtspCheck.badAuth;
            _authUser.text = c?['user'] ?? (_authUser.text.isEmpty ? 'admin' : _authUser.text);
            _authPass.text = '';
          });
          widget.onPlaying?.call(false);
          return;
        }
        if (r.result == RtspCheck.failed && r.status.isNotEmpty) last = 'Камера ответила: ${r.status}';
      }
      try {
        if (CameraVideo.debugPlayer != null) {
          CameraVideo.debugPlayer!(url);
          _set(url, null);
          return;
        }
        if (mounted) setState(() => _status = 'Запускаем видео…');
        final full = await CameraSecrets.authorize(url);
        final c = VideoPlayerController.networkUrl(Uri.parse(full),
            videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: false, mixWithOthers: true));
        try {
          // Плеер сначала ждёт видео по UDP (~8 с), потом переходит на TCP —
          // 12 с не хватало, и камера в той же сети «не отвечала».
          await c.initialize().timeout(Duration(seconds: lanRtsp ? 30 : 20));
        } catch (e) {
          await c.dispose();
          rethrow;
        }
        if (!mounted || run != _run) {
          await c.dispose();
          return;
        }
        await c.setVolume(0);
        await c.play();
        c.addListener(_watch);
        _set(url, c);
        return;
      } catch (e) {
        last = e;
      }
    }
    // Камера не видна отсюда — просим кассу в заведении передать её
    // напрямую (видео идёт между кассами, не через наш сервер).
    if (CameraVideo.debugPlayer == null && mounted && run == _run) {
      final lan = order.where((u) => isLanCameraHost(Uri.tryParse(u)?.host ?? '')).toList();
      if (lan.isNotEmpty) {
        var linked = false;
        try {
          if (mounted) setState(() => _status = 'Соединяемся с камерой через кассу заведения…');
          // Через кассу заведения поток идёт по интернету — берём лёгкий
          // (у Tapo stream2 вместо stream1): без рывков и подвисаний.
          void tell() {
            if (mounted && run == _run) setState(() => _status = CamRelay.instance.step.value);
          }

          CamRelay.instance.step.addListener(tell);
          String local;
          try {
            local = await CamRelay.instance.tunnel(relayStream(lan.first));
          } finally {
            CamRelay.instance.step.removeListener(tell);
          }
          linked = true;
          if (mounted) setState(() => _status = 'Касса заведения на связи, запускаем видео…');
          if (Uri.parse(local).userInfo.isEmpty) {
            final c = await CameraSecrets.of(lan.first);
            if (c != null && (c['user'] ?? '').isNotEmpty) local = withUserInfo(local, c['user']!, c['password'] ?? '');
          }
          final c = VideoPlayerController.networkUrl(Uri.parse(local),
              videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: false, mixWithOthers: true));
          try {
            await c.initialize().timeout(const Duration(seconds: 40));
          } catch (e) {
            await c.dispose();
            rethrow;
          }
          if (!mounted || run != _run) {
            await c.dispose();
            return;
          }
          await c.setVolume(0);
          await c.play();
          c.addListener(_watch);
          _status = null;
          _set(lan.first, c);
          return;
        } catch (e) {
          _status = null;
          if (e is String) {
            last = e;
          } else if (linked && (CamRelay.instance.noteFor(lan.first) ?? '').contains(' 401')) {
            // Касса заведения дошла до камеры, но камера просит пароль, а
            // его нет ни там, ни здесь — спросим здесь (по каналу он уйдёт
            // кассе заведения только в память, на сервер — нет).
            final c = await CameraSecrets.of(lan.first);
            if (!mounted || run != _run) return;
            setState(() {
              _busy = false;
              _authUrl = lan.first;
              _authBad = (c?['user'] ?? '').isNotEmpty;
              _authUser.text = c?['user'] ?? 'admin';
              _authPass.text = '';
            });
            widget.onPlaying?.call(false);
            return;
          } else if (linked) {
            final note = CamRelay.instance.noteFor(lan.first);
            last = 'Касса заведения на связи, но видео с камеры не пошло${note == null ? '' : ' ($note)'}. '
                'Нажмите «Повторить». Если не поможет — на кассе в Wi-Fi заведения откройте камеру и проверьте логин и пароль.';
          } else {
            last = 'Не удалось соединиться с кассой заведения: ${'$e'.split('\n').first}';
          }
        }
      }
    }
    if (!mounted || run != _run) return;
    if (_again > 0 && _again < _pauses.length) return _dropped();
    _again = 0;
    setState(() {
      _busy = false;
      _error = last is String ? last : _human(last, own, order);
    });
    widget.onPlaying?.call(false);
  }

  void _set(String url, VideoPlayerController? c) {
    setState(() {
      _c = c;
      _playing = url;
      _busy = false;
    });
    _pos = Duration.zero;
    final since = _moved = DateTime.now();
    _pulse?.cancel();
    if (_live && c != null) _pulse = Timer.periodic(const Duration(seconds: 3), (_) => _beat(since));
    widget.onPlaying?.call(true);
  }

  void _watch() {
    final c = _c;
    if (c == null || !mounted) return;
    final v = c.value;
    if (v.position != _pos) {
      _pos = v.position;
      _moved = DateTime.now();
    }
    if (v.hasError || (_live && v.isCompleted)) _dropped();
  }

  /// Раз в три секунды: картинка застыла (сеть пропала, а плеер молчит) —
  /// соединяемся заново; давно идёт ровно — счёт попыток с начала.
  void _beat(DateTime since) {
    final c = _c;
    if (c == null || !mounted || !widget.active) {
      _moved = DateTime.now();
      return;
    }
    final now = DateTime.now();
    if (now.difference(_moved) > const Duration(seconds: 12)) return _dropped();
    if (now.difference(since) > const Duration(seconds: 20)) _again = 0;
  }

  /// Видео шло и оборвалось: телефон сменил сеть, камера или касса заведения
  /// перезагрузились. Возвращаем картинку сами.
  void _dropped() {
    _stop();
    if (!mounted) return;
    widget.onPlaying?.call(false);
    if (!_live || _again >= _pauses.length) {
      _again = 0;
      setState(() {
        _busy = false;
        _error = 'Видео прервалось — нажмите «Повторить»';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Связь прервалась, соединяемся снова…';
    });
    _againTimer = Timer(Duration(seconds: _pauses[_again++]), () {
      if (mounted && widget.active) _start();
    });
  }

  /// Тесты: видео оборвалось.
  @visibleForTesting
  void debugDrop() => _dropped();

  String _human(Object? e, List<String> own, List<String> order) {
    final t = '$e'.toLowerCase();
    if (t.contains('401') || t.contains('unauthor')) {
      return 'Камера не пустила: проверьте логин и пароль камеры в её настройках';
    }
    final lanOnly = order.every((u) => isLanCameraHost(Uri.tryParse(u)?.host ?? ''));
    if (lanOnly) {
      final ip = own.isEmpty ? '' : ' (у этого устройства ${own.first})';
      return 'Камера не отвечает$ip. В Wi-Fi заведения проверьте, что камера включена. '
          'Чтобы смотреть с другого Wi-Fi или мобильной связи, впишите в настройках камеры «Адрес снаружи».';
    }
    return 'Камера не отвечает ни в сети заведения, ни по адресу снаружи — проверьте роутер заведения и интернет';
  }

  void _stop() {
    _run++;
    _againTimer?.cancel();
    _pulse?.cancel();
    final c = _c;
    _c = null;
    _playing = null;
    c?.removeListener(_watch);
    c?.dispose();
  }

  @override
  void dispose() {
    _stop();
    _authUser.dispose();
    _authPass.dispose();
    super.dispose();
  }

  Future<void> _saveAuth() async {
    final url = _authUrl;
    final user = _authUser.text.trim();
    if (url == null || user.isEmpty) return;
    await CameraSecrets.save(url, user: user, password: _authPass.text, rtsp: url);
    if (mounted) _start();
  }

  Widget _authForm() {
    final host = Uri.tryParse(_authUrl ?? '')?.host ?? '';
    InputDecoration deco(String label) => InputDecoration(
          labelText: label,
          isDense: true,
          labelStyle: const TextStyle(color: Colors.white70),
          enabledBorder: const OutlineInputBorder(borderSide: BorderSide(color: Colors.white38)),
          focusedBorder: const OutlineInputBorder(borderSide: BorderSide(color: Colors.white)),
        );
    const style = TextStyle(color: Colors.white);
    return _note(
      Icons.lock_outline,
      _authBad
          ? 'Камера $host не приняла логин или пароль. Впишите логин и пароль самой камеры '
              '(у Tapo — «Учётная запись камеры» в приложении Tapo).'
          : 'Камера $host отвечает, но просит логин и пароль. На этом устройстве их ещё нет — '
              'их вписывали на другой кассе. Впишите один раз: они останутся только на этом устройстве.',
      action: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(
              key: const ValueKey('cam-auth-user'),
              controller: _authUser,
              style: style,
              decoration: deco('Логин камеры'),
              autocorrect: false),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('cam-auth-pass'),
            controller: _authPass,
            style: style,
            obscureText: !_authShow,
            autocorrect: false,
            onSubmitted: (_) => _saveAuth(),
            decoration: deco('Пароль камеры').copyWith(
              suffixIcon: IconButton(
                tooltip: _authShow ? 'Скрыть пароль' : 'Показать пароль',
                icon: Icon(_authShow ? Icons.visibility_off : Icons.visibility, color: Colors.white70),
                onPressed: () => setState(() => _authShow = !_authShow),
              ),
            ),
          ),
          const SizedBox(height: 10),
          FilledButton.icon(
            key: const ValueKey('cam-auth-save'),
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            onPressed: _saveAuth,
            icon: const Icon(Icons.play_arrow),
            label: const Text('Сохранить и смотреть'),
          ),
        ]),
      ),
    );
  }

  Future<void> _openVlc() async {
    if (widget.urls.isEmpty) return;
    final first = cameraPlayOrder(widget.urls, await CameraVideo.ownIps().catchError((Object _) => <String>[])).first;
    var url = await CameraSecrets.authorize(first);
    // Камера не видна отсюда (другая сеть) — через кассу заведения:
    // VLC играет поток с этой кассы, касса берёт его у кассы в заведении.
    final u = Uri.tryParse(first);
    if (u != null && isLanCameraHost(u.host) && !await CamRelay.canReach(u.host, u.hasPort ? u.port : 554)) {
      if (!mounted) return;
      final m = ScaffoldMessenger.maybeOf(context);
      // Окно камеры могут закрыть раньше, чем нажмут кнопку в сообщении.
      final nav = Navigator.maybeOf(context, rootNavigator: true);
      final vendor = widget.vendor;
      m?.showSnackBar(const SnackBar(content: Text('Соединяемся с камерой через кассу заведения…')));
      try {
        url = await CamRelay.instance.tunnel(first);
        if (Uri.parse(url).userInfo.isEmpty)
          url = await CameraSecrets.authorize(first).then((a) {
            final au = Uri.parse(a);
            return au.userInfo.isEmpty ? url : Uri.parse(url).replace(userInfo: au.userInfo).toString();
          });
      } catch (e) {
        m?.showSnackBar(SnackBar(
          content: Text(e is String ? (kSaasMode ? cameraHumanError(e) : e) : 'Не удалось соединиться с кассой заведения'),
          action: kSaasMode && nav != null
              ? SnackBarAction(
                  label: 'Как смотреть из дома',
                  onPressed: () {
                    if (nav.mounted) CameraRemoteHelp.show(nav.context, vendor: vendor);
                  })
              : null,
        ));
        return;
      }
    }
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
    if (!ok && mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('Нет программы для видео — поставьте VLC')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!CameraVideo.supported()) {
      if (kIsWeb) {
        return _note(Icons.ondemand_video_outlined,
            'Видео с камеры открывается на кассе с Android или Windows. С айфона смотрите в приложении самой камеры.');
      }
      final app = cameraOfficialApp(widget.vendor);
      return _note(Icons.ondemand_video_outlined, 'На этом устройстве видео камеры открывается в VLC',
          action: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
            FilledButton.icon(
                onPressed: _openVlc, icon: const Icon(Icons.play_arrow), label: const Text('Открыть в VLC')),
            if (app != null && !kIsWeb && Platform.isAndroid)
              OutlinedButton(onPressed: () => openCameraApp(app), child: Text('Приложение ${app.name}')),
          ]));
    }
    if (_authUrl != null) return _authForm();
    if (_error != null) {
      final human = kSaasMode ? cameraHumanError(_error!) : _error!;
      return _note(Icons.portable_wifi_off, human,
          detail: kSaasMode && human != _error ? _error : null,
          action: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.center, children: [
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white, side: const BorderSide(color: Colors.white54)),
              onPressed: _start,
              icon: const Icon(Icons.refresh),
              label: const Text('Повторить'),
            ),
            if (cameraOfficialApp(widget.vendor) != null)
              FilledButton.icon(
                key: const ValueKey('cam-official-app'),
                onPressed: () => openCameraApp(cameraOfficialApp(widget.vendor)!),
                icon: const Icon(Icons.open_in_new, size: 18),
                label: Text('Открыть в приложении ${cameraOfficialApp(widget.vendor)!.name}'),
              )
            else
              TextButton(
                  onPressed: _openVlc, child: const Text('Открыть в VLC', style: TextStyle(color: Colors.white70))),
            // Связи с камерой нет (другая сеть, мобильный интернет) — как
            // смотреть без сервера ZalPOS.
            if (kSaasMode)
              TextButton.icon(
                key: const ValueKey('cam-remote-help'),
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                onPressed: () => CameraRemoteHelp.show(context, vendor: widget.vendor),
                icon: const Icon(Icons.help_outline, size: 18),
                label: const Text('Как смотреть из дома'),
              ),
          ]));
    }
    if (_playing != null) {
      final dbg = CameraVideo.debugPlayer;
      if (dbg != null) return dbg(_playing!);
      final c = _c;
      if (c != null && c.value.isInitialized) {
        final ratio = c.value.aspectRatio > 0 ? c.value.aspectRatio : 16 / 9;
        return Center(child: AspectRatio(aspectRatio: ratio, child: VideoPlayer(c)));
      }
    }
    if (!widget.active) return _note(Icons.pause_circle_outline, 'Пауза');
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const SizedBox(
            width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70)),
        const SizedBox(height: 10),
        Text(_status ?? 'Подключаемся к камере…',
            textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13)),
      ]),
    );
  }

  // Текст листается под шапкой камеры (название, «на весь экран»), а не по
  // ней: верх отдан шапке, листается только своя область.
  bool _showDetail = false;

  Widget _note(IconData icon, String text, {Widget? action, String? detail}) => Padding(
        padding: const EdgeInsets.only(top: 44),
        child: ClipRect(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, color: Colors.white70, size: 30),
                const SizedBox(height: 8),
                Text(text,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white, fontSize: 13, height: 1.35)),
                if (action != null) ...[const SizedBox(height: 10), action],
                if (detail != null) ...[
                  TextButton(
                    key: const ValueKey('cam-error-detail'),
                    style: TextButton.styleFrom(foregroundColor: Colors.white54, visualDensity: VisualDensity.compact),
                    onPressed: () => setState(() => _showDetail = !_showDetail),
                    child: Text(_showDetail ? 'Скрыть подробности' : 'Подробнее для поддержки'),
                  ),
                  if (_showDetail)
                    SelectableText(detail,
                        textAlign: TextAlign.center, style: const TextStyle(color: Colors.white54, fontSize: 11.5, height: 1.3)),
                ],
              ]),
            ),
          ),
        ),
      );

  /// Для отладки и тестов: что сейчас играет.
  @visibleForTesting
  String? get playingUrl => _playing;
  @visibleForTesting
  bool get busy => _busy;
}
