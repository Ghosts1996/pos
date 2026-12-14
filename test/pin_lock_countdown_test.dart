import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/screens/pin_lock_screen.dart';
import 'package:hookah_pos/services/app_lock.dart';
import 'package:hookah_pos/services/pin_guard.dart';
import 'package:hookah_pos/utils/constants.dart';

/// Экран блокировки кассы (SaaS): «Блокировка через 3 попытки / 2 попытки /
/// 1 попытку», 5-я ошибка — «Ввод PIN заблокирован на 3 мин» с отсчётом,
/// цифры не нажимаются, после отсчёта — «Следующий неверный PIN — 6 мин».
final _anya = Employee(
  id: 'e1',
  name: 'Аня',
  pinCode: '1111',
  role: AppConstants.roleEmployee,
  position: AppConstants.positionWaiter,
);

Future<void> _type(WidgetTester tester, String pin) async {
  for (final d in pin.split('')) {
    await tester.tap(find.bySemanticsLabel(d));
    await tester.pump();
  }
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  setUp(() {
    AppLock.instance.signedOut();
    SharedPreferences.setMockInitialValues({});
    PinGuard.instance.resetForTest();
  });

  for (final scale in [1.0, 1.6]) {
    testWidgets('отсчёт попыток и блокировка 3 мин (шрифт ×$scale)', (tester) async {
      if (!kSaasMode) return;
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      AppLock.instance.signedIn(_anya);
      AppLock.instance.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: const Size(360, 780), textScaler: TextScaler.linear(scale)),
          child: PinLockScreen(employee: _anya),
        ),
      ));
      await tester.pump();

      await _type(tester, '2222');
      expect(find.text('Неверный PIN-код'), findsOneWidget);
      expect(find.textContaining('Блокировка через'), findsNothing, reason: 'первая ошибка — без подсказки');

      await _type(tester, '2222');
      expect(find.text('Блокировка через 3 попытки'), findsOneWidget);
      await _type(tester, '2222');
      expect(find.text('Блокировка через 2 попытки'), findsOneWidget);
      await _type(tester, '2222');
      expect(find.text('Блокировка через 1 попытку'), findsOneWidget);

      await _type(tester, '2222');
      expect(find.text('Ввод PIN заблокирован на 3 мин'), findsOneWidget);
      expect(find.textContaining(RegExp(r'Попробуйте снова через (3:00|2:5\d)')), findsOneWidget);

      // Цифры не нажимаются: даже верный PIN не пускает.
      await _type(tester, '1111');
      expect(AppLock.instance.locked.value?.id, 'e1');
      expect(PinGuard.instance.fails, 5, reason: 'во время блокировки попытки не считаются');

      await tester.pump(const Duration(seconds: 2));
      expect(find.textContaining('Попробуйте снова через'), findsOneWidget);
      expect(tester.takeException(), isNull);
      // Закрываем экран — таймер отсчёта не должен остаться висеть.
      await tester.pumpWidget(const SizedBox());
    });
  }
}
