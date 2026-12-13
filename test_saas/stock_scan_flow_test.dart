// Склад по сканеру (SaaS) с настоящим сервером данных: код, привязанный к
// продукту как EAN-13, находится и по GTIN-14 из кода маркировки; приход и
// списание по найденному продукту меняют остаток.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_scan_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/screens/admin/stock_scan.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late Directory tmp;

  setUpAll(() {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('scan');
    engine = LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  test('EAN-13 и код маркировки находят один продукт; приход и списание', () async {
    final fs = FirestoreService();
    final tag = (DateTime.now().microsecondsSinceEpoch % 1000000).toString().padLeft(6, '0');
    final ean = '460043$tag'.padRight(13, '7');
    final id = await fs.addInventoryItem(InventoryItem(id: '', name: 'Пиво $tag', unit: InventoryUnit.pcs, gtin: stockCodeOf(ean)));
    final byEan = await fs.findInventoryItemByGtin(stockCodeOf(ean));
    expect(byEan?.id, id);
    final marking = '010$ean' '21ABCDEFG1234567' '\u001D93AbCd';
    final byMark = await fs.findInventoryItemByGtin(stockCodeOf(marking));
    expect(byMark?.id, id, reason: 'GTIN-14 из маркировки = EAN-13 с нулём');
    await fs.adjustInventoryQuantity(itemId: id, itemName: 'Пиво', unit: InventoryUnit.pcs, delta: 24, type: 'receipt', employeeName: 'Анна');
    await fs.adjustInventoryQuantity(itemId: id, itemName: 'Пиво', unit: InventoryUnit.pcs, delta: -2, type: 'writeoff', employeeName: 'Анна', reason: 'бой');
    final item = await fs.inventoryItemStream(id).firstWhere((i) => i != null && i.quantity == 22);
    expect(item!.quantity, 22);
  });
}
