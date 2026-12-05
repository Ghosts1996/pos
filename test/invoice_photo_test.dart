import 'package:flutter_test/flutter_test.dart';

import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/services/gateway_api.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/utils/invoice_match.dart';

/// Приход по фото на кассе: единицы, цена за кг, подбор позиции склада,
/// скачок цены, опрос задания на сервере (подставной сервер).
void main() {
  final milk = InventoryItem(id: 'milk', name: 'Молоко 3,2% пастеризованное', unit: InventoryUnit.ml, quantity: 2000, costPrice: 80);
  final cups = InventoryItem(id: 'cups', name: 'Стакан бумажный 300 мл', unit: InventoryUnit.pcs, quantity: 50, costPrice: 4);
  final flour = InventoryItem(id: 'flour', name: 'Мука пшеничная', unit: InventoryUnit.g, quantity: 1000, costPrice: 60);

  test('единицы и цены — как в кабинете', () {
    expect(unitFromLabel('кг.'), InventoryUnit.kg);
    expect(unitFromLabel('Литр'), InventoryUnit.l);
    expect(unitFromLabel('уп'), InventoryUnit.pcs);
    expect(unitFromLabel('коробка'), InventoryUnit.pcs);
    expect(unitFromLabel('м2'), isNull);
    expect(convertQty(12, InventoryUnit.l, InventoryUnit.ml), 12000);
    expect(convertQty(1, InventoryUnit.kg, InventoryUnit.pcs), isNull);
    // 90 ₽ за литр → склад в мл, цена за литр 90.
    expect(costPerPriceUnit(90, InventoryUnit.l, InventoryUnit.ml), 90);
    // 450 ₽ за кг → склад в граммах, цена за кг 450.
    expect(costPerPriceUnit(450, InventoryUnit.kg, InventoryUnit.g), 450);
    expect(averageCost(2, 80, 12, 90), 88.57);
    expect(priceJumpPct(80, 90), 12.5);
    expect(priceJumpPct(0, 90), isNull);
  });

  test('подбор позиции: похожее название и совместимая единица', () {
    expect(matchStockItem('Молоко 3,2% 1л', InventoryUnit.l, [milk, cups, flour])?.id, 'milk');
    expect(matchStockItem('Стаканы бумажные 300мл', InventoryUnit.pcs, [milk, cups, flour])?.id, 'cups');
    expect(matchStockItem('Мука пшеничная в/с', InventoryUnit.pcs, [milk, cups, flour]), isNull,
        reason: 'мука в штуках к муке в граммах не подходит');
    expect(matchStockItem('Сахар', InventoryUnit.kg, [milk, cups, flour]), isNull);
    final doc = InvoiceDoc.fromServer({
      'supplier': {'name': 'ИП Петров', 'inn': '123456789012'},
      'number': '88', 'date': '04.12.2026',
      'lines': [
        {'name': 'Молоко 3,2% 1л', 'qty': 12, 'unitLabel': 'л', 'price': 90, 'sum': 1080},
        {'name': 'Сахар', 'qty': 5, 'unitLabel': 'кг', 'price': 70},
      ],
    })
      ..matchTo([milk, cups, flour]);
    expect(doc.key, '123456789012|88|04.12.2026');
    expect(doc.lines.map((l) => l.itemId).toList(), ['milk', null]);
    expect(doc.lines[1].unit, InventoryUnit.kg);
  });

  test('опрос задания: start → running → done; ошибка ИИ — понятный текст', () async {
    final calls = <String>[];
    var polls = 0;
    InvoicePhotoService.pollEvery = const Duration(milliseconds: 5);
    InvoicePhotoService.gatewayPost = (path, body, timeout) async {
      calls.add('${body['action']}');
      if (body['action'] == 'start') return {'job': 'j1'};
      if (++polls < 3) return {'status': 'running'};
      return {
        'status': 'done',
        'doc': {'number': '7', 'lines': [{'name': 'Мука', 'qty': 25, 'unitLabel': 'кг', 'price': 60}]},
      };
    };
    final doc = await InvoicePhotoService.recognizePages([{'mediaType': 'image/jpeg', 'data': 'AA=='}]);
    expect(doc.number, '7');
    expect(doc.lines.single.unit, InventoryUnit.kg);
    expect(calls.first, 'start');
    expect(calls.where((c) => c == 'result').length, 3);

    InvoicePhotoService.gatewayPost = (path, body, timeout) async =>
        body['action'] == 'start' ? {'job': 'j2'} : {'status': 'failed', 'error': 'ИИ не смог прочитать накладную'};
    await expectLater(InvoicePhotoService.recognizePages([{'mediaType': 'image/jpeg', 'data': 'AA=='}]),
        throwsA(isA<GatewayException>().having((e) => e.message, 'message', contains('не смог прочитать'))));
  });

  test('без ИИ: пометка способа, накладная вручную', () async {
    InvoicePhotoService.pollEvery = Duration.zero;
    InvoicePhotoService.gatewayPost = (path, body, timeout) async => body['action'] == 'start'
        ? {'job': 'j3'}
        : {
            'status': 'done',
            'doc': {
              'via': 'ocr', 'number': '9',
              'lines': [{'name': 'Сахар', 'qty': 5, 'unitLabel': 'кг', 'price': 70}],
            },
          };
    final doc = await InvoicePhotoService.recognizePages([{'mediaType': 'image/jpeg', 'data': 'AA=='}]);
    expect(doc.via, 'ocr', reason: 'касса показывает «распознано без ИИ — сверьте»');
    expect(InvoiceDoc.fromServer({'lines': []}).via, 'ai', reason: 'старый сервер — как раньше');
    final manual = InvoiceDoc.manual();
    expect(manual.via, 'manual');
    expect(manual.lines, isEmpty);
    manual
      ..supplier = 'ИП Петров'
      ..number = '15'
      ..date = '05.12.2026';
    expect(manual.key, 'ИП Петров|15|05.12.2026', reason: 'повтор ручной накладной тоже узнаётся');
  });
}
