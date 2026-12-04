import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/camera_links.dart';

void main() {
  test('шаблоны камер заполняются так же, как на сервере (test.antifraud.js)', () {
    // Местное время события — 20:30:00 4 декабря (как часы кассы в заведении).
    final at = DateTime(2026, 12, 4, 20, 30);
    expect(cameraRecordUrl('rtsp://192.168.1.64:554/Streaming/tracks/201?starttime={start:hik}&endtime={end:hik}', at),
        'rtsp://192.168.1.64:554/Streaming/tracks/201?starttime=20261204T202900Z&endtime=20261204T203200Z');
    expect(cameraRecordUrl('rtsp://10.0.0.5:8554/cam/playback?channel=1&subtype=0&starttime={start:dahua}&endtime={end:dahua}', at),
        'rtsp://10.0.0.5:8554/cam/playback?channel=1&subtype=0&starttime=2026_12_04_20_29_00&endtime=2026_12_04_20_32_00');
    expect(cameraRecordUrl('x/{start:ru}/{end:date}/{start:time}/{start}', at),
        'x/04.12.2026%2020%3A29%3A00/2026-12-04/20:29:00/20261204T202900');
    final unix = cameraRecordUrl('rtsp://h/c3/b{start:unix}/e{end:unix}/replay/', at);
    final b = at.subtract(const Duration(minutes: 1)).toUtc().millisecondsSinceEpoch ~/ 1000;
    expect(unix, 'rtsp://h/c3/b$b/e${b + 180}/replay/');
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
}
