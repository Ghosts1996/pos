// ignore_for_file: invalid_use_of_visible_for_testing_member
// Чек гостю на почту (SaaS): гость сел за стол и вписал почту — на оплате она
// уже в поле; после закрытия касса кладёт заявку без адреса и сохраняет
// реквизиты пробитого чека; ящик, который назвали кассиру, — в справочник.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/guest_receipt_flow_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/client/widgets/guest_email_tile.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/models/venue_models.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/screens/employee/receipts_history_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/guest_receipt.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/people_directory.dart';
import 'package:hookah_pos/services/venue_service.dart';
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

class _Kassa extends NoKassaService {
  final sent = <FiscalReceipt>[];
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) async {
    sent.add(receipt);
    return const FiscalReceiptResult.success(
        fnNumber: '7380440800000001', fiscalDocumentNumber: '125', fiscalSign: '1234567890', fiscalTime: '20261226T2107');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late final fs = FirestoreService();
  final kassa = _Kassa();
  final oldKassa = kassaService;
  final oldPeople = People.instance;
  final emp = Employee(id: 'gr-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);
  final puts = <Map<String, dynamic>>[];

  late SessionModel one, two, three;

  Future<SessionModel> check(String n, {String guest = ''}) async {
    final table = TableModel(id: 'gr-t$n', name: 'Стол $n', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
    await fs.addOrderItem(id, MenuItem(id: 'gr-1', categoryId: 'gr-c', name: 'Борщ', price: 390));
    if (guest.isNotEmpty) await AppScope.loyaltyCol('clients').doc(guest).set({'activeSessionId': id, 'phoneOnFile': true});
    return fs.sessionStream(id).where((s) => s != null && s.orderItems.isNotEmpty).map((s) => s!).first.timeout(const Duration(seconds: 15));
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('grec'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    kassaService = kassa;
    // Справочник в РФ: почта гостя известна только ему.
    People.instance = People(
      store: MemoryPeopleStore(),
      syncEvery: const Duration(hours: 1),
      transport: (b) async {
        if (b['kind'] == 'pii_put') puts.add(b);
        return {
          'staff': [], 'contacts': [], 'more': false,
          'guests': [if (b['kind'] != 'pii_put') {'id': 'gr-guest', 'name': 'Анна', 'phone': '79000000001', 'email': 'anna@mail.ru', 'u': '1'},
            if (b['kind'] != 'pii_put') {'id': 'gr-guest3', 'name': 'Олег', 'phone': '79000000003', 'email': 'oleg@mail.ru', 'u': '2'}],
        };
      },
    );
    await People.instance.start(staff: true);
    People.instance.setMode('rf');
    await People.instance.syncNow();
    expect(Pd.guestEmail('gr-guest'), 'anna@mail.ru');
    // Владелец подключил в кабинете почту заведения — отметку ставит сервер.
    VenueService.instance.notifier.value = const VenueProfile(receiptMailReady: true);
    one = await check('1', guest: 'gr-guest');
    two = await check('2');
    three = await check('3', guest: 'gr-guest3');
  });
  tearDownAll(() {
    kassaService = oldKassa;
    People.instance.stop();
    People.instance = oldPeople;
    engine.dispose();
  });

  Future<void> wait(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 100 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 60));
    }
    expect(ok(), isTrue, reason: what);
  }

  Future<void> show(WidgetTester t, Widget w) async {
    await t.binding.setSurfaceSize(const Size(420, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(theme: AppTheme.current, home: w));
  }

  Future<Map<String, dynamic>?> read(WidgetTester t, String path) => t.runAsync<Map<String, dynamic>?>(() async {
        final [col, id] = path.split('/');
        return (await AppScope.col(col).doc(id).get()).data();
      });

  Future<void> rest(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// «Оплатить»; смена заведения не открыта — касса спросит, продолжаем без неё.
  Future<void> pay(WidgetTester t) async {
    await rest(t);
    await t.tap(find.byKey(const ValueKey('pay-button')));
    for (var i = 0; i < 30; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 60));
      if (find.text('Без смены').evaluate().isEmpty) continue;
      await t.pump(const Duration(milliseconds: 400));
      return t.tap(find.text('Без смены'));
    }
  }

  String email(WidgetTester t) => t.widget<TextField>(find.byKey(const Key('pay-email'), skipOffstage: false)).controller!.text;

  testWidgets('почта гостя стола — сама в поле; закрыли — заявка без адреса и реквизиты чека; своя почта, стёртая, из истории', (t) async {
    final s = one;
    await show(t, PaymentScreen(session: s, employeeId: emp.id, employeeName: emp.name));
    await wait(t, () => find.byKey(const Key('pay-email'), skipOffstage: false).evaluate().isNotEmpty && email(t).isNotEmpty, 'почта не подставилась');
    expect(email(t), 'anna@mail.ru');
    expect(find.textContaining('телефон или почта'), findsNothing);
    await pay(t);
    await wait(t, () => kassa.sent.isNotEmpty, 'чек не ушёл в кассу');
    expect(kassa.sent.single.buyerContact, 'anna@mail.ru');
    Map<String, dynamic>? job, doc;
    for (var i = 0; i < 60 && (job == null || doc?['fiscalResult'] == null); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await t.pump(const Duration(milliseconds: 50));
      job = await read(t, 'receiptMails/${s.id}');
      doc = await read(t, 'sessions/${s.id}');
    }
    expect(job?['status'], 'new');
    expect(job.toString().contains('@'), isFalse);
    final f = (doc!['fiscalResult'] as Map)['main'] as Map;
    expect([f['fn'], f['fd'], f['fp'], f['t']], ['7380440800000001', '125', '1234567890', '20261226T2107']);
    expect(doc.toString().contains('anna@'), isFalse, reason: 'почты в счёте нет');
    // Ту же почту второй раз в справочник не пишем.
    expect(puts.where((p) => '$p'.contains('anna@mail.ru')), isEmpty);

    // Гость без приложения: почту вписал кассир. (Один тест на все оплаты:
    // очередь чеков одна на программу и чужие часы теста не переживает.)
    kassa.sent.clear();
    await t.pumpWidget(const SizedBox.shrink());
    await show(t, PaymentScreen(session: two, employeeId: emp.id, employeeName: emp.name));
    await wait(t, () => find.byKey(const Key('pay-email'), skipOffstage: false).evaluate().isNotEmpty, 'нет поля');
    expect(email(t), '');
    await t.ensureVisible(find.byKey(const Key('pay-email')));
    await t.enterText(find.byKey(const Key('pay-email')), 'work@firma.ru');
    await pay(t);
    await wait(t, () => kassa.sent.isNotEmpty, 'чек не ушёл в кассу');
    await wait(t, () => puts.any((p) => '$p'.contains('work@firma.ru')), 'почта не дошла до справочника: $puts');
    expect(kassa.sent.single.buyerContact, 'work@firma.ru');
    await rest(t);
    await t.pumpWidget(const SizedBox.shrink());

    // Стёр почту гостя — письма не будет.

    final n = three;
    await show(t, PaymentScreen(session: n, employeeId: emp.id, employeeName: emp.name));
    await wait(t, () => find.byKey(const Key('pay-email'), skipOffstage: false).evaluate().isNotEmpty && email(t).isNotEmpty, 'почта не подставилась');
    await t.ensureVisible(find.byKey(const Key('pay-email')));
    await t.enterText(find.byKey(const Key('pay-email')), '');
    await t.pump(const Duration(seconds: 1));
    expect(email(t), '', reason: 'стёрли — сама не возвращается');
    await pay(t);
    await wait(t, () => kassa.sent.length == 2, 'чек не ушёл');
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
    expect(await read(t, 'receiptMails/${n.id}'), isNull);
    await rest(t);
    await t.pumpWidget(const SizedBox.shrink());

    // История чеков: отправить ещё раз на другую почту.
    final before = puts.length;
    await show(t, Scaffold(body: ReceiptsHistoryScreen(employee: emp)));
    await wait(t, () => find.textContaining('Стол 3').evaluate().isNotEmpty, 'нет чека в истории: ${[for (final e in find.byType(Text).evaluate()) (e.widget as Text).data ?? ""].join("|")}');
    await t.tap(find.textContaining('Стол 3').first);
    await wait(t, () => find.byKey(const Key('check-mail'), skipOffstage: false).evaluate().isNotEmpty, 'нет кнопки');
    await t.ensureVisible(find.byKey(const Key('check-mail')));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(const Key('check-mail')));
    await t.pump(const Duration(milliseconds: 400));
    await t.enterText(find.byKey(const Key('check-mail-field')), 'не почта');
    await t.tap(find.text('Отправить'));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Проверьте адрес почты'), findsOneWidget);
    await t.enterText(find.byKey(const Key('check-mail-field')), 'boss@firma.ru');
    await t.tap(find.text('Отправить'));
    await wait(t, () => puts.length > before, 'адрес не записан');
    expect('${puts.last}', contains('boss@firma.ru'));
    await closeScreen(t);
  });

  testWidgets('приложение гостя: «Чек на почту» под счётом — показать и поменять', (t) async {
    await show(t, Scaffold(body: GuestEmailTile(profile: ClientProfile(uid: 'gr-guest', createdAt: DateTime(2026), consentEdition: '2026-12-26'))));
    await wait(t, () => find.text('anna@mail.ru').evaluate().isNotEmpty, 'адреса нет');
    await t.tap(find.byKey(const Key('guest-email')));
    await rest(t);
    await t.enterText(find.byKey(const Key('guest-email-field')), 'anna');
    await t.tap(find.text('Сохранить'));
    await rest(t);
    expect(find.text('Проверьте адрес почты'), findsOneWidget);
    await t.enterText(find.byKey(const Key('guest-email-field')), 'Anna.New@Mail.ru');
    await t.tap(find.text('Сохранить'));
    await wait(t, () => '${puts.last}'.contains('anna.new@mail.ru'), 'не сохранилось');
    await wait(t, () => find.text('anna.new@mail.ru').evaluate().isNotEmpty, 'на экране старый адрес');
    await closeScreen(t);
  });

  testWidgets('почта заведения не подключена: гостю адрес не предлагаем, из истории — подсказка, где подключить', (t) async {
    VenueService.instance.notifier.value = const VenueProfile();
    await show(t, Scaffold(body: GuestEmailTile(profile: ClientProfile(uid: 'gr-guest', createdAt: DateTime(2026), consentEdition: '2026-12-26'))));
    await rest(t);
    expect(find.byKey(const Key('guest-email')), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
    await show(t, Scaffold(body: ReceiptsHistoryScreen(employee: emp)));
    await wait(t, () => find.textContaining('Стол 3').evaluate().isNotEmpty, 'нет чека в истории');
    await t.tap(find.textContaining('Стол 3').first);
    await wait(t, () => find.byKey(const Key('check-mail'), skipOffstage: false).evaluate().isNotEmpty, 'нет кнопки');
    await t.ensureVisible(find.byKey(const Key('check-mail')));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.byKey(const Key('check-mail')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('«Почта для чеков»'), findsOneWidget);
    expect(find.byKey(const Key('check-mail-field')), findsNothing);
    await closeScreen(t);
    VenueService.instance.notifier.value = const VenueProfile(receiptMailReady: true);
  });

  test('отметку о почте касса только читает', () {
    final p = VenueProfile.fromMap({'receiptMailReady': true});
    expect([p.mailReceipts, p.copyWith(name: 'А').mailReceipts, p.toMap().containsKey('receiptMailReady')], [true, true, false]);
    expect(VenueProfile.fromMap({'receiptMailReady': true, 'receiptByEmail': false}).mailReceipts, isFalse);
    expect(VenueProfile.fromMap({'receiptByEmail': true}).mailReceipts, isFalse);
  });

  test('адрес почты и время чека', () {
    for (final v in ['anna@mail.ru', ' a.b-c+1@sub.mail.ru ', 'почта@кафе.рф']) {
      expect(GuestReceipt.emailOk(v), isTrue, reason: v);
    }
    for (final v in ['', 'anna', 'a@b', '+7 900 000-00-00', 'a b@c.ru', 'a@b.ru,c@d.ru', '${'a' * 120}@b.ru']) {
      expect(GuestReceipt.emailOk(v), isFalse, reason: v);
    }
    expect(fiscalTimeOf('26.12.2026 21:07:11'), '20261226T2107');
    expect(fiscalTimeOf('2026-12-26T21:07:11+03:00'), '20261226T2107');
    expect(fiscalTimeOf('20261226T210711'), '20261226T2107');
    expect(fiscalTimeOf('вчера'), isNull);
    expect(fiscalTimeOf(null), isNull);
  });
}
