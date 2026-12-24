import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

/// Подключение камеры по логину и паролю (ONVIF), только SaaS.
///
/// Касса сама спрашивает камеру в сети заведения: марку, модель, ссылку на
/// видео (RTSP) и на снимок. Сервер ZalPOS к камерам не ходит и логинов не
/// знает: логин и пароль лежат только в памяти этого устройства
/// ([CameraSecrets]), в ссылки, которые уходят на сервер, они не попадают.

/// Что рассказала камера.
class OnvifInfo {
  final String manufacturer;
  final String model;
  final String firmware;
  final String host; // адрес:порт ONVIF
  final String rtspUrl; // без логина и пароля
  final String snapshotUrl; // без логина и пароля, http в сети заведения
  final int streams; // сколько профилей (потоков/каналов)
  const OnvifInfo({
    this.manufacturer = '',
    this.model = '',
    this.firmware = '',
    this.host = '',
    this.rtspUrl = '',
    this.snapshotUrl = '',
    this.streams = 0,
  });

  /// Марка из списка кассы по ответу камеры ('' — не узнали).
  String get vendorId => onvifVendorId(manufacturer, model);

  String get title => [manufacturer.trim(), model.trim()].where((s) => s.isNotEmpty).join(' ');
}

class OnvifException implements Exception {
  final String message;
  const OnvifException(this.message);
  @override
  String toString() => message;
}

/// Марка кассы по «Manufacturer»/«Model» из ONVIF.
String onvifVendorId(String manufacturer, [String model = '']) {
  final m = '${manufacturer.toLowerCase()} ${model.toLowerCase()}';
  bool has(String s) => m.contains(s);
  if (has('tapo') || (has('tp-link') && !has('vigi'))) return 'tapo';
  if (has('vigi')) return 'vigi';
  if (has('hikvision') || has('hiwatch') || has('hilook')) return 'hikvision';
  if (has('ezviz')) return 'ezviz-cloud';
  if (has('dahua') || has('amcrest') || has('lorex') || has('kbvision')) return 'dahua';
  if (has('imou')) return 'imou-cloud';
  if (has('rvi')) return 'rvi';
  if (has('ltv')) return 'ltv';
  if (has('xiaomi') || has('chuangmi') || has('imilab') || has('mijia') || has(' yi ')) return 'xiaomi';
  if (has('reolink')) return 'reolink';
  if (has('uniview') || has('unv')) return 'uniview';
  if (has('hanwha') || has('wisenet') || has('samsung')) return 'hanwha';
  if (has('axis')) return 'axis';
  if (has('bosch')) return 'bosch';
  if (has('milesight')) return 'milesight';
  if (has('vivotek')) return 'vivotek';
  if (has('tiandy')) return 'tiandy';
  if (has('beward')) return 'beward';
  if (has('polyvision')) return 'polyvision';
  if (has('novicam')) return 'novicam';
  if (has('tantos')) return 'tantos';
  if (has('xmeye') || has('xiongmai') || has('icsee')) return 'xmeye';
  if (has('aqara')) return 'aqara';
  return manufacturer.trim().isEmpty ? '' : 'onvif';
}

/// Убрать логин и пароль из ссылки (они остаются только на устройстве).
String withoutUserInfo(String url) {
  final u = Uri.tryParse(url.trim());
  if (u == null || u.userInfo.isEmpty) return url.trim();
  return u.replace(userInfo: '').toString();
}

/// Вставить логин и пароль в ссылку для внешней программы (VLC).
String withUserInfo(String url, String user, String password) {
  final u = Uri.tryParse(url.trim());
  if (u == null || user.isEmpty || !u.hasAuthority) return url;
  return u.replace(userInfo: '${Uri.encodeComponent(user)}:${Uri.encodeComponent(password)}').toString();
}

/// Ссылку вставили вместе с логином и паролем (например, скопировали из
/// VLC: rtsp://почта@mail.ru:пароль@192.168.0.154:554/stream1 — без
/// кодирования, с «@» и «#» внутри). Делим её на ссылку без пароля и логин с
/// паролем: адрес — после последней «@» перед первым «/» адреса.
({String url, String user, String password}) splitCameraUrl(String raw) {
  final s = raw.trim();
  // У страниц (https) «@» бывает и в пути — …/@kanal: логин только до первого «/».
  final web = s.toLowerCase().startsWith('http');
  final m = RegExp(web ? r'^(\w+://)([^/?#]*)@([^@/?#\s]+)(.*)$' : r'^([a-zA-Z][a-zA-Z0-9+.-]*://)(.*)@([^@/?#\s]+)(.*)$').firstMatch(s);
  if (m == null) return (url: s, user: '', password: '');
  final info = m[2]!;
  final cut = info.indexOf(':');
  String dec(String v) {
    try {
      return Uri.decodeComponent(v);
    } catch (_) {
      return v;
    }
  }

  final user = dec(cut < 0 ? info : info.substring(0, cut));
  final password = cut < 0 ? '' : dec(info.substring(cut + 1));
  return (url: '${m[1]}${m[3]}${m[4]}', user: user, password: password);
}

/// Логины и пароли камер — только в памяти этого устройства, по адресу
/// камеры (без порта). На сервер не уходят.
class CameraSecrets {
  CameraSecrets._();
  static const _key = 'zal_camera_secrets';
  static Map<String, Map<String, String>>? _cache;

  static String hostKey(String hostOrUrl) {
    var s = hostOrUrl.trim();
    final u = Uri.tryParse(s.contains('://') ? s : 'x://$s');
    if (u != null && u.host.isNotEmpty) s = u.host;
    return s.toLowerCase();
  }

  static Future<Map<String, Map<String, String>>> _load() async {
    if (_cache != null) return _cache!;
    final out = <String, Map<String, String>>{};
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final m = jsonDecode(utf8.decode(base64.decode(raw)));
        if (m is Map) {
          m.forEach((k, v) {
            if (v is Map) out[k.toString()] = {for (final e in v.entries) e.key.toString(): e.value.toString()};
          });
        }
      }
    } catch (_) {}
    return _cache = out;
  }

  static Future<void> _store() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_key, base64.encode(utf8.encode(jsonEncode(_cache ?? const {}))));
    } catch (_) {}
  }

  /// {'user', 'password', 'rtsp'} или null.
  static Future<Map<String, String>?> of(String hostOrUrl) async {
    final k = hostKey(hostOrUrl);
    if (k.isEmpty) return null;
    return (await _load())[k];
  }

  static Future<void> save(String hostOrUrl, {required String user, required String password, String rtsp = ''}) async {
    final k = hostKey(hostOrUrl);
    if (k.isEmpty) return;
    final all = await _load();
    final cloud = all[k]?['cloud'] ?? '';
    all[k] = {
      'user': user,
      'password': password,
      if (rtsp.isNotEmpty) 'rtsp': withoutUserInfo(rtsp),
      if (cloud.isNotEmpty) 'cloud': cloud,
    };
    await _store();
  }

  /// Пароль аккаунта Tapo — нужен, чтобы касса скачала запись момента с
  /// карты памяти камеры. Хранится только на этом устройстве.
  static Future<String?> cloudOf(String hostOrUrl) async {
    final v = (await of(hostOrUrl))?['cloud'] ?? '';
    return v.isEmpty ? null : v;
  }

  static Future<void> saveCloud(String hostOrUrl, String password) async {
    final k = hostKey(hostOrUrl);
    if (k.isEmpty) return;
    final all = await _load();
    final m = Map<String, String>.from(all[k] ?? const {});
    if (password.isEmpty) {
      m.remove('cloud');
    } else {
      m['cloud'] = password;
    }
    all[k] = m;
    await _store();
  }

  static Future<void> forget(String hostOrUrl) async {
    final all = await _load();
    if (all.remove(hostKey(hostOrUrl)) != null) await _store();
  }

  /// Для тестов.
  static void debugReset() => _cache = null;

  /// Ссылка с логином и паролем этого устройства (для VLC) — если они есть.
  static Future<String> authorize(String url) async {
    final c = await of(url);
    if (c == null || (c['user'] ?? '').isEmpty) return url;
    final u = Uri.tryParse(url);
    if (u == null || u.userInfo.isNotEmpty || !(u.scheme == 'rtsp' || u.scheme == 'rtsps' || u.scheme == 'http')) return url;
    return withUserInfo(url, c['user']!, c['password'] ?? '');
  }
}

/// HTTP Digest (RFC 2617/7616, MD5) — для снимков камер, которые не отдают
/// кадр без пароля. Возвращает заголовок Authorization или null.
String? digestAuthorization({
  required String wwwAuthenticate,
  required String method,
  required Uri uri,
  required String user,
  required String password,
  int nc = 1,
  String? cnonce,
}) {
  final h = wwwAuthenticate.trim();
  if (h.toLowerCase().startsWith('basic')) {
    return 'Basic ${base64.encode(utf8.encode('$user:$password'))}';
  }
  if (!h.toLowerCase().startsWith('digest')) return null;
  final p = <String, String>{};
  for (final m in RegExp(r'(\w+)=("([^"]*)"|[^,\s]+)').allMatches(h.substring(6))) {
    p[m[1]!.toLowerCase()] = m[3] ?? m[2]!;
  }
  final realm = p['realm'] ?? '', nonce = p['nonce'] ?? '';
  final algo = (p['algorithm'] ?? 'MD5').toUpperCase();
  if (algo != 'MD5' && algo != 'MD5-SESS') return null;
  String md5s(String s) => md5.convert(utf8.encode(s)).toString();
  final path = uri.hasQuery ? '${uri.path}?${uri.query}' : (uri.path.isEmpty ? '/' : uri.path);
  final cn = cnonce ?? md5s('${DateTime.now().microsecondsSinceEpoch}${Random().nextInt(1 << 30)}').substring(0, 16);
  final ncs = nc.toRadixString(16).padLeft(8, '0');
  var ha1 = md5s('$user:$realm:$password');
  if (algo == 'MD5-SESS') ha1 = md5s('$ha1:$nonce:$cn');
  final ha2 = md5s('$method:$path');
  final qops = (p['qop'] ?? '').split(',').map((s) => s.trim()).toList();
  final auth = qops.contains('auth');
  final response = auth ? md5s('$ha1:$nonce:$ncs:$cn:auth:$ha2') : md5s('$ha1:$nonce:$ha2');
  return 'Digest username="$user", realm="$realm", nonce="$nonce", uri="$path", '
      'algorithm=${p['algorithm'] ?? 'MD5'}, response="$response"'
      '${auth ? ', qop=auth, nc=$ncs, cnonce="$cn"' : ''}'
      '${p['opaque'] != null ? ', opaque="${p['opaque']}"' : ''}';
}

/// GET с логином и паролем: без них, а на 401 — Digest или Basic.
Future<http.StreamedResponse> cameraAuthSend(http.Client client, Uri uri, {String user = '', String password = '', Duration timeout = const Duration(seconds: 12)}) async {
  var resp = await client.send(http.Request('GET', uri)).timeout(timeout);
  if (resp.statusCode != 401 || user.isEmpty) return resp;
  final challenge = resp.headers['www-authenticate'] ?? '';
  await resp.stream.drain<void>().catchError((_) {});
  final auth = digestAuthorization(wwwAuthenticate: challenge, method: 'GET', uri: uri, user: user, password: password);
  if (auth == null) return resp;
  final req = http.Request('GET', uri)..headers['Authorization'] = auth;
  return client.send(req).timeout(timeout);
}

/// WS-Security UsernameToken (PasswordDigest) — так ONVIF проверяет пароль.
String wsSecurityHeader(String user, String password, DateTime created, List<int> nonce) {
  final c = '${created.toUtc().toIso8601String().split('.').first}Z';
  final digest = base64.encode(sha1.convert([...nonce, ...utf8.encode(c), ...utf8.encode(password)]).bytes);
  return '<s:Header><Security s:mustUnderstand="1" xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd">'
      '<UsernameToken><Username>${_x(user)}</Username>'
      '<Password Type="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-username-token-profile-1.0#PasswordDigest">$digest</Password>'
      '<Nonce EncodingType="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-soap-message-security-1.0#Base64Binary">${base64.encode(nonce)}</Nonce>'
      '<Created xmlns="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-utility-1.0.xsd">$c</Created>'
      '</UsernameToken></Security></s:Header>';
}

String _x(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

Iterable<XmlElement> _all(XmlDocument d, String local) => d.descendants.whereType<XmlElement>().where((e) => e.name.local == local);
String _text(XmlDocument d, String local) {
  final e = _all(d, local);
  return e.isEmpty ? '' : e.first.innerText.trim();
}

/// Порты, где камеры обычно держат ONVIF: 80 — большинство, 2020 — Tapo,
/// 8000/8080/8899/888/5000/6688 — разные китайские камеры и регистраторы.
const kOnvifPorts = [80, 2020, 8000, 8080, 8899, 888, 5000, 6688];

/// Опросить камеру. [host] — «192.168.1.64» или «192.168.1.64:2020».
Future<OnvifInfo> onvifProbe(String host, {required String user, required String password, http.Client? client, Duration timeout = const Duration(seconds: 5)}) async {
  final raw = host.trim().replaceFirst(RegExp(r'^\w+://'), '').split('/').first;
  if (raw.isEmpty) throw const OnvifException('Сначала укажите адрес камеры в сети или найдите её значком справа');
  final parts = raw.split(':');
  final ip = parts.first;
  final explicit = parts.length > 1 ? int.tryParse(parts[1]) : null;
  final ports = [if (explicit != null) explicit, ...kOnvifPorts.where((p) => p != explicit)];
  final c = client ?? http.Client();
  final rnd = Random.secure();
  try {
    OnvifException? last;
    for (final port in ports) {
      final base = 'http://$ip${port == 80 ? '' : ':$port'}';
      final device = Uri.parse('$base/onvif/device_service');
      Duration skew = Duration.zero;
      Future<XmlDocument> call(Uri url, String body, {bool auth = true}) async {
        final nonce = List<int>.generate(16, (_) => rnd.nextInt(256));
        final env = '<?xml version="1.0" encoding="UTF-8"?>'
            '<s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope" '
            'xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" '
            'xmlns:tt="http://www.onvif.org/ver10/schema">'
            '${auth ? wsSecurityHeader(user, password, DateTime.now().toUtc().add(skew), nonce) : ''}'
            '<s:Body>$body</s:Body></s:Envelope>';
        final r = await c
            .post(url, headers: {'Content-Type': 'application/soap+xml; charset=utf-8'}, body: utf8.encode(env))
            .timeout(timeout);
        final text = utf8.decode(r.bodyBytes, allowMalformed: true);
        XmlDocument? doc;
        try {
          doc = XmlDocument.parse(text);
        } catch (_) {}
        final fault = doc == null ? '' : _all(doc, 'Fault').map((e) => e.innerText.toLowerCase()).join(' ');
        if (r.statusCode == 401 || fault.contains('notauthorized') || fault.contains('not authorized') || fault.contains('sender not authorized')) {
          throw const OnvifException('Неверный логин или пароль камеры');
        }
        if (doc == null || r.statusCode >= 500 && fault.isEmpty) throw OnvifException('камера ответила ${r.statusCode}');
        if (fault.isNotEmpty) throw OnvifException('камера отказала: ${_text(doc, 'Text')}');
        return doc;
      }

      try {
        // Время камеры: WS-Security не пускает, если часы расходятся.
        try {
          final t = await call(device, '<tds:GetSystemDateAndTime/>', auth: false);
          final utc = _all(t, 'UTCDateTime');
          if (utc.isNotEmpty) {
            int n(String k) => int.tryParse(utc.first.descendants.whereType<XmlElement>().where((e) => e.name.local == k).map((e) => e.innerText).firstOrNull ?? '') ?? 0;
            final cam = DateTime.utc(n('Year'), n('Month'), n('Day'), n('Hour'), n('Minute'), n('Second'));
            if (cam.year > 2000) skew = cam.difference(DateTime.now().toUtc());
          }
        } on OnvifException catch (e) {
          if (e.message.startsWith('Неверный')) rethrow;
        }
        final info = await call(device, '<tds:GetDeviceInformation/>');
        var mediaUrl = Uri.parse('$base/onvif/media_service');
        try {
          final caps = await call(device, '<tds:GetCapabilities><tds:Category>Media</tds:Category></tds:GetCapabilities>');
          final x = _all(caps, 'XAddr').map((e) => e.innerText.trim()).firstWhere((s) => s.contains('media') || s.contains('Media'), orElse: () => '');
          final u = Uri.tryParse(x);
          // Камера могла назвать свой внутренний адрес — берём путь, адрес наш.
          if (u != null && u.path.isNotEmpty) mediaUrl = Uri.parse('$base${u.path}');
        } catch (_) {}
        var streams = 0;
        var rtsp = '', snap = '';
        try {
          final prof = await call(mediaUrl, '<trt:GetProfiles/>');
          final tokens = _all(prof, 'Profiles').map((e) => e.getAttribute('token') ?? '').where((s) => s.isNotEmpty).toList();
          streams = tokens.length;
          if (tokens.isNotEmpty) {
            final tok = _x(tokens.first);
            try {
              final s = await call(mediaUrl,
                  '<trt:GetStreamUri><trt:StreamSetup><tt:Stream>RTP-Unicast</tt:Stream><tt:Transport><tt:Protocol>RTSP</tt:Protocol></tt:Transport></trt:StreamSetup>'
                  '<trt:ProfileToken>$tok</trt:ProfileToken></trt:GetStreamUri>');
              rtsp = withoutUserInfo(_text(s, 'Uri'));
            } catch (_) {}
            try {
              final s = await call(mediaUrl, '<trt:GetSnapshotUri><trt:ProfileToken>$tok</trt:ProfileToken></trt:GetSnapshotUri>');
              snap = withoutUserInfo(_text(s, 'Uri'));
            } catch (_) {}
          }
        } catch (_) {}
        return OnvifInfo(
          manufacturer: _text(info, 'Manufacturer'),
          model: _text(info, 'Model'),
          firmware: _text(info, 'FirmwareVersion'),
          host: port == 80 ? ip : '$ip:$port',
          rtspUrl: _sameHost(rtsp, ip),
          snapshotUrl: _sameHost(snap, ip),
          streams: streams,
        );
      } on OnvifException catch (e) {
        if (e.message.startsWith('Неверный')) rethrow;
        last = e;
      } catch (_) {
        // Порт закрыт или не ONVIF — пробуем следующий.
      }
    }
    throw last ??
        const OnvifException('Камера не ответила по ONVIF. Включите ONVIF в настройках камеры '
            '(у Tapo: приложение → камера → «Расширенные настройки» → «Учётная запись камеры»), проверьте адрес');
  } finally {
    if (client == null) c.close();
  }
}

/// Камера за роутером могла вернуть ссылку со своим внутренним адресом —
/// подставляем адрес, по которому касса её нашла.
String _sameHost(String url, String ip) {
  final u = Uri.tryParse(url);
  if (u == null || u.host.isEmpty) return url;
  return u.replace(host: ip).toString();
}
