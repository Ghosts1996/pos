// Депозиты и долги гостей с настоящим сервером данных и правилами: внести
// депозит (наличные — «Внесение» в кассу смены), оплатить счёт с депозита и в
// долг (повтор не задваивает), погасить долг, вернуть депозит, возврат чека
// возвращает депозит и снимает долг.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/wallet_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' show GetOptions, Source;
import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/client_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/wallet_service.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
const _server = GetOptions(source: Source.server);

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late LocalFirestore db;
  late Directory tmp;

  setUpAll(() {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('wallet');
    engine = LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth('ownerA'));
    engine.start();
    db = LocalFirestore(engine);
    AppDb.debugUse(db, engine: engine);
    AppScope.enterTenant('tenantA');
    WalletSettings.apply({'depositsOn': true, 'debtsOn': true, 'debtLimit': 3000});
  });
  tearDownAll(() {
    WalletSettings.reset();
    engine.dispose();
  });

  Future<ClientProfile> guest(String uid) async =>
      ClientProfile.fromDoc(await db.doc('tenants/tenantA/clients/$uid').get(_server));

  test('депозит: внести наличными, оплатить счёт, вернуть остаток', () async {
    final uid = 'w${DateTime.now().microsecondsSinceEpoch}';
    final shiftId = 'sh$uid';
    await db.doc('tenants/tenantA/clients/$uid').set({'name': 'Гость'});
    await db.doc('tenants/tenantA/meta/shiftState').set({'openShiftId': shiftId});
    final w = WalletService.instance;

    await w.depositIn(clientUid: uid, amount: 5000, method: 'cash', by: 'Анна');
    expect((await guest(uid)).depositBalance, 5000);
    final cash = await db.collection('tenants/tenantA/cashOps').where('shiftId', isEqualTo: shiftId).get(_server);
    expect(cash.docs.single.data()['type'], 'deposit', reason: 'наличные депозита — «Внесение» в кассу смены');

    // Без смены наличные не принять.
    await db.doc('tenants/tenantA/meta/shiftState').set({'openShiftId': ''});
    await expectLater(w.depositIn(clientUid: uid, amount: 100, method: 'cash'), throwsA(isA<StateError>()));
    await w.depositIn(clientUid: uid, amount: 100, method: 'card');
    expect((await guest(uid)).depositBalance, 5100);

    final g = await guest(uid);
    expect(walletPaymentProblem(guest: g, deposit: 6000, debt: 0, canGiveDebt: true), contains('только'));
    expect(walletPaymentProblem(guest: g, deposit: 3200, debt: 0, canGiveDebt: true), isNull);

    await w.applyCheck(clientUid: uid, sessionId: 's1$uid', deposit: 3200, tableName: 'Стол 1');
    await w.applyCheck(clientUid: uid, sessionId: 's1$uid', deposit: 3200, tableName: 'Стол 1');
    expect((await guest(uid)).depositBalance, 1900, reason: 'повтор с тем же чеком не списывает второй раз');

    await expectLater(w.depositRefund(clientUid: uid, amount: 5000, method: 'card'), throwsA(isA<StateError>()));
    await w.depositRefund(clientUid: uid, amount: 1900, method: 'card');
    expect((await guest(uid)).depositBalance, 0);

    final ops = await db.collection('tenants/tenantA/walletOps').where('clientUid', isEqualTo: uid).get(_server);
    expect(ops.docs.map((d) => d.data()['kind']).toList()..sort(),
        ['deposit_in', 'deposit_in', 'deposit_refund', 'deposit_spend']);
  });

  test('долг: лимит, погашение частями, возврат чека снимает долг', () async {
    final uid = 'd${DateTime.now().microsecondsSinceEpoch}';
    await db.doc('tenants/tenantA/clients/$uid').set({'name': 'Постоянный'});
    await db.doc('tenants/tenantA/meta/shiftState').set({'openShiftId': ''});
    final w = WalletService.instance;

    var g = await guest(uid);
    expect(debtRoom(g), 3000);
    expect(walletPaymentProblem(guest: g, deposit: 0, debt: 3500, canGiveDebt: true), contains('не больше'));
    expect(walletPaymentProblem(guest: g, deposit: 0, debt: 1000, canGiveDebt: false), contains('администратор'));
    expect(walletPaymentProblem(guest: null, deposit: 0, debt: 1000, canGiveDebt: true), contains('гостя'));

    // Чек закрыт в долг на 2 000.
    final sid = 'sd$uid';
    await db.doc('tenants/tenantA/sessions/$sid').set({
      'status': 'closed',
      'tableName': 'Стол 2',
      'paymentDebt': 2000,
      'paymentCash': 0,
      'loyaltyClientUid': uid,
    });
    await w.applyCheck(clientUid: uid, sessionId: sid, debt: 2000, tableName: 'Стол 2');
    g = await guest(uid);
    expect(g.debtBalance, 2000);
    expect(g.debtSince, isNotNull);
    expect(debtRoom(g), 1000);

    await w.repayDebt(clientUid: uid, amount: 500, method: 'card');
    expect((await guest(uid)).debtBalance, 1500);
    await expectLater(w.repayDebt(clientUid: uid, amount: 9000, method: 'card'), throwsA(isA<StateError>()));

    // Свой лимит гостя.
    await w.setDebtLimit(uid, 10000);
    expect(debtRoom(await guest(uid)), 8500);

    // Возврат чека — долг по нему снимается (остаток 1 500 → 0, не в минус).
    expect(await FirestoreService().refundSession(sid, employeeName: 'Админ'), isTrue);
    g = await guest(uid);
    expect(g.debtBalance, 0);
    expect(g.debtSince, isNull);
  });

  test('долг вручную: записать старый долг и списать часть', () async {
    final uid = 'm${DateTime.now().microsecondsSinceEpoch}';
    await db.doc('tenants/tenantA/clients/$uid').set({'name': 'Гость из тетради'});
    final w = WalletService.instance;
    await w.addManualDebt(clientUid: uid, amount: 2500, note: 'Долг с октября', by: 'Админ');
    var g = await guest(uid);
    expect(g.debtBalance, 2500);
    expect(g.debtSince, isNotNull);
    await w.writeOffDebt(clientUid: uid, amount: 9000, note: 'Простили', by: 'Админ');
    g = await guest(uid);
    expect(g.debtBalance, 0, reason: 'больше долга не списывается');
    expect(g.debtSince, isNull);
    final ops = await db.collection('tenants/tenantA/walletOps').where('clientUid', isEqualTo: uid).get(_server);
    final kinds = ops.docs.map((d) => d.data()['kind']).toList()..sort();
    expect(kinds, ['debt_manual', 'debt_writeoff']);
    expect(ops.docs.firstWhere((d) => d.data()['kind'] == 'debt_writeoff').data()['amount'], 2500);
    await expectLater(w.writeOffDebt(clientUid: uid, amount: 1), throwsA(isA<StateError>()));
  });

  test('выключатели в «Профиле заведения»: меняют только депозиты и долги, лимит остаётся', () async {
    await db.doc('tenants/tenantA/settings/wallet').set(WalletSettings.toMap(
      depositsOn: true,
      tableDepositOn: true,
      tableDepositBurn: true,
      debtsOn: true,
      debtLimit: 7000,
      debtShowGuest: false,
      debtRepayOnPay: true,
    ));
    await WalletSettings.setFeatures(deposits: false, debts: true);
    final f = await WalletSettings.loadFeatures();
    expect(f.deposits, isFalse);
    expect(f.debts, isTrue);
    final d = (await db.doc('tenants/tenantA/settings/wallet').get(_server)).data()!;
    expect(d['debtLimit'], 7000);
    expect(d['tableDepositBurn'], isTrue);
    expect(d['debtShowGuest'], isFalse);
    WalletSettings.apply({'depositsOn': true, 'debtsOn': true, 'debtLimit': 3000});
  });

  test('возврат чека, оплаченного с депозита, — деньги снова на депозите', () async {
    final uid = 'r${DateTime.now().microsecondsSinceEpoch}';
    await db.doc('tenants/tenantA/clients/$uid').set({'name': 'Гость', 'depositBalance': 1000});
    final sid = 'sr$uid';
    await db.doc('tenants/tenantA/sessions/$sid').set({
      'status': 'closed',
      'paymentDeposit': 800,
      'paymentCash': 0,
      'loyaltyClientUid': uid,
    });
    await WalletService.instance.applyCheck(clientUid: uid, sessionId: sid, deposit: 800);
    expect((await guest(uid)).depositBalance, 200);
    expect(await FirestoreService().refundSession(sid, employeeName: 'Админ'), isTrue);
    expect((await guest(uid)).depositBalance, 1000);
    expect(await FirestoreService().refundSession(sid, employeeName: 'Админ'), isFalse, reason: 'второй раз не вернуть');
    expect((await guest(uid)).depositBalance, 1000);
  });
}
