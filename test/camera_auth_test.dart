import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/cam_relay.dart';
import 'package:hookah_pos/services/camera_onvif.dart';
import 'package:hookah_pos/widgets/camera_video.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 23.12.2026: телефон в Wi-Fi заведения писал «Камера не отвечает», хотя
// камера отвечала — пароль камеры был только на кассе, где её подключали.
// Теперь касса сама спрашивает камеру и, если та просит пароль, показывает
// окно ввода логина и пароля прямо в окне камеры.

/// Подставная камера RTSP: DESCRIBE без пароля — 401 Digest, с верным — 200.
Future<ServerSocket> fakeCamera({String user = 'admin', String pass = 'secret9'}) async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  const realm = 'IP Camera', nonce = 'abc123';
  srv.listen((s) {
    var buf = '';
    s.listen((d) {
      buf += latin1.decode(d);
      while (buf.contains('\r\n\r\n')) {
        final end = buf.indexOf('\r\n\r\n');
        final req = buf.substring(0, end);
        buf = buf.substring(end + 4);
        final cseq = RegExp(r'CSeq: (\d+)').firstMatch(req)?[1] ?? '1';
        final first = req.split('\r\n').first.split(' ');
        final auth = RegExp(r'Authorization: Digest (.+)').firstMatch(req)?[1];
        var ok = false;
        if (auth != null) {
          final p = {for (final m in RegExp(r'(\w+)="([^"]*)"').allMatches(auth)) m[1]!: m[2]!};
          String h(String x) => md5.convert(utf8.encode(x)).toString();
          final want = h('${h('$user:$realm:$pass')}:$nonce:${h('${first[0]}:${first[1]}')}');
          ok = p['username'] == user && p['response'] == want;
        }
        s.add(latin1.encode(ok
            ? 'RTSP/1.0 200 OK\r\nCSeq: $cseq\r\nContent-Type: application/sdp\r\nContent-Length: 3\r\n\r\nv=0'
            : 'RTSP/1.0 401 Unauthorized\r\nCSeq: $cseq\r\n'
                'WWW-Authenticate: Digest realm="$realm", nonce="$nonce"\r\n\r\n'));
      }
    }, onError: (Object _) {});
  });
  return srv;
}

void main() {
  test('проверка камеры: пароль нужен / не тот / верный / камера не отвечает', () async {
    final cam = await fakeCamera();
    addTearDown(cam.close);
    final url = 'rtsp://127.0.0.1:${cam.port}/stream1';
    expect((await rtspCheck(url, '', '')).result, RtspCheck.needAuth);
    expect((await rtspCheck(url, 'admin', 'wrong')).result, RtspCheck.badAuth);
    final ok = await rtspCheck(url, 'admin', 'secret9');
    expect(ok.result, RtspCheck.ok, reason: ok.status);
    // Закрытый порт — «не отвечает с этого устройства».
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = free.port;
    await free.close();
    expect((await rtspCheck('rtsp://127.0.0.1:$port/s', '', '')).result, RtspCheck.unreachable);
  });

  testWidgets('камера просит пароль: окно ввода, пароль сохраняется на устройстве, видео идёт', (t) async {
    SharedPreferences.setMockInitialValues({});
    CameraSecrets.debugReset();
    t.view.physicalSize = const Size(390, 700);
    t.view.devicePixelRatio = 1;
    final asked = <String>[];
    final played = <String>[];
    final oldCheck = rtspCheck;
    CameraVideo.supported = () => true;
    CameraVideo.ownIps = () async => ['192.168.0.119'];
    CameraVideo.debugProbe = true;
    CameraVideo.debugPlayer = (url) {
      played.add(url);
      return const Text('видео', key: ValueKey('fake-video'));
    };
    rtspCheck = (url, user, pass) async {
      asked.add('$user:$pass');
      if (user.isEmpty) return (result: RtspCheck.needAuth, status: 'RTSP/1.0 401 Unauthorized');
      return pass == 'secret9'
          ? (result: RtspCheck.ok, status: 'RTSP/1.0 200 OK')
          : (result: RtspCheck.badAuth, status: 'RTSP/1.0 401 Unauthorized');
    };
    addTearDown(() {
      t.view.reset();
      rtspCheck = oldCheck;
      CameraVideo.debugProbe = false;
      CameraVideo.debugPlayer = null;
    });
    const url = 'rtsp://192.168.0.154:554/stream1';
    await t.pumpWidget(const MaterialApp(
        home: Scaffold(backgroundColor: Colors.black, body: SizedBox(height: 600, child: CameraVideo(urls: [url])))));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('cam-auth-user')), findsOneWidget);
    expect(find.textContaining('просит логин и пароль'), findsOneWidget);
    expect(played, isEmpty, reason: 'без пароля плеер не запускаем');

    await t.enterText(find.byKey(const ValueKey('cam-auth-pass')), 'wrong');
    await t.tap(find.byKey(const ValueKey('cam-auth-save')));
    await t.pumpAndSettle();
    expect(find.textContaining('не приняла логин или пароль'), findsOneWidget);

    await t.enterText(find.byKey(const ValueKey('cam-auth-pass')), 'secret9');
    await t.tap(find.byKey(const ValueKey('cam-auth-save')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
    expect(played.toSet(), {url}); // плеер вызывается и при запуске, и при отрисовке
    expect((await CameraSecrets.of(url))?['password'], 'secret9');
    expect(asked, [':', 'admin:wrong', 'admin:secret9']);
    expect(t.takeException(), isNull);
  });
}
