import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/widgets/guest_startup_error.dart';

void main() {
  const denied = '[cloud_firestore/permission-denied] Нет доступа: tenants/abc/clients/xyz';

  Future<List<String>> show(WidgetTester tester, String details, Future<void> Function()? retry) async {
    final sent = <String>[];
    await tester.pumpWidget(MaterialApp(home: GuestStartupError(details: details, onRetry: retry, report: (d) async => sent.add(d))));
    return sent;
  }

  testWidgets('отказ сервера: гость не видит код, сбой уходит нам, есть «Повторить»', (tester) async {
    var tries = 0;
    final sent = await show(tester, denied, () async => tries++);
    expect(find.textContaining('permission'), findsNothing);
    expect(find.textContaining('tenants/'), findsNothing);
    expect(find.text('Приложение не открылось'), findsOneWidget);
    expect(sent, [denied]);
    await tester.tap(find.byKey(const Key('guest-retry')));
    await tester.pump();
    expect(tries, 1);
    await tester.pump(const Duration(seconds: 40));
    expect(tries, 1, reason: 'отказ сами не повторяем');
  });

  testWidgets('нет связи: пробуем сами каждые 15 секунд, на сервер не жалуемся', (tester) async {
    var tries = 0;
    final sent = await show(tester, 'SocketException: Failed host lookup', () async => tries++);
    expect(find.text('Не удалось подключиться'), findsOneWidget);
    expect(find.textContaining('Socket'), findsNothing);
    await tester.pump(const Duration(seconds: 16));
    expect(tries, 1);
    expect(sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('понятное объяснение по-русски показываем как есть', (tester) async {
    const t = 'Это приложение не привязано ни к одному заведению — обратитесь к администратору заведения.';
    final sent = await show(tester, t, null);
    expect(find.text(t), findsOneWidget);
    expect(sent, isEmpty);
  });
}
