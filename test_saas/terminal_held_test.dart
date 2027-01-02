// ignore_for_file: invalid_use_of_visible_for_testing_member
// Терминал списал деньги, а касса закрылась до «Оплатить» (сел телефон):
// при новом открытии счёта касса помнит об оплате и второй раз её не берёт.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/terminal_held_test.dart
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/terminal_held.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/live_integrations.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/utils/money.dart';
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

/// Терминал банка: сколько раз и на какую сумму его просили списать.
class _Terminal extends PaymentTerminalService {
  final charges = <double>[];
  bool fail = false;
  @override
  bool get isAvailable => true;
  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    charges.add(amount);
    if (fail) return const TerminalPaymentResult.failure('карта отклонена');
    return const TerminalPaymentResult.success(operationId: 'op', bank: 'Сбер');
  }
}

/// Онлайн-касса подключена (чек ей пробить нечем — ККТ в тесте нет).
class _OnKassa extends NoKassaService {
  @override
  bool get isAvailable => true;
}

/// Кассу подключили или отключили на другом устройстве, пока открыта оплата.
Future<void> _kassa(WidgetTester t, bool on) async {
  kassaService = on ? _OnKassa() : NoKassaService();
  LiveIntegrations.changes.value++;
  await t.pump(const Duration(milliseconds: 400));
}

void main() {
  tearDown(() => kassaService = NoKassaService());
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  final emp = Employee(id: 'th-adm', name: 'Мария', pinCode: '', role: AppConstants.roleAdmin);

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('theld'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('menuCategories').doc('th-hk').set({'name': 'Кальяны', 'kind': 'hookah', 'order': 1});
    await AppScope.col('menuCategories').doc('th-bar').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
    final items = [
      MenuItem(id: 'th-1', categoryId: 'th-hk', name: 'Кальян классический', price: 1100),
      MenuItem(id: 'th-2', categoryId: 'th-bar', name: 'Чай', price: 230),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    final table = TableModel(id: 'th-t', name: 'Стол 1', x: 0.4, y: 0.4);
    await fs.addTable(table);
    final id = await fs.openSession(table: table, employeeName: emp.name, guests: 2);
    for (final m in items) {
      await fs.addOrderItem(id, m);
    }
    session = await fs
        .sessionStream(id)
        .where((s) => s != null && s.orderItems.length >= 2)
        .map((s) => s!)
        .first
        .timeout(const Duration(seconds: 15));
  });
  tearDownAll(() => engine.dispose());
  tearDown(() => paymentTerminalService = _old);

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(420, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        theme: AppTheme.current, home: PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name)));
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('касса помнит списанное терминалом после перезапуска', (t) async {
    final term = _Terminal();
    paymentTerminalService = term;
    await open(t);
    expect(find.text('Гость уже заплатил'), findsNothing);
    Future<void> choose() async {
      await t.tap(find.text('Терминал'));
      await t.pump(const Duration(milliseconds: 400));
    }

    final charge = find.textContaining('Провести ${rub(1330)}');
    await choose();
    await t.tap(charge);
    await t.pump(const Duration(milliseconds: 400));
    expect(term.charges, [1330.0]);

    // Касса закрылась, чек не закрыт. Открыли счёт снова.
    await closeScreen(t);
    await open(t);
    expect(find.text('Гость уже заплатил'), findsOneWidget);
    expect(find.textContaining('1330'), findsWidgets);
    await t.tap(find.textContaining('Зачесть'));
    await t.pump(const Duration(milliseconds: 500));
    // Ещё раз «Терминал» — проводить нечего: деньги уже здесь.
    await choose();
    expect(charge, findsNothing);
    expect(find.text('Терминал провёл ${rub(1330)}'), findsOneWidget);
    await _kassa(t, true);
    expect(find.text('Оплатить ${rub(1330)}'), findsOneWidget, reason: 'и «Оплатить» второй раз не проведёт');
    expect(term.charges, [1330.0], reason: 'второго списания нет');
    await _kassa(t, false);

    // Деньги вернули на терминале — касса забывает.
    await closeScreen(t);
    await open(t);
    await t.tap(find.text('Деньги вернули'));
    await t.pump(const Duration(milliseconds: 500));
    expect(await TerminalHeld.of(session.id), isNull);
    await closeScreen(t);
    await open(t);
    expect(find.text('Гость уже заплатил'), findsNothing);
    expect(t.takeException(), isNull);
    await closeScreen(t);
  });

  testWidgets('фискальный чек включён: «Оплатить» само проводит терминал — один раз', (t) async {
    final term = _Terminal()..fail = true;
    paymentTerminalService = term;
    await open(t);
    Future<void> wait(bool Function() ok, String what) async {
      for (var i = 0; i < 200 && !ok(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue, reason: what);
    }

    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.tap(f);
      await t.pump(const Duration(milliseconds: 400));
    }

    await tap(find.text('Терминал'));
    expect(find.byKey(const ValueKey('no-kassa')), findsOneWidget, reason: 'кассы нет — так и говорим, а не показываем пустой тумблер');
    await _kassa(t, true);
    expect(find.byKey(const ValueKey('no-kassa')), findsNothing);
    expect(find.textContaining('само отправит на терминал ${rub(1330)}'), findsOneWidget);
    await tap(find.byKey(const ValueKey('pay-button')));
    await wait(() => find.text('Без смены').evaluate().isNotEmpty || find.text('Кассовый чек не пробит').evaluate().isNotEmpty, 'смена');
    if (find.text('Без смены').evaluate().isNotEmpty) await tap(find.text('Без смены'));
    // ККТ в тесте нет: чек до оплаты не вышел — принимаем оплату, чек потом.
    await wait(() => find.text('Кассовый чек не пробит').evaluate().isNotEmpty, 'чек до оплаты');
    expect(term.charges, isEmpty, reason: 'сначала чек, потом деньги');
    await tap(find.text('Принять оплату'));
    await wait(() => find.text('Терминал не провёл оплату').evaluate().isNotEmpty, 'отказ виден');
    expect(term.charges, [1330.0]);
    final doc = AppScope.col('sessions').doc(session.id);
    Future<Map<String, dynamic>> bill() async => (await t.runAsync(() async => (await doc.get()).data()!))!;
    expect((await bill())['status'], isNot('closed'), reason: 'деньги не прошли — счёт открыт');
    term.fail = false;
    await tap(find.text('Повторить'));
    await wait(() => find.text('Фискальный чек не пробит').evaluate().isNotEmpty, 'ККТ в тесте нет');
    await tap(find.text('Понятно'));
    expect(term.charges, [1330.0, 1330.0], reason: 'после отказа — ещё раз, после успеха — нет');
    final d = await bill();
    expect([d['status'], d['paymentTerminal'], d['terminalBank']], ['closed', 1330, 'Сбер']);
    expect(await TerminalHeld.of(session.id), isNull);
    await closeScreen(t);
  });

  test('записи старше суток и испорченная память не мешают', () async {
    await TerminalHeld.save('a', 100, ['Сбер']);
    expect((await TerminalHeld.of('a'))!.banks, ['Сбер']);
    final p = await SharedPreferences.getInstance();
    await p.setString('zal_terminal_held', '{"a":{"sum":5,"at":1},"b":7}');
    expect(await TerminalHeld.of('a'), isNull);
    await p.setString('zal_terminal_held', 'мусор');
    expect(await TerminalHeld.of('a'), isNull);
    await TerminalHeld.save('c', 7, const []);
    expect((await TerminalHeld.of('c'))!.amount, 7);
  });
}
