import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/router_upnp.dart';

// «Адрес снаружи» сам: роутер открывает порт камеры (UPnP), внешний адрес — STUN.
void main() {
  test('STUN: внешний адрес из XOR-MAPPED-ADDRESS', () {
    final m = Uint8List(32);
    final bd = ByteData.sublistView(m);
    bd.setUint16(0, 0x0101);
    bd.setUint16(2, 12);
    bd.setUint32(4, 0x2112A442);
    bd.setUint16(20, 0x0020);
    bd.setUint16(22, 8);
    m[25] = 1;
    const ip = [95, 31, 7, 200], ck = [0x21, 0x12, 0xA4, 0x42];
    for (var k = 0; k < 4; k++) {
      m[28 + k] = ip[k] ^ ck[k];
    }
    expect(RouterUpnp.parseStun(m), '95.31.7.200');
  });

  test('частные и общие адреса оператора — не внешние', () {
    for (final ip in ['10.1.2.3', '192.168.0.1', '172.20.1.1', '100.72.3.4']) {
      expect(RouterUpnp.isPrivateIp(ip), isTrue, reason: ip);
    }
    expect(RouterUpnp.isPrivateIp('95.31.7.200'), isFalse);
  });

  test('роутер открывает порт — адрес снаружи готов; общий адрес оператора — понятная причина', () async {
    final calls = <String>[];
    var wan = '95.31.7.200';
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    srv.listen((rq) async {
      final body = await rq.cast<List<int>>().transform(const SystemEncoding().decoder).join();
      final action = '${rq.headers.value('SOAPAction')}';
      calls.add(action);
      if (action.contains('GetExternalIPAddress')) {
        rq.response.write('<r><NewExternalIPAddress>$wan</NewExternalIPAddress></r>');
      } else {
        expect(body, contains('<NewInternalClient>192.168.0.154</NewInternalClient>'));
        expect(body, contains('<NewInternalPort>554</NewInternalPort>'));
        rq.response.write('<ok/>');
      }
      await rq.response.close();
    });
    const desc = '<root><service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType>'
        '<controlURL>/ctl/IPConn</controlURL></service></root>';
    final gw = UpnpGateway.parseDescription(Uri.parse('http://127.0.0.1:${srv.port}/desc.xml'), desc)!;
    RouterUpnp.discover = () async => gw;
    RouterUpnp.publicIp = () async => '95.31.7.200';
    final url = await RouterUpnp.exposeCamera('rtsp://192.168.0.154:554/stream1');
    expect(url, startsWith('rtsp://95.31.7.200:'));
    expect(url, endsWith('/stream1'));
    expect(calls.any((c) => c.contains('AddPortMapping')), isTrue);

    wan = '100.80.1.2';
    await expectLater(() => RouterUpnp.exposeCamera('rtsp://192.168.0.154:554/stream1'),
        throwsA(predicate((e) => '$e'.contains('белый IP'))));
    RouterUpnp.discover = () async => null;
    await expectLater(() => RouterUpnp.exposeCamera('rtsp://192.168.0.154:554/stream1'),
        throwsA(predicate((e) => '$e'.contains('UPnP'))));
    await srv.close(force: true);
  });
}
