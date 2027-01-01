// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
// Возврат денег гостю с кассы (банк онлайн-оплаты, связанный терминал), сверка
// итогов и «Счёт по QR» на экране и на предчеке. Сервер оплат и терминал
// подставные. Снимки: SHOTS=<папка>.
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
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/demo_gate.dart' show appNavigatorKey;
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/bill_link.dart';
import 'package:hookah_pos/services/gateway_api.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/terminal/inpas.dart';
import 'package:hookah_pos/widgets/bill_qr_dialog.dart';
import 'package:hookah_pos/widgets/refund_money_flow.dart';
import 'package:hookah_pos/services/print_hub.dart';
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

  SessionModel check({double terminalSum = 0, double online = 0, String bank = ''}) => SessionModel(
        id: 'pay1', tableId: 't1', tableName: 'Стол 4', employeeId: 'e1', employeeName: 'Анна', status: 'closed', startTime: DateTime(2027), plannedEnd: DateTime(2027),
        paymentTerminal: terminalSum, guestPaidTotal: online, terminalBank: bank, refunded: true);

  Future<BuildContext> screen(WidgetTester t, {double scale = 1}) async {
    late BuildContext ctx;
    await show(t, Scaffold(body: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })), scale: scale);
    return ctx;
  }

  testWidgets('онлайн-оплату возвращает банк: отказ виден, «Ещё раз» — вернули; часть — вручную', (t) async {
    paymentTerminalService = ManualTerminalService();
    final ctx = await screen(t, scale: 1.3);
    final sent = <Map<String, dynamic>>[];
    var bank = 'failed';
    RefundMoney.ask = (b) async {
      sent.add(b);
      if (bank == 'down') throw GatewayOffline('Нет связи с сервером');
      return {'payments': [
        {'amount': 900, 'bank': 'Т-Банк', 'status': bank, 'message': 'Недостаточно средств'},
        {'amount': 100.5, 'bank': 'Робокасса', 'status': 'manual', 'message': 'Этот банк возвращает только из своего кабинета'},
      ]};
    };
    var over = false;
    unawaited(RefundMoney.run(ctx, check(terminalSum: 1000.5, online: 1000.5)).then((_) => over = true));
    await wait(t, () => find.byKey(const Key('refund-again')).evaluate().isNotEmpty, 'отказ');
    expect(find.text('Онлайн-оплата не вернулась'), findsOneWidget);
    expect(find.textContaining('Недостаточно средств'), findsOneWidget);
    await shot(t, 'refund_failed');
    bank = 'down';
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('refund-again')));
    await wait(t, () => find.textContaining('осталось вернуть деньги').evaluate().isNotEmpty, 'нет связи');
    bank = 'done';
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('refund-again')));
    await wait(t, () => find.text('Деньги возвращаются гостю').evaluate().isNotEmpty, 'вернули');
    await shot(t, 'refund_done');
    await t.pumpAndSettle();
    expect(find.byKey(const Key('refund-again')), findsNothing);
    expect(sent, List.filled(3, {'sessionId': 'pay1', 'action': 'refund'}));
    await t.tap(find.text('Понятно'));
    await wait(t, () => over, 'закончили');
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing, reason: 'всё оплачено онлайн — терминал не при чём');
    await closeScreen(t);
  });

  testWidgets('карта — через связанный терминал: код 29, сумма ровно, молчание — вопрос; сверка итогов', (t) async {
    paymentTerminalService = NetworkTerminalService(address: '127.0.0.1:${terminal.port}', tid: '00330677', bank: 'ВТБ');
    final ctx = await screen(t, scale: 1.3);
    RefundMoney.ask = (_) async => throw StateError('онлайн-оплаты не было');
    asked.clear();
    answer = (q) => {0: q[0]!, 19: 'ОДОБРЕНО', 25: q[25]!, 27: '00330677', 39: '1', 15: '00', 10: '220000******1234'};
    var over = false;
    unawaited(RefundMoney.run(ctx, check(terminalSum: 1250.5)).then((_) => over = true));
    await wait(t, () => find.byKey(const Key('refund-terminal')).evaluate().isNotEmpty, 'предложение');
    await shot(t, 'refund_card');
    await t.tap(find.byKey(const Key('refund-terminal')));
    await wait(t, () => find.text('Деньги вернулись на карту').evaluate().isNotEmpty, 'вернули');
    expect([asked.single[25], asked.single[0]], ['29', '125050']);
    await t.pumpAndSettle();
    await t.tap(find.text('Понятно'));
    await wait(t, () => over, 'закончили');

    // Терминал ответил про другую сумму: решает человек, сами не повторяем.
    over = false;
    answer = (q) => {0: '1', 25: q[25]!, 27: '00330677', 39: '1'};
    unawaited(RefundMoney.run(ctx, check(terminalSum: 10)).then((_) => over = true));
    await wait(t, () => find.byKey(const Key('refund-terminal')).evaluate().isNotEmpty, 'предложение 2');
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('refund-terminal')));
    await wait(t, () => find.text('Возврат прошёл').evaluate().isNotEmpty, 'вопрос');
    await t.pumpAndSettle();
    await t.tap(find.text('Не прошёл'));
    await wait(t, () => find.text('Терминал не вернул деньги').evaluate().isNotEmpty, 'не вернул');
    expect(asked, hasLength(2));
    await t.pumpAndSettle();
    await t.tap(find.text('Понятно'));
    await wait(t, () => over, 'закончили 2');

    answer = (q) => q[25] == '59' ? {19: 'ИТОГИ СОВПАЛИ', 25: '59', 27: '00330677', 39: '1'} : {};
    await show(t, const Scaffold(body: Center(child: TerminalSettleButton())), scale: 1.3);
    await t.tap(find.byKey(const Key('terminal-settle')));
    await wait(t, () => find.textContaining('Итоги сверены').evaluate().isNotEmpty, 'сверка');
    answer = (q) => {19: 'НЕТ СВЯЗИ С БАНКОМ', 25: '59', 27: '00330677', 39: '16', 15: '91'};
    await t.tap(find.byKey(const Key('terminal-settle')));
    await wait(t, () => find.textContaining('НЕТ СВЯЗИ С БАНКОМ').evaluate().isNotEmpty, 'сверка не прошла');
    await closeScreen(t);
  });

  testWidgets('счёт по QR: код, внесённое видно сразу, без банка — понятная причина', (t) async {
    final ctx = await screen(t, scale: 1.3);
    AppScope.enterTenant('tenantA', demo: true);
    addTearDown(() => AppScope.enterTenant('tenantA'));
    await t.runAsync(() => AppScope.col('sessions').doc('qr1').set({
          'tableId': 't1', 'tableName': 'Стол 4', 'employeeId': 'e1', 'status': 'active', 'startTime': Timestamp.now(),
          'orderItems': [{'menuItemId': 'm1', 'name': 'Паста', 'price': 700, 'qty': 1}],
        }));
    final s = (await t.runAsync(() async => SessionModel.fromDoc(await AppScope.col('sessions').doc('qr1').get())))!;
    final body = <Map<String, dynamic>>[];
    var ready = true;
    BillLink.ask = (b, _) async {
      body.add(b);
      return ready ? {'ready': true, 'url': 'https://pii.zalpos.ru/saas/pay/#${'A' * 24}'} : {'ready': false, 'reason': 'Онлайн-оплата не подключена'};
    };
    unawaited(showBillQr(ctx, s));
    await wait(t, () => find.byKey(const Key('bill-qr')).evaluate().isNotEmpty, 'QR');
    expect(body.single, {'sessionId': 'qr1'});
    expect(find.byKey(const Key('bill-paid')), findsNothing);
    await shot(t, 'bill_qr');
    await t.runAsync(() => AppScope.col('sessions').doc('qr1').update({'guestPaidTotal': 300}));
    await wait(t, () => find.textContaining('Уже внесли').evaluate().isNotEmpty, 'внесли часть');
    await t.runAsync(() => AppScope.col('sessions').doc('qr1').update({'guestPaidTotal': 700}));
    await wait(t, () => find.textContaining('Оплачено полностью').evaluate().isNotEmpty, 'оплачено');
    await t.tap(find.text('Готово'));
    await t.pumpAndSettle();
    ready = false;
    unawaited(showBillQr(ctx, s));
    await wait(t, () => find.textContaining('Примите оплату на кассе').evaluate().isNotEmpty, 'причина');
    expect(find.byKey(const Key('bill-qr')), findsNothing);
    await t.runAsync(() => AppScope.col('sessions').doc('qr1').delete());
    await closeScreen(t);
  });
}
