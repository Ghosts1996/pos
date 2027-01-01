// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
// Терминал в телефоне: касса открывает приложение банка с суммой, спрашивает
// итог, помнит незаконченную оплату, а с другой кассы сумма приходит сюда.
// Приложение банка подставное. Снимки: SHOTS=<папка>.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/screens/admin/integrations_settings_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/camera_app_launcher.dart';
import 'package:hookah_pos/services/demo_gate.dart' show appNavigatorKey;
import 'package:hookah_pos/services/device_hub.dart';
import 'package:hookah_pos/services/hardware_check.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/print_hub.dart';
import 'package:hookah_pos/services/terminal/phone_terminal.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  final opened = <String>[];
  var installed = true;

  setUpAll(() async {
    PrintHub.debugNoWebHelp = true;
    SharedPreferences.setMockInitialValues({});
    for (final f in jsonDecode(await rootBundle.loadString('FontManifest.json')) as List) {
      final l = FontLoader(f['family'] as String);
      for (final x in f['fonts'] as List) {
        l.addFont(rootBundle.load(x['asset'] as String));
      }
      await l.load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('term'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    PhoneTerminalService.debugCanOpen = true;
    PhoneTerminalService.debugReady = true;
    launchInstalledApp = (pkg) async {
      opened.add(pkg);
      return installed;
    };
  });
  tearDownAll(() async {
    paymentTerminalService = ManualTerminalService();
    engine.dispose();
    PhoneTerminalService.debugCanOpen = PhoneTerminalService.debugReady = null;
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 160 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what; на экране: ${[for (final e in find.byType(Text).evaluate()) (e.widget as Text).data].take(14)}');
  }

  Future<void> shot(WidgetTester t, String name) async {
    await t.pump(const Duration(milliseconds: 400));
    if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
  }

  Future<void> show(WidgetTester t, Widget home, {double scale = 1, bool tall = false}) async {
    await t.binding.setSurfaceSize(Size(390, tall ? 2300 : 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      navigatorKey: appNavigatorKey,
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: home,
    ));
  }

  Future<Map<String, dynamic>> saved(WidgetTester t) async =>
      (await t.runAsync(() => AppScope.col('settings').doc('integrations').get(const GetOptions(source: Source.server))))!.data()!;

  const app = PhoneTerminalApp('tbank', 'Pay to phone', 'ru.tinkoff.posterminal', 'tbank');
  final paid = find.byKey(const Key('phone-paid'));

  Future<BuildContext> screen(WidgetTester t, {double scale = 1}) async {
    late BuildContext ctx;
    await show(t, Scaffold(body: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })), scale: scale);
    return ctx;
  }

  Future<void> clean(WidgetTester t, {String mode = ''}) async {
    opened.clear();
    installed = true;
    await t.runAsync(() async {
      await (await SharedPreferences.getInstance()).clear();
      await PhoneTerminalService.setMode(mode);
    });
  }

  test('пакет из ссылки магазина, настройки, чужой текст', () {
    expect(PhoneTerminalApp.packageOf('https://www.rustore.ru/catalog/app/ru.bank.pos?utm=1'), 'ru.bank.pos');
    expect(PhoneTerminalApp.packageOf('https://play.google.com/store/apps/details?id=ru.bank.pos&hl=ru'), 'ru.bank.pos');
    expect(PhoneTerminalApp.packageOf(' ru.bank.pos '), 'ru.bank.pos');
    for (final bad in ['', 'терминал', 'https://bank.ru/app', 'ru.bank;end', 'ru..bank']) {
      expect(PhoneTerminalApp.packageOf(bad), isNull, reason: bad);
    }
    PaymentTerminalService of(Map<String, dynamic> d) => buildTerminalService({'terminalProvider': 'phone', ...d});
    expect(of({}).isAvailable, isFalse);
    expect((of({'terminalPhoneApp': 'vtb'}) as PhoneTerminalService).app!.bank, 'ВТБ');
    final other = (of({'terminalPhoneApp': 'other', 'terminalPhoneName': 'Мой банк', 'terminalPhoneLink': 'x'}) as PhoneTerminalService).app!;
    expect((other.name, other.androidPackage, other.bank), ('Мой банк', '', 'Мой банк'));
    expect({for (final a in PhoneTerminalApp.all) a.id}.length, PhoneTerminalApp.all.length);
    for (final a in PhoneTerminalApp.all) {
      expect(PhoneTerminalApp.packageOf(a.androidPackage), a.androidPackage);
      expect(a.bank, isNotEmpty);
    }
  });

  testWidgets('настройки: выбрали Pay to phone, включили приём здесь, сохранили', (t) async {
    await clean(t);
    await t.runAsync(() => AppScope.col('settings').doc('integrations').set({'terminalProvider': 'phone'}));
    await show(t, const IntegrationsSettingsScreen(focus: 'terminal'), scale: 1.3, tall: true);
    await wait(t, () => find.byKey(const Key('phone-app-tbank')).evaluate().isNotEmpty, 'приложения');
    expect(find.text('Выберите приложение банка'), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-app-tbank')));
    await t.pump();
    expect(find.text('Касса открывает Pay to phone'), findsOneWidget);
    await t.ensureVisible(find.byKey(const Key('phone-here')));
    await t.tap(find.byKey(const Key('phone-here')));
    await wait(t, () => PhoneTerminalService.here, 'приём здесь');
    await shot(t, 'phone_settings');
    await t.tap(find.widgetWithText(FilledButton, 'Сохранить').last);
    await wait(t, () => find.text('Сохранено').evaluate().isNotEmpty, 'сохранили');
    final d = await saved(t);
    expect([d['terminalProvider'], d['terminalPhoneApp']], ['phone', 'tbank']);
    expect((await t.runAsync(HardwareCheck.terminal))!.text, contains('Pay to phone'));
    expect(t.takeException(), isNull);
    engine.debugStop();
    await closeScreen(t);
    engine.debugResume();
  });

  testWidgets('оплата: первый раз по кнопке, дальше приложение открывается само', (t) async {
    await clean(t);
    final ctx = await screen(t, scale: 1.6);
    const s = PhoneTerminalService(app);
    TerminalPaymentResult? r;
    unawaited(s.pay(1250.5, context: ctx).then((x) => r = x));
    await wait(t, () => find.byKey(const Key('phone-open')).evaluate().isNotEmpty, 'окно');
    await shot(t, 'phone_first');
    expect(opened, isEmpty);
    await t.tap(find.byKey(const Key('phone-open')));
    await wait(t, () => paid.evaluate().isNotEmpty, 'вопрос');
    expect(opened, ['ru.tinkoff.posterminal']);
    await shot(t, 'phone_question');
    await t.tap(paid);
    await wait(t, () => r != null, 'ответ');
    expect((r!.success, r!.bank), (true, 'Т-Банк'));
    expect(PhoneTerminalService.here, isTrue);
    await t.pumpAndSettle();

    r = null;
    unawaited(s.pay(300, context: ctx).then((x) => r = x));
    await wait(t, () => paid.evaluate().isNotEmpty, 'открылось само');
    expect(opened, hasLength(2));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('phone-declined')));
    await wait(t, () => r != null, 'отказ');
    expect((r!.success, r!.errorMessage), (false, 'оплата в приложении Pay to phone не прошла'));
    expect((await t.runAsync(SharedPreferences.getInstance))!.getString('zal_phone_pay'), isNull);
    await closeScreen(t);
  });

  testWidgets('приложения нет: ставим или другой телефон, деньги не тронуты', (t) async {
    await clean(t);
    installed = false;
    final ctx = await screen(t);
    TerminalPaymentResult? r;
    unawaited(const PhoneTerminalService(app).pay(300, context: ctx).then((x) => r = x));
    await wait(t, () => find.byKey(const Key('phone-open')).evaluate().isNotEmpty, 'окно');
    await t.tap(find.byKey(const Key('phone-open')));
    await wait(t, () => find.text('Установить из RuStore').evaluate().isNotEmpty, 'не найден');
    expect(paid, findsNothing, reason: 'нельзя нажать «прошла», если ничего не открывали');
    expect((await t.runAsync(SharedPreferences.getInstance))!.getString('zal_phone_pay'), isNull);
    await shot(t, 'phone_missing');
    await t.tap(find.text('Отмена'));
    await wait(t, () => r != null, 'отмена');
    expect(r!.success, isFalse);
    await closeScreen(t);
  });

  testWidgets('кассу закрыли, пока гость платил: спрашиваем, а не берём второй раз', (t) async {
    await clean(t, mode: 'here');
    Future<void> lost() async => (await SharedPreferences.getInstance())
        .setString('zal_phone_pay', jsonEncode({'kop': 30000, 'at': DateTime.now().millisecondsSinceEpoch}));
    final ctx = await screen(t, scale: 1.3);
    const s = PhoneTerminalService(app);
    TerminalPaymentResult? r;
    await t.runAsync(lost);
    unawaited(s.pay(300, context: ctx).then((x) => r = x));
    await wait(t, () => find.text('Прошла, за этот счёт').evaluate().isNotEmpty, 'вопрос');
    await shot(t, 'phone_lost');
    await t.tap(find.text('Прошла, за этот счёт'));
    await wait(t, () => r != null, 'зачли');
    expect(r!.success, isTrue);
    expect(opened, isEmpty);
    // Другая сумма: засчитать за этот счёт нельзя.
    r = null;
    await t.runAsync(lost);
    unawaited(s.pay(500, context: ctx).then((x) => r = x));
    await wait(t, () => find.text('Прошла, за другой счёт').evaluate().isNotEmpty, 'вопрос 2');
    await t.pumpAndSettle();
    expect(find.text('Прошла, за этот счёт'), findsNothing);
    await t.tap(find.text('Прошла, за другой счёт'));
    await wait(t, () => paid.evaluate().isNotEmpty, 'новая оплата');
    await t.pumpAndSettle();
    await t.tap(paid);
    await wait(t, () => r != null, 'прошла');
    expect(r!.success, isTrue);
    await closeScreen(t);
  });

  testWidgets('сумма с другой кассы приходит на телефон; не ответил — спрашиваем', (t) async {
    await clean(t, mode: 'here');
    final ctx = await screen(t);
    paymentTerminalService = const PhoneTerminalService(app);
    await t.runAsync(() async => DeviceHub.start());
    TerminalPaymentResult? r;
    unawaited(const HubTerminalService(phoneApp: 'Pay to phone').pay(777, context: ctx).then((x) => r = x));
    await wait(t, () => find.byKey(const Key('phone-accept')).evaluate().isNotEmpty, 'просьба пришла');
    await shot(t, 'phone_offer');
    expect(opened, isEmpty);
    await t.tap(find.byKey(const Key('phone-accept')));
    await wait(t, () => paid.evaluate().isNotEmpty, 'открылось приложение');
    expect(opened, ['ru.tinkoff.posterminal']);
    await t.pumpAndSettle(const Duration(milliseconds: 50), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2)).catchError((Object _) => 0);
    await t.tap(paid);
    await wait(t, () => r != null, 'ответ вернулся');
    expect((r!.success, r!.bank), (true, 'Т-Банк'));

    // Кассир на моноблоке передумал: окно на телефоне закрывается само.
    r = null;
    unawaited(const HubTerminalService(phoneApp: 'Pay to phone').pay(888, context: ctx).then((x) => r = x));
    await wait(t, () => find.byKey(const Key('phone-accept')).evaluate().isNotEmpty, 'вторая просьба');
    final stop = t.widget<TextButton>(find.byKey(const Key('phone-stop')));
    stop.onPressed!();
    await wait(t, () => r != null, 'отменили');
    expect(r!.errorMessage, 'отменено сотрудником');
    await wait(t, () => find.byKey(const Key('phone-accept')).evaluate().isEmpty, 'окно закрылось');
    expect(opened, hasLength(1));
    await t.runAsync(DeviceHub.stop);

    // Телефона нет: честно говорим и даём набрать сумму самому.
    PhoneTerminalService.debugCanOpen = false;
    DeviceHub.phoneFor = const Duration(milliseconds: 600);
    r = null;
    unawaited(const PhoneTerminalService(app).pay(55, context: ctx).then((x) => r = x));
    await wait(t, () => find.text('Телефон не ответил').evaluate().isNotEmpty, 'не ответил');
    await t.pump(const Duration(milliseconds: 400));
    await shot(t, 'phone_nobody');
    await t.tap(find.text('Набрать сумму самому'));
    await wait(t, () => paid.evaluate().isNotEmpty, 'вручную');
    await t.pumpAndSettle();
    await t.tap(paid);
    await wait(t, () => r != null, 'вручную прошла');
    expect((r!.success, opened.length), (true, 1));
    PhoneTerminalService.debugCanOpen = true;
    await closeScreen(t);
  });
}
