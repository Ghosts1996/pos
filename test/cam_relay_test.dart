import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/widgets/cam_relay_hold_card.dart';
import 'package:hookah_pos/services/cam_relay.dart';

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

  test('STUN — свой сервер в РФ первым', () {
    expect(CamRelay.iceServers.first['urls'], contains('zalpos.ru'));
  });

  testWidgets('«Этот телефон передаёт камеры»: переключатель запоминается', (t) async {
    SharedPreferences.setMockInitialValues({});
    CamRelayHoldCard.supported = () => true;
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: CamRelayHoldCard())));
    await t.pumpAndSettle();
    expect(find.text('Этот телефон передаёт камеры'), findsOneWidget);
    expect(await CamRelay.holdOn(), isFalse);
    await CamRelay.setHold(true);
    expect(await CamRelay.holdOn(), isTrue);
  });
}
