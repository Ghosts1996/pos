import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/pin_guard.dart';

/// Защита от подбора PIN на кассе (SaaS, владелец 14.12.2026): 1-й неверный —
/// «Неверный PIN-код», 2–4-й — «Блокировка через 3 попытки / 2 попытки /
/// 1 попытку», 5-й — блокировка 3 мин, дальше каждый неверный — +3 мин
/// (6, 9, 12…), не больше 30 мин; верный PIN — всё сначала; счётчик в
/// памяти устройства. В hookah-pos ничего не меняется.
void main() {
  test('блокировка: 3, 6, 9… минут, не больше 30', () {
    for (var f = 0; f < 5; f++) {
      expect(PinGuard.lockFor(f), Duration.zero);
    }
    expect(PinGuard.lockFor(5), const Duration(minutes: 3));
    expect(PinGuard.lockFor(6), const Duration(minutes: 6));
    expect(PinGuard.lockFor(7), const Duration(minutes: 9));
    expect(PinGuard.lockFor(8), const Duration(minutes: 12));
    expect(PinGuard.lockFor(14), const Duration(minutes: 30));
    expect(PinGuard.lockFor(500), const Duration(minutes: 30));
    expect(PinGuard.lockFor(1 << 40), const Duration(minutes: 30));
  });

  test('подсказки: сколько попыток до блокировки', () {
    expect(PinGuard.warnText(0), isNull);
    expect(PinGuard.warnText(1), isNull, reason: 'первая ошибка — просто «Неверный PIN-код»');
    expect(PinGuard.warnText(2), 'Блокировка через 3 попытки');
    expect(PinGuard.warnText(3), 'Блокировка через 2 попытки');
    expect(PinGuard.warnText(4), 'Блокировка через 1 попытку');
    expect(PinGuard.warnText(5), 'Следующий неверный PIN — блокировка на 6 мин');
    expect(PinGuard.warnText(6), 'Следующий неверный PIN — блокировка на 9 мин');
    expect(PinGuard.lockedTitle(5), 'Ввод PIN заблокирован на 3 мин');
    expect(PinGuard.lockedHint(const Duration(seconds: 165)), 'Попробуйте снова через 2:45');
    expect(PinGuard.lockedHint(const Duration(milliseconds: 179100)), 'Попробуйте снова через 3:00');
    expect(PinGuard.triesWord(5), 'попыток');
    expect(PinGuard.triesWord(11), 'попыток');
    expect(PinGuard.triesWord(21), 'попытку');
    expect(PinGuard.triesWord(22), 'попытки');
  });

  test('текст ожидания', () {
    expect(PinGuard.waitText(const Duration(seconds: 30)), '30 с');
    expect(PinGuard.waitText(const Duration(seconds: 90)), '1 мин 30 с');
    expect(PinGuard.waitText(const Duration(minutes: 15)), '15 мин');
    expect(PinGuard.failText(Duration.zero), 'Неверный PIN-код');
    expect(PinGuard.failText(const Duration(minutes: 3)), contains('заблокирован на 3 мин'));
  });

  test('счётчик: 4 ошибки без паузы, 5-я — 3 мин, после неё каждая +3 мин; переживает перезапуск', () async {
    SharedPreferences.setMockInitialValues({});
    final g = PinGuard.instance..resetForTest();
    if (!kSaasMode) {
      // hookah-pos: защита выключена, поведение прежнее.
      expect(await g.failed('login'), Duration.zero);
      expect(await g.remaining(), Duration.zero);
      expect(PinGuard.warnText(g.fails), isNull);
      return;
    }
    for (var i = 1; i <= 4; i++) {
      expect(await g.failed('login'), Duration.zero);
      expect(g.fails, i);
    }
    expect(await g.remaining(), Duration.zero, reason: 'до 5-й ошибки — без паузы');
    expect(await g.failed('login'), const Duration(minutes: 3));
    final left = await g.remaining();
    expect(left > const Duration(minutes: 2, seconds: 55) && left <= const Duration(minutes: 3), isTrue);
    expect(g.remainingNow() <= const Duration(minutes: 3), isTrue);

    // «Перезапуск кассы»: память устройства та же — блокировка остаётся.
    g.resetForTest();
    expect(await g.remaining() > Duration.zero, isTrue);
    expect(g.fails, 5);

    // Блокировка прошла (в памяти — время в прошлом): следующая ошибка — 6 мин.
    final p = await SharedPreferences.getInstance();
    await p.setInt('pin_guard_until', DateTime.now().subtract(const Duration(seconds: 1)).millisecondsSinceEpoch);
    g.resetForTest();
    expect(await g.remaining(), Duration.zero);
    expect(await g.failed('login'), const Duration(minutes: 6));

    // Часы перевели назад: остаток не больше самой блокировки.
    await p.setInt('pin_guard_until', DateTime.now().add(const Duration(days: 3)).millisecondsSinceEpoch);
    g.resetForTest();
    expect(await g.remaining(), const Duration(minutes: 6));

    await g.succeeded();
    expect(await g.remaining(), Duration.zero);
    g.resetForTest();
    expect(await g.failed('lock'), Duration.zero, reason: 'после верного PIN — снова 5 попыток');
    expect(PinGuard.warnText(g.fails), isNull);
  });
}
