import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/widgets/cam_relay_hold_card.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/cam_relay.dart';
import 'package:hookah_pos/services/router_upnp.dart';
import 'package:hookah_pos/widgets/camera_video.dart';
import 'package:hookah_pos/services/camera_app_launcher.dart';

// Камера через кассу заведения: кадры канала между кассами.
void main() {
  test('кадр канала: тип, номер соединения и данные доходят без потерь', () {
    final body = Uint8List.fromList(List.generate(70000, (i) => i % 251));
    final f = CamRelay.unframe(CamRelay.frame(2, 4000000000, body))!;
    expect(f.type, 2);
    expect(f.id, 4000000000);
    expect(f.body, body);
    expect(CamRelay.unframe(Uint8List(3)), isNull);
    expect(CamRelay.frame(3, 7).length, 5);
  });

  test('без входа в заведение — понятная ошибка, а не падение', () async {
    expect(() => CamRelay.instance.tunnel('rtsp://192.168.0.154:554/stream1'), throwsA(isA<String>()));
  });

  test('адрес камеры в ответах RTSP подменяется на канал, видео не трогается', () {
    final rw = RtspRewriter('192.168.0.154', 554, 40123);
    const sdp = 'v=0\r\na=control:rtsp://192.168.0.154/stream1/track1\r\n';
    final resp = 'RTSP/1.0 200 OK\r\nCSeq: 2\r\nContent-Base: rtsp://192.168.0.154:554/stream1/\r\n'
        'Content-Length: ${sdp.length}\r\n\r\n$sdp';
    final video = [0x24, 0, 0, 3, 0x47, 0x24, 0x0d];
    final all = [...latin1.encode(resp), ...video];
    // Приходит кусками как попало.
    final out = <int>[];
    for (var i = 0; i < all.length; i += 7) {
      out.addAll(rw.feed(all.sublist(i, i + 7 > all.length ? all.length : i + 7)));
    }
    final text = latin1.decode(out.sublist(0, out.length - video.length));
    expect(text, contains('Content-Base: rtsp://127.0.0.1:40123/stream1/'));
    expect(text, contains('a=control:rtsp://127.0.0.1:40123/stream1/track1'));
    expect(text, isNot(contains('192.168.0.154')));
    final body = text.split('\r\n\r\n')[1];
    expect(text, contains('Content-Length: ${body.length}'));
    expect(out.sublist(out.length - video.length), video);
    // Не RTSP (снимок по http) — без изменений.
    final http = RtspRewriter('192.168.0.154', 80, 1);
    expect(http.feed(latin1.encode('HTTP/1.1 200 OK 192.168.0.154')), latin1.encode('HTTP/1.1 200 OK 192.168.0.154'));
  });

  test('касса заведения сама входит в камеру: адрес и Digest, 401 плееру не уходит', () {
    final px = RtspCamProxy('192.168.0.154', 554, 'cam', 'secret');
    final req = 'DESCRIBE rtsp://127.0.0.1:40123/stream1 RTSP/1.0\r\nCSeq: 2\r\nAccept: application/sdp\r\n\r\n';
    final out1 = latin1.decode(px.fromClient(latin1.encode(req)));
    expect(out1, startsWith('DESCRIBE rtsp://192.168.0.154:554/stream1 RTSP/1.0'));
    expect(out1, isNot(contains('Authorization')));
    final r401 = px.fromCamera(latin1.encode('RTSP/1.0 401 Unauthorized\r\nCSeq: 2\r\n'
        'WWW-Authenticate: Digest realm="TP-Link IP-Camera", nonce="abc"\r\n\r\n'));
    expect(r401.toClient, isEmpty);
    final again = latin1.decode(r401.toCamera);
    expect(again, startsWith('DESCRIBE rtsp://192.168.0.154:554/stream1'));
    expect(again, contains('Authorization: Digest username="cam", realm="TP-Link IP-Camera", nonce="abc", uri="rtsp://192.168.0.154:554/stream1"'));
    expect(again, endsWith('\r\n\r\n'));
    // Следующие запросы — сразу с паролем, ответ 200 и видео — плееру.
    final setup = latin1.decode(px.fromClient(latin1.encode(
        'SETUP rtsp://127.0.0.1:40123/stream1/track1 RTSP/1.0\r\nCSeq: 3\r\nAuthorization: Basic eDp5\r\n\r\n')));
    expect(setup, contains('uri="rtsp://192.168.0.154:554/stream1/track1"'));
    expect(setup, isNot(contains('Basic eDp5')));
    final ok = px.fromCamera([...latin1.encode('RTSP/1.0 200 OK\r\nCSeq: 3\r\n\r\n'), 0x24, 0, 0, 2, 7, 8]);
    expect(latin1.decode(ok.toClient), startsWith('RTSP/1.0 200 OK'));
    expect(ok.toClient.sublist(ok.toClient.length - 6), [0x24, 0, 0, 2, 7, 8]);
  });

  test('запись с карты: вход по TLS и скачивание идут каналом без единой правки', () {
    final tls = [0x16, 0x03, 0x01, 0x02, 0x00, ...List.generate(300, (i) => i % 256)];
    final post = latin1.encode('POST /stream HTTP/1.1\r\nHost: 192.168.0.154:8800\r\n'
        'Authorization: Digest username="admin", uri="/stream"\r\n\r\n');
    final deny = latin1.encode('HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Digest realm="TP-LINK IP-Camera", nonce="1"\r\n\r\n');
    for (final (port, out, back) in [(443, tls, tls), (8800, post, deny)]) {
      final px = RtspCamProxy('192.168.0.154', port, 'user', 'pass');
      expect(px.fromClient(out), out);
      final r = px.fromCamera(Uint8List.fromList(back));
      expect(r.toClient, back);
      expect(r.toCamera, isEmpty, reason: 'касса заведения за телефон не входит');
      expect(RtspRewriter('192.168.0.154', port, 1).feed(back), back);
    }
  });

  test('через кассу заведения — лёгкий поток камеры', () {
    expect(relayStream('rtsp://192.168.0.154:554/stream1'), 'rtsp://192.168.0.154:554/stream2');
    expect(relayStream('rtsp://10.0.0.5:554/Streaming/Channels/101'), 'rtsp://10.0.0.5:554/Streaming/Channels/102');
    expect(relayStream('rtsp://10.0.0.5:554/live'), 'rtsp://10.0.0.5:554/live');
  });

  test('слабая сеть: кадры пропускаются до ключевого, номера и время — без дыр, запись не трогаем', () {
    Uint8List rtp(int seq, int ts, List<int> body, {int pt = 96}) => Uint8List.fromList(
        [0x24, 0, 0, body.length + 12, 0x80, pt, seq >> 8 & 255, seq & 255, ts >> 24 & 255, ts >> 16 & 255, ts >> 8 & 255, ts & 255, 0, 0, 0, 1, ...body]);
    const sdp = 'v=0\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\nm=audio 0 RTP/AVP 8\r\na=rtpmap:8 PCMA/8000\r\n';
    final t = LiveTrim(high: 1000, low: 100);
    final head = latin1.encode('RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: ${sdp.length}\r\n\r\n$sdp');
    expect(t.feed(Uint8List.fromList(head), 0), head);
    // Кадр — 6000 отсчётов; каждый десятый ключевой. Номера — через край 65535, время — через край 32 бит.
    final key = [0x65, 1, 2, 3], plain = [0x41, 1, 2, 3];
    final got = <Uint8List>[];
    var aSeq = 7;
    for (var k = 0; k < 60; k++) {
      final queued = k >= 15 && k < 32 ? 5000 : 0; // две секунды канал не успевал
      final chunk = [...rtp(65530 + k, 0xffffffff - 60000 + k * 6000, k % 10 == 0 ? key : plain), ...rtp(aSeq++, k * 533, [9, 9, 9, 9, 9], pt: 8)];
      // Пакеты приходят кусками, разрезанные где попало.
      final cut = (k * 7) % chunk.length;
      for (final part in [chunk.sublist(0, cut), chunk.sublist(cut)]) {
        final o = t.feed(Uint8List.fromList(part), queued);
        for (var i = 0; i < o.length;) {
          final end = i + 4 + o[i + 3];
          got.add(o.sublist(i, end));
          i = end;
        }
      }
    }
    final video = [for (final p in got) if (p[5] == 96) p], audio = [for (final p in got) if (p[5] == 8) p];
    int seq(Uint8List p) => p[6] << 8 | p[7];
    int ts(Uint8List p) => p[8] << 24 | p[9] << 16 | p[10] << 8 | p[11];
    expect([t.jumps, video.length], [1, 60 - 25], reason: 'пропущены кадры 15…39, дальше — с ключевого');
    expect(video[15][16], 0x65);
    for (var i = 1; i < video.length; i++) {
      expect((seq(video[i]) - seq(video[i - 1])) & 0xffff, 1);
      expect((ts(video[i]) - ts(video[i - 1])) & 0xffffffff, 6000, reason: 'время без дыры');
    }
    for (var i = 1; i < audio.length; i++) {
      expect((seq(audio[i]) - seq(audio[i - 1])) & 0xffff, 1);
      expect(((ts(audio[i]) - ts(audio[i - 1])) & 0xffffffff).toSigned(32).abs(), lessThan(1200), reason: 'звук рядом с картинкой');
    }
    expect(t.skipped, closeTo(25 * 6000 / 90000, 0.001));
    // Ничего не мешает — ни один байт не меняется.
    final calm = LiveTrim();
    final all = Uint8List.fromList([...head, for (var k = 0; k < 30; k++) ...rtp(k, k * 6000, k % 10 == 0 ? key : plain)]);
    expect(calm.feed(all, 0), all);
    // Запись с карты и TLS — не RTSP.
    final tls = Uint8List.fromList(List.generate(3000, (i) => i * 31 & 255)..[0] = 22);
    expect(LiveTrim(high: 1).feed(tls, 1 << 20), tls);
    // Ключевой кадр H.265 тоже узнаём.
    final h = LiveTrim(high: 1000, low: 100);
    const sdp5 = 'a=rtpmap:96 H265/90000\r\n';
    h.feed(Uint8List.fromList(latin1.encode('RTSP/1.0 200 OK\r\nContent-Length: ${sdp5.length}\r\n\r\n$sdp5')), 0);
    expect(h.feed(rtp(1, 0, [0x02, 1, 2, 3]), 9000), isEmpty);
    expect(h.feed(rtp(2, 6000, [0x02, 1, 2, 3]), 0), isEmpty);
    expect(h.feed(rtp(3, 12000, [49 << 1, 1, 128 | 19, 3]), 0), isNotEmpty);
  });

  test('подсказка, когда никто не передаёт камеру', () {
    final now = DateTime(2026, 12, 11, 7, 36);
    expect(CamRelay.relaysHint(const [], now), contains('Раздавать камеры'));
    final asleep = CamRelay.relaysHint([(device: 'Телефон Android · 192.168.0.163', hold: true, at: now.subtract(const Duration(hours: 9)), last: '')], now);
    expect(asleep, allOf(contains('уснул'), contains('9 ч назад'), contains('передатчик')));
    final alive = CamRelay.relaysHint([(device: 'Компьютер Windows', hold: false, at: now, last: '')], now);
    expect(alive, contains('камеру не видит'));
    // Скриншот владельца 11.12: передатчик 192.168.10.166, камера 192.168.0.154.
    final other = CamRelay.relaysHint([(device: 'Телефон/планшет Android · 192.168.10.166', hold: false, at: now, last: '')], now,
        camHost: '192.168.0.154');
    expect(other, allOf(contains('в другой сети'), contains('192.168.10.x'), contains('192.168.0.x')));
    final same = CamRelay.relaysHint([(device: 'Телефон · 192.168.0.20', hold: false, at: now, last: '')], now, camHost: '192.168.0.154');
    expect(same, contains('камеру не видит'));
    expect(CamRelay.subnetOf('Компьютер Windows'), '');
    // Что передатчик сделал с просьбой — в тексте ошибки.
    final seen = CamRelay.relaysHint([
      (device: 'Телефон · 192.168.0.141', hold: true, at: now, last: 'просьбу видело, но камеру 192.168.0.154:554 не достаёт из своей сети'),
      (device: 'Телефон · 192.168.0.142', hold: false, at: now, last: ''),
    ], now, camHost: '192.168.0.154');
    expect(seen, allOf(contains('не достаёт'), contains('просьбу не увидело')));
  });

  test('официальное приложение у каждой марки камеры', () {
    expect(cameraOfficialApp('tapo')!.androidPackage, 'com.tplink.iot');
    expect(cameraOfficialApp('xiaomi')!.name, 'Mi Home');
    expect(cameraOfficialApp('hikvision')!.name, 'Hik-Connect');
    expect(cameraOfficialApp('dahua')!.name, 'DMSS');
    expect(cameraOfficialApp('template'), isNull);
  });

  test('первый запрос плеера не теряется, пока касса подключается к камере', () async {
    // 27.12.2026, видео владельца не шло ни байта: канал есть, а DESCRIBE пропал.
    SharedPreferences.setMockInitialValues({});
    final got = BytesBuilder();
    final cam = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    cam.listen((s) => s.listen((b) {
          got.add(b);
          s.add(latin1.encode('RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\n'));
        }));
    final ch = _Channel();
    CamRelay.instance.debugRelay(ch, '127.0.0.1', cam.port, _Pc());
    final ask = latin1.encode('OPTIONS rtsp://127.0.0.1:1/x RTSP/1.0\r\nCSeq: 1\r\n\r\n');
    void push(int type, [List<int> body = const []]) =>
        ch.onMessage!(RTCDataChannelMessage.fromBinary(CamRelay.frame(type, 1, body)));
    push(1);
    push(2, ask); // в тот же миг, соединения с камерой ещё нет
    for (var i = 0; i < 50 && ch.sent.where((f) => f.type == 2).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(latin1.decode(got.takeBytes()), startsWith('OPTIONS rtsp://127.0.0.1:${cam.port}/x'));
    expect(latin1.decode(ch.sent.firstWhere((f) => f.type == 2).body), startsWith('RTSP/1.0 200'));
    await cam.close();
  });

  test('соединение моргнуло — ждём, пропало — закрываем один раз', () {
    fakeAsync((t) {
      var dead = 0;
      final w = LinkWatch(() => dead++);
      w.state(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
      w.state(RTCPeerConnectionState.RTCPeerConnectionStateDisconnected);
      t.elapse(const Duration(seconds: 5));
      w.state(RTCPeerConnectionState.RTCPeerConnectionStateConnected);
      t.elapse(const Duration(minutes: 1));
      expect(dead, 0, reason: 'Wi-Fi моргнул и вернулся');
      w.state(RTCPeerConnectionState.RTCPeerConnectionStateDisconnected);
      t.elapse(const Duration(seconds: 8));
      w.state(RTCPeerConnectionState.RTCPeerConnectionStateFailed);
      expect(dead, 1);
      final quick = LinkWatch(() => dead++)..state(RTCPeerConnectionState.RTCPeerConnectionStateFailed);
      expect(dead, 2);
      quick.stop();
      (LinkWatch(() => dead++)..state(RTCPeerConnectionState.RTCPeerConnectionStateDisconnected)).stop();
      t.elapse(const Duration(minutes: 1));
      expect(dead, 2);
    });
  });

  test('зритель пропал из сети — касса отпускает камеру, а остальные смотрят', () async {
    SharedPreferences.setMockInitialValues({});
    var live = 0;
    final cam = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    cam.listen((s) {
      live++;
      s.listen((_) {}, onDone: () {
        live--;
        s.destroy();
      }, onError: (Object _) => live--);
    });
    final views = [for (var i = 0; i < 3; i++) (_Channel(), _Pc())];
    for (final (ch, pc) in views) {
      CamRelay.instance.debugRelay(ch, '127.0.0.1', cam.port, pc);
      ch.onMessage!(RTCDataChannelMessage.fromBinary(CamRelay.frame(1, 1)));
    }
    Future<void> until(int n) async {
      for (var i = 0; i < 100 && live != n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(live, n);
    }

    await until(3);
    views[1].$2.onConnectionState!(RTCPeerConnectionState.RTCPeerConnectionStateFailed);
    await until(2);
    expect(views.map((v) => v.$2.closed), [0, 1, 0]);
    views[0].$1.onDataChannelState!(RTCDataChannelState.RTCDataChannelClosed);
    await until(1);
    views[2].$1.onDataChannelState!(RTCDataChannelState.RTCDataChannelClosed);
    await until(0);
    await cam.close();
  });

  testWidgets('видео оборвалось — касса соединяется заново сама, а не просит нажать', (t) async {
    final oldCheck = rtspCheck;
    var asked = 0, up = true;
    CameraVideo.supported = () => true;
    CameraVideo.ownIps = () async => ['192.168.0.119'];
    CameraVideo.debugProbe = true;
    CameraVideo.debugPlayer = (url) => const Text('видео', key: ValueKey('fake-video'));
    rtspCheck = (url, user, pass) async {
      asked++;
      return (result: up ? RtspCheck.ok : RtspCheck.unreachable, status: '');
    };
    addTearDown(() {
      rtspCheck = oldCheck;
      CameraVideo.debugProbe = false;
      CameraVideo.debugPlayer = null;
    });
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: CameraVideo(urls: ['rtsp://192.168.0.154:554/stream1']))));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
    final state = t.state(find.byType(CameraVideo)) as dynamic;
    up = false;
    state.debugDrop();
    await t.pump();
    expect(find.textContaining('соединяемся снова'), findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    await t.pump(const Duration(seconds: 3));
    expect(asked, 3);
    up = true;
    await t.pump(const Duration(seconds: 5));
    await t.pump();
    expect(find.byKey(const ValueKey('fake-video')), findsOneWidget, reason: 'камера вернулась — видео тоже');
    // Не возвращается долго — говорим и даём кнопку.
    up = false;
    state.debugDrop();
    await t.pump(const Duration(minutes: 1));
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(seconds: 16));
    }
    expect(find.text('Повторить'), findsOneWidget);
    // Запись с регистратора досмотрели — это не обрыв.
    await t.pumpWidget(const SizedBox());
  }, skip: !kSaasMode);

  test('вход, открытый роутером, дописывается рядом со своим адресом', () {
    const sdp = 'v=0\r\nm=audio 9 X 1\r\na=candidate:1 1 udp 2122260223 172.17.0.1 4000 typ host generation 0\r\n'
        'a=candidate:2 1 udp 2122260223 192.168.5.7 5000 typ host generation 0\r\na=mid:0\r\n'
        'm=application 9 X 1\r\na=candidate:3 1 udp 2122260223 192.168.5.7 6000 typ host generation 0\r\na=mid:1\r\n';
    final own = CamRelay.lanCandidate(sdp, '192.168.5.1')!;
    expect((own.host, own.port), ('192.168.5.7', 5000));
    final l = CamRelay.withCandidate(sdp, '203.0.113.20', 21000, own.host, own.port).split('\r\n');
    final at = l.indexWhere((x) => x.contains(' 203.0.113.20 21000 typ srflx raddr 192.168.5.7 rport 5000'));
    expect(l[at - 1], contains('192.168.5.7 5000 typ host'));
    expect(l.length, sdp.split('\r\n').length + 1);
    expect(CamRelay.lanCandidate('v=0', '192.168.5.1'), isNull);
    expect(CamRelay.withCandidate('v=0', '1.2.3.4', 1, '192.168.5.7', 5000), 'v=0');
  });

  test('STUN — свой сервер в РФ первым', () {
    expect(CamRelay.iceServers.first['urls'], contains('zalpos.ru'));
  });

  testWidgets('«Раздавать камеры»: переключатель запоминается', (t) async {
    SharedPreferences.setMockInitialValues({});
    CamRelayHoldCard.supported = () => true;
    RouterUpnp.discover = () async => null;
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: CamRelayHoldCard())));
    await t.pumpAndSettle();
    expect(find.text('Раздавать камеры'), findsOneWidget);
    expect(await CamRelay.holdOn(), isFalse);
    await CamRelay.setHold(true);
    expect(await CamRelay.holdOn(), isTrue);
  });
}

class _Channel extends RTCDataChannel {
  final sent = <({int type, int id, Uint8List body})>[];
  @override
  Future<void> send(RTCDataChannelMessage m) async => sent.add(CamRelay.unframe(m.binary)!);
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

class _Pc implements RTCPeerConnection {
  @override
  void Function(RTCPeerConnectionState)? onConnectionState;
  var closed = 0;
  @override
  Future<void> close() async => closed++;
  @override
  dynamic noSuchMethod(Invocation i) => null;
}
