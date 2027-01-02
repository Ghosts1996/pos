// Весы, которые ведут себя плохо: половина строки, перегруз, обрыв связи.
// Касса не продаёт по чужому или прошлому весу.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/scales/scale.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/weigh_dialog.dart';

/// Весы в сети: [chunks] уходят кусками, как их режет сеть.
Future<(ServerSocket, int)> _scale(List<String> chunks, {bool close = false, int pause = 30}) async {
  final s = await ServerSocket.bind('127.0.0.1', 0);
  s.listen((c) async {
    c.listen((_) {}, onError: (Object _) {});
    c.done.ignore();
    try {
      for (final x in chunks) {
        c.write(x);
        await c.flush();
        await Future<void>.delayed(Duration(milliseconds: pause));
      }
      if (close) await c.close();
    } catch (_) {}
  });
  return (s, s.port);
}

void main() {
  group('весы', () {
    Future<Object> read(List<String> chunks, {bool close = false, List<int> ask = const []}) async {
      final (s, port) = await _scale(chunks, close: close);
      try {
        final r = await readTcpScale('127.0.0.1', port, request: ask, timeout: const Duration(seconds: 2));
        return (r.kg, r.stable);
      } on StateError catch (e) {
        return e.message;
      } finally {
        await s.close();
      }
    }

    test('непрерывная передача: половина строки в начале и в конце — не вес', () async {
      // Подключились посреди «ST,GS,+  0.350kg».
      expect(await read(['50kg\r\nST,GS,+  0.350kg\r\n']), (0.35, true));
      expect(await read(['50kg\r\n', 'ST,GS,+  0.350kg\r\n']), (0.35, true));
      // Хвост следующей строки пришёл вместе с прошлой.
      expect(await read(['ST,GS,+  1.250kg\r\nST,GS,+  1.250kg\r\nST,GS,+  1']), (1.25, true));
      // Число разрезано сетью.
      expect(await read(['ST,GS,+  0.3', '50kg\r\nST,GS,+  0.350kg\r\n']), (0.35, true));
    });

    test('весы шлют вес один раз — берём его; груз качается — так и говорим', () async {
      expect(await read(['ST,GS,+  0.350kg\r\n']), (0.35, true));
      expect(await read(['US,GS,+  0.412kg\r\nUS,GS,+  0.398kg\r\n']), (0.398, false));
      expect(await read(['\x02  0.275 kg\x03'], ask: const [5]), (0.275, true));
      expect(await read(['0.480'], close: true), (0.48, true));
    });

    test('перегруз: прошлый вес не подставляем', () async {
      expect(await read(['ST,GS,+  5.350kg\r\nOL,GS,+ ------kg\r\n']), scaleOverload);
      expect(await read(['OL,GS,+99999.9kg\r\nOL,GS,+99999.9kg\r\n']), scaleOverload);
      expect(await read(['ST,GS,+  0.350kg\r\nOVER\r\n']), scaleOverload);
      final body = [cmdError, 0x08];
      final crc = crc16(body);
      expect(() => parseMassaK([0xF8, 0x55, 0xCE, 2, 0, ...body, crc & 255, crc >> 8]),
          throwsA(isA<StateError>().having((e) => e.message, 'текст', scaleOverload)));
    });

    test('молчат, закрыли связь, нет в сети — понятная причина, касса не ждёт дольше срока', () async {
      expect(await read([]), contains('не прислали вес'));
      expect(await read([], close: true), contains('закрыли связь'));
      await expectLater(readTcpScale('127.0.0.1', 1), throwsStateError);
    });

    testWidgets('весы пропали посреди взвешивания — по старому весу не продать', (t) async {
      Future<ScaleReading> Function() now = () async => const ScaleReading(0.35, true);
      await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: Scaffold(body: WeighDialog(name: 'Сыр', perKg: 1000, reader: () => now()))));
      bool can() => t.widgetList<ButtonStyleButton>(find.byWidgetPredicate((w) => w is FilledButton || w is ElevatedButton)).last.onPressed != null;
      Future<void> tick() => t.pump(const Duration(milliseconds: 750)).then((_) => t.pump());
      await tick();
      expect(can(), isTrue);
      now = () async => throw StateError('Связь с весами оборвалась');
      await tick();
      expect(find.text('Связь с весами оборвалась'), findsOneWidget);
      expect(can(), isFalse, reason: 'раньше оставался прошлый вес 0,350 кг');
      for (final (r, text) in [
        (const ScaleReading(0, true), 'На весах пусто — положите товар'),
        (const ScaleReading(-0.12, true), 'Весы показывают минус — нажмите на них «Ноль» или «Тара»'),
        (const ScaleReading(0.5, false), 'Груз качается — подождите'),
        (const ScaleReading(250, true), scaleOverload),
      ]) {
        now = () async => r;
        await tick();
        expect(find.text(text), findsOneWidget);
        expect(can(), isFalse);
      }
      now = () async => const ScaleReading(0.5, true);
      await tick();
      expect(can(), isTrue);
    });
  });
}
