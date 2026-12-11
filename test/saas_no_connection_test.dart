import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/screens/saas_no_connection_screen.dart';
import 'package:hookah_pos/screens/saas/saas_device_pairing_screen.dart';
import 'package:hookah_pos/services/saas_device_join_service.dart';

void main() {
  testWidgets('нет связи: понятный текст, без «Firebase», повтор и автоповтор', (t) async {
    t.view.physicalSize = const Size(1280, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    var calls = 0;
    await t.pumpWidget(MaterialApp(
      home: SaasNoConnectionScreen(
        errorDetails: '[firebase_auth/network-request-failed] Нет связи с сервером',
        onRetry: () async {
          calls++;
          throw Exception('всё ещё нет связи');
        },
      ),
    ));
    expect(find.text('Нет связи с сервером ZalPOS'), findsOneWidget);
    expect(find.textContaining('Firebase ещё не настроен'), findsNothing);
    await t.ensureVisible(find.text('Повторить'));
    await t.tap(find.text('Повторить'));
    await t.pump();
    await t.pump();
    expect(calls, 1);
    await t.pump(const Duration(seconds: 16));
    await t.pump();
    expect(calls, 2);
    await t.pumpWidget(const SizedBox());
  });

  test('удалено / заблокировано — понятная причина, остальное как раньше', () {
    expect(venueProblemOf(const VenueGone('Заведение с этим кодом удалено')), 'gone');
    expect(const VenueGone('x'), isA<GatewayNotFound>());
    expect(venueProblemOf(const VenueBlocked()), 'blocked');
    expect(venueProblemOf(Exception('[subscription-blocked] Касса заблокирована: подписка заведения не оплачена')), 'blocked');
    expect(venueProblemOf(StateError('Проверьте интернет')), isNull);
  });
}
