import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/camera_onvif.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Подключение камеры по логину и паролю (ONVIF): Digest как в RFC 2617,
// опрос подставной камеры с проверкой WS-Security, хранение пароля только
// на устройстве. Без testWidgets: в нём Flutter подменяет HTTP заглушкой.

String _soap(String body) => '<?xml version="1.0" encoding="UTF-8"?>'
    '<SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" '
    'xmlns:tds="http://www.onvif.org/ver10/device/wsdl" xmlns:trt="http://www.onvif.org/ver10/media/wsdl" '
    'xmlns:tt="http://www.onvif.org/ver10/schema"><SOAP-ENV:Body>$body</SOAP-ENV:Body></SOAP-ENV:Envelope>';

const _fault = '<SOAP-ENV:Fault><SOAP-ENV:Code><SOAP-ENV:Value>SOAP-ENV:Sender</SOAP-ENV:Value>'
    '<SOAP-ENV:Subcode><SOAP-ENV:Value>ter:NotAuthorized</SOAP-ENV:Value></SOAP-ENV:Subcode></SOAP-ENV:Code>'
    '<SOAP-ENV:Reason><SOAP-ENV:Text>Sender not Authorized</SOAP-ENV:Text></SOAP-ENV:Reason></SOAP-ENV:Fault>';

/// Подставная камера «как Tapo»: ONVIF на своём порту, пароль проверяется.
Future<HttpServer> fakeCamera({String user = 'admin', String password = 'secret', bool snapshot = false}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final body = await utf8.decoder.bind(req).join();
    String reply;
    var status = 200;
    bool authed() {
      final u = RegExp(r'<Username>([^<]*)</Username>').firstMatch(body)?[1];
      final d = RegExp(r'<Password[^>]*>([^<]*)</Password>').firstMatch(body)?[1];
      final n = RegExp(r'<Nonce[^>]*>([^<]*)</Nonce>').firstMatch(body)?[1];
      final c = RegExp(r'<Created[^>]*>([^<]*)</Created>').firstMatch(body)?[1];
      if (u != user || d == null || n == null || c == null) return false;
      final want = base64.encode(sha1.convert([...base64.decode(n), ...utf8.encode(c), ...utf8.encode(password)]).bytes);
      return want == d;
    }

    if (body.contains('GetSystemDateAndTime')) {
      final t = DateTime.now().toUtc();
      reply = '<tds:GetSystemDateAndTimeResponse><tds:SystemDateAndTime><tt:UTCDateTime>'
          '<tt:Time><tt:Hour>${t.hour}</tt:Hour><tt:Minute>${t.minute}</tt:Minute><tt:Second>${t.second}</tt:Second></tt:Time>'
          '<tt:Date><tt:Year>${t.year}</tt:Year><tt:Month>${t.month}</tt:Month><tt:Day>${t.day}</tt:Day></tt:Date>'
          '</tt:UTCDateTime></tds:SystemDateAndTime></tds:GetSystemDateAndTimeResponse>';
    } else if (!authed()) {
      status = 400;
      reply = _fault;
    } else if (body.contains('GetDeviceInformation')) {
      reply = '<tds:GetDeviceInformationResponse><tds:Manufacturer>TP-Link</tds:Manufacturer><tds:Model>Tapo C200</tds:Model>'
          '<tds:FirmwareVersion>1.3.11</tds:FirmwareVersion><tds:SerialNumber>x</tds:SerialNumber></tds:GetDeviceInformationResponse>';
    } else if (body.contains('GetCapabilities')) {
      reply = '<tds:GetCapabilitiesResponse><tds:Capabilities><tt:Media><tt:XAddr>http://10.0.0.5:2020/onvif/service</tt:XAddr>'
          '</tt:Media></tds:Capabilities></tds:GetCapabilitiesResponse>';
    } else if (body.contains('GetProfiles')) {
      reply = '<trt:GetProfilesResponse><trt:Profiles token="profile_1"><tt:Name>main</tt:Name></trt:Profiles>'
          '<trt:Profiles token="profile_2"><tt:Name>minor</tt:Name></trt:Profiles></trt:GetProfilesResponse>';
    } else if (body.contains('GetStreamUri')) {
      reply = '<trt:GetStreamUriResponse><trt:MediaUri><tt:Uri>rtsp://10.0.0.5:554/stream1</tt:Uri></trt:MediaUri></trt:GetStreamUriResponse>';
    } else if (body.contains('GetSnapshotUri') && snapshot) {
      reply = '<trt:GetSnapshotUriResponse><trt:MediaUri><tt:Uri>http://10.0.0.5/onvif/snapshot?Profile_1</tt:Uri></trt:MediaUri></trt:GetSnapshotUriResponse>';
    } else {
      status = 400;
      reply = '<SOAP-ENV:Fault><SOAP-ENV:Reason><SOAP-ENV:Text>Action not supported</SOAP-ENV:Text></SOAP-ENV:Reason></SOAP-ENV:Fault>';
    }
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType('application', 'soap+xml', charset: 'utf-8')
      ..write(_soap(reply));
    await req.response.close();
  });
  return server;
}

void main() {
  test('Digest по примеру RFC 2617', () {
    final h = digestAuthorization(
      wwwAuthenticate: 'Digest realm="testrealm@host.com", qop="auth,auth-int", '
          'nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41"',
      method: 'GET',
      uri: Uri.parse('http://x/dir/index.html'),
      user: 'Mufasa',
      password: 'Circle Of Life',
      cnonce: '0a4f113b',
    )!;
    expect(h, contains('response="6629fae49393a05397450978507c4ef1"'));
    expect(h, contains('opaque="5ccc069c403ebaf9f0171e9517f40e41"'));
    expect(digestAuthorization(wwwAuthenticate: 'Basic realm="cam"', method: 'GET', uri: Uri.parse('http://x/'), user: 'a', password: 'b'),
        'Basic ${base64.encode(utf8.encode('a:b'))}');
  });

  test('марка по ответу камеры', () {
    expect(onvifVendorId('TP-Link', 'Tapo C200'), 'tapo');
    expect(onvifVendorId('HIKVISION', 'DS-2CD1023'), 'hikvision');
    expect(onvifVendorId('Dahua', 'IPC-HFW'), 'dahua');
    expect(onvifVendorId('IMILAB', 'C20'), 'xiaomi');
    expect(onvifVendorId('Some Brand', 'X'), 'onvif');
    expect(onvifVendorId(''), '');
  });

  test('камера по логину и паролю: марка, модель, видео; адрес — наш', () async {
    final cam = await fakeCamera();
    addTearDown(() => cam.close(force: true));
    final info = await onvifProbe('127.0.0.1:${cam.port}', user: 'admin', password: 'secret');
    expect(info.manufacturer, 'TP-Link');
    expect(info.model, 'Tapo C200');
    expect(info.vendorId, 'tapo');
    expect(info.streams, 2);
    // Камера назвала внутренний адрес 10.0.0.5 — касса подставила свой.
    expect(info.rtspUrl, 'rtsp://127.0.0.1:554/stream1');
    expect(info.snapshotUrl, '');
    expect(info.host, '127.0.0.1:${cam.port}');
  });

  test('снимок, если камера его отдаёт', () async {
    final cam = await fakeCamera(snapshot: true);
    addTearDown(() => cam.close(force: true));
    final info = await onvifProbe('127.0.0.1:${cam.port}', user: 'admin', password: 'secret');
    expect(info.snapshotUrl, 'http://127.0.0.1/onvif/snapshot?Profile_1');
  });

  test('неверный пароль — понятная ошибка', () async {
    final cam = await fakeCamera();
    addTearDown(() => cam.close(force: true));
    await expectLater(
      onvifProbe('127.0.0.1:${cam.port}', user: 'admin', password: 'wrong'),
      throwsA(isA<OnvifException>().having((e) => e.message, 'message', contains('Неверный логин или пароль'))),
    );
  });

  test('пароль — только на устройстве; в ссылку — только для открытия', () async {
    SharedPreferences.setMockInitialValues({});
    CameraSecrets.debugReset();
    await CameraSecrets.save('192.168.1.64:2020', user: 'admin', password: 'p@ss:1', rtsp: 'rtsp://admin:old@192.168.1.64:554/stream1');
    CameraSecrets.debugReset(); // как после перезапуска
    final c = await CameraSecrets.of('192.168.1.64');
    expect(c?['user'], 'admin');
    expect(c?['rtsp'], 'rtsp://192.168.1.64:554/stream1', reason: 'в сохранённой ссылке пароля нет');
    final raw = (await SharedPreferences.getInstance()).getString('zal_camera_secrets')!;
    expect(raw.contains('p@ss'), isFalse, reason: 'пароль не лежит открытым текстом');
    final url = await CameraSecrets.authorize('rtsp://192.168.1.64:554/Streaming/tracks/101?starttime=x');
    expect(Uri.parse(url).userInfo, 'admin:p%40ss%3A1');
    expect(await CameraSecrets.authorize('https://cloud.example/x'), 'https://cloud.example/x');
    expect(withoutUserInfo('rtsp://a:b@10.0.0.1/x'), 'rtsp://10.0.0.1/x');
    await CameraSecrets.forget('192.168.1.64');
    expect(await CameraSecrets.of('192.168.1.64'), isNull);
  });
}
