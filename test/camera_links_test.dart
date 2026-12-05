import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/camera_links.dart';

void main() {
  test('шаблоны камер заполняются так же, как на сервере (test.antifraud.js)', () {
    // Местное время события — 20:30:00 4 декабря (как часы кассы в заведении).
    final at = DateTime(2026, 12, 4, 20, 30);
    expect(cameraRecordUrl('rtsp://192.168.1.64:554/Streaming/tracks/201?starttime={start:hik}&endtime={end:hik}', at),
        'rtsp://192.168.1.64:554/Streaming/tracks/201?starttime=20261204T202953Z&endtime=20261204T203200Z');
    expect(cameraRecordUrl('rtsp://10.0.0.5:8554/cam/playback?channel=1&subtype=0&starttime={start:dahua}&endtime={end:dahua}', at),
        'rtsp://10.0.0.5:8554/cam/playback?channel=1&subtype=0&starttime=2026_12_04_20_29_53&endtime=2026_12_04_20_32_00');
    expect(cameraRecordUrl('x/{start:ru}/{end:date}/{start:time}/{start}', at),
        'x/04.12.2026%2020%3A29%3A53/2026-12-04/20:29:53/20261204T202953');
    final unix = cameraRecordUrl('rtsp://h/c3/b{start:unix}/e{end:unix}/replay/', at);
    final b = at.subtract(const Duration(seconds: 7)).toUtc().millisecondsSinceEpoch ~/ 1000;
    expect(unix, 'rtsp://h/c3/b$b/e${b + 127}/replay/', reason: 'преролл 7 с, конец через 2 мин');
    expect(cameraRecordUrl('https://x.ru/a?from={start:unixms}', at), 'https://x.ru/a?from=${at.subtract(kCameraPreroll).toUtc().millisecondsSinceEpoch}');
    expect(cameraRecordUrl('', at), '', reason: 'только время — без ссылки');
  });

  test('камеры из документа: без названия — пропускаем', () {
    final cams = VenueCamera.fromDoc({
      'cameras': [
        {'name': 'Касса', 'pattern': 'rtsp://x/{start}'},
        {'name': 'Архив', 'pattern': ''},
        {'pattern': 'rtsp://y'},
      ],
    });
    expect(cams.map((c) => c.name), ['Касса', 'Архив']);
    expect(cams[1].hasLink, isFalse);
    expect(VenueCamera.fromDoc(null), isEmpty);
  });

  test('Vision AI: облако, онлайн-просмотр и привязка к кассе', () {
    final c = VenueCamera.fromDoc({
      'cameras': [
        {'name': 'Касса 1', 'pattern': '', 'provider': 'ivideon', 'liveUrl': 'http://192.168.1.64/mjpeg', 'bind': {'kind': 'pos', 'id': 'k1', 'name': 'Касса 1'}},
        {'name': 'Зал', 'pattern': '', 'liveUrl': 'https://cloud.example.ru/live.m3u8'},
      ],
    });
    expect(c[0].provider, 'ivideon');
    expect(c[0].liveKind, 'mjpeg');
    expect(c[0].bindKind, 'pos');
    expect(c[1].liveKind, 'hls');
    expect(c[1].provider, 'local');
    expect(liveKindOf('https://x.ru/snapshot.jpg'), 'jpeg');
    expect(liveKindOf('https://open.ivideon.com/embed/v3/?camera=1'), 'embed');
  });
}
