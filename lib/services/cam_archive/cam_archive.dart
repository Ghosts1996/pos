import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/camera_links.dart';
import '../app_scope.dart';
import '../cam_relay.dart';
import '../camera_onvif.dart';
import '../device_name.dart';
import 'cam_store.dart';
import 'rtsp_pull.dart';

/// Настройка записи — память этого устройства. По умолчанию выключена.
class CamArchiveConfig {
  final bool on;
  final int days, gb;
  const CamArchiveConfig({this.on = false, this.days = 5, this.gb = 20});

  static const daysChoice = [3, 5, 7], gbChoice = [5, 10, 20, 40];
  static const _name = 'zal_cam_archive';

  static Future<CamArchiveConfig> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.reload(); // настройку меняет окно кассы, а пишет служба
      final m = jsonDecode(p.getString(_name) ?? '{}') as Map;
      int pick(Object? v, List<int> of, int def) => of.contains(v) ? v as int : def;
      return CamArchiveConfig(on: m['on'] == true, days: pick(m['days'], daysChoice, 5), gb: pick(m['gb'], gbChoice, 20));
    } catch (_) {
      return const CamArchiveConfig();
    }
  }

  Future<void> save() async {
    await (await SharedPreferences.getInstance()).setString(_name, jsonEncode({'on': on, 'days': days, 'gb': gb}));
  }
}

/// Запись камер заведения в память этого устройства (только SaaS).
///
/// Телефон, планшет или моноблок, который всегда в заведении, сам берёт у
/// камер лёгкий поток и хранит последние дни: старое стирается, места всегда
/// остаётся на работу кассы. Другие кассы заведения берут отсюда моменты —
/// напрямую, через сервер ZalPOS видео не идёт.
class CamArchive {
  CamArchive._();
  static final CamArchive instance = CamArchive._();

  /// Свободного места меньше — стираем старые записи; стирать уже нечего, а
  /// места меньше [stopBytes] — не пишем: на устройстве всегда больше 1 ГБ.
  static const reserveBytes = 3 << 29, stopBytes = 5 << 28;
  static const port = 18766;

  CamStore? _store;
  CamArchiveConfig _cfg = const CamArchiveConfig();
  final _pulls = <String, _CamLoop>{};
  Timer? _tick;
  HttpServer? _http;
  String _pass = '';
  int? _free;
  bool _full = false, _blind = false, _busy = false;

  bool get running => _tick != null;

  static Future<Directory> Function() folder =
      () async => Directory('${(await getApplicationSupportDirectory()).path}/cam_archive');

  /// Включена запись — начать. На Android это делает служба кассы (живёт и
  /// при закрытом окне), на Windows — сама касса.
  Future<void> start() async {
    if (_tick != null) return;
    _cfg = await CamArchiveConfig.load();
    if (!_cfg.on || _tick != null) return;
    _tick = Timer.periodic(const Duration(seconds: 30), (_) => round());
    final store = CamStore(await folder());
    await store.open();
    _store = store;
    await _serve();
    await round();
    // Первые кадры пошли — сразу скажем об этом другим кассам.
    Timer(const Duration(seconds: 15), () => unawaited(_tell()));
  }

  Future<void> stop() async {
    _tick?.cancel();
    _tick = null;
    _halt();
    _told = null;
    _tells = 0;
    await _http?.close(force: true);
    _http = null;
    await _store?.close();
    _store = null;
    _full = false;
  }

  /// Стереть всё записанное (запись должна быть остановлена).
  static Future<void> wipe() async {
    final d = await folder();
    if (await d.exists()) await d.delete(recursive: true);
  }

  /// Тесты: что записано и какие камеры писать (адрес → поток).
  CamStore? get debugStore => _store;
  static Future<Map<String, String>> Function() sources = () async {
    final doc = await AppScope.col('meta').doc('cameras').get();
    final want = <String, String>{};
    for (final c in VenueCamera.fromDoc(doc.data())) {
      final h = Uri.tryParse(c.liveUrl)?.host ?? '';
      if (liveKindOf(c.liveUrl) == 'rtsp' && isLanCameraHost(h)) want[h] = lightStream(c.liveUrl);
    }
    return want;
  };

  void _halt() {
    for (final l in _pulls.values) {
      l.stop();
    }
    _pulls.clear();
  }

  /// Раз в полминуты: место, срок, список камер.
  Future<void> round() async {
    final store = _store;
    if (_busy || store == null) return;
    _busy = true;
    unawaited(_tell());
    try {
      _free = await freeBytes(store.root.path);
      _blind = _free == null;
      if (_blind) return _halt(); // не знаем, сколько места, — не рискуем
      await store.clean(days: _cfg.days, maxBytes: _cfg.gb << 30, free: _free, reserve: reserveBytes);
      _full = _free != null && _free! < stopBytes && store.closedBytes == 0;
      if (_full) {
        _halt();
        await store.close();
        await store.clean(days: 0, maxBytes: 0);
        return;
      }
      final want = await sources();
      for (final h in _pulls.keys.toList()) {
        if (want[h] == _pulls[h]!.url) continue;
        _pulls.remove(h)!.stop();
        store.cut(h);
      }
      if (_store != null) want.forEach((h, url) => _pulls.putIfAbsent(h, () => _CamLoop(h, url, store)..go()));
    } catch (_) {
      // Нет связи с базой — камеры пишутся дальше, список обновим потом.
    } finally {
      _busy = false;
    }
  }

  /// Запись выключили — убрать отметку, чтобы сюда не ходили за моментом.
  static Future<void> forget() async {
    try {
      await AppScope.col('camLinks').doc('rec_${await CamRelay.myId()}').delete();
    } catch (_) {}
  }

  DateTime? _told;
  int _tells = 0;

  /// Раз в минуту — что и где записано: по этой отметке другие кассы находят
  /// момент, а «Раздача с этого устройства» показывает место и срок.
  Future<void> _tell() async {
    // Первые минуты после запуска — чаще: отметка ещё со старым концом записи.
    if (_told != null && DateTime.now().difference(_told!).inSeconds < (_tells < 4 ? 10 : 50)) return;
    _told = DateTime.now();
    _tells++;
    try {
      final st = status();
      if (st == null) return;
      await AppScope.col('camLinks').doc('rec_${await CamRelay.myId()}').set({
        'status': 'rec',
        'device': await DeviceName.label(),
        'ip': await CamRelay.ownLanIp(),
        'at': CamRelay.nowMs(),
        // Кадры помечены часами этого устройства, событие — часами сервера.
        'skew': CamRelay.nowMs() - DateTime.now().millisecondsSinceEpoch,
        ...st,
      });
    } catch (_) {}
  }

  // ------------------------------------------------------------ выдача
  Future<void> _serve() async {
    final p = await SharedPreferences.getInstance();
    _pass = p.getString('zal_cam_archive_pass') ?? '';
    if (_pass.length < 24) {
      final r = Random.secure();
      _pass = base64Url.encode(List.generate(24, (_) => r.nextInt(256)));
      await p.setString('zal_cam_archive_pass', _pass);
    }
    try {
      _http = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } catch (_) {
      _http = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }
    _http!.idleTimeout = const Duration(seconds: 30);
    _http!.listen((q) => unawaited(_answer(q).then((_) {}, onError: (Object _) => q.response.close().then((_) {}, onError: (Object _) {}))));
  }

  int _making = 0;
  Future<void> _answer(HttpRequest q) async {
    final a = q.uri.queryParameters, res = q.response;
    Future<void> say(int code, [String text = '']) async {
      res.statusCode = code;
      res.write(text);
      await res.close();
    }

    // Пароль знают только кассы этого заведения (он в его базе).
    if (q.method != 'GET' || q.uri.path != '/clip' || !_equal(a['k'] ?? '', _pass)) return say(404);
    final from = int.tryParse(a['from'] ?? '') ?? 0, to = int.tryParse(a['to'] ?? '') ?? 0;
    if (to <= from || to - from > 10 * 60000) return say(400);
    if (_making >= 2) return say(503);
    _making++;
    File? f;
    try {
      f = await _store?.clip(a['cam'] ?? '', from, to);
      if (f == null) return await say(404, 'none');
      res.headers.contentType = ContentType('video', 'mp4');
      res.contentLength = await f.length();
      await res.addStream(f.openRead());
      await res.close();
    } finally {
      _making--;
      unawaited(f?.delete().then((_) {}, onError: (Object _) {}));
    }
  }

  static bool _equal(String a, String b) {
    if (a.length != b.length || b.isEmpty) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return d == 0;
  }

  /// Что пишется — в отметку «я на связи» раздающего устройства.
  Map<String, dynamic>? status() {
    final s = _store;
    if (s == null || _http == null) return null;
    return {
      'port': _http!.port,
      'pass': _pass,
      'days': _cfg.days,
      'gb': _cfg.gb,
      'used': s.usedBytes,
      if (_free != null) 'free': _free,
      if (_full) 'full': true,
      if (s.bytesPerDay() case final int d) 'perDay': d,
      'cams': [
        for (final h in {...s.cams, ..._pulls.keys})
          {'host': h, 'from': s.firstMs(h) ?? 0, 'to': s.lastMs(h) ?? 0, 'note': _full ? 'мало места' : _blind ? 'не узнать, сколько места свободно' : _pulls[h]?.note ?? 'не пишется'}
      ],
    };
  }

  /// Свободное место на диске с папкой [path]; null — узнать не вышло.
  static Future<int?> Function(String path) freeBytes = (path) async {
    try {
      if (Platform.isWindows) {
        final f = DynamicLibrary.open('kernel32.dll').lookupFunction<
            Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
            int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)>('GetDiskFreeSpaceExW');
        final p = path.toNativeUtf16(), out = calloc<Uint64>();
        try {
          return f(p, out, nullptr, nullptr) == 0 ? null : out.value;
        } finally {
          calloc.free(p);
          calloc.free(out);
        }
      }
      final r = await Process.run('df', ['-k', path]).timeout(const Duration(seconds: 5));
      return parseDf('${r.stdout}');
    } catch (_) {
      return null;
    }
  };

  /// «Available» из вывода df -k (строка может переноситься после имени диска).
  static int? parseDf(String out) {
    final words = out.trim().split('\n').skip(1).join(' ').split(RegExp(r'\s+'));
    final i = words.indexWhere((w) => RegExp(r'^\d+%$').hasMatch(w));
    final kb = i > 0 ? int.tryParse(words[i - 1]) : null;
    return kb == null ? null : kb * 1024;
  }
}

/// Лёгкий поток камеры для записи: у Tapo stream2, у Hikvision …02.
String lightStream(String url) {
  final u = withoutUserInfo(url);
  if (u.endsWith('/stream1')) return '${u.substring(0, u.length - 1)}2';
  return u.replaceFirstMapped(RegExp(r'(/Streaming/Channels/\d*0)1$', caseSensitive: false), (m) => '${m[1]}2');
}

/// Одна камера: держим соединение, обрыв — пробуем снова.
class _CamLoop {
  final String host, url;
  final CamStore store;
  _CamLoop(this.host, this.url, this.store);

  bool _on = true;
  RtspPull? _pull;
  String note = 'подключаемся';

  Future<void> go() async {
    var wait = 5;
    while (_on) {
      final since = DateTime.now();
      try {
        final c = await CameraSecrets.of(host);
        final p = _pull = RtspPull(url, c?['user'] ?? '', c?['password'] ?? '');
        await p.run((f, v) {
          final sets = v.sets;
          if (!_on || sets == null) return;
          note = 'пишется';
          store.add(host, f, sets, v.hevc, DateTime.now().millisecondsSinceEpoch);
        });
      } catch (e) {
        note = e is String ? e : e is FileSystemException ? 'память устройства не принимает запись' : 'камера не отвечает';
        _pull?.close();
      }
      if (!_on) return;
      store.cut(host);
      // Держалась долго — пробуем сразу, иначе реже: до минуты.
      wait = DateTime.now().difference(since).inMinutes >= 1 ? 5 : min(60, wait * 2);
      await Future<void>.delayed(Duration(seconds: wait));
    }
  }

  void stop() {
    _on = false;
    _pull?.close();
  }
}
