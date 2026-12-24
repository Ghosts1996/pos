// Окно дня рождения и строки о сроке бонусов у гостя.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/widgets/birthday_picker.dart';

void main() {
  for (final scale in [1.0, 1.6]) {
    testWidgets('дата рождения: 31-е не переезжает в февраль, шрифт ×$scale', (t) async {
      t.view.physicalSize = const Size(360, 640);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      (int, int)? got;
      await t.pumpWidget(MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              body: Builder(
                builder: (c) => TextButton(
                    onPressed: () async => got = await pickBirthday(c, day: 31, month: 1, clearable: true, note: 'Один раз.'),
                    child: const Text('открыть')),
              ),
            ),
          ),
        ),
      ));
      await t.tap(find.text('открыть'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const ValueKey('birthday-month')));
      await t.pumpAndSettle();
      await t.tap(find.text('февраль').last);
      await t.pumpAndSettle();
      expect(find.text('29'), findsOneWidget);
      await t.tap(find.text('Сохранить'));
      await t.pumpAndSettle();
      expect(got, (29, 2));
      expect(t.takeException(), isNull);
    });
  }

  test('срок бонусов: показываем только будущие даты и только при бонусах', () {
    final soon = DateTime.now().add(const Duration(days: 5));
    ClientProfile p(double bonus, {Object? burn, Object? gift}) => ClientProfile(
        uid: 'u', createdAt: DateTime(2026), bonusBalance: bonus, bonusBurnAt: burn as DateTime?, giftUntil: gift as DateTime?);
    expect(bonusTermLines(p(100)), isEmpty);
    expect(bonusTermLines(p(0, burn: soon)), isEmpty);
    expect(bonusTermLines(p(100, burn: soon, gift: soon)), hasLength(2));
  });

  test('начисление выключено: процент 0, пустую карточку гостю не показываем', () {
    addTearDown(() => ClientProfile.accrualOff = false);
    ClientProfile.accrualOff = true;
    expect(ClientProfile(uid: 'u', createdAt: DateTime(2026), totalSpent: 200000).cashbackPercent, 0);
    expect(ClientProfile.hideBonuses(ClientProfile(uid: 'u', createdAt: DateTime(2026))), isTrue);
    expect(ClientProfile.hideBonuses(ClientProfile(uid: 'u', createdAt: DateTime(2026), bonusBalance: 5)), isFalse);
    ClientProfile.accrualOff = false;
    expect(ClientProfile.hideBonuses(ClientProfile(uid: 'u', createdAt: DateTime(2026))), isFalse);
  });
}
