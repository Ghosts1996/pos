// Приход сканером: код → продукт → сколько его в упаковке; короба, бутылки
// при учёте в литрах, весовые этикетки, повтор той же марки, черновик.
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/invoice_doc.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart' show InvoicePhotoService;
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:hookah_pos/utils/stock_codes.dart';

String ean(String d) => '$d${[for (var i = 0; i < 10; i++) i].firstWhere((i) => ScanCode.checkDigitOk('$d$i'))}';

void main() {
  final cola = ean('460700912345'), colaKey = '0$cola', boxKey = ean('1460700912345');
  final whisky = ean('500026702347'), cheese = ean('220001200350');
  final stock = [
    InventoryItem(id: 'cola', name: 'Кола 0,33 ж/б', unit: InventoryUnit.pcs, quantity: 4, costPrice: 50, gtin: cola),
    InventoryItem(id: 'wh', name: 'Виски Jameson 0,7 л', unit: InventoryUnit.l, quantity: 1.4, costPrice: 2000, codes: [stockKeyOf(whisky)]),
    InventoryItem(id: 'gin', name: 'Джин', unit: InventoryUnit.ml, codes: const ['0100000003940000012'], codeQty: const {'0100000003940000012': 500}),
    InventoryItem(id: 'ch', name: 'Сыр', unit: InventoryUnit.g, codes: const ['2200012']),
    InventoryItem(id: 'off', name: 'Старая кола', unit: InventoryUnit.pcs, active: false, codes: [boxKey]),
  ];
  ScanMatch? hit(String raw) => matchScan(ScanCode.parse(raw), stock);

  test('код узнаёт продукт и сколько его в упаковке', () {
    expect([hit(cola)!.item.id, hit(cola)!.qty], ['cola', 1]);
    expect(hit('01${colaKey}215aabb9311bbcc93dGVz')!.item.id, 'cola', reason: 'штрихкод и маркировка — один товар');
    expect([hit(whisky)!.item.id, hit(whisky)!.qty], ['wh', 0.7], reason: 'объём бутылки — из названия');
    expect([hit(cheese)!.item.id, hit(cheese)!.qty], ['ch', 350], reason: 'вес с этикетки, остаток в граммах');
    expect(hit('02${colaKey}3724')!.qty, 24, reason: 'короб с количеством внутри');
    // Короб без количества: товар угадали, а сколько в нём — надо спросить.
    final box = hit(boxKey)!;
    expect([box.item.id, box.qty, box.sure], ['cola', null, false], reason: 'отключённый продукт не предлагаем');
    expect(hit(ean('460000000001')), isNull);
    expect([codeText(colaKey), codeText('2200012')], [cola, '2200012']);
  });

  test('насканировали: штуки, бутылки, короб потом бутылка; ту же пачку — один раз', () {
    final doc = InvoiceDoc.scan();
    final byId = {for (final i in stock) i.id: i};
    InvoiceLine? scan(String raw, [double? amount]) {
      final c = ScanCode.parse(raw), m = matchScan(c, stock)!;
      return doc.addScan(c, m.item, amount ?? m.qty!);
    }

    String mark(String n) => '01${colaKey}215aabb9311bb${n}93dGVz';
    scan(cola);
    scan(boxKey, 24);
    expect(scan(mark('01'))!.qty, 26);
    expect(scan(mark('01')), isNull, reason: 'эта банка уже посчитана');
    expect(scan(mark('02'))!.qty, 27);
    // Виски: сперва короб из шести (4,2 л), потом ещё бутылка — семь бутылок.
    scan(whisky, 4.2);
    expect([doc.lines.first.qty, doc.lines.first.pack], [1, 4.2]);
    doc.lines.first.price = 9000; // за короб
    scan(whisky);
    final w = doc.lines.first;
    expect([w.itemId, w.qty, w.pack, w.price], ['wh', 7, 0.7, 1500]);
    expect([w.inStock(byId['wh']!), w.costFor(byId['wh']!)], [4.9, 2142.86], reason: '7 × 0,7 л; 1500 ₽ за 0,7 л');
    scan(cheese);
    expect([doc.lines.first.qty, doc.lines.first.unit, doc.lines.first.pack], [350, InventoryUnit.g, 0]);
    expect(doc.lines.map((l) => l.itemId), ['ch', 'wh', 'cola'], reason: 'последнее отсканированное — сверху');
    expect(doc.total, 10500);

    // Черновик переживает перезапуск кассы, а марки в нём — не пересчитать.
    final back = InvoiceDoc.fromJson(doc.toJson());
    expect(back.toJson(), doc.toJson());
    expect(back.hasMark(ScanCode.parse(mark('02'))), isTrue);
    expect(InvoicePhotoService.reasonOf(back), 'Приход (сканером)');
  });

  test('накладная уже есть: сканер сверяет, а количество не меняет', () {
    final doc = InvoiceDoc(via: 'egais', fixedKey: 'egais|TTN-1', number: '15', date: '24.12.2026', supplier: 'ООО «Сомелье»', lines: [
      InvoiceLine(name: 'Джин сухой 0,5 л', qty: 6, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 800, codes: ['0100000003940000012'], fixed: true),
      InvoiceLine(name: 'Сыр', qty: 2, unitLabel: 'кг', unit: InventoryUnit.kg, price: 700, fixed: true),
    ])..matchTo(stock);
    expect(doc.lines.map((l) => l.itemId), ['gin', 'ch'], reason: 'джин — по алкокоду, сыр — по названию');
    final gin = stock[2];
    doc.addScan(ScanCode.parse('0100000003940000012'), gin, 500);
    expect([doc.lines.first.qty, doc.lines.first.scanned], [6, 1]);
    expect([doc.lines.first.inStock(gin), doc.lines.first.costFor(gin)], [3000, 1600], reason: 'бутылка 0,5 л — из названия в накладной');
    expect(doc.lines[1].inStock(stock[3]), 2000);
    expect([doc.key, InvoicePhotoService.reasonOf(doc)], ['egais|TTN-1', 'Накладная ЕГАИС № 15 от 24.12.2026, ООО «Сомелье»']);
  });

  test('единицы не сходятся — честно говорим, а не считаем как попало', () {
    final milk = InventoryItem(id: 'm', name: 'Молоко', unit: InventoryUnit.l);
    final line = InvoiceLine(name: 'Молоко', qty: 12, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 90);
    expect([line.inStock(milk), line.costFor(milk)], [null, 0]);
    line.pack = 0.93;
    expect([line.inStock(milk), line.costFor(milk)], [11.16, 96.77]);
  });
}
