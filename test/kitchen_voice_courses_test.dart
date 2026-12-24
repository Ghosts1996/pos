import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/utils/courses.dart';
import 'package:hookah_pos/utils/kitchen_voice.dart';

OrderItem _l(String id, {int course = 0, bool hold = false, int qty = 1}) =>
    OrderItem(menuItemId: id, name: id, price: 100, qty: qty, since: DateTime(2026), course: course, hold: hold);

void main() {
  test('голос: действие и стол', () {
    var c = parseKitchenVoice('Готово стол пять')!;
    expect(c.action, KitchenVoiceAction.ready);
    expect(c.target, 'стол 5');
    c = parseKitchenVoice('принял двадцать третий')!;
    expect(c.action, KitchenVoiceAction.accept);
    expect(c.target, '23');
    c = parseKitchenVoice('выдано вип')!;
    expect(c.action, KitchenVoiceAction.served);
    expect(parseKitchenVoice('какая погода'), isNull);
  });

  test('голос: стол находится точно, неоднозначное — не выполняется', () {
    final names = ['Стол 5', 'Стол 15', 'Веранда 5', 'VIP-зал', 'Барная стойка 2'];
    expect(matchTable('стол 5', names), 0);
    expect(matchTable('15', names), 1);
    expect(matchTable('веранда 5', names), 2);
    expect(matchTable('vip', names), 3);
    expect(matchTable('барная 2', names), 4);
    expect(matchTable('7', names), -1);
    expect(matchTable('5', ['Веранда 5', 'Терраса 5']), -1, reason: 'два стола с номером 5 — не угадываем');
    expect(matchTable('5', ['5', 'Веранда 5']), 0);
  });

  test('курсы: отложенное без номера — как второй, подаём по порядку', () {
    final items = [_l('salad'), _l('steak', course: 2, hold: true), _l('cake', course: 3, hold: true), _l('old', hold: true)];
    expect(courseOf(items[0]), 1);
    expect(courseOf(items[3]), 2);
    expect(nextHeldCourse(items), 2);
    expect(heldByCourse(items).keys.toList(), [2, 3]);
    expect(heldByCourse(items)[2]!.map((i) => i.menuItemId), ['steak', 'old']);
    expect(nextHeldCourse([items[0]]), isNull);
  });

  test('курс строки: курс 2 откладывает, «сразу» возвращает в работу, начатое не прячется', () {
    final fresh = _l('steak');
    final c2 = fresh.withCourse(2);
    expect(c2.course, 2);
    expect(c2.hold, isTrue);
    // Подали, но кухня ещё не взяла: «подать позже» снова откладывает.
    expect(c2.withHold(false).withCourse(2).hold, isTrue);
    expect(courseLabel(3), '3-я подача');
    final back = c2.withCourse(0);
    expect(back.hold, isFalse);
    expect(back.since, isNotNull);
    final started = OrderItem(menuItemId: 'x', name: 'x', price: 1, qty: 1, since: DateTime(2026), accepted: 1);
    expect(started.withCourse(2).hold, isFalse, reason: 'кухня уже взяла — не прячем');
    expect(OrderItem.fromMap(c2.toMap()).course, 2);
    expect(nextCourseTap(0), 2);
    expect(nextCourseTap(2), 3);
    expect(nextCourseTap(4), 0);
  });
}
