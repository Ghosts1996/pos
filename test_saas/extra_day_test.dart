// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/tenant_models.dart';
import 'package:hookah_pos/screens/saas/saas_subscription_blocked_screen.dart';
import 'package:hookah_pos/services/subscription_gate.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/extra_day_frame.dart';

/// «Продлить на 24 часа» и строка сверху — только в эти сутки.
void main() {
  const day = Duration(days: 1);
  final now = DateTime.now();
  SubscriptionInfo sub(String status, {DateTime? end, DateTime? trial, DateTime? at, DateTime? until}) => SubscriptionInfo(
      tenantId: 't', planId: 'start', status: status, currentPeriodEnd: end, trialEndsAt: trial,
      pastDueSince: now.subtract(const Duration(hours: 2)), extraDayAt: at, extraDayUntil: until);
  void put(SubscriptionInfo s, TenantStatus t) => SubscriptionGate.debugSetSubscription(s, tenant: t);

  setUpAll(() async {
    final font = FontLoader('Onest');
    for (final f in Directory('assets/fonts').listSync().whereType<File>().where((f) => f.path.contains('Onest'))) {
      font.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
    }
    await font.load();
  });
  tearDown(SubscriptionGate.stop);

  test('строка — только пока идут взятые сутки', () {
    final until = now.add(day);
    final cases = <String, (SubscriptionInfo, bool)>{
      'обычная оплаченная': (sub('active', end: now.add(day * 20)), false),
      'оплачено, конец завтра, сутки не брали': (sub('active', end: until), false),
      'пробный кончается завтра': (sub('trial', trial: until), false),
      'сутки после оплаченного срока': (sub('active', end: until, at: now, until: until), true),
      'сутки после пробного': (sub('trial', trial: until, at: now, until: until), true),
      'сутки вышли': (sub('active', end: now.subtract(day), at: now.subtract(day * 2), until: now.subtract(day)), false),
      'сутки взяли, но срок продлили': (sub('active', end: now.add(day * 31), at: now, until: until), false),
      'после суток снова закрыто': (sub('past_due', end: now, at: now.subtract(day), until: now), false),
    };
    cases.forEach((name, c) {
      put(c.$1, c.$1.status == 'past_due' ? TenantStatus.pastDue : TenantStatus.active);
      expect(SubscriptionGate.extraDayUntil.value, c.$2 ? until : isNull, reason: name);
    });
  });

  test('кнопка — только если закрыто из-за срока и сутки ещё не брали', () {
    put(sub('past_due', end: now), TenantStatus.pastDue);
    expect(SubscriptionGate.blocked.value, isTrue);
    expect(SubscriptionGate.canTakeExtraDay, isTrue);
    put(sub('past_due', end: now, at: now.subtract(day)), TenantStatus.pastDue);
    expect(SubscriptionGate.canTakeExtraDay, isFalse);
    put(sub('cancelled', end: now), TenantStatus.suspended);
    expect(SubscriptionGate.canTakeExtraDay, isFalse);
  });

  test('время — сегодня или завтра', () {
    expect(ExtraDayStrip.when(DateTime(2026, 12, 28, 14, 5), DateTime(2026, 12, 27, 14, 5)), 'до завтра, 14:05');
    expect(ExtraDayStrip.when(DateTime(2026, 12, 28, 2, 30), DateTime(2026, 12, 28, 1)), 'сегодня до 02:30');
  });

  testWidgets('строка появляется и исчезает, экран под ней не сбрасывается', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.current,
      builder: (_, child) => ExtraDayFrame(child: child!),
      home: const Scaffold(body: TextField(key: Key('x'))),
    ));
    expect(find.byKey(const Key('extra-day-strip')), findsNothing);
    await t.enterText(find.byKey(const Key('x')), 'набранное');
    final until = now.add(day);
    put(sub('active', end: until, at: now, until: until), TenantStatus.active);
    await t.pump();
    expect(find.textContaining('Подписка просрочена'), findsOneWidget);
    expect(find.text('Оплатить'), findsOneWidget);
    expect(t.getSize(find.byKey(const Key('extra-day-strip'))).height, lessThanOrEqualTo(48));
    put(sub('active', end: now.add(day * 31)), TenantStatus.active);
    await t.pump();
    expect(find.byKey(const Key('extra-day-strip')), findsNothing);
    expect(find.text('набранное'), findsOneWidget);
    SubscriptionGate.stop();
  });

  for (final (name, size, scale) in [('телефон', const Size(360, 640), 1.6), ('телефон', const Size(390, 844), 1.0), ('планшет', const Size(1280, 800), 1.0)]) {
    testWidgets('плашка и строка: $name ${size.width.round()} ×$scale', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      put(sub('past_due', end: now), TenantStatus.pastDue);
      Widget app(Widget home) => MaterialApp(
          theme: AppTheme.current,
          builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: ExtraDayFrame(child: child!)),
          home: home);
      await t.pumpWidget(app(const SaasSubscriptionBlockedScreen()));
      expect(find.byKey(const Key('extra-day')), findsOneWidget);
      expect(t.takeException(), isNull);
      // Сервера в тесте нет — понятная ошибка, кнопка снова нажимается.
      await t.ensureVisible(find.byKey(const Key('extra-day')));
      await t.tap(find.byKey(const Key('extra-day')));
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('проверьте интернет'), findsOneWidget);
      final until = now.add(day);
      put(sub('active', end: until, at: now, until: until), TenantStatus.active);
      await t.pumpWidget(app(const Scaffold(body: Text('зал'))));
      expect(find.byKey(const Key('extra-day-strip')), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      SubscriptionGate.stop();
    });
  }
}
