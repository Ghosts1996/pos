import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'tapo_crypto.dart';

/// Ошибка камеры Tapo — текст уже для сотрудника.
class TapoException implements Exception {
  final String message;
  final int? code;
  const TapoException(this.message, {this.code});
  @override
  String toString() => message;
}

/// Понятный текст по коду ошибки камеры.
String tapoErrorText(int? code) => switch (code) {
      -40401 || -40421 => 'Камера закрыла вход — попробуйте ещё раз',
      -40209 || -40418 || -40411 => 'Неверный пароль аккаунта Tapo',
      -40404 || -40408 => 'Камера временно закрыла вход после неудачных попыток — подождите 30 минут',
      -52405 || -52407 || -52417 || -52435 => 'Камеру сейчас смотрят в приложении Tapo — закройте его и повторите',
      -52409 || -71114 || -1104 || -52422 => 'В камере нет карты памяти или она не работает',
      -71115 => 'Карта памяти камеры загружается — повторите через минуту',
      -71105 => 'На карте памяти нет записи на это время',
      -64324 => 'У камеры включён режим конфиденциальности — запись не ведётся',
      _ => 'Камера ответила ошибкой${code == null ? '' : ' $code'}',
    };

/// Управление камерой Tapo по сети заведения: вход и команды.
///
/// Три способа входа (камера сама говорит, какой ей нужен): новый TPAP
/// (SPAKE2+, свежие прошивки), «защищённый» encrypt_type 3 и старый — по
/// хешу пароля. Пароль — от аккаунта Tapo (так камера пускает к записям),
/// пользователь всегда «admin». Неудачные входы камера считает и после
/// нескольких закрывает вход на время — поэтому лишних попыток не делаем
/// и держим вход на устройстве, пока камера его не закроет.
class TapoClient {
  final String host;
  final int port;
  final String password;

  /// Тесты: http вместо https.
  final String scheme;
  final Random _rnd;

  TapoClient(this.host, this.password, {this.port = 443, this.scheme = 'https', Random? random})
      : _rnd = random ?? Random.secure();

  static final _sessions = <String, TapoClient>{};

  /// Один вход на камеру и пароль на всё время работы кассы.
  static TapoClient forCamera(String host, String password, {int port = 443}) {
    final key = '$host:$port:${md5Hex(password)}';
    return _sessions[key] ??= TapoClient(host, password, port: port);
  }

  static void forgetAll() => _sessions.clear();

  late final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    // У камеры свой сертификат; ходим только на адрес, который вписали сами.
    ..badCertificateCallback = (cert, h, p) => h == host;

  String get _base => '$scheme://$host:$port';

  // ---- состояние входа
  String _mode = ''; // tpap | secure | plain
  String? _stok;
  int? _seq;
  // secure
  String _cnonce = '';
  String _hashedPwd = '';
  Uint8List? _lsk, _ivb;
  // tpap
  Uint8List? _key, _nonce;
  DateTime _expires = DateTime.fromMillisecondsSinceEpoch(0);
  int? _passIndex;
  Map<String, dynamic>? _tpapInfo;

  bool get loggedIn => _stok != null && (_mode != 'tpap' || DateTime.now().isBefore(_expires));
  String get loginMode => _mode;

  Future<Map<String, dynamic>> _postJson(String path, Map<String, dynamic> body, {Map<String, String>? extra}) async {
    final req = await _http.postUrl(Uri.parse('$_base$path')).timeout(const Duration(seconds: 12));
    req.headers
      ..set('Referer', _base)
      ..set('Accept', 'application/json')
      ..set('User-Agent', 'Tapo CameraClient Android')
      ..set('requestByApp', 'true')
      ..contentType = ContentType('application', 'json', charset: 'utf-8');
    extra?.forEach(req.headers.set);
    final data = utf8.encode(jsonEncode(body));
    req.contentLength = data.length;
    req.add(data);
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await utf8.decodeStream(res).timeout(const Duration(seconds: 15));
    try {
      final j = jsonDecode(text);
      return j is Map ? Map<String, dynamic>.from(j) : <String, dynamic>{};
    } catch (_) {
      throw TapoException('Камера ответила непонятно (код ${res.statusCode})');
    }
  }

  static int? _code(Map<String, dynamic> j) => j['error_code'] is int ? j['error_code'] as int : int.tryParse('${j['error_code'] ?? ''}');

  static int _secLeft(Map<String, dynamic> j) {
    for (final h in [j['error_info'], j['data'], (j['result'] is Map ? j['result']['data'] : null)]) {
      if (h is Map) {
        final s = int.tryParse('${h['sec_left'] ?? 0}') ?? 0;
        if (s > 0) return s;
      }
    }
    return 0;
  }

  // ------------------------------------------------------------------ вход

  Future<void> login() async {
    if (password.isEmpty) throw const TapoException('Впишите пароль аккаунта Tapo');
    // Какой вход нужен — камера говорит сама.
    Map<String, dynamic>? disc;
    try {
      disc = await _postJson('/', {
        'method': 'login',
        'params': {'sub_method': 'discover'}
      });
    } on SocketException {
      throw TapoException('Камера $host не отвечает — касса должна быть в Wi-Fi заведения');
    } on TimeoutException {
      throw TapoException('Камера $host не отвечает — касса должна быть в Wi-Fi заведения');
    } on HandshakeException {
      throw TapoException('Камера $host не отвечает по защищённому каналу');
    }
    final tpap = disc['result'] is Map ? (disc['result'] as Map)['tpap'] : null;
    if (tpap is Map && (tpap['pake'] is List) && (tpap['pake'] as List).contains(2)) {
      _tpapInfo = Map<String, dynamic>.from(tpap);
      return _loginTpap();
    }
    final legacy = _code(disc) == -40413 && _offers3(disc);
    if (legacy) return _loginSecure();
    // Проба старого входа: -40211 — камере нужен TPAP, -40413 с «3» — защищённый.
    final probe = await _postJson('/', {
      'method': 'login',
      'params': {'encrypt_type': '3', 'username': 'admin', 'cnonce': randomHex(8, _rnd).toUpperCase()}
    });
    if (_code(probe) == -40211) {
      _tpapInfo = const {};
      return _loginTpap();
    }
    if (_code(probe) == -40413 && _offers3(probe)) return _loginSecure();
    return _loginPlain();
  }

  static bool _offers3(Map<String, dynamic> j) {
    final r = j['result'];
    final d = r is Map ? r['data'] : null;
    final e = d is Map ? d['encrypt_type'] : null;
    return e is List ? e.map((x) => '$x').contains('3') : '$e'.contains('3');
  }

  Future<void> _loginPlain() async {
    final r = await _postJson('/', {
      'method': 'login',
      'params': {'hashed': true, 'password': md5HexUpper(password), 'username': 'admin'}
    });
    _checkSuspended(r);
    final stok = r['result'] is Map ? (r['result'] as Map)['stok'] : null;
    if (stok == null) throw TapoException(tapoErrorText(_code(r) ?? -40209), code: _code(r));
    _mode = 'plain';
    _stok = '$stok';
  }

  void _checkSuspended(Map<String, dynamic> r) {
    final s = _secLeft(r);
    if (s > 0) throw TapoException('Камера временно закрыла вход — повторите через ${(s / 60).ceil()} мин.', code: -40404);
  }

  Future<void> _loginSecure() async {
    _cnonce = randomHex(8, _rnd).toUpperCase();
    final first = await _postJson('/', {
      'method': 'login',
      'params': {'cnonce': _cnonce, 'encrypt_type': '3', 'username': 'admin'}
    });
    _checkSuspended(first);
    final data = first['result'] is Map ? (first['result'] as Map)['data'] : null;
    if (data is! Map || data['nonce'] == null || data['device_confirm'] == null) {
      throw TapoException(tapoErrorText(_code(first)), code: _code(first));
    }
    final nonce = '${data['nonce']}';
    final confirm = '${data['device_confirm']}';
    final sha = sha256HexUpper(password), md5 = md5HexUpper(password);
    String probe(String hashed) => '${sha256HexUpper('$_cnonce$hashed$nonce')}$nonce$_cnonce';
    if (confirm == probe(sha)) {
      _hashedPwd = sha;
    } else if (confirm == probe(md5)) {
      _hashedPwd = md5;
    } else {
      throw const TapoException('Неверный пароль аккаунта Tapo', code: -40209);
    }
    final digest = '${sha256HexUpper('$_hashedPwd$_cnonce$nonce')}$_cnonce$nonce';
    final r = await _postJson('/', {
      'method': 'login',
      'params': {'cnonce': _cnonce, 'encrypt_type': '3', 'digest_passwd': digest, 'username': 'admin'}
    });
    _checkSuspended(r);
    final res = r['result'];
    if (res is! Map || res['stok'] == null) throw TapoException(tapoErrorText(_code(r)), code: _code(r));
    if (res['user_group'] != null && res['user_group'] != 'root') {
      throw const TapoException('Нужен пароль аккаунта Tapo владельца камеры, а не гостевой учётной записи');
    }
    Uint8List token(String type) {
      final hashedKey = sha256HexUpper('$_cnonce$_hashedPwd$nonce');
      return Uint8List.sublistView(sha256Bytes(utf8.encode('$type$_cnonce$nonce$hashedKey')), 0, 16);
    }

    _lsk = token('lsk');
    _ivb = token('ivb');
    _seq = int.tryParse('${res['start_seq']}');
    _stok = '${res['stok']}';
    _mode = 'secure';
  }

  Future<void> _loginTpap() async {
    final username = (_tpapInfo?['user_hash_type'] == 1) ? sha256HexUpper('admin') : md5Hex('admin');
    final passcodes = [md5Hex(password), sha256HexUpper(password)];
    final tries = _passIndex != null ? [_passIndex!] : [0, 1];
    TapoException? last;
    for (final i in tries) {
      try {
        await _tpapWith(username, passcodes[i]);
        _passIndex = i;
        _mode = 'tpap';
        return;
      } on TapoException catch (e) {
        last = e;
        if (e.code != -40401) rethrow; // неверный пароль — пробуем второй вид, другое — сразу
      }
    }
    throw TapoException('Неверный пароль аккаунта Tapo', code: last?.code);
  }

  Future<void> _tpapWith(String username, String passcode) async {
    final userRandom = base64.encode(randomBytes(32, _rnd));
    final reg = await _postJson('/', {
      'method': 'login',
      'params': {
        'sub_method': 'pake_register',
        'username': username,
        'user_random': userRandom,
        'cipher_suites': [1],
        'encryption': ['aes_128_ccm'],
        'passcode_type': 'userpw',
      }
    });
    if (reg['result'] is! Map) {
      _checkSuspended(reg);
      throw TapoException(tapoErrorText(_code(reg)), code: _code(reg));
    }
    final result = Map<String, dynamic>.from(reg['result'] as Map);
    final credential = applyExtraCrypt(passcode, result['extra_crypt'] is Map ? Map<String, dynamic>.from(result['extra_crypt'] as Map) : null);
    final client = Spake2pClient(result, userRandom, credential, Spake2pClient.randomScalar(_rnd));
    final share = await _postJson('/', {
      'method': 'login',
      'params': {
        'sub_method': 'pake_share',
        'user_share': base64.encode(client.xb),
        'user_confirm': base64.encode(client.userConfirm),
      }
    });
    if (share['result'] is! Map) {
      _checkSuspended(share);
      throw TapoException(tapoErrorText(_code(share)), code: _code(share) ?? -40401);
    }
    final sr = share['result'] as Map;
    if (!client.deviceConfirmOk(base64.decode('${sr['dev_confirm']}'))) {
      throw const TapoException('Камера не подтвердила вход — проверьте пароль аккаунта Tapo', code: -40401);
    }
    final kn = client.sessionKeyAndNonce();
    _key = kn.key;
    _nonce = kn.nonce;
    _stok = '${sr['stok']}';
    _seq = int.tryParse('${sr['start_seq']}') ?? 1;
    _expires = DateTime.now().add(Duration(seconds: (int.tryParse('${sr['expired'] ?? ''}') ?? 3600) - 30));
  }

  // ------------------------------------------------------------------ команды

  /// Одна команда камеры. Ответ — `result` команды; ошибка — [TapoException].
  Future<Map<String, dynamic>> call(String method, Map<String, dynamic> params) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!loggedIn) await login();
      final Map<String, dynamic> top;
      try {
        top = await _send({
          'method': 'multipleRequest',
          'params': {
            'requests': [
              {'method': method, 'params': params}
            ]
          }
        });
      } on TapoException catch (e) {
        if (attempt == 0 && (e.code == -40401 || e.code == -40421 || e.code == -1)) {
          _stok = null;
          continue;
        }
        rethrow;
      }
      final code = _code(top);
      if (code != null && code != 0) {
        if (attempt == 0 && (code == -40401 || code == -40421 || code == -1)) {
          _stok = null;
          continue;
        }
        throw TapoException(tapoErrorText(code), code: code);
      }
      final list = top['result'] is Map ? (top['result'] as Map)['responses'] : null;
      final one = list is List && list.isNotEmpty && list.first is Map ? Map<String, dynamic>.from(list.first as Map) : <String, dynamic>{};
      final c = _code(one);
      if (c != null && c != 0) throw TapoException(tapoErrorText(c), code: c);
      return one['result'] is Map ? Map<String, dynamic>.from(one['result'] as Map) : one;
    }
    throw const TapoException('Камера не пустила — попробуйте ещё раз');
  }

  Future<Map<String, dynamic>> _send(Map<String, dynamic> request) async {
    switch (_mode) {
      case 'tpap':
        return _sendTpap(request);
      case 'secure':
        return _sendSecure(request);
      default:
        return _postJson('/stok=$_stok/ds', request);
    }
  }

  Future<Map<String, dynamic>> _sendSecure(Map<String, dynamic> request) async {
    final inner = utf8.encode(jsonEncode(request));
    final full = {
      'method': 'securePassthrough',
      'params': {'request': base64.encode(aesCbcEncrypt(_lsk!, _ivb!, Uint8List.fromList(inner)))}
    };
    final seq = _seq ?? 0;
    final body = jsonEncode(full);
    final tag0 = sha256HexUpper('$_hashedPwd$_cnonce');
    final tag = sha256HexUpper('$tag0$body$seq');
    _seq = seq + 1;
    final req = await _http.postUrl(Uri.parse('$_base/stok=$_stok/ds')).timeout(const Duration(seconds: 12));
    req.headers
      ..set('Referer', _base)
      ..set('Accept', 'application/json')
      ..set('User-Agent', 'Tapo CameraClient Android')
      ..set('requestByApp', 'true')
      ..set('Seq', '$seq')
      ..set('Tapo_tag', tag)
      ..contentType = ContentType('application', 'json', charset: 'utf-8');
    final bytes = utf8.encode(body);
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await utf8.decodeStream(res).timeout(const Duration(seconds: 20));
    final Map<String, dynamic> j;
    try {
      j = Map<String, dynamic>.from(jsonDecode(text) as Map);
    } catch (_) {
      throw TapoException('Камера ответила непонятно (код ${res.statusCode})');
    }
    final enc = j['result'] is Map ? (j['result'] as Map)['response'] : null;
    if (enc == null) {
      final c = _code(j);
      if (c != null && c != 0) throw TapoException(tapoErrorText(c), code: c);
      return j;
    }
    try {
      final plain = aesCbcDecrypt(_lsk!, _ivb!, Uint8List.fromList(base64.decode('$enc')));
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(plain)) as Map);
    } catch (_) {
      throw const TapoException('Камера закрыла вход — попробуйте ещё раз', code: -40401);
    }
  }

  Uint8List _nonceFor(int seq) {
    final b = BytesBuilder()
      ..add(_nonce!.sublist(0, 8))
      ..add((ByteData(4)..setUint32(0, seq & 0xffffffff)).buffer.asUint8List());
    return b.toBytes();
  }

  Future<Map<String, dynamic>> _sendTpap(Map<String, dynamic> request) async {
    final seq = _seq ?? 1;
    _seq = seq + 1;
    final payload = Uint8List.fromList(utf8.encode(jsonEncode(request)));
    final body = BytesBuilder()
      ..add((ByteData(4)..setUint32(0, seq & 0xffffffff)).buffer.asUint8List())
      ..add(aesCcmEncrypt(_key!, _nonceFor(seq), payload));
    final req = await _http.postUrl(Uri.parse('$_base/stok=$_stok/ds')).timeout(const Duration(seconds: 12));
    req.headers
      ..set('Referer', _base)
      ..set('User-Agent', 'Tapo CameraClient Android')
      ..set('requestByApp', 'true')
      ..set('Accept', 'application/octet-stream')
      ..contentType = ContentType('application', 'octet-stream');
    final data = body.toBytes();
    req.contentLength = data.length;
    req.add(data);
    final res = await req.close().timeout(const Duration(seconds: 15));
    final raw = Uint8List.fromList(await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b)).timeout(const Duration(seconds: 20)));
    if (raw.isNotEmpty && raw[0] == 0x7b) {
      int? code;
      try {
        code = _code(Map<String, dynamic>.from(jsonDecode(utf8.decode(raw)) as Map));
      } catch (_) {}
      throw TapoException(tapoErrorText(code), code: code);
    }
    if (raw.length < 20) throw const TapoException('Камера ответила слишком коротко');
    final replySeq = ByteData.sublistView(raw, 0, 4).getUint32(0);
    try {
      final plain = aesCcmDecrypt(_key!, _nonceFor(replySeq), Uint8List.sublistView(raw, 4));
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(plain)) as Map);
    } catch (_) {
      throw const TapoException('Ответ камеры не расшифровался — попробуйте ещё раз', code: -40401);
    }
  }

  // ------------------------------------------------------------------ записи

  String? _userId;

  Future<String> userId() async {
    if (_userId != null) return _userId!;
    final r = await call('getUserID', {
      'system': {'get_user_id': 'null'}
    });
    final id = r['user_id'];
    if (id == null) throw const TapoException('Камера не выдала номер для просмотра записей');
    return _userId = '$id';
  }

  /// Насколько часы кассы впереди часов камеры, в секундах.
  Future<int> timeCorrection(DateTime now) async {
    final r = await call('getClockStatus', {
      'system': {'name': 'clock_status'}
    });
    final s = r['system'] is Map && (r['system'] as Map)['clock_status'] is Map
        ? ((r['system'] as Map)['clock_status'] as Map)['seconds_from_1970']
        : r['timestamp'];
    final cam = int.tryParse('$s');
    if (cam == null) return 0;
    return now.millisecondsSinceEpoch ~/ 1000 - cam;
  }

  /// Отрезки записи за день камеры «ГГГГММДД»: (начало, конец) в секундах камеры.
  Future<List<({int start, int end})>> recordingsOfDay(String yyyymmdd) async {
    Future<Map<String, dynamic>> ask() async => call('searchVideoOfDay', {
          'playback': {
            'search_video_utility': {'channel': 0, 'date': yyyymmdd, 'end_index': 99999, 'id': await userId(), 'start_index': 0}
          }
        });
    Map<String, dynamic> r;
    try {
      r = await ask();
    } on TapoException catch (e) {
      if (e.code != -71103 && e.code != -71105) rethrow;
      _userId = null; // номер просмотра устарел
      r = await ask();
    }
    final pb = r['playback'];
    final list = pb is Map ? pb['search_video_results'] : null;
    final out = <({int start, int end})>[];
    if (list is List) {
      for (final item in list) {
        if (item is! Map) continue;
        for (final v in item.values) {
          if (v is! Map) continue;
          final s = int.tryParse('${v['startTime'] ?? v['start_time'] ?? ''}');
          final e = int.tryParse('${v['endTime'] ?? v['end_time'] ?? ''}');
          if (s != null && e != null && e > s) out.add((start: s, end: e));
        }
      }
    }
    out.sort((a, b) => a.start.compareTo(b.start));
    return out;
  }

  void close() => _http.close(force: true);
}
