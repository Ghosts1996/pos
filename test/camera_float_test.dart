import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/camera_onvif.dart';
import 'package:hookah_pos/services/tapo/tapo_client.dart';
import 'package:hookah_pos/services/tapo/tapo_recording.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/utils/camera_links.dart';
import 'package:hookah_pos/widgets/archive_moment_view.dart';
import 'package:hookah_pos/widgets/camera_float.dart';
import 'package:hookah_pos/widgets/camera_video.dart';
import 'package:hookah_pos/widgets/tapo_moment_view.dart';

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
    // «@» в пути страницы — не логин.
    const page = 'https://video.example.ru/@kafe/live?u=a@b.ru';
    expect(splitCameraUrl(page).url, page);
    expect(splitCameraUrl(page).user, '');
    final z = splitCameraUrl('https://u:p@example.ru/live');
    expect([z.url, z.user, z.password], ['https://example.ru/live', 'u', 'p']);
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
              liveUrl: 'rtsp://192.168.0.154:554/stream1', liveKind: 'rtsp', remoteUrl: 'rtsp://kafe.keenetic.pro:5554/stream1', vendor: 'tapo'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-float')), findsOneWidget);
      expect(played.first, 'rtsp://kafe.keenetic.pro:5554/stream1', reason: 'не в Wi-Fi заведения — сначала адрес снаружи');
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
      final player = t.state(find.byType(CameraVideo));
      await t.tap(find.byKey(const ValueKey('cam-float-full')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
      expect(identical(t.state(find.byType(CameraVideo)), player), isTrue,
          reason: 'на весь экран — то же видео, без второго подключения к камере');
      expect(t.takeException(), isNull);
      await t.tap(find.byKey(const ValueKey('cam-float-close')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('cam-float')), findsNothing);
      expect(CameraFloat.isOpen, isFalse);
    });
  }

  group('Tapo: запись момента прямо из камеры', () {
    final calls = <Map<String, Object>>[];
    var wrong = false, archived = false;
    String? broken;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      CameraSecrets.debugReset();
      calls.clear();
      wrong = false;
      ArchiveMomentView.debugFetch = (_, __, ___) async => archived ? File('a.mp4') : (broken != null ? throw broken! : null);
      ArchiveMomentView.debugPlayer = (f) => Text('архив: ${f.path}', key: const ValueKey('fake-archive'));
      archived = false;
      broken = null;
      CameraVideo.supported = () => true;
      CameraVideo.ownIps = () async => <String>['192.168.0.119'];
      CameraVideo.debugPlayer = (url) => Text('эфир: $url', key: const ValueKey('fake-video'));
      TapoMomentView.debugClipPlayer = (f) => Text('запись: ${f.path}', key: const ValueKey('fake-clip'));
      TapoMomentView.debugFetch = ({required host, required password, required at, required now, onStatus, method}) async {
        calls.add({'host': host, 'password': password, 'at': at, 'method': method ?? ''});
        onStatus?.call('Скачиваем запись из камеры…');
        if (wrong) throw const TapoException('Неверный пароль аккаунта Tapo', code: -40209);
        return TapoClip(File('moment.ts'), at.subtract(const Duration(seconds: 7)), 67, bytes: 6 << 20, method: method ?? 'download');
      };
    });
    tearDown(() {
      CameraVideo.debugPlayer = null;
      ArchiveMomentView.debugFetch = null;
      ArchiveMomentView.debugPlayer = null;
      TapoMomentView.debugOpenFile = null;
      TapoMomentView.debugFetch = null;
      TapoMomentView.debugClipPlayer = null;
      CameraFloat.close();
    });

    const tapo = VenueCamera('Касса', '', liveUrl: 'rtsp://192.168.0.154:554/stream1', liveKind: 'rtsp', vendor: 'tapo');
    final at = DateTime(2026, 12, 6, 0, 7, 42);

    Future<void> open(WidgetTester t, double scale) async {
      t.view.physicalSize = const Size(390, 820);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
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
      CameraFloat.show(ctx, tapo, at: at);
      await t.pumpAndSettle();
    }

    for (final scale in [1.0, 1.6]) {
      testWidgets('устройство заведения пишет камеры — момент из его памяти, без пароля, шрифт ×$scale', (t) async {
        archived = true;
        await open(t, scale);
        expect(find.byKey(const ValueKey('fake-archive')), findsOneWidget);
        expect(find.textContaining('Запись из памяти устройства'), findsOneWidget);
        expect(calls, isEmpty);
        // Эфир — по кнопке; у Tapo — её запись с карты и эфир.
        await t.tap(find.byKey(const ValueKey('arc-to-live')));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('tapo-pwd')), findsOneWidget);
        expect(find.textContaining('Запись из памяти устройства'), findsNothing);
      }, skip: !kSaasMode);

      testWidgets('запись есть, а устройство не отвечает — причина, «Повторить», эфир, шрифт ×$scale', (t) async {
        broken = 'Связь оборвалась — нажмите «Повторить»';
        await open(t, scale);
        expect(find.textContaining('Связь оборвалась'), findsOneWidget);
        broken = null;
        archived = true;
        await t.tap(find.text('Повторить'));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('fake-archive')), findsOneWidget);
      }, skip: !kSaasMode);
    }

    test('Tapo узнаётся по марке и по ссылке ONVIF', () {
      expect(isTapoCamera(tapo), isTrue);
      expect(isTapoCamera(const VenueCamera('A', '', liveUrl: 'rtsp://10.0.0.7:554/stream2')), isTrue);
      expect(isTapoCamera(const VenueCamera('A', '', liveUrl: 'rtsp://10.0.0.7/Streaming/Channels/101')), isFalse);
      // Другая марка с той же ссылкой «/stream1» — не Tapo: не просить пароль
      // и приложение Tapo (23.12.2026).
      for (final v in ['onvif', 'xiaomi', 'imou-cloud', 'reolink', 'hikvision']) {
        expect(isTapoCamera(VenueCamera('B', '', liveUrl: 'rtsp://10.0.0.8:554/stream1', vendor: v)), isFalse, reason: v);
      }
      expect(tapoHostOf(tapo), '192.168.0.154');
      expect(tapoHostOf(const VenueCamera('A', '', liveUrl: 'rtsp://kafe.keenetic.pro:5554/stream1')), '');
    });

    for (final scale in [1.0, 1.6]) {
      testWidgets('пароль один раз → запись момента в окне, «Эфир» и обратно — шрифт ×$scale', (t) async {
        await open(t, scale);
        expect(find.byKey(const ValueKey('tapo-pwd')), findsOneWidget, reason: 'пароля ещё нет');
        expect(t.takeException(), isNull);
        await t.enterText(find.byKey(const ValueKey('tapo-pwd')), 'cloudPass1');
        await t.tap(find.byKey(const ValueKey('tapo-pwd-go')));
        await t.pumpAndSettle();
        expect(calls.single['host'], '192.168.0.154');
        expect(calls.single['password'], 'cloudPass1');
        expect(calls.single['at'], at);
        expect(find.byKey(const ValueKey('fake-clip')), findsOneWidget);
        expect(find.textContaining('Запись с 00:07:35'), findsOneWidget);
        expect(find.textContaining('6,0 МБ'), findsOneWidget);
        final opened = <String>[];
        TapoMomentView.debugOpenFile = (f) async => opened.add(f.path);
        await t.tap(find.byKey(const ValueKey('tapo-open-outside')));
        await t.pumpAndSettle();
        expect(opened, ['moment.ts'], reason: 'запись можно открыть в VLC');
        expect(await CameraSecrets.cloudOf('192.168.0.154'), 'cloudPass1', reason: 'запомнен на устройстве');

        await t.tap(find.byKey(const ValueKey('tapo-to-live')));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
        await t.tap(find.byKey(const ValueKey('tapo-to-moment')));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('fake-clip')), findsOneWidget);
        expect(calls, hasLength(1), reason: 'запись не качается заново');

        // На весь экран — та же запись, без повторного скачивания.
        await t.tap(find.byKey(const ValueKey('cam-float-full')));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('fake-clip')), findsOneWidget);
        expect(calls, hasLength(1));
        expect(t.takeException(), isNull);
      });
    }

    testWidgets('«Запомнить пароль» снят — пароль не сохраняется на устройстве', (t) async {
      await open(t, 1.6);
      expect(find.byKey(const ValueKey('tapo-remember')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('tapo-remember')));
      await t.pump();
      await t.enterText(find.byKey(const ValueKey('tapo-pwd')), 'oneTime');
      await t.tap(find.byKey(const ValueKey('tapo-pwd-go')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('fake-clip')), findsOneWidget);
      expect(await CameraSecrets.cloudOf('192.168.0.154'), isNull);
      expect(t.takeException(), isNull);
    });

    testWidgets('пароль запомнен — запись качается сразу; неверный — забывается', (t) async {
      await CameraSecrets.save('192.168.0.154', user: 'cam', password: 'rtsp-pass');
      await CameraSecrets.saveCloud('192.168.0.154', 'old');
      wrong = true;
      await open(t, 1);
      expect(calls.single['password'], 'old');
      expect(find.byKey(const ValueKey('tapo-error')), findsOneWidget);
      expect(find.textContaining('Неверный пароль'), findsOneWidget);
      expect(await CameraSecrets.cloudOf('192.168.0.154'), isNull);
      expect((await CameraSecrets.of('192.168.0.154'))?['password'], 'rtsp-pass', reason: 'пароль эфира не тронут');
      await t.tap(find.byKey(const ValueKey('tapo-retry')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('tapo-pwd')), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('tapo-live')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('fake-video')), findsOneWidget);
    });
  });

  testWidgets('нет плеера на устройстве (Windows) — кнопка «Открыть в VLC»', (t) async {
    CameraVideo.supported = () => false;
    addTearDown(() => CameraVideo.supported = () => true);
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(body: SizedBox(width: 360, height: 220, child: CameraVideo(urls: ['rtsp://10.0.0.5/s']))),
    ));
    expect(find.text('Открыть в VLC'), findsOneWidget);
  });
}
