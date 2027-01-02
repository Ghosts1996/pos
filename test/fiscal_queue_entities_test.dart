// Очередь чеков при двух юрлицах: молчит касса одного — чеки другого уходят.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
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

  test('касса молчала при продаже: возврат уходит после продажи, а не раньше', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final a = _Kassa()..silent = true;
    kassaService = a;
    addTearDown(() => kassaService = NoKassaService());
    const sale = FiscalReceipt(receiptId: 's1', items: [], payments: []);
    expect((await FiscalQueue.send(sale)).queued, isTrue);
    expect((await FiscalQueue.send(sale.asRefund())).queued, isTrue, reason: 'касса ещё молчит — ждут оба');
    a.silent = false;
    await FiscalQueue.flush();
    expect(a.sent, ['s1', 's1-refund']);

    // Касса ожила как раз к возврату: сначала продажа, за ней возврат.
    a.silent = true;
    await FiscalQueue.send(const FiscalReceipt(receiptId: 's2', items: [], payments: []));
    a.silent = false;
    expect((await FiscalQueue.send(const FiscalReceipt(receiptId: 's2', items: [], payments: []).asRefund())).success, isTrue);
    expect(a.sent, ['s1', 's1-refund', 's2', 's2-refund']);

    // Бутылку вернули, возврат ждёт кассу, а её уже продают снова.
    FiscalReceipt bottle(String id) => FiscalReceipt(receiptId: id, payments: const [], items: const [
          FiscalReceiptItem(name: 'Кола', price: 1, quantity: 1, markingCode: 'КОД'),
        ]);
    a.sent.clear();
    await FiscalQueue.send(bottle('s3'));
    a.silent = true;
    await FiscalQueue.send(bottle('s3').asRefund());
    expect((await FiscalQueue.send(bottle('s4'))).queued, isTrue);
    expect((await FiscalQueue.send(const FiscalReceipt(receiptId: 's5', items: [], payments: []))).queued, isTrue);
    a.silent = false;
    expect((await FiscalQueue.send(bottle('s4'))).success, isTrue);
    expect(a.sent.toSet().length, 4);
    expect(a.sent.take(3), ['s3', 's3-refund', 's4']);
  }, skip: !kSaasMode);

  test('пока очередь уходит в кассу, в неё встают новые чеки — ни один не теряется', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    final a = _Kassa();
    kassaService = a;
    addTearDown(() => kassaService = NoKassaService());
    FiscalReceipt r(int i) => FiscalReceipt(receiptId: 'q$i', items: const [], payments: const []);
    await Future.wait([for (var i = 0; i < 10; i++) FiscalQueue.enqueue(r(i))]);
    expect(FiscalQueue.pending.value, 10);
    await Future.wait([FiscalQueue.flush(), for (var i = 10; i < 30; i++) FiscalQueue.enqueue(r(i))]);
    await FiscalQueue.flush();
    expect(a.sent.toSet().length, 30);
    expect([a.sent.length, FiscalQueue.pending.value], [30, 0]);
  });
}
