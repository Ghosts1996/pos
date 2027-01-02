import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';

void main() {
  test('UPOS: код 0 — оплата прошла, маска карты из второй строки', () {
    final r = SberUposTerminalService.parseResult(latin1.encode('0,OK\r\n************1234\r\n12/29\r\n123456\r\n'));
    expect(r.success, isTrue);
    expect(r.maskedCardNumber, '•• 1234');
    expect(r.operationId, '123456');
  });

  test('UPOS: ненулевой код или мусор — отказ', () {
    expect(SberUposTerminalService.parseResult(latin1.encode('2000,X\r\n')).success, isFalse);
    expect(SberUposTerminalService.parseResult(latin1.encode('')).success, isFalse);
    expect(SberUposTerminalService.parseResult(latin1.encode('abc')).success, isFalse);
  });

  testWidgets('UPOS молчит или вернул мусор — спрашиваем кассира, а не считаем отказом', (t) async {
    late BuildContext ctx;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    Future<bool> ask(List<int>? file, String press, {bool silent = false}) async {
      final r = SberUposTerminalService.settle(file, 900, ctx, silent: silent);
      await t.pumpAndSettle();
      expect(find.textContaining('900'), findsOneWidget);
      await t.tap(find.text(press));
      await t.pumpAndSettle();
      return (await r).success;
    }

    expect(await ask(null, 'Оплата прошла', silent: true), isTrue);
    expect(await ask(null, 'Не прошла', silent: true), isFalse);
    expect(await ask(latin1.encode('ab'), 'Оплата прошла'), isTrue);
    // Ясный ответ — без вопросов.
    expect((await SberUposTerminalService.settle(latin1.encode('0,OK'), 900, ctx)).success, isTrue);
    expect((await SberUposTerminalService.settle(latin1.encode('4401,Отказ'.replaceAll('Отказ', 'X')), 900, ctx)).success, isFalse);
    final far = await SberUposTerminalService.settle(null, 900, null, silent: true);
    expect([far.success, far.errorMessage?.contains('проверьте на экране')], [false, true]);
  });
}
