import 'dart:convert';

import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/services/evotor/evotor.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/printer_service.dart';
import 'package:image/image.dart' as img;

// Смарт-терминал Эвотор: встроенная ККТ (чек продажи/возврата, Z-отчёт) и
// принтер (картинкой). Нативная часть — packages/zal_evotor (официальная
// библиотека Эвотора); здесь — что касса передаёт ей и как понимает ответы.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <(String, Object?)>[];
  Object? Function(String, Object?) reply = (m, a) => null;

  setUp(() {
    calls.clear();
    Evotor.debugAnyPlatform = true;
    Evotor.debugReset(isEvotor: true);
    Evotor.invoke = (m, [a]) async {
      calls.add((m, a));
      final r = reply(m, a);
      if (r is PlatformException) throw r;
      return r;
    };
  });
  tearDown(() {
    Evotor.debugAnyPlatform = false;
    Evotor.debugReset();
  });

  test('чек для Эвотора: НДС, меры, услуга, оплаты, маркировка, контакт', () {
    final r = FiscalReceipt(
      receiptId: 's1',
      items: const [
        FiscalReceiptItem(name: 'Стейк', price: 1290, quantity: 1, vat: FiscalVatRate.vat22),
        FiscalReceiptItem(name: 'Сыр', price: 1200, quantity: 0.25, unit: 'kg', vat: FiscalVatRate.vat10),
        FiscalReceiptItem(name: 'Обслуживание 10 %', price: 159, quantity: 1, paymentObject: FiscalPaymentObject.service),
        FiscalReceiptItem(name: 'Пиво', price: 300, quantity: 0.5, unit: 'l', markingCode: '0104600000000000215abc'),
      ],
      payments: const [FiscalPayment('cash', 1000), FiscalPayment('card', 899)],
      buyerContact: 'guest@mail.ru',
    );
    final j = evotorReceiptJson(r);
    expect(j['method'], 4, reason: 'полный расчёт');
    final items = j['items'] as List;
    expect(items.map((e) => e['vat']), ['vat22', 'vat10', 'none', 'none']);
    expect(items.map((e) => e['unit']), ['', 'kg', '', 'l']);
    expect(items[2]['subject'], 'service');
    expect(items[3]['mark'], isNotEmpty);
    expect(j['payments'], [
      {'type': 'cash', 'sum': 1000.0},
      {'type': 'card', 'sum': 899.0},
    ]);
    expect(j['email'], 'guest@mail.ru');
    expect(j['paidShare'], 1);

    // Предоплата: кода маркировки нет (товар ещё не передан), способ — 1.
    final pre = evotorReceiptJson(FiscalReceipt(
        receiptId: 's2', items: r.items, payments: const [FiscalPayment('card', 10)], fullPrepayment: true));
    expect(pre['method'], 1);
    expect((pre['items'] as List).any((e) => (e as Map).containsKey('mark')), isFalse);

    // Часть в долг — частичный расчёт с кредитом и доля оплаченного.
    final debt = evotorReceiptJson(FiscalReceipt(
      receiptId: 's3',
      items: const [FiscalReceiptItem(name: 'Ужин', price: 1000, quantity: 1)],
      payments: const [FiscalPayment('cash', 400), FiscalPayment('credit', 600)],
    ));
    expect(debt['method'], 5);
    expect(debt['paidShare'], closeTo(0.4, 1e-9));
  });

  test('касса «Эвотор»: чек продажи и возврата, ошибки — понятным текстом', () async {
    expect(kassaProviderFrom({'kassaType': 'evotor'}), isA<EvotorKassaService>());
    final k = EvotorKassaService();
    const item = FiscalReceiptItem(name: 'Капучино', price: 240, quantity: 2);
    reply = (m, a) => {'uuid': 'u-1', 'number': '57'};
    var res = await k.sendReceipt(const FiscalReceipt(receiptId: 'a', items: [item], payments: [FiscalPayment('cash', 480)]));
    expect(res.success, isTrue);
    expect(res.fiscalDocumentNumber, '57');
    expect(calls.single.$1, 'sell');
    final body = jsonDecode((calls.single.$2 as Map)['json'] as String) as Map;
    expect((body['items'] as List).single['price'], 240);

    res = await k.sendReceipt(const FiscalReceipt(receiptId: 'a', items: [item], payments: [FiscalPayment('cash', 480)], refund: true));
    expect(calls.last.$1, 'payback');

    reply = (m, a) => PlatformException(code: 'EVOTOR_-5', message: 'no user');
    res = await k.sendReceipt(const FiscalReceipt(receiptId: 'b', items: [item], payments: [FiscalPayment('cash', 480)]));
    expect(res.success, isFalse);
    expect(res.errorMessage, contains('войдите сотрудником Эвотора'));

    reply = (m, a) => true;
    expect((await k.closeShift()).ok, isTrue);
    expect(calls.last.$1, 'zReport');

    // Не Эвотор — ничего не вызываем, честная причина.
    Evotor.debugReset(isEvotor: false);
    calls.clear();
    res = await k.sendReceipt(const FiscalReceipt(receiptId: 'c', items: [item], payments: [FiscalPayment('cash', 480)]));
    expect(res.success, isFalse);
    expect(res.errorMessage, contains('не Эвотор'));
    expect(calls, isEmpty);
  });

  test('принтер Эвотора: предчек картинкой (даже если в настройках CP866), ширина 384 точки', () async {
    final enc = printEncoding;
    printEncoding = 'cp866';
    printPaper = PaperSize.mm80;
    addTearDown(() {
      printEncoding = enc;
      printPaper = PaperSize.mm58;
    });
    reply = (m, a) => true;
    await EvotorReceiptPrinter().printReport(const ReportPrint(
      title: 'X-отчёт',
      subtitle: ['Смена №12'],
      lines: [ReportLine('Наличные', right: '12 400 ₽'), ReportLine.separator(), ReportLine('Итого', right: '30 100 ₽', bold: true)],
    ));
    expect(calls.single.$1, 'printImage');
    final png = (calls.single.$2 as Map)['png'] as Uint8List;
    final picture = img.decodePng(png)!;
    expect(picture.width, 384, reason: 'лента Эвотора 57 мм');
    expect(picture.height, greaterThan(100));
    var black = 0;
    for (final p in picture) {
      if (p.luminance < 128) black++;
    }
    expect(black, greaterThan(500), reason: 'текст напечатан');
    expect(printEncoding, 'cp866', reason: 'настройки заведения не тронуты');
    expect(printPaper, PaperSize.mm80);
  });

  test('ESC/POS без картинки — понятная ошибка, а не пустая лента', () {
    expect(escPosRasterToPng([0x1B, 0x40, 0x41, 0x42, 0x0A]), isNull);
  });

  test('зуммер на Эвоторе — не ошибка, а длинный текст без картинки — понятная ошибка', () async {
    reply = (m, a) => true;
    await EvotorReceiptPrinter().printBytes(printerBeepBytes('beep', 3));
    expect(calls.where((c) => c.$1 == 'printImage'), isEmpty);
    await expectLater(
        EvotorReceiptPrinter().printBytes(List<int>.filled(200, 0x41)), throwsA(isA<PrinterException>()));
  });
}
