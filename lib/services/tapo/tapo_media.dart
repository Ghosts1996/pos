import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'tapo_client.dart';
import 'tapo_crypto.dart';

/// Читает поток байт сокета кусками: «до разделителя» и «ровно N байт».
class _Reader {
  final _buf = BytesBuilder(copy: false);
  Uint8List _data = Uint8List(0);
  final _waiters = <Completer<void>>[];
  bool _done = false;
  Object? _error;
  late final StreamSubscription<Uint8List> _sub;

  _Reader(Stream<Uint8List> s) {
    _sub = s.listen((chunk) {
      _buf.add(chunk);
      _wake();
    }, onError: (Object e) {
      _error = e;
      _wake();
    }, onDone: () {
      _done = true;
      _wake();
    });
  }

  void _wake() {
    for (final w in List.of(_waiters)) {
      if (!w.isCompleted) w.complete();
    }
    _waiters.clear();
  }

  void _pull() {
    if (_buf.length > 0) {
      final more = _buf.takeBytes();
      _data = _data.isEmpty ? more : (BytesBuilder(copy: false)..add(_data)..add(more)).takeBytes();
    }
  }

  Future<void> _more(Duration timeout) async {
    if (_error != null) throw _error!;
    if (_done) throw const TapoException('Камера закрыла соединение');
    final c = Completer<void>();
    _waiters.add(c);
    await c.future.timeout(timeout, onTimeout: () => throw const TapoException('Камера перестала присылать видео'));
  }

  static int _find(Uint8List hay, List<int> needle, [int from = 0]) {
    outer:
    for (var i = from; i <= hay.length - needle.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (hay[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }

  /// Всё до разделителя включительно.
  Future<Uint8List> until(List<int> sep, {Duration timeout = const Duration(seconds: 20), int maxLen = 1 << 20}) async {
    var from = 0;
    while (true) {
      _pull();
      final i = _find(_data, sep, from);
      if (i >= 0) {
        final out = Uint8List.sublistView(_data, 0, i + sep.length);
        _data = Uint8List.sublistView(_data, i + sep.length);
        return Uint8List.fromList(out);
      }
      if (_data.length > maxLen) throw const TapoException('Камера прислала непонятные данные');
      from = max(0, _data.length - sep.length);
      await _more(timeout);
    }
  }

  /// Пропустить всё до разделителя (без копирования мусора).
  Future<void> skipUntil(List<int> sep, {Duration timeout = const Duration(seconds: 20)}) async {
    while (true) {
      _pull();
      final i = _find(_data, sep);
      if (i >= 0) {
        _data = Uint8List.sublistView(_data, i + sep.length);
        return;
      }
      if (_data.length > sep.length) _data = Uint8List.sublistView(_data, _data.length - sep.length);
      await _more(timeout);
    }
  }

  Future<Uint8List> exactly(int n, {Duration timeout = const Duration(seconds: 20)}) async {
    while (true) {
      _pull();
      if (_data.length >= n) {
        final out = Uint8List.fromList(Uint8List.sublistView(_data, 0, n));
        _data = Uint8List.sublistView(_data, n);
        return out;
      }
      await _more(timeout);
    }
  }

  Future<void> cancel() => _sub.cancel();
}

Map<String, String> _headers(String block) {
  final out = <String, String>{};
  for (final line in block.split('\r\n')) {
    final i = line.indexOf(':');
    if (i > 0) out[line.substring(0, i).trim().toLowerCase()] = line.substring(i + 1).trim();
  }
  return out;
}

/// Статус из строки ответа; у некоторых камер она начинается с мусора
/// («HTTP ERROR 401HTTP/1.0 200 OK»).
int _status(String line) {
  final i = line.lastIndexOf('HTTP/');
  final s = i >= 0 ? line.substring(i) : line;
  final parts = s.split(' ');
  return parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
}

/// Кусок записи, который камера прислала по порту 8800.
typedef TapoChunk = ({String type, Uint8List data, int? seq, int? session});

/// Скачивание записи с карты памяти камеры Tapo в файл MPEG-TS.
///
/// Порт 8800: вход HTTP Digest паролем аккаунта Tapo (MD5 или SHA-256 —
/// камера подсказывает сама, при отказе пробуем второй), ключ шифрования из
/// заголовка Key-Exchange, дальше — части multipart: JSON-ответы камеры и
/// куски видео (AES-CBC). Камера ждёт подтверждения каждые [window] кусков.
class TapoMediaSession {
  final String host;
  final int port;
  final String password;
  final int window;
  final Random _rnd;

  TapoMediaSession(this.host, this.password, {this.port = 8800, this.window = 50, Random? random}) : _rnd = random ?? Random.secure();

  static const _clientBoundary = '--client-stream-boundary--';

  Socket? _socket;
  _Reader? _reader;
  List<int> _deviceBoundary = utf8.encode('--device-stream-boundary--');
  TapoStreamCipher? _cipher;

  Future<void> _connect() async {
    try {
      _socket = await Socket.connect(host, port, timeout: const Duration(seconds: 10));
    } on SocketException {
      throw TapoException('Камера $host не отвечает на порту записи $port — касса должна быть в Wi-Fi заведения');
    }
    _reader = _Reader(_socket!);
  }

  void _writeHead(String firstLine, Map<String, String> headers) {
    final b = StringBuffer('$firstLine\r\n');
    headers.forEach((k, v) => b.write('$k: $v\r\n'));
    b.write('\r\n');
    _socket!.add(utf8.encode(b.toString()));
  }

  Map<String, String> get _streamHeaders => {
        'Content-Type': 'multipart/mixed;boundary=$_clientBoundary',
        'Connection': 'keep-alive',
        'Content-Length': '-1',
      };

  /// Вход на порт записи. [forceMd5] — второй заход, если SHA-256 не приняли.
  Future<void> start({bool forceMd5 = false}) async {
    await _connect();
    _writeHead('POST /stream HTTP/1.1', _streamHeaders);
    await _socket!.flush();
    var head = utf8.decode(await _reader!.until(const [13, 10, 13, 10]), allowMalformed: true);
    var lines = head.split('\r\n');
    final h1 = _headers(lines.skip(1).join('\r\n'));
    final www = h1['www-authenticate'] ?? '';
    if (www.isEmpty) throw const TapoException('Камера не попросила вход на порт записи');
    final auth = <String, String>{};
    final sp = www.indexOf(' ');
    for (final part in (sp >= 0 ? www.substring(sp + 1) : www).split(',')) {
      final i = part.indexOf('=');
      if (i > 0) auth[part.substring(0, i).trim()] = part.substring(i + 1).trim().replaceAll('"', '');
    }
    final skip = int.tryParse(h1['content-length'] ?? '') ?? 0;
    if (skip > 0 && skip < 65536) await _reader!.exactly(skip);
    final sha = !forceMd5 && auth['encrypt_type'] == '3';
    final hashed = sha ? sha256HexUpper(password) : md5HexUpper(password);
    final cnonce = randomHex(24, _rnd);
    final ha1 = md5Hex('admin:${auth['realm'] ?? ''}:$hashed');
    final ha2 = md5Hex('POST:/stream');
    final response = md5Hex('$ha1:${auth['nonce'] ?? ''}:00000001:$cnonce:auth:$ha2');
    final authorization = 'Digest username="admin",realm="${auth['realm'] ?? ''}",uri="/stream",algorithm=MD5,'
        'nonce="${auth['nonce'] ?? ''}",nc=00000001,cnonce="$cnonce",qop=auth,'
        'response="$response",opaque="${auth['opaque'] ?? ''}"';
    _writeHead('POST /stream HTTP/1.1', {..._streamHeaders, 'Authorization': authorization});
    await _socket!.flush();
    head = utf8.decode(await _reader!.until(const [13, 10, 13, 10]), allowMalformed: true);
    lines = head.split('\r\n');
    final status = _status(lines.first);
    if (status == 401) {
      await close();
      if (sha) return start(forceMd5: true);
      throw const TapoException('Неверный пароль аккаунта Tapo', code: -40209);
    }
    if (status != 200) {
      await close();
      throw TapoException('Камера не пустила к записи (код $status)');
    }
    final h2 = _headers(lines.skip(1).join('\r\n'));
    final kx = h2['key-exchange'];
    if (kx == null) {
      await close();
      throw const TapoException('Камера не прислала ключ записи');
    }
    final ct = h2['content-type'] ?? '';
    final bi = ct.indexOf('boundary=');
    if (bi >= 0) _deviceBoundary = utf8.encode(ct.substring(bi + 9).split(';').first.trim());
    _cipher = TapoStreamCipher.fromKeyExchange(kx, hashed);
  }

  /// Отправить JSON-запрос (как pytapo transceive): возвращает его seq.
  Future<int> request(Map<String, dynamic> params) async {
    final seq = 1000 + _rnd.nextInt(0x7fff - 1000);
    final body = utf8.encode(jsonEncode({'type': 'request', 'seq': seq, 'params': params}));
    final b = StringBuffer('--$_clientBoundary\r\n')
      ..write('Content-Type: application/json\r\n')
      ..write('Content-Length: ${body.length}\r\n')
      ..write('X-Data-Window-Size: $window\r\n\r\n');
    _socket!
      ..add(utf8.encode(b.toString()))
      ..add(body)
      ..add(const [13, 10]);
    await _socket!.flush();
    return seq;
  }

  Future<void> _ack(int session, int seq) async {
    final body = utf8.encode('{"type":"notification","params":{"event_type":"stream_sequence"}}');
    final b = StringBuffer('--$_clientBoundary\r\n')
      ..write('X-Session-Id: $session\r\n')
      ..write('X-Data-Received: ${window * (seq ~/ window)}\r\n')
      ..write('Content-Length: ${body.length}\r\n\r\n');
    _socket!
      ..add(utf8.encode(b.toString()))
      ..add(body);
    await _socket!.flush();
  }

  /// Следующий кусок от камеры (расшифрованный).
  Future<TapoChunk> next({Duration timeout = const Duration(seconds: 25)}) async {
    final r = _reader!;
    await r.skipUntil(_deviceBoundary, timeout: timeout);
    final block = utf8.decode(await r.until(const [13, 10, 13, 10], timeout: timeout), allowMalformed: true);
    final h = _headers(block);
    final len = int.tryParse(h['content-length'] ?? '') ?? 0;
    if (len < 0 || len > 16 << 20) throw const TapoException('Камера прислала слишком большой кусок');
    final type = h['content-type'] ?? '';
    final enc = (h['x-if-encrypt'] ?? '0').trim() == '1';
    var session = int.tryParse(h['x-session-id'] ?? '');
    var seq = int.tryParse(h['x-data-sequence'] ?? '');
    var data = await r.exactly(len, timeout: timeout);
    if (enc) {
      try {
        data = _cipher!.decrypt(data);
      } catch (_) {
        throw const TapoException('Запись не расшифровалась — проверьте пароль аккаунта Tapo');
      }
    }
    if (type.startsWith('application/json')) {
      try {
        final j = jsonDecode(utf8.decode(data));
        if (j is Map) {
          seq ??= int.tryParse('${j['seq'] ?? ''}');
          final p = j['params'];
          if (p is Map && p['session_id'] != null) session ??= int.tryParse('${p['session_id']}');
        }
      } catch (_) {}
    }
    if (seq != null && session != null && seq % window == 0 && seq > 0) await _ack(session, seq);
    return (type: type, data: data, seq: seq, session: session);
  }

  Future<void> close() async {
    await _reader?.cancel();
    try {
      await _socket?.close();
    } catch (_) {}
    _socket?.destroy();
    _socket = null;
    _reader = null;
  }
}

/// Сколько секунд видео пришло — по меткам времени PES (90 кГц).
class TsClock {
  /// Принятые метки (90 кГц): от первой — не дальше 30 минут, иначе мусор.
  int? _first, _min, _max;
  static const _mask = 0x1ffffffff;
  static const _window = 30 * 60 * 90000;

  double get seconds => (_min == null || _max == null) ? 0 : (_max! - _min!) / 90000.0;

  void feed(Uint8List ts) {
    for (var i = 0; i + 188 <= ts.length; i += 188) {
      if (ts[i] != 0x47) continue;
      // Пакеты идут подряд: следующий тоже начинается с 0x47 (иначе это не начало пакета).
      if (i + 188 < ts.length && ts[i + 188] != 0x47) continue;
      final pusi = (ts[i + 1] & 0x40) != 0;
      if (!pusi) continue;
      final afc = (ts[i + 3] >> 4) & 3;
      var p = i + 4;
      if (afc == 0 || afc == 2) continue;
      if (afc == 3) p += 1 + ts[p];
      if (p + 14 > i + 188) continue;
      if (ts[p] != 0 || ts[p + 1] != 0 || ts[p + 2] != 1) continue;
      final sid = ts[p + 3];
      if (sid < 0xe0 || sid > 0xef) continue; // только видео
      if ((ts[p + 6] & 0xc0) != 0x80) continue; // не заголовок PES
      if ((ts[p + 7] & 0x80) == 0) continue; // нет PTS
      final b = ts.sublist(p + 9, p + 14);
      if ((b[0] & 1) == 0 || (b[2] & 1) == 0 || (b[4] & 1) == 0) continue; // нет маркеров
      final pts = ((b[0] & 0x0e) << 29) | (b[1] << 22) | ((b[2] & 0xfe) << 14) | (b[3] << 7) | (b[4] >> 1);
      _first ??= pts;
      // Расстояние от первой метки со знаком (с учётом перехода через ноль).
      var d = (pts - _first!) & _mask;
      if (d > _mask ~/ 2) d -= _mask + 1;
      if (d.abs() > _window) continue;
      final v = _first! + d;
      if (_min == null || v < _min!) _min = v;
      if (_max == null || v > _max!) _max = v;
    }
  }
}
