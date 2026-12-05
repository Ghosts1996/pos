import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/camera_onvif.dart';
import 'package:hookah_pos/utils/camera_links.dart';
import 'package:hookah_pos/widgets/camera_float.dart';
import 'package:hookah_pos/widgets/camera_video.dart';

// Окно камеры поверх кассы: видео RTSP внутри кассы, в сети заведения и
// снаружи (мобильная связь), свернуть/развернуть/на весь экран/закрыть.
void main() {
  setUpAll(() async {
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
  });

  test('ссылка с логином и паролем из VLC: пароль отдельно, ссылка чистая', () {
    final x = splitCameraUrl('rtsp://me@mail.ru:#p@ss9@192.168.0.154:554/stream1');
    expect(x.url, 'rtsp://192.168.0.154:554/stream1');
    expect(x.user, 'me@mail.ru');
    expect(x.password, '#p@ss9');
    final y = splitCameraUrl('rtsp://admin:a%40b@10.0.0.5/stream1');
    expect([y.url, y.user, y.password], ['rtsp://10.0.0.5/stream1', 'admin', 'a@b']);
    expect(splitCameraUrl('rtsp://10.0.0.5/s').user, '');
    expect(liveKindOf('rtsp://192.168.0.154:554/stream1'), 'rtsp');
  });

  test('порядок: в Wi-Fi заведения — адрес в сети, на мобильной связи — снаружи', () {
    const lan = 'rtsp://192.168.0.154:554/stream1';
    const out = 'rtsp://kafe.keenetic.pro:5554/stream1';
    expect(cameraPlayOrder([lan, out], ['192.168.0.119']), [lan, out]);
    expect(cameraPlayOrder([lan, out], ['10.20.30.40']), [out, lan], reason: 'другой Wi-Fi');
    expect(cameraPlayOrder([lan, out], []), [out, lan], reason: 'мобильная связь');
    expect(cameraPlayOrder([lan], []), [lan]);
    expect(cameraRemoteTwin('rtsp://192.168.1.64/Streaming/tracks/101?starttime=20261206T000735Z', out),
        'rtsp://kafe.keenetic.pro:5554/Streaming/tracks/101?starttime=20261206T000735Z');
    final cam = const VenueCamera('Касса', '', liveUrl: lan, liveKind: 'rtsp', remoteUrl: out);
    expect(cam.videoUrls, [lan, out]);
    expect(cam.hasLive, isTrue);
  });

  test('запись момента: у Hikvision — ссылка на архив, у Tapo — эфир', () {
    final at = DateTime.utc(2026, 12, 6, 0, 7, 42);
    final hik = VenueCamera('Зал', cameraPattern(vendor: 'hikvision', host: '192.168.1.64', channel: '1', template: ''),
        liveUrl: 'rtsp://192.168.1.64/Streaming/Channels/101', liveKind: 'rtsp', remoteUrl: 'rtsp://kafe.keenetic.pro:5554/x');
    final rec = CameraFloat.playable(hik, at);
    expect(rec.liveUrl, contains('/Streaming/tracks/101?starttime='));
    expect(rec.remoteUrl, startsWith('rtsp://kafe.keenetic.pro:5554/Streaming/tracks/101'));
    const tapo = VenueCamera('Касса', '', liveUrl: 'rtsp://192.168.0.154:554/stream1', liveKind: 'rtsp', vendor: 'tapo');
    expect(CameraFloat.playable(tapo, at).liveUrl, tapo.liveUrl);
    expect(cameraVendorApp(tapo), 'приложение Tapo');
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('окно камеры: эфир снаружи, свернуть, на весь экран, закрыть — шрифт ×$scale', (t) async {
      t.view.physicalSize = const Size(390, 820);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final played = <String>[];
      CameraVideo.supported = () => true;
      CameraVideo.ownIps = () async => <String>[]; // мобильная связь
      CameraVideo.debugPlayer = (url) {
        played.add(url);
        return Text('видео: $url', key: const ValueKey('fake-video'));
      };
      addTearDown(() {
        CameraVideo.debugPlayer = null;
        CameraFloat.close();
      });
      late BuildContext ctx;
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(fontFamily: 'Onest'),
        home: MediaQuery(
          data: MediaQueryData(size: const Size(390, 820), textScaler: TextScaler.linear(scale)),
          child: Scaffold(body: Builder(builder: (c) {
            ctx = c;
            return const Center(child: Text('Зал'));
          })),
        ),
      ));
      CameraFloat.show(
          ctx,
          const VenueCamera('Касса', '',
              liveUrl: 'rtsp://192.168.0.154:554/stream1', liveKind: 'rtsp', remoteUrl: 'rtsp://kafe.keenetic.pro:5554/stream1', vendor: 'tapo'),
          at: DateTime(2026, 12, 6, 0, 7, 42));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-float')), findsOneWidget);
      expect(played.first, 'rtsp://kafe.keenetic.pro:5554/stream1', reason: 'не в Wi-Fi заведения — сначала адрес снаружи');
      expect(find.textContaining('приложение Tapo'), findsOneWidget);
      expect(find.text('Зал'), findsOneWidget, reason: 'касса под окном работает');
      expect(t.takeException(), isNull);

      // Потянуть за уголок — окно меньше.
      final before = t.getSize(find.byKey(const ValueKey('cam-float')));
      await t.drag(find.byKey(const ValueKey('cam-float-resize')), const Offset(-80, 0));
      await t.pump();
      expect(t.getSize(find.byKey(const ValueKey('cam-float'))).width, lessThan(before.width));

      await t.tap(find.byKey(const ValueKey('cam-float-min')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-float-mini')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('cam-float-mini')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('cam-float-full')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.tap(find.byKey(const ValueKey('cam-float-close')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-float')), findsNothing);
      expect(CameraFloat.isOpen, isFalse);
    });
  }

  testWidgets('нет плеера на устройстве (Windows) — кнопка «Открыть в VLC»', (t) async {
    CameraVideo.supported = () => false;
    addTearDown(() => CameraVideo.supported = () => true);
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(body: SizedBox(width: 360, height: 220, child: CameraVideo(urls: ['rtsp://10.0.0.5/s']))),
    ));
    expect(find.text('Открыть в VLC'), findsOneWidget);
  });
}
