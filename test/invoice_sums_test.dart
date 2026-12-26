// Дроби в приходе: сумма накладной, долг и оплата сходятся до копейки, какими
// бы ни были количество, упаковка и цена. Коды с бумаги.
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/invoice_doc.dart';
import 'package:hookah_pos/services/receipts_journal.dart';
import 'package:hookah_pos/utils/invoice_code.dart';

void main() {
  test('100 000 случайных строк: сумма с бумаги доходит до долга без потерь', () {
    final r = Random(7);
    for (var n = 0; n < 100000; n++) {
      final unit = InventoryUnit.values[r.nextInt(InventoryUnit.values.length)];
      final item = InventoryItem(id: 'i', name: 'Товар', unit: unit, quantity: 0);
      // Половина строк — упаковками: «100 бутылок по 0,05 л».
      final packed = unit != InventoryUnit.pcs && r.nextBool();
      final qty = packed || unit == InventoryUnit.pcs ? 1.0 + r.nextInt(400) : (1 + r.nextInt(50000)) / 1000 * (unit == InventoryUnit.g || unit == InventoryUnit.ml ? 1000 : 1);
      final l = InvoiceLine(name: 'Товар', unitLabel: '', unit: packed ? InventoryUnit.pcs : unit, qty: qty, price: 0, pack: packed ? (1 + r.nextInt(2000)) / (unit == InventoryUnit.g || unit == InventoryUnit.ml ? 1 : 1000) : 0);
      final paper = (1 + r.nextInt(5000000)) / 100;
      if (n.isEven) {
        l.setSum(paper);
        expect(l.sum, paper, reason: 'qty $qty');
      } else {
        l.price = (1 + r.nextInt(500000)) / 100;
      }
      final delta = l.inStock(item)!, cost = l.costFor(item);
      final row = InventoryMovement(id: 'm', itemId: 'i', itemName: 'Товар', unit: unit, type: 'receipt', delta: delta, resultingQty: delta, employeeName: '', createdAt: DateTime(2026), unitCost: cost, lineTotal: l.sum);
      expect(ReceiptDoc.lineSum(row), l.sum, reason: '$qty ${l.unit} × ${l.price}, упаковка ${l.pack}, на складе $delta ${unit.name} по $cost');
      // Часть сейчас, остальное в долг: вместе — ровно накладная.
      final part = (l.sum * 100 * r.nextDouble()).floor() / 100;
      final doc = ReceiptDoc('d', [
        InventoryMovement(id: 'm', itemId: 'i', itemName: 'Товар', unit: unit, type: 'receipt', delta: delta, resultingQty: delta, employeeName: '', createdAt: DateTime(2026), unitCost: cost, lineTotal: l.sum, onCredit: true, pays: [SupplierPay(amount: part, at: DateTime(2026))])
      ]);
      expect(((doc.paid + doc.debt) * 100).round(), (l.sum * 100).round());
    }
  });

  test('исправили приход — сумма считается по новым числам', () {
    InventoryMovement m(double q, double c) => InventoryMovement(id: 'm', itemId: 'i', itemName: '', unit: InventoryUnit.kg, type: 'receipt', delta: q, resultingQty: q, employeeName: '', createdAt: DateTime(2026), unitCost: c, lineTotal: 1000);
    expect(ReceiptDoc.lineSum(m(7, 142.86)), 1000);
    expect(ReceiptDoc.lineSum(m(8, 142.86)), 1142.88);
    expect(ReceiptDoc.lineSum(m(7, 150)), 1050);
    final l = InvoiceLine(name: '', unitLabel: 'кг', unit: InventoryUnit.kg, qty: 7, price: 0)..setSum(1000);
    expect((l.price, l.sum), (142.86, 1000));
    expect(InvoiceLine.fromJson(l.toJson()).sum, 1000, reason: 'черновик помнит сумму');
    l.qty = 14;
    expect(l.sum, 2000.04);
    expect(InvoiceLine(name: '', unitLabel: '', qty: .35, price: 12.3).sum, 4.31, reason: 'половина копейки — вверх, как на бумаге');
  });

  test('QR счёта, чека и штрихкод номера', () {
    final pay = InvoiceCode.parse('ST00012|Name=ООО «Молочный край»|PersonalAcc=40702810000000000001|BankName=Банк|BIC=044525000|CorrespAcc=0|PayeeINN=7701234567|Sum=1250050|Purpose=Оплата по счету № ЗК-15/2 от 20.12.2026 в т.ч. НДС')!;
    expect((pay.supplier, pay.inn, pay.number, pay.date, pay.sum, pay.memo), ('ООО «Молочный край»', '7701234567', 'ЗК-15/2', '20.12.2026', 12500.5, 'inn:7701234567'));
    // Проводной сканер русских букв не знает: имя пустое, остальное взяли.
    final wired = InvoiceCode.parse('ST00012|Name=??? ?????|PayeeINN=7701234567|Sum=100|Purpose=??? 15 20.12.2026')!;
    expect((wired.supplier, wired.inn, wired.date, wired.sum), ('', '7701234567', '20.12.2026', 1));
    final receipt = InvoiceCode.parse('t=20261226T1204&s=3480.50&fn=7380440801234567&i=12045&fp=1234567890&n=1')!;
    expect((receipt.number, receipt.date, receipt.sum, receipt.memo), ('12045', '26.12.2026', 3480.5, 'fn:7380440801234567'));
    expect(InvoiceCode.parse('ЗК-000123')!.number, 'ЗК-000123');
    expect(InvoiceCode.parse('TTN-0123456789')!.number, 'TTN-0123456789');
    expect(InvoiceCode.parse('4600682000136'), isNull, reason: 'это код товара');
    expect(InvoiceCode.parse('https://diadoc.kontur.ru/x/1'), isNull);
    expect(InvoiceCode.parse('123456789012345678901234567890123456789'), isNull, reason: 'номер записи, а не накладной');
    for (final junk in ['', 'ST00012|', 'ST00012||||=', 't=20261226T1204&s=', '|=|', 'ST00012|Sum=-5|Purpose=№']) {
      InvoiceCode.parse(junk); // не падает
    }
  });
}
