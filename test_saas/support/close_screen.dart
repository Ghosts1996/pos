import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Экран закрыт: подписки отпускают базу через несколько секунд. Большая
/// перемотка (таймеры на часы вперёд) проходит за ноль настоящего времени —
/// запрос, который в этот миг в пути, «не дожидается» ответа и встаёт на
/// повтор через 15 секунд. Поэтому до и после неё идём по секунде, давая
/// серверу ответить на самом деле.
Future<void> closeScreen(WidgetTester t) async {
  Future<void> settle(int seconds) async {
    for (var n = 0; n < seconds; n++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(seconds: 1));
    }
  }

  await t.pumpWidget(const SizedBox());
  await settle(8);
  await t.pump(const Duration(hours: 2));
  await settle(20);
}
