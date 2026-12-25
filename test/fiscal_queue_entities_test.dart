// Очередь чеков при двух юрлицах: молчит касса одного — чеки другого уходят.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Kassa implements KassaService {
  final sent = <String>[];
  bool silent = false;
  int asked = 0;
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt r) async {
    asked++;
    if (silent) return const FiscalReceiptResult.unreachable('нет связи');
    sent.add(r.receiptId);
    return const FiscalReceiptResult.success();
  }
}

void main() {
  test('касса основного юрлица молчит — второе не ждёт, порядок сохраняется', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final a = _Kassa()..silent = true, b = _Kassa();
    kassaService = a;
    kassaService2 = b;
    addTearDown(() {
      kassaService = NoKassaService();
      kassaService2 = NoKassaService();
    });
    for (final (id, e) in [('1', ''), ('2', '2'), ('3', ''), ('4', '2')]) {
      await FiscalQueue.enqueue(FiscalReceipt(receiptId: id, items: const [], payments: const [], entity: e));
    }
    await FiscalQueue.flush();
    expect(b.sent, ['2', '4']);
    expect([a.asked, FiscalQueue.pending.value], [1, 2], reason: 'молчащую кассу за раз спросили один раз');
    a.silent = false;
    await FiscalQueue.flush();
    expect([a.sent, FiscalQueue.pending.value], [['1', '3'], 0]);
  });

  test('лежит только сервер ZalPOS — чек идёт в онлайн-кассу; нет интернета — ждёт в очереди', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final a = _Kassa();
    kassaService = a;
    addTearDown(() {
      kassaService = NoKassaService();
      NetStatus.online.value = true;
      NetStatus.serverOnly.value = false;
    });
    FiscalReceipt receipt(String id) => FiscalReceipt(receiptId: id, items: const [], payments: const []);
    NetStatus.online.value = false;
    expect((await FiscalQueue.send(receipt('1'))).queued, isTrue);
    expect(a.sent, isEmpty);
    NetStatus.serverOnly.value = true;
    expect((await FiscalQueue.send(receipt('2'))).success, isTrue);
    expect(a.sent, ['2']);
  });
}
