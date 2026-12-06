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
