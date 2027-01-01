// ЕГАИС у общепита: бутылки из накладной по акцизным маркам, перевод
// в торговый зал, списание вскрытой бутылки ровно по её марке.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';

const mark1 = '22N00001111111111111111111111111111111111111111111111111111111111111';
final mark2 = mark1.replaceFirst('1', '2', 10);

String waybillXml() => '''<?xml version="1.0" encoding="UTF-8"?>
<ns:Documents xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01" xmlns:wb="http://fsrar.ru/WEGAIS/TTNSingle_v4"
  xmlns:pref="http://fsrar.ru/WEGAIS/ProductRef_v2" xmlns:oref="http://fsrar.ru/WEGAIS/ClientRef_v2" xmlns:ce="http://fsrar.ru/WEGAIS/CommonV3">
 <ns:Document><ns:WayBill_v4>
  <wb:Identity>W1</wb:Identity>
  <wb:Header><wb:NUMBER>154</wb:NUMBER><wb:Date>2026-12-19</wb:Date>
   <wb:Shipper><oref:UL><oref:ShortName>ООО Винторг</oref:ShortName></oref:UL></wb:Shipper></wb:Header>
  <wb:Content>
   <wb:Position><wb:Identity>1</wb:Identity>
    <wb:Product><pref:Type>АП</pref:Type><pref:FullName>Водка Тестовая</pref:FullName><pref:AlcCode>0300000000001</pref:AlcCode>
     <pref:Capacity>0.5000</pref:Capacity><pref:UnitType>Packed</pref:UnitType><pref:AlcVolume>40.000</pref:AlcVolume><pref:ProductVCode>200</pref:ProductVCode>
     <pref:Producer><oref:UL><oref:ClientRegId>010000000001</oref:ClientRegId><oref:INN>7700000000</oref:INN><oref:KPP>770001001</oref:KPP>
      <oref:FullName>АО Завод</oref:FullName><oref:ShortName>Завод</oref:ShortName>
      <oref:address><oref:Country>643</oref:Country><oref:RegionCode>77</oref:RegionCode><oref:description>Москва</oref:description></oref:address>
     </oref:UL></pref:Producer></wb:Product>
    <wb:Quantity>2</wb:Quantity><wb:Price>300</wb:Price>
    <wb:InformF2><ce:MarkInfo><ce:boxpos><ce:boxnumber>1</ce:boxnumber><ce:amclist>
     <ce:amc>$mark1</ce:amc><ce:amc>$mark2</ce:amc></ce:amclist></ce:boxpos></ce:MarkInfo></wb:InformF2>
   </wb:Position>
   <wb:Position><wb:Identity>2</wb:Identity>
    <wb:Product><pref:FullName>Пиво светлое 0,5</pref:FullName><pref:AlcCode>0400000000002</pref:AlcCode><pref:Capacity>0.5</pref:Capacity>
     <pref:AlcVolume>4.5</pref:AlcVolume><pref:ProductVCode>261</pref:ProductVCode></wb:Product>
    <wb:Quantity>20</wb:Quantity></wb:Position>
  </wb:Content>
 </ns:WayBill_v4></ns:Document></ns:Documents>''';

EgaisWaybill wb() => EgaisWaybill.parse(waybillXml(), url: 'u1')!.withReg(const EgaisRegInfo(
      identity: 'W1', number: '154', regId: 'TTN-0001', informF2ByPosition: {'1': 'FB-0001', '2': 'FB-0002'}));

String ticket(String load, [String op = '', String why = '']) => '<ns:Documents><ns:Document><ns:Ticket>'
    '<tc:Result><tc:Conclusion>$load</tc:Conclusion><tc:Comments>файл</tc:Comments></tc:Result>'
    '${op.isEmpty ? '' : '<tc:OperationResult><tc:OperationName>Confirm</tc:OperationName><tc:OperationResult>$op</tc:OperationResult><tc:OperationComment>$why</tc:OperationComment></tc:OperationResult>'}'
    '</ns:Ticket></ns:Document></ns:Documents>';

void main() {
  test('квитанция: загружен — ещё не проведён; отказ — с причиной', () {
    expect([EgaisTicket.parse(ticket('Accepted')).done, EgaisTicket.parse(ticket('Accepted')).rejected], [false, false]);
    expect(EgaisTicket.parse(ticket('Accepted', 'Accepted')).done, isTrue);
    final no = EgaisTicket.parse(ticket('Accepted', 'Rejected', 'Марка не числится'));
    expect([no.rejected, no.done, no.comment], [true, false, 'Марка не числится']);
    expect(EgaisTicket.parse(ticket('Rejected')).comment, 'файл');
  });

  test('акт расхождений: марки бутылок, которые не пришли', () async {
    final xml = EgaisUtmService.buildActXml(
        fsrarId: '030000000001', wb: wb(), accept: true, real: {'1': 1}, missing: {'1': [mark2]}, date: DateTime(2026, 12, 19));
    expect(xml, contains('<wa:RealQuantity>1</wa:RealQuantity><wa:MarkInfo><ce:amc>$mark2</ce:amc></wa:MarkInfo>'));
    final utm = EgaisUtmService(utmHost: '127.0.0.1', utmPort: 9, fsrarId: '030000000001');
    Matcher says(String t) => throwsA(isA<EgaisException>().having((e) => e.message, 'message', contains(t)));
    await expectLater(utm.sendAct(wb(), accept: true, real: {'1': 1}), says('марки'));
    await expectLater(utm.sendAct(wb(), accept: true, real: {'2': 25}), says('верните поставщику'));
    expect(EgaisBottles.docsFromWaybill(wb(), missing: {'1': [mark2]}).map((d) => d['amc']), [mark1],
        reason: 'бутылку, которой нет, не записываем');
  });

  // Схемы ЕГАИС в репозиторий не кладём: EGAIS_XML=<папка> выгрузит документы
  // для проверки xmllint.
  test('документы для проверки по схемам', () {
    final dir = Platform.environment['EGAIS_XML'];
    if (dir == null) return;
    final d = DateTime(2026, 12, 19), p = wb().positions.first.product!;
    void put(String n, String xml) => File('$dir/$n.xml').writeAsStringSync(xml);
    put('act', EgaisUtmService.buildActXml(fsrarId: '030000000001', wb: wb(), accept: true, date: d));
    put('no', EgaisUtmService.buildActXml(fsrarId: '030000000001', wb: wb(), accept: false, date: d));
    put('diff', EgaisUtmService.buildActXml(
        fsrarId: '030000000001', wb: wb(), accept: true, real: {'1': 1, '2': 18.5}, missing: {'1': [mark2]}, date: d));
    put('shop', EgaisUtmService.buildTransferToShopXml(fsrarId: '030000000001', lines: EgaisBottles.shopLines(wb()), date: d, number: 'T1'));
    for (final t in ['Реализация', 'Порча', 'Иные цели']) {
      put('off-$t', EgaisUtmService.buildWriteOffShopXml(
          fsrarId: '030000000001', product: p, marks: [mark1], date: d, actNumber: 'W1', type: t, price: 300));
    }
  });

  test('накладная: продукция, производитель и марки каждой бутылки', () {
    final w = wb();
    final p = w.positions.first;
    expect(p.product!.alcCode, '0300000000001');
    expect(p.product!.capacity, '0.5000');
    expect(p.product!.producer['ClientRegId'], '010000000001');
    expect(p.product!.producer['Country'], '643');
    expect(p.marks, [mark1, mark2]);
    expect(p.informF2RegId, 'FB-0001');
    expect(w.positions[1].marks, isEmpty, reason: 'у пива марок нет');
  });

  test('бутылки — по одной на марку, пиво не попадает', () {
    final docs = EgaisBottles.docsFromWaybill(wb());
    expect(docs.length, 2);
    expect(docs.map((d) => d['amc']), [mark1, mark2]);
    expect(docs.first['id'], EgaisBottles.idOf(mark1));
    expect(docs.first['regId'], 'TTN-0001');
    expect(docs.first['f2RegId'], 'FB-0001');
  });

  test('марка: сканер с Enter, штрихкод бутылки и мусор', () {
    expect(EgaisBottles.normalizeMark(' $mark1\n'), mark1);
    expect(EgaisBottles.markProblem(mark1), isNull);
    expect(EgaisBottles.markProblem('4600000000001'), contains('штрихкод бутылки'));
    expect(EgaisBottles.markProblem('ABC'), contains('68 или 150'));
    expect(EgaisBottles.markProblem('A' * 150), isNull);
  });

  test('списать можно только принятую, переведённую в зал и ещё не списанную', () {
    final b = EgaisBottles.docsFromWaybill(wb()).first;
    expect(EgaisBottles.openProblem(null, {}), contains('нет в принятых накладных'));
    expect(EgaisBottles.openProblem(b, {'TTN-0001': {'kind': 'accepted'}}), contains('торговый зал'));
    expect(EgaisBottles.openProblem(b, {'TTN-0001': {'kind': 'rejected', 'shopAt': 1}}), contains('отказались'));
    final ok = {'TTN-0001': {'kind': 'accepted', 'shopAt': 1}};
    expect(EgaisBottles.openProblem(b, ok), isNull);
    expect(EgaisBottles.openProblem({...b, 'status': 'writtenOff'}, ok), contains('уже списали'));
    final now = DateTime.now().millisecondsSinceEpoch;
    expect(EgaisBottles.openProblem({...b, 'status': 'opening', 'openedAt': now - 60000}, ok), contains('другой кассе'));
    expect(EgaisBottles.openProblem({...b, 'status': 'opening', 'openedAt': now - 600000}, ok), isNull,
        reason: 'касса выключилась посреди списания — бутылка не заперта навсегда');
  });

  test('перевод в зал: по позициям со справкой Б, с учётом расхождений', () {
    final lines = EgaisBottles.shopLines(wb(), real: {'2': 18});
    expect(lines.length, 2);
    expect(lines[0].quantity, 2);
    expect(lines[1].quantity, 18);
    final xml = EgaisUtmService.buildTransferToShopXml(
        fsrarId: '030000000001', lines: lines, date: DateTime(2026, 12, 19), number: 'T1');
    expect(xml, contains('<ns:TransferToShop>'));
    expect(xml, contains('<tts:ProductCode>0300000000001</tts:ProductCode>'));
    expect(xml, contains('<tts:Quantity>18</tts:Quantity>'));
    expect(xml, contains('<pref:F2RegId>FB-0001</pref:F2RegId>'));
    expect(xml, contains('<tts:TransferDate>2026-12-19</tts:TransferDate>'));
    expect(EgaisBottles.shopLines(wb(), real: {'2': 0}).length, 1, reason: 'не пришло — не переводим');
  });

  test('акт списания вскрытой бутылки: «Реализация», ровно одна марка', () {
    final product = wb().positions.first.product!;
    final xml = EgaisUtmService.buildWriteOffShopXml(
        fsrarId: '030000000001', product: product, marks: [mark1], date: DateTime(2026, 12, 19), actNumber: 'W1');
    expect(xml, contains('<ns:ActWriteOffShop_v2>'));
    expect(xml, contains('<awr:TypeWriteOff>Реализация</awr:TypeWriteOff>'));
    expect(xml, contains('<awr:Quantity>1</awr:Quantity>'));
    expect(xml, contains('<awr:MarkCodeInfo><MarkCode>$mark1</MarkCode></awr:MarkCodeInfo>'));
    expect(xml, contains('<awr:SumSale>0.00</awr:SumSale>'), reason: 'по схеме обязательна у «Реализации»');
    expect(EgaisUtmService.buildWriteOffShopXml(
        fsrarId: '1', product: product, marks: [mark1], date: DateTime(2026), actNumber: 'W1', type: 'Порча'), isNot(contains('SumSale')));
    expect(xml, isNot(contains(mark2)));
    expect(xml, contains('<pref:AlcCode>0300000000001</pref:AlcCode>'));
    expect(xml, contains('<oref:UL><oref:ClientRegId>010000000001</oref:ClientRegId>'));
    expect(xml, contains('<oref:address><oref:Country>643</oref:Country>'));
    // Поля производителя не попали в поля самой продукции.
    expect(xml, contains('<pref:FullName>Водка Тестовая</pref:FullName>'));
    expect(RegExp('<pref:FullName>').allMatches(xml).length, 1);
    // Продукция переживает сохранение в базе.
    expect(EgaisProduct.fromMap(product.toMap()).toXml(), product.toXml());
  });

  test('марка словами: серия и номер; где бутылка', () {
    final mark = '18710112345678${'0' * 7}${'A' * 129}';
    expect(EgaisBottles.markParts(mark), (series: '101', number: '12345678'));
    expect(EgaisBottles.markTitle(mark), 'Серия 101, № 12345678');
    final old = '22N0000${'X' * 55}ABCDEF';
    expect([old.length, EgaisBottles.markParts(old), EgaisBottles.markTitle(old)], [68, null, '22N0000X…ABCDEF']);
    final at = DateTime(2026, 12, 29, 21, 5).millisecondsSinceEpoch;
    const acts = {'T1': {'kind': 'accepted'}, 'T2': {'kind': 'accepted', 'shopAt': 1}, 'T3': {'kind': 'rejected'}};
    String place(Map<String, dynamic> b) => EgaisBottles.placeOf(b, acts).text;
    expect([place({'regId': 'T1'}), place({'regId': 'T2'}), place({'regId': 'T3'}), place({'source': 'rests'}), place({'inShop': true})],
        ['на складе', 'в торговом зале', 'от накладной отказались', 'на складе', 'в торговом зале']);
    expect(place({'regId': 'T2', 'status': 'writtenOff', 'writtenOffAt': at, 'proved': true}), 'вскрыта 29.12 в 21:05');
    expect(place({'status': 'writtenOff', 'writtenOffAt': at, 'writeOffType': 'Порча'}), 'списана 29.12 в 21:05, ждём ответ ЕГАИС');
    expect(EgaisBottles.placeOf({'rejected': 'нет марки', 'regId': 'T2'}, acts).bad, isTrue);
  });
}
