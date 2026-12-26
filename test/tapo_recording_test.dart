import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/cam_relay.dart';
import 'package:hookah_pos/services/tapo/tapo_client.dart';
import 'package:hookah_pos/services/tapo/tapo_crypto.dart';
import 'package:hookah_pos/services/tapo/tapo_media.dart';
import 'package:hookah_pos/services/tapo/tapo_recording.dart';

// Запись момента с камеры Tapo: подставная камера умеет оба входа
// (защищённый encrypt_type 3 и новый TPAP на SPAKE2+), список записей и
// поток видео на порту записи с шифрованием и подтверждениями окна.
// Без testWidgets: в нём Flutter подменяет сеть заглушкой.

const _pwd = 'cloud#Pass1';
final _g = Pt(
  BigInt.parse('6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296', radix: 16),
  BigInt.parse('4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5', radix: 16),
);
final _mPt = decodePoint(_hex('02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f'));
final _nPt = decodePoint(_hex('03d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b49'));
final _order = BigInt.parse('FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551', radix: 16);
Uint8List _hex(String h) => Uint8List.fromList([for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
BigInt _big(List<int> b) => b.fold(BigInt.zero, (a, x) => (a << 8) | BigInt.from(x));
Uint8List _b32(BigInt v) {
  final o = Uint8List(32);
  for (var i = 31; i >= 0; i--) {
    o[i] = (v & BigInt.from(255)).toInt();
    v >>= 8;
  }
  return o;
}

List<int> _lp(List<List<int>> chunks) => [
      for (final c in chunks) ...[...(ByteData(8)..setUint64(0, c.length, Endian.little)).buffer.asUint8List(), ...c]
    ];

/// Подставная камера: управление (http) + порт записи.
class FakeTapo {
  final bool tpap;
  final int segStart, segEnd;
  late HttpServer http;
  late ServerSocket media;
  final requests = <String>[];
  final _seen = <int>[];
  int get acks => RegExp('stream_sequence').allMatches(utf8.decode(_seen, allowMalformed: true)).length;
  late List<Uint8List> videoChunks;

  // secure
  String? _cnonce, _nonce;
  Uint8List? _lsk, _ivb;
  // tpap
  BigInt? _w0, _w1, _y;
  Uint8List? _devRandom, _userRandom, _key, _tnonce;
  String? _stok;

  FakeTapo({required this.tpap, required this.segStart, required this.segEnd});

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen(_handle);
    media = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    media.listen(_mediaConn);
    videoChunks = [for (var i = 0; i < 120; i++) _bigChunk(i)];
  }

  Future<void> stop() async {
    await http.close(force: true);
    await media.close();
  }

  // ---------------------------------------------------------------- управление

  Future<void> _handle(HttpRequest req) async {
    final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    Object reply;
    if (req.uri.path == '/') {
      reply = _login(Map<String, dynamic>.from(jsonDecode(utf8.decode(body)) as Map));
    } else if (tpap) {
      final seq = ByteData.sublistView(Uint8List.fromList(body), 0, 4).getUint32(0);
      final plain = aesCcmDecrypt(_key!, _tn(seq), Uint8List.fromList(body.sublist(4)));
      final out = utf8.encode(jsonEncode(_api(Map<String, dynamic>.from(jsonDecode(utf8.decode(plain)) as Map))));
      final enc = aesCcmEncrypt(_key!, _tn(seq), Uint8List.fromList(out));
      req.response.add([...(ByteData(4)..setUint32(0, seq)).buffer.asUint8List(), ...enc]);
      await req.response.close();
      return;
    } else {
      final full = Map<String, dynamic>.from(jsonDecode(utf8.decode(body)) as Map);
      final hashed = sha256HexUpper(_pwd);
      final tag = sha256HexUpper('${sha256HexUpper('$hashed$_cnonce')}${utf8.decode(body)}${req.headers.value('Seq')}');
      if (req.headers.value('Tapo_tag') != tag) {
        reply = {'error_code': -40401};
      } else {
        final inner = aesCbcDecrypt(_lsk!, _ivb!, Uint8List.fromList(base64.decode('${full['params']['request']}')));
        final out = _api(Map<String, dynamic>.from(jsonDecode(utf8.decode(inner)) as Map));
        reply = {
          'error_code': 0,
          'result': {'response': base64.encode(aesCbcEncrypt(_lsk!, _ivb!, Uint8List.fromList(utf8.encode(jsonEncode(out)))))}
        };
      }
    }
    req.response.write(jsonEncode(reply));
    await req.response.close();
  }

  Uint8List _tn(int seq) => Uint8List.fromList([..._tnonce!.sublist(0, 8), ...(ByteData(4)..setUint32(0, seq)).buffer.asUint8List()]);

  Map<String, dynamic> _login(Map<String, dynamic> j) {
    final p = Map<String, dynamic>.from(j['params'] as Map);
    if (p['sub_method'] == 'discover') {
      return tpap
          ? {
              'error_code': 0,
              'result': {
                'tpap': {
                  'pake': [2],
                  'user_hash_type': 0
                }
              }
            }
          : {
              'error_code': -40413,
              'result': {
                'data': {
                  'encrypt_type': ['3']
                }
              }
            };
    }
    if (p['sub_method'] == 'pake_register') {
      _userRandom = Uint8List.fromList(base64.decode('${p['user_random']}'));
      _devRandom = Uint8List.fromList(List.generate(32, (i) => i * 3));
      final salt = Uint8List.fromList(List.generate(16, (i) => 200 - i));
      // Пароль в виде MD5 (первый вариант приложения), без extra_crypt.
      final dk = pbkdf2Sha256(utf8.encode(md5Hex(_pwd)), salt, 1000, 80);
      _w0 = _big(dk.sublist(0, 40)) % _order;
      _w1 = _big(dk.sublist(40)) % _order;
      _y = BigInt.parse('1234567890ABCDEF1234567890ABCDEF55', radix: 16);
      final bigY = ptAdd(ptMul(_y!, _g), ptMul(_w0!, _nPt))!;
      return {
        'error_code': 0,
        'result': {
          'dev_salt': base64.encode(salt),
          'iterations': 1000,
          'dev_share': base64.encode(encodePoint(bigY)),
          'dev_random': base64.encode(_devRandom!),
        }
      };
    }
    if (p['sub_method'] == 'pake_share') {
      final xb = base64.decode('${p['user_share']}');
      final bigX = decodePoint(xb);
      final bigY = ptAdd(ptMul(_y!, _g), ptMul(_w0!, _nPt))!;
      final z = ptMul(_y!, ptAdd(bigX, ptNeg(ptMul(_w0!, _mPt))))!;
      final v = ptMul(_y!, ptMul(_w1!, _g))!;
      final ctx = sha256Bytes([...utf8.encode('PAKE V1'), ..._userRandom!, ..._devRandom!]);
      final ke = sha256Bytes(_lp([ctx, [], [], encodePoint(_mPt), encodePoint(_nPt), xb, encodePoint(bigY), encodePoint(z), encodePoint(v), _b32(_w0!)]));
      final conf = hkdfSha256(ke, null, utf8.encode('ConfirmationKeys'), 64);
      final want = hmacSha256(conf.sublist(0, 32), encodePoint(bigY));
      if (base64.encode(want) != p['user_confirm']) return {'error_code': -40401};
      final shared = hkdfSha256(ke, null, utf8.encode('SharedKey'), 32);
      _key = hkdfSha256(shared, utf8.encode('tp-kdf-salt-aes128-key'), utf8.encode('tp-kdf-info-aes128-key'), 32).sublist(0, 16);
      _tnonce = hkdfSha256(shared, utf8.encode('tp-kdf-salt-aes128-iv'), utf8.encode('tp-kdf-info-aes128-iv'), 32).sublist(0, 12);
      _stok = 'tpapstok';
      return {
        'error_code': 0,
        'result': {
          'dev_confirm': base64.encode(hmacSha256(conf.sublist(32), xb)),
          'stok': _stok,
          'start_seq': 7,
          'expired': 3600,
        }
      };
    }
    if (tpap) return {'error_code': -40211};
    // Защищённый вход encrypt_type 3.
    final hashed = sha256HexUpper(_pwd);
    if (p['digest_passwd'] == null) {
      _cnonce = '${p['cnonce']}';
      _nonce = 'DEVNONCE0123';
      return {
        'error_code': -40413,
        'result': {
          'data': {
            'encrypt_type': ['3'],
            'nonce': _nonce,
            'device_confirm': '${sha256HexUpper('$_cnonce$hashed$_nonce')}$_nonce$_cnonce',
          }
        }
      };
    }
    final want = '${sha256HexUpper('$hashed$_cnonce$_nonce')}$_cnonce$_nonce';
    if (p['digest_passwd'] != want) return {'error_code': -40411};
    Uint8List tok(String t) => sha256Bytes(utf8.encode('$t$_cnonce$_nonce${sha256HexUpper('$_cnonce$hashed$_nonce')}')).sublist(0, 16);
    _lsk = tok('lsk');
    _ivb = tok('ivb');
    return {
      'error_code': 0,
      'result': {'stok': 'securestok', 'start_seq': 500, 'user_group': 'root'}
    };
  }

  Map<String, dynamic> _api(Map<String, dynamic> j) {
    final reqs = (j['params']['requests'] as List).cast<Map>();
    final r = reqs.first;
    requests.add('${r['method']}');
    Object result;
    switch (r['method']) {
      case 'getUserID':
        result = {'user_id': 31337};
      case 'getClockStatus':
        result = {
          'system': {
            'clock_status': {'seconds_from_1970': DateTime.now().millisecondsSinceEpoch ~/ 1000 - 3600}
          }
        };
      case 'searchVideoOfDay':
        result = {
          'playback': {
            'search_video_results': [
              {
                'video0': {'startTime': segStart, 'endTime': segEnd}
              }
            ]
          }
        };
      default:
        result = {};
    }
    return {
      'error_code': 0,
      'result': {
        'responses': [
          {'method': r['method'], 'result': result, 'error_code': 0}
        ]
      }
    };
  }

  // ---------------------------------------------------------------- порт записи

  /// Кусок как у камеры: пакет с меткой времени и пустые пакеты (PID 0x1FFF).
  static Uint8List _bigChunk(int i) {
    final out = BytesBuilder()..add(_tsChunk(i));
    final nul = Uint8List(188)
      ..fillRange(0, 188, 0xff)
      ..[0] = 0x47
      ..[1] = 0x1f
      ..[2] = 0xff
      ..[3] = 0x10;
    for (var k = 0; k < 199; k++) {
      out.add(nul);
    }
    return out.toBytes();
  }

  static Uint8List _tsChunk(int i) {
    // Один пакет TS 188 байт: PES видео с PTS = i * 0,5 с.
    final pts = 90000 + i * 45000;
    final p = Uint8List(188)..fillRange(0, 188, 0xff);
    p[0] = 0x47;
    p[1] = 0x41; // начало PES
    p[2] = 0x00;
    p[3] = 0x10;
    final pes = [
      0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5,
      0x21 | ((pts >> 29) & 0x0e), (pts >> 22) & 0xff, 0x01 | ((pts >> 14) & 0xfe), (pts >> 7) & 0xff, 0x01 | ((pts << 1) & 0xfe),
    ];
    p.setRange(4, 4 + pes.length, pes);
    return p;
  }

  Future<void> _mediaConn(Socket s) async {
    final buf = <int>[];
    final got = StreamController<void>.broadcast();
    s.listen((d) {
      buf.addAll(d);
      _seen.addAll(d);
      got.add(null);
    }, onDone: () => got.close());
    Future<String> head() async {
      while (true) {
        final i = utf8.decode(buf, allowMalformed: true).indexOf('\r\n\r\n');
        if (i >= 0) {
          final h = utf8.decode(buf.sublist(0, i + 4));
          buf.removeRange(0, utf8.encode(h).length);
          return h;
        }
        await got.stream.first;
      }
    }

    await head();
    s.write('HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Digest realm="TP-Link IP-Camera",nonce="srvnonce",opaque="op1",encrypt_type="3"\r\n\r\n');
    final second = await head();
    final auth = RegExp(r'cnonce="([^"]+)".*response="([^"]+)"').firstMatch(second);
    final ha1 = md5Hex('admin:TP-Link IP-Camera:${sha256HexUpper(_pwd)}');
    final want = md5Hex('$ha1:srvnonce:00000001:${auth?[1]}:auth:${md5Hex('POST:/stream')}');
    if (auth == null || auth[2] != want) {
      s.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
      await s.close();
      return;
    }
    s.write('HTTP/1.1 200 OK\r\nContent-Type: multipart/mixed;boundary=--device-stream-boundary--\r\nKey-Exchange: username="admin" nonce="KEYNONCE42"\r\n\r\n');
    final part = await head();
    final len = int.parse(RegExp(r'Content-Length: (\d+)').firstMatch(part)![1]!);
    while (buf.length < len) {
      await got.stream.first;
    }
    final reqJson = jsonDecode(utf8.decode(buf.sublist(0, len)));
    buf.removeRange(0, len);
    requests.add('media:${(reqJson['params'] as Map).keys.firstWhere((k) => k != 'method')}');
    final cipher = TapoStreamCipher.fromKeyExchange('username="admin" nonce="KEYNONCE42"', sha256HexUpper(_pwd));
    void partOut(String type, List<int> data, {bool enc = false, int? seq}) {
      final body = enc ? cipher.encrypt(Uint8List.fromList(data)) : data;
      s.add(utf8.encode('--device-stream-boundary--\r\nContent-Type: $type\r\nContent-Length: ${body.length}\r\n'
          'X-If-Encrypt: ${enc ? 1 : 0}\r\nX-Session-Id: 77\r\n${seq != null ? 'X-Data-Sequence: $seq\r\n' : ''}\r\n'));
      s.add(body);
      s.add(utf8.encode('\r\n'));
    }

    partOut('application/json', utf8.encode(jsonEncode({'type': 'response', 'seq': reqJson['seq'], 'params': {'error_code': 0, 'session_id': 77}})));
    for (var i = 0; i < videoChunks.length; i++) {
      partOut('video/mp2t', videoChunks[i], enc: true, seq: i + 1);
    }
    partOut('application/json', utf8.encode(jsonEncode({'type': 'notification', 'params': {'event_type': 'stream_status', 'status': 'finished'}})));
    await s.flush();
    // подтверждения окна от кассы
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await s.close();
  }
}

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tapo');
    TapoRecording.cacheDir = tmp;
    TapoRecording.scheme = 'http';
  });
  tearDown(() async {
    TapoRecording.scheme = 'https';
    TapoRecording.controlPort = 443;
    TapoRecording.mediaPort = 8800;
    TapoRecording.cacheDir = null;
    await tmp.delete(recursive: true);
  });

  for (final tpap in [false, true]) {
    test('${tpap ? 'новая прошивка (TPAP)' : 'защищённый вход'}: момент события скачан и расшифрован', () async {
      final now = DateTime.now();
      final camNow = now.millisecondsSinceEpoch ~/ 1000 - 3600; // часы камеры отстают на час
      final cam = FakeTapo(tpap: tpap, segStart: camNow - 3600, segEnd: camNow - 30);
      await cam.start();
      addTearDown(cam.stop);
      TapoRecording.controlPort = cam.http.port;
      TapoRecording.mediaPort = cam.media.port;
      final statuses = <String>[];
      final clip = await TapoRecording.fetch(
        host: '127.0.0.1',
        password: _pwd,
        at: now.subtract(const Duration(minutes: 5)),
        now: now,
        onStatus: statuses.add,
      );
      expect(cam.requests, containsAll(['getClockStatus', 'searchVideoOfDay', 'getUserID', 'media:download']));
      final bytes = await clip.file.readAsBytes();
      expect(bytes, [for (final c in cam.videoChunks) ...c], reason: 'файл = расшифрованные куски подряд');
      expect(clip.seconds, closeTo(59.5, 0.01));
      expect(clip.method, 'download');
      expect(clip.bytes, 120 * 200 * 188);
      // Начало отрезка — за 7 секунд до события, по часам кассы.
      expect(clip.start.difference(now.subtract(const Duration(minutes: 5))).inSeconds, inInclusiveRange(-8, -6));
      expect(cam.acks, greaterThanOrEqualTo(2), reason: 'касса подтверждает окна по 50 кусков');
      expect(statuses.last, 'Готово');
    });
  }

  test('касса не в сети камеры: запись идёт через устройство в заведении', () async {
    final now = DateTime.now(), camNow = now.millisecondsSinceEpoch ~/ 1000 - 3600;
    final cam = FakeTapo(tpap: true, segStart: camNow - 3600, segEnd: camNow - 30);
    await cam.start();
    addTearDown(cam.stop);
    final reach = CamRelay.canReach, via = TapoRecording.viaVenue;
    addTearDown(() {
      CamRelay.canReach = reach;
      TapoRecording.viaVenue = via;
    });
    CamRelay.canReach = (_, __) async => false;
    final asked = <Object>[];
    TapoRecording.viaVenue = (host, ports) async {
      asked.addAll([host, ...ports]);
      return [cam.http.port, cam.media.port];
    };
    TapoRecording.controlPort = 443;
    final clip = await TapoRecording.fetch(
        host: '192.168.0.154', password: _pwd, at: now.subtract(const Duration(minutes: 5)), now: now);
    expect(asked, ['192.168.0.154', 443, 8800]);
    expect(clip.bytes, 120 * 200 * 188);

    // В заведении никто не раздаёт — что включить и где.
    TapoRecording.viaVenue = (_, __) async => throw 'нет ответа';
    await expectLater(
      TapoRecording.fetch(host: '192.168.0.154', password: _pwd, at: now.subtract(const Duration(minutes: 5)), now: now),
      throwsA(isA<TapoException>().having((e) => e.message, 'm', contains('Раздавать камеры'))),
    );
  });

  test('на это время записи нет — понятная причина', () async {
    final now = DateTime.now();
    final camNow = now.millisecondsSinceEpoch ~/ 1000 - 3600;
    final cam = FakeTapo(tpap: false, segStart: camNow - 100, segEnd: camNow - 30);
    await cam.start();
    addTearDown(cam.stop);
    TapoRecording.controlPort = cam.http.port;
    TapoRecording.mediaPort = cam.media.port;
    await expectLater(
      TapoRecording.fetch(host: '127.0.0.1', password: _pwd, at: now.subtract(const Duration(hours: 2)), now: now),
      throwsA(isA<TapoException>().having((e) => e.message, 'm', contains('нет записи на это время'))),
    );
  });

  test('слишком свежий момент — «откройте через минуту»', () async {
    final now = DateTime.now();
    final cam = FakeTapo(tpap: false, segStart: 0, segEnd: 1);
    await cam.start();
    addTearDown(cam.stop);
    TapoRecording.controlPort = cam.http.port;
    TapoRecording.mediaPort = cam.media.port;
    await expectLater(
      TapoRecording.fetch(host: '127.0.0.1', password: _pwd, at: now.subtract(const Duration(seconds: 10)), now: now),
      throwsA(isA<TapoException>().having((e) => e.message, 'm', contains('через минуту'))),
    );
  });

  test('неверный пароль — понятно и без лишних попыток', () async {
    final cam = FakeTapo(tpap: false, segStart: 0, segEnd: 1);
    await cam.start();
    addTearDown(cam.stop);
    final c = TapoClient('127.0.0.1', 'wrong', port: cam.http.port, scheme: 'http', random: Random(1));
    await expectLater(c.login(), throwsA(isA<TapoException>().having((e) => e.message, 'm', contains('Неверный пароль'))));
  });

  test('мусор в потоке не ломает длительность (раньше запись обрывалась сразу)', () {
    final clock = TsClock();
    clock.feed(FakeTapo._bigChunk(0));
    // Метка «назад во времени» (B-кадр) и случайный пакет с чужой меткой.
    final back = FakeTapo._tsChunk(0);
    final garbage = Uint8List.fromList(back)..[13] = 0xff;
    clock.feed(Uint8List.fromList([...FakeTapo._tsChunk(3), ...garbage, ...FakeTapo._tsChunk(1)]));
    expect(clock.seconds, closeTo(1.5, 0.01));
  });

  test('длительность по меткам PTS', () {
    final clock = TsClock();
    for (var i = 0; i < 5; i++) {
      clock.feed(FakeTapo._tsChunk(i));
    }
    expect(clock.seconds, 2.0);
  });
}
