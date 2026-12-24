import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:hookah_pos/utils/stock_codes.dart';

/// Код, вписанный или снятый камерой в кабинете, касса узнаёт сканером.
/// Те же пары — в saas-gateway/test.stock.js («одинаково с кассой»).
void main() {
  const fromCabinet = {
    '4607001234562': '04607001234562', // обычный штрихкод
    '46000128': '00000046000128', // короткий, EAN-8
    '036000291452': '00036000291452', // американский, UPC-A
    '14607001234569': '14607001234569', // короб
  };

  test('сервер и касса хранят код одинаково', () {
    fromCabinet.forEach((typed, key) => expect(ScanCode.keyOf(typed), key));
  });

  InventoryItem item(InventoryUnit unit, {String name = 'Сок', Map<String, double> packs = const {}}) =>
      InventoryItem(id: 'a', name: name, unit: unit, codes: fromCabinet.values.toList(), codeQty: packs);

  test('каждый код из кабинета находит свой продукт', () {
    final other = InventoryItem(id: 'b', name: 'Квас', unit: InventoryUnit.pcs, codes: const ['04607001234579']);
    for (final typed in fromCabinet.keys) {
      expect(matchScan(ScanCode.parse(typed), [other, item(InventoryUnit.pcs)])?.item.id, 'a', reason: typed);
    }
  });

  test('короб без количества — вопрос, а не одна штука', () {
    final box = ScanCode.parse('14607001234569'), one = ScanCode.parse('4607001234562');
    expect(box.many, isTrue);
    expect(qtyOfScan(item(InventoryUnit.pcs), one), 1);
    expect(qtyOfScan(item(InventoryUnit.pcs), box), isNull);
    expect(qtyOfScan(item(InventoryUnit.l, name: 'Сок 1 л'), box), isNull);
    expect(qtyOfScan(item(InventoryUnit.pcs, packs: {box.key: 24}), box), 24);
  });
}
