// «Найти в сети» у камер: марка по открытым портам и настоящий перебор
// портов (на своих портах 127.0.0.1). Список марок кассы совпадает с сервером.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/printers/lan_scan.dart';
import 'package:hookah_pos/utils/camera_links.dart';

void main() {
  test('марка по портам', () {
    expect(guessCameraVendor({554, 8000}), 'hikvision');
    expect(guessCameraVendor({37777}), 'dahua');
    expect(guessCameraVendor({554, 34567}), 'xmeye');
    expect(guessCameraVendor({554, 2020}), 'tapo');
    expect(guessCameraVendor({554, 9000}), 'reolink');
    expect(guessCameraVendor({9000}), isNull);
    expect(guessCameraVendor({554}), isNull);
    expect(looksLikeCamera({9000}), isFalse, reason: '9000 без RTSP — не камера');
    expect(looksLikeCamera({8899}), isTrue);
    for (final g in ['hikvision', 'dahua', 'xmeye', 'tapo', 'reolink']) {
      expect(kCameraVendors.any((v) => v.id == g), isTrue, reason: 'марка $g есть в списке кассы');
    }
  });

  test('перебор портов находит «камеру» и узнаёт марку', () async {
    final rtsp = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final hik = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    rtsp.listen((s) => s.destroy());
    hik.listen((s) => s.destroy());
    final free = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final closed = free.port;
    await free.close();
    try {
      final found = await scanLanCameras(
        hosts: ['127.0.0.1'],
        ports: {rtsp.port: 'rtsp', hik.port: 'hikvision', closed: 'dahua'},
      );
      expect(found.single.host, '127.0.0.1');
      expect(found.single.vendor, 'hikvision');
      expect(found.single.ports, {rtsp.port, hik.port});
    } finally {
      await rtsp.close();
      await hik.close();
    }
  });

  test('марки кассы и сервера — один список', () {
    final src = File('saas-gateway/antifraud.js').readAsStringSync();
    final block = src.substring(src.indexOf('const CAMERA_BRANDS = ['), src.indexOf('];', src.indexOf('const CAMERA_BRANDS = [')));
    final ids = RegExp(r'\["([^"]+)", "[^"]+", "([^"]+)"').allMatches(block).map((m) => '${m[1]}:${m[2]}').toList();
    expect(kCameraVendors.map((v) => '${v.id}:${v.family}').toList(), ids);
    expect(cameraPattern(vendor: 'ltv', host: '10.0.0.2'), startsWith('rtsp://10.0.0.2:554/Streaming/tracks/101'));
    expect(cameraPattern(vendor: 'xiaomi', host: '10.0.0.2'), '');
    expect(cameraProblem(vendor: 'xiaomi'), isNull, reason: 'адрес не обязателен');
    expect(ids.length, greaterThanOrEqualTo(30));
  });
}
