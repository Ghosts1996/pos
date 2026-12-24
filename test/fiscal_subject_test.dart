// «В чеке это» из карточки блюда: предмет расчёта (тег 1212) уходит каждой
// кассе правильным кодом, название — своё, если его вписали в карточке.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/services/atol_local_kassa.dart';
import 'package:hookah_pos/services/evotor/evotor.dart';
import 'package:hookah_pos/services/kassa_more.dart';
import 'package:hookah_pos/services/kassa_service.dart';

void main() {
  FiscalReceipt receipt(FiscalPaymentObject o, {String? mark}) => FiscalReceipt(
        receiptId: 's1',
        items: [FiscalReceiptItem(name: 'Позиция', price: 100, quantity: 1, paymentObject: o, markingCode: mark ?? '')],
        payments: const [FiscalPayment('cash', 100)],
      );
  Map<dynamic, dynamic> first(Object? list) => (list as List).first as Map;

  // Предмет: [код ФФД, слово АТОЛ, слово Эвотора].
  const table = {
    FiscalPaymentObject.commodity: (1, 'commodity', 'commodity'),
    FiscalPaymentObject.excise: (2, 'excise', 'excise'),
    FiscalPaymentObject.job: (3, 'job', 'job'),
    FiscalPaymentObject.service: (4, 'service', 'service'),
    FiscalPaymentObject.payment: (10, 'payment', 'commodity'),
    FiscalPaymentObject.other: (13, 'another', 'service'),
    FiscalPaymentObject.deposit: (19, 'deposit', 'deposit'),
  };

  test('каждый вид из карточки — своим кодом на каждой кассе', () {
    final v4 = AtolCloudKassaService(
        baseUrl: '', groupCode: 'G', login: 'l', password: 'p', companyInn: '1', companyEmail: 'a@b.ru', companyPaymentAddress: 'М');
    final orange = OrangeDataKassaService(inn: '7700000000', clientCertPem: 'c', clientKeyPem: 'k');
    final local = AtolLocalKassaService(address: '10.0.0.5');
    table.forEach((o, want) {
      final r = receipt(o);
      expect(fiscalObjectCode(r, r.items.first), want.$1, reason: '$o: kkmserver, CloudKassir');
      expect(first((orange.buildDocument(r)['content'] as Map)['positions'])['paymentSubjectType'], want.$1, reason: '$o: OrangeData');
      expect(first(local.buildTask(r)['items'])['paymentObject'], want.$2, reason: '$o: АТОЛ в зале');
      expect(first((v4.buildReceiptBody(r)['receipt'] as Map)['items'])['payment_object'], anyOf(want.$1, want.$2), reason: '$o: АТОЛ Онлайн');
      expect(first(evotorReceiptJson(r)['items'])['subject'], want.$3, reason: '$o: Эвотор');
    });
  });

  test('с маркой: подакцизный — 31, обычный товар — 33; вид переживает сохранение', () {
    const mark = '0104600000000001215abc';
    final e = receipt(FiscalPaymentObject.excise, mark: mark), g = receipt(FiscalPaymentObject.markedGood, mark: mark);
    expect([fiscalObjectCode(e, e.items.first), fiscalObjectCode(g, g.items.first)], [31, 33]);
    for (final o in FiscalPaymentObject.values) {
      expect(FiscalPaymentObjectX.fromId(o.id), o);
      expect(FiscalReceipt.fromJson(receipt(o).toJson()).items.first.paymentObject, o);
    }
    // Старая касса пришлёт незнакомое или пустое — обычный товар.
    expect(FiscalPaymentObjectX.fromId(null), FiscalPaymentObject.commodity);
    expect(FiscalPaymentObjectX.fromId('нечто'), FiscalPaymentObject.commodity);
  });

  test('название в чеке: своё из карточки, добавки — в скобках, не длиннее 128', () {
    final m = MenuItem(id: 'm', categoryId: 'c', name: 'Утро в Неаполе', price: 420, fiscalName: 'Завтрак комплексный');
    final plain = OrderItem(menuItemId: 'm', name: 'Утро в Неаполе', price: 420, qty: 1);
    final milk = OrderItem(menuItemId: 'm', name: 'Утро в Неаполе', price: 480, qty: 1, mods: const ['овсяное молоко']);
    expect(fiscalNameOf(plain, m), 'Завтрак комплексный');
    expect(fiscalNameOf(milk, m), 'Завтрак комплексный (овсяное молоко)');
    expect(fiscalNameOf(milk, null), 'Утро в Неаполе (овсяное молоко)');
    expect(fiscalNameOf(OrderItem(menuItemId: 'm', name: 'я' * 200, price: 1, qty: 1), null).length, 128);
  });
}
