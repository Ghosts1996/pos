// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
// «Терминал оплаты»: видно, связан ли он с кассой, и его можно связать прямо
// здесь. Терминал подставной, по протоколу INPAS. Снимки: SHOTS=<папка>.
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
import 'package:hookah_pos/services/hardware_check.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/print_hub.dart';
import 'package:hookah_pos/services/terminal/inpas.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/widgets/terminal_link_card.dart';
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
  late ServerSocket terminal;
  final asked = <Map<int, String>>[];
  Map<int, String> Function(Map<int, String> q) answer = (q) => {};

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
    terminal = await ServerSocket.bind('127.0.0.1', 0);
    terminal.listen((s) {
      final buf = <int>[];
      s.listen((d) {
        buf.addAll(d);
        while (buf.isNotEmpty && buf.first != 0x02) {
          buf.removeAt(0);
        }
        if (buf.length < 3 || buf.length < (buf[1] | buf[2] << 8) + 5) return;
        final q = inpasFields(buf.sublist(3, 3 + (buf[1] | buf[2] << 8)));
        buf.clear();
        asked.add(q);
        s.add([0x06]);
        final a = answer(q);
        if (a.isNotEmpty) s.add(inpasFrame(a));
      }, onError: (Object _) {});
    });
  });
  tearDownAll(() async {
    paymentTerminalService = ManualTerminalService();
    engine.dispose();
    await terminal.close();
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 160 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 40));
    }
    if (!ok()) fail('не дождались: $what; на экране: ${[for (final e in find.byType(Text).evaluate()) (e.widget as Text).data].take(14)}; спросили: $asked');
  }

  Future<void> shot(WidgetTester t, String name) async {
    await t.pump(const Duration(milliseconds: 400));
    if (_shots.isNotEmpty) await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
  }

  Future<void> show(WidgetTester t, Widget home, {double scale = 1}) async {
    await t.binding.setSurfaceSize(const Size(390, 1500));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
      theme: AppTheme.current,
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
      home: home,
    ));
  }

  Future<Map<String, dynamic>> saved(WidgetTester t) async =>
      (await t.runAsync(() => AppScope.col('settings').doc('integrations').get(const GetOptions(source: Source.server))))!.data()!;

  testWidgets('не связан → связали по адресу → сохранили; потом видно, что не отвечает', (t) async {
    await t.runAsync(() => AppScope.col('settings').doc('integrations').set({'terminalProvider': 'manual', 'terminalBanks': ['vtb', 'sber']}));
    answer = (q) => {19: 'УСПЕШНО', 25: '26', 27: '00330677', 39: '1'};
    await show(t, const IntegrationsSettingsScreen(focus: 'terminal'), scale: 1.3);
    await wait(t, () => find.byType(TerminalLinkCard).evaluate().isNotEmpty, 'карточка связи');
    expect(find.text('Терминал с кассой не связан'), findsOneWidget);
    await shot(t, 'terminal_manual');
    await t.tap(find.byKey(const Key('terminal-link-action')));
    await t.pump();
    expect(find.text('Терминал ещё не подключён'), findsOneWidget);
    expect(find.text('Найти терминал'), findsOneWidget);
    await t.ensureVisible(find.byKey(const Key('terminal-address')));
    await t.enterText(find.byKey(const Key('terminal-address')), '127.0.0.1:${terminal.port}');
    await t.pump();
    await t.ensureVisible(find.byKey(const Key('terminal-link-action')));
    await t.pump();
    expect(find.text('Проверить связь'), findsOneWidget);
    await t.tap(find.byKey(const Key('terminal-link-action')));
    await wait(t, () => find.textContaining('Терминал связан с кассой, № 00330677').evaluate().isNotEmpty, 'связался');
    expect(find.textContaining('Банк на связи'), findsOneWidget);
    expect(asked.first[53], '1', reason: 'сначала проверка без банка');
    expect(asked.any((q) => q[25] == '1'), isFalse, reason: 'проверка денег не берёт');
    await shot(t, 'terminal_linked');
    await t.tap(find.widgetWithText(FilledButton, 'Сохранить').last);
    await wait(t, () => find.text('Сохранено').evaluate().isNotEmpty, 'сохранили');
    final d = await saved(t);
    expect([d['terminalProvider'], d['terminalNetAddress'], d['terminalNetKind'], d['terminalNetTid'], d['terminalBanks']],
        ['network', '127.0.0.1:${terminal.port}', 'terminal', '00330677', ['vtb']]);
    expect(paymentTerminalService, isA<NetworkTerminalService>());
    expect((await t.runAsync(HardwareCheck.terminal))!.ok, isTrue);

    // Терминал выключили: настройки говорят об этом сразу, без нажатий.
    await t.runAsync(() => AppScope.col('settings').doc('integrations').update({'terminalNetAddress': '127.0.0.1:1'}));
    await t.pumpWidget(const SizedBox());
    await show(t, const IntegrationsSettingsScreen(focus: 'terminal'));
    await wait(t, () => find.text('Терминал не отвечает').evaluate().isNotEmpty, 'не отвечает');
    await shot(t, 'terminal_off');
    expect(t.takeException(), isNull);
    engine.debugStop();
    await closeScreen(t);
    engine.debugResume();
  });

  testWidgets('оплата: окно ожидания, отказ — словами банка, молчание — вопрос кассиру', (t) async {
    final service = paymentTerminalService = NetworkTerminalService(address: '127.0.0.1:${terminal.port}', tid: '00330677', bank: 'ВТБ');
    late BuildContext ctx;
    await show(t, Scaffold(body: Builder(builder: (c) {
      ctx = c;
      return const Center(child: TerminalLinkLine());
    })));
    await wait(t, () => find.text('Терминал на связи').evaluate().isNotEmpty, 'на связи');

    InpasLink.cancelWait = const Duration(milliseconds: 500);
    TerminalPaymentResult? r;
    answer = (q) => {};
    unawaited(service.pay(1250.5, context: ctx).then((x) => r = x));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('На терминале'), findsOneWidget);
    await wait(t, () => asked.last[25] == '1', 'сумма ушла');
    expect(asked.last[0], '125050');
    await shot(t, 'terminal_wait');
    // Отменили, терминал молчит: касса не решает сама, а спрашивает.
    await t.tap(find.byKey(const Key('terminal-cancel')));
    await t.pump();
    expect(find.textContaining('Отменяю'), findsOneWidget);
    await wait(t, () => find.text('Оплата прошла').evaluate().isNotEmpty, 'вопрос кассиру');
    await t.pumpAndSettle();
    expect(find.textContaining('На терминале'), findsNothing, reason: 'окно ожидания закрылось');
    await t.tap(find.text('Не прошла'));
    await wait(t, () => r != null, 'ответ');
    expect(r!.success, isFalse);
    await closeScreen(t);
  });
}
