import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Где устройство видно снаружи: адрес, порты (у строгой сети — свой на
/// каждого собеседника) и строгая ли она.
class NatInfo {
  final String ip;
  final List<int> ports;
  final bool strict;
  const NatInfo(this.ip, this.ports, this.strict);

  Map<String, dynamic> toMap() => {'ip': ip, 'ports': ports, 'strict': strict};
  static NatInfo? from(Object? m) {
    if (m is! Map) return null;
    final ip = '${m['ip'] ?? ''}';
    final ports = [
      for (final p in (m['ports'] as List? ?? const []))
        if (p is num && p >= 1024 && p <= 65535) p.toInt()
    ];
    if (InternetAddress.tryParse(ip)?.type != InternetAddressType.IPv4 || ports.isEmpty) return null;
    return NatInfo(ip, ports.take(4).toList(), m['strict'] == true);
  }
}

/// Прямая дорога между двумя устройствами, когда одно из них за строгой
/// сетью (мобильный оператор): обычный WebRTC там не соединяется, а видео
/// через сервер ZalPOS мы не пускаем.
///
/// Строгая сеть даёт каждому соединению новый случайный порт. Поэтому
/// строгая сторона разом открывает [_doors] соединений к другой, а та быстро
/// стучит в случайные порты её адреса: 200 дверей и 1800 попыток — почти
/// всегда встретятся за несколько секунд. Найденную дорогу [HolePunch]
/// отдаёт WebRTC как местный адрес: пакеты он просто перекладывает, видео в
/// них уже зашифровано.
class HolePunch {
  static const _doors = 200, _knocks = 1800;
  static const _mark = [0x5a, 0x4c, 0x50, 0x31]; // «ZLP1» — не похоже ни на STUN, ни на DTLS

  /// Кто скажет, как нас видно снаружи: нужны два разных адреса.
  static List<({String host, int port})> stun = const [
    (host: 'pii.zalpos.ru', port: 3478),
    (host: 'stun.sipnet.ru', port: 3478),
  ];

  final NatInfo me;
  final RawDatagramSocket _main;
  final _socks = <RawDatagramSocket>[];
  RawDatagramSocket? _inner; // сюда пишет WebRTC этого устройства
  RawDatagramSocket? _way;
  InternetAddress? _peerIp;
  int _peerPort = 0;
  InternetAddress? _appIp;
  int _appPort = 0;
  bool _closed = false;
  void Function(RawDatagramSocket, Datagram)? _onMain;

  HolePunch._(this.me, this._main);

  static Future<HolePunch?> prepare() async {
    RawDatagramSocket? s;
    try {
      s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final seen = <({String ip, int port})>[];
      final waiting = <int, Completer<({String ip, int port})?>>{};
      HolePunch? made;
      s.listen((e) {
        if (e != RawSocketEvent.read) return;
        for (var d = s!.receive(); d != null; d = s.receive()) {
          final id = d.data.length >= 20 ? d.data[19] : -1;
          final w = waiting[id];
          if (w != null && !w.isCompleted && d.data[0] == 1 && d.data[1] == 1) {
            w.complete(mapped(d.data));
          } else {
            made?._onMain?.call(s, d);
          }
        }
      }, onError: (Object _) {});
      await Future.wait([
        for (var i = 0; i < stun.length; i++)
          () async {
            try {
              final a = (await InternetAddress.lookup(stun[i].host, type: InternetAddressType.IPv4)
                      .timeout(const Duration(seconds: 3)))
                  .first;
              final c = waiting[i] = Completer();
              final req = Uint8List(20);
              ByteData.sublistView(req)
                ..setUint16(0, 1)
                ..setUint32(4, 0x2112A442);
              final rnd = Random.secure();
              for (var k = 8; k < 19; k++) {
                req[k] = rnd.nextInt(256);
              }
              req[19] = i;
              for (var t = 0; t < 4 && !c.isCompleted; t++) {
                s!.send(req, a, stun[i].port);
                await Future.any([c.future, Future<void>.delayed(const Duration(milliseconds: 500))]);
              }
              final m = c.isCompleted ? await c.future : null;
              if (m != null) seen.add(m);
            } catch (_) {}
          }()
      ]);
      if (seen.isEmpty) {
        s.close();
        return null;
      }
      final ports = {for (final x in seen) x.port}.toList();
      // Одному свидетелю веры нет: считаем сеть строгой, так надёжнее.
      return made = HolePunch._(NatInfo(seen.first.ip, ports, ports.length > 1 || seen.length < 2), s);
    } catch (_) {
      s?.close();
      return null;
    }
  }

  /// Адрес и порт из ответа STUN.
  static ({String ip, int port})? mapped(Uint8List m) {
    if (m.length < 20) return null;
    final bd = ByteData.sublistView(m);
    for (var i = 20; i + 4 <= m.length;) {
      final type = bd.getUint16(i), len = bd.getUint16(i + 2);
      if (i + 4 + len > m.length) return null;
      if ((type == 0x20 || type == 1) && len >= 8 && m[i + 5] == 1) {
        final x = type == 0x20;
        final port = bd.getUint16(i + 6) ^ (x ? 0x2112 : 0);
        final ip = bd.getUint32(i + 8) ^ (x ? 0x2112A442 : 0);
        return (ip: [24, 16, 8, 0].map((s) => (ip >> s) & 255).join('.'), port: port);
      }
      i += 4 + ((len + 3) & ~3);
    }
    return null;
  }

  /// Искать дорогу к [peer]; [token] — общий у обеих сторон (номер просьбы).
  /// → порт на этом устройстве, куда WebRTC шлёт пакеты другой стороне.
  Future<int?> find(NatInfo peer, String token, {Duration limit = const Duration(seconds: 14)}) async {
    if (_closed) return null;
    final ip = InternetAddress(peer.ip);
    Uint8List say(int kind) => Uint8List.fromList([..._mark, kind, ...utf8.encode(token)]);
    final hello = say(1), ack = say(2);

    void got(RawDatagramSocket s, Datagram d) {
      if (_way != null) {
        if (identical(s, _way) && d.address.address == _peerIp!.address && d.port == _peerPort) _fromPeer(d.data, s, hello, ack);
        return;
      }
      final b = d.data;
      if (d.address.address != ip.address || b.length != hello.length || !_same(b, hello) || b[4] < 1 || b[4] > 2) return;
      if (b[4] == 1 && !me.strict && peer.strict) {
        // Дверей много, выбирает строгая сторона: ждём, какую она подтвердит.
        s.send(hello, d.address, d.port);
        return;
      }
      _take(s, d.address, d.port);
      // Подтверждаем несколько раз: один пакет может пропасть.
      for (var i = 0; i < 6; i++) {
        Future<void>.delayed(Duration(milliseconds: 250 * i), () {
          if (!_closed) s.send(ack, d.address, d.port);
        });
      }
    }

    _onMain = got;
    if (me.strict && !peer.strict) {
      for (var i = 0; i < _doors && !_closed; i++) {
        try {
          final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
          _socks.add(s);
          s.listen((e) {
            if (e != RawSocketEvent.read) return;
            for (var d = s.receive(); d != null; d = s.receive()) {
              got(s, d);
            }
          }, onError: (Object _) {});
          s.send(hello, ip, peer.ports.first);
        } catch (_) {
          break; // больше система не даёт — сколько есть
        }
      }
    }
    final until = DateTime.now().add(limit);
    final rnd = Random();
    final near = peer.ports;
    var n = 0;
    while (!_closed && _way == null && DateTime.now().isBefore(until)) {
      if (!me.strict && peer.strict && n < _knocks) {
        for (var i = 0; i < 6; i++, n++) {
          // Операторы часто выдают порты подряд — сначала рядом с увиденными.
          final p = n < 400 ? near[n % near.length] + (n ~/ near.length ~/ 2 + 1) * (n.isEven ? 1 : -1) : 1024 + rnd.nextInt(64512);
          if (p >= 1024 && p <= 65535) _main.send(hello, ip, p);
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
      } else {
        for (final p in near) {
          _main.send(hello, ip, p);
        }
        for (final s in _socks) {
          s.send(hello, ip, near.first);
        }
        await Future<void>.delayed(const Duration(milliseconds: 900));
      }
    }
    if (_way == null) return null;
    final inner = _inner = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    inner.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (var d = inner.receive(); d != null; d = inner.receive()) {
        _appIp = d.address;
        _appPort = d.port;
        _way?.send(d.data, _peerIp!, _peerPort);
      }
    }, onError: (Object _) {});
    return inner.port;
  }

  void _take(RawDatagramSocket s, InternetAddress ip, int port) {
    _way = s;
    _peerIp = ip;
    _peerPort = port;
    for (final x in _socks) {
      if (!identical(x, s)) x.close();
    }
    _socks.removeWhere((x) => !identical(x, s));
  }

  void _fromPeer(Uint8List b, RawDatagramSocket s, Uint8List hello, Uint8List ack) {
    if (b.length == hello.length && _same(b, hello)) {
      if (b[4] == 1) s.send(ack, _peerIp!, _peerPort);
      return;
    }
    final a = _appIp;
    if (a != null) _inner?.send(b, a, _appPort);
  }

  /// Наш пакет этой просьбы, любой из двух видов.
  static bool _same(Uint8List a, Uint8List b) {
    for (var i = 0; i < b.length; i++) {
      if (i == 4) continue;
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void close() {
    _closed = true;
    _main.close();
    for (final s in _socks) {
      s.close();
    }
    _socks.clear();
    _inner?.close();
  }
}
