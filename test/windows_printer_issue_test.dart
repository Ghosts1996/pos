import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/printers/device_printers.dart';

void main() {
  test('принтер в порядке — причины нет', () {
    expect(windowsPrinterIssue({'status': 0, 'attributes': 0, 'jobs': 0, 'port': 'USB001'}, afterTest: true), isNull);
    expect(windowsPrinterIssue(null), isNull);
  });
  test('пауза, автономно, нет бумаги', () {
    expect(windowsPrinterIssue({'status': 0x1, 'attributes': 0, 'jobs': 1}), contains('приостановлена'));
    expect(windowsPrinterIssue({'status': 0, 'attributes': 0x400, 'jobs': 1}), contains('автономно'));
    expect(windowsPrinterIssue({'status': 0x10, 'attributes': 0, 'jobs': 0}), contains('нет бумаги'));
    expect(windowsPrinterIssue({'status': 0x80, 'attributes': 0, 'jobs': 0}), contains('кабель'));
  });
  test('задание висит в очереди — подсказка про порт, только после теста', () {
    final st = {'status': 0, 'attributes': 0, 'jobs': 1, 'port': 'LPT1:'};
    expect(windowsPrinterIssue(st), isNull);
    expect(windowsPrinterIssue(st, afterTest: true), allOf(contains('LPT1:'), contains('USB001')));
  });
}
