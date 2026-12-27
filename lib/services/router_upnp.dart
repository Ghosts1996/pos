import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// «Адрес снаружи» камеры сам (только SaaS): касса в Wi-Fi заведения
/// просит роутер открыть порт камеры (UPnP, как делают игровые приставки
/// и регистраторы) и узнаёт внешний адрес заведения у нашего STUN.
/// Видео потом идёт от роутера прямо на кассу — через ZalPOS не проходит.
class RouterUpnp {
  /// Тесты подменяют сеть.
  static Future<String?> Function() publicIp = _stunIp;
  static Future<UpnpGateway?> Function() discover = _discover;

  /// rtsp://<внешний адрес>:<порт>/путь для камеры [lanUrl]. Не вышло —
  /// исключение-строка с понятной причиной.
  static Future<String> exposeCamera(String lanUrl) async {
    final u = Uri.tryParse(lanUrl.trim());
    if (u == null || u.host.isEmpty) throw 'Сначала укажите адрес камеры в сети заведения';
    final port = u.hasPort ? u.port : 554;
    final gw = await discover();
    if (gw == null) {
      throw 'Роутер не ответил. Откройте это с кассы в Wi-Fi заведения и включите на роутере UPnP '
          '(обычно «Сеть» → «UPnP»). Без этого камеру всё равно видно через кассу заведения.';
    }
    final wan = await gw.externalIp();
    final pub = await publicIp();
    if (wan == null || isPrivateIp(wan) || (pub != null && pub != wan)) {
      throw 'У интернета заведения нет своего внешнего адреса (оператор раздаёт общий). '
          'Порт открыть нельзя — смотрите камеру через кассу заведения: она передаёт видео сама. '
          'Свой адрес можно заказать у провайдера («белый IP»).';
    }
    final ext = await gw.map(u.host, port);
    final path = u.path.isEmpty ? '' : u.path;
    final q = u.hasQuery ? '?${u.query}' : '';
    return '${u.scheme.isEmpty ? 'rtsp' : u.scheme}://$wan:$ext$path$q';
  }

  static bool isPrivateIp(String ip) {
    final p = ip.split('.').map(int.tryParse).toList();
    if (p.length != 4 || p.contains(null)) return true;
    final a = p[0]!, b = p[1]!;
    return a == 10 || a == 127 || a == 0 || (a == 172 && b >= 16 && b < 32) || (a == 192 && b == 168) ||
        (a == 100 && b >= 64 && b < 128) || (a == 169 && b == 254);
  }

  // -------------------------------------------------------------- STUN
  static Future<String?> _stunIp() async {
    for (final host in ['pii.zalpos.ru', 'stun.sipnet.ru']) {
      try {
        final ip = await stunQuery(host, 3478);
        if (ip != null) return ip;
      } catch (_) {}
    }
    return null;
  }

  static Future<String?> stunQuery(String host, int port) async {
    final addrs = await InternetAddress.lookup(host, type: InternetAddressType.IPv4).timeout(const Duration(seconds: 4));
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      final req = Uint8List(20);
      final bd = ByteData.sublistView(req);
      bd.setUint16(0, 1);
      bd.setUint32(4, 0x2112A442);
      final rnd = Random.secure();
      for (var i = 8; i < 20; i++) {
        req[i] = rnd.nextInt(256);
      }
      final done = Completer<String?>();
      s.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = s.receive();
        if (d == null || done.isCompleted) return;
        done.complete(parseStun(d.data));
      });
      for (var i = 0; i < 3 && !done.isCompleted; i++) {
        s.send(req, addrs.first, port);
        await Future.any([done.future, Future.delayed(const Duration(milliseconds: 900))]);
      }
      return done.isCompleted ? await done.future : null;
    } finally {
      s.close();
    }
  }

  /// Внешний адрес из ответа STUN (XOR-MAPPED-ADDRESS или MAPPED-ADDRESS).
  static String? parseStun(Uint8List m) {
    if (m.length < 20) return null;
    final bd = ByteData.sublistView(m);
    var i = 20;
    while (i + 4 <= m.length) {
      final type = bd.getUint16(i), len = bd.getUint16(i + 2);
      if (i + 4 + len > m.length) break;
      if ((type == 0x0020 || type == 0x0001) && len >= 8 && m[i + 5] == 1) {
        final ip = List.generate(4, (k) => m[i + 8 + k]);
        if (type == 0x0020) {
          const cookie = [0x21, 0x12, 0xA4, 0x42];
          for (var k = 0; k < 4; k++) {
            ip[k] ^= cookie[k];
          }
        }
        return ip.join('.');
      }
      i += 4 + ((len + 3) & ~3);
    }
    return null;
  }

  // -------------------------------------------------------------- UPnP
  static UpnpGateway? _known;
  static DateTime? _knownAt;
  static Future<UpnpGateway?>? _asking;

  /// Роутер этой сети: ищем не чаще раза в 10 минут, в том числе когда его нет.
  static Future<UpnpGateway?> gateway() {
    final at = _knownAt;
    if (at != null && DateTime.now().difference(at) < const Duration(minutes: 10)) return Future.value(_known);
    return _asking ??= () async {
      try {
        _known = await discover();
      } catch (_) {
        _known = null;
      } finally {
        _knownAt = DateTime.now();
        _asking = null;
      }
      return _known;
    }();
  }

  static Future<UpnpGateway?> _discover() async {
    final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final locations = <String>{};
    try {
      s.listen((e) {
        if (e != RawSocketEvent.read) return;
        final d = s.receive();
        if (d == null) return;
        final m = RegExp(r'^location:\s*(\S+)', caseSensitive: false, multiLine: true)
            .firstMatch(latin1.decode(d.data, allowInvalid: true));
        if (m != null) locations.add(m.group(1)!);
      });
      for (final st in ['urn:schemas-upnp-org:device:InternetGatewayDevice:1',
        'urn:schemas-upnp-org:device:InternetGatewayDevice:2', 'upnp:rootdevice']) {
        final msg = 'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: $st\r\n\r\n';
        s.send(latin1.encode(msg), InternetAddress('239.255.255.250'), 1900);
      }
      await Future.delayed(const Duration(milliseconds: 2500));
    } finally {
      s.close();
    }
    for (final loc in locations) {
      try {
        final gw = await UpnpGateway.fromLocation(loc);
        if (gw != null) return gw;
      } catch (_) {}
    }
    return null;
  }
}

class UpnpGateway {
  final Uri control;
  final String service;
  UpnpGateway(this.control, this.service);

  static Future<UpnpGateway?> fromLocation(String location) async {
    final base = Uri.parse(location);
    final xml = await _get(base);
    return parseDescription(base, xml);
  }

  /// Адрес управления WANIPConnection / WANPPPConnection из описания роутера.
  static UpnpGateway? parseDescription(Uri base, String xml) {
    final services = RegExp(r'<service>(.*?)</service>', dotAll: true).allMatches(xml);
    for (final s in services) {
      final body = s.group(1)!;
      final type = RegExp(r'<serviceType>\s*(.*?)\s*</serviceType>').firstMatch(body)?.group(1) ?? '';
      if (!type.contains('WANIPConnection') && !type.contains('WANPPPConnection')) continue;
      final ctl = RegExp(r'<controlURL>\s*(.*?)\s*</controlURL>').firstMatch(body)?.group(1);
      if (ctl == null) continue;
      return UpnpGateway(base.resolve(ctl), type);
    }
    return null;
  }

  Future<String?> externalIp() async {
    final r = await _soap('GetExternalIPAddress', '');
    return RegExp(r'<NewExternalIPAddress>\s*([\d.]+)\s*</NewExternalIPAddress>').firstMatch(r)?.group(1);
  }

  /// Открыть внешний порт на камеру; вернуть номер порта.
  Future<int> map(String host, int port, {String protocol = 'TCP', String name = 'ZalPOS camera', int lease = 0}) async {
    final rnd = Random();
    String? last;
    for (var i = 0; i < 4; i++) {
      final ext = i == 0 ? 20000 + (port % 1000) * 10 + int.parse(host.split('.').last) % 10 : 20000 + rnd.nextInt(20000);
      try {
        await _soap('AddPortMapping',
            '<NewRemoteHost></NewRemoteHost><NewExternalPort>$ext</NewExternalPort><NewProtocol>$protocol</NewProtocol>'
            '<NewInternalPort>$port</NewInternalPort><NewInternalClient>$host</NewInternalClient>'
            '<NewEnabled>1</NewEnabled><NewPortMappingDescription>$name</NewPortMappingDescription>'
            '<NewLeaseDuration>$lease</NewLeaseDuration>');
        return ext;
      } catch (e) {
        last = '$e';
        // Часть роутеров умеет только «насовсем» — тогда закрываем сами.
        lease = 0;
      }
    }
    throw 'Роутер не разрешил открыть порт камеры${last == null ? '' : ' ($last)'}. '
        'Откройте порт вручную в настройках роутера или смотрите через кассу заведения.';
  }

  /// Закрыть порт, открытый [map].
  Future<void> unmap(int ext, String protocol) => _soap('DeletePortMapping',
      '<NewRemoteHost></NewRemoteHost><NewExternalPort>$ext</NewExternalPort><NewProtocol>$protocol</NewProtocol>');

  Future<String> _soap(String action, String args) async {
    final body = '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
        '<u:$action xmlns:u="$service">$args</u:$action></s:Body></s:Envelope>';
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final rq = await c.postUrl(control);
      rq.headers.set('Content-Type', 'text/xml; charset="utf-8"');
      rq.headers.set('SOAPAction', '"$service#$action"');
      rq.add(utf8.encode(body));
      final rs = await rq.close().timeout(const Duration(seconds: 6));
      final text = await utf8.decodeStream(rs).timeout(const Duration(seconds: 6));
      if (rs.statusCode != 200) {
        final code = RegExp(r'<errorCode>\s*(\d+)').firstMatch(text)?.group(1);
        throw 'ошибка роутера ${code ?? rs.statusCode}';
      }
      return text;
    } finally {
      c.close(force: true);
    }
  }

  static Future<String> _get(Uri u) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final rs = await (await c.getUrl(u)).close().timeout(const Duration(seconds: 4));
      return await utf8.decodeStream(rs).timeout(const Duration(seconds: 4));
    } finally {
      c.close(force: true);
    }
  }
}
