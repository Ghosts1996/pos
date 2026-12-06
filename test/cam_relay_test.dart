import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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

  test('STUN — свой сервер в РФ первым', () {
    expect(CamRelay.iceServers.first['urls'], contains('zalpos.ru'));
  });
}
