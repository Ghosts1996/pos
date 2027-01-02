// ignore_for_file: invalid_use_of_visible_for_testing_member
// Кассовый чек до оплаты (54-ФЗ, ст. 1.2, п. 5.11): порядок «касса, терминал,
// счёт закрыт», смена способа оплаты, «гость не решил», отказ и молчание
// кассы, вторая касса. Деньги и чеки — ровно один раз.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/bill_before_pay_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/bill_receipt.dart';
import 'package:hookah_pos/services/fiscal_failed.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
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
final _old = paymentTerminalService;

/// Что и в каком порядке случилось: касса и терминал вместе.
final _log = <String>[];

class _Kassa extends NoKassaService {
  final printed = <String, FiscalReceipt>{};
  String refuse = '';

  /// Чек пробит, а ответ потерялся.
  bool deaf = false;
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    if (refuse.isNotEmpty) return FiscalReceiptResult.failure(refuse);
    if (!printed.containsKey(receipt.receiptId)) {
      printed[receipt.receiptId] = receipt;
      final tail = RegExp(r'(-b\d+)?(-refund|-pay)?$').stringMatch(receipt.receiptId);
      _log.add('чек $tail');
    }
    return deaf ? const FiscalReceiptResult.unreachable('тишина') : const FiscalReceiptResult.success();
  }

  /// Деньги по чекам: возвраты с минусом; «credit» — сколько ещё должен гость.
  Map<String, double> get money {
    final m = <String, double>{};
    for (final r in printed.values) {
      for (final p in r.payments) {
        m[p.type] = (m[p.type] ?? 0) + (r.refund ? -p.amount : p.amount);
      }
      if (r.creditPayment) m['credit'] = (m['credit'] ?? 0) - r.total;
    }
    return m..removeWhere((_, v) => v.abs() < 0.005);
  }
}

class _Terminal extends PaymentTerminalService {
  bool fail = false;
  @override
  bool get isAvailable => true;
  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    _log.add('терминал ${amount.round()}');
    if (fail) return const TerminalPaymentResult.failure('карта отклонена');
    return const TerminalPaymentResult.success(operationId: 'op', bank: 'Сбер');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late FirestoreService fs;
  final emp = Employee(id: 'bp-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);
  final tea = MenuItem(id: 'bp-tea', categoryId: 'bp-bar', name: 'Чай', price: 230);
  final soup = MenuItem(id: 'bp-soup', categoryId: 'bp-bar', name: 'Суп', price: 400);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('bpay'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    fs = FirestoreService();
    await AppScope.col('menuCategories').doc('bp-bar').set({'name': 'Бар', 'kind': 'bar', 'order': 1});
    for (final m in [tea, soup]) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
  });
  tearDownAll(() => engine.dispose());
  tearDown(() {
    kassaService = NoKassaService();
    paymentTerminalService = _old;
    applyBillFirst(const {});
  });

  var n = 0;
  Future<SessionModel> read(String id, bool Function(SessionModel s) ok) => fs
      .sessionStream(id)
      .where((s) => s != null && ok(s))
      .map((s) => s!)
      .first
      .timeout(const Duration(seconds: 15));

  Future<SessionModel> bill(WidgetTester t) async => (await t.runAsync(() async {
        final table = TableModel(id: 'bp-t${++n}', name: 'Стол $n', x: 0.4, y: 0.4);
        await fs.addTable(table);
        final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
        await fs.addOrderItem(id, tea);
        await fs.addOrderItem(id, soup);
        return read(id, (s) => s.orderItems.length >= 2);
      }))!;

  Future<void> settle(WidgetTester t, [int k = 12]) async {
    for (var i = 0; i < k; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> open(WidgetTester t, SessionModel s) async {
    _log.clear();
    FiscalFailed.debugReset();
    await t.binding.setSurfaceSize(const Size(420, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        key: UniqueKey(),
        theme: AppTheme.current,
        home: PaymentScreen(session: s, employeeId: emp.id, employeeName: emp.name)));
    await settle(t, 15);
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await settle(t);
  }

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 150 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
      // Смена в тесте не открыта — вопрос о ней тут не важен.
      if (find.text('Без смены').evaluate().isNotEmpty) await t.tap(find.text('Без смены'));
    }
    final seen = [for (final w in t.widgetList<Text>(find.byType(Text))) w.data].whereType<String>().join(' | ');
    expect(ok(), isTrue, reason: '$what; журнал $_log; на экране: $seen');
  }

  Future<Map<String, dynamic>> doc(WidgetTester t, SessionModel s) async =>
      (await t.runAsync(() async => (await AppScope.col('sessions').doc(s.id).get()).data()!))!;

  Future<void> closed(WidgetTester t, SessionModel s) async {
    Map<String, dynamic> d = {};
    for (var i = 0; i < 150 && d['status'] != 'closed'; i++) {
      await settle(t, 4);
      if (find.text('Без смены').evaluate().isNotEmpty) await t.tap(find.text('Без смены'));
      d = await doc(t, s);
    }
    final seen = [for (final w in t.widgetList<Text>(find.byType(Text))) w.data].whereType<String>().join(' | ');
    expect(d['status'], 'closed', reason: 'журнал $_log; на экране: $seen');
    await settle(t, 30);
  }

  final payB = find.byKey(const ValueKey('pay-button')), give = find.byKey(const ValueKey('pay-bill'));
  final credit = find.byKey(const ValueKey('pay-bill-credit')), note = find.byKey(const ValueKey('pay-bill-note'));
  final drop = find.byKey(const ValueKey('pay-bill-drop'));

  testWidgets('терминал: сначала чек, потом деньги; отказ карты — чек остаётся, второго нет', (t) async {
    final k = _Kassa(), term = _Terminal()..fail = true;
    kassaService = k;
    paymentTerminalService = term;
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Терминал'));
    await tap(t, payB);
    await wait(t, () => find.text('Терминал не провёл оплату').evaluate().isNotEmpty, 'отказ');
    expect(_log, ['чек -b1', 'терминал 630']);
    term.fail = false;
    await tap(t, find.text('Повторить'));
    await closed(t, s);
    expect(_log, ['чек -b1', 'терминал 630', 'терминал 630'], reason: 'чек один');
    final d = await doc(t, s);
    expect([d['paymentTerminal'], d['fiscalReceiptPrinted']], [630, true]);
    expect(k.money, {'card': 630});
    final saved = (await t.runAsync(() => fs.fiscalReceiptsOf(s.id)))!;
    expect(saved.single['items'], hasLength(2), reason: 'состав — для возврата');
    await closeScreen(t);
  });

  testWidgets('чек отнесли «картой», гость платит наличными: возврат и новый чек', (t) async {
    final k = _Kassa();
    kassaService = k;
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, give);
    await wait(t, () => note.evaluate().isNotEmpty, 'чек пробит');
    expect((await doc(t, s))['status'], isNot('closed'), reason: 'деньги ещё не взяли');
    await closeScreen(t);
    // Открыли счёт снова — чек помним.
    await open(t, (await t.runAsync(() => read(s.id, (x) => x.billReceipt != null && x.billReceipt!['unsure'] != true)))!);
    expect(note, findsOneWidget);
    await tap(t, find.text('Наличные'));
    await tap(t, payB);
    await closed(t, s);
    expect(k.money, {'cash': 630});
    expect(k.printed.values.where((r) => r.refund), hasLength(1));
    await closeScreen(t);
  });

  testWidgets('гость не решил, чем платит: «в кредит», потом «оплата кредита»', (t) async {
    final k = _Kassa();
    kassaService = k;
    final s = await bill(t);
    await open(t, s);
    await tap(t, credit);
    await wait(t, () => note.evaluate().isNotEmpty, 'чек пробит');
    expect(k.printed.values.single.creditOnly, isTrue);
    await tap(t, find.text('Картой'));
    await tap(t, payB);
    await closed(t, s);
    expect(k.printed, hasLength(2));
    expect(k.printed.values.last.creditPayment, isTrue);
    expect(k.money, {'card': 630}, reason: 'долга не осталось');
    await closeScreen(t);
  });

  testWidgets('отменить чек: возврат, счёт открыт; следующий чек — своим номером', (t) async {
    final k = _Kassa();
    kassaService = k;
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, give);
    await wait(t, () => note.evaluate().isNotEmpty, 'чек пробит');
    await tap(t, drop);
    await tap(t, find.text('Отменить чек'));
    await wait(t, () => k.printed.length == 2, 'возврат');
    expect(k.money, isEmpty);
    final d = await doc(t, s);
    expect([d['status'] == 'closed', d.containsKey('billReceipt')], [false, false]);
    await wait(t, () => give.evaluate().isNotEmpty, 'кнопка вернулась');
    await tap(t, give);
    await wait(t, () => k.printed.length == 3, 'новый чек');
    expect(k.printed.keys.last, endsWith('-b2'));
    await closeScreen(t);
  });

  testWidgets('касса отказала: причина видна, деньги не тронуты; «Принять оплату» — чек после', (t) async {
    final k = _Kassa()..refuse = 'смена истекла';
    kassaService = k;
    paymentTerminalService = _Terminal();
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Терминал'));
    await tap(t, payB);
    await wait(t, () => find.textContaining('смена истекла').evaluate().isNotEmpty, 'причина');
    expect(_log, isEmpty, reason: 'терминал не трогали');
    await tap(t, find.text('Назад'));
    expect((await doc(t, s)).containsKey('billReceipt'), isFalse);
    await tap(t, payB);
    await wait(t, () => find.text('Принять оплату').evaluate().isNotEmpty, 'снова отказ');
    k.refuse = '';
    await tap(t, find.text('Принять оплату'));
    await closed(t, s);
    expect(_log, ['терминал 630', 'чек ']);
    expect(k.money, {'card': 630});
    await closeScreen(t);
  });

  testWidgets('ответ кассы потерялся: чек пробит один раз, что бы ни делали дальше', (t) async {
    final k = _Kassa()..deaf = true;
    kassaService = k;
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, give);
    await wait(t, () => note.evaluate().isNotEmpty, 'чек в кассе');
    expect(find.textContaining('ответа пока нет'), findsOneWidget);
    await closeScreen(t); // телефон погас
    k.deaf = false;
    await open(t, (await t.runAsync(() => read(s.id, (x) => x.billReceipt != null)))!);
    await tap(t, find.text('Картой'));
    await tap(t, payB);
    await closed(t, s);
    expect(k.printed, hasLength(1));
    expect(k.money, {'card': 630});
    await closeScreen(t);
    await t.runAsync(FiscalQueue.flush);
    expect(k.printed, hasLength(1));
  });

  testWidgets('касса молчит до конца, а гость передумал: чеки уйдут потом и сойдутся', (t) async {
    final k = _Kassa()..deaf = true;
    kassaService = k;
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    await tap(t, give);
    await wait(t, () => note.evaluate().isNotEmpty, 'чек в кассе');
    await tap(t, find.text('Наличные'));
    await tap(t, payB);
    await closed(t, s);
    await closeScreen(t);
    k.deaf = false;
    for (var i = 0; i < 4; i++) {
      await t.runAsync(FiscalQueue.flush);
    }
    expect(k.money, {'cash': 630});
    expect(k.printed, hasLength(3), reason: 'продажа, возврат, продажа — каждый один раз');
  });

  testWidgets('две кассы разом дают чек: он один', (t) async {
    final k = _Kassa();
    kassaService = k;
    final s = await bill(t);
    await t.pumpWidget(const SizedBox());
    List<FiscalReceipt> parts(String type) => [
          FiscalReceipt(
            receiptId: s.id,
            items: [for (final i in s.orderItems) FiscalReceiptItem(name: i.name, price: i.price, quantity: 1)],
            payments: [FiscalPayment(type, 630)],
          )
        ];
    final both = (await t.runAsync(() => Future.wait([
          BillReceipt.issue(s, parts('card'), number: 1),
          BillReceipt.issue(s, parts('cash'), number: 1),
        ])))!;
    expect(k.printed, hasLength(1));
    expect(both.where((r) => r.$2 == null), hasLength(1), reason: 'второй говорят: чек уже есть');
    expect(both.first.$1!.parts.single.receiptId, both.last.$1!.parts.single.receiptId);
    await t.pump(const Duration(seconds: 30));
  });

  List<FiscalReceipt> partsOf(SessionModel s, String type, [double more = 0]) => [
        FiscalReceipt(receiptId: s.id, items: [
          for (final i in s.orderItems) FiscalReceiptItem(name: i.name, price: i.price, quantity: 1),
          if (more > 0) FiscalReceiptItem(name: 'Ещё бокал', price: more, quantity: 1),
        ], payments: [
          FiscalPayment(type, 630 + more)
        ])
      ];

  testWidgets('в счёт дописали блюдо, это увидели две кассы: возврат один и новый чек один', (t) async {
    final k = _Kassa();
    kassaService = k;
    final s = await bill(t);
    await t.pumpWidget(const SizedBox());
    final old = (await t.runAsync(() => BillReceipt.issue(s, partsOf(s, 'card'), number: 1)))!.$1!;
    final took = (await t.runAsync(() => Future.wait([
          BillReceipt.cancel(s, old, open: true),
          BillReceipt.cancel(s, old, open: true),
        ])))!;
    expect(took.where((x) => x), hasLength(1), reason: 'возвращает чек та касса, что первой убрала его из счёта');
    final fresh = (await t.runAsync(() => BillReceipt.issue(s, partsOf(s, 'card', 100), number: 1)))!.$1!;
    // Отставшая касса всё ещё держит в руках прежний чек.
    expect(await t.runAsync(() => BillReceipt.cancel(s, old, open: true)), isFalse);
    final now = (await t.runAsync(() => read(s.id, (x) => x.billReceipt != null)))!;
    expect(BillReceipt.of(now.billReceipt)!.parts.single.receiptId, fresh.parts.single.receiptId, reason: 'новый чек из счёта не пропал');
    expect(k.printed.values.where((r) => r.refund), hasLength(1));
    expect(k.money, {'card': 730});
    await t.pump(const Duration(seconds: 30));
  });

  testWidgets('счёт уже закрыла другая касса: второго чека нет и деньги не берём', (t) async {
    final k = _Kassa();
    kassaService = k;
    final term = _Terminal();
    paymentTerminalService = term;
    final s = await bill(t);
    await t.pumpWidget(const SizedBox());
    _log.clear();
    await t.runAsync(() => fs.closeSessionWithPayment(s.id, s.tableId, cash: 630, card: 0, comp: 0, orderItems: s.orderItems));
    await t.runAsync(() => expectLater(BillReceipt.issue(s, partsOf(s, 'card'), number: 1), throwsA(isA<CheckClosed>())));
    await open(t, s);
    await tap(t, find.text('Картой').last);
    await tap(t, payB);
    await wait(t, () => find.text('Чек уже закрыт').evaluate().isNotEmpty, 'предупреждение');
    expect(k.printed, isEmpty);
    expect(_log.where((x) => x.startsWith('терминал')), isEmpty);
    await tap(t, find.text('Понятно'));
    await closeScreen(t);
  });

  testWidgets('выключено в настройках: чек после оплаты, как раньше', (t) async {
    final k = _Kassa();
    kassaService = k;
    applyBillFirst(const {'kassaBillFirst': false});
    final s = await bill(t);
    await open(t, s);
    await tap(t, find.text('Картой'));
    expect(give, findsNothing);
    await tap(t, payB);
    await closed(t, s);
    expect(k.printed.keys.single, s.id);
    await closeScreen(t);
  });
}
