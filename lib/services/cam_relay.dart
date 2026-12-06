import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_scope.dart';
import 'camera_onvif.dart';

/// Камера через кассу заведения (только SaaS).
///
/// Касса в Wi-Fi заведения, которая видит камеру, передаёт её поток другой
/// кассе или телефону заведения — дома, на мобильной связи, где угодно.
/// Кассы знакомятся через нашу базу (`tenants/{t}/camLinks`: только описание
/// соединения, без видео и паролей), видео идёт между ними напрямую
/// (зашифрованный канал, как у видеозвонков). Наш сервер видео не видит.
///
/// Внутри канала — просто TCP: смотрящая касса открывает у себя
/// `rtsp://127.0.0.1:<порт>/…`, каждое соединение плеера уходит в канал,
/// а касса заведения соединяется с камерой и гонит байты обратно.
/// Логин и пароль камеры касса заведения передаёт внутри канала.
class CamRelay {
  CamRelay._();
  static final CamRelay instance = CamRelay._();

  static const iceServers = [
    {'urls': 'stun:pii.zalpos.ru:3478'},
    {'urls': 'stun:stun.sipnet.ru:3478'},
  ];

  /// «Этот телефон передаёт камеры» — держать процессор и Wi-Fi, пока
  /// экран заблокирован (память устройства).
  static const holdKey = 'zal_cam_relay_hold';
  static Future<bool> holdOn() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(holdKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setHold(bool on) async {
    try {
      await (await SharedPreferences.getInstance()).setBool(holdKey, on);
    } catch (_) {}
  }

  static const _open = 1, _data = 2, _close = 3, _creds = 4;

  // ---------------------------------------------------------------- кадры
  /// Кадр канала: тип (1 байт), номер соединения (4 байта), данные.
  static Uint8List frame(int type, int id, [List<int> body = const []]) {
    final b = Uint8List(5 + body.length);
    b[0] = type;
    ByteData.sublistView(b).setUint32(1, id);
    b.setRange(5, b.length, body);
    return b;
  }

  static ({int type, int id, Uint8List body})? unframe(Uint8List b) {
    if (b.length < 5) return null;
    return (type: b[0], id: ByteData.sublistView(b).getUint32(1), body: Uint8List.sublistView(b, 5));
  }

  // ------------------------------------------------- касса в заведении
  StreamSubscription? _sub;
  String? _servingTenant;
  Timer? _tick;
  final _busy = <String>{};

  /// Включить ответы на просьбы других касс (вызывается после входа).
  void start() {
    _tick ??= Timer.periodic(const Duration(seconds: 20), (_) => _ensure());
    _ensure();
  }

  void _ensure() {
    final t = AppScope.tenantId;
    if (t == _servingTenant && _sub != null) return;
    _sub?.cancel();
    _sub = null;
    _servingTenant = t;
    if (t == null) return;
    _sub = AppScope.col('camLinks').where('status', isEqualTo: 'offer').snapshots().listen((q) {
      for (final d in q.docs) {
        if (_busy.contains(d.id) || _mine.contains(d.id)) continue;
        unawaited(_serve(d.id, d.data()));
      }
    }, onError: (_) {
      _sub = null;
    });
  }

  /// Видит ли эта касса камеру (TCP до адреса за 1,5 с).
  static Future<bool> Function(String host, int port) canReach = (host, port) async {
    try {
      final s = await Socket.connect(host, port, timeout: const Duration(milliseconds: 1500));
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  };

  Future<void> _serve(String id, Map<String, dynamic> d) async {
    final host = '${d['host'] ?? ''}';
    final port = (d['port'] as num?)?.toInt() ?? 554;
    final at = (d['createdAt'] as num?)?.toInt() ?? 0;
    if (host.isEmpty || DateTime.now().millisecondsSinceEpoch - at > 60000) return;
    _busy.add(id);
    try {
      if (!await canReach(host, port)) return;
      final ref = AppScope.col('camLinks').doc(id);
      final me = 'r${Random().nextInt(1 << 30)}';
      // Кто первым взял просьбу — тот и отвечает.
      try {
        await ref.update({'status': 'taken', 'relay': me});
      } catch (_) {
        return;
      }
      final again = (await ref.get()).data();
      if (again == null || again['relay'] != me) return;
      final pc = await createPeerConnection({'iceServers': iceServers});
      final sockets = <int, Socket>{};
      pc.onDataChannel = (ch) => _relayChannel(ch, host, port, sockets, pc);
      await pc.setRemoteDescription(RTCSessionDescription('${d['offer']}', 'offer'));
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      final sdp = await _gathered(pc);
      await ref.update({'status': 'answered', 'answer': sdp});
      // Никто не подключился за минуту — закрываем.
      Timer(const Duration(seconds: 60), () {
        if (sockets.isEmpty && pc.connectionState != RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          pc.close();
        }
      });
    } catch (_) {
      // Просьба другой кассы не должна мешать работе этой.
    } finally {
      Timer(const Duration(minutes: 2), () => _busy.remove(id));
    }
  }

  void _relayChannel(RTCDataChannel ch, String host, int port, Map<int, Socket> sockets, RTCPeerConnection pc) {
    void send(Uint8List b) {
      try {
        ch.send(RTCDataChannelMessage.fromBinary(b));
      } catch (_) {}
    }

    // Пароль камеры остаётся на этой кассе: она сама входит в камеру
    // (RtspCamProxy), смотрящей кассе пароль не нужен.
    Map<String, String>? creds;
    final proxies = <int, RtspCamProxy>{};
    ch.onDataChannelState = (s) async {
      if (s == RTCDataChannelState.RTCDataChannelOpen) {
        creds = await CameraSecrets.of(host);
        send(frame(_creds, 0, utf8.encode(jsonEncode({'user': '', 'pass': '', 'proxy': 1}))));
      } else if (s == RTCDataChannelState.RTCDataChannelClosed) {
        for (final s in sockets.values) {
          s.destroy();
        }
        sockets.clear();
        pc.close();
      }
    };
    ch.onMessage = (m) async {
      if (!m.isBinary) return;
      final f = unframe(m.binary);
      if (f == null) return;
      if (f.type == _open) {
        try {
          creds ??= await CameraSecrets.of(host);
          final s = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
          sockets[f.id] = s;
          final px = proxies[f.id] = RtspCamProxy(host, port, creds?['user'] ?? '', creds?['password'] ?? '');
          late StreamSubscription sub;
          sub = s.listen((chunk) async {
            final r = px.fromCamera(chunk);
            if (r.toCamera.isNotEmpty) s.add(r.toCamera);
            final out = r.toClient;
            for (var i = 0; i < out.length; i += 16000) {
              send(frame(_data, f.id, out.sublist(i, min(i + 16000, out.length))));
            }
            // Канал не успевает — ждём, чтобы не копить память.
            if ((ch.bufferedAmount ?? 0) > 4 << 20) {
              sub.pause();
              while ((ch.bufferedAmount ?? 0) > 1 << 20) {
                await Future.delayed(const Duration(milliseconds: 40));
              }
              sub.resume();
            }
          }, onDone: () {
            sockets.remove(f.id);
            proxies.remove(f.id);
            send(frame(_close, f.id));
          }, onError: (_) {
            sockets.remove(f.id);
            proxies.remove(f.id);
            send(frame(_close, f.id));
          });
        } catch (_) {
          send(frame(_close, f.id, utf8.encode('connect')));
        }
      } else if (f.type == _data) {
        final s = sockets[f.id];
        if (s == null) return;
        final out = proxies[f.id]?.fromClient(f.body) ?? f.body;
        if (out.isNotEmpty) s.add(out);
      } else if (f.type == _close) {
        proxies.remove(f.id);
        sockets.remove(f.id)?.destroy();
      }
    };
  }

  // ------------------------------------------------- смотрящая касса
  final _mine = <String>{};
  final _tunnels = <String, _Tunnel>{};

  /// Что последнее случилось в канале (для текста ошибки).
  String? noteFor(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return null;
    final port = u.hasPort ? u.port : (u.scheme == 'rtsp' ? 554 : 80);
    return _tunnels['${u.host}:$port']?.lastNote;
  }

  /// Ссылка `rtsp://логин:пароль@127.0.0.1:<порт>/…` на камеру [url] через
  /// кассу заведения. Не вышло — исключение с понятным текстом.
  Future<String> tunnel(String url) async {
    final u = Uri.parse(url);
    final port = u.hasPort ? u.port : (u.scheme == 'rtsp' ? 554 : 80);
    final key = '${u.host}:$port';
    final old = _tunnels[key];
    if (old != null && old.alive) return old.local(u);
    _tunnels.remove(key)?.close();
    if (AppScope.tenantId == null) throw 'Нет входа в заведение';
    final t = _Tunnel();
    try {
      await t.open(u.host, port, _mine);
    } catch (e) {
      t.close();
      rethrow;
    }
    _tunnels[key] = t;
    return t.local(u);
  }

  static Future<String> _gathered(RTCPeerConnection pc) async {
    final done = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) done.complete();
    };
    await done.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    final d = await pc.getLocalDescription();
    return d?.sdp ?? '';
  }
}

class _Tunnel {
  RTCPeerConnection? _pc;
  RTCDataChannel? _ch;
  ServerSocket? _server;
  final _socks = <int, Socket>{};
  final _rw = <int, RtspRewriter>{};
  var _next = 1;
  String _user = '', _pass = '';
  bool alive = false;
  String? lastNote;

  String local(Uri cam) {
    final auth = _user.isEmpty ? '' : '${Uri.encodeComponent(_user)}:${Uri.encodeComponent(_pass)}@';
    final q = cam.hasQuery ? '?${cam.query}' : '';
    return '${cam.scheme}://${auth}127.0.0.1:${_server!.port}${cam.path}$q';
  }

  Future<void> open(String host, int port, Set<String> mine) async {
    final pc = _pc = await createPeerConnection({'iceServers': CamRelay.iceServers});
    final ch = _ch = await pc.createDataChannel('cam', RTCDataChannelInit()..binaryType = 'binary');
    final opened = Completer<void>();
    final creds = Completer<void>();
    ch.onDataChannelState = (s) {
      if (s == RTCDataChannelState.RTCDataChannelOpen && !opened.isCompleted) opened.complete();
      if (s == RTCDataChannelState.RTCDataChannelClosed) close();
    };
    ch.onMessage = (m) {
      if (!m.isBinary) return;
      final f = CamRelay.unframe(m.binary);
      if (f == null) return;
      if (f.type == CamRelay._creds) {
        try {
          final j = jsonDecode(utf8.decode(f.body)) as Map;
          _user = '${j['user'] ?? ''}';
          _pass = '${j['pass'] ?? ''}';
        } catch (_) {}
        if (!creds.isCompleted) creds.complete();
      } else if (f.type == CamRelay._data) {
        final s = _socks[f.id];
        if (s == null) return;
        final rw = _rw[f.id];
        final out = rw?.feed(f.body) ?? f.body;
        if (rw != null && rw.firstStatus != null && !rw.firstStatus!.contains(' 200')) {
          lastNote = 'камера ответила «${rw.firstStatus}»';
        }
        if (out.isNotEmpty) s.add(out);
      } else if (f.type == CamRelay._close) {
        if (utf8.decode(f.body, allowMalformed: true) == 'connect') {
          lastNote = 'касса заведения не смогла открыть камеру по адресу $host:$port';
        }
        final rw = _rw.remove(f.id);
        if (rw != null) {
          if (rw.firstStatus != null) {
            lastNote = 'камера ответила «${rw.firstStatus}», получено ${(rw.bytes / 1024).toStringAsFixed(0)} КБ';
          } else if (rw.bytes == 0 && lastNote == null) {
            lastNote = 'камера ничего не ответила';
          }
        }
        _socks.remove(f.id)?.destroy();
      }
    };
    final offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    final sdp = await CamRelay._gathered(pc);
    final ref = AppScope.col('camLinks').doc();
    mine.add(ref.id);
    await ref.set({
      'status': 'offer',
      'host': host,
      'port': port,
      'offer': sdp,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
    });
    try {
      String? answer;
      final until = DateTime.now().add(const Duration(seconds: 30));
      while (answer == null && DateTime.now().isBefore(until)) {
        await Future.delayed(const Duration(milliseconds: 800));
        final d = (await ref.get()).data();
        if (d?['status'] == 'answered') answer = '${d?['answer'] ?? ''}';
      }
      if (answer == null) {
        throw 'Ни одна касса заведения сейчас не видит эту камеру. Включите кассу, которая стоит в Wi-Fi заведения рядом с камерой.';
      }
      await pc.setRemoteDescription(RTCSessionDescription(answer, 'answer'));
      await opened.future.timeout(const Duration(seconds: 15), onTimeout: () {
        throw 'Не удалось соединиться с кассой заведения напрямую — сеть (часто мобильный оператор) не пропускает прямое соединение. Попробуйте другой Wi-Fi.';
      });
      await creds.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    } finally {
      unawaited(ref.delete().catchError((Object _) {}));
    }
    final server = _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      final id = _next++;
      _socks[id] = s;
      // Камера пишет в ответах свой адрес в сети заведения (Content-Base,
      // a=control) — плеер пошёл бы по нему мимо канала. Подменяем на наш.
      _rw[id] = RtspRewriter(host, port, server.port);
      _send(CamRelay.frame(CamRelay._open, id));
      s.listen((chunk) {
        for (var i = 0; i < chunk.length; i += 16000) {
          _send(CamRelay.frame(CamRelay._data, id, chunk.sublist(i, min(i + 16000, chunk.length))));
        }
      }, onDone: () {
        _socks.remove(id);
        _rw.remove(id);
        _send(CamRelay.frame(CamRelay._close, id));
      }, onError: (_) {
        _socks.remove(id);
        _send(CamRelay.frame(CamRelay._close, id));
      });
    });
    alive = true;
  }

  void _send(Uint8List b) {
    try {
      _ch?.send(RTCDataChannelMessage.fromBinary(b));
    } catch (_) {}
  }

  void close() {
    alive = false;
    for (final s in _socks.values) {
      s.destroy();
    }
    _socks.clear();
    _server?.close();
    _server = null;
    _ch?.close();
    _pc?.close();
    _ch = null;
    _pc = null;
  }
}

/// Подмена адреса камеры в ответах RTSP, идущих через канал: камера пишет
/// `rtsp://192.168.0.154:554/…` (Content-Base, a=control в SDP), плеер
/// по этому адресу пошёл бы мимо канала и не нашёл камеру. Перемешанные
/// с ответами двоичные кадры видео (`$`, канал, длина) проходят как есть.
/// Поток не RTSP (снимки по http) — пропускается без изменений.
class RtspRewriter {
  final String host;
  final int port, localPort;
  RtspRewriter(this.host, this.port, this.localPort);

  final _buf = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);
  bool? _rtsp;

  /// Для разбора сбоев: первая строка ответа камеры, не «200 OK» — первая
  /// ошибка; сколько байт пришло.
  String? firstStatus;
  int bytes = 0;

  Uint8List feed(List<int> chunk) {
    bytes += chunk.length;
    if (_rtsp == false) return Uint8List.fromList(chunk);
    _pending = _pending.isEmpty ? Uint8List.fromList(chunk) : (BytesBuilder(copy: false)..add(_pending)..add(chunk)).takeBytes();
    if (_rtsp == null) {
      if (_pending.length < 5) return Uint8List(0);
      _rtsp = _pending[0] == 0x24 || latin1.decode(_pending.sublist(0, 5)) == 'RTSP/';
      if (_rtsp == false) {
        final all = _pending;
        _pending = Uint8List(0);
        return all;
      }
    }
    var i = 0;
    while (i < _pending.length) {
      if (_pending[i] == 0x24) {
        if (_pending.length - i < 4) break;
        final len = (_pending[i + 2] << 8) | _pending[i + 3];
        if (_pending.length - i < 4 + len) break;
        _buf.add(Uint8List.sublistView(_pending, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = _headEnd(_pending, i);
      if (end < 0) {
        if (_pending.length - i > 65536) {
          // Не похоже на RTSP — дальше без подмены.
          _rtsp = false;
          _buf.add(Uint8List.sublistView(_pending, i));
          i = _pending.length;
        }
        break;
      }
      final head = latin1.decode(Uint8List.sublistView(_pending, i, end));
      final line = head.split('\r\n').first;
      if (line.startsWith('RTSP/') && (firstStatus == null || firstStatus!.contains(' 200'))) firstStatus = line.trim();
      final m = RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head);
      final blen = m == null ? 0 : int.parse(m.group(1)!);
      if (_pending.length - end < blen) break;
      var body = utf8.decode(Uint8List.sublistView(_pending, end, end + blen), allowMalformed: true);
      body = fix(body);
      final bodyBytes = utf8.encode(body);
      var h = fix(head);
      if (m != null) {
        h = h.replaceFirst(RegExp(r'^content-length:\s*\d+', caseSensitive: false, multiLine: true),
            'Content-Length: ${bodyBytes.length}');
      }
      _buf.add(latin1.encode(h));
      _buf.add(bodyBytes);
      i = end + blen;
    }
    _pending = i >= _pending.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_pending, i));
    return _buf.takeBytes();
  }

  /// Адрес камеры → `127.0.0.1:<наш порт>` (с портом и без, с логином и без).
  String fix(String t) {
    final h = RegExp.escape(host);
    final local = '127.0.0.1:$localPort';
    return t.replaceAllMapped(
        RegExp('(rtsps?://)([^/@\\s"]*@)?$h(:$port)?(?=[/\\s";]|\$)', caseSensitive: false),
        (m) => '${m[1]}${m[2] ?? ''}$local');
  }

  static int _headEnd(Uint8List b, int from) {
    for (var k = from; k + 3 < b.length; k++) {
      if (b[k] == 13 && b[k + 1] == 10 && b[k + 2] == 13 && b[k + 3] == 10) return k + 4;
    }
    return -1;
  }
}

/// Касса заведения сама входит в камеру за смотрящую кассу: в запросах
/// плеера адрес `127.0.0.1:<порт>` меняется на настоящий адрес камеры,
/// чужой Authorization убирается, а на «401» камеры касса повторяет
/// запрос со своим логином и паролем (Digest или Basic). Пароль камеры
/// никуда не передаётся. Кадры `$` и поток не-RTSP идут как есть.
class RtspCamProxy {
  final String host, user, password;
  final int port;
  RtspCamProxy(this.host, this.port, this.user, this.password);

  Uint8List _cin = Uint8List(0), _cam = Uint8List(0);
  bool? _rtsp;
  String? _challenge;
  int _nc = 0;
  final _reqs = <String, ({String head, Uint8List body, bool retried})>{};

  static final _methods = RegExp(r'^(OPTIONS|DESCRIBE|SETUP|PLAY|PAUSE|TEARDOWN|GET_PARAMETER|SET_PARAMETER|ANNOUNCE|RECORD) ');

  Uint8List fromClient(List<int> chunk) {
    if (_rtsp == false) return Uint8List.fromList(chunk);
    _cin = _join(_cin, chunk);
    if (_rtsp == null) {
      if (_cin.length < 8 && !_cin.contains(0x20)) return Uint8List(0);
      _rtsp = _cin[0] == 0x24 || _methods.hasMatch(latin1.decode(_cin.sublist(0, min(_cin.length, 16)), allowInvalid: true));
      if (_rtsp == false) {
        final all = _cin;
        _cin = Uint8List(0);
        return all;
      }
    }
    final out = BytesBuilder(copy: false);
    var i = 0;
    while (i < _cin.length) {
      if (_cin[i] == 0x24) {
        if (_cin.length - i < 4) break;
        final len = (_cin[i + 2] << 8) | _cin[i + 3];
        if (_cin.length - i < 4 + len) break;
        out.add(Uint8List.sublistView(_cin, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = RtspRewriter._headEnd(_cin, i);
      if (end < 0) break;
      final head = latin1.decode(Uint8List.sublistView(_cin, i, end));
      final blen = int.tryParse(RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ?? '') ?? 0;
      if (_cin.length - end < blen) break;
      final body = Uint8List.fromList(Uint8List.sublistView(_cin, end, end + blen));
      final clean = cleanRequest(head);
      final cseq = RegExp(r'^cseq:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(clean)?.group(1) ?? '';
      _reqs[cseq] = (head: clean, body: body, retried: false);
      if (_reqs.length > 32) _reqs.remove(_reqs.keys.first);
      out.add(latin1.encode(_withAuth(clean)));
      out.add(body);
      i = end + blen;
    }
    _cin = i >= _cin.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_cin, i));
    return out.takeBytes();
  }

  ({Uint8List toClient, Uint8List toCamera}) fromCamera(List<int> chunk) {
    if (_rtsp != true || user.isEmpty) return (toClient: Uint8List.fromList(chunk), toCamera: Uint8List(0));
    _cam = _join(_cam, chunk);
    final toClient = BytesBuilder(copy: false), toCamera = BytesBuilder(copy: false);
    var i = 0;
    while (i < _cam.length) {
      if (_cam[i] == 0x24) {
        if (_cam.length - i < 4) break;
        final len = (_cam[i + 2] << 8) | _cam[i + 3];
        if (_cam.length - i < 4 + len) break;
        toClient.add(Uint8List.sublistView(_cam, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = RtspRewriter._headEnd(_cam, i);
      if (end < 0) {
        if (_cam.length - i > 65536) {
          toClient.add(Uint8List.sublistView(_cam, i));
          i = _cam.length;
        }
        break;
      }
      final head = latin1.decode(Uint8List.sublistView(_cam, i, end));
      final blen = int.tryParse(RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ?? '') ?? 0;
      if (_cam.length - end < blen) break;
      final cseq = RegExp(r'^cseq:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ?? '';
      final req = _reqs[cseq];
      if (head.startsWith('RTSP/1.0 401') && req != null && !req.retried) {
        final ch = RegExp(r'^www-authenticate:\s*(.+)$', caseSensitive: false, multiLine: true)
            .allMatches(head)
            .map((m) => m.group(1)!.trim())
            .toList();
        if (ch.isNotEmpty) {
          _challenge = ch.firstWhere((c) => c.toLowerCase().startsWith('digest'), orElse: () => ch.first);
          _nc = 0;
          _reqs[cseq] = (head: req.head, body: req.body, retried: true);
          toCamera.add(latin1.encode(_withAuth(req.head)));
          toCamera.add(req.body);
          i = end + blen;
          continue;
        }
      }
      toClient.add(Uint8List.sublistView(_cam, i, end + blen));
      i = end + blen;
    }
    _cam = i >= _cam.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_cam, i));
    return (toClient: toClient.takeBytes(), toCamera: toCamera.takeBytes());
  }

  /// Адрес плеера → настоящий адрес камеры, без чужого Authorization.
  String cleanRequest(String head) {
    var h = head.replaceAllMapped(RegExp(r'(rtsps?://)([^/@\s]*@)?127\.0\.0\.1(:\d+)?', caseSensitive: false),
        (m) => '${m[1]}$host:$port');
    h = h.replaceAll(RegExp(r'^authorization:[^\r\n]*\r\n', caseSensitive: false, multiLine: true), '');
    return h;
  }

  String _withAuth(String head) {
    final c = _challenge;
    if (c == null || user.isEmpty) return head;
    final line = head.split('\r\n').first.split(' ');
    if (line.length < 2) return head;
    final auth = rtspAuthorization(c, line[0], line[1], user, password, ++_nc);
    if (auth == null) return head;
    return '${head.substring(0, head.length - 2)}Authorization: $auth\r\n\r\n';
  }

  static Uint8List _join(Uint8List a, List<int> b) =>
      a.isEmpty ? Uint8List.fromList(b) : (BytesBuilder(copy: false)..add(a)..add(b)).takeBytes();
}

/// Authorization для RTSP (uri — как в строке запроса, RFC 2326/2617).
String? rtspAuthorization(String challenge, String method, String uri, String user, String password, int nc) {
  final h = challenge.trim();
  if (h.toLowerCase().startsWith('basic')) return 'Basic ${base64.encode(utf8.encode('$user:$password'))}';
  if (!h.toLowerCase().startsWith('digest')) return null;
  final p = <String, String>{};
  for (final m in RegExp(r'(\w+)=("([^"]*)"|[^,\s]+)').allMatches(h.substring(6))) {
    p[m[1]!.toLowerCase()] = m[3] ?? m[2]!;
  }
  String md5s(String s) => md5.convert(utf8.encode(s)).toString();
  final realm = p['realm'] ?? '', nonce = p['nonce'] ?? '';
  final ha1 = md5s('$user:$realm:$password');
  final ha2 = md5s('$method:$uri');
  final auth = (p['qop'] ?? '').split(',').map((s) => s.trim()).contains('auth');
  final ncs = nc.toRadixString(16).padLeft(8, '0');
  final cn = md5s('$nc${DateTime.now().microsecondsSinceEpoch}').substring(0, 16);
  final resp = auth ? md5s('$ha1:$nonce:$ncs:$cn:auth:$ha2') : md5s('$ha1:$nonce:$ha2');
  return 'Digest username="$user", realm="$realm", nonce="$nonce", uri="$uri", response="$resp"'
      '${auth ? ', qop=auth, nc=$ncs, cnonce="$cn"' : ''}'
      '${p['opaque'] != null ? ', opaque="${p['opaque']}"' : ''}';
}
