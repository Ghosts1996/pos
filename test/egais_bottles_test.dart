// ЕГАИС у общепита: бутылки из накладной по акцизным маркам, перевод
// в торговый зал, списание вскрытой бутылки ровно по её марке.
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

void main() {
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
    expect(EgaisBottles.openProblem({...b, 'status': 'opening'}, ok), contains('другой кассе'));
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
    expect(xml, contains('<ce:amc>$mark1</ce:amc>'));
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
}
