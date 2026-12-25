// «Программа лояльности»: начислять ли бонусы, когда они сгорают, подарок ко
// дню рождения и его срок — каждая настройка записывается сразу.
//   SHOTS=<папка> flutter test --update-goldens … — снимки.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/screens/admin/loyalty_settings_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/theme/app_theme.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _shots = Platform.environment['SHOTS'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    final font = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      font.addFont(File('assets/fonts/Onest-$w.ttf').readAsBytes().then((b) => ByteData.view(b.buffer)));
    }
    await font.load();
    final icons = File('${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(icons.readAsBytes().then((b) => ByteData.view(b.buffer)))).load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('loy'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  for (final scale in [1.0, 1.6]) {
    testWidgets('настройки бонусов (шрифт ×$scale)', (tester) async {
      tester.view.physicalSize = const Size(390, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final doc = AppScope.col('settings').doc('loyalty');
      Future<void> settle() async {
        for (var i = 0; i < 10; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
          await tester.pump(const Duration(milliseconds: 120));
        }
      }

      // Запись уходит на сервер: под нагрузкой — дольше обычного.
      Future<void> until(bool Function() ready) async {
        for (var i = 0; i < 6 && !ready(); i++) {
          await settle();
        }
        expect(ready(), isTrue);
      }

      // Время записи ставит сервер: ждём, пока он её подтвердит, — иначе в
      // своей ещё не принятой записи на его месте пусто.
      Future<Map<String, dynamic>> saved() async => (await tester.runAsync(() async {
            for (var i = 0; i < 100; i++) {
              final d = await doc.get();
              if (!d.metadata.hasPendingWrites) return d.data();
              await Future<void>.delayed(const Duration(milliseconds: 80));
            }
            return (await doc.get()).data();
          }))!;
      Future<void> toggle(String key) async {
        final f = find.byKey(ValueKey(key));
        tester.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
        await tester.pump();
        await tester.scrollUntilVisible(f, 200, scrollable: find.byType(Scrollable).first);
        await tester.ensureVisible(f);
        await tester.pump();
        await tester.tap(f);
        await settle();
      }

      Future<void> answer(String v) async {
        await tester.enterText(find.byType(TextField).last, v);
        await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('Сохранить')));
        await settle();
      }

      await tester.runAsync(() => doc.set({'excludeTobaccoFromPromo': true}));
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.current,
        home: Builder(
            builder: (c) => MediaQuery(
                data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: const LoyaltySettingsScreen())),
      ));
      await settle();
      expect(find.byKey(const ValueKey('loy-gift-burn')), findsNothing, reason: 'подарок по умолчанию выключен');

      await toggle('loy-burn');
      await answer('3'); // меньше двух недель нельзя
      expect(find.text('Число от 14 до 1095'), findsOneWidget);
      await answer('90');
      await toggle('loy-birthday');
      await answer('500');
      await toggle('loy-gift-burn');
      await answer('21');
      var s = await saved();
      expect([s['bonusDays'], s['birthdayBonus'], s['birthdayDays'], s['bonusDaysAt'] != null], [90, 500, 21, true]);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 900));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('90 дней'), findsWidgets);
      if (_shots.isNotEmpty) {
        await expectLater(find.byType(LoyaltySettingsScreen), matchesGoldenFile('$_shots/loyalty_$scale.png'));
      }

      await toggle('loy-accrual');
      await until(() => ClientProfile.accrualOff);
      await toggle('loy-birthday');
      await toggle('loy-burn');
      s = await saved();
      expect([s['accrualOff'], s['birthdayBonus'], s['bonusDays'], s['excludeTobaccoFromPromo']], [true, 0, 0, true]);
      await toggle('loy-accrual');
      await until(() => !ClientProfile.accrualOff);
      expect(tester.takeException(), isNull);
      await closeScreen(tester);
    });
  }
}
