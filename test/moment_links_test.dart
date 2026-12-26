import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/moment_links.dart';
import 'package:hookah_pos/utils/camera_links.dart';
import 'package:hookah_pos/widgets/camera_float.dart';
import 'package:hookah_pos/widgets/camera_video.dart';

// Кнопка «🎥 Момент» в боте: касса открывается ссылкой zalpos://moment.
void main() {
  test('ссылка момента: только своя схема и чистые номера', () {
    final m = MomentLinks.parse(Uri.parse('zalpos://moment?t=oSB19xtf&a=abc_123'));
    expect(m?.tenantId, 'oSB19xtf');
    expect(m?.auditId, 'abc_123');
    expect(MomentLinks.parse(Uri.parse('kolibri://table/1')), isNull);
    expect(MomentLinks.parse(Uri.parse('zalpos://moment?t=A')), isNull);
    expect(MomentLinks.parse(Uri.parse('zalpos://moment?t=A/../B&a=x')), isNull);
    expect(MomentLinks.parse(Uri.parse('zalpos://other?t=A&a=x')), isNull);
    expect(MomentLinks.parse(null), isNull);
  });

  test('кнопка «Открыть приложение Tapo» со страницы момента', () {
    expect(MomentLinks.appOf(Uri.parse('zalpos://moment?t=A&a=x&v=tapo'))?.androidPackage, 'com.tplink.iot');
    // Обычный момент и чужое приложение — нет.
    expect(MomentLinks.appOf(Uri.parse('zalpos://moment?t=A&a=x')), isNull);
    expect(MomentLinks.appOf(Uri.parse('zalpos://moment?t=A&a=x&v=com.bank.app')), isNull);
    expect(MomentLinks.appOf(Uri.parse('https://moment?v=tapo')), isNull);
  });

  test('время события: число мс (так пишет касса), секунды, строка, отметка базы', () {
    final want = DateTime.fromMillisecondsSinceEpoch(1765000000000);
    expect(MomentLinks.timeOf(1765000000000), want);
    expect(MomentLinks.timeOf(1765000000), want);
    expect(MomentLinks.timeOf('1765000000000'), want);
    expect(MomentLinks.timeOf({'seconds': 1765000000}), want);
    expect(MomentLinks.timeOf(want.toUtc().toIso8601String()), want);
    expect(MomentLinks.timeOf(null), isNull);
    expect(MomentLinks.timeOf('ерунда'), isNull);
  });

  testWidgets('окно камеры открывается и от Overlay навигатора (ссылка из бота)', (t) async {
    final nav = GlobalKey<NavigatorState>();
    CameraVideo.supported = () => true;
    CameraVideo.ownIps = () async => <String>[];
    CameraVideo.debugPlayer = (url) => const Text('видео', key: ValueKey('fake-video'));
    addTearDown(() {
      CameraVideo.debugPlayer = null;
      CameraFloat.close();
    });
    await t.pumpWidget(MaterialApp(navigatorKey: nav, home: const Scaffold(body: Text('Зал'))));
    CameraFloat.show(nav.currentState!.overlay!.context,
        const VenueCamera('Касса', '', liveUrl: 'rtsp://192.168.0.154:554/stream1', liveKind: 'rtsp'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey('cam-float')), findsOneWidget);
    CameraFloat.close();
    await t.pump();
    expect(t.takeException(), isNull);
  });
}
