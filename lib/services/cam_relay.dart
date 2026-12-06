import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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

    ch.onDataChannelState = (s) async {
      if (s == RTCDataChannelState.RTCDataChannelOpen) {
        final c = await CameraSecrets.of(host);
        send(frame(_creds, 0, utf8.encode(jsonEncode({'user': c?['user'] ?? '', 'pass': c?['password'] ?? ''}))));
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
          final s = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
          sockets[f.id] = s;
          late StreamSubscription sub;
          sub = s.listen((chunk) async {
            for (var i = 0; i < chunk.length; i += 16000) {
              send(frame(_data, f.id, chunk.sublist(i, min(i + 16000, chunk.length))));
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
            send(frame(_close, f.id));
          }, onError: (_) {
            sockets.remove(f.id);
            send(frame(_close, f.id));
          });
        } catch (_) {
          send(frame(_close, f.id));
        }
      } else if (f.type == _data) {
        sockets[f.id]?.add(f.body);
      } else if (f.type == _close) {
        sockets.remove(f.id)?.destroy();
      }
    };
  }

  // ------------------------------------------------- смотрящая касса
  final _mine = <String>{};
  final _tunnels = <String, _Tunnel>{};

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
  var _next = 1;
  String _user = '', _pass = '';
  bool alive = false;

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
        _socks[f.id]?.add(f.body);
      } else if (f.type == CamRelay._close) {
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
      _send(CamRelay.frame(CamRelay._open, id));
      s.listen((chunk) {
        for (var i = 0; i < chunk.length; i += 16000) {
          _send(CamRelay.frame(CamRelay._data, id, chunk.sublist(i, min(i + 16000, chunk.length))));
        }
      }, onDone: () {
        _socks.remove(id);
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
