// «Приготовить» заготовку (SaaS) с настоящим сервером данных: продукты
// списываются, заготовка приходит, цена — средняя со старым остатком.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/produce_prepared_flow_test.dart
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
import 'package:hookah_pos/models/menu_models.dart';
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
    tmp = Directory.systemTemp.createTempSync('produce');
    engine = LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<InventoryItem> item(String id) async =>
      InventoryItem.fromDoc(await AppScope.col('inventoryItems').doc(id).get());

  test('приготовить: продукты списаны, заготовка пришла, средняя цена', () async {
    final fs = FirestoreService();
    final tag = DateTime.now().microsecondsSinceEpoch;
    final tom = await fs.addInventoryItem(
        InventoryItem(id: '', name: 'Томаты $tag', unit: InventoryUnit.kg, quantity: 5, costPrice: 200));
    final oil = await fs.addInventoryItem(
        InventoryItem(id: '', name: 'Масло $tag', unit: InventoryUnit.l, quantity: 2, costPrice: 500));
    // Соус: из 1 кг томатов и 0,2 л масла выходит 1 кг; на складе уже 1 кг по 100 ₽.
    final sauceId = await fs.addInventoryItem(InventoryItem(
        id: '', name: 'Соус $tag', unit: InventoryUnit.kg, quantity: 1, costPrice: 100, recipeOutput: 1,
        recipe: [
          MenuItemComponent(inventoryItemId: tom, weight: 1, weightUnit: InventoryUnit.kg),
          MenuItemComponent(inventoryItemId: oil, weight: 0.2, weightUnit: InventoryUnit.l),
        ]));
    // Карточка «устарела»: остаток в ней 0, а на складе 1 — берётся свежий.
    final stale = (await item(sauceId)).copyWith(quantity: 0);
    await fs.producePrepared(stale, 2, employeeName: 'Анна');

    expect((await item(tom)).quantity, closeTo(3, 1e-9));
    expect((await item(oil)).quantity, closeTo(1.6, 1e-9));
    final sauce = await item(sauceId);
    expect(sauce.quantity, closeTo(3, 1e-9));
    // Партия: 1 кг томатов 200 ₽ + 0,2 л масла 100 ₽ = 300 ₽ за кг; (1×100 + 2×300) / 3.
    expect(sauce.costPrice, closeTo(700 / 3, 0.01));

    final moves = await AppScope.col('inventoryMovements').where('itemId', isEqualTo: sauceId).get();
    final prod = moves.docs.map((d) => d.data()).where((m) => m['type'] == 'production').toList();
    expect(prod, hasLength(1));
    expect((prod.single['delta'] as num).toDouble(), closeTo(2, 1e-9));
  });
}
