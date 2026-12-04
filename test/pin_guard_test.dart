import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/pin_guard.dart';

/// Защита от подбора PIN на кассе (SaaS): 5 ошибок без паузы, дальше пауза
/// удваивается от 30 с до 15 мин; верный PIN — всё сначала; счётчик в памяти
/// устройства. В hookah-pos ничего не меняется.
void main() {
  test('пауза: 5 ошибок без неё, дальше 30 с · 1 мин · 2 мин… не больше 15 мин', () {
    expect(PinGuard.lockFor(4), Duration.zero);
    expect(PinGuard.lockFor(5), const Duration(seconds: 30));
    expect(PinGuard.lockFor(6), const Duration(minutes: 1));
    expect(PinGuard.lockFor(7), const Duration(minutes: 2));
    expect(PinGuard.lockFor(9), const Duration(minutes: 8));
    expect(PinGuard.lockFor(10), const Duration(minutes: 15));
    expect(PinGuard.lockFor(500), const Duration(minutes: 15));
  });

  test('текст ожидания', () {
    expect(PinGuard.waitText(const Duration(seconds: 30)), '30 с');
    expect(PinGuard.waitText(const Duration(milliseconds: 29100)), '30 с');
    expect(PinGuard.waitText(const Duration(seconds: 90)), '1 мин 30 с');
    expect(PinGuard.waitText(const Duration(minutes: 15)), '15 мин');
    expect(PinGuard.failText(Duration.zero), 'Неверный PIN-код');
    expect(PinGuard.failText(const Duration(seconds: 30)), contains('подождите 30 с'));
  });

  test('счётчик: ошибки, пауза, верный PIN сбрасывает; переживает перезапуск', () async {
    SharedPreferences.setMockInitialValues({});
    final g = PinGuard.instance..resetForTest();
    if (!kSaasMode) {
      // hookah-pos: защита выключена, поведение прежнее.
      expect(await g.failed('login'), Duration.zero);
      expect(await g.remaining(), Duration.zero);
      return;
    }
    for (var i = 0; i < 4; i++) {
      expect(await g.failed('login'), Duration.zero);
    }
    expect(await g.remaining(), Duration.zero, reason: 'опечатки — без паузы');
    expect(await g.failed('login'), const Duration(seconds: 30));
    final left = await g.remaining();
    expect(left > const Duration(seconds: 25) && left <= const Duration(seconds: 30), isTrue);

    // «Перезапуск кассы»: память устройства та же — пауза остаётся.
    g.resetForTest();
    expect(await g.remaining() > Duration.zero, isTrue);

    await g.succeeded();
    expect(await g.remaining(), Duration.zero);
    g.resetForTest();
    expect(await g.failed('lock'), Duration.zero, reason: 'после верного PIN — снова 5 попыток');
  });
}
