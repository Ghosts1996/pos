// Кассовые чеки айфона через настоящий сервер данных: айфон → fiscalJobs →
// касса заведения пробивает. Ни один чек не теряется и не пробивается дважды.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/fiscal_hub_test.dart

// ignore_for_file: invalid_use_of_visible_for_testing_member — это тест
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/chestny_znak_api_service.dart';
import 'package:hookah_pos/services/evotor/evotor.dart';
import 'package:hookah_pos/services/fiscal_hub.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/print_hub.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

class _Znak implements ChestnyZnakApiService {
  @override
  Future<List<ChestnyZnakCodeCheck>> checkCodes(List<String> codes) async => switch (codes.single) {
        'good' => const [ChestnyZnakCodeCheck(code: 'good', valid: true, alreadyRetired: false, reqId: 'r-1', reqTimestamp: '5')],
        'fake' => const [ChestnyZnakCodeCheck(code: 'fake', valid: false, alreadyRetired: false, errorMessage: 'не найден')],
        _ => throw ChestnyZnakApiException('сервис занят'),
      };
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Kassa extends NoKassaService {
  _Kassa(this.answer);
  final Future<FiscalReceiptResult> Function(FiscalReceipt r) answer;
  final ids = <String>[];
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt receipt) {
    ids.add(receipt.receiptId);
    return answer(receipt);
  }
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _tenant = Platform.environment['LOCAL_DB_TENANT'] ?? 'tenantA';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  var n = 0;
  final run = DateTime.now().microsecondsSinceEpoch;
  FiscalReceipt receipt() => FiscalReceipt(
        receiptId: 'fh${run}_${n++}',
        items: const [FiscalReceiptItem(name: 'Капучино', price: 240, quantity: 1)],
        payments: const [FiscalPayment('cash', 240)],
      );
  Future<Map<String, dynamic>?> job(FiscalReceipt r) async =>
      (await AppScope.col(FiscalHub.collection).doc(r.receiptId).get(const GetOptions(source: Source.server))).data();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('fiscalhub'), auth: _TestAuth('ownerA'))..start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant(_tenant);
    for (final d in (await AppScope.col(FiscalHub.collection).get()).docs) {
      await d.reference.delete();
    }
  });
  setUp(() => FiscalHub.waitFor = const Duration(seconds: 6));
  tearDown(() async {
    await FiscalHub.idle();
    await FiscalHub.stop();
    kassaService = NoKassaService();
  });
  tearDownAll(() => engine.dispose());

  test('касса заведения пробивает чек, айфон получает номер документа; повтор — без второго чека', () async {
    final k = _Kassa((_) async => const FiscalReceiptResult.success(fiscalDocumentNumber: '77', fiscalSign: '99'));
    kassaService = k;
    FiscalHub.start();
    final r = receipt();
    final a = await FiscalHub.send(r);
    expect([a.success, a.fiscalDocumentNumber], [true, '77']);
    final b = await FiscalHub.send(r);
    expect([b.success, b.fiscalDocumentNumber], [true, '77']);
    expect(k.ids, [r.receiptId], reason: 'в кассу ушёл один раз');
  });

  test('касса отклонила — причина доходит, «Пробить снова» проходит', () async {
    var ok = false;
    final k = _Kassa((_) async => ok ? const FiscalReceiptResult.success() : const FiscalReceiptResult.failure('смена истекла'));
    kassaService = k;
    FiscalHub.start();
    final r = receipt();
    final a = await FiscalHub.send(r);
    expect([a.success, a.errorMessage], [false, 'смена истекла']);
    ok = true;
    expect((await FiscalHub.send(r)).success, isTrue);
    expect(k.ids.length, 2);
  });

  test('ни одной кассы на связи — чек ждёт и пробивается, когда касса появилась', () async {
    FiscalHub.waitFor = const Duration(milliseconds: 600);
    final r = receipt();
    final a = await FiscalHub.send(r);
    expect(a.success && !a.pending, isFalse, reason: 'пробитым не называем');
    expect((await job(r))?['status'], 'new');
    final k = _Kassa((_) async => const FiscalReceiptResult.success(fiscalDocumentNumber: '5'));
    kassaService = k;
    FiscalHub.start();
    for (var i = 0; i < 50 && k.ids.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await FiscalHub.idle();
    expect(k.ids, [r.receiptId]);
  });

  test('ККТ не достали — чек снова свободен для другой кассы', () async {
    FiscalHub.waitFor = const Duration(seconds: 1);
    kassaService = _Kassa((_) async => const FiscalReceiptResult.unreachable('нет связи'));
    FiscalHub.start();
    final r = receipt();
    await FiscalHub.send(r);
    await FiscalHub.idle();
    final d = await job(r);
    expect([d?['status'], d?['claimBy']], ['new', null]);
  });

  test('заведение с Эвотором: обычная касса чек айфона не забирает, пробивает Эвотор', () async {
    FiscalHub.waitFor = const Duration(seconds: 2);
    kassaService = EvotorKassaService();
    Evotor.debugReset(isEvotor: false);
    addTearDown(Evotor.debugReset);
    FiscalHub.start();
    final r = receipt();
    expect((await FiscalHub.send(r)).errorMessage, isNot(contains('не Эвотор')));
    expect((await job(r))?['status'], 'new');
  });

  test('чек, взятый другой кассой, второй раз не берётся; через три минуты — берётся', () async {
    final k = _Kassa((_) async => const FiscalReceiptResult.success());
    kassaService = k;
    final r = receipt();
    final ref = AppScope.col(FiscalHub.collection).doc(r.receiptId);
    await ref.set({'status': 'new', 'receipt': r.toJson(), 'createdAt': PrintHub.nowMs()});
    await ref.update({'status': 'sending', 'claimBy': 'other', 'claimAt': PrintHub.nowMs()});
    FiscalHub.start();
    await Future<void>.delayed(const Duration(seconds: 1));
    await FiscalHub.idle();
    expect(k.ids, isNot(contains(r.receiptId)));
    await FiscalHub.stop();
    await ref.update({'claimAt': PrintHub.nowMs() - const Duration(minutes: 4).inMilliseconds});
    FiscalHub.start();
    await Future<void>.delayed(const Duration(seconds: 1));
    await FiscalHub.idle();
    expect(k.ids.where((id) => id == r.receiptId), hasLength(1));
  });

  test('код «Честного ЗНАКа» с айфона проверяет касса заведения', () async {
    activeChestnyZnakApi = _Znak();
    addTearDown(() => activeChestnyZnakApi = null);
    FiscalHub.debugRemote = false;
    FiscalHub.start();
    final ok = await FiscalHub.checkCode('good');
    expect([ok?.valid, ok?.reqId], [true, 'r-1']);
    final bad = await FiscalHub.checkCode('fake');
    expect([bad?.valid, bad?.errorMessage], [false, 'не найден']);
    await expectLater(FiscalHub.checkCode('down'), throwsA(isA<ChestnyZnakApiException>()));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((await AppScope.col(FiscalHub.collection).get(const GetOptions(source: Source.server))).docs.where((d) => d.id.startsWith('cz_')), isEmpty,
        reason: 'за собой убрали');
  });
}
